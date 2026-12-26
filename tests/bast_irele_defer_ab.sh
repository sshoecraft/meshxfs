#!/bin/bash
# bast_irele_defer_ab.sh — does a node's TCP receive thread stall in an inode
# inactivation started by a BAST notification, with bast_irele_defer off and
# on, on one build?  (D-4NETMESH-MASTER-UNANSWERED-45S-WHILE-WAITING-ON-ANOTHER-
# MASTER-MKDIR-EIO)
#
# THE MECHANISM (H-RECV-IPUT, on the record).  __mxfs_dlm_bast_notify runs on
# the peer receive thread and can drop an inode's last reference; the evict
# inactivates inline and takes the inode's cluster lock, whose grant only that
# receive thread can deliver, so it waits out the acquire ladder (lapq_pme4c7
# arm 3: test2's receive thread 61 s in xfs_inactive of ino=142) and no message
# reaches the node meanwhile: peers' requests for what it masters go
# unreceipted (P958-ACQ-DEGRADED) and its own lookups fail EIO.
# bast_irele_defer=1 marks such an inode so its inactivation runs on the inodegc
# worker instead.
#
# THE LAP.  One prep of MXFS_CONFIG on the queue's pool nodes; then ARMS runs of
# tests/mpath/pathload.py with no fault, ARM_S seconds each, on one mount, the
# parameter written on every node before each (no module argument: the same build
# and prep for both arms).  lookup_iget_estale_relookup is held at 0 in every arm,
# the condition pme4c7's stall ran in, so the only variable is bast_irele_defer.
# Per arm and node, from the kernel log between the arm's marks:
#   recv_stall   P-SYNC-INACT-SLOW lines whose stack runs through
#                v5_peer_msg_cb_tcp (the receive thread inactivating)
#   degraded     P958-ACQ-DEGRADED (a live master unreceipted for its bound)
#   ladder_to    P-ACQ-LADDER-END ... rc=-110
#   last_irele   P-BAST-LAST-IRELE (the instrument: a BAST dropping a last reference)
#   deferred     P-BAST-INACT-DEFERRED (the fix's path taken)
# and the load's report (errors, EIO, double grants).
#
# VERDICT (written before the first lap):
#   REPRODUCED  an arm at 0 has recv_stall >= 1 or degraded >= 1, AND last_irele >= 1 in that
#               same arm; control arms with no last_irele at all = VACUOUS whatever else they show
#   FIXED       (needs REPRODUCED) every arm at 1 has recv_stall = 0, degraded = 0, no
#               EIO in the load, no double grant, and deferred >= 1 (the path ran)
#   VACUOUS     no arm at 0 reproduced (the race was not reached)
#   FAIL        an arm at 1 with a stall, a degraded wait, an EIO or a double grant
#   ABORT       prep, build, mount, parameter or capture failed
#
# BOUNDS (derived): prep 300 s; each arm 20 + 30 + ARM_S + 60 + 20 s; logs 120 s.
# At ARMS="0 1 0 1 0 1" ARM_S=120: 300 + 6 x 250 + 120 = 1920 s; queue bound 2000.
# Usage: tests/bast_irele_defer_ab.sh <label>
# Env:   MXFS_NODE_LIST (required), MXFS_CONFIG (4/net/mesh/direct), ARMS, ARM_S
# Exit 0 FIXED, 1 FAIL, 2 ABORT, 3 VACUOUS.
set -u
LABEL=${1:?label}
cd "$(dirname "$0")/.." || exit 2
NREPO=/src/$(basename "$PWD")
export MXFS_CONFIG=${MXFS_CONFIG:-4/net/mesh/direct}
ARMS=${ARMS:-"0 1 0 1 0 1"}
ARM_S=${ARM_S:-120}
case "$ARM_S$(tr -d ' ' <<<"$ARMS")" in *[!0-9]*) echo "RESULT: ABORT label=$LABEL -- ARMS and ARM_S must be numbers"; exit 2 ;; esac
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_birdefer_$LABEL
mkdir -p "$OUT"
fails=0
. tests/lib/rig.sh
. tests/lib/lap_load.sh
[ -n "${MXFS_NODE_LIST:-}" ] || { echo "RESULT: ABORT label=$LABEL -- no MXFS_NODE_LIST evidence=$OUT"; exit 2; }
IFS=, read -r -a ALLN <<<"$MXFS_NODE_LIST"
NN=${MXFS_CONFIG%%/*}
[ "${#ALLN[@]}" -ge "$NN" ] && [ "$NN" -ge 2 ] || { echo "RESULT: ABORT label=$LABEL -- $MXFS_CONFIG needs $NN nodes evidence=$OUT"; exit 2; }
NODES=("${ALLN[@]:0:$NN}")
PARM=/sys/module/mxfs/parameters
KNOB=$PARM/bast_irele_defer
MNT=/mnt/shared
MARK="BIRDEFER-$LABEL-$$"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
want=$(modinfo -F srcversion "${MXFS_KO:-mxfs.ko}")
echo "=== bast_irele_defer_ab label=$LABEL $MXFS_CONFIG [${NODES[*]}] arms=[$ARMS] arm_s=$ARM_S build=$want out=$OUT $(date -u +%FT%TZ) ==="

MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" prep_cluster > "$OUT/prep.log" 2>&1
prc=$?
echo "STAGE prep rc=$prc wall=$(el)s"
[ $prc = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "RESULT: ABORT label=$LABEL stage=prep evidence=$OUT"; exit 2; }
for n in "${NODES[@]}"; do
    measure "$n" 20 "$OUT/${n}_info.txt" '^INFO sv=' "$n's build, mount, parameter and stream" \
        "echo INFO sv=\$(cat /sys/module/mxfs/srcversion) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) knob=\$(test -w $KNOB && cat $KNOB || echo none) stream=\$(test -s /root/dmesg.stream && echo 1 || echo 0); echo $MARK > /dev/kmsg"
    echo "  $(cat "$OUT/${n}_info.txt")"
    ck "$n runs the queue's build" "$(field "$OUT/${n}_info.txt" sv)" "$want"
    ck "$n has the volume mounted" "$(field "$OUT/${n}_info.txt" m)" 1
    ck "$n has /root/dmesg.stream" "$(field "$OUT/${n}_info.txt" stream)" 1
    [ "$(field "$OUT/${n}_info.txt" knob)" != none ] || { echo "  FAIL $n's build has no $KNOB"; fails=$((fails + 1)); }
done
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL stage=setup evidence=$OUT"; exit 2; }

LD=""; LOADS=0
lap_exit() {
    [ "$LOADS" = 1 ] && [ -n "$LD" ] && lap_load_end "$LD" "$OUT" "${NODES[@]}" > /dev/null
    for n in "${NODES[@]}"; do rs 15 "$n" "echo 0 > $KNOB; echo 8 > $PARM/lookup_iget_estale_relookup" > /dev/null 2>&1; done
}
trap lap_exit EXIT

k=0
A_VAL=(); A_ERR=(); A_EIO=(); A_DG=(); A_BAD=()
for v in $ARMS; do
    k=$((k + 1)); mkdir -p "$OUT/arm$k"; LD=/run/birdefer_${LABEL}_$k
    for n in "${NODES[@]}"; do
        measure "$n" 20 "$OUT/arm$k/${n}_set.txt" '^SET v=[0-9]+ r=[0-9]+$' "$n's parameters for arm $k" \
            "echo $v > $KNOB && echo 0 > $PARM/lookup_iget_estale_relookup && echo '$MARK-arm$k-start' > /dev/kmsg && echo SET v=\$(cat $KNOB) r=\$(cat $PARM/lookup_iget_estale_relookup)"
        ck "arm $k: $n's bast_irele_defer reads back" "$(field "$OUT/arm$k/${n}_set.txt" v)" "$v"
    done
    [ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL stage=arm$k-set evidence=$OUT"; exit 2; }
    LOADS=1
    lap_load_prefix $(( 2 * (ARM_S + 60) ))
    for n in "${NODES[@]}"; do
        measure "$n" 30 "$OUT/arm$k/${n}_load_start.txt" '^LOAD_STARTED$' "$n's load for arm $k" \
            "rm -rf $LD; mkdir -p $LD; rm -f $LD.stop; nohup setsid $LAP_LOAD_PFX python3 $NREPO/tests/mpath/pathload.py run $n $MNT $LD $LD.stop > $LD.out 2>&1 < /dev/null & echo LOAD_STARTED"
    done
    sleep "$ARM_S"
    lap_load_end "$LD" "$OUT/arm$k" "${NODES[@]}"
    LOADS=0
    A_VAL[$k]=$v; A_ERR[$k]=0; A_EIO[$k]=0; A_DG[$k]=0; A_BAD[$k]=0
    for n in "${NODES[@]}"; do
        rs 15 "$n" "echo '$MARK-arm$k-end' > /dev/kmsg" > /dev/null
        le=$OUT/arm$k/${n}_load_end.txt
        pl=$(grep -a '^PATHLOAD ' "$le" | tail -1)
        [ -n "$pl" ] || { echo "  FAIL arm $k: $n's load printed no report"; A_BAD[$k]=$((A_BAD[$k] + 1)); continue; }
        e=$(sed -n 's/.* err=\([0-9]*\).*/\1/p' <<<"$pl"); d=$(sed -n 's/.*double_grant=\([0-9]*\).*/\1/p' <<<"$pl")
        eio=$(awk '/^--- failed operations/{f=1;next} /^--- /{f=0} f && / ERR EIO/' "$le" | grep -ac .)
        A_ERR[$k]=$((A_ERR[$k] + ${e:-0})); A_EIO[$k]=$((A_EIO[$k] + eio)); A_DG[$k]=$((A_DG[$k] + ${d:-0}))
        echo "  arm $k v=$v $n: ${pl#PATHLOAD } eio=$eio"
    done
done
LD=""

pids=()
for n in "${NODES[@]}"; do
    ( timeout 120 "$SSH" "$n" "gzip -c /root/dmesg.stream" < /dev/null 2>/dev/null > "$OUT/${n}_dmesg_stream.gz" ) & pids+=($!)
done
wait "${pids[@]}"
for n in "${NODES[@]}"; do
    m=$(zcat "$OUT/${n}_dmesg_stream.gz" 2>/dev/null | grep -acF -- "$MARK-arm$k-end")
    [ "${m:-0}" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL stage=kernel-log -- $n's log lacks the last arm's end mark evidence=$OUT"; exit 2; }
done
declare -A S_STALL S_DEG S_LTO S_LAST S_DEF
repro=0; fixbad=0; fixdef=0
for i in $(seq 1 "$k"); do
    S_STALL[$i]=0; S_DEG[$i]=0; S_LTO[$i]=0; S_LAST[$i]=0; S_DEF[$i]=0
    for n in "${NODES[@]}"; do
        f=$OUT/arm$i/${n}_kmsg.txt
        zcat "$OUT/${n}_dmesg_stream.gz" | awk -v a="$MARK-arm$i-start" -v b="$MARK-arm$i-end" 'index($0, a) {f=1} f; index($0, b) {f=0}' > "$f"
        st=$(awk '/P-SYNC-INACT-SLOW/{w=1; next} w && /v5_peer_msg_cb_tcp/{c++; w=0} w && /\]---|^\[.*mxfs: P/{if (!/Call Trace|<TASK>|\?/) w=0} END{print c+0}' "$f")
        dg=$(grep -ac 'P958-ACQ-DEGRADED ' "$f"); lt=$(grep -ac 'P-ACQ-LADDER-END .*rc=-110' "$f")
        la=$(grep -ac 'P-BAST-LAST-IRELE' "$f"); df=$(grep -ac 'P-BAST-INACT-DEFERRED' "$f")
        S_STALL[$i]=$((S_STALL[$i] + st)); S_DEG[$i]=$((S_DEG[$i] + dg)); S_LTO[$i]=$((S_LTO[$i] + lt))
        S_LAST[$i]=$((S_LAST[$i] + la)); S_DEF[$i]=$((S_DEF[$i] + df))
    done
    echo "  arm $i v=${A_VAL[$i]}: recv_stall=${S_STALL[$i]} degraded=${S_DEG[$i]} ladder_to=${S_LTO[$i]} last_irele=${S_LAST[$i]} deferred=${S_DEF[$i]} load_errors=${A_ERR[$i]} eio=${A_EIO[$i]} double_grant=${A_DG[$i]} bad_loads=${A_BAD[$i]}"
    [ "${A_BAD[$i]}" = 0 ] || { echo "RESULT: ABORT label=$LABEL stage=arm$i-load evidence=$OUT"; exit 2; }
    if [ "${A_VAL[$i]}" = 0 ]; then
        ctl_last=$(( ${ctl_last:-0} + S_LAST[$i] ))
        # a control stall counts only beside a last release inside the BAST path
        if [ "${S_LAST[$i]}" -ge 1 ] && { [ "${S_STALL[$i]}" -ge 1 ] || [ "${S_DEG[$i]}" -ge 1 ]; }; then
            repro=$((repro + 1))
        fi
    else
        [ "${S_STALL[$i]}" = 0 ] && [ "${S_DEG[$i]}" = 0 ] && [ "${A_EIO[$i]}" = 0 ] && [ "${A_DG[$i]}" = 0 ] || fixbad=$((fixbad + 1))
        fixdef=$((fixdef + S_DEF[$i]))
    fi
done
if [ "$fixbad" -gt 0 ]; then echo "RESULT: FAIL label=$LABEL fix_arms_bad=$fixbad control_reproduced=$repro evidence=$OUT"; exit 1; fi
# director 21:25Z: a control that never dropped a last reference inside the BAST
# path never met the mechanism, whatever the stall numbers say
if [ "${ctl_last:-0}" = 0 ]; then echo "RESULT: VACUOUS label=$LABEL the control arms logged no P-BAST-LAST-IRELE: the mechanism was not reached evidence=$OUT"; exit 3; fi
if [ "$repro" = 0 ]; then echo "RESULT: VACUOUS label=$LABEL no control arm reproduced (fix arms clean, deferred=$fixdef) evidence=$OUT"; exit 3; fi
if [ "$fixdef" = 0 ]; then echo "RESULT: VACUOUS label=$LABEL control reproduced in $repro arm(s) but no fix arm took the deferral evidence=$OUT"; exit 3; fi
echo "RESULT: FIXED label=$LABEL control_reproduced=$repro fix_deferred=$fixdef evidence=$OUT"
exit 0
