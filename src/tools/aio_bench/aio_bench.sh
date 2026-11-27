#!/usr/bin/env bash
# aio_bench.sh -- pgbench workloads for comparing direct IO + AIO with buffered IO (the kernel page cache)
# on index-heavy OLTP reads and inserts.  Needs initdb, pg_ctl, psql and pgbench of the build under test in PATH.
#
#   aio_bench.sh init    <datadir> <scale>             initdb + load (scale = millions of rows per table)
#   aio_bench.sh bench   <datadir> <outdir> <config>...  measure every workload x clients x config, REPEATS times
#   aio_bench.sh summary <outdir>...                   median, CV and ratio to the first config; several outdirs
#                                                      (one per build) are compared as <outdir>/<config>
#
# Each config is a postgresql.conf fragment appended to base.conf (see configs/).  Configs are interleaved -- for
# each repeat, workload and client count, every config runs back to back, in an order rotated by one each
# repeat -- so drift and table growth (insert) hit all configs alike.  Every measurement restarts the server, runs PRE_MEASURE_CMD before the start (set it to
# drop the page cache when comparing with buffered IO), warms up for WARMUP seconds, resets statistics and
# runs pgbench for DURATION seconds.
#
# Compare configs under the same memory budget: run under a cgroup memory limit (shared_buffers and the page
# cache are both charged to it), and use a data set several times larger than the budget.  When this process's
# cgroup v2 memory.stat is readable,
# each measurement records the peak page-cache-plus-shared-memory ("file", which includes shared_buffers) and the
# peak of everything else, so equal cache sizes across configs can be checked rather than assumed.
#
# Workloads (WORKLOADS; NKEYS keys per statement, uniform random):
#   saop_ios    SELECT count(*) FROM t WHERE id = ANY (ARRAY[k1..kN])   index-only: index pages only
#   saop_heap   SELECT sum(length(pad)) ... same keys                   index + heap
#   rowin       SELECT .. FROM pairs WHERE (a, b) IN ((a1,b1)..)        row IN list on a 3-column index
#   point       N statements SELECT pad FROM t WHERE id = k_i           the same keys, one per statement
#   point_pipe  point inside \startpipeline .. \endpipeline             fewer round trips, same server work
#   chain       j1 -> j2 -> j3 nested-loop join, LIMIT 1                three dependent index probes
#   insert      INSERT INTO ins VALUES (INS_ROWS rows) ON CONFLICT DO NOTHING   two btrees per row
#   update      UPD_ROWS single-row HOT updates of u (autocommit)       write path: one random dirty page per row
#
# Write workloads (WRITE_WORKLOADS, default "update") also append base_write.conf, so checkpoints happen inside
# the measured period.  Every measurement records relation writes by process (MB), the background writer's
# cleaned buffers and LRU-limit stops (maxwritten_clean), completed checkpoints, and the CPU seconds of the
# background writer and checkpointer.  The checkpointer reports its IO statistics in batches, so use
# DURATION of several checkpoint_timeouts when comparing who writes.
set -euo pipefail
KIT=$(cd "$(dirname "$0")" && pwd)
SOCK=${SOCKDIR:-/tmp}
export PGHOST=$SOCK PGPORT=${PGPORT:-5499} PGUSER=${PGUSER:-postgres} PGDATABASE=postgres
WORKLOADS=${WORKLOADS:-"saop_ios saop_heap rowin point point_pipe chain insert"}
WRITE_WORKLOADS=${WRITE_WORKLOADS:-update}; UPD_ROWS=${UPD_ROWS:-10}
CLIENTS=${CLIENTS:-"1 8 64"}; DURATION=${DURATION:-120}; WARMUP=${WARMUP:-30}; REPEATS=${REPEATS:-3}
NKEYS=${NKEYS:-50}; INS_ROWS=${INS_ROWS:-12}; MODE=${MODE:-prepared}

ts() { date '+%F %T'; }
die() { echo "FATAL: $*" >&2; exit 1; }
sql() { psql -X -q -At -v ON_ERROR_STOP=1 "$@"; }
CG=/sys/fs/cgroup$(awk -F: '$1 == "0" { print $3 }' /proc/self/cgroup 2>/dev/null || true)
[ -r "$CG/memory.stat" ] && [ -r "$CG/memory.current" ] || CG=''

