#!/bin/bash
# iotrace_regrade.sh — set a finished path-flap lap's late finishes against the
# target's own log, for laps that ran before tests/dir_reuse_path_flap.sh kept
# that log itself.
#
# Usage: tools/iotrace_regrade.sh <flap evidence dir> [<flap evidence dir> ...]
#
# WHY.  The lap's 'late_execs' was every rise of the muted session's
# write_cmd_count at the target.  That count also rises for a write the target
# ABORTED when the session's connection closed (it was still waiting for its
# data and never executed); tests/iotrace_late_writes.py's header has the code
# path and the measurement.  The host's kernel log names each such close and
# abort, and each late write the target refused with RESERVATION CONFLICT.
#
# WHAT IT DOES, per directory: writes <dir>/host_scst.txt from the host's
# journal for the lap's own window (the row's start.stamp to its 'log' file's
# last write, plus 5 s) unless the lap already kept one, then runs the analysis
# into <dir>/iotrace_late_hostlog.txt.  The lap's own iotrace_late.txt is left
# as it was written: it is the record of what the lap printed.
#
# It refuses a directory whose window the journal no longer covers (no scst
# line at all in the window): an empty log would read as "nothing was aborted,
# nothing was refused", which is a different statement.
#
# Each journal read is one bounded call (30 s: the 90 minutes around a lap are
# a few thousand kernel lines).
set -u
cd "$(dirname "$0")/.." || exit 2
[ $# -ge 1 ] || { sed -n '2,8p' "$0" >&2; exit 2; }
rc=0
for d in "$@"; do
    d=${d%/}
    if [ ! -r "$d/cuts.txt" ] || [ ! -e "$d/start.stamp" ] || [ ! -e "$d/log" ]; then
        echo "REGRADE $d: not a flap evidence directory (cuts.txt, start.stamp, log)"; rc=1; continue
    fi
    if [ ! -s "$d/host_scst.txt" ]; then
        t0=$(stat -c %Y "$d/start.stamp"); t1=$(( $(stat -c %Y "$d/log") + 5 ))
        timeout 30 journalctl -k -o short-unix --no-pager --since "@$t0" --until "@$t1" 2>/dev/null |
            grep -a -E 'scst|close_conn' > "$d/host_scst.txt.tmp"
        if [ ! -s "$d/host_scst.txt.tmp" ]; then
            rm -f "$d/host_scst.txt.tmp"
            echo "REGRADE $d: the journal has no scst line between @$t0 and @$t1; not regraded"; rc=1; continue
        fi
        mv "$d/host_scst.txt.tmp" "$d/host_scst.txt"
    fi
    late=$(awk '$1 == "ZOMBIE" { for (i = 2; i <= NF; i++) if ($i ~ /^late_after_s=/) { sub(/^late_after_s=/, "", $i); print $i } }' "$d/late.txt" 2>/dev/null | tail -1)
    python3 tests/iotrace_late_writes.py "$d" "${late:-7}" > "$d/iotrace_late_hostlog.txt" 2>&1
    echo "REGRADE $d: was [$(grep -a '^IOTRACE ' "$d/iotrace_late.txt" 2>/dev/null | tail -1)] now [$(grep -a '^IOTRACE ' "$d/iotrace_late_hostlog.txt" | tail -1)] host_lines=$(wc -l < "$d/host_scst.txt")"
done
exit $rc
