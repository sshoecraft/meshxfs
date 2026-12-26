#!/bin/bash
# Exit 0 once a 32-node dir_reuse_coherency row has been kept whose kernel logs carry
# the suite's end-of-row held-check counter line (mxfs-drc-HELDCHK), so that
# tests/held_check_census.py has a denominator to read; exit 1 until then.
#
# Answers at once: it lists one directory level of the evidence store (never a
# recursive read of it: the store shares the rig's drive) and decompresses at most
# one kernel log per candidate run.  The line is written at the row's end, so it is
# in the kept ring whenever the ring holds the row's end at all.
#
# Usage: tests/drc32_heldchk_row_ready.sh [since]   (since: a date -d string, default
#        2026-11-18 14:00 UTC, when the suite began writing the line)
EVID=/mxfs/evidence
# ISO 8601 (find here is bfs, which refuses '2026-11-18 14:00 UTC')
SINCE=${1:-2026-11-18T14:00:00Z}
for d in $(find "$EVID" -mindepth 1 -maxdepth 1 -type d -name 'run_dir_reuse_coherency_*' -newermt "$SINCE" 2>/dev/null | sort); do
    set -- "$d"/kernlog_*.gz
    [ -e "$1" ] || continue
    [ $# -ge 32 ] || continue
    if timeout 60 zcat -f -- "$1" 2>/dev/null | grep -a -q 'mxfs-drc-HELDCHK '; then
        echo "$d"
        exit 0
    fi
done
exit 1
