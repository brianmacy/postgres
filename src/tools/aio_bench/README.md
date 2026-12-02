# aio_bench: pgbench workloads for direct IO + AIO vs buffered IO

A small, self-contained pgbench kit for measuring whether direct IO (`debug_io_direct = data`) with AIO can
match or beat buffered IO through the kernel page cache under the **same memory budget**, and where it
cannot.  The workloads are statement shapes common in index-heavy OLTP applications: IN-list lookups,
row-constructor IN lists, single-key lookups, a short nested-loop join chain and small multi-row inserts, over tables much larger than memory with uniformly random keys.
The `update` workload exercises the write path instead: random dirty pages that the background writer, the
checkpointer or the client backends themselves must write out.

Requires only `initdb`, `pg_ctl`, `psql` and `pgbench` of the build under test in `PATH`, plus
`pg_stat_statements`.  Linux: the memory columns read the process's cgroup v2 `memory.stat`, and the writer CPU
columns read `/proc`.  `io_method = io_uring` needs a kernel that allows it (container runtimes often block it with
their default seccomp profile), enough `RLIMIT_MEMLOCK` for the rings and a high `nofile` limit.

## Usage

```sh
./aio_bench.sh init /path/to/data 64            # 64 million rows per table, ~77 GB (u is 19 GB)
PRE_MEASURE_CMD='find /path/to/data -type f -exec sync {} + &&
    find /path/to/data -type f -exec dd if={} iflag=nocache count=0 status=none \;' \
  systemd-run --user --scope -p MemoryMax=16G -p MemorySwapMax=0 \
  ./aio_bench.sh bench /path/to/data out configs/buffered.conf configs/dio_worker.conf configs/dio_uring.conf
./aio_bench.sh summary out                       # or several outdirs, one per build
```

- **Memory budget.** Run `bench` under a cgroup memory limit: shared memory (shared_buffers) and the page
  cache are both charged to it, so buffered IO cannot use more memory than direct IO.  The config
  files in `configs/` are sized for 16 GB; scale `shared_buffers` and `effective_cache_size` with the budget.
- **Page cache.** Page cache from earlier measurements outlives the cgroup and would serve buffered reads,
  so evict the data directory's files before every measurement (`PRE_MEASURE_CMD`; the `dd iflag=nocache`
  form above needs no privileges), or use a data set larger than the host's RAM.
- **Equal cache size.** To compare at equal cache rather than equal budget, give the buffered configs a cap of
  the direct-IO config's `shared_buffers` plus the non-cache memory measured at that client count (`mem_other_max_mb`),
  so `shared_buffers` + page cache equals the direct-IO `shared_buffers`; check it in the `cache_gb` column.
- **Configs.** `buffered_sync` (buffered, `io_method = sync`: no AIO, the pre-18 behaviour), `buffered` (buffered,
  `io_method = worker`, the default), `buffered_uring`, `buffered_sb12` (buffered with the same `shared_buffers`
  as the direct-IO configs, which separates the larger buffer pool from direct IO), `dio_worker`, `dio_uring`.
  All `worker` configs use the same pool of 16 IO workers.
- **Before/after a patch.** A patch with a developer GUC gets a pair of configs in `configs/patches/` that differ
  only in that GUC (these need a server built with the patch; an unknown setting stops it from starting).  A
  patch without a GUC is compared across builds: run `bench` once per build, each into its own output directory,
  then `./aio_bench.sh summary out_master out_patched` labels every config with its directory and gives the
  ratio to the first.
- **Interleaving.** For each repeat, workload and client count, every config runs back to back, in an order
  rotated by one each repeat, so drift and table growth (the insert workload) affect all configs equally.  Use `REPEATS >= 3`; the summary reports the
  median and the coefficient of variation.

Settings (environment): `WORKLOADS`, `CLIENTS` (default `1 8 64`), `DURATION` (120 s), `WARMUP` (30 s),
`REPEATS` (3), `NKEYS` (50 keys per statement), `INS_ROWS` (12), `UPD_ROWS` (10), `WRITE_WORKLOADS` (`update update_xdb`),
`MODE` (`prepared`), `PGPORT` (5499), `SOCKDIR`.  `FREEZE=1` runs `VACUUM FREEZE` on every database after
each server start, before the warmup, so that no measurement runs into anti-wraparound vacuums started by an
earlier one.  `BASE_CONF` replaces `base.conf` (`BASE_CONF=/dev/null` runs a config on top of the server's
defaults; the `pg_stat_statements` columns are then zero).

## Workloads

| workload | statement | what it isolates |
|---|---|---|
| `saop_ios` | `SELECT count(*) FROM t WHERE id = ANY (ARRAY[k1..kN])` | index-only scan: one leaf page per key |
| `saop_heap` | `SELECT sum(length(pad)) FROM t WHERE id = ANY (...)` | index scan: leaf page + heap page per key |
| `rowin` | `SELECT .. FROM pairs WHERE (a, b) IN ((a1,b1), ..)` | row IN list on a 3-column unique index |
| `point` | N statements `SELECT pad FROM t WHERE id = k_i` | the same N keys as `saop_heap`, one per statement |
| `point_pipe` | `point` inside `\startpipeline` .. `\endpipeline` | fewer round trips; the server still runs them one by one |
| `chain` | `j1 -> j2 -> j3` nested-loop join, `LIMIT 1` | three dependent index probes |
| `insert` | `INSERT .. VALUES (12 rows) ON CONFLICT DO NOTHING` | primary key + one secondary btree per row |
| `update` | 10 autocommit `UPDATE u SET n = n + 1 WHERE id = k_i` | write path: each row dirties one random heap page (HOT, no index) |
| `update_xdb` | `update`, half the clients in a second database `aio_bench_x` | backends write out dirty victims of the other database's `u`, a relation they have never opened |
| `tpcb` | `pgbench -b tpcb-like` | pgbench's own tables; initialize with `INIT_PGBENCH=<scale>` |
| `select` | `pgbench -b select-only` | as `tpcb` |

