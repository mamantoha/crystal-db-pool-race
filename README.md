# crystal-db pool race

This program reproduces a race in `DB::Pool#checkout` of [crystal-db](https://github.com/crystal-lang/crystal-db). When the pool grows and fibers run on more than one thread, `checkout` can give one connection to two fibers. The two fibers then use one PostgreSQL socket at the same time.

Reported in [crystal-lang/crystal-db#238](https://github.com/crystal-lang/crystal-db/issues/238).

## Requirements

- Crystal 1.22 or later. Execution contexts are on by default, so no build flag is necessary.
- A local PostgreSQL server.

Tested with crystal-db 0.15.0, crystal-pg 0.32.0, Crystal 1.22.3, PostgreSQL 18.7, macOS 27.3, 10 CPUs.

## Run

```sh
shards build
bin/repro
```

The program uses `postgres://localhost/postgres`. Set `DATABASE_URL` to use a different server.

## Result

```text
max_pool_size=50 threads=10 fibers=500 rounds=50 jitter=200us attempts=5
attempt 1: connections held by two fibers at once: 5, errors: 7 query: DB::ConnectionLost
attempt 2: connections held by two fibers at once: 4, errors: 7 query: DB::ConnectionLost
attempt 3: connections held by two fibers at once: 33, errors: 41 query: DB::ConnectionLost, 6 query: Exception, 1 query: PQ::PQError
attempt 4: connections held by two fibers at once: 5, errors: 8 query: DB::ConnectionLost
attempt 5: connections held by two fibers at once: 3, errors: 4 query: DB::ConnectionLost
FAILED: the pool gave a connection to two fibers
```

The program exits with status 1 when it finds a shared connection, a query error or a hung attempt.

An attempt can also hang. When two fibers read one socket, one fiber can get the reply of the other, and the other fiber then waits for ever. The program stops such an attempt after 30 seconds and reports `HUNG`.

## Controls

1. **One thread.** Run `THREADS=1 bin/repro`. No connection is shared.
2. **With the fix.** Apply `fix.patch` to `lib/db`, then build again:

   ```sh
   patch -d lib/db -p1 < fix.patch
   shards build
   bin/repro
   ```

   No connection is shared. Run `shards install` again to get the original crystal-db back.

## What the program does

Each attempt opens a new pool. The pool uses the default options, except `max_pool_size=50` and `checkout_timeout=60`:

- `max_pool_size=50` stays below PostgreSQL's default `max_connections` (100), so the server never refuses a connection.
- `checkout_timeout=60` keeps the slow one-thread control from failing with `DB::PoolTimeout`.

The pool starts with one connection. Because `max_idle_pool_size` is 1, the pool closes most connections on release, and it builds new ones all the time.

500 fibers on 10 threads each do 50 rounds:

1. Wait a random time of up to 200 µs.
2. `checkout`.
3. Run `SELECT 1`.
4. `release`.

The program records the connections that are checked out. It counts a connection that `checkout` returns while another fiber still holds it.

| Variable | Default | Meaning |
|---|---|---|
| `DATABASE_URL` | `postgres://localhost/postgres` | PostgreSQL server |
| `MAX_POOL_SIZE` | `50` | Largest pool |
| `THREADS` | `10` | Threads of the default execution context |
| `FIBERS` | `500` | Fibers that check out connections |
| `ROUNDS` | `50` | Checkouts of each fiber |
| `JITTER_US` | `200` | Longest random wait before a checkout, in microseconds |
| `ATTEMPTS` | `5` | Attempts, each with a new pool |
| `TIME_LIMIT_S` | `30` | Seconds after which an attempt counts as hung |

## Cause

`checkout` builds a new resource inside `unsync`, with the pool mutex released:

```crystal
r = unsync { build_resource }
```

`build_resource` adds the resource to `@total` and to `@idle`, and then releases the mutex:

```crystal
sync do
  @total << resource
  @idle << resource
end
```

Before `unsync` takes the mutex again, a fiber on another thread can lock it, find the new resource in `@idle`, and check it out. The fiber that built the resource then returns it too.

The fix in `fix.patch` does not put a resource that `checkout` builds for itself into `@idle`.
