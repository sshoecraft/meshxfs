#!/bin/bash
# Collect wall-clock-aligned kernel logs from a set of nodes for incident
# forensics. Uses the journal with an explicit UTC --since so cross-node
# ordering is real (dmesg's seconds-since-boot differ per node uptime).
#
# Every boot in the window, not only the current one: `journalctl -k` implies
# -b, so on a node rebooted since the incident it returned nothing from the
# boot that had the incident -- the lines that mattered most.  The kernel
# transport match reads the same messages from every boot the node's
# persistent journal kept; <node>.boots lists those boots, so an empty capture
# from a node whose journal is not persistent says so.
#
# Usage: collect_incident_dmesg.sh <outdir> <since-utc "YYYY-MM-DD HH:MM:SS"> <node>...
# Env:   UNTIL  the window's end, UTC, "YYYY-MM-DD HH:MM:SS" or YYYY-MM-DDTHH:MM:SS
#               (default: now).  The T form has no space, so a lap-queue line can
#               set it: the queue reads its leading VAR=value words split on blanks.
# Output: <outdir>/<node>.klog, .err, .rc (the ssh's exit status), .boots
set -u
cd "$(dirname "$0")/.."
OUT=$1; SINCE=$2; shift 2
UNTIL=${UNTIL:-}
UNTIL=${UNTIL/T/ }
mkdir -p "$OUT"
for n in "$@"; do
    (
        timeout 60 tools/mxfs_sshpass.sh "$n" \
            "journalctl _TRANSPORT=kernel --utc --since '$SINCE' ${UNTIL:+--until '$UNTIL'} -o short-iso --no-pager" \
            > "$OUT/$n.klog" 2>"$OUT/$n.err" < /dev/null
        rc=$?
        echo "$rc" > "$OUT/$n.rc"
        timeout 30 tools/mxfs_sshpass.sh "$n" "journalctl --list-boots --no-pager | tail -4" \
            > "$OUT/$n.boots" 2>&1 < /dev/null
        echo "$n: rc=$rc $(wc -l < "$OUT/$n.klog") lines, $(grep -c -E '^ *-?[0-9]+ ' "$OUT/$n.boots") boot(s) listed"
    ) &
done
wait
echo "collected into $OUT"
