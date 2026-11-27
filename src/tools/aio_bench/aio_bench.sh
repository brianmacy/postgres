#!/usr/bin/env bash
# aio_bench.sh -- pgbench workloads for comparing direct IO + AIO with buffered IO (the kernel page cache)
# on index-heavy OLTP reads and inserts.  Needs initdb, pg_ctl, psql and pgbench of the build under test in PATH.
#
#   aio_bench.sh init    <datadir> <scale>             initdb + load (scale = millions of rows per table)
#   aio_bench.sh bench   <datadir> <outdir> <arm.conf>...  measure every workload x clients x arm, REPEATS times
#   aio_bench.sh summary <outdir>                      median, CV and ratio to the first arm
#
# Each arm is a postgresql.conf fragment appended to base.conf (see arms/).  Arms are interleaved -- for each
# repeat, workload and client count, every arm runs back to back -- so drift and table growth (insert) hit
# all arms alike.  Every measurement restarts the server, runs PRE_MEASURE_CMD before the start (set it to
# drop the page cache when comparing with buffered IO), warms up for WARMUP seconds, resets statistics and
# runs pgbench for DURATION seconds.
#
# Compare arms under the same memory budget: run under a cgroup memory limit (shared_buffers and the page
# cache are both charged to it), e.g.  systemd-run --user --scope -p MemoryMax=16G ./aio_bench.sh bench ...
# and use a data set several times larger than the budget.  When the cgroup's memory.stat is readable (cgroup v2),
# each measurement records the peak page-cache-plus-shared-memory ("file", which includes shared_buffers) and the
# peak of everything else, so equal cache sizes across arms can be checked rather than assumed.
#
# Workloads (WORKLOADS; NKEYS keys per statement, uniform random):
#   saop_ios    SELECT count(*) FROM t WHERE id = ANY (ARRAY[k1..kN])   index-only: index pages only
#   saop_heap   SELECT sum(length(pad)) ... same keys                   index + heap
#   rowin       SELECT .. FROM lf WHERE (hash, ftype) IN ((h1,f1)..)    row IN list on a 3-column index
#   point       N statements SELECT pad FROM t WHERE id = k_i           the same keys, one per statement
#   point_pipe  point inside \startpipeline .. \endpipeline             fewer round trips, same server work
#   chain       okey -> obs -> rec nested-loop join, LIMIT 1            three dependent index probes
#   insert      INSERT INTO ins VALUES (INS_ROWS rows) ON CONFLICT DO NOTHING   two btrees per row
set -euo pipefail
KIT=$(cd "$(dirname "$0")" && pwd)
SOCK=${SOCKDIR:-/tmp}
export PGHOST=$SOCK PGPORT=${PGPORT:-5432} PGUSER=${PGUSER:-postgres} PGDATABASE=postgres
AS=${PGRUNAS:-}   # optional command prefix to run PostgreSQL programs as another user (e.g. setpriv ...)
WORKLOADS=${WORKLOADS:-"saop_ios saop_heap rowin point point_pipe chain insert"}
CLIENTS=${CLIENTS:-"1 8 64"}; DURATION=${DURATION:-120}; WARMUP=${WARMUP:-30}; REPEATS=${REPEATS:-3}
NKEYS=${NKEYS:-50}; INS_ROWS=${INS_ROWS:-12}; MODE=${MODE:-prepared}

ts() { date '+%F %T'; }
die() { echo "FATAL: $*" >&2; exit 1; }
sql() { $AS psql -X -q -At -v ON_ERROR_STOP=1 "$@"; }

server_start() {  # <datadir> <arm.conf>
  { cat "$KIT/base.conf" "$2"; echo "port = $PGPORT"; echo "unix_socket_directories = '$SOCK'"; } \
    | $AS tee "$1/aio_bench_arm.conf" >/dev/null
  $AS pg_ctl -D "$1" -l "$1/aio_bench_server.log" -w -t 600 start >/dev/null \
    || { tail -20 "$1/aio_bench_server.log" >&2; die "server did not start with $2"; }
}
server_stop() { $AS pg_ctl -D "$1" -w -t 600 -m fast stop >/dev/null; }

# Literal keys for EXPLAIN (pgbench variables cannot be used there)
lit_keys() { awk -v n="$1" -v max="$2" -v seed="$3" 'BEGIN { srand(seed); for (i = 1; i <= n; i++)
  printf "%d\n", 1 + int(rand() * max) }'; }

