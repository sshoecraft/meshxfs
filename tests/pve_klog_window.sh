#!/bin/bash
# pve_klog_window.sh — save PVE hosts' kernel logs between two times, across
# boots, and count the lines a lap's integrity rule reads.  For laps whose
# harness ends before it collects the kernel log: tests/pve_pair_failover.sh's
# withdraw steps exit at a failed rejoin before their collect, so a control lap
# that reproduced its defect kept no kernel log (lapq_rjr1 laps 5 and 10).  The
# nested and physical PVE hosts keep a persistent journal (the pair harness
# reads 'journalctl -b -1' there), so the window can be read after later boots.
#
# Usage: tests/pve_klog_window.sh <label> <since> <until> [<host>...]
#   <since>/<until>: UTC, 2026-11-06T11:43:26 (the T form needs no quoting on a
#   tests/lap_queue.sh line, whose tools split on spaces; it is turned into the
#   form journalctl takes)
#   <host>...: the hosts' addresses; none from a lap queue with '#@pool 2 <role>'
#   reads the queue's pair (tests/lib/pvepair.sh pvepair_resolve), the way a lab
#   VM is named: through the VM pool, never typed
#   UNITS=<pattern>[,<pattern>...]: also save each host's journal of those units
#   (journalctl -u, which takes glob patterns, e.g. 'mxfs-drbd*') for the same
#   window, to /mxfs/evidence/klogwin_<label>_<host>_units.txt
# Writes /mxfs/evidence/klogwin_<label>_<host>.txt per host and prints one line
# per host:
#   KLOGWIN label= host= lines= bug= oops= blocked= corruption= internal= ioerr= rc= file=
#   KLOGWIN-UNITS label= host= units= lines= rc= file=   (with UNITS)
# lines=0 for a window the host has a journal for is a finding to read, not a
# clean result: the journal may not reach back that far.  Exit 0 when every
# host answered, 1 otherwise.  Each read is bounded at 60 s.
set -u
LABEL=${1:?label}
SINCE=${2:?since (UTC)}
UNTIL=${3:?until (UTC)}
SINCE=${SINCE/T/ }; UNTIL=${UNTIL/T/ }
shift 3
cd "$(dirname "$0")/.." || exit 2
if [ $# -eq 0 ]; then
    . tools/mxfs_lab.sh
    . tests/lib/pvepair.sh
    [ -n "${MXFS_POOL_NODES:-}" ] || { echo "usage: tests/pve_klog_window.sh <label> <since> <until> <host>... (or no host, from a lap queue with '#@pool 2 <role>')" >&2; exit 2; }
    pvepair_resolve pve_klog_window || exit 2
    set -- $PVE_PAIR
fi
UNITS=${UNITS:-}
rc_all=0
for h in "$@"; do
    f=/mxfs/evidence/klogwin_${LABEL}_$h.txt
    # _TRANSPORT=kernel, not -k: -k implies -b (this boot only), so a window
    # from before the host's last power-cycle read '-- No entries --' (lapq_dhr3
    # lines 2-3, both hosts, after the line-1 power-up)
    timeout 60 tools/mxfs_sshpass.sh "$h" "journalctl _TRANSPORT=kernel --no-pager -o short-iso-precise --since '$SINCE UTC' --until '$UNTIL UTC'" 2>/dev/null \
        | grep -av -E '^Warning:' > "$f"
    rc=${PIPESTATUS[0]}
    [ "$rc" = 0 ] || rc_all=1
    c() { grep -a -c -F "$1" "$f"; }
    grep -aq -- '-- No entries --' "$f" && echo "KLOGWIN label=$LABEL host=$h NO-ENTRIES: the host's journal holds no kernel line in the window (not a clean result)"
    echo "KLOGWIN label=$LABEL host=$h lines=$(grep -a -c . "$f") bug=$(c 'BUG:') oops=$(c 'Oops') blocked=$(c 'blocked for more than') corruption=$(grep -a -c -E 'Corruption of|Corruption detected' "$f") internal=$(c 'Internal error') ioerr=$(c 'I/O error') rc=$rc file=$f"
    if [ -n "$UNITS" ]; then
        uf=/mxfs/evidence/klogwin_${LABEL}_${h}_units.txt
        uargs=""
        # set -f: the patterns are journalctl's globs, not the shell's; unquoted,
        # 'mxfs-drbd*' would expand against this directory's file names first
        set -f
        for u in ${UNITS//,/ }; do uargs="$uargs -u '$u'"; done
        set +f
        timeout 60 tools/mxfs_sshpass.sh "$h" "journalctl$uargs --no-pager -o short-iso-precise --since '$SINCE UTC' --until '$UNTIL UTC'" 2>/dev/null \
            | grep -av -E '^Warning:' > "$uf"
        urc=${PIPESTATUS[0]}
        [ "$urc" = 0 ] || rc_all=1
        grep -aq -- '-- No entries --' "$uf" && echo "KLOGWIN-UNITS label=$LABEL host=$h NO-ENTRIES: the host's journal holds no line of [$UNITS] in the window (not a clean result)"
        echo "KLOGWIN-UNITS label=$LABEL host=$h units=$UNITS lines=$(grep -a -c . "$uf") rc=$urc file=$uf"
    fi
done
exit $rc_all
