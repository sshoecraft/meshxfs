#!/bin/bash
# beat_split_depart_lap.sh <arm 0|1> <label> — the beat split's converted classes
# that lapq_bwc2 never reaches: clean departure and retirement with the kernel-log
# followers running.
#
# D-BEAT-WAITS-ON-CTX-LOCK-ACROSS-DEAD-PATH-LIVE-NODE-SHUTS-DOWN (CHANGELOG 0.90.138
# 'BEAT-SPLIT-3', part 4).  bwc2's clean departures happen in the next lap's prep,
# before any follower starts, so it never grades release_slot, the unmount tail's
# beat-only split, retire_complete_self, a peer's EMPTY settlement
# (P304-RETIRE-COMPLETED-BY-PEER), a peer's WITHDRAWN settlement
# (P304-RETIRE-EXPIRED-WITHDRAWN), the departing host's settle_own at its next mount,
# or the slot claim of a node that returns.  This lap runs them on a prepared 4-node
# pool cluster whose prep loaded the arm (MXFS_EXTRA_MODARGS="dl_hb_beat_thread=<arm>"
# on the prep line; the lap checks every node runs it):
#   0  followers on all four nodes, a write load on all four (one file per node,
#      appended and fsynced every 200 ms, so the lock and data paths run beside
#      the departures)
#   1  CLEAN: N4 stops its load and unmounts (bounded 60 s), a peer retires the
#      tracking (P163-CLEAN-DEPART) within 60 s, N4 mounts again (bounded 100 s)
#   2  RETIRE: N3 stops its load and departs with dbg_pr_unregister_fail=1 and
#      dbg_retire_skip_restamp=1 (tests/pr_unregister_fail_restamp.sh's crash mode:
#      its record stays RETIRE_PENDING with its key PRESENT), a peer stamps it
#      WITHDRAWN after the 30 s grace (P304-RETIRE-EXPIRED-WITHDRAWN), fences and
#      recovers it (P163-RECOVERY-COMPLETE) within 150 s, N3 mounts again
#      (bounded 100 s; settle_own if its predecessor is still pending)
#   3  the load stops; each node's file is read back on another node and must hold
#      every line its writer had fsynced; all unmount; chk_mxfs -v must be clean
# On an attachment without SCSI-PR fencing the RETIRE step's injection does nothing
# (no P301-DEPARTURE-INCOMPLETE): the step is then VACUOUS, never graded.
# GRADED from each node's window (from the lap's mark):
#   faults (BUG:/Oops/general protection/blocked for more than) on any node: FAIL
#   any P290-AUTH-CLOSED, P236-SELF-FENCE or P131-SELF-FENCE (nothing here closes an
#     authority on purpose): FAIL
#   a read-back short of the writer's fsynced count: FAIL (lost data); chk not clean: FAIL
#   LOST-CAW signals, counted per node: the -EAGAIN outcomes of a record compare-and-
#     write, P236-RELEASE-RACE, P99-GUARD-LOST, P99-UNGUARD-RACED, P130-CLAIM-RACE,
#     P305-RETIRE-OWN-CAS-LOST, P304-RETIRE-EXPIRE-WRITEFAIL,
#     P304-RETIRE-COMPLETE-WRITEFAIL, P236-RELINQ-FAIL, P236-HB-CAS-RESYNC,
#     P236-RESTAMP-REFUSED, P303-RESTAMP-REFUSED.  In arm 1 each one is an
#     INTEGRITY CANDIDATE (RESULT: EXAMINE, exit 1): a lost compare-and-write under
#     the split may be two local writers of one record racing, which the split's
#     locks must make impossible; the reader rules on each from its window.  In arm 0
#     they are counted (the one thread's shape).
#   arm 1: P-HB-MONPASS-OVER renewed_past_bound=1 is a FAIL (as in bwc2).
#   counted per node: P290-AUTH-SUSPENDED, P-HB-MON-STUCK, P-HB-RETIRE-AUTH-STOP,
#     P-DL-NOLOCK-READ-LONG, P-DL-CTXLOCK-LONG, P304-RETIRE-COMPLETED-BY-PEER,
#     P304-RETIRE-EXPIRED-WITHDRAWN, P305-RETIRE-SETTLED.
# Exit: 0 PASS, 1 FAIL or EXAMINE, 2 ABORT, 3 VACUOUS (a step did not happen).
#
# Bound (derived): arm checks 4 x 20 + followers 4 x 20 + load start 4 x 30 +
# CLEAN (unmount 70 + settlement 60 + mount 110) + RETIRE (arm 20 + unmount 70 +
# the 30 s grace, fence and recovery waited 150 + mount 110) + load stop and
# read-back 2 x 4 x 30 + four unmounts 4 x 70 + chk 70 + windows 4 x 30 = 1610 s.
set -u
ARM=${1:?arm 0|1}
LABEL=${2:?label}
case "$ARM" in 0|1) ;; *) echo "RESULT: ABORT arm must be 0 or 1"; exit 2 ;; esac
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: ABORT label=$LABEL no pool nodes: run it from a lap queue with '#@pool 4'"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_bsdep_$LABEL
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
MNT=/mnt/shared
IFS=, read -r -a NODES <<<"$MXFS_POOL_NODES"
[ "${#NODES[@]}" -ge 4 ] || { echo "RESULT: ABORT label=$LABEL needs four pool nodes ($MXFS_POOL_NODES)"; exit 2; }
N1=${NODES[0]}; N2=${NODES[1]}; N3=${NODES[2]}; N4=${NODES[3]}
ALL=("$N1" "$N2" "$N3" "$N4")
MARK="BSDEP-$LABEL-$$"
KF=/root/bsdep.$LABEL.$$.kmsg
P=/sys/module/mxfs/parameters
LD=bsdep_$LABEL
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
SV=$(modinfo -F srcversion "${MXFS_KO:-./mxfs.ko}")
echo "BSDEP start $(date -u +%FT%TZ) label=$LABEL arm=$ARM nodes=${ALL[*]} clean=$N4 retire=$N3 sv=$SV out=$OUT"

