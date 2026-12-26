#!/bin/bash
# tests/stall_tenure_scan.sh <noino_reclaim lap dir> [...]
#
# For each STALL line in a tests/noino_reclaim_lap.sh lap's soak_A.txt / soak_B.txt, what the OTHER node was doing
# inside the stall's window (D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR, hypothesis
# H-DIALLOC): the longest local hold of an inode lock against a peer's BAST (P36-MHT-REARM exh_ms, with its ino and
# holding pid), and that node's inode-allocation work in the window -- P-DIALLOC-RESV-EXHAUST (AG visits spent on
# peer-held candidates), P1-AGWAIT (blocking on a peer-held AG), P133-ICLUSTER-SYNCINIT (new inode clusters written),
# slow AG acquire attempts (P-ACQ-ATTEMPT-SLOW type=3) and their summed att_ms.  The stalled node's own counts too.
# The window is the STALL line's start_mono .. start_mono + seconds on the stalled node's kernel clock; the other
# node's clock is taken as the same (the guests' CLOCK_MONOTONIC differ by their boot times: the script aligns them
# by the two nodes' NCL mark lines, which the lap writes to both kernel logs at the same moment).
# Prints one line per stall.  Reads only the lap dir.
set -u
for d in "$@"; do
    for n in A B; do
        o=B; [ "$n" = B ] && o=A
        [ -f "$d/soak_$n.txt" ] && [ -f "$d/kmsg_$n.txt" ] && [ -f "$d/kmsg_$o.txt" ] || continue
        # the first NCL mark line on each node: same wall moment, two monotonic clocks
        mn=$(grep -a -m1 ';NCL-' "$d/kmsg_$n.txt" | awk -F'[,;]' '{printf "%.6f", $3/1e6}')
        mo=$(grep -a -m1 ';NCL-' "$d/kmsg_$o.txt" | awk -F'[,;]' '{printf "%.6f", $3/1e6}')
        [ -n "$mn" ] && [ -n "$mo" ] || continue
        grep -a '^STALL ' "$d/soak_$n.txt" | while read -r line; do
            s=$(grep -o 'start_mono=[0-9.]*' <<<"$line" | cut -d= -f2)
            dur=$(grep -o 'took [0-9.]*' <<<"$line" | cut -d' ' -f2)
            what=$(sed 's/^STALL INTEG_SOAK_//; s/ took.*//; s#/mnt/shared/ncl_[0-9TZ]*/ns/##' <<<"$line")
            res=$(awk -F';' -v s="$s" -v dur="$dur" -v off="$(awk -v a="$mo" -v b="$mn" 'BEGIN{printf "%.6f", a-b}')" '
                function f(name,   i, kv) { for (i = 1; i <= NF2; i++) if (index(W[i], name "=") == 1) return substr(W[i], length(name) + 2); return "" }
                { split($1, h, ","); t = h[3] / 1e6 - off; if (t < s || t > s + dur) next
                  NF2 = split($2, W, " ")
                  if ($2 ~ /P36-MHT-REARM/) { e = f("exh_ms") + 0; if (e > mx) { mx = e; mino = f("ino"); mpid = f("exh_pid") } }
                  else if ($2 ~ /P-DIALLOC-RESV-EXHAUST/) dx++
                  else if ($2 ~ /P1-AGWAIT/) aw++
                  else if ($2 ~ /P133-ICLUSTER-SYNCINIT/) ci++
                  else if ($2 ~ /P-ACQ-ATTEMPT-SLOW type=3 /) { ag++; agms += f("att_ms") }
                }
                END { printf "other: hold_max_ms=%d ino=%s pid=%s dialloc_exhaust=%d agwait=%d cluster_init=%d ag_slow=%d ag_ms=%d", mx, mino, mpid, dx, aw, ci, ag, agms }' "$d/kmsg_$o.txt")
            echo "$(basename "$d") $n ${dur}s [$what] $res"
        done
    done
done
