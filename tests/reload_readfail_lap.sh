#!/bin/bash
# tests/reload_readfail_lap.sh -- a reader whose reload cannot read the dinode, after a peer appended and released: does
# the reader serve the image of before the grant?  On a prepared 2-node rig (a '#@pool 2' lap queue's prep_cluster first).
#
# FOR D-32CAWMPATH-DIR-REUSE-ROUND7-RANK9-FAILED-WITH-READDIR-AND-LOOKUPS-WHOLE, candidate R2 (a peer's cold read sees a
# size or data short of the writer's), asked of today's code: xfs_mxfs_reload.c's dinode read is retried 10 times over
# ~30 ms, and when every try failed the reload cleared i_dlm_stale and returned, leaving the in-core size and extent map
# of before the grant (D-A-RELOAD-THAT-CANNOT-READ-THE-DINODE-SERVES-THE-PRE-GRANT-IMAGE).  The switch
# reload_readfail_refuse (default 1) refuses that image instead; dbg_reload_readfail=<shots> (TEST ONLY) makes the next
# <shots> regular-file reloads on a node fail their read as if every try had.
#
# Each round, file f<r> in $D:
#   A: 4096 bytes of pattern P1(r) into f<r>, sync
#   B: read f<r>, compare to P1(r)               (B now holds a PR grant, the 4096-byte size and the pages)
#   A: append 4096 bytes of P2(r), sync          (A's EX acquire takes B's grant away; A releases on B's next acquire)
#   B: dbg_reload_readfail=$SHOTS, then read f<r> once into tmpfs and compare to P1(r)P2(r); stat its size; read
#      dbg_reload_readfail back (0 = every shot fired)
# Per round: one of  ok (8192 bytes, the writer's)  short (the pre-grant 4096: R2's shape)  eio (the read failed)
# other (any other bytes), with shots_left, the read's errno text and B's stat size.
# After the rounds, from each node's kernel log for the lap: injected (P-DBG-RELOAD-READFAIL), refused
# (P-RELOAD-READFAIL-REFUSE), eio (P-RELOAD-REFUSED-EIO), faults (BUG:/Oops/'blocked for more than'/shut down), and the
# switch both nodes ran with.  The lap restores both knobs (refuse to the module default 1, dbg to 0) on exit.
#
# RESULT (one line):  STALE   any round short or other: the pre-grant image (or wrong bytes) was served   exit 1
#                     EIO     no stale round, at least one eio                                          exit 3
#                     CLEAN   every round ok                                                            exit 0
#                     VACUOUS a round fired none of its shots (left == SHOTS), or B logged fewer
#                             P-DBG-RELOAD-READFAIL lines than rounds                                   exit 4
#                     FAIL    a setup step failed or a fault was logged                                  exit 2
#   (a fault outranks the rest: FAIL; then VACUOUS; then STALE; then EIO; then CLEAN)
# Usage (inside a '#@pool 2' queue): REFUSE=0|1 SHOTS=<n> ROUNDS=<n> tests/reload_readfail_lap.sh <label>
# Bound (derived): a round is two writes + syncs on A and two reads on B, each one ssh (~1 s each, a sync ~1 s) and B's
# first acquire after A's release (a CAW handoff, well under 1 s measured in the rrc ring laps): ~6 s; ROUNDS=10 = 60 s,
# + setup and knob reads 4 x 20 s + the kernel-log reads 2 x 30 s = ~200 s; a queue line bounds it at 300.
# Evidence: /mxfs/evidence/reload_readfail/<UTC stamp>_<label>/
set -u
LABEL=${1:?usage: REFUSE=0|1 SHOTS=<n> ROUNDS=<n> tests/reload_readfail_lap.sh <label>}
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSHP="$REPO/tools/mxfs_sshpass.sh"
NL=${MXFS_NODE_LIST:?MXFS_NODE_LIST: the two pool nodes, from a lap queue with #@pool 2 (tests/lap_queue.sh)}
case $NL in *,*) ;; *) echo "RESULT: FAIL label=$LABEL MXFS_NODE_LIST=[$NL] names one node; this lap needs two"; exit 2 ;; esac
A=${NL%%,*}
B=${NL##*,}
B=${B%%,*}
ROUNDS=${ROUNDS:-10}
SHOTS=${SHOTS:-1}
REFUSE=${REFUSE:-1}
for v in ROUNDS SHOTS REFUSE; do
    case ${!v} in ''|*[!0-9]*) echo "RESULT: FAIL label=$LABEL $v=[${!v}] is not a whole number"; exit 2 ;; esac
