#!/bin/bash
# tests/storm_trio_counts.sh <noino_reclaim lap dir>... -- per node of each kept lap, the soak's STALL lines beside
# the node's own storage-latency and lease lines, so the question "does every stalled lap have heartbeat I/Os over
# their bound, and no clean lap" (D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR against
# D-2TCP-BOTH-NODES-SELF-FENCE-ON-LEASE-EXPIRY-WHEN-HB-IO-HELD-11S-UNDER-STORM) is answered from counted files.
#
# Reads only the files it names in each directory given: soak_{A,B}.txt, kmsg_{A,B}.txt (either may be .gz) and
# latp_{A,B}.txt.  Never walks a tree.  One line per node:
#   LAP <dir name> <node> stall=<STALL lines> stall_max_s=<largest 'took N s'> hb_abandon=<P-HB-IO-ABANDON>
#     hb_late=<P-HB-IO-LATE> hb_late_max_ms=<largest held_ms> hb_slow=<P-HB-SLOW> suspended=<P290-AUTH-SUSPENDED >
#     closed=<P290-AUTH-CLOSED> selffence=<P131-SELF-FENCE> lkt_remote=<P-LKTIMEOUT-REMOTE> conn_err=<detected conn
#     error> latp=[await max / longest stuck, when the lap kept a probe file]
# A file that is absent prints '-' for its fields, never 0.
# budget: one pass of zcat|awk per file; the largest kept kmsg is ~20 MB plain (under 2 s each on the lab host).
set -u
cd "$(dirname "$0")/.." || exit 2
src() {  # <path without .gz>: the file's text, or nothing
    if [ -r "$1" ]; then cat -- "$1"; elif [ -r "$1.gz" ]; then zcat -- "$1.gz"; fi
}
have() { [ -r "$1" ] || [ -r "$1.gz" ]; }
for d in "$@"; do
    [ -d "$d" ] || { echo "LAP $d NOT-A-DIRECTORY"; continue; }
    for n in A B; do
        if have "$d/soak_$n.txt"; then
            st=$(src "$d/soak_$n.txt" | awk '/STALL .*took [0-9.]+ s/ { c++; for (i = 1; i <= NF; i++) if ($i == "took" && $(i + 1) + 0 > m) m = $(i + 1) + 0 } END { printf "stall=%d stall_max_s=%s", c, (c ? m : 0) }')
        else
            st="stall=- stall_max_s=-"
        fi
        if have "$d/kmsg_$n.txt"; then
            km=$(src "$d/kmsg_$n.txt" | awk '
                /P-HB-IO-ABANDON/ { ab++ }
                /P-HB-IO-LATE/ { la++; if (match($0, /held_ms=[0-9]+/)) { v = substr($0, RSTART + 8, RLENGTH - 8) + 0; if (v > lm) lm = v } }
                /P-HB-SLOW/ { sl++ }
                /P290-AUTH-SUSPENDED / { su++ }
                /P290-AUTH-CLOSED/ { cl++ }
                /P131-SELF-FENCE/ { sf++ }
                /P-LKTIMEOUT-REMOTE/ { lr++ }
                /detected conn error/ { ce++ }
                END { printf "hb_abandon=%d hb_late=%d hb_late_max_ms=%d hb_slow=%d suspended=%d closed=%d selffence=%d lkt_remote=%d conn_err=%d", ab, la, lm, sl, su, cl, sf, lr, ce }')
        else
            km="hb_abandon=- hb_late=- hb_late_max_ms=- hb_slow=- suspended=- closed=- selffence=- lkt_remote=- conn_err=-"
        fi
        lp=""
        if [ -r "$d/latp_$n.txt" ]; then
            lp=" latp=[$(tests/lib/latp_summary.sh "$d/latp_$n.txt" 2 2>/dev/null | grep -o 'await_ms_p50/p95/max=[^ ]*\|longest_stuck_s=[^ ]*\|await_ge_1000ms=[^ ]*' | tr '\n' ' ' | sed 's/ $//')]"
        fi
        echo "LAP $(basename "$d") $n $st $km$lp"
    done
done
