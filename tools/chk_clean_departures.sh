#!/bin/bash
# chk_clean_departures.sh — how each node's departure ended in a run.sh row that
# unmounts the whole cluster at once (chk_clean, crash_audit), read from the
# row's kept kernel logs.
#
# WHY.  A whole-cluster unmount on the network lock manager is clean only if
# every departure's release barrier saw all of its releases acknowledged, or
# found no peer still staying (P-DEPART-UNACKED-NO-SURVIVOR).  The row's verdict
# shows only the second kind of luck running out: a lap whose barriers ended on
# their stall bound with releases unacknowledged still passes when every peer
# had announced by then, and the same residue makes the next lap unclean
# (D-8NETMESH-WHOLE-CLUSTER-UNMOUNT-UNACKED-DEPARTURES-DIRTY-79S: uq8 lap 2
# passed with 5 of 8 barriers stalled).  So a lap is graded on its barriers,
# not on its verdict.
#
# One line per departure (a node that departs twice in the row prints two): its node id, when it announced its departure, its post
# barrier (releases at the start, unacknowledged at the end, wall, whether the
# stall bound ended it), the masters of the releases left (from
# P-TAUTH-RELEASE-WAIT-ENTRY, count x node id), the departure's verdict
# (clean / unclean-unacked / no-survivor) and whether it unmounted dirty, and
# put_super's wall.  Then a totals line.  A node whose log has no barrier line
# prints barrier=none: the row never reached its unmount, or its kernel log
# lost the window (run.sh keeps the ring as it was at the row's end).
#
# Usage: tools/chk_clean_departures.sh <run dir> [<run dir> ...]
#   <run dir>  a run.sh artifact directory holding kernlog_<node>.gz
#              (/mxfs/evidence/run_chk_clean_<stamp>-pool-...)
# Exit: 0 when every departure in every dir had no barrier residue and none
# went unclean or dirty; 1 otherwise; 2 on a usage error.
set -u
[ $# -ge 1 ] || { echo "usage: $0 <run dir> [<run dir> ...]" >&2; exit 2; }
bad=0
for dir in "$@"; do
    [ -d "$dir" ] || { echo "$dir: not a directory" >&2; exit 2; }
    echo "== $(basename "$dir")"
    nodes=0 departs=0 stalls=0 residue=0 unclean=0 nosurv=0 dirty=0 nobar=0
    for f in "$dir"/kernlog_*.gz; do
        [ -e "$f" ] || continue
        host=${f##*/kernlog_}; host=${host%.gz}
        nodes=$((nodes + 1))
        # one line per departure: a row that unmounts, remounts and unmounts
        # again departs a node twice, and a record reset at each announcement
        # graded only the last of them (rff8b lap 2: five departures ended
        # P-DEPART-UNCLEAN-UNACKED at 23:01, four of them graded clean from the
        # nodes' second departure two minutes later)
        # ...and only this row's: the kept log is the node's whole kernel ring
        # at the row's end, earlier rows and laps included (40-65 departures
        # in one 8-node log), so whatever came before the row's own
        # `mxfs-rowmark <run id>` line is dropped.  A log without that line is
        # graded whole and says so (rowmark=absent).
        key=$(basename "$dir" | sed 's/^run_.*_\([0-9]\{8\}T[0-9]\{6\}Z\)/\1/')
        lines=$(zcat "$f" 2>/dev/null | awk -v host="$host" -v key="mxfs-rowmark $key" '
            function emit(   k) {
                left = ""
                for (k in m) left = left (left == "" ? "" : ",") m[k] "x" k
                out = out sprintf("%s id=%s announce=%s barrier=[%s] left_masters=[%s] verdict=%s dirty=%d umount_ms=%s\n",
                       host, id, ann, bar, left, verdict, dirty, um)
            }
            index($0, key) { out = ""; id = ""; marked = 1; next }
            /P-DEPART-ROUTE-ANNOUNCE node=/ {
                if (id != "") emit()
                match($0, /node=[0-9]+/); id = substr($0, RSTART + 5, RLENGTH - 5)
                ann = substr($0, 2, index($0, "]") - 2); sub(/^[A-Za-z]+ [A-Za-z]+ +[0-9]+ /, "", ann)
                sub(/ [0-9]+$/, "", ann)
                bar = "none"; left = ""; verdict = "clean"; dirty = 0; um = "-"; delete m
            }
            /P-RELALL-ACK-BARRIER .*phase=post/ {
                s = $0; b = ""
                if (match(s, /unacked_start=[0-9]+/)) b = b "start=" substr(s, RSTART + 14, RLENGTH - 14)
                if (match(s, /unacked_end=[0-9]+/)) b = b " end=" substr(s, RSTART + 12, RLENGTH - 12)
                if (match(s, / ms=[0-9]+/)) b = b " ms=" substr(s, RSTART + 4, RLENGTH - 4)
                if (match(s, / stall=[0-9]/)) b = b " stall=" substr(s, RSTART + 7, 1)
                bar = b
            }
            /P-TAUTH-RELEASE-WAIT-ENTRY/ {
                if (match($0, /master=[0-9]+/)) m[substr($0, RSTART + 7, RLENGTH - 7)]++
            }
            /P-DEPART-UNCLEAN-UNACKED/ { verdict = "unclean-unacked" }
            /P-DEPART-UNACKED-NO-SURVIVOR/ { verdict = "no-survivor" }
            /P277-SLOT-RETAINED-UNMOUNT-DIRTY|P-SB-SUMMARY-FINAL-FAIL/ { dirty = 1 }
            /P-UMOUNT-PHASES total_ms=/ {
                if (match($0, /total_ms=[0-9]+/)) um = substr($0, RSTART + 9, RLENGTH - 9)
            }
            END {
                if (id != "") emit()
                if (out == "") out = sprintf("%s id=- announce=- barrier=none verdict=- dirty=0 umount_ms=-\n", host)
                if (!marked) gsub(/\n/, " rowmark=absent\n", out)
                printf "%s", out
            }')
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            echo "  $line"
            departs=$((departs + 1))
            case "$line" in *"barrier=none"*) nobar=$((nobar + 1)) ;; esac
            case "$line" in *" stall=1"*) stalls=$((stalls + 1)) ;; esac
            case "$line" in *" end=0 "*|*"barrier=none"*) ;; *) residue=$((residue + 1)) ;; esac
            case "$line" in *"verdict=unclean-unacked"*) unclean=$((unclean + 1)) ;; esac
            case "$line" in *"verdict=no-survivor"*) nosurv=$((nosurv + 1)) ;; esac
            case "$line" in *"dirty=1"*) dirty=$((dirty + 1)) ;; esac
        done <<<"$lines"
    done
    echo "  TOTAL nodes=$nodes departures=$departs no_barrier=$nobar stalled=$stalls residue=$residue unclean=$unclean no_survivor=$nosurv dirty=$dirty"
    [ $((residue + unclean + dirty)) -eq 0 ] || bad=1
done
exit $bad
