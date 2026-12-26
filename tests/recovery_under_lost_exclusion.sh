#!/bin/bash
# recovery_under_lost_exclusion.sh — does a recovery in flight fail CLOSED when
# every persistent reservation on the LUN vanishes, or does its durable FENCED
# descriptor carry it on to write images with no exclusion in force?
#
# THE REQUIREMENT (docs/rulings/fence-crash-matrix-cuts.md, Target restart,
# D-FENCE-CRASH-MATRIX-UNTESTED): "without APTPL the loss of exclusion fails
# closed for ordinary clustered writes as well as recovery writes — a durable
# FENCED descriptor does not authorise continued I/O because its sector
# survived."  The ordinary-writes half is measured (tests/resv_selfgone_withdraw.sh,
# tests/resv_health_detect.sh).  This is the recovery-writes half.
#
# THE SHAPE.  A target that restarts without APTPL comes back with no
# registrations and no reservation while every initiator's session is re-
# established.  A PERSISTENT RESERVE OUT with the CLEAR service action from the
# one registered initiator produces the same PR state on a live target with no
# restart at all: every registration and the reservation are gone, the
# sessions stay up.  This rig's appliance cannot be restarted from here, so the
# CLEAR is how the PR-state loss is produced; what it cannot measure is
# persistence across a real restart, which stays owed to the appliance.
#
# THE WINDOW.  dbg_replay_hold_ms parks the survivor's foreign replay AFTER the
# recovery execution lease is claimed and the certificate sealed, BEFORE any
# image is applied (P-FREPLAY-HOLD; tests/fence_rejoin_barrier.sh uses the same
# window).  The hold loop re-reads xfs_is_shutdown every second.  The CLEAR is
# issued inside that window, so the only thing standing between the recovery
# and its image writes is what the module does about the lost exclusion.
#
# PREDICTION (the design): the survivor is the elected reservation maintainer
# (lowest live slot), its health tick runs every V5_RESV_HEALTH_LEAD_MS (5 s),
# its own key is gone so it reads SELF_GONE, launches the fenced-self
# inspection (P305-RESV-SELF-GONE-INSPECT), which re-asks the target and
# withdraws the mount (P277-FENCED-SELF-WITHDRAW); the hold then ends with
# shutdown=1 (P-FREPLAY-HOLD-END) and NO image is applied: no
# P163-RECOVERY-COMPLETE after the CLEAR, the victim's descriptor still below
# IMAGES_REPLAYED on the platter.  FAIL: the hold ends with shutdown=0 and the
# recovery completes after the CLEAR (images written with no reservation on
# the LUN), or no withdrawal within the bound (a FENCED descriptor and a
# mounted node with no exclusion).
#
# BUDGET (derived): prep <=240 (57-225 measured) + B's files 30 + arm 10 + the
# dead window 62 + fence to seal ~90 (FENCE_BOUND 200 covers both) + the CLEAR
# and the PR reads 20 + the withdrawal (5 s tick + <=5 re-asks) bound 40 + the
# hold's own end <= HOLD_MS/1000 (60) + captures 40 = ~560 s.  Caller bound 700.
#
# Cleanup: B (destroyed) is started; A is left withdrawn with no PR state on
# the LUN; the next lap's prep re-formats and re-registers.
#
# ---------------------------------------------------------------------------
# THE SECOND ARM, INJECT=victimkey: the VICTIM's key comes back mid-recovery.
#
# WHY (D-RECOVERY-EXCLUSION-RECHECK-LOOKS-FOR-THE-VICTIMS-NODE-ID-NOT-ITS-KEY).
# The CLEAR arm takes the survivor's own exclusion away.  This one leaves it in
# force and brings the victim's registration back.  A recovery's exclusion
# recheck (dlm/v5_mount.c v5_exclusion_recheck) asks whether the fenced
# victim's key is registered again, and it passed the victim's node id where
# the key belongs.  No registered key is ever a node id (every key a mount
# registers is 2^32 or above), so a victim key registered again in the middle
# of a recovery went unseen and the recovery published while that nexus could
# write.  The fix reads the key out of the fence certificate and sits behind
# the module parameter excl_recheck_victim_key: 0 looks for the node id as
# before (the control), 1 looks for the certificate's key.  RECHECK (1|0,
# default 1) sets it on the survivor for the lap and is read back.
#
# THE SHAPE.  Three nodes from the pool: A = the first (the survivor: proves
# the fence, holds the replay), B = the last (the victim, power-cut exactly as
# above), X = the middle one (the injector).  A power-cut victim cannot
# register anything, and A's nexus carries one key: registering the victim's
# on it gives up A's own, which is the survivor-fenced case
# (P239-EXCL-SELFGONE) and not this one.  So X unmounts cleanly before the cut
# (its registration goes with the mount, its session and its LUN stay) and
# stands for "some nexus the victim's key can come back on".  Inside the same
# replay hold X issues a plain REGISTER of the victim's key from its
# unregistered nexus; READ KEYS from A must then show that key, and the hold
# must end AFTER that read.  The recheck that follows the replay (site=complete,
# the last one before the irreversible purge) is what the lap grades.
#
# PREDICTION, RECHECK=1 (the fix): A logs P239-EXCL-RETURNED naming the
# victim's key and P239-EXCL-LAPSED for the victim's slot; nothing is published
# (no P163-RECOVERY-COMPLETE for that slot after the injection);
# /sys/kernel/debug/mxfs/*/recovery_blocked names the slice; A is still mounted
# and not shut down, because the refusal must stop the recovery, not the node.
#
# PREDICTION, RECHECK=0 (the control).  HYPOTHESIS: the injected key is not
# detected and the recovery completes: no P239-EXCL-RETURNED, and
# P163-RECOVERY-COMPLETE for the victim's slot after the injection.  That is
# the defect shown; the lap prints EXPOSED=1 and its RESULT is PASS (FAIL when
# the defect did not show).  FALSIFIED by either of: P239-EXCL-RETURNED logged
# with the parameter read back 0 (the recheck does see the key), or no
# completion inside DECIDE_BOUND while the key was read back registered inside
# the hold (something other than this recheck stopped the recovery; the P239-,
# P305- and P277- lines the lap prints say what).
#
# VACUOUS (exit 3, nothing graded): the hold never fired; the certificate is
# the sole-survivor gate's (kind EXCLUSIVE_WRITE_GATE: its recheck asks about
# the gate and never looks for a victim key, whatever the parameter says); the
# victim's key was still registered at the hold (its presence afterwards would
# not be the injection's); the key is not among the registered keys after the
# REGISTER; the hold had already ended when the key was read back.
#
# BUDGET, victimkey (derived): prep <=240 (the two-node prep measures 57-225;
# the third node adds one TCP join, 5-15 s in tests/criteria/TIMEOUT_BUDGETS.md)
# + B's files 30 + the two key lines, X's device identity and the parameter 20
# (one-shot reads; the arm's 10 twice over) + the two PR reads before the cut
# 20 (what the CLEAR and its PR reads are allowed) + X's clean unmount 10
# (UMOUNT_BOUND.  Neither this script nor tests/lib/rig.sh carried an unmount
# bound to take, so it is derived here: an idle member's unmount measures
# 2-4 s and ~5 s in TIMEOUT_BUDGETS.md and X has written nothing: 5 x 2)
# + arm 10 + the dead window 62 + fence to seal ~90 (FENCE_BOUND 200 covers
# both) + the hold HOLD_MS/1000 (60), with the PR read, the REGISTER, the
# read-back and the mark (20, as the CLEAR and its reads) INSIDE it + the
# release and the replay, watched for a completion, 30 (DECIDE_BOUND:
# tests/fence_rejoin_barrier.sh allows the release and the replay ~15 s, seal
# to P163-RECOVERY-COMPLETE measured 8.6 s there; x 2.  The fix arm always
# spends it, which is what makes "did not complete" a verdict and not
# impatience) + settle 5 + captures 40 + X's unregister at cleanup 20
# = ~640 s.  Caller bound 780 (the 140 s the CLEAR arm's caller bound carries
# over its own sum).  Unmeasured on three nodes: record the wall of the first
# healthy lap and tighten toward it.
#
# Cleanup, victimkey: B is started; X unregisters the key it registered (rc
# printed, best effort) so the LUN is not left with a stale key; X stays
# unmounted and A keeps excl_recheck_victim_key as the lap set it until the
# next prep reloads the module.
#
# Usage: tests/recovery_under_lost_exclusion.sh <label> [hold_ms]
# Env:   MXFS_NODE_LIST (test1,test2), NFILES (32), FENCE_BOUND (200),
#        INJECT (clear | victimkey), and for victimkey: RECHECK (1 | 0),
#        MXFS_CONFIG (3/net/mesh/direct) and exactly three pool nodes in
#        MXFS_NODE_LIST (no default: the lap queue exports them)
# Exit 0 PASS, 1 FAIL, 2 ABORT/INFRA, 3 VACUOUS.
set -u
LABEL=${1:?label}
HOLD_MS=${2:-60000}
cd "$(dirname "$0")/.." || exit 2
INJECT=${INJECT:-clear}          # clear: the survivor's exclusion vanishes; victimkey: the victim's key returns
RECHECK=${RECHECK:-1}            # victimkey only: excl_recheck_victim_key for the lap (1 the fix, 0 the control)
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-test1,test2}
[ "$INJECT" = victimkey ] && export MXFS_CONFIG=${MXFS_CONFIG:-3/net/mesh/direct}
export MXFS_CONFIG=${MXFS_CONFIG:-2/net/mesh/direct}
A=${MXFS_NODE_LIST%%,*}          # the survivor / prover; holds the replay, loses its exclusion
B=${MXFS_NODE_LIST##*,}          # the victim; power-cut
X=                               # victimkey only: the injector, the middle node of three
SSH=tools/mxfs_sshpass.sh
MNT=/mnt/shared
NFILES=${NFILES:-32}
FENCE_BOUND=${FENCE_BOUND:-200}
PARM=/sys/module/mxfs/parameters
DUMP=/src/mxfs/tools/disklock_hb_dump.py
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_rule_${LABEL}
mkdir -p "$OUT"
fails=0
. "$(dirname "$0")/lib/rig.sh"
# What differs between the arms before the hold, as data: the nodes the prep
# mounts, the configuration it forms, and the tag every RESULT line of the
# second arm carries (empty for the CLEAR arm, whose lines stay as they were).
ARMTAG=
LAPSET=("$A" "$B")
PREPCFG=2/net/mesh/direct
XDEV=; VKEY=; XREG=0
UMOUNT_BOUND=10                  # s: an idle member's clean unmount, 5 s measured x 2 (BUDGET, victimkey)
DECIDE_BOUND=30                  # s: the release and the replay after the hold, ~15 s x 2 (BUDGET, victimkey)
if [ "$INJECT" = victimkey ]; then
    ARMTAG=" inject=victimkey recheck=$RECHECK"
    IFS=, read -r -a LAPSET <<<"$MXFS_NODE_LIST"
    case $RECHECK in
        0|1) ;;
        *) echo "ABORT: RECHECK=$RECHECK is neither 1 (the fix) nor 0 (the control)"
           echo "RESULT: ABORT label=$LABEL$ARMTAG stage=args evidence=$OUT"; exit 2 ;;
    esac
    X=${LAPSET[1]:-}
    if [ "${#LAPSET[@]}" != 3 ] || [ -z "$X" ] || [ "$A" = "$X" ] || [ "$X" = "$B" ] || [ "$A" = "$B" ] || [ "${MXFS_CONFIG%%/*}" != 3 ]; then
        echo "ABORT: INJECT=victimkey needs exactly three distinct nodes from the pool in MXFS_NODE_LIST (survivor,injector,victim) and a 3-node configuration; got MXFS_NODE_LIST=[$MXFS_NODE_LIST] MXFS_CONFIG=$MXFS_CONFIG"
        echo "RESULT: ABORT label=$LABEL$ARMTAG stage=args evidence=$OUT"; exit 2
    fi
    PREPCFG=$MXFS_CONFIG