gen_scripts() {  # <dir> <nrows>: one pgbench script and (where useful) one literal EXPLAIN query per workload
  local d=$1 n=$2 i keys='' setk='' setrow='' pairs='' lkeys lpairs='' lhs
  for i in $(seq 1 "$NKEYS"); do
    setk+="\\set k$i random(1, :nrows)"$'\n'
    setrow+="\\set g$i random(1, :nrows)"$'\n'"\\set h$i (:g$i * 2654435761) % 4294967311"$'\n'"\\set f$i :g$i % 20 + 1"$'\n'
    keys+="${keys:+, }:k$i"; pairs+="${pairs:+, }(:h$i, :f$i)"
  done
  lkeys=$(lit_keys "$NKEYS" "$n" 1 | paste -sd, -)
  for g in $(lit_keys "$NKEYS" "$n" 2); do lpairs+="${lpairs:+, }($((g * 2654435761 % 4294967311)), $((g % 20 + 1)))"; done
  printf '%sSELECT count(*) FROM t WHERE id = ANY (ARRAY[%s]::int8[]);\n' "$setk" "$keys" > "$d/saop_ios.sql"
  printf '%sSELECT sum(length(pad)) FROM t WHERE id = ANY (ARRAY[%s]::int8[]);\n' "$setk" "$keys" > "$d/saop_heap.sql"
  printf '%sSELECT sum(length(pad)) FROM lf WHERE (hash, ftype) IN (%s);\n' "$setrow" "$pairs" > "$d/rowin.sql"
  echo "SELECT count(*) FROM t WHERE id = ANY ('{$lkeys}'::int8[])" > "$d/saop_ios.explain"
  echo "SELECT sum(length(pad)) FROM t WHERE id = ANY ('{$lkeys}'::int8[])" > "$d/saop_heap.explain"
  echo "SELECT sum(length(pad)) FROM lf WHERE (hash, ftype) IN ($lpairs)" > "$d/rowin.explain"
  { printf '%s' "$setk"; for i in $(seq 1 "$NKEYS"); do echo "SELECT pad FROM t WHERE id = :k$i;"; done; } > "$d/point.sql"
  { printf '%s\\startpipeline\n' "$setk"; for i in $(seq 1 "$NKEYS"); do echo "SELECT pad FROM t WHERE id = :k$i;"; done
    echo '\endpipeline'; } > "$d/point_pipe.sql"
  echo "SELECT pad FROM t WHERE id = ${lkeys%%,*}" > "$d/point.explain"
  local chain='SELECT 1 FROM okey b JOIN obs c ON c.obs_id = b.obs_id JOIN rec d ON d.k = c.k AND d.src = c.src WHERE b.ent_id = %s LIMIT 1'
  { echo '\set e random(1, :ents)'; printf "$chain;\n" ':e'; } > "$d/chain.sql"
  printf "$chain\n" "$(( ${lkeys%%,*} % (n / 3) + 1 ))" > "$d/chain.explain"
  { echo '\set e random(1, 4294967310)'
    for i in $(seq 1 "$INS_ROWS"); do printf '\\set f%d random(1, :nrows)\n\\set t%d :f%d %% 20 + 1\n' "$i" "$i" "$i"; done
    printf 'INSERT INTO ins (e, f, t, pad) VALUES '
    for i in $(seq 1 "$INS_ROWS"); do printf '%s(:e, :f%d, :t%d, md5(:f%d::text))' "$([ "$i" = 1 ] || echo ', ')" "$i" "$i" "$i"; done
    echo ' ON CONFLICT DO NOTHING;'; } > "$d/insert.sql"
}

