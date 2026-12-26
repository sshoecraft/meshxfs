#!/bin/bash
# tests/drc_recycle_lap.sh -- a reused FILE inode number met by a reader that still holds the old incarnation, the
# shape the poisoned-shell recycle needs, on a prepared 2-node rig (a '#@pool 2' lap queue's prep_cluster first).
#
# FOR D-32CAWMPATH-DIR-REUSE-ROUND7-RANK9-FAILED-WITH-READDIR-AND-LOOKUPS-WHOLE, step A (dir-reuse-forced-recycle).
# dir_reuse_coherency drops every cache (echo 3 > drop_caches) right before its lookups, and XFS's superblock shrinker
# reclaims the evicted inodes at once, so a reader never meets an old shell under a reused number there: lapq_drf1/drf2
# armed dbg_recycle_force_poison and it took 0 shots (no non-create recycle of a regular file in any row).  Here the
# reader keeps its dentries and inodes:
#   each round, on the writer A: NFILES new files f<round>_<i> of 4 KiB each with the round's pattern, sync;
#   on the reader B: every f file read and compared (instantiates B's dentries and inodes for them);
#   on A: every f file unlinked, then NFILES new files g<round>_<i> with another pattern, sync -- XFS hands the freed
#   numbers to the new files;
#   on B, with NO cache drop: every g file read cold-for-B and compared.  B's lookups of the g names find its own
#   cached f incarnations under the same numbers: the lookup-side retirement and a non-create recycle of a file shell,
#   which dbg_recycle_force_poison turns into the poisoned, unmarked shape.
# Per round: reused=<g files whose number one of the round's f files had> content_bad=<g files B read wrong>.
# After the rounds, from each node's kernel log for the lap: forced (P-DBG-RECYCLE-FORCE-POISON), P-RECYCLE-POISONED by
# stale_in and outcome, P-RECYCLE-SIDEREAD, P3-SKIP-DBLFREE, faults (BUG:/Oops/'blocked for more than'/shut down),
# and the switches each node ran with.
# RESULT: PASS (every round content_bad=0, no fault) | FAIL (content_bad > 0 or a fault) | VACUOUS (no shot fired on
# B, or no reused number) -- 'content_bad' is the verdict this lap exists to measure; the counts say why.
#
# Usage (inside a '#@pool 2' queue; MXFS_NODE_LIST from tests/lap_queue.sh): ROUNDS=<n> NFILES=<n> tests/drc_recycle_lap.sh
# Bound (measured): one round of 200 files took 86 s on 2/disk/caw/mpath (lapq_drf3 line 2, 2026-11-09: the
# cross-node creates, unlinks and reads of 200 files); ROUNDS=4 = 344 s + log reads 2 x 30 s + 30 s setup = ~434 s;
# the caller bounds it at 2x (870 s).
# Evidence: /mxfs/evidence/drc_recycle/<UTC stamp>/
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSHP="$REPO/tools/mxfs_sshpass.sh"
NL=${MXFS_NODE_LIST:?MXFS_NODE_LIST: the two pool nodes, from a lap queue with #@pool 2 (tests/lap_queue.sh)}
case $NL in *,*) ;; *) echo "MXFS_NODE_LIST=[$NL] names one node; this lap needs two" >&2; exit 2 ;; esac
A=${NL%%,*}
B=${NL##*,}
ROUNDS=${ROUNDS:-20}
NFILES=${NFILES:-200}
for v in ROUNDS NFILES; do
    case ${!v} in ''|*[!0-9]*) echo "$v=[${!v}] is not a whole number" >&2; exit 2 ;; esac
done
MNT=/mnt/shared
D=$MNT/drcrl
EVID="/mxfs/evidence/drc_recycle/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$EVID" || exit 2
on() {  # <host> <cmd> [timeout]: bounded here and on the node
    local t=${3:-60}
    timeout "$t" "$SSHP" "$1" "timeout -k 2 $((t > 4 ? t - 2 : 2)) bash -c $(printf '%q' "$2")" </dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'
    return "${PIPESTATUS[0]}"
}
say() { echo "[$(date -u +%H:%M:%S)] $*" | tee -a "$EVID/log"; }
# a file's 4 KiB content: its name and round, repeated (deterministic, distinct per file and life)
pat='p() { local s="$1 "; while [ ${#s} -lt 4096 ]; do s="$s$s"; done; printf %s "${s:0:4096}"; }'

for h in "$A" "$B"; do
    [ "$(on "$h" "grep -c ' $MNT mxfs ' /proc/mounts" 20)" = 1 ] || { say "FAIL: $h has no mxfs mount on $MNT; prepare the rig first"; exit 1; }
done
params() {
    on "$1" "cd /sys/module/mxfs/parameters && echo srcversion=\$(cat ../srcversion) reread=\$(cat recycle_poisoned_reread) sideread=\$(cat recycle_stale_sideread) adopt_refuse=\$(cat recycle_adopt_fail_refuse) force_poison=\$(cat dbg_recycle_force_poison 2>/dev/null || echo absent) shots=\$(cat recycle_force_poison_n 2>/dev/null || echo absent)" 20
}
say "nodes writer=$A reader=$B rounds=$ROUNDS nfiles=$NFILES evidence=$EVID"
say "PARAMS $A $(params "$A")"
say "PARAMS $B $(params "$B")"
t_start=$(date +%s)
on "$A" "rm -rf $D; mkdir -p $D && sync && echo OK" 60 | grep -q OK || { say "FAIL: could not make $D on $A"; exit 1; }