done
MNT=/mnt/shared
D=$MNT/rrf_$LABEL
EVID="/mxfs/evidence/reload_readfail/$(date -u +%Y%m%dT%H%M%SZ)_$LABEL"
mkdir -p "$EVID" || exit 2
P=/sys/module/mxfs/parameters
on() {  # <host> <cmd> [timeout]: bounded here and on the node
    local t=${3:-60}
    timeout "$t" "$SSHP" "$1" "timeout -k 2 $((t > 4 ? t - 2 : 2)) bash -c $(printf '%q' "$2")" </dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'
    return "${PIPESTATUS[0]}"
}
say() { echo "[$(date -u +%H:%M:%S)] $*" | tee -a "$EVID/log"; }
# 4096 bytes of a string repeated: deterministic, distinct per round and half
pat='p() { local s="$1 "; while [ ${#s} -lt 4096 ]; do s="$s$s"; done; printf %s "${s:0:4096}"; }'
knobs() { on "$1" "echo srcversion=\$(cat /sys/module/mxfs/srcversion) refuse=\$(cat $P/reload_readfail_refuse 2>/dev/null || echo absent) dbg=\$(cat $P/dbg_reload_readfail 2>/dev/null || echo absent) readfail=\$(cat $P/reload_readfail 2>/dev/null || echo absent)" 20; }
restore() { for h in "$A" "$B"; do on "$h" "echo 1 > $P/reload_readfail_refuse; echo 0 > $P/dbg_reload_readfail" 20 > /dev/null; done; }
trap restore EXIT

for h in "$A" "$B"; do
    [ "$(on "$h" "grep -c ' $MNT mxfs ' /proc/mounts" 20)" = 1 ] || { say "RESULT: FAIL label=$LABEL $h has no mxfs mount on $MNT; prepare the rig first evidence=$EVID"; exit 2; }
    k=$(knobs "$h")
    case "$k" in *refuse=absent*) say "RESULT: FAIL label=$LABEL the module on $h lacks reload_readfail_refuse ($k) evidence=$EVID"; exit 2 ;; esac
done
for h in "$A" "$B"; do on "$h" "echo $REFUSE > $P/reload_readfail_refuse; echo 0 > $P/dbg_reload_readfail" 20 > /dev/null; done
say "label=$LABEL writer=$A reader=$B rounds=$ROUNDS shots=$SHOTS refuse=$REFUSE evidence=$EVID"
say "KNOBS $A $(knobs "$A")"
say "KNOBS $B $(knobs "$B")"
t_start=$(date +%s)
on "$A" "rm -rf $D; mkdir -p $D && sync && echo OK" 60 | grep -q OK || { say "RESULT: FAIL label=$LABEL could not make $D on $A evidence=$EVID"; exit 2; }

