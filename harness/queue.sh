#!/bin/bash
# Runs a list of benchmark or integrity-suite invocations one after another, for the runs a matrix
# does not cover (a rerun of some workloads, the guest workloads, a track's rows in a chosen
# order).  A failed invocation is recorded and the queue goes on.
#
#   harness/queue.sh <queue-file>
#
# One invocation per line: [NAME=value...] <suite> <track> <row> <N> [workload...]
# ('#' starts a comment).  <suite> is bench (bench/cmpbench/cmpbench.sh) or integrity
# (integrity/suite.sh).  The NAME=value words are the environment of that invocation only (e.g.
# CMPBENCH_NODES=test13,test14,test15,test16).  A line "run <script> [args...]" runs a helper
# instead and stops the queue if it fails: a bare name is one of harness/'s (e.g. wait_fstrim.sh),
# a path is taken from the top of the tree (e.g. bench/cmpbench/pve_upgrade.sh).
# The file is read once at the start, so it can be edited while this runs without changing this
# run.
#
# Env: CMPBENCH_REPS is passed through only when set.  Unset, cmpbench.sh runs each workload
#      once except those in report.py RUNS (fio-own-buf: 3, reported by their mean); forcing
#      it to 1 here ran fio-own-buf once, which is not a result of it.

set -u
H="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
REPO="$(cd "$H/.." && pwd)"
Q="${1:?usage: queue.sh <queue-file>}"
mapfile -t LINES < <(sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "$Q")

for ln in "${LINES[@]}"; do
    read -r -a a <<<"$ln"
    if [ "${a[0]}" = run ]; then
        case "${a[1]}" in */*) s="$REPO/${a[1]}" ;; *) s="$H/${a[1]}" ;; esac
        echo "QUEUE $(date -u +%FT%TZ) run ${a[*]:1}"
        "$s" "${a[@]:2}"; rc=$?
        echo "QUEUE $(date -u +%FT%TZ) run ${a[1]} rc=$rc"
        [ "$rc" = 0 ] || { echo "QUEUE_STOPPED: ${a[1]} failed"; exit 1; }
        continue
    fi
    envs=()
    while [ "${#a[@]}" -gt 0 ] && [[ "${a[0]}" =~ ^[A-Z_][A-Z0-9_]*= ]]; do envs+=("${a[0]}"); a=("${a[@]:1}"); done
    case "${a[0]:-}" in
        bench)     drv="$REPO/bench/cmpbench/cmpbench.sh" ;;
        integrity) drv="$REPO/integrity/suite.sh" ;;
        *) echo "QUEUE_STOPPED: '$ln' names no suite (bench or integrity) before its track"; exit 1 ;;
    esac
    env "${envs[@]}" "$drv" "${a[@]:1}"; rc=$?
    echo "MATRIX $(date -u +%FT%TZ) ${envs[*]} ${a[*]} rc=$rc"
done
echo "MATRIX_DONE $(date -u +%FT%TZ)"