server_start() {  # <datadir> <config> [extra.conf]
  grep -qx "include_if_exists = 'aio_bench.conf'" "$1/postgresql.conf" \
    || die "$1/postgresql.conf does not include aio_bench.conf; was it initialized by this kit?"
  { cat "$KIT/base.conf" "$2" ${3:+"$3"}; echo "port = $PGPORT"; echo "unix_socket_directories = '$SOCK'"; } \
    > "$1/aio_bench.conf"
  pg_ctl -D "$1" -l "$1/aio_bench_server.log" -w -t 600 start >/dev/null \
    || { tail -20 "$1/aio_bench_server.log" >&2; die "server did not start with $2"; }
}
server_stop() { pg_ctl -D "$1" -w -t 600 -m fast stop >/dev/null; }

# Literal keys for EXPLAIN (pgbench variables cannot be used there)
lit_keys() { awk -v n="$1" -v max="$2" -v seed="$3" 'BEGIN { srand(seed); for (i = 1; i <= n; i++)
  printf "%d\n", 1 + int(rand() * max) }'; }

gen_scripts() {  # <dir> <nrows>: one pgbench script and (where useful) one literal EXPLAIN query per workload
  local d=$1 n=$2 i g keys='' setk='' setrow='' pairs='' lkeys lpairs=''
  for i in $(seq 1 "$NKEYS"); do
    setk+="\\set k$i random(1, :nrows)"$'\n'
    setrow+="\\set g$i random(1, :nrows)"$'\n'"\\set a$i (:g$i * 2654435761) % 4294967311"$'\n'"\\set b$i :g$i % 20 + 1"$'\n'
    keys+="${keys:+, }:k$i"; pairs+="${pairs:+, }(:a$i, :b$i)"
  done
  lkeys=$(lit_keys "$NKEYS" "$n" 1 | paste -sd, -)
  for g in $(lit_keys "$NKEYS" "$n" 2); do lpairs+="${lpairs:+, }($((g * 2654435761 % 4294967311)), $((g % 20 + 1)))"; done
  printf '%sSELECT count(*) FROM t WHERE id = ANY (ARRAY[%s]::int8[]);\n' "$setk" "$keys" > "$d/saop_ios.sql"
  printf '%sSELECT sum(length(pad)) FROM t WHERE id = ANY (ARRAY[%s]::int8[]);\n' "$setk" "$keys" > "$d/saop_heap.sql"
  printf '%sSELECT sum(length(pad)) FROM pairs WHERE (a, b) IN (%s);\n' "$setrow" "$pairs" > "$d/rowin.sql"
  echo "SELECT count(*) FROM t WHERE id = ANY ('{$lkeys}'::int8[])" > "$d/saop_ios.explain"
  echo "SELECT sum(length(pad)) FROM t WHERE id = ANY ('{$lkeys}'::int8[])" > "$d/saop_heap.explain"
  echo "SELECT sum(length(pad)) FROM pairs WHERE (a, b) IN ($lpairs)" > "$d/rowin.explain"
  { printf '%s' "$setk"; for i in $(seq 1 "$NKEYS"); do echo "SELECT pad FROM t WHERE id = :k$i;"; done; } > "$d/point.sql"
  { printf '%s\\startpipeline\n' "$setk"; for i in $(seq 1 "$NKEYS"); do echo "SELECT pad FROM t WHERE id = :k$i;"; done
    echo '\endpipeline'; } > "$d/point_pipe.sql"
  echo "SELECT pad FROM t WHERE id = ${lkeys%%,*}" > "$d/point.explain"
  # the same statements with parameters, for explain() in prepared mode
  local ph='' rph='' typ='' rtyp=''
  for i in $(seq 1 "$NKEYS"); do
    ph+="${ph:+, }\$$i"; typ+="${typ:+, }int8"
    rph+="${rph:+, }(\$$((2 * i - 1)), \$$((2 * i)))"; rtyp+="${rtyp:+, }int8, int4"
  done
  echo "PREPARE q($typ) AS SELECT count(*) FROM t WHERE id = ANY (ARRAY[$ph]::int8[])" > "$d/saop_ios.prepare"
  echo "PREPARE q($typ) AS SELECT sum(length(pad)) FROM t WHERE id = ANY (ARRAY[$ph]::int8[])" > "$d/saop_heap.prepare"
  echo "PREPARE q($rtyp) AS SELECT sum(length(pad)) FROM pairs WHERE (a, b) IN ($rph)" > "$d/rowin.prepare"
  echo 'PREPARE q(int8) AS SELECT pad FROM t WHERE id = $1' > "$d/point.prepare"
  echo "PREPARE q(int8) AS $(chain_query '$1')" > "$d/chain.prepare"
  echo "$lkeys" | tee "$d/saop_ios.args" > "$d/saop_heap.args"
  echo "${lpairs//[()]/}" > "$d/rowin.args"
  echo "${lkeys%%,*}" > "$d/point.args"
  echo $(( ${lkeys%%,*} % (n / 3) + 1 )) > "$d/chain.args"
  { echo '\set grp random(1, :ngroups)'; echo "$(chain_query :grp);"; } > "$d/chain.sql"
  chain_query $(( ${lkeys%%,*} % (n / 3) + 1 )) > "$d/chain.explain"
  { echo '\set e random(1, 4294967310)'
    for i in $(seq 1 "$INS_ROWS"); do printf '\\set f%d random(1, :nrows)\n\\set t%d :f%d %% 20 + 1\n' "$i" "$i" "$i"; done
    printf 'INSERT INTO ins (e, f, t, pad) VALUES '
    for i in $(seq 1 "$INS_ROWS"); do printf '%s(:e, :f%d, :t%d, md5(:f%d::text))' "$([ "$i" = 1 ] || echo ', ')" "$i" "$i" "$i"; done
    echo ' ON CONFLICT DO NOTHING;'; } > "$d/insert.sql"
  { for i in $(seq 1 "$UPD_ROWS"); do echo "\\set u$i random(1, :nrows)"; done
    for i in $(seq 1 "$UPD_ROWS"); do echo "UPDATE u SET n = n + 1 WHERE id = :u$i;"; done; } > "$d/update.sql"
}

