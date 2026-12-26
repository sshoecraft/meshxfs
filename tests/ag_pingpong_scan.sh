#!/bin/bash
# tests/ag_pingpong_scan.sh <noino_reclaim lap dir> [...]
#
# For each STALL line of a tests/noino_reclaim_lap.sh lap, the AG ownership traffic on BOTH nodes inside the stall's
# window (D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR): per node, per AG,
#   g = AG grants that ended a slow attempt (P-ACQ-ATTEMPT-SLOW type=3 rc=0),  t = attempts that timed out (rc=-110),
#   pre = waits from the remove/rename preacquire (P271-AGWAIT-PREACQ: the victim's AG, i.e. a free path),
#   alloc = blocking waits from the inode allocator (P1-AGWAIT not preceded by a preacquire line at the same time),
#   rel = releases this node made of it (P12-AGREL-STAGES), and the summed release wall (ms),
#   bast0 = peer requests that found the AG at zero holders and scheduled its release at once (P12-AGBAST-RX
#   schedule=1: in a pre-acquire cycle, a pre-grant lost before the relock finished), basth = peer requests that
#   found it held, exh = pre-acquires that ran out of hand-offs (P271-PREACQ-EXHAUST), fired = pre-grant holds
#   released by their bound (P-PREACQ-HOLD-FIRED, switch preacq_hold_ms).
# The other node's lines are put on the stalled node's clock by the two NCL mark lines (written to both kernel logs at
# the same moment).  One block per stall.  Reads only the lap dir.
set -u
for d in "$@"; do
    for n in A B; do
        o=B; [ "$n" = B ] && o=A
        [ -f "$d/soak_$n.txt" ] && [ -f "$d/kmsg_$n.txt" ] && [ -f "$d/kmsg_$o.txt" ] || continue
        mn=$(grep -a -m1 ';NCL-' "$d/kmsg_$n.txt" | awk -F'[,;]' '{printf "%.6f", $3/1e6}')
        mo=$(grep -a -m1 ';NCL-' "$d/kmsg_$o.txt" | awk -F'[,;]' '{printf "%.6f", $3/1e6}')
        [ -n "$mn" ] && [ -n "$mo" ] || continue
        grep -a '^STALL ' "$d/soak_$n.txt" | while read -r line; do
            s=$(grep -o 'start_mono=[0-9.]*' <<<"$line" | cut -d= -f2)
            dur=$(grep -o 'took [0-9.]*' <<<"$line" | cut -d' ' -f2)
            what=$(sed 's/^STALL INTEG_SOAK_//; s/ took.*//; s#/mnt/shared/ncl_[0-9TZ]*/ns/##' <<<"$line")
            echo "$(basename "$d") $n ${dur}s [$what]"
            for side in self other; do
                f="$d/kmsg_$n.txt"; off=0
                if [ "$side" = other ]; then f="$d/kmsg_$o.txt"; off=$(awk -v a="$mo" -v b="$mn" 'BEGIN{printf "%.6f", a-b}'); fi
                awk -F';' -v s="$s" -v dur="$dur" -v off="$off" -v side="$side" '
                    function kv(name,   i, n, W) { n = split($2, W, " "); for (i = 1; i <= n; i++) if (index(W[i], name "=") == 1) return substr(W[i], length(name) + 2); return "" }
                    { split($1, h, ","); t = h[3] / 1e6 - off; if (t < s || t > s + dur) next }
                    $2 ~ /P-ACQ-ATTEMPT-SLOW type=3 / { a = kv("ag"); if (kv("rc") == "0") g[a]++; else if (kv("rc") == "-110") to[a]++; seen[a] = 1 }
                    $2 ~ /P271-AGWAIT-PREACQ/ { a = kv("ag"); pre[a]++; seen[a] = 1; lastpre = t }
                    $2 ~ /P1-AGWAIT ag=/ { a = kv("ag"); if (t - lastpre > 0.01) alloc[a]++; seen[a] = 1 }
                    $2 ~ /P12-AGREL-STAGES/ { a = kv("ag"); rel[a]++; relms[a] += kv("total") / 1000; seen[a] = 1 }
                    $2 ~ /P12-AGBAST-RX/ && kv("schedule") == "1" { a = kv("ag"); b0[a]++; seen[a] = 1 }
                    $2 ~ /P12-AGBAST-RX/ && kv("holders") + 0 > 0 { a = kv("ag"); bh[a]++; seen[a] = 1 }
                    $2 ~ /P271-PREACQ-EXHAUST/ { a = kv("ag"); exh[a]++; seen[a] = 1 }
                    $2 ~ /P-PREACQ-HOLD-FIRED/ { a = kv("ag"); fired[a]++; seen[a] = 1 }
                    END { line = "  " side ":"; for (a in seen) line = line sprintf(" ag%s{g=%d t=%d pre=%d alloc=%d rel=%d/%dms bast0=%d basth=%d exh=%d fired=%d}", a, g[a], to[a], pre[a], alloc[a], rel[a], relms[a], b0[a], bh[a], exh[a], fired[a]); print line }' "$f"
            done
        done
    done
done