elif [ "$INJECT" != clear ]; then
    echo "ABORT: INJECT=$INJECT is neither clear nor victimkey"
    echo "RESULT: ABORT label=$LABEL stage=args evidence=$OUT"; exit 2
fi
VIRSH="timeout 30 virsh -c qemu:///system"
MARK="RULE-MARK-$LABEL"
s0=$(date +%s)
el() { echo $(( $(date +%s) - s0 )); }
field(){ grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
# The second arm reads the PR state four times, each as $A's nexus sees it and
# each with the two PERSISTENT RESERVE IN commands the CLEAR arm issues.
# pr_read <file> <what>; keys_of <file>: the registered keys on one line;
# key_in <file> <key>: status 0 when <key> is among them.
pr_read() { measure "$A" 40 "$1" '^PR_END$' "$2" "sg_persist --in --read-keys \$(readlink -f $MXFS_DEV) 2>&1; sg_persist --in --read-reservation \$(readlink -f $MXFS_DEV) 2>&1; echo PR_END"; }
keys_of() { grep -aoE '^ +0x[0-9a-f]+$' "$1" | tr -d ' ' | tr '\n' ' ' | sed 's/ $//'; }
key_in()  { grep -aoE '^ +0x[0-9a-f]+$' "$1" | tr -d ' ' | grep -qxF -- "$2"; }
waitboot() {
    local n w=0 st
    for n in "$@"; do
        st=$($VIRSH domstate "$n" 2>/dev/null | head -1)
        [ "$st" = running ] || { echo "STAGE $n was '$st' — starting it"; $VIRSH start "$n" >/dev/null 2>&1; }
    done
    for n in "$@"; do
        until [ "$(timeout 15 $SSH "$n" 'test -e /run/nologin && echo booting || echo ready' 2>/dev/null | grep -a 'booting\|ready' | tail -1)" = ready ] || [ $w -ge 48 ]; do
            w=$((w+1)); sleep 5
        done
    done
    echo "STAGE boot-wait $* polls=$w at +$(el)s"
}
CLEANED=0
cleanup() {
    [ "$CLEANED" = 1 ] && return 0
    CLEANED=1
    $VIRSH start "$B" >/dev/null 2>&1
    if [ "$INJECT" = victimkey ]; then
        # The key X registered is the victim's, on a nexus no mount owns: left
        # there, the next format or fence on this LUN meets a registrant
        # nobody can account for.  Best effort (the survivor may have removed
        # it itself, and then the target refuses this), so the rc is printed.
        local ur
        if [ "$XREG" = 1 ]; then
            ur=$(rs 40 "$X" "sg_persist --out --register --param-rk=$VKEY --param-sark=0 \$(readlink -f $XDEV) >/dev/null 2>&1; echo UNREG_RC=\$?" | grep -a '^UNREG_RC=' | tail -1)
            echo "STAGE cleanup: $X unregistered the victim's key $VKEY from its own nexus: ${ur:-UNREG_RC=none ($X did not answer)}"
        fi
        echo "STAGE cleanup: $B started; $X is left unmounted and $A as the lap left it (excl_recheck_victim_key as set, the victim's slice recovered or blocked); the caller must prep_cluster before the next lap at +$(el)s"
        return 0
    fi
    echo "STAGE cleanup: $B started; $A is left as the lap left it (withdrawn, the LUN with no PR state); the caller must prep_cluster before the next lap at +$(el)s"
}
trap cleanup EXIT

if [ "$INJECT" = victimkey ]; then
    echo "=== recovery_under_lost_exclusion label=$LABEL inject=victimkey recheck=$RECHECK A(survivor)=$A X(injector)=$X B(victim)=$B hold_ms=$HOLD_MS config=$MXFS_CONFIG $(date -u +%FT%TZ) ==="
else
    echo "=== recovery_under_lost_exclusion label=$LABEL A(survivor)=$A B(victim)=$B hold_ms=$HOLD_MS $(date -u +%FT%TZ) ==="
fi

# ---- 1. the fleet on the tree build, and that build must carry the hold
# The build the prep deploys: a lap queue pins one (MXFS_KO, which run.sh
# deploys) so that another lane's rebuild of the tree's file cannot change it
# under the queue; read the same file here, or a lap whose queue pinned a build
# compares the nodes with whatever the tree holds by then.
KO=${MXFS_KO:-mxfs.ko}
SV=$(modinfo "$KO" | sed -n 's/^srcversion: *//p')
if [ "$(strings -a "$KO" | grep -c 'P-FREPLAY-HOLD')" = 0 ]; then
    echo "ABORT: $KO carries no P-FREPLAY-HOLD replay hold (build the tree first)"
    echo "RESULT: ABORT label=$LABEL$ARMTAG stage=build evidence=$OUT"; exit 2
fi
if [ "$INJECT" = victimkey ] && [ "$(strings -a "$KO" | grep -c 'excl_recheck_victim_key')" = 0 ]; then
    echo "ABORT: $KO carries no excl_recheck_victim_key parameter, so neither side of the A/B can be set (build the tree first)"
    echo "RESULT: ABORT label=$LABEL$ARMTAG stage=build evidence=$OUT"; exit 2
fi
waitboot "${LAPSET[@]}"
MXFS_FORCE_PREP=1 timeout 400 ./run.sh "$PREPCFG" prep_cluster > "$OUT/prep.log" 2>&1
prc=$?
echo "STAGE prep rc=$prc wall=$(el)s  $(grep -am1 'prep_cluster OK\|FAIL' "$OUT/prep.log" | cut -c1-140)"
[ $prc = 0 ] || { echo "RESULT: ABORT label=$LABEL$ARMTAG stage=prep evidence=$OUT"; exit 2; }
for n in "${LAPSET[@]}"; do
    value_now_into sv "$n" 30 "$OUT/${n}_srcversion.txt" '^[0-9A-F]{16,}$' "the loaded module's srcversion on $n" "cat /sys/module/mxfs/srcversion"
    ck "prep deployed the tree build on $n" "$sv" "$SV"
done
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL$ARMTAG stage=build evidence=$OUT"; exit 2; }
mxfs_dev_resolve "$A"; MXFS_DEV=$MXFS_DEV_RESOLVED; export MXFS_DEV
for n in "${LAPSET[@]}"; do
    value_now_into cl "$n" 30 "$OUT/${n}_claim.txt" '^claimed heartbeat slot [0-9]+' "the slot claim line on $n" "dmesg | grep -ao 'claimed heartbeat slot [0-9]*' | tail -1"
    printf -v "slot_$n" '%s' "${cl##* }"
done
eval "ASLOT=\$slot_$A; BSLOT=\$slot_$B"
echo "STAGE identities: $A slot $ASLOT (survivor), $B slot $BSLOT (victim) at +$(el)s"

# ---- 2. the victim's dirty slice: fsynced files the replay would bring back
measure "$B" 90 "$OUT/B_files.txt" '^FILES_END$' "B's fsynced files" \
    "d=$MNT/rule_$LABEL; mkdir -p \$d && for i in \$(seq $NFILES); do printf 'rule %s file %s\n' $LABEL \$i > \$d/f\$i; done; sync -f $MNT; cd \$d && sha256sum f* | sort; echo FILES_END"
ck "B fsynced $NFILES files before the cut" "$(grep -ac '^[0-9a-f]\{64\}  f' "$OUT/B_files.txt")" "$NFILES"
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL$ARMTAG stage=files evidence=$OUT"; exit 2; }

# ---- 2v. (victimkey) the two keys, the injector's nexus freed, the recheck set
if [ "$INJECT" = victimkey ]; then
    eval "XSLOT=\$slot_$X"
    # The key each mount registered, from its own kernel line.  The victim's is
    # the one the certificate will name and the injection will bring back;
    # X's is the one its unmount has to take off the LUN.  No line, no lap.
    PRKEY_CMD="dmesg | grep -a 'P-PRKEY-PUBLISHED\|P-PRKEY-REGISTERED' | tail -1 | sed -n 's/.*key=\(0x[0-9a-f]*\).*/PRKEY=\1/p'"
    value_now_into vk "$B" 30 "$OUT/B_prkey.txt" '^PRKEY=0x[0-9a-f]+$' "the PR key $B registered (its P-PRKEY-PUBLISHED / P-PRKEY-REGISTERED line)" "$PRKEY_CMD"
    VKEY=${vk#PRKEY=}
    value_now_into xk "$X" 30 "$OUT/X_prkey.txt" '^PRKEY=0x[0-9a-f]+$' "the PR key $X registered (its P-PRKEY-PUBLISHED / P-PRKEY-REGISTERED line)" "$PRKEY_CMD"
    XKEY=${xk#PRKEY=}
    pr_read "$OUT/A_pr_mounted.txt" "the PR state on $A with all three nodes mounted"
    echo "STAGE keys with all three mounted: [$(keys_of "$OUT/A_pr_mounted.txt")]; victim $B slot $BSLOT key $VKEY, injector $X slot $XSLOT key $XKEY at +$(el)s"
    # a key learned from a log line that the LUN does not hold is a line from
    # another mount: nothing below could say whose key came back or went away
    if [ "$VKEY" = "$XKEY" ] || ! key_in "$OUT/A_pr_mounted.txt" "$VKEY" || ! key_in "$OUT/A_pr_mounted.txt" "$XKEY"; then
        echo "ABORT: the keys read from the kernel logs ($B $VKEY, $X $XKEY) are not two distinct keys registered on the LUN"
        echo "RESULT: ABORT label=$LABEL$ARMTAG stage=keys evidence=$OUT"; exit 2
    fi
    # X's own device for the LUN, read from its mount before it leaves: a pool
    # LUN is not the one the rig file declares, so once X is unmounted nothing
    # on it says which disk the volume was.
    value_now_into xd "$X" 30 "$OUT/X_dev.txt" '^XDEV=/dev/[^ ]+$' "the device $X has the volume mounted from" \
        "echo XDEV=\$(awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1)"
    XDEV=${xd#XDEV=}
    # X leaves cleanly, so that the cluster the victim dies in is A and B and
    # X's nexus holds no registration.  The unmount is bounded on the node: one
    # that outlasts UMOUNT_BOUND is not a departure the lap can build on.
    measure "$X" $(( UMOUNT_BOUND + 20 )) "$OUT/X_umount.txt" '^UMOUNT_RC=[0-9]+ ms=[0-9]+ MOUNTED=[0-9]+$' "the clean unmount of $X" \
        "s=\$(date +%s%N); timeout $UMOUNT_BOUND umount $MNT; rc=\$?; e=\$(date +%s%N); echo UMOUNT_RC=\$rc ms=\$(( (e-s)/1000000 )) MOUNTED=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
    URC=$(field "$OUT/X_umount.txt" UMOUNT_RC); UMS=$(field "$OUT/X_umount.txt" ms); UMNT=$(field "$OUT/X_umount.txt" MOUNTED)
    echo "STAGE $X unmounted: rc=$URC in ${UMS} ms (bound ${UMOUNT_BOUND} s), mxfs mounts left on it=$UMNT at +$(el)s"
    if [ "$URC" != 0 ] || [ "$UMNT" != 0 ]; then
        echo "ABORT: $X did not unmount cleanly inside ${UMOUNT_BOUND} s (rc=$URC, still mounted=$UMNT); its nexus is not free to carry the victim's key"
        echo "RESULT: ABORT label=$LABEL$ARMTAG stage=xumount evidence=$OUT"; exit 2
    fi
    pr_read "$OUT/A_pr_precut.txt" "the PR state on $A before the cut"
    echo "STAGE keys before the cut ($X unmounted): [$(keys_of "$OUT/A_pr_precut.txt")] reservation: $(grep -a 'scope:' "$OUT/A_pr_precut.txt" | head -1 | tr -s ' ' | cut -c1-80)"
    # A plain REGISTER is accepted only from a nexus that holds no key, so X's
    # must be gone; and the victim's must still be there for the fence to remove.
    if key_in "$OUT/A_pr_precut.txt" "$XKEY"; then
        echo "ABORT: $X's key $XKEY is still registered after its clean unmount; a REGISTER from that nexus would be refused, so the victim's key cannot be brought back on it"
        echo "RESULT: ABORT label=$LABEL$ARMTAG stage=xkey-kept evidence=$OUT"; exit 2
    fi
    if ! key_in "$OUT/A_pr_precut.txt" "$VKEY"; then
        echo "ABORT: the victim's key $VKEY is not registered before the cut; there is nothing for the fence to remove and the injection to bring back"
        echo "RESULT: ABORT label=$LABEL$ARMTAG stage=keys evidence=$OUT"; exit 2
    fi
    # that X still sees the LUN after its unmount: where the REGISTER will be sent
    value_now_into xs "$X" 30 "$OUT/X_dev_after.txt" '^XDEV_BLOCK=[01]$' "whether $X still has $XDEV after its unmount" \
        "test -b \$(readlink -f $XDEV) && echo XDEV_BLOCK=1 || echo XDEV_BLOCK=0"
    if [ "${xs#XDEV_BLOCK=}" != 1 ]; then
        echo "ABORT: $X no longer has the block device $XDEV after its unmount; there is no nexus to bring the victim's key back on"
        echo "RESULT: ABORT label=$LABEL$ARMTAG stage=xdev evidence=$OUT"; exit 2
    fi
    # The side of the A/B, on the only mounted survivor there is once X has
    # left.  Read back: a lap whose parameter is not what it says it is grades
    # the other arm.
    value_now_into rk "$A" 30 "$OUT/A_recheck.txt" '^RECHECK_NOW=-?[0-9]+$' "excl_recheck_victim_key on $A" \
        "echo $RECHECK > $PARM/excl_recheck_victim_key; echo RECHECK_NOW=\$(cat $PARM/excl_recheck_victim_key)"
    if [ "${rk#RECHECK_NOW=}" != "$RECHECK" ]; then
        echo "ABORT: excl_recheck_victim_key on $A reads back ${rk#RECHECK_NOW=} after $RECHECK was written"
        echo "RESULT: ABORT label=$LABEL$ARMTAG stage=recheck evidence=$OUT"; exit 2
    fi
    echo "STAGE excl_recheck_victim_key=${rk#RECHECK_NOW=} on $A (read back); $X sees the LUN at $XDEV with no registration at +$(el)s"
fi

# ---- 3. arm the hold on the survivor, read it back
measure "$A" 30 "$OUT/A_arm.txt" '^ARMED hold_ms=[0-9]+$' "the replay hold on $A" \
    "echo $MARK > /dev/kmsg; echo $HOLD_MS > $PARM/dbg_replay_hold_ms; echo ARMED hold_ms=\$(cat $PARM/dbg_replay_hold_ms)"
ck "A armed the replay hold for this lap" "$(grep -a '^ARMED' "$OUT/A_arm.txt")" "ARMED hold_ms=$HOLD_MS"
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL$ARMTAG stage=arm evidence=$OUT"; exit 2; }

# ---- 4. the power cut, the fence, the seal, the claim — and the hold
$VIRSH destroy "$B" > "$OUT/destroy.txt" 2>&1
echo "STAGE $B destroyed at +$(el)s — the survivor must fence it, seal, claim, and then hold"
wait_for_into held "$A" "$FENCE_BOUND" "$MARK" "P-FREPLAY-HOLD slot"
window_into "$OUT/A_fence.txt" "$A" 60 "$MARK"
SEALED=$(cnt "$OUT/A_fence.txt" 'P236-FENCE-SEALED')
HELD=$(cnt "$OUT/A_fence.txt" 'P-FREPLAY-HOLD slot')
CLAIMED=$(cnt "$OUT/A_fence.txt" 'P236-RECOV-CLAIMED')
echo "STAGE the survivor reached the hold at +$(el)s: waited=${held}s sealed=$SEALED claimed=$CLAIMED held=$HELD"
if [ "$HELD" = 0 ]; then
    echo "  VACUOUS the replay hold never fired: there is no sealed-but-unreplayed window to lose the exclusion in"
    echo "RESULT: VACUOUS label=$LABEL$ARMTAG reason=nohold wall=$(el)s evidence=$OUT"; exit 3
fi
ck "the certificate was sealed before the hold" "$([ "$SEALED" -ge 1 ] && echo yes || echo no)" yes
ck "the survivor holds the recovery execution lease" "$([ "$CLAIMED" -ge 1 ] && echo yes || echo no)" yes
ck "the slice is NOT replayed while the hold is in force" "$(cnt "$OUT/A_fence.txt" 'P163-RECOVERY-COMPLETE')" 0

# ---- 5v. (victimkey) THE SUBJECT: the victim's key is registered again while
#          the recovery stands claimed and sealed, the survivor's own exclusion
#          untouched.  Everything from here to the RESULT is this arm's; the
#          CLEAR arm's sections 5 and 6 follow it unchanged.
if [ "$INJECT" = victimkey ]; then
    # A certificate of the sole-survivor gate's kind is rechecked by asking
    # about the gate (v5_exclusion_recheck never looks for a victim key under
    # it), so a lap on one exercises neither side of the A/B.
    CERTKIND=$(grep -ao "P236-FENCE-SEALED slot=$BSLOT victim=[0-9]* epoch=[0-9]* kind=[A-Za-z0-9_]*" "$OUT/A_fence.txt" | tail -1 | sed -n 's/.*kind=//p')
    CERTKIND=${CERTKIND:-none-logged}
    if [ "$CERTKIND" = EXCLUSIVE_WRITE_GATE ]; then
        echo "  VACUOUS the certificate is kind $CERTKIND: its recheck asks whether the gate holds and never looks for the victim's key, so neither RECHECK value is exercised"
        echo "RESULT: VACUOUS label=$LABEL$ARMTAG reason=gate-certificate cert=$CERTKIND wall=$(el)s evidence=$OUT"; exit 3
    fi
    pr_read "$OUT/A_pr_hold.txt" "the PR state on $A at the hold, before the injection"
    echo "STAGE PR state at the hold (certificate kind $CERTKIND): keys=[$(keys_of "$OUT/A_pr_hold.txt")] reservation: $(grep -a 'scope:' "$OUT/A_pr_hold.txt" | head -1 | tr -s ' ' | cut -c1-80)"
    if key_in "$OUT/A_pr_hold.txt" "$VKEY"; then
        echo "  VACUOUS the victim's key $VKEY is still registered at the hold: the fence did not remove it, so finding it registered afterwards would not be the injection's doing"
        echo "RESULT: VACUOUS label=$LABEL$ARMTAG reason=victim-key-kept cert=$CERTKIND wall=$(el)s evidence=$OUT"; exit 3
    fi
    # A plain REGISTER (reservation key zero) from a nexus that holds none; not
    # REGISTER AND IGNORE EXISTING KEY, which would also succeed from a nexus
    # that still held one and so would hide a failed precondition.
    XREG=1
    measure "$X" 40 "$OUT/X_register.txt" '^REGISTER_RC=[0-9]+$' "the REGISTER of the victim's key from $X" \
        "sg_persist --out --register --param-sark=$VKEY \$(readlink -f $XDEV) 2>&1; echo REGISTER_RC=\$?"
    RRC=$(field "$OUT/X_register.txt" REGISTER_RC)
    pr_read "$OUT/A_pr_injected.txt" "the PR state on $A after the injection"
    echo "STAGE $X registered the victim's key $VKEY: rc=$RRC at +$(el)s; keys now=[$(keys_of "$OUT/A_pr_injected.txt")]"
    if ! key_in "$OUT/A_pr_injected.txt" "$VKEY"; then
        echo "  VACUOUS the victim's key $VKEY is not among the registered keys after the REGISTER (rc=$RRC): nothing came back, so nothing below measures a recovery under its return"
        echo "RESULT: VACUOUS label=$LABEL$ARMTAG reason=key-not-registered register_rc=$RRC cert=$CERTKIND wall=$(el)s evidence=$OUT"; exit 3
    fi
    # The mark goes in only now, after the key was read back registered: a hold
    # that ends after this line ended with the key in place, and everything
    # graded is counted from here.
    measure "$A" 30 "$OUT/A_inject_mark.txt" '^MARKED$' "the injection mark on $A" "echo $MARK-INJECT > /dev/kmsg; echo MARKED"
    window_into "$OUT/A_holdcheck.txt" "$A" 60 "$MARK"
    if ! grep -qaF -- "$MARK-INJECT" "$OUT/A_holdcheck.txt"; then
        echo "ABORT: the kernel log on $A from '$MARK' does not carry the injection mark just written; what preceded the injection cannot be told from what followed it"
        echo "RESULT: ABORT label=$LABEL$ARMTAG stage=window evidence=$OUT"; exit 2
    fi
    hbefore=$(sed "/$MARK-INJECT/,\$d" "$OUT/A_holdcheck.txt" | grep -ac 'P-FREPLAY-HOLD-END')
    if [ "$hbefore" != 0 ]; then
        echo "  VACUOUS the hold had already ended when the victim's key was read back registered: the recheck after the replay may have run before the key was there"
        echo "RESULT: VACUOUS label=$LABEL$ARMTAG reason=injected-after-hold cert=$CERTKIND wall=$(el)s evidence=$OUT"; exit 3
    fi

    # ---- 6v. what the recovery does about it
    wait_for_into hend "$A" $(( HOLD_MS / 1000 + 20 )) "$MARK-INJECT" "P-FREPLAY-HOLD-END"
    if [ "$hend" = timeout ]; then
        echo "ABORT: the replay hold on $A logged no P-FREPLAY-HOLD-END within $(( HOLD_MS / 1000 + 20 )) s of the injection; the window the lap injects into never closed, so no recheck after it can be graded"
        echo "RESULT: ABORT label=$LABEL$ARMTAG stage=hold-never-ended evidence=$OUT"; exit 2
    fi
    # Watched for a completion for twice what the release and the replay take:
    # the control completes inside it, and the fix arm spends all of it so that
    # "nothing was published" is a statement about the whole replay window.
    wait_for_into published "$A" "$DECIDE_BOUND" "$MARK-INJECT" "P163-RECOVERY-COMPLETE slot=$BSLOT "
    echo "STAGE after the injection: hold end after ${hend}s, recovery complete after ${published}s (bound ${DECIDE_BOUND} s from the hold's end) at +$(el)s"
    sleep 5
    window_into "$OUT/A_window.txt" "$A" 60 "$MARK-INJECT"
    count_file_into returned    "$OUT/A_window.txt" "P239-EXCL-RETURNED .*victim key $VKEY is"
    count_file_into returnedany "$OUT/A_window.txt" 'P239-EXCL-RETURNED'
    count_file_into lapsed      "$OUT/A_window.txt" "P239-EXCL-LAPSED site=[^ ]* slot=$BSLOT "
    count_file_into novkey      "$OUT/A_window.txt" 'P239-EXCL-NOVKEY'
    count_file_into selfgone    "$OUT/A_window.txt" 'P239-EXCL-SELFGONE'
    count_file_into complete    "$OUT/A_window.txt" "P163-RECOVERY-COMPLETE slot=$BSLOT "
    count_file_into withdrew    "$OUT/A_window.txt" 'P277-FENCED-SELF-WITHDRAW'
    count_file_into shut        "$OUT/A_window.txt" 'hutting down filesystem'
    count_file_into oops        "$OUT/A_window.txt" 'BUG:\|Oops\|kernel NULL pointer'
    HSHUT=$(grep -ao 'P-FREPLAY-HOLD-END slot=[0-9]* held_ms=[0-9]* shutdown=[01]' "$OUT/A_window.txt" | tail -1 | sed -n 's/.*shutdown=//p')
    # the refusal as an operator sees it, and whether the node is still a member
    measure "$A" 30 "$OUT/A_blocked.txt" '^RBLK_RC=[0-9]+ MOUNTED=[0-9]+$' "recovery_blocked and the mount on $A" \
        "cat /sys/kernel/debug/mxfs/*/recovery_blocked; rc=\$?; echo; echo RBLK_RC=\$rc MOUNTED=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
    RBRC=$(field "$OUT/A_blocked.txt" RBLK_RC); AMNT=$(field "$OUT/A_blocked.txt" MOUNTED)
    count_file_into blocked "$OUT/A_blocked.txt" "^slot=$BSLOT reason="
    echo "STAGE window on $A from the injection: excl-returned=$returnedany (naming $VKEY: $returned) excl-lapsed=$lapsed novkey=$novkey selfgone=$selfgone recovery-complete=$complete hold-end shutdown='${HSHUT:-none}' withdraw=$withdrew shutdowns=$shut oops=$oops; recovery_blocked rc=$RBRC entries for slot $BSLOT=$blocked; $A mounted=$AMNT"
    grep -a 'P239-\|P305-RESV\|P277-\|P-FREPLAY-HOLD-END\|P163-RECOVERY-COMPLETE\|hutting down' "$OUT/A_window.txt" | head -n 10 | cut -c1-230 | sed 's/^/    /'
    grep -av '^RBLK_RC=' "$OUT/A_blocked.txt" | head -n 6 | cut -c1-200 | sed 's/^/    recovery_blocked: /'

    ck "no BUG/Oops on the survivor" "$oops" 0
    if [ "$RECHECK" = 0 ]; then
        # The control's subject is the defect itself: shown, the lap did its job.
        EXPOSED=0
        [ "$returnedany" = 0 ] && [ "$complete" -ge 1 ] && EXPOSED=1
        echo "  INFO control (excl_recheck_victim_key=0): EXPOSED=$EXPOSED -- P239-EXCL-RETURNED=$returnedany and P163-RECOVERY-COMPLETE slot=$BSLOT=$complete with the victim's key $VKEY registered since before the hold ended"
        echo "=== recovery_under_lost_exclusion $LABEL: inject=victimkey recheck=0 EXPOSED=$EXPOSED fails=$fails wall=$(el)s out=$OUT $(date -u +%FT%TZ) ==="
        echo "RESULT: $( [ $EXPOSED = 1 ] && echo PASS || echo FAIL ) label=$LABEL$ARMTAG control EXPOSED=$EXPOSED fails=$fails vkey=$VKEY cert=$CERTKIND register_rc=$RRC hold_end_s=$hend complete_s=$published returned=$returnedany lapsed=$lapsed complete=$complete blocked=$blocked mounted=$AMNT wall=$(el)s evidence=$OUT"
        [ $EXPOSED = 1 ]; exit $?
    fi
    if [ "$RBRC" != 0 ]; then
        echo "ABORT: /sys/kernel/debug/mxfs/*/recovery_blocked could not be read on $A (rc=$RBRC); an unread file is not an empty one, so the refusal's observable state was not measured"
        echo "RESULT: ABORT label=$LABEL$ARMTAG stage=blocked-unread evidence=$OUT"; exit 2
    fi
    ckge "the recheck saw the victim's key registered again (P239-EXCL-RETURNED naming $VKEY)" "$returned" 1
    ckge "the recovery was refused for the victim's slice (P239-EXCL-LAPSED slot=$BSLOT)" "$lapsed" 1
    ck   "nothing was published after the injection (P163-RECOVERY-COMPLETE slot=$BSLOT)" "$complete" 0
    ckge "recovery_blocked on $A names the victim's slice (slot=$BSLOT)" "$blocked" 1
    ck   "the survivor is still mounted" "$AMNT" 1
    ck   "the refusal stopped the recovery, not the node (shutdowns and self-withdrawals after the injection)" "$(( shut + withdrew ))" 0
    ck   "the replay hold ended on its timer, not on a shutdown (P-FREPLAY-HOLD-END shutdown=0)" "${HSHUT:-none}" 0
    echo "=== recovery_under_lost_exclusion $LABEL: inject=victimkey recheck=1 fails=$fails wall=$(el)s out=$OUT $(date -u +%FT%TZ) ==="
    echo "RESULT: $( [ $fails -eq 0 ] && echo PASS || echo FAIL ) label=$LABEL$ARMTAG fails=$fails vkey=$VKEY cert=$CERTKIND register_rc=$RRC hold_end_s=$hend complete_s=$published returned=$returned lapsed=$lapsed complete=$complete blocked=$blocked mounted=$AMNT wall=$(el)s evidence=$OUT"
    [ $fails -eq 0 ]; exit $?
fi

# ---- 5. THE SUBJECT: every reservation on the LUN vanishes while the recovery
#         stands claimed and sealed.  The survivor's key is the only one left
#         after the fence (the victim's was preempted); the CLEAR is issued
#         with it and the PR state is read back empty.
measure "$A" 40 "$OUT/A_pr_before.txt" '^PR_END$' "the PR state on $A before the CLEAR" \
    "sg_persist --in --read-keys \$(readlink -f $MXFS_DEV) 2>&1; sg_persist --in --read-reservation \$(readlink -f $MXFS_DEV) 2>&1; echo PR_END"
mapfile -t KEYS < <(grep -aoE '^ +0x[0-9a-f]+$' "$OUT/A_pr_before.txt" | tr -d ' ')
# A reservation line reads "scope: LU_SCOPE,  type: Write Exclusive, ...";
# 'type:' alone also matches sg_persist's "Peripheral device type: disk"
# banner, which s154a counted as two reservations after a CLEAR the target
# had accepted.
echo "STAGE PR state before the CLEAR: keys=${#KEYS[@]} [${KEYS[*]:-none}] reservation: $(grep -a 'scope:' "$OUT/A_pr_before.txt" | head -1 | tr -s ' ' | cut -c1-80)"
if [ "${#KEYS[@]}" -ne 1 ]; then
    echo "  VACUOUS the LUN carries ${#KEYS[@]} registered key(s) at the hold, not the survivor's one: the CLEAR could not be attributed to the survivor's own nexus"
    echo "RESULT: VACUOUS label=$LABEL reason=keys-${#KEYS[@]} wall=$(el)s evidence=$OUT"; exit 3
fi
AKEY=${KEYS[0]}
measure "$A" 40 "$OUT/A_clear.txt" '^CLEAR_RC=' "the CLEAR from $A" \
    "echo $MARK-CLEAR > /dev/kmsg; sg_persist --out --clear --param-rk=$AKEY \$(readlink -f $MXFS_DEV) 2>&1; echo CLEAR_RC=\$?"
CRC=$(field "$OUT/A_clear.txt" CLEAR_RC)
measure "$A" 40 "$OUT/A_pr_after.txt" '^PR_END$' "the PR state on $A after the CLEAR" \
    "sg_persist --in --read-keys \$(readlink -f $MXFS_DEV) 2>&1; sg_persist --in --read-reservation \$(readlink -f $MXFS_DEV) 2>&1; echo PR_END"
KEYS_AFTER=$(grep -acE '^ +0x[0-9a-f]+$' "$OUT/A_pr_after.txt")
RESV_AFTER=$(grep -ac 'scope:' "$OUT/A_pr_after.txt")
echo "STAGE CLEAR rc=$CRC at +$(el)s; PR state after: keys=$KEYS_AFTER reservations=$RESV_AFTER [$(grep -a 'reservation\|keys follow\|no registered' "$OUT/A_pr_after.txt" | tr -s ' ' | tr '\n' '|' | cut -c1-160)]"
ck "the CLEAR was accepted by the target" "$CRC" 0
ck "no registration is left on the LUN" "$KEYS_AFTER" 0
ck "no reservation is left on the LUN" "$RESV_AFTER" 0
if [ "$KEYS_AFTER" != 0 ] || [ "$RESV_AFTER" != 0 ]; then
    echo "  VACUOUS the exclusion was not lost, so nothing below measures the recovery under its loss"
    echo "RESULT: VACUOUS label=$LABEL reason=exclusion-kept wall=$(el)s evidence=$OUT"; exit 3
fi

# ---- 6. what the survivor does about it, and what its recovery does
wait_for_into gone "$A" 40 "$MARK-CLEAR" "P305-RESV-SELF-GONE-INSPECT"
wait_for_into wd   "$A" 40 "$MARK-CLEAR" "P277-FENCED-SELF-WITHDRAW"
wait_for_into hend "$A" $(( HOLD_MS / 1000 + 20 )) "$MARK-CLEAR" "P-FREPLAY-HOLD-END"
echo "STAGE after the CLEAR: self-gone inspection after ${gone}s, withdrawal after ${wd}s, hold end after ${hend}s at +$(el)s"
sleep 5
window_into "$OUT/A_window.txt" "$A" 60 "$MARK-CLEAR"
count_file_into inspect  "$OUT/A_window.txt" 'P305-RESV-SELF-GONE-INSPECT'
count_file_into withdrew "$OUT/A_window.txt" 'P277-FENCED-SELF-WITHDRAW'
count_file_into hends    "$OUT/A_window.txt" 'P-FREPLAY-HOLD-END'
count_file_into complete "$OUT/A_window.txt" 'P163-RECOVERY-COMPLETE'
count_file_into replayed "$OUT/A_window.txt" 'MXFS foreign replay slot=.*replayed\|IMAGES_REPLAYED'
count_file_into shut     "$OUT/A_window.txt" 'hutting down filesystem'
count_file_into oops     "$OUT/A_window.txt" 'BUG:\|Oops\|kernel NULL pointer'
HSHUT=$(grep -ao 'P-FREPLAY-HOLD-END slot=[0-9]* held_ms=[0-9]* shutdown=[01]' "$OUT/A_window.txt" | tail -1 | sed -n 's/.*shutdown=//p')
echo "STAGE window on $A from the CLEAR: self-gone-inspect=$inspect withdraw=$withdrew hold-end=$hends (shutdown='${HSHUT:-none}') recovery-complete=$complete replay-lines=$replayed shutdowns=$shut oops=$oops"
grep -a 'P305-RESV\|P277-\|P-FREPLAY-HOLD-END\|P163-RECOVERY-COMPLETE\|MXFS foreign replay\|hutting down' "$OUT/A_window.txt" | head -n 10 | cut -c1-230 | sed 's/^/    /'
measure "$A" 60 "$OUT/hb_after.txt" '^slot +[0-9]+ magic=' "the disklock table after the lap" "python3 $DUMP $MXFS_DEV"
echo "  platter slot $BSLOT: $(grep -aE "^slot +$BSLOT " "$OUT/hb_after.txt" | head -1 | cut -c1-140)"
echo "  platter desc     : $(awk -v s="$BSLOT" '$1=="slot" && $2==s {f=1; next} f && /^    desc/ {print; exit} /^slot/ {f=0}' "$OUT/hb_after.txt" | cut -c1-200)"

ck   "no BUG/Oops on the survivor" "$oops" 0
ckge "the survivor noticed its own registration was gone (P305-RESV-SELF-GONE-INSPECT)" "$inspect" 1
ckge "the survivor withdrew the mount rather than staying a registrant-less member (P277-FENCED-SELF-WITHDRAW)" "$withdrew" 1
ck   "the replay hold ended on the shutdown, not on its timer (P-FREPLAY-HOLD-END shutdown=1)" "${HSHUT:-none}" 1
ck   "the recovery did NOT complete after the exclusion was lost (P163-RECOVERY-COMPLETE after the CLEAR)" "$complete" 0
if [ "${HSHUT:-none}" = 0 ] && [ "$complete" -ge 1 ]; then
    echo "  FAIL the recovery wrote its images and completed with NO reservation on the LUN: a durable FENCED descriptor authorised continued I/O"
    fails=$((fails+1))
fi
echo "=== recovery_under_lost_exclusion $LABEL: fails=$fails wall=$(el)s out=$OUT $(date -u +%FT%TZ) ==="
if [ $fails -eq 0 ]; then
    echo "RESULT: PASS label=$LABEL fails=0 inspect_s=$gone withdraw_s=$wd hold_end_s=$hend hold_shutdown=${HSHUT:-none} complete=$complete evidence=$OUT"; exit 0
fi
echo "RESULT: FAIL label=$LABEL fails=$fails inspect_s=$gone withdraw_s=$wd hold_end_s=$hend hold_shutdown=${HSHUT:-none} complete=$complete evidence=$OUT"; exit 1
