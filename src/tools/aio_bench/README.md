# aio_bench: pgbench workloads for direct IO + AIO vs buffered IO

A small, self-contained pgbench kit for measuring whether direct IO (`debug_io_direct = data`) with AIO can
match or beat buffered IO through the kernel page cache under the **same memory budget**, and where it
cannot.  The workloads are the statement shapes that dominate the reads of an index-heavy OLTP application
(entity resolution): IN-list lookups, row-constructor IN lists, single-key lookups, a short nested-loop
join chain and small multi-row inserts, over tables much larger than memory with uniformly random keys.

Requires only `initdb`, `pg_ctl`, `psql` and `pgbench` of the build under test in `PATH`, plus
`pg_stat_statements`.

## Usage

```sh
./aio_bench.sh init /path/to/data 64            # 64 million rows per table, ~58 GB
systemd-run --user --scope -p MemoryMax=16G \
  env PRE_MEASURE_CMD='sudo sh -c "sync; echo 3 > /proc/sys/vm/drop_caches"' \
  ./aio_bench.sh bench /path/to/data out arms/buffered.conf arms/dio_worker.conf arms/dio_uring.conf
./aio_bench.sh summary out
```

- **Memory budget.** Run `bench` under a cgroup memory limit: shared memory (shared_buffers) and the page
  cache are both charged to it, so the buffered arm cannot use more memory than the direct-IO arm.  The arm
  files in `arms/` are sized for 16 GB; scale `shared_buffers` and `effective_cache_size` with the budget.
- **Page cache.** Page cache from earlier measurements outlives the cgroup and would serve the buffered
  arm's reads, so drop it before every measurement (`PRE_MEASURE_CMD`), or use a data set larger than the
  host's RAM.
- **Equal cache size.** To compare at equal cache rather than equal budget, give the buffered arms a cap of the
  direct-IO arm's `shared_buffers` plus the non-cache memory measured at that client count (`mem_other_max_mb`),
  so `shared_buffers` + page cache equals the direct-IO `shared_buffers`; check it in the `cache_gb` column.
- **Arms.** `buffered_sync` (buffered, `io_method = sync`: no AIO, the pre-18 behaviour), `buffered` (buffered,
  `io_method = worker`, the default), `dio_worker`, `dio_uring`.
- **Interleaving.** For each repeat, workload and client count, every arm runs back to back, so drift and
  table growth (the insert workload) affect all arms equally.  Use `REPEATS >= 3`; the summary reports the
  median and the coefficient of variation.

Settings (environment): `WORKLOADS`, `CLIENTS` (default `1 8 64`), `DURATION` (120 s), `WARMUP` (30 s),
`REPEATS` (3), `NKEYS` (50 keys per statement), `INS_ROWS` (12), `MODE` (`prepared`), `PGPORT`, `SOCKDIR`.

## Workloads

| workload | statement | what it isolates |
|---|---|---|
| `saop_ios` | `SELECT count(*) FROM t WHERE id = ANY (ARRAY[k1..kN])` | index-only scan: one leaf page per key |
| `saop_heap` | `SELECT sum(length(pad)) FROM t WHERE id = ANY (...)` | index scan: leaf page + heap page per key |
| `rowin` | `SELECT .. FROM lf WHERE (hash, ftype) IN ((h1,f1), ..)` | row IN list on a 3-column unique index |
| `point` | N statements `SELECT pad FROM t WHERE id = k_i` | the same N keys as `saop_heap`, one per statement |
| `point_pipe` | `point` inside `\startpipeline` .. `\endpipeline` | fewer round trips; the server still runs them one by one |
| `chain` | `okey -> obs -> rec` nested-loop join, `LIMIT 1` | three dependent index probes |
| `insert` | `INSERT .. VALUES (12 rows) ON CONFLICT DO NOTHING` | primary key + one secondary btree per row |

`point` against `saop_heap` shows what a single statement with N keys gains over N statements;
`point_pipe` separates round-trip latency from IO latency.

## Output

`out/results.tsv` has one row per measurement: tps, average latency, transactions, `pg_stat_io` relation
reads and read time, `pg_stat_statements` calls / shared blocks read / hit, and the share of
`pg_stat_activity` samples of active client backends waiting on IO, and (when the cgroup v2 `memory.stat` is
readable) the peak of shared_buffers + page cache (`mem_file_max_mb`) and of all other memory.  `out/raw/<arm>_<workload>_c<N>_r<R>/`
keeps the pgbench output (with per-statement latencies), `pg_stat_io`, the wait samples and, for the first
repeat, `EXPLAIN (ANALYZE, BUFFERS)` of the workload's statement with literal keys.  `out/scripts/` keeps
the generated pgbench scripts and the configuration that was used.

Reads per transaction are the invariant to compare across arms and builds; tps and latency depend on the
storage.