# EXPLAIN ANALYZE of the workload's statement with literal keys.  With MODE=prepared, the statement is prepared
# and executed five times first, so that the plan shown comes from the plan cache just as pgbench's does.
explain() {  # <scriptdir> <workload>
  local q opts='ANALYZE, BUFFERS, IO, TIMING OFF'
  sql -c "EXPLAIN ($opts) SELECT 1" >/dev/null 2>&1 || opts='ANALYZE, BUFFERS, TIMING OFF'
  if [ "$MODE" = prepared ] && [ -f "$1/$2.prepare" ]; then
    q="$(cat "$1/$2.prepare"); $(for i in 1 2 3 4 5; do printf 'EXECUTE q(%s); ' "$(cat "$1/$2.args")"; done)"
    sql -c '\o /dev/null' -c "$q" -c '\o' -c "EXPLAIN ($opts) EXECUTE q($(cat "$1/$2.args"))"
  else
    sql -c "EXPLAIN ($opts) $(cat "$1/$2.explain")"
  fi
}

chain_query() {  # <group>
  echo "SELECT 1 FROM j1 JOIN j2 ON j2.id = j1.id JOIN j3 ON j3.k = j2.k AND j3.src = j2.src WHERE j1.grp = $1 LIMIT 1"
}

proc_cpu() {  # <pid>...: utime + stime in clock ticks, one number per pid
  local p; for p; do if [ -r "/proc/$p/stat" ]; then sed 's/.*) //' "/proc/$p/stat" | awk '{print $12 + $13}'; else echo 0; fi
  done | paste -sd' ' -
}

