# Many fibers on more than one thread check out connections while the pool grows.
# The script records which connections are checked out, and reports a connection
# that `checkout` gives to a second fiber while the first one still holds it.
require "db"
require "pg"
require "wait_group"

url = ENV["DATABASE_URL"]? || "postgres://localhost/postgres"
# Below PostgreSQL's max_connections (default 100), so the server never refuses a connection.
max_pool_size = (ENV["MAX_POOL_SIZE"]? || "50").to_i
threads = (ENV["THREADS"]? || "10").to_i
fibers = (ENV["FIBERS"]? || "500").to_i
rounds = (ENV["ROUNDS"]? || "50").to_i
# Microseconds of random wait before each checkout, so checkouts do not start together.
jitter = (ENV["JITTER_US"]? || "200").to_i
# Each attempt opens a new pool, which starts with one connection and grows.
attempts = (ENV["ATTEMPTS"]? || "5").to_i
# Two fibers that read one socket can wait for ever: an attempt that takes longer has hung.
time_limit = (ENV["TIME_LIMIT_S"]? || "30").to_i.seconds

Fiber::ExecutionContext.default.resize(threads)
puts "max_pool_size=#{max_pool_size} threads=#{threads} fibers=#{fibers} rounds=#{rounds} jitter=#{jitter}us attempts=#{attempts}"

failed = false

attempts.times do |attempt|
  held = Set(UInt64).new
  shared = 0
  errors = Hash(String, Int32).new(0)
  lock = Mutex.new

  # Default pool options, except max_pool_size and checkout_timeout: initial_pool_size 1, max_idle_pool_size 1.
  # With one idle connection at most, the pool closes and builds connections all the time.
  # A long checkout_timeout, so a slow run with one thread does not fail with DB::PoolTimeout.
  db = DB.open("#{url}#{url.includes?('?') ? '&' : '?'}max_pool_size=#{max_pool_size}&checkout_timeout=60")

  done = Channel(Nil).new(1)
  spawn do
    WaitGroup.wait do |group|
      fibers.times do
        group.spawn do
          rounds.times do
            sleep Random.rand(jitter + 1).microseconds
            begin
              connection = db.checkout
            rescue ex
              lock.synchronize { errors["checkout: #{ex.class}"] += 1 }
              next
            end
            id = connection.object_id
            lock.synchronize { shared += 1 unless held.add?(id) }
            begin
              connection.scalar("SELECT 1")
            rescue ex
              lock.synchronize { errors["query: #{ex.class}"] += 1 }
            ensure
              lock.synchronize { held.delete(id) }
              connection.release
            end
          end
        end
      end
    end
    done.send(nil)
  end

  hung = false
  select
  when done.receive
  when timeout(time_limit)
    hung = true
  end

  report = "attempt #{attempt + 1}: connections held by two fibers at once: #{shared}"
  report += ", errors: #{errors.map { |name, count| "#{count} #{name}" }.join(", ")}" unless errors.empty?
  report += ", HUNG after #{time_limit.total_seconds.to_i} s" if hung
  puts report
  failed ||= shared > 0 || !errors.empty? || hung
  # A hung attempt still holds connections: exit, so the next attempt starts clean.
  break if hung

  db.close
end

puts failed ? "FAILED: the pool gave a connection to two fibers" : "OK: no connection was shared"
exit(failed ? 1 : 0)
