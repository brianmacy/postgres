#!/usr/bin/env bash
# md_evict_order.sh -- the cost of opening many segments of one relation in one transaction, in random order
# and in block order.  One backend in database postgres writes out N dirty buffers of table z in database x
# with pg_buffercache_evict(); z has one row per page, so with 1-block segments (--with-segsize-blocks=1) every
# buffer is in its own segment.  Reports the statement's wall-clock time and the backend's user and system CPU.
#
#   md_evict_order.sh <workdir> <N> <name>=<bindir> <name>=<bindir> ...
#
# The first build creates the base cluster (<workdir>/base, reused if present); every measurement copies it,
# dirties every page of z with one UPDATE, and evicts from a new backend.  Three repeats, builds rotated.
# Results in <workdir>/results.tsv.  Needs pg_buffercache, and about N * 8 kB * 3 of space in <workdir>.
set -euo pipefail
die() { echo "FATAL: $*" >&2; exit 1; }
W=$(realpath -m "${1:?workdir}"); N=${2:?N}; shift 2
[ $# -ge 1 ] || die "no builds"
names=(); declare -A BIN
for a in "$@"; do
  n=${a%%=*}; b=${a#*=}
  [[ $n =~ ^[A-Za-z0-9_-]+$ && $a == *=* ]] || die "bad build $a (want name=bindir)"
  [ -x "$b/postgres" ] || die "no postgres in $b"
  names+=("$n"); BIN[$n]=$b
done
PORT=${PGPORT:-5499}; SOCK=${SOCKDIR:-/tmp}
export PGHOST=$SOCK PGPORT=$PORT PGUSER=postgres
P() { psql -X -q -At -v ON_ERROR_STOP=1 "$@"; }
start() { pg_ctl -D "$W/run" -l "$W/run.log" -w -t 600 -o "-c port=$PORT -c listen_addresses= -k $SOCK \
  -c autovacuum=off -c shared_buffers=2GB -c bgwriter_lru_maxpages=0 -c checkpoint_timeout=1d \
  -c max_wal_size=100GB" start >/dev/null; }
stop() { pg_ctl -D "$W/run" -w -m fast stop >/dev/null; }
mkdir -p "$W"
if [ ! -d "$W/base" ]; then
  PATH=${BIN[${names[0]}]}:$PATH
  initdb -U postgres -D "$W/run" >/dev/null; start
  P -d postgres -c 'CREATE DATABASE x' -c 'CREATE EXTENSION pg_buffercache'
  P -d x -c 'CREATE TABLE z (a int, b text) WITH (fillfactor = 10, autovacuum_enabled = off)' \
    -c 'ALTER TABLE z ALTER b SET STORAGE plain' \
    -c "INSERT INTO z SELECT g, repeat('x', 600) FROM generate_series(1, $N) g" -c 'VACUUM FREEZE z' -c CHECKPOINT
  echo "z: $(P -d x -c "SELECT pg_relation_size('z') / current_setting('block_size')::int") pages"
  stop; mv "$W/run" "$W/base"
fi
TK=$(getconf CLK_TCK)
printf 'build\torder\trepeat\tflushed\tms\tuser_ms\tsys_ms\n' > "$W/results.tsv"
for i in 1 2 3; do
  k=$(((i - 1) % ${#names[@]}))
  for n in "${names[@]:k}" "${names[@]:0:k}"; do for o in "random()" relblocknumber; do
    PATH=${BIN[$n]}:$PATH
    rm -rf "$W/run"; cp -a "$W/base" "$W/run"; start
    P -d x -c 'UPDATE z SET a = a + 1' >/dev/null
    out=$(P -d postgres <<SQL
SELECT oid AS xoid FROM pg_database WHERE datname = 'x' \gset
\c x
SELECT pg_relation_filenode('z') AS zfn \gset
\c postgres
SELECT setseed(0.42) \gset
SELECT pg_backend_pid() AS pid \gset
\setenv BPID :pid
\! awk '{ print \$14, \$15 }' /proc/\$BPID/stat > $W/t0
SELECT extract(epoch FROM clock_timestamp()) AS t0 \gset
SELECT count(*) FILTER (WHERE e.buffer_flushed) AS flushed
  FROM (SELECT bufferid FROM pg_buffercache
         WHERE reldatabase = :xoid AND relfilenode = :zfn AND relforknumber = 0 AND isdirty
         ORDER BY $o) s, LATERAL pg_buffercache_evict(s.bufferid) e \gset
SELECT round((extract(epoch FROM clock_timestamp()) - :t0) * 1000) AS ms \gset
\! awk '{ print \$14, \$15 }' /proc/\$BPID/stat > $W/t1
\echo :flushed :ms
\! cat $W/t0 $W/t1
SQL
)
    read -r flushed ms u0 s0 u1 s1 <<< "${out//$'\n'/ }"
    stop; rm -rf "$W/run"
    ord=${o%()}
    line="$n	$ord	$i	$flushed	$ms	$((1000 * (u1 - u0) / TK))	$((1000 * (s1 - s0) / TK))"
    echo "$line" >> "$W/results.tsv"; echo "$line"
  done; done
done