measure() {  # <datadir> <config> <workload> <clients> <repeat> <outdir>
  local data=$1 conf=$2 w=$3 c=$4 r=$5 out=$6 cname raw vars
  cname=$(basename "$conf" .conf); raw="$out/raw/${cname}_${w}_c${c}_r${r}"; mkdir -p "$raw"
  vars=(-D nrows="$NROWS" -D ngroups="$NGROUPS")
  local extra=''; case " $WRITE_WORKLOADS " in *" $w "*) extra=$KIT/base_write.conf ;; esac
  if [ -n "${PRE_MEASURE_CMD:-}" ]; then sh -c "$PRE_MEASURE_CMD" || die "PRE_MEASURE_CMD failed"; fi
  server_start "$data" "$conf" "$extra"
  if [ "$WARMUP" -gt 0 ]; then
    pgbench -n -M "$MODE" -f "$out/scripts/$w.sql" "${vars[@]}" -c "$c" -j "$c" -T "$WARMUP" > "$raw/warmup.txt" 2>&1 \
      || { tail -5 "$raw/warmup.txt" >&2; die "pgbench warmup failed: $raw"; }
  fi
  sql -c "SELECT pg_stat_reset_shared('io'); SELECT pg_stat_reset_shared('bgwriter');
          SELECT pg_stat_reset_shared('checkpointer'); SELECT pg_stat_statements_reset();" >/dev/null
  local wpids cpu0 cpu1   # background writer, checkpointer
  wpids=$(sql -c "SELECT string_agg(pid::text, ' ' ORDER BY backend_type) FROM pg_stat_activity
                  WHERE backend_type IN ('background writer', 'checkpointer')")
  cpu0=$(proc_cpu $wpids)
  { while :; do sql -c "SELECT coalesce(wait_event_type, 'CPU') || ':' || coalesce(wait_event, '-')
      FROM pg_stat_activity WHERE backend_type = 'client backend' AND state = 'active' AND pid <> pg_backend_pid()" || true
      sleep 1; done; } > "$raw/waits.txt" 2>/dev/null &
  local wpid=$! mpid=''; SAMPLERS=$wpid
  if [ -n "$CG" ]; then
    { while :; do awk '$1 == "file" || $1 == "anon" || $1 == "shmem" {printf "%s=%d ", $1, $2 / 1048576}' \
        "$CG/memory.stat"; echo "current=$(($(cat "$CG/memory.current") / 1048576))"; sleep 5
      done; } > "$raw/memory.txt" 2>/dev/null &
    mpid=$!; SAMPLERS+=" $mpid"
  fi
  pgbench -n -M "$MODE" -f "$out/scripts/$w.sql" "${vars[@]}" -c "$c" -j "$c" -T "$DURATION" -P 10 -r > "$raw/pgbench.txt" 2>&1 \
    || { tail -5 "$raw/pgbench.txt" >&2; die "pgbench failed: $raw"; }
  cpu1=$(proc_cpu $wpids)
  kill $wpid $mpid 2>/dev/null || true; wait $wpid $mpid 2>/dev/null || true; SAMPLERS=''
  sleep 1   # exited backends have flushed their IO statistics
  sql -F $'\t' -c "SELECT backend_type, object, context, reads, read_time, writes, write_bytes, extends, hits, evictions
                   FROM pg_stat_io WHERE reads + writes + extends + hits > 0 ORDER BY reads DESC" > "$raw/pg_stat_io.txt"
  local io pgss wr
  wr=$(sql -F $'\t' -c "SELECT (SELECT concat_ws(E'\t',
            round(coalesce(sum(write_bytes) FILTER (WHERE backend_type = 'client backend'), 0) / 1048576),
            round(coalesce(sum(write_bytes) FILTER (WHERE backend_type = 'background writer'), 0) / 1048576),
            round(coalesce(sum(write_bytes) FILTER (WHERE backend_type = 'checkpointer'), 0) / 1048576),
            round(coalesce(sum(write_bytes) FILTER (WHERE backend_type = 'io worker'), 0) / 1048576))
          FROM pg_stat_io WHERE object = 'relation'),
         (SELECT concat_ws(E'\t', buffers_clean, maxwritten_clean) FROM pg_stat_bgwriter),
         (SELECT num_done FROM pg_stat_checkpointer)")
  wr+=$'\t'$(awk -v a="$cpu0" -v b="$cpu1" -v hz="$(getconf CLK_TCK)" 'BEGIN { split(a, x, " "); split(b, y, " ")
      printf "%.2f\t%.2f", (y[1] - x[1]) / hz, (y[2] - x[2]) / hz }')
  io=$(sql -F $'\t' -c "SELECT coalesce(sum(reads), 0), round(coalesce(sum(read_time), 0)) FROM pg_stat_io WHERE object = 'relation'")
  pgss=$(sql -F $'\t' -c "SELECT coalesce(sum(calls), 0), coalesce(sum(shared_blks_read), 0), coalesce(sum(shared_blks_hit), 0)
                         FROM pg_stat_statements WHERE query !~* 'pg_stat|pg_backend_pid'")
  if [ "$r" = 1 ] && [ -f "$out/scripts/$w.explain" ]; then explain "$out/scripts" "$w" > "$raw/explain.txt"; fi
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
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%b\t%s\n' "$cname" "$w" "$c" "$r" "$tps" "$lat" "$xacts" "$io" "$pgss" "$iow" "$mem" "$wr" \
    >> "$out/results.tsv"
  echo "$(ts) $cname $w c=$c r=$r: tps=$tps lat=${lat}ms reads/xact=$(awk -v a="${io%%$'\t'*}" -v b="$xacts" 'BEGIN{printf "%.2f", b ? a / b : 0}') io_wait=${iow}%"
}

