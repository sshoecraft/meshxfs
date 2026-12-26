#!/bin/bash
# resv_release_round.sh -- the reservation released under a mounted multipath cluster, and what the
# abandoned-write fence's round on every node makes of it.
#
# WHY.  A RELEASE of the all-registrants reservation by any registrant leaves the logical unit
# unreserved and queues a unit attention on every other registrant's nexus (SCST scst_pres.c).  The
# next command on each such path completes CHECK CONDITION, the path's ioerr_cnt rises, and on a
# multipath map that arms the abandoned-write fence (pal/linux/kern.c, mxfs_pal_mp_gate_bio): every
# mounted node runs a round at the same moment, with no path lost.  A round that treats "no
# reservation in force" as unproven holds every node's writes, its heartbeat among them, and fails
# them at its 15 s bound unless the reservation is back -- and the node that repairs it does so only
# every 5 s, a stand-in only after 20 s or more.  The round must instead see that no path was lost
# (every nexus that holds the node's key answers a REGISTER key -> key, and READ KEYS lists no other
# registration of it) and release: P-MPF-ROUND verdict=NO-PATH-LOST noresv=1.
#
# On MXFS_POOL_NODES (a '#@pool' lap queue's nodes), each with the volume mounted on /mnt/shared on a
# multipath map, as a prep left them:
#   follow    each node's kernel log is followed into a file on the node from this lap's mark
#   baseline  the reservation read down one path of the first node: all registrants, or ABORT
#   writers   every node but the last writes and fsyncs one 4 KiB file of its own twice a second
#             and times each write (the stall measure: the round holds write completions)
#   spare     the LAST node unmounts (timed), so one of its nexuses is free for a scratch key
#   release   the spare registers the scratch key on one path and RELEASEs the reservation
#   wait      up to REPAIR_BOUND for P305-RESV-REPAIRED / -RESTORED on any mounted node
#   cleanup   the scratch key is unregistered and the spare mounts again (timed)
#   grade     from each mounted node's followed log after the mark
#
#   PASS     every mounted node had a round that read no reservation (EXPOSED), none ended FAILED or
#            COLLAPSED, no node shut down or withdrew, no write failed or took 30 s or more, the
#            reservation was repaired inside REPAIR_BOUND and is all-registrants at the end, the
#            spare unmounted and mounted in under 30 s each
#   CONTROL  the same on a build whose round still prints verdict=NO-RESERVATION (before the
#            REGISTER probe): the trigger is shown, the new decision is not in that build
#   VACUOUS  no mounted node ran a round with no reservation in force: the release armed nothing,
#            so nothing about the round was measured
#   FAIL     otherwise, naming what failed
#   ABORT    a precondition or a capture did not hold (tests/lib/rig.sh)
#
# REPAIR_BOUND is tests/resv_health_detect.sh's, derived there: the spare is often the node that
# maintains the reservation, so the repair comes from a stand-in, one auditor interval (60 s) plus
# the maintainer's head start and one rank step (20 s), rounded up to 100 s.
#
# Bound (derived, 4 nodes): followers 3 x 30 + path and baseline reads 2 x 30 + writers 3 x 20 +
# the spare's unmount 75 + register, release and read-back 3 x 30 + the wait 100 + its polls' slack
# 20 + cleanup 30 + the spare's mount 115 + final reservation read 30 + writer results 3 x 20 +
# windows 3 x 30 = 820 s.  It holds nothing: the queue's pool hold covers its nodes.
#
# Usage (a line of a '#@pool' lap queue, after a prep that leaves its nodes mounted):
#        tests/mpath/resv_release_round.sh <label>
# Exit: 0 PASS or CONTROL, 1 FAIL, 2 ABORT, 3 VACUOUS.
set -u
LABEL=${1:?label}
REPAIR_BOUND=100
KS=0xfeed0138
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: ABORT label=$LABEL no pool nodes: run it from a lap queue with '#@pool' (tests/lap_queue.sh)"; exit 2; }
cd "$(dirname "$0")/../.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_resvrel_$LABEL
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
MNT=/mnt/shared
IFS=, read -r -a NODES <<<"$MXFS_POOL_NODES"
[ "${#NODES[@]}" -ge 3 ] || { echo "RESULT: ABORT label=$LABEL needs three pool nodes or more (two stay mounted, one frees a nexus); got $MXFS_POOL_NODES"; exit 2; }
X=${NODES[$(( ${#NODES[@]} - 1 ))]}
SUBJ=("${NODES[@]:0:$(( ${#NODES[@]} - 1 ))}")
A=${SUBJ[0]}
MARK="RESVREL-$LABEL-$$"
KF=/root/resvrel.$LABEL.$$.kmsg
WF=/root/resvrel.$LABEL.$$.writer
echo "RESVREL start $(date -u +%FT%TZ) label=$LABEL pool=$MXFS_POOL_NODES spare=$X mounted=${SUBJ[*]} out=$OUT"
failed=""

# each node's mount, its map and one path device of it; a single-path attachment has no fence
declare -A NPATH NDEV
for n in "${NODES[@]}"; do
    value_now_into pl "$n" 30 "$OUT/path_$n.txt" '^PATHS=[0-9]+ DEV=[^ ]+ PATH=[^ ]+ SRCVERSION=[^ ]*$' "the mount, its map and its paths on $n" \
        "d=\$(awk '\$2==\"$MNT\" && \$3==\"mxfs\" {print \$1}' /proc/mounts | head -1); r=\$(readlink -f \"\$d\" 2>/dev/null); b=\${r#/dev/}; np=\$(ls /sys/block/\$b/slaves 2>/dev/null | wc -l); s=\$(ls /sys/block/\$b/slaves 2>/dev/null | head -1); echo PATHS=\$np DEV=\${d:-none} PATH=/dev/\${s:-none} SRCVERSION=\$(cat /sys/module/mxfs/srcversion 2>/dev/null)"
    np=${pl#PATHS=}; np=${np%% *}
    d=${pl#* DEV=}; d=${d%% *}
    p=${pl#* PATH=}; p=${p%% *}
    echo "  $n: $pl"
    [ "$d" != none ] || { echo "RESULT: ABORT label=$LABEL $n has no mxfs mount on $MNT: the prep before this lap did not leave it mounted evidence=$OUT"; exit 2; }
    [ "$np" -ge 2 ] || { echo "RESULT: ABORT label=$LABEL $n's volume is on $np path(s): the fence acts only on a multipath map of two or more evidence=$OUT"; exit 2; }
    NPATH[$n]=$p; NDEV[$n]=$d
done

# RESV=<ar|none|other|unreadable> read down one path of a node
RESVQ='o=$(sg_persist --in --read-reservation $1 2>&1)
if echo "$o" | grep -q "NO reservation held"; then echo RESV=none
elif echo "$o" | grep -q "all registrants"; then echo RESV=ar
elif echo "$o" | grep -q "Reservation follows"; then echo RESV=other
else echo RESV=unreadable; fi'
value_now_into r0 "$A" 30 "$OUT/resv_before.txt" '^RESV=[a-z]+$' "the reservation read on $A before the release" "bash -c '$RESVQ' r ${NPATH[$A]}"
echo "  baseline on $A: $r0"
[ "$r0" = RESV=ar ] || { echo "RESULT: ABORT label=$LABEL the reservation before the release is '$r0', not all-registrants: there is nothing this lap can release evidence=$OUT"; exit 2; }

for n in "${SUBJ[@]}"; do
    kmsg_follow_start "$n" "$MARK" "$KF"
done

# writers: one file per node, written and fsynced twice a second, each write timed; they stop on
# the stop file or after 400 writes, and leave one WRITER line.  No single quote in this text.
WRITERP='f=$1; o=$2; n=0; err=0; max=0
while [ ! -e $o.stop ] && [ $n -lt 400 ]; do
    s=${EPOCHREALTIME/./}
    dd if=/dev/zero of=$f bs=4k count=1 conv=fsync status=none 2>/dev/null || err=$((err + 1))
    e=${EPOCHREALTIME/./}; ms=$(( (e - s) / 1000 )); [ $ms -gt $max ] && max=$ms
    n=$((n + 1)); sleep 0.5
done
echo "WRITER n=$n err=$err max_ms=$max" > $o'
for n in "${SUBJ[@]}"; do
    measure "$n" 20 "$OUT/writer_start_$n.txt" '^WRITER_STARTED$' "the writer's start on $n" \
        "rm -f $WF $WF.stop; nohup bash -c '$WRITERP' w $MNT/.resvrel_${LABEL}_$n $WF < /dev/null > /dev/null 2>&1 & echo WRITER_STARTED"
done

# the spare leaves, so one of its nexuses holds no key of its own
UMOUNTP='m=$1; s=${EPOCHREALTIME/./}; timeout 60 umount "$m" 2>/dev/null; rc=$?; e=${EPOCHREALTIME/./}
echo "UMOUNT rc=$rc us=$((e - s)) mounted_after=$(grep -c " $m mxfs " /proc/mounts)"'
value_now_into um "$X" 75 "$OUT/umount_$X.txt" '^UMOUNT rc=[0-9]+ us=[0-9]+ mounted_after=[0-9]+$' "the spare's unmount on $X" "bash -c '$UMOUNTP' u $MNT"
echo "  spare $X: $um"
urc=${um#UMOUNT rc=}; urc=${urc%% *}
uus=${um#* us=}; uus=${uus%% *}
[ "$urc" = 0 ] && [ "${um##*mounted_after=}" = 0 ] || { echo "RESULT: ABORT label=$LABEL the spare $X did not unmount ($um): its nexus is not free for the scratch key evidence=$OUT"; exit 2; }
[ "$uus" -lt 30000000 ] || failed="$failed the spare's unmount took $((uus / 1000)) ms (a file operation stalled past 30 s);"

# the release: a scratch key on one of the spare's paths, then RELEASE from it
T0=$(date +%s)
measure "$X" 30 "$OUT/release.txt" '^RELEASE_RC=[0-9]+$' "the scratch registration and the RELEASE on $X" \
    "sg_persist --out --register-ignore --param-sark=$KS ${NPATH[$X]} 2>&1 | tail -2; echo REGISTER_RC=\${PIPESTATUS[0]}; sg_persist --out --release --param-rk=$KS --prout-type=7 ${NPATH[$X]} 2>&1 | tail -2; echo RELEASE_RC=\${PIPESTATUS[0]}"
rrc=$(grep -a '^RELEASE_RC=' "$OUT/release.txt" | tail -1); rrc=${rrc#RELEASE_RC=}
grc=$(grep -a '^REGISTER_RC=' "$OUT/release.txt" | tail -1); grc=${grc#REGISTER_RC=}
echo "  release from $X path ${NPATH[$X]}: register_rc=$grc release_rc=$rrc at $(date -u +%T)Z"
value_now_into r1 "$A" 30 "$OUT/resv_after_release.txt" '^RESV=[a-z]+$' "the reservation read on $A after the release" "bash -c '$RESVQ' r ${NPATH[$A]}"
echo "  after the release, on $A: $r1 (ar here means it was repaired before this read)"

# wait: a repair line on any mounted node
repaired=""
while [ $(( $(date +%s) - T0 )) -lt "$REPAIR_BOUND" ]; do
    for n in "${SUBJ[@]}"; do
        c=$(rs 15 "$n" "grep -acE 'P305-RESV-(REPAIRED|RESTORED)' $KF" | tr -dc '0-9')
        [ "${c:-0}" -ge 1 ] 2>/dev/null && { repaired=$(( $(date +%s) - T0 )); break 2; }
    done
    sleep 5
done
echo "  repair line seen after ${repaired:-none within ${REPAIR_BOUND}} s"

# cleanup: the scratch key goes, the spare mounts again
measure "$X" 30 "$OUT/unregister.txt" '^UNREGISTER_RC=[0-9]+$' "the scratch key's removal on $X" \
    "sg_persist --out --register --param-rk=$KS --param-sark=0 ${NPATH[$X]} 2>&1 | tail -2; echo UNREGISTER_RC=\${PIPESTATUS[0]}"
MOUNTP='d=$1; m=$2; s=${EPOCHREALTIME/./}; timeout 100 mount -t mxfs "$d" "$m" 2>&1 | head -3; rc=${PIPESTATUS[0]}; e=${EPOCHREALTIME/./}
echo "MOUNT rc=$rc us=$((e - s)) mounted=$(grep -c " $m mxfs " /proc/mounts)"'
value_now_into mo "$X" 115 "$OUT/mount_$X.txt" '^MOUNT rc=[0-9]+ us=[0-9]+ mounted=[0-9]+$' "the spare's mount on $X" "bash -c '$MOUNTP' m ${NDEV[$X]} $MNT"
echo "  spare $X: $mo"
mrc=${mo#MOUNT rc=}; mrc=${mrc%% *}
mus=${mo#* us=}; mus=${mus%% *}
[ "$mrc" = 0 ] && [ "${mo##*mounted=}" = 1 ] || failed="$failed the spare $X did not mount again ($mo);"
[ "$mus" -lt 30000000 ] || failed="$failed the spare's mount took $((mus / 1000)) ms (a file operation stalled past 30 s);"
value_now_into r2 "$A" 30 "$OUT/resv_end.txt" '^RESV=[a-z]+$' "the reservation read on $A at the end" "bash -c '$RESVQ' r ${NPATH[$A]}"
echo "  at the end, on $A: $r2"
[ "$r2" = RESV=ar ] || failed="$failed the reservation at the end is '$r2', not all-registrants;"
[ -n "$repaired" ] || failed="$failed no P305-RESV-REPAIRED or -RESTORED line on any mounted node within ${REPAIR_BOUND} s of the release;"

# grade: each mounted node's writer, mount and followed log.  The fault lines are the path rows'
# (tests/mpath/lib.sh pf_health): a shutdown, a withdrawal, a death declaration, a kernel fault.
FAULTS='hutting down filesystem\|Corruption of in-memory\|P-WITHDRAW\|P-SESSION-POISON\|declaring dead\|is no longer responding\|did not reconnect within\|BUG:\|Oops\|blocked for more than'
exposed=0; oldverdict=0; nsubj=${#SUBJ[@]}
for n in "${SUBJ[@]}"; do
    value_now_into wl "$n" 20 "$OUT/writer_$n.txt" '^WRITER n=[0-9]+ err=[0-9]+ max_ms=[0-9]+$' "the writer's result on $n" \
        "touch $WF.stop; i=0; while [ ! -s $WF ] && [ \$i -lt 100 ]; do sleep 0.1; i=\$((i + 1)); done; cat $WF; echo MOUNTED=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
    werr=${wl#* err=}; werr=${werr%% *}
    wmax=${wl##*max_ms=}
    wn=${wl#WRITER n=}; wn=${wn%% *}
    mt=$(grep -a '^MOUNTED=' "$OUT/writer_$n.txt" | tail -1); mt=${mt#MOUNTED=}
    window_into "$OUT/kmsg_$n.txt" "$n" 30 "$MARK" "$KF"
    rs 15 "$n" "kill \$(cat $KF.pid 2>/dev/null) 2>/dev/null; rm -f $KF $KF.pid $WF $WF.stop $MNT/.resvrel_${LABEL}_$n" > /dev/null
    count_file_into rounds "$OUT/kmsg_$n.txt" 'mxfs: P-MPF-ROUND '
    count_file_into nopath "$OUT/kmsg_$n.txt" 'P-MPF-ROUND .*verdict=NO-PATH-LOST noresv=1'
    count_file_into oldv "$OUT/kmsg_$n.txt" 'P-MPF-ROUND .*verdict=NO-RESERVATION'
    count_file_into rfailed "$OUT/kmsg_$n.txt" 'P-MPF-ROUND .*verdict=FAILED'
    count_file_into rcoll "$OUT/kmsg_$n.txt" 'P-MPF-ROUND .*verdict=COLLAPSED'
    count_file_into faults "$OUT/kmsg_$n.txt" "$FAULTS"
    count_file_into health "$OUT/kmsg_$n.txt" 'P305-RESV-HEALTH\|P305-RESV-REPAIRED\|P305-RESV-RESTORED'
    echo "  $n: rounds=$rounds no_path_lost_noresv=$nopath old_no_reservation=$oldv failed=$rfailed collapsed=$rcoll fault_lines=$faults resv_health_lines=$health mounted=$mt writer n=$wn err=$werr max_ms=$wmax"
    [ "$nopath" -ge 1 ] && exposed=$((exposed + 1))
    [ "$oldv" -ge 1 ] && oldverdict=$((oldverdict + 1))
    [ "$rfailed" = 0 ] || failed="$failed $n: $rfailed round(s) ended FAILED;"
    [ "$rcoll" = 0 ] || failed="$failed $n: $rcoll round(s) COLLAPSED with no path lost;"
    [ "$faults" = 0 ] || failed="$failed $n: $faults fault line(s) in its kernel log: $(grep -a -- "$FAULTS" "$OUT/kmsg_$n.txt" | head -2 | tr '\n' ' ' | cut -c1-240);"
    [ "$mt" = 1 ] || failed="$failed $n no longer has the volume mounted;"
    [ "$werr" = 0 ] || failed="$failed $n: $werr of $wn writes failed;"
    [ "$wmax" -lt 30000 ] || failed="$failed $n: a write took $wmax ms (a file operation stalled past 30 s);"
done

if [ -n "$failed" ]; then
    echo "RESULT: FAIL label=$LABEL exposed=$exposed/$nsubj old_verdict_nodes=$oldverdict repaired_s=${repaired:-none}:$failed evidence=$OUT"
    exit 1
fi
if [ "$exposed" = "$nsubj" ]; then
    echo "RESULT: PASS label=$LABEL exposed=$exposed/$nsubj every mounted node's round read no reservation and ended NO-PATH-LOST; none FAILED or COLLAPSED; repaired_s=$repaired evidence=$OUT"
    exit 0
fi
if [ "$exposed" = 0 ] && [ "$oldverdict" -ge 1 ]; then
    echo "RESULT: CONTROL label=$LABEL old_verdict_nodes=$oldverdict/$nsubj this build's round still ends NO-RESERVATION: the release armed the fence, the REGISTER probe is not in this build; repaired_s=$repaired evidence=$OUT"
    exit 0
fi
if [ "$exposed" = 0 ]; then
    echo "RESULT: VACUOUS label=$LABEL exposed=0/$nsubj no mounted node ran a round with no reservation in force: the release armed nothing; repaired_s=$repaired evidence=$OUT"
    exit 3
fi
echo "RESULT: FAIL label=$LABEL exposed=$exposed/$nsubj only some mounted nodes ran a round with no reservation in force; repaired_s=$repaired evidence=$OUT"
exit 1