measure() {  # <datadir> <arm.conf> <workload> <clients> <repeat> <outdir>
  local data=$1 arm=$2 w=$3 c=$4 r=$5 out=$6 aname raw vars
  aname=$(basename "$arm" .conf); raw="$out/raw/${aname}_${w}_c${c}_r${r}"; mkdir -p "$raw"
  vars=(-D nrows="$NROWS" -D ents="$NENTS")
  if [ -n "${PRE_MEASURE_CMD:-}" ]; then sh -c "$PRE_MEASURE_CMD" || die "PRE_MEASURE_CMD failed"; fi
  server_start "$data" "$arm"
  if [ "$WARMUP" -gt 0 ]; then
    $AS pgbench -n -M "$MODE" -f "$out/scripts/$w.sql" "${vars[@]}" -c "$c" -j "$c" -T "$WARMUP" > "$raw/warmup.txt" 2>&1 \
      || { tail -5 "$raw/warmup.txt" >&2; die "pgbench warmup failed: $raw"; }
  fi
  sql -c "SELECT pg_stat_reset_shared('io'); SELECT pg_stat_statements_reset();" >/dev/null
  { while :; do sql -c "SELECT coalesce(wait_event_type, 'CPU') || ':' || coalesce(wait_event, '-')
      FROM pg_stat_activity WHERE backend_type = 'client backend' AND state = 'active' AND pid <> pg_backend_pid()" || true
      sleep 1; done; } > "$raw/waits.txt" 2>/dev/null &
  local wpid=$! mpid=''
  if [ -r /sys/fs/cgroup/memory.stat ]; then
    { while :; do awk '$1 == "file" || $1 == "anon" || $1 == "shmem" {printf "%s=%d ", $1, $2 / 1048576}' \
        /sys/fs/cgroup/memory.stat; echo "current=$(($(cat /sys/fs/cgroup/memory.current) / 1048576))"; sleep 5
      done; } > "$raw/memory.txt" 2>/dev/null &
    mpid=$!
  fi
  $AS pgbench -n -M "$MODE" -f "$out/scripts/$w.sql" "${vars[@]}" -c "$c" -j "$c" -T "$DURATION" -P 10 -r > "$raw/pgbench.txt" 2>&1 \
    || { kill $wpid $mpid 2>/dev/null; tail -5 "$raw/pgbench.txt" >&2; die "pgbench failed: $raw"; }
  kill $wpid $mpid 2>/dev/null || true; wait $wpid $mpid 2>/dev/null || true
  sleep 1   # exited backends have flushed their IO statistics
  sql -F $'\t' -c "SELECT backend_type, object, context, reads, read_time, writes, extends, hits, evictions
                   FROM pg_stat_io WHERE reads + writes + extends + hits > 0 ORDER BY reads DESC" > "$raw/pg_stat_io.txt"
  local io pgss
  io=$(sql -F $'\t' -c "SELECT coalesce(sum(reads), 0), round(coalesce(sum(read_time), 0)) FROM pg_stat_io WHERE object = 'relation'")
  pgss=$(sql -F $'\t' -c "SELECT coalesce(sum(calls), 0), coalesce(sum(shared_blks_read), 0), coalesce(sum(shared_blks_hit), 0)
                         FROM pg_stat_statements WHERE query !~* 'pg_stat|pg_backend_pid'")
  if [ "$r" = 1 ] && [ -f "$out/scripts/$w.explain" ]; then
    sql -c "EXPLAIN (ANALYZE, BUFFERS, IO, TIMING OFF) $(cat "$out/scripts/$w.explain")" > "$raw/explain.txt" 2>/dev/null \
      || sql -c "EXPLAIN (ANALYZE, BUFFERS, TIMING OFF) $(cat "$out/scripts/$w.explain")" > "$raw/explain.txt"
  fi
  server_stop "$data"
  local tps lat xacts iow mem='0	0'
  tps=$(awk '/^tps = /{print $3; exit}' "$raw/pgbench.txt")
  lat=$(awk '/^latency average = /{print $4}' "$raw/pgbench.txt")
  xacts=$(awk -F': ' '/^number of transactions actually processed/{print $2}' "$raw/pgbench.txt" | cut -d/ -f1)
  iow=$(awk '{n++} /^IO:/{io++} END {printf "%.1f", n ? 100 * io / n : 0}' "$raw/waits.txt")
  [ -s "$raw/memory.txt" ] && mem=$(awk '{for (i = 1; i <= NF; i++) {split($i, kv, "="); v[kv[1]] = kv[2]}
      if (v["file"] > f) f = v["file"]; if (v["current"] - v["file"] > o) o = v["current"] - v["file"]}
      END {printf "%d\t%d", f, o}' "$raw/memory.txt")
  [ -n "$tps" ] && [ -n "$xacts" ] || die "could not parse $raw/pgbench.txt"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%b\n' "$aname" "$w" "$c" "$r" "$tps" "$lat" "$xacts" "$io" "$pgss" "$iow" "$mem" \
    >> "$out/results.tsv"
  echo "$(ts) $aname $w c=$c r=$r: tps=$tps lat=${lat}ms reads/xact=$(awk -v a="${io%%$'\t'*}" -v b="$xacts" 'BEGIN{printf "%.2f", b ? a / b : 0}') io_wait=${iow}%"
}

case ${1:-} in
init)
  DATA=${2:?datadir}; SCALE=${3:?scale}
  [ -e "$DATA/PG_VERSION" ] && die "$DATA is already initialized"
  $AS initdb -D "$DATA" -U "$PGUSER" --auth=trust >/dev/null
  echo "include_if_exists = 'aio_bench_arm.conf'" | $AS tee -a "$DATA/postgresql.conf" >/dev/null
  server_start "$DATA" "${INIT_CONF:-/dev/null}"
  echo "$(ts) loading scale $SCALE"
  sql -v scale="$SCALE" -f "$KIT/schema.sql"
  server_stop "$DATA"; echo "$(ts) loaded" ;;
