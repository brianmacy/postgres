#!/usr/bin/env bash
# md_idle_fds.sh -- does a backend that wrote out another database's buffers and then sits idle keep that
# database's files open after DROP TABLE and DROP DATABASE, and for how long?
#
#   md_idle_fds.sh <workdir> <bindir> [idle seconds, default 300]
#
# Backend A runs pg_prewarm() of a table in database postgres that is larger than shared_buffers, so it
# writes out the dirty buffers of table t in database x that it evicts; then A sits idle.  The table (then the
# database) is dropped, and A's descriptors are counted from /proc at intervals: in total, in x's directory,
# and how many refer to deleted files.  The deleted files are empty (mdunlinkfork() truncates a segment before
# unlinking it), so what they hold is descriptors, not disk space.  Linux only.
set -euo pipefail
die() { echo "FATAL: $*" >&2; exit 1; }
W=$(realpath -m "${1:?workdir}"); BIN=${2:?bindir}; IDLE=${3:-300}
[ -x "$BIN/postgres" ] || die "no postgres in $BIN"
[ "$IDLE" -ge 160 ] || die "idle time must be at least 160 s"
[ ! -e "$W/data" ] || die "$W/data exists"
export PATH=$BIN:$PATH PGHOST=${SOCKDIR:-/tmp} PGPORT=${PGPORT:-5499} PGUSER=postgres
D=$W/data
q() { psql -X -At -q -v ON_ERROR_STOP=1 "$@"; }
mkdir -p "$W"
initdb -D "$D" -U postgres --auth=trust >/dev/null
pg_ctl -D "$D" -l "$W/server.log" -w start -o "-c port=$PGPORT -c listen_addresses= -k $PGHOST \
  -c shared_buffers=32MB -c bgwriter_lru_maxpages=0 -c checkpoint_timeout=1h -c max_wal_size=20GB \
  -c autovacuum=off -c fsync=off -c max_files_per_process=200000" >/dev/null
trap 'pg_ctl -D "$D" -w -m immediate stop >/dev/null 2>&1 || true' EXIT
q -c "CREATE EXTENSION pg_prewarm" \
  -c "CREATE TABLE e AS SELECT g AS id, repeat('x', 200) AS pad FROM generate_series(1, 400000) g"
idle_pid() {  # <application_name>
  local p
  for _ in $(seq 600); do
    p=$(q -c "SELECT pid FROM pg_stat_activity WHERE application_name = '$1' AND state = 'idle'
                AND query LIKE 'SELECT pg_prewarm%'")
    [ -n "$p" ] && { echo "$p"; return; }
    sleep 1
  done
  die "no idle backend $1"
}
fds() {  # <pid> <database oid>: "total, in x (deleted)"
  ls -l "/proc/$1/fd" 2>/dev/null | awk -v x="/base/$2/" 'NR > 1 { t++ } index($0, x) { n++; if (/\(deleted\)/) d++ }
    END { printf "%d fds, %d in database x (%d deleted)", t, n, d }'
}
for what in table database; do
  q -c "CREATE DATABASE x"
  q -d x -c "CREATE TABLE t AS SELECT g AS id, repeat('y', 200) AS pad FROM generate_series(1, 200000) g" \
    -c CHECKPOINT -c "UPDATE t SET pad = pad"
  xoid=$(q -c "SELECT oid FROM pg_database WHERE datname = 'x'")
  printf '%s\n' "SET application_name = 'idleA';" "SELECT pg_prewarm('e');" "\\! sleep $IDLE" "SELECT 1;" \
    | psql -X -At -q > "$W/idleA.out" 2>&1 &
  a=$(idle_pid idleA)
  echo "$what: A ($a) after writing out x's buffers: $(fds "$a" "$xoid")"
  if [ "$what" = table ]; then q -d x -c "DROP TABLE t"; else q -c "DROP DATABASE x"; fi
  t0=$(date +%s)
  for s in 2 30 120 $((IDLE - 20)); do
    sleep $((t0 + s - $(date +%s) > 0 ? t0 + s - $(date +%s) : 0))
    echo "$what: ${s} s after DROP ${what^^}: A has $(fds "$a" "$xoid")"
  done
  wait
  if [ "$what" = table ]; then q -c "DROP DATABASE x"; fi
done