ok=0 short=0 eio=0 other=0 unfired=0 setup=0 first_bad=0
for r in $(seq 1 "$ROUNDS"); do
    on "$A" "$pat; cd $D && p P1-r$r-$LABEL > f$r && sync && echo W1" 60 | grep -q W1 || { say "round $r: A's first write failed"; setup=1; break; }
    fb=$(on "$B" "$pat; cd $D && cmp -s <(p P1-r$r-$LABEL) f$r && echo R1OK || echo R1BAD size=\$(stat -c %s f$r)" 60 | grep -ao 'R1[A-Z]*.*')
    [ "$fb" = R1OK ] || first_bad=$((first_bad + 1))
    on "$A" "$pat; cd $D && p P2-r$r-$LABEL >> f$r && sync && echo W2" 60 | grep -q W2 || { say "round $r: A's append failed"; setup=1; break; }
    out=$(on "$B" "$pat; cd $D && echo $SHOTS > $P/dbg_reload_readfail; if cat f$r > /dev/shm/rrf.\$\$ 2> /dev/shm/rrf.\$\$.err; then rc=0; else rc=\$?; fi; n=\$(stat -c %s /dev/shm/rrf.\$\$); if [ \$rc != 0 ]; then k=eio; elif cmp -s <(p P1-r$r-$LABEL; p P2-r$r-$LABEL) /dev/shm/rrf.\$\$; then k=ok; elif [ \$n = 4096 ] && cmp -s <(p P1-r$r-$LABEL) /dev/shm/rrf.\$\$; then k=short; else k=other; fi; echo RD kind=\$k bytes=\$n rc=\$rc stat=\$(stat -c %s f$r 2>&1 | head -1 | tr ' ' _) left=\$(cat $P/dbg_reload_readfail) err=[\$(head -c 80 /dev/shm/rrf.\$\$.err | tr -c '[:print:]' ' ')] head=[\$(head -c 24 /dev/shm/rrf.\$\$ | tr -c '[:print:]' .)]; rm -f /dev/shm/rrf.\$\$ /dev/shm/rrf.\$\$.err; echo 0 > $P/dbg_reload_readfail" 60 | grep -a '^RD ')
    [ -n "$out" ] || { say "round $r: B's read returned nothing"; setup=1; break; }
    kind=$(grep -o 'kind=[a-z]*' <<<"$out" | cut -d= -f2)
    left=$(grep -o 'left=[0-9]*' <<<"$out" | cut -d= -f2)
    case "$kind" in ok) ok=$((ok + 1)) ;; short) short=$((short + 1)) ;; eio) eio=$((eio + 1)) ;; *) other=$((other + 1)) ;; esac
    # a round whose reloads fired none of its shots measured nothing; leftover shots (SHOTS above the reloads one
    # read makes) are not a miss
    [ "${left:-$SHOTS}" -lt "$SHOTS" ] || unfired=$((unfired + 1))
    say "round $r first=[$fb] $out"
done

since=$((t_start - 2))
for h in "$A" "$B"; do
    on "$h" "journalctl -k --since @$since --no-pager -o short-unix" 60 > "$EVID/kmsg-$h.txt"
done
faults=0
for h in "$A" "$B"; do
    s=$(awk '/P-DBG-RELOAD-READFAIL/ { i++ } /P-RELOAD-READFAIL-REFUSE/ { f++ } /P-RELOAD-REFUSED-EIO/ { e++ }
             /BUG:|Oops|blocked for more than|Filesystem has been shut down|Corruption of in-memory/ { ft++ }
             END { printf "injected=%d refused=%d refused_eio=%d faults=%d", i, f, e, ft }' "$EVID/kmsg-$h.txt")
    say "KERNEL $h $s"
    n=$(grep -o 'faults=[0-9]*' <<<"$s" | cut -d= -f2); faults=$((faults + ${n:-0}))
done
say "KNOBS-AFTER $A $(knobs "$A")"
say "KNOBS-AFTER $B $(knobs "$B")"
inj=$(awk '/P-DBG-RELOAD-READFAIL/ { i++ } END { print i + 0 }' "$EVID/kmsg-$B.txt")
done_r=$((ok + short + eio + other))
res=CLEAN; rc=0
[ "$eio" -gt 0 ] && { res=EIO; rc=3; }
[ $((short + other)) -gt 0 ] && { res=STALE; rc=1; }
{ [ "$unfired" -gt 0 ] || [ "$inj" -lt "$done_r" ]; } && { res=VACUOUS; rc=4; }
{ [ "$setup" = 1 ] || [ "$faults" -gt 0 ] || [ "$done_r" = 0 ]; } && { res=FAIL; rc=2; }
say "RESULT: $res label=$LABEL refuse=$REFUSE shots=$SHOTS rounds=$done_r/$ROUNDS ok=$ok short=$short eio=$eio other=$other unfired=$unfired injected_B=$inj first_read_bad=$first_bad faults=$faults evidence=$EVID"
exit $rc