timed() { # <node> <bound> <file> <what> <cmd>
    measure "$1" "$2" "$3" '^RC=[0-9]+ MS=[0-9]+$' "$4" \
        "s=\$(date +%s%N); $5; rc=\$?; echo RC=\$rc MS=\$(( (\$(date +%s%N) - s) / 1000000 ))"
}
rcms() { grep -a '^RC=' "$1" | tail -1; }
since_mark_sum() { # <pattern> <node...>: matches from this lap's mark on, summed
    local pat=$1 n c s=0; shift
    for n in "$@"; do
        c=$(rs 15 "$n" "sed -n '/$MARK/,\$p' $KF | grep -ac '$pat'" | tr -dc '0-9')
        s=$(( s + ${c:-0} ))
    done
    echo "$s"
}
wait_for() { # <bound> <pattern> <node...>: seconds until a match, or none
    local b=$1 pat=$2 t0; shift 2; t0=$(date +%s)
    while [ $(( $(date +%s) - t0 )) -lt "$b" ]; do
        [ "$(since_mark_sum "$pat" "$@")" -ge 1 ] && { echo $(( $(date +%s) - t0 )); return 0; }
        sleep 2
    done
    echo none
}
load_start() { # <node>: append and fsync one numbered line every 200 ms until the stop file
    # The '&' is braced onto the load alone.  Unbraced, it backgrounds the whole
    # '&&' list as one subshell that keeps the ssh channel as its stdout and
    # waits on the endless loop, so the start never returns (every lapq_bmf1 lap
    # timed out rc=124 after printing LOAD_STARTED; tests/beat_mon_failstop_lap.sh
    # load_start has the same fix).
    measure "$1" 30 "$OUT/load_start_$1.txt" '^LOAD_STARTED ' "the write load on $1" \
        "mkdir -p $MNT/$LD && rm -f /root/$LD.stop /root/$LD.acked && { setsid nohup sh -c 'i=0; while [ ! -e /root/$LD.stop ]; do i=\$((i+1)); echo \"$1 \$i\" >> $MNT/$LD/$1 && sync -f $MNT/$LD/$1 && echo \$i > /root/$LD.acked; sleep 0.2; done' > /dev/null 2>&1 < /dev/null & echo LOAD_STARTED pid=\$!; }"
}
load_stop_into() { # <var> <node>: stop the load; the last line number it fsynced
    measure "$2" 30 "$OUT/load_stop_$2.txt" '^ACKED=[0-9]+$' "the write load's stop on $2" \
        "touch /root/$LD.stop; sleep 1; echo ACKED=\$(cat /root/$LD.acked 2>/dev/null || echo 0)"
    printf -v "$1" '%s' "$(sed -n 's/^ACKED=//p' "$OUT/load_stop_$2.txt" | tail -1)"
}
vac=""; failed=""

