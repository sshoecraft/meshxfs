#!/bin/bash
# tests/rcb_drop_grade.sh <lap-queue-log> -- per tests/tree_walk_stacks_lap.sh lap of a queue (lapq_rcb*): the
# lap's module arguments, each node's drop of caches (DROP us, inodes evicted), the reclaim release batch's counter
# deltas across that drop (RCB1 minus RCB0: staged sync flush_* commits applied single remote_nf, releases per
# commit), hold_us_max, the peer probe during it, and the census and import lines of the volume check that follows
# the lap (tests/pool_volume_check.sh).  Then the arm means of the drops.  For
# D-2NETMESH-CONCURRENT-UNTAR-UNDER-SHARED-PARENT-OVER-450S-VS-XFS-9S-0-90-132.  Reads files only.
set -u
LOG=${1:?usage: tests/rcb_drop_grade.sh <lap-queue-log>}
[ -r "$LOG" ] || { echo "rcb_drop_grade: cannot read $LOG"; exit 2; }
awk '/QUEUE lap=[0-9]+ starting/ { n=$2; sub("lap=","",n); c=$0; sub(/.*cmd=\[/,"",c); sub(/\] [0-9T:-]+Z$/,"",c); print n "\t" c }' "$LOG" |
while IFS=$'\t' read -r lap cmd; do
    con=${LOG%.log}_${lap}.console
    [ -r "$con" ] || continue
    case $cmd in
        *tree_walk_stacks_lap.sh*)
            mod=$(printf '%s' "$cmd" | awk 'match($0,/MXFS_EXTRA_MODARGS="[^"]*"/) { print substr($0,RSTART+20,RLENGTH-21); exit }')
            arm=${mod:-default}
            echo "== lap $lap arm=[$arm]"
            awk -v arm="$arm" '
                function kv(s, k,   a, i, n, p) { n = split(s, a, " "); for (i = 1; i <= n; i++) { split(a[i], p, "="); if (p[1] == k) return p[2] + 0 } return 0 }
                /PEERPROBE/ { probe = $0; sub(/.*PEERPROBE /, "", probe) }
                / RCB0 / { r0[$1] = $0 }
                / RCB1 / { r1[$1] = $0 }
                /drop of caches on .*DROP rc=/ {
                    node = $5; d = $0; us = d; sub(/.*us=/, "", us); sub(/ .*/, "", us)
                    ib = d; sub(/.*inodes_before=/, "", ib); sub(/ .*/, "", ib)
                    ia = d; sub(/.*inodes_after=/, "", ia); sub(/ .*/, "", ia)
                    st = kv(r1[node], "staged") - kv(r0[node], "staged")
                    cm = kv(r1[node], "commits") - kv(r0[node], "commits")
                    cms = kv(r1[node], "commit_ms") - kv(r0[node], "commit_ms")
                    printf "  %s commit time %d ms (%s ms a page commit, %s of the drop)\n", node, cms,
                        cm ? sprintf("%.2f", cms / cm) : "-", us ? sprintf("%.0f%%", 100 * cms * 1000 / us) : "-"
                    printf "  %s DROP %.2f s evicted=%d | dstaged=%d dsync=%d dflush_single=%d dflush_sleep=%d dflush_gang=%d dcommits=%d per_commit=%s dapplied=%d dsingle=%d dremote_nf=%d hold_us_max=%d own_retry=%d | probe %s\n",
                        node, us / 1e6, ib - ia, st, kv(r1[node], "sync") - kv(r0[node], "sync"),
                        kv(r1[node], "flush_single") - kv(r0[node], "flush_single"),
                        kv(r1[node], "flush_sleep") - kv(r0[node], "flush_sleep"),
                        kv(r1[node], "flush_gang") - kv(r0[node], "flush_gang"), cm,
                        cm ? sprintf("%.2f", st / cm) : "-",
                        kv(r1[node], "applied") - kv(r0[node], "applied"),
                        kv(r1[node], "single") - kv(r0[node], "single"),
                        kv(r1[node], "remote_nf") - kv(r0[node], "remote_nf"),
                        kv(r1[node], "hold_us_max"), kv(r1[node], "own_retry"), probe
                    printf "DROPSTAT\t%s\t%s\n", arm, us
                }
                /LAP tree_walk (PASS|FAIL)/ { print "  " substr($0, 1, 240) }
            ' "$con"
            ;;
        *pool_volume_check.sh*)
            awk '/census on |kernel log:|UMOUNT rc|MOUNT rc/ { sub(/^ +/, ""); print "    check: " substr($0, 1, 200) }' "$con"
            ;;
    esac
done | awk -F'\t' '
    $1 == "DROPSTAT" { s[$2] += $3; n[$2]++; if ($3 > m[$2]) m[$2] = $3; next }
    { print }
    END { if (length(n)) print "== drop means by arm"
          for (a in s) printf "  arm=[%s] drops=%d mean=%.2f s worst=%.2f s\n", a, n[a], s[a] / n[a] / 1e6, m[a] / 1e6 }'