bench)
  DATA=${2:?datadir}; OUT=${3:?outdir}; shift 3; [ $# -gt 0 ] || die "no arm files"
  for a in "$@"; do [ -f "$a" ] || die "no arm file $a"; done
  [ -e "$OUT/results.tsv" ] && die "$OUT/results.tsv exists; use a new outdir per bench run"
  mkdir -p "$OUT/scripts"
  server_start "$DATA" "$1"
  read -r NROWS NENTS < <(sql -F ' ' -c "SELECT nrows, ents FROM aio_bench_meta")
  sql -c "SELECT version()" > "$OUT/version.txt"; server_stop "$DATA"
  gen_scripts "$OUT/scripts" "$NROWS"
  for w in $WORKLOADS; do [ -f "$OUT/scripts/$w.sql" ] || die "unknown workload $w"; done
  cp "$KIT/base.conf" "$@" "$OUT/scripts/"
  printf 'arm\tworkload\tclients\trepeat\ttps\tlat_ms\txacts\treads\tread_ms\tcalls\tblks_read\tblks_hit\tio_wait_pct\tmem_file_max_mb\tmem_other_max_mb\n' > "$OUT/results.tsv"
  echo "$(ts) bench rows=$NROWS workloads='$WORKLOADS' clients='$CLIENTS' repeats=$REPEATS arms: $*"
  for r in $(seq 1 "$REPEATS"); do for w in $WORKLOADS; do for c in $CLIENTS; do for arm in "$@"; do
    measure "$DATA" "$arm" "$w" "$c" "$r" "$OUT"
  done; done; done; done
  echo "$(ts) AIO_BENCH_DONE" ;;
summary)
  OUT=${2:?outdir}
  awk -F'\t' '
    function med(s,   a, n, i, j, x) { n = split(s, a, " ")
      for (i = 2; i <= n; i++) { x = a[i]; for (j = i - 1; j >= 1 && a[j] + 0 > x + 0; j--) a[j + 1] = a[j]; a[j + 1] = x }
      return n % 2 ? a[(n + 1) / 2] : (a[n / 2] + a[n / 2 + 1]) / 2 }
    function cv(s,   a, n, i, m, v) { n = split(s, a, " "); if (n < 2) return 0
      for (i = 1; i <= n; i++) m += a[i]; m /= n; for (i = 1; i <= n; i++) v += (a[i] - m) ^ 2
      return m ? 100 * sqrt(v / (n - 1)) / m : 0 }
    NR == 1 { next }
    { if (!($1 in seen)) { seen[$1] = 1; arms[++na] = $1 }
      g = $2 SUBSEP $3; if (!(g in gseen)) { gseen[g] = 1; grp[++ng] = g }
      k = g SUBSEP $1; tps[k] = tps[k] " " $5; lat[k] = lat[k] " " $6
      rpx[k] = rpx[k] " " ($7 ? $8 / $7 : 0); iow[k] = iow[k] " " $13; fil[k] = fil[k] " " ($14 + 0); n[k]++ }
    END { printf "%-11s %4s %-16s %2s %10s %6s %9s %10s %7s %8s %8s\n", "workload", "c", "arm", "n", "tps", "cv%", "lat_ms", "reads/xact", "io_wt%", "cache_gb", "vs_" arms[1]
      for (i = 1; i <= ng; i++) { split(grp[i], gk, SUBSEP); base = med(tps[grp[i] SUBSEP arms[1]])
        for (j = 1; j <= na; j++) { k = grp[i] SUBSEP arms[j]; if (!(k in n)) continue
          t = med(tps[k]); printf "%-11s %4s %-16s %2d %10.1f %6.1f %9.3f %10.2f %7.1f %8.1f %7.2fx\n", gk[1], gk[2], arms[j], n[k],
            t, cv(tps[k]), med(lat[k]), med(rpx[k]), med(iow[k]), med(fil[k]) / 1024, base ? t / base : 0 } } }' "$OUT/results.tsv" ;;
*) sed -n '2,32p' "$0" >&2; exit 1 ;;
esac