# 0  arm check, the device, followers, load
for n in "${ALL[@]}"; do
    measure "$n" 20 "$OUT/arm_$n.txt" '^ARM ' "the module on $n" \
        "echo ARM sv=\$(cat /sys/module/mxfs/srcversion) beat_thread=\$(cat $P/dl_hb_beat_thread) recheck=\$(cat $P/dl_retire_auth_recheck) mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
    a=$(grep -a '^ARM ' "$OUT/arm_$n.txt" | tail -1); echo "  $n $a"
    [[ "$a" == *"sv=$SV beat_thread=$ARM recheck=1 mounted=1"* ]] || { echo "RESULT: ABORT label=$LABEL stage=arm ($n: build, arm, re-check default or mount not as the lap needs) evidence=$OUT"; exit 2; }
done
measure "$N1" 20 "$OUT/dev.txt" '^DEV=/dev/' "the device on $N1" \
    "awk '\$2==\"$MNT\" && \$3==\"mxfs\" {print \"DEV=\" \$1}' /proc/mounts"
DEV=$(grep -a '^DEV=' "$OUT/dev.txt" | head -1); DEV=${DEV#DEV=}
for n in "${ALL[@]}"; do kmsg_follow_start "$n" "$MARK" "$KF"; done
for n in "${ALL[@]}"; do load_start "$n"; done
sleep 5

# 1  CLEAN departure of N4, its settlement by a peer, its return
load_stop_into ack4 "$N4"
timed "$N4" 70 "$OUT/clean_umount.txt" "the clean departure of $N4" "timeout 60 umount $MNT"
echo "  CLEAN $N4 unmount: $(rcms "$OUT/clean_umount.txt") (load acked $ack4 lines)"
grep -aq '^RC=0 ' "$OUT/clean_umount.txt" || { echo "RESULT: ABORT label=$LABEL stage=clean-umount evidence=$OUT"; exit 2; }
cset=$(wait_for 60 'P163-CLEAN-DEPART' "$N1" "$N2" "$N3")
echo "  CLEAN settlement on a peer (P163-CLEAN-DEPART): ${cset}"
[ "$cset" = none ] && vac="$vac clean-settlement;"
timed "$N4" 110 "$OUT/clean_mount.txt" "the return of $N4" "timeout 100 mount -t mxfs $DEV $MNT"
echo "  CLEAN $N4 return: $(rcms "$OUT/clean_mount.txt")"
grep -aq '^RC=0 ' "$OUT/clean_mount.txt" || failed="$failed $N4's return after a clean departure: $(rcms "$OUT/clean_mount.txt");"

# 2  RETIRE: N3 departs leaving RETIRE_PENDING with its key; a peer withdraws, fences, recovers
load_stop_into ack3 "$N3"
measure "$N3" 20 "$OUT/arm_retire.txt" '^ARMED ' "the retire injection on $N3" \
    "echo 1 > $P/dbg_pr_unregister_fail && echo 1 > $P/dbg_retire_skip_restamp && echo ARMED unreg_fail=\$(cat $P/dbg_pr_unregister_fail) skip_restamp=\$(cat $P/dbg_retire_skip_restamp)"
grep -aq '^ARMED unreg_fail=1 skip_restamp=1' "$OUT/arm_retire.txt" || { echo "RESULT: ABORT label=$LABEL stage=arm-retire evidence=$OUT"; exit 2; }
timed "$N3" 70 "$OUT/retire_umount.txt" "the retiring departure of $N3" "timeout 60 umount $MNT"
echo "  RETIRE $N3 unmount: $(rcms "$OUT/retire_umount.txt") (load acked $ack3 lines)"
grep -aq '^RC=0 ' "$OUT/retire_umount.txt" || { echo "RESULT: ABORT label=$LABEL stage=retire-umount evidence=$OUT"; exit 2; }
inc=$(since_mark_sum 'P301-DEPARTURE-INCOMPLETE' "$N3")
if [ "${inc:-0}" -ge 1 ]; then
    rwd=$(wait_for 90 'P304-RETIRE-EXPIRED-WITHDRAWN' "$N1" "$N2" "$N4")
    rrc=$(wait_for 60 'P163-RECOVERY-COMPLETE' "$N1" "$N2" "$N4")
    echo "  RETIRE on a peer: EXPIRED-WITHDRAWN ${rwd}, RECOVERY-COMPLETE ${rrc} after it"
    [ "$rwd" = none ] && vac="$vac retire-withdrawn;"
    [ "$rrc" = none ] && failed="$failed the withdrawn retirement of $N3 never recovered;"
else
    echo "  RETIRE: no P301-DEPARTURE-INCOMPLETE on $N3 (no SCSI-PR fencing here?): the step is VACUOUS"
    vac="$vac retire-injection;"
fi
measure "$N3" 20 "$OUT/disarm_retire.txt" '^DISARMED ' "the retire injection's disarm on $N3" \
    "echo 0 > $P/dbg_pr_unregister_fail; echo 0 > $P/dbg_retire_skip_restamp; echo DISARMED unreg_fail=\$(cat $P/dbg_pr_unregister_fail) skip_restamp=\$(cat $P/dbg_retire_skip_restamp)"
grep -aq '^DISARMED unreg_fail=0 skip_restamp=0' "$OUT/disarm_retire.txt" || { echo "RESULT: ABORT label=$LABEL stage=disarm-retire evidence=$OUT"; exit 2; }
timed "$N3" 110 "$OUT/retire_mount.txt" "the return of $N3" "timeout 100 mount -t mxfs $DEV $MNT"
echo "  RETIRE $N3 return: $(rcms "$OUT/retire_mount.txt")"
grep -aq '^RC=0 ' "$OUT/retire_mount.txt" || failed="$failed $N3's return after its retirement: $(rcms "$OUT/retire_mount.txt");"

# 3  stop the load, read every file back on another node, unmount, chk
load_stop_into ack1 "$N1"; load_stop_into ack2 "$N2"
declare -A ACK=([$N1]=$ack1 [$N2]=$ack2 [$N3]=$ack3 [$N4]=$ack4)
declare -A READER=([$N1]=$N2 [$N2]=$N1 [$N3]=$N1 [$N4]=$N2)
for w in "${ALL[@]}"; do
    r=${READER[$w]}
    measure "$r" 30 "$OUT/readback_$w.txt" '^LINES=[0-9]+ LAST=' "the read-back of $w's file on $r" \
        "f=$MNT/$LD/$w; echo LINES=\$(grep -c '^$w ' \$f 2>/dev/null) LAST=\$(tail -1 \$f 2>/dev/null | awk '{print \$2}')"
    rb=$(grep -a '^LINES=' "$OUT/readback_$w.txt" | tail -1)
    lines=$(sed -n 's/^LINES=\([0-9]*\) .*/\1/p' <<<"$rb")
    echo "  read-back of $w on $r: $rb (writer acked ${ACK[$w]})"
    [ "${lines:-0}" -ge "${ACK[$w]:-0}" ] || failed="$failed $w's file holds ${lines:-0} lines on $r, its writer fsynced ${ACK[$w]};"
done
# the final unmounts are the split's unmount tail (beat-only heartbeat, stop
# and join): each must end unmounted, and inside the 30 s stall bound
for n in "${ALL[@]}"; do
    timed "$n" 70 "$OUT/umount_end_$n.txt" "the final unmount on $n" "grep -q ' $MNT mxfs ' /proc/mounts && timeout 60 umount $MNT; ! grep -q ' $MNT mxfs ' /proc/mounts"
    um=$(rcms "$OUT/umount_end_$n.txt"); um_ms=$(sed -n 's/.* MS=\([0-9]*\)$/\1/p' <<<"$um")
    echo "  final unmount on $n: $um"
    grep -aq '^RC=0 ' "$OUT/umount_end_$n.txt" || failed="$failed $n did not unmount: $um;"
    [ "${um_ms:-99999}" -le 30000 ] || failed="$failed $n's final unmount took ${um_ms:-?} ms (over 30 s);"
done
measure "$N1" 70 "$OUT/chk.txt" '^CHK_RC=[0-9]+$' "chk_mxfs on $N1" "timeout 60 /src/mxfs/tools/chk_mxfs -v $DEV 2>&1; echo CHK_RC=\$?"
echo "  chk: $(grep -a '^CHK_RC=\|^chk_mxfs: ' "$OUT/chk.txt" | tr '\n' ' ')"
grep -aq '^chk_mxfs: filesystem clean$' "$OUT/chk.txt" && grep -aq '^CHK_RC=0$' "$OUT/chk.txt" || failed="$failed chk_mxfs not clean;"
for n in "${ALL[@]}"; do
    window_into "$OUT/kmsg_$n.txt" "$n" 30 "$MARK" "$KF"
    rs 20 "$n" "kill \$(cat $KF.pid) 2>/dev/null; rm -f $KF $KF.pid /root/$LD.stop /root/$LD.acked" > /dev/null
done

# grading, from the windows
# A lost complete-self or restamp compare-and-write of this node's own record
# prints no tag of its own, only rc=-11 (-EAGAIN) on its result line
# (dlm/disklock.c P304-RETIRE-COMPLETED-SELF, P303-RETIRE-PENDING-RESTAMPED), so
# those are matched on rc=-11 alone (a deliberate refusal such as -95 is not a
# lost write).  P236-RESTAMP-REFUSED is printed nowhere (switch_review_1113p).
LOST='P236-RELEASE-RACE\|P99-GUARD-LOST\|P99-UNGUARD-RACED\|P130-CLAIM-RACE\|P305-RETIRE-OWN-CAS-LOST\|P304-RETIRE-EXPIRE-WRITEFAIL\|P304-RETIRE-COMPLETE-WRITEFAIL\|P236-RELINQ-FAIL\|P236-HB-CAS-RESYNC\|P303-RESTAMP-REFUSED\|P304-RETIRE-COMPLETED-SELF slot=[0-9-]* node=[0-9]* rc=-11 \|P303-RETIRE-PENDING-RESTAMPED .* rc=-11 '
lost_total=0; closed_total=0; fault_total=0; over_total=0
for n in "${ALL[@]}"; do
    K="$OUT/kmsg_$n.txt"
    count_file_into f "$K" 'BUG:\|Oops\|general protection\|blocked for more than'
    count_file_into c "$K" 'P290-AUTH-CLOSED\|P236-SELF-FENCE\|P131-SELF-FENCE'
    count_file_into l "$K" "$LOST"
    count_file_into o "$K" 'P-HB-MONPASS-OVER.*renewed_past_bound=1'
    count_file_into su "$K" 'P290-AUTH-SUSPENDED'
    count_file_into st "$K" 'P-HB-MON-STUCK'
    count_file_into ra "$K" 'P-HB-RETIRE-AUTH-STOP'
    count_file_into nl "$K" 'P-DL-NOLOCK-READ-LONG'
    count_file_into cl "$K" 'P-DL-CTXLOCK-LONG'
    count_file_into cp "$K" 'P304-RETIRE-COMPLETED-BY-PEER'
    count_file_into ew "$K" 'P304-RETIRE-EXPIRED-WITHDRAWN'
    count_file_into so "$K" 'P305-RETIRE-SETTLED'
    echo "  $n: faults=$f closures=$c lost_caw=$l renewed_past_bound=$o suspended=$su mon_stuck=$st retire_auth_stop=$ra nolock_read_long=$nl ctxlock_long=$cl completed_by_peer=$cp expired_withdrawn=$ew settle_own=$so"
    [ "$l" -ge 1 ] && grep -a "$LOST" "$K" | head -5 | sed "s/^/    LOST-CAW $n: /"
    lost_total=$((lost_total + l)); closed_total=$((closed_total + c)); fault_total=$((fault_total + f)); over_total=$((over_total + o))
done
[ "$fault_total" = 0 ] || failed="$failed kernel faults=$fault_total;"
[ "$closed_total" = 0 ] || failed="$failed authority closures=$closed_total;"
[ "$ARM" = 1 ] && [ "$over_total" != 0 ] && failed="$failed renewed_past_bound=1 x$over_total;"
if [ -n "$failed" ]; then echo "RESULT: FAIL label=$LABEL arm=$ARM:$failed lost_caw=$lost_total vacuous=[${vac# }] wall=$(el)s evidence=$OUT"; exit 1; fi
if [ "$ARM" = 1 ] && [ "$lost_total" != 0 ]; then echo "RESULT: EXAMINE label=$LABEL arm=1 INTEGRITY CANDIDATES: $lost_total lost compare-and-write line(s) under the split (listed above) vacuous=[${vac# }] wall=$(el)s evidence=$OUT"; exit 1; fi
if [ -n "$vac" ]; then echo "RESULT: VACUOUS label=$LABEL arm=$ARM steps not reached:$vac lost_caw=$lost_total wall=$(el)s evidence=$OUT"; exit 3; fi
echo "RESULT: PASS label=$LABEL arm=$ARM lost_caw=$lost_total wall=$(el)s evidence=$OUT"
