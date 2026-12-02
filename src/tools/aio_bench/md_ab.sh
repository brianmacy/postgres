#!/usr/bin/env bash
# md_ab.sh -- compare builds on one cluster: each build measures in turn, in an order rotated by one each
# repeat, every measurement starting from a server restart.
#
#   md_ab.sh init <workdir> <scale> <bindir>
#   md_ab.sh bench <workdir> <config> <name>=<bindir> <name>=<bindir> ...
#   md_ab.sh summary <workdir> <name> <name> ...
#
# init loads <workdir>/data with INIT_XDB=1 (a second u table in database aio_bench_x, for update_xdb) using
# the build in <bindir>; the builds compared must share its catalog version and segment size.  bench writes
# one aio_bench.sh output directory per build and repeat (<workdir>/<name>_r<i>); summary merges each build's
# repeats and runs aio_bench.sh summary on the merged directories, the first name being the baseline.
#
# Defaults: WORKLOADS=update_xdb CLIENTS="8 64" REPEATS=5 FREEZE=1 DURATION=120 WARMUP=30; other aio_bench.sh
# settings pass through.  The comparison is of CPU, so keep the data in memory (tmpfs, or a page cache large
# enough to hold it) and set PRE_MEASURE_CMD=true unless the data must be evicted between measurements.
set -euo pipefail
KIT=$(cd "$(dirname "$0")" && pwd)
die() { echo "FATAL: $*" >&2; exit 1; }
export WORKLOADS=${WORKLOADS:-update_xdb} CLIENTS=${CLIENTS:-"8 64"} FREEZE=${FREEZE:-1}
export DURATION=${DURATION:-120} WARMUP=${WARMUP:-30}
REPEATS=${REPEATS:-5}

case ${1:-} in
init)
  W=${2:?workdir}; SCALE=${3:?scale}; BIN=${4:?bindir}
  [ -x "$BIN/postgres" ] || die "no postgres in $BIN"
  mkdir -p "$W"
  PATH=$BIN:$PATH INIT_XDB=1 "$KIT/aio_bench.sh" init "$W/data" "$SCALE" ;;
bench)
  W=${2:?workdir}; CONF=$(realpath "${3:?config}"); shift 3
  [ $# -ge 2 ] || die "need at least two <name>=<bindir>"
  names=(); declare -A BIN
  for a in "$@"; do
    n=${a%%=*}; b=${a#*=}
    [[ $n =~ ^[A-Za-z0-9_-]+$ && $a == *=* ]] || die "bad build $a (want name=bindir)"
    [ -x "$b/postgres" ] || die "no postgres in $b"
    names+=("$n"); BIN[$n]=$b
  done
  for i in $(seq 1 "$REPEATS"); do
    k=$(((i - 1) % ${#names[@]}))
    for n in "${names[@]:k}" "${names[@]:0:k}"; do
      echo "=== $(date '+%F %T') $n repeat $i"
      PATH=${BIN[$n]}:$PATH REPEATS=1 "$KIT/aio_bench.sh" bench "$W/data" "$W/${n}_r$i" "$CONF"
    done
  done ;;
summary)
  W=${2:?workdir}; shift 2; [ $# -ge 1 ] || die "no build names"
  M=$(mktemp -d); trap 'rm -rf "$M"' EXIT
  dirs=()
  for n in "$@"; do
    fs=("$W/${n}"_r*/results.tsv); [ -f "${fs[0]}" ] || die "no results for $n in $W"
    mkdir "$M/$n"; dirs+=("$M/$n")
    { head -1 "${fs[0]}"; for f in "${fs[@]}"; do tail -n +2 "$f"; done; } > "$M/$n/results.tsv"
  done
  "$KIT/aio_bench.sh" summary "${dirs[@]}" ;;
*) sed -n '2,/^set -euo/p' "$0" | sed '$d' >&2; exit 1 ;;
esac