The write workloads (`WRITE_WORKLOADS`) append `base_write.conf` (`checkpoint_timeout = 60s`) so that
checkpoints fall inside the measured period; use a `DURATION` of several minutes, because the checkpointer
reports its IO statistics in batches.  Configs that vary the background writer (`bgwriter_lru_maxpages`,
`bgwriter_delay`) or `io_max_concurrency` are ordinary config files.

`update_xdb` needs a cluster initialized with `INIT_XDB=1`, which loads a second `u` into database
`aio_bench_x`.  `INIT_READ=0` loads only the write workloads' tables, for a large `u` without the read tables.  A backend that writes out a victim of a relation it has no relcache entry for opens that
relation's segment files at every eviction and closes them again at transaction end.  Compare builds on
`update_xdb`, not `update_xdb` with `update`: the second `u` doubles the data the clients touch.  The effect needs
client backends to write victims (`client_mb` well above zero in the write-path summary) and shows as system CPU
per transaction (the `srv_sys` column of the cpu summary).  Its cost grows with the segment
number, so build with a small segment size (`--with-segsize-blocks=1024`, 8 MB segments; `environment.txt`
records `segment_size`) to see it on a data set of a few GB.

`point` against `saop_heap` shows what a single statement with N keys gains over N statements;
`point_pipe` separates round-trip latency from IO latency.

## Output

`out/results.tsv` has one row per measurement: tps, average latency, transactions, `pg_stat_io` relation
reads and read time, `pg_stat_statements` calls / shared blocks read / hit, and the share of
`pg_stat_activity` samples of active client backends waiting on IO, and (when the cgroup v2 `memory.stat` is
readable) the peak of shared_buffers + page cache (`mem_file_max_mb`) and of all other memory.  `out/raw/<config>_<workload>_c<N>_r<R>/`
keeps the pgbench output (with per-statement latencies), `pg_stat_io`, the wait samples and, for the first
repeat, `EXPLAIN (ANALYZE, BUFFERS)` of the workload's statement with literal keys.  In `prepared` mode the
statement is prepared and executed five times before the `EXPLAIN EXECUTE`, so the plan shown is the one the plan
cache gives pgbench (often a generic plan).  `out/environment.txt` records the server version, kernel, file
system and device of the data directory, and the non-default settings.
Every row also has the write path: relation write MB by client backends, background writer, checkpointer and
IO workers, the background writer's cleaned buffers and LRU-limit stops (`maxwritten_clean`), checkpoints
completed, and the CPU seconds of the background writer and checkpointer.  The summary adds a write-path table
per 1000 transactions for the measurements that wrote anything.  `srv_user_s` and `srv_sys_s` are the CPU
time of the server alone (the postmaster, its children that exited and those still running, from `/proc`),
without pgbench; `cpu_user_s` and `cpu_sys_s` are those of the whole cgroup, when its `cpu.stat` is readable.
The summary gives both per transaction.  `out/scripts/` keeps
the generated pgbench scripts and the configuration that was used.

Reads per transaction are what to compare across builds, and across configs with the same `shared_buffers`
(a buffered read can be a page-cache hit, so with a smaller `shared_buffers` it mostly restates the buffer pool
size); tps and latency depend on the storage.  For the write path, compare who writes (client MB per 1000 transactions should be near zero when the
background writer keeps up), `maxwritten_clean`, and writer CPU per transaction.

## Segment opens

Three scripts compare builds that differ in how md.c opens the segment files of a relation.  Each takes the
`bin` directories of the builds as `name=bindir`, the first being the baseline.

- `md_ab.sh` runs `aio_bench.sh` on one cluster for several builds, in an order rotated by one each repeat
  (default `update_xdb`, 8 and 64 clients, five repeats, `FREEZE=1`), and summarizes them side by side:

  ```sh
  ./md_ab.sh init /mnt/tmpfs/w 10 /usr/local/pgsql-master/bin
  echo 'shared_buffers = 1GB' > /mnt/tmpfs/sb.conf
  PRE_MEASURE_CMD=true ./md_ab.sh bench /mnt/tmpfs/w /mnt/tmpfs/sb.conf \
      master=/usr/local/pgsql-master/bin patched=/usr/local/pgsql-patched/bin
  ./md_ab.sh summary /mnt/tmpfs/w master patched
  ```

  At scale 10 each `u` table is about 3 GB, about 390 segments with `--with-segsize-blocks=1024` (8 MB
  segments).  With the default 1 GB segments, use scale 100 (about 31 segments per `u`); `init` also loads the
  read workloads' tables, so the cluster and its WAL then take about 200 GB.
- `md_evict_order.sh <workdir> <N> name=bindir ...` measures one transaction that writes out N dirty buffers of
  a relation whose every page is in its own segment (build with `--with-segsize-blocks=1`), in random and in
  block order.  It shows what it costs to open many segments of one relation in one transaction, and how
  that depends on the order in which they are opened.
- `md_idle_fds.sh <workdir> <bindir> [seconds]` counts the files of another database that a backend keeps
  open while it sits idle after writing out that database's buffers, and after `DROP TABLE` and `DROP
  DATABASE` of them.

## Not covered

Uniformly random keys defeat kernel readahead and any locality, which favours direct IO.  The kit has no skewed
key distribution, range or sequential scans, VACUUM, or fully cached runs, and the default data set (scale 64)
puts single tables near a 16 GB budget, so use a larger scale or a smaller budget when the working set of one
workload must exceed memory.  Results are for one storage device and file system at a time.