tot_reused=0 tot_bad=0 rounds_done=0 bad=0
for r in $(seq 1 "$ROUNDS"); do
    on "$A" "$pat; cd $D && for i in \$(seq 1 $NFILES); do p f${r}_\$i-r$r > f${r}_\$i || exit 1; done; sync; for i in \$(seq 1 $NFILES); do stat -c '%i' f${r}_\$i; done" 120 > "$EVID/r$r-f-ino.txt" \
        || { say "FAIL: round $r: $A could not write the f files"; bad=1; break; }
    fb=$(on "$B" "$pat; cd $D && n=0; for i in \$(seq 1 $NFILES); do cmp -s <(p f${r}_\$i-r$r) f${r}_\$i || n=\$((n + 1)); done; echo FBAD=\$n" 120 | grep -ao 'FBAD=[0-9]*')
    on "$A" "$pat; cd $D && for i in \$(seq 1 $NFILES); do rm -f f${r}_\$i || exit 1; done; sync; for i in \$(seq 1 $NFILES); do p g${r}_\$i-r$r > g${r}_\$i || exit 1; done; sync; for i in \$(seq 1 $NFILES); do stat -c '%i' g${r}_\$i; done" 180 > "$EVID/r$r-g-ino.txt" \
        || { say "FAIL: round $r: $A could not unlink and rewrite"; bad=1; break; }
    gb=$(on "$B" "$pat; cd $D && n=0; names=''; for i in \$(seq 1 $NFILES); do if ! cmp -s <(p g${r}_\$i-r$r) g${r}_\$i; then n=\$((n + 1)); [ \${#names} -lt 160 ] && names=\"\$names g${r}_\$i\"; fi; done; echo GBAD=\$n names=[\$names]" 120 | grep -a 'GBAD=')
    reused=$(sort "$EVID/r$r-f-ino.txt" | comm -12 - <(sort "$EVID/r$r-g-ino.txt") | grep -c .)
    gbn=$(grep -ao 'GBAD=[0-9]*' <<<"$gb" | cut -d= -f2)
    [ -n "$gbn" ] || { say "FAIL: round $r: $B's read of the g files returned nothing"; bad=1; break; }
    tot_reused=$((tot_reused + reused))
    tot_bad=$((tot_bad + gbn))
    rounds_done=$r
    say "round $r reused=$reused ${fb:-FBAD=?} content_bad=$gbn ${gb#*GBAD=$gbn }"
    on "$A" "cd $D && rm -f g${r}_* && sync" 120 > /dev/null
done

# the lap's kernel logs, from 2 s before it started
since=$((t_start - 2))
for h in "$A" "$B"; do
    on "$h" "journalctl -k --since @$since --no-pager -o short-unix" 60 > "$EVID/kmsg-$h.txt"
done
faults=0
for h in "$A" "$B"; do
    k="$EVID/kmsg-$h.txt"
    s=$(awk '/P-DBG-RECYCLE-FORCE-POISON/ { f++ }
             /P-RECYCLE-POISONED/ { o = "?"; if (match($0, /outcome=[a-z_-]+/)) o = substr($0, RSTART + 8, RLENGTH - 8)
                                    st = ($0 ~ /stale_in=0/) ? "unmarked" : "marked"; c[st "_" o]++ }
             /P-RECYCLE-SIDEREAD/ { sr++ }
             /P3-SKIP-DBLFREE/ { sk++ }
             /BUG:|Oops|blocked for more than|Filesystem has been shut down/ { ft++ }
             END { s = ""; for (k in c) s = s " " k "=" c[k]
                   printf "forced=%d%s sideread=%d skipdbl=%d faults=%d", f, s, sr, sk, ft }' "$k")
    say "KERNEL $h $s"
    n=$(grep -o 'faults=[0-9]*' <<<"$s" | cut -d= -f2)
    faults=$((faults + ${n:-0}))
done
say "PARAMS-AFTER $A $(params "$A")"
say "PARAMS-AFTER $B $(params "$B")"
fb=$(awk '/P-DBG-RECYCLE-FORCE-POISON/ { f++ } END { print f + 0 }' "$EVID/kmsg-$B.txt")
res=PASS
[ "$bad" = 1 ] && res=FAIL
[ "$tot_bad" -gt 0 ] && res=FAIL
[ "$faults" -gt 0 ] && res=FAIL
[ "$res" = PASS ] && { [ "$fb" = 0 ] || [ "$tot_reused" = 0 ]; } && res=VACUOUS
say "RESULT: $res rounds=$rounds_done/$ROUNDS reused=$tot_reused content_bad=$tot_bad reader_shots=$fb faults=$faults evidence=$EVID"
[ "$res" = PASS ]