cleanup() {  # on exit from bench, also after a failure: no sampler or server left running
  [ -z "$SAMPLERS" ] || kill $SAMPLERS 2>/dev/null || true
  if pg_ctl -D "$DATA" status >/dev/null 2>&1; then server_stop "$DATA" || true; fi
}

case ${1:-} in
init)
  DATA=${2:?datadir}; SCALE=${3:?scale}
  [ -e "$DATA/PG_VERSION" ] && die "$DATA is already initialized"
  initdb -D "$DATA" -U "$PGUSER" --auth=trust >/dev/null
  echo "include_if_exists = 'aio_bench.conf'" >> "$DATA/postgresql.conf"
  server_start "$DATA" "${INIT_CONF:-/dev/null}"
  echo "$(ts) loading scale $SCALE"
  sql -v scale="$SCALE" -f "$KIT/schema.sql"
  sql -v scale="$SCALE" -f "$KIT/schema_write.sql"
  server_stop "$DATA"; echo "$(ts) loaded" ;;
bench)
  DATA=${2:?datadir}; OUT=${3:?outdir}; shift 3; [ $# -gt 0 ] || die "no config files"
  for f in "$@"; do [ -f "$f" ] || die "no config file $f"; done
  [ -z "$(for f in "$@"; do basename "$f" .conf; done | sort | uniq -d)" ] || die "config file names must be unique"
  SAMPLERS=''; trap cleanup EXIT
  [ -e "$OUT/results.tsv" ] && die "$OUT/results.tsv exists; use a new outdir per bench run"
  mkdir -p "$OUT/scripts"
  server_start "$DATA" "$1"
  read -r NROWS NGROUPS < <(sql -F ' ' -c "SELECT nrows, ngroups FROM aio_bench_meta")
  { sql -c "SELECT version()"; echo; uname -a; cat /proc/cmdline 2>/dev/null; echo
    findmnt -no SOURCE,FSTYPE,OPTIONS -T "$DATA" 2>/dev/null; lsblk -o NAME,MODEL,ROTA,SIZE,SCHED 2>/dev/null; echo
    ldd "$(command -v postgres)" 2>/dev/null | grep -E 'uring|numa' || true; nproc; grep MemTotal /proc/meminfo 2>/dev/null
    echo; sql -c "SELECT name || ' = ' || setting FROM pg_settings WHERE source NOT IN ('default', 'override')"
  } > "$OUT/environment.txt"
  server_stop "$DATA"
  gen_scripts "$OUT/scripts" "$NROWS"
  for w in $WORKLOADS; do [ -f "$OUT/scripts/$w.sql" ] || die "unknown workload $w"; done
  cp "$KIT/base.conf" "$KIT/base_write.conf" "$@" "$OUT/scripts/"
  printf 'config\tworkload\tclients\trepeat\ttps\tlat_ms\txacts\treads\tread_ms\tcalls\tblks_read\tblks_hit\tio_wait_pct\tmem_file_max_mb\tmem_other_max_mb\twr_client_mb\twr_bgwriter_mb\twr_ckpt_mb\twr_ioworker_mb\tbgw_clean\tbgw_maxwritten\tckpt_done\tbgw_cpu_s\tckpt_cpu_s\n' > "$OUT/results.tsv"
  echo "$(ts) bench rows=$NROWS workloads='$WORKLOADS' clients='$CLIENTS' repeats=$REPEATS configs: $*"
  confs=("$@")
  for r in $(seq 1 "$REPEATS"); do for w in $WORKLOADS; do for c in $CLIENTS; do
    for j in "${!confs[@]}"; do
      measure "$DATA" "${confs[(j + r - 1) % ${#confs[@]}]}" "$w" "$c" "$r" "$OUT"
    done
  done; done; done
  echo "$(ts) bench done" ;;
summary)   # several outdirs (e.g. one per build) are merged, each config prefixed with its outdir's name
  shift; [ $# -gt 0 ] || die "no outdir"
  [ $# -eq 1 ] || [ -z "$(for o in "$@"; do basename "$o"; done | sort | uniq -d)" ] \
    || die "outdirs must have distinct names (they label the configs)"
  RES=$(mktemp); trap 'rm -f "$RES"' EXIT
  { head -1 "$1/results.tsv"
    for o in "$@"; do
      p=''; [ $# -gt 1 ] && p="$(basename "$o")/"
      tail -n +2 "$o/results.tsv" | awk -F'\t' -v OFS='\t' -v p="$p" '{ $1 = p $1; print }'
    done; } > "$RES"
  awk -F'\t' '
    function med(s,   a, n, i, j, x) { n = split(s, a, " ")
      for (i = 2; i <= n; i++) { x = a[i]; for (j = i - 1; j >= 1 && a[j] + 0 > x + 0; j--) a[j + 1] = a[j]; a[j + 1] = x }
      return n % 2 ? a[(n + 1) / 2] : (a[n / 2] + a[n / 2 + 1]) / 2 }
    function cv(s,   a, n, i, m, v) { n = split(s, a, " "); if (n < 2) return 0
      for (i = 1; i <= n; i++) m += a[i]; m /= n; for (i = 1; i <= n; i++) v += (a[i] - m) ^ 2
      return m ? 100 * sqrt(v / (n - 1)) / m : 0 }
    NR == 1 { next }
    { if (!($1 in seen)) { seen[$1] = 1; confs[++na] = $1 }
      g = $2 SUBSEP $3; if (!(g in gseen)) { gseen[g] = 1; grp[++ng] = g }
      k = g SUBSEP $1; tps[k] = tps[k] " " $5; lat[k] = lat[k] " " $6
      rpx[k] = rpx[k] " " ($7 ? $8 / $7 : 0); iow[k] = iow[k] " " $13; fil[k] = fil[k] " " ($14 + 0); n[k]++ }
    END { printf "%-11s %4s %-24s %2s %10s %6s %9s %10s %7s %8s %8s\n", "workload", "c", "config", "n", "tps", "cv%", "lat_ms", "reads/xact", "io_wt%", "cache_gb", "vs_" confs[1]
      for (i = 1; i <= ng; i++) { split(grp[i], gk, SUBSEP); base = med(tps[grp[i] SUBSEP confs[1]])
        for (j = 1; j <= na; j++) { k = grp[i] SUBSEP confs[j]; if (!(k in n)) continue
          t = med(tps[k]); printf "%-11s %4s %-24s %2d %10.1f %6.1f %9.3f %10.2f %7.1f %8.1f %7.2fx\n", gk[1], gk[2], confs[j], n[k],
            t, cv(tps[k]), med(lat[k]), med(rpx[k]), med(iow[k]), med(fil[k]) / 1024, base ? t / base : 0 } } }' "$RES"
  # Write path, per 1000 transactions: relation writes by process (MB), background-writer LRU-limit stops,
  # checkpoints completed in the run, writer CPU (ms).  Only rows that wrote anything.
  awk -F'\t' '
    function med(s,   a, n, i, j, x) { n = split(s, a, " ")
      for (i = 2; i <= n; i++) { x = a[i]; for (j = i - 1; j >= 1 && a[j] + 0 > x + 0; j--) a[j + 1] = a[j]; a[j + 1] = x }
      return n % 2 ? a[(n + 1) / 2] : (a[n / 2] + a[n / 2 + 1]) / 2 }
    NR == 1 || NF < 24 || $16 + $17 + $18 + $19 == 0 || !$7 { next }
    { g = $2 SUBSEP $3 SUBSEP $1; if (!(g in seen)) { seen[g] = 1; grp[++ng] = g }; kx = $7 / 1000
      cl[g] = cl[g] " " $16 / kx; bw[g] = bw[g] " " $17 / kx; ck[g] = ck[g] " " $18 / kx; iw[g] = iw[g] " " $19 / kx
      mx[g] = mx[g] " " $21; cd[g] = cd[g] " " $22; bc[g] = bc[g] " " 1000 * $23 / kx; cc[g] = cc[g] " " 1000 * $24 / kx }
    END { if (!ng) exit
      printf "\nwrite path (median; MB and CPU ms per 1000 xacts, lru_stops and ckpts per run)\n%-11s %4s %-24s %9s %9s %9s %9s %10s %6s %9s %9s\n", "workload", "c", "config",
        "client_mb", "bgw_mb", "ckpt_mb", "iow_mb", "lru_stops", "ckpts", "bgw_cpu", "ckpt_cpu"
      for (i = 1; i <= ng; i++) { g = grp[i]; split(g, gk, SUBSEP)
        printf "%-11s %4s %-24s %9.2f %9.2f %9.2f %9.2f %10d %6d %9.1f %9.1f\n", gk[1], gk[2], gk[3], med(cl[g]), med(bw[g]),
          med(ck[g]), med(iw[g]), med(mx[g]), med(cd[g]), med(bc[g]), med(cc[g]) } }' "$RES" ;;
*) sed -n '2,/^set -euo/p' "$0" | sed '$d' >&2; exit 1 ;;
esac
