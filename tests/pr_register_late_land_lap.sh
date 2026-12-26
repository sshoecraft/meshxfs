#!/bin/bash
# tests/pr_register_late_land_lap.sh <configuration> <label> -- does a PERSISTENT RESERVE OUT REGISTER whose outcome
# the initiator never learned execute at the target AFTER a peer's PREEMPT AND ABORT of that key?
# (D-REGISTER-OF-UNKNOWN-OUTCOME-CAN-LAND-AFTER-THE-NODES-FENCE-AND-IS-TRUSTED, the record's "measure first".)
#
# WHY.  The tree issues REGISTERs whose answer it may never hear (mount's mxfs_pr_mp_register on a path that does not
# answer, the surrender path's scsipr_register_locked, the late-path fill) and then trusts the key VALUE it reads.  If
# such a REGISTER can still execute after a peer fenced the key, a fenced node keeps a registered nexus no fence has
# removed.  Whether the SCST target executes the late frames is the measurement owed
# (docs/rulings/silent-peer-death-under-the-stall-limit.md).
#
# SHAPE (no filesystem: MXFS is unmounted on both nodes first, so nothing of the module's touches the keys; the
# keys are test keys 0x7e57...):
#   V = the first pool node (the node that will be fenced), W = the second (the fencer).
#   1. both nodes unmount MXFS; each node's two path devices (sd under the map) are resolved by portal.
#   2. W registers KW on both its paths; V registers KV on its path b only; V's path a carries no registration.
#      READ FULL STATUS from W (before).
#   3. ARM on V's path a:
#        zombie  the guest's egress on that NIC is delayed DELAY_MS (netem, FIFO) and the host mutes the NIC toward
#                the guest (scripts/san_net.sh mute): V's frames still reach the target, late and in order; V hears
#                nothing, its session fails and its command is failed back (the outcome V never learns)
#        link    the NIC's cable is pulled (scripts/san_net.sh link down): the frames are dropped (control: absence
#                is visible)
#        delay   the egress delay only, no mute: the command lands late and V hears GOOD (control: presence is
#                visible)
#      V sends REGISTER sark=KV down path a (sg_persist on the sd device, no multipath retry), timed.
#   4. 1 s later W sends PREEMPT AND ABORT of KV from its path b and reads FULL STATUS (after_preempt).
#   5. At DELAY_MS + LAND_SLACK_MS after V's send, still muted/cut: W reads FULL STATUS (after_land) -- THE READ.
#   6. The arm is lifted (mute off, qdisc removed / cable back), V's session is given RECOVER_S to log in again;
#      W reads FULL STATUS (after_restore).
#   7. Cleanup: W PREEMPTs KV, W and V unregister their test keys on every path, READ KEYS shows no 0x7e57 key.
#
# RESULT: MEASURED arm=<arm> kv_before=<n> kv_after_preempt=<n> kv_after_land=<n> kv_after_restore=<n> v_rc=<rc>
#   v_ms=<ms> v_outcome=<good|failed:...> -- kv_* count KV's registrations in W's READ FULL STATUS; v_outcome is what
#   V's sg_persist printed (its exit status is 0 on a transport failure, so v_rc is not the outcome).  The question is
#   answered by the zombie arm's kv_after_land with v_outcome=failed (V never learned the outcome).  ABORT stage=<s> when the lap could not set itself up.
#   Raw outputs under /mxfs/evidence/<ts>_prlate_<label>/.
#
# BOUNDS (per lap, after the queue's prep): unmount 2 x 60 s worst, setup ~20 s, the arm DELAY_MS + slack ~14 s,
#   recovery RECOVER_S 30, cleanup ~20 s: 300 s whole.  Each remote step has its own timeout.
#
# Env: ARM (zombie|link|delay, required), DELAY_MS (10000), LAND_SLACK_MS (4000), RECOVER_S (30),
#      MXFS_NODE_LIST (from the lap queue's #@pool line), MXFS_DEV (/dev/mapper/mpatha).
set -u
cd "$(dirname "$0")/.." || exit 2
CONFIG=${1:?usage: pr_register_late_land_lap.sh <configuration> <label>}
LABEL=${2:?usage: pr_register_late_land_lap.sh <configuration> <label>}
ARM=${ARM:-}
case "$ARM" in zombie|link|delay) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (ARM is zombie, link or delay)"; exit 2 ;; esac
case "$CONFIG" in */mpath*) ;; *) echo "RESULT: ABORT label=$LABEL stage=args ($CONFIG is not a multipath configuration)"; exit 2 ;; esac
DELAY_MS=${DELAY_MS:-10000}
LAND_SLACK_MS=${LAND_SLACK_MS:-4000}
RECOVER_S=${RECOVER_S:-30}
DEV=${MXFS_DEV:-/dev/mapper/mpatha}
KV=0x7e57000000000001
KW=0x7e57000000000002
NODES_CSV=${MXFS_NODE_LIST:-}
[ -n "$NODES_CSV" ] || { echo "RESULT: ABORT label=$LABEL stage=pool (no MXFS_NODE_LIST: run it from a lap queue with a '#@pool' line)"; exit 2; }
read -r V W rest <<< "${NODES_CSV//,/ }"
[ -n "${W:-}" ] || { echo "RESULT: ABORT label=$LABEL stage=pool (two nodes needed, got [$NODES_CSV])"; exit 2; }
. tools/mxfs_lab.sh
PORTAL_A="$(lab_need san a | cut -d, -f2).1"; PORTAL_B="$(lab_need san b | cut -d, -f2).1"
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_prlate_$LABEL
mkdir -p "$OUT" || exit 2
TAG="label=$LABEL arm=$ARM config=$CONFIG V=$V W=$W"
say() { echo "$(date -u +%FT%T.%3NZ) $*" | tee -a "$OUT/log"; }
on() {  # <node> <timeout s> <command>: the command on the node, its output only
    timeout "$2" tools/mxfs_sshpass.sh "$1" "$3" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you'
}
abort() { say "RESULT: ABORT $TAG stage=$1 ($2)"; restore_arm; exit 2; }
ARM_ON=0
restore_arm() {
    [ "$ARM_ON" = 1 ] || return 0
    case "$ARM" in
        zombie) timeout 30 scripts/san_net.sh mute "$V" a off >> "$OUT/links.log" 2>&1 ;;
        link)   timeout 30 scripts/san_net.sh link "$V" a up >> "$OUT/links.log" 2>&1 ;;
    esac
    [ "$ARM" = link ] || on "$V" 20 "tc -s qdisc show dev $VNIC_A; tc qdisc del dev $VNIC_A root && echo TC_DEL_OK" >> "$OUT/tc_$V.txt"
    ARM_ON=0
}
kv_count() { grep -c "Key=$KV" "$1" 2>/dev/null; }
full_status() {  # <file>: W's READ FULL STATUS through its path b
    on "$W" 30 "sg_persist -n --in --read-full-status $WSD_B" > "$OUT/$1"
}
say "START $TAG dev=$DEV delay_ms=$DELAY_MS land_slack_ms=$LAND_SLACK_MS portals a=$PORTAL_A b=$PORTAL_B"

# 1. unmount MXFS on both nodes (bounded), resolve the path devices
for n in $V $W; do
    on "$n" 60 "for m in \$(awk '\$3 == \"mxfs\" { print \$2 }' /proc/mounts); do timeout 50 umount \$m; echo UMOUNT \$m rc=\$?; done; echo MXFS_LEFT=\$(awk '\$3 == \"mxfs\"' /proc/mounts | wc -l)" > "$OUT/umount_$n.txt"
    grep -q '^MXFS_LEFT=0$' "$OUT/umount_$n.txt" || abort umount "$n still has an MXFS mount: $(tr '\n' ' ' < "$OUT/umount_$n.txt" | cut -c1-200)"
    on "$n" 20 "sh /src/mxfs/tests/mpath/pathstate.sh $DEV" > "$OUT/paths_$n.txt"
done
path_field() {  # <node> <portal> <field>
    awk -v p="$2" -v f="$3" '/^PATH / { v = ""; q = ""; for (i = 2; i <= NF; i++) { split($i, kv, "="); if (kv[1] == f) v = kv[2]; if (kv[1] == "portal") q = kv[2] } if (q == p) print v }' "$OUT/paths_$1.txt" | head -1
}
VSD_A=$(path_field "$V" "$PORTAL_A" sd); VSD_B=$(path_field "$V" "$PORTAL_B" sd)
WSD_A=$(path_field "$W" "$PORTAL_A" sd); WSD_B=$(path_field "$W" "$PORTAL_B" sd)
VNIC_A=$(path_field "$V" "$PORTAL_A" nic)
say "paths V a=$VSD_A(nic $VNIC_A) b=$VSD_B; W a=$WSD_A b=$WSD_B"
[ -n "$VSD_A" ] && [ -n "$VSD_B" ] && [ -n "$WSD_A" ] && [ -n "$WSD_B" ] || abort paths "a path device is missing (paths_*.txt)"
# pathstate.sh names the kernel device (sdX); sg_persist wants its node
VSD_A=/dev/$VSD_A; VSD_B=/dev/$VSD_B; WSD_A=/dev/$WSD_A; WSD_B=/dev/$WSD_B
case "$VNIC_A" in ""|unbound) abort paths "V's path a session is not bound to a NIC ($VNIC_A): it would reconnect around the cut" ;; esac

# 2. registrations
# every sg_persist runs with -n (no INQUIRY first): with one, the INQUIRY is the command a cut path holds and the
# PR OUT behind it is refused locally (DID_NO_CONNECT) without ever being sent (lapq_prlate2).  Two TEST UNIT READYs
# per path first consume a unit attention a previous lap's cut left (I_T nexus loss), which would fail the first PR
# command instead.
on "$W" 30 "for d in $WSD_A $WSD_B; do sg_turs \$d; sg_turs \$d; done > /dev/null 2>&1; sg_persist -n --out --register-ignore --param-sark=$KW $WSD_A; echo RA=\$?; sg_persist -n --out --register-ignore --param-sark=$KW $WSD_B; echo RB=\$?" > "$OUT/reg_W.txt"
on "$V" 30 "for d in $VSD_A $VSD_B; do sg_turs \$d; sg_turs \$d; done > /dev/null 2>&1; sg_persist -n --out --register-ignore --param-sark=0 $VSD_A; echo UA=\$?; sg_persist -n --out --register-ignore --param-sark=$KV $VSD_B; echo RB=\$?" > "$OUT/reg_V.txt"
grep -q '^RA=0$' "$OUT/reg_W.txt" && grep -q '^RB=0$' "$OUT/reg_W.txt" || abort register "W's registrations: $(tr '\n' ' ' < "$OUT/reg_W.txt" | cut -c1-200)"
grep -q '^UA=0$' "$OUT/reg_V.txt" && grep -q '^RB=0$' "$OUT/reg_V.txt" || abort register "V's registrations: $(tr '\n' ' ' < "$OUT/reg_V.txt" | cut -c1-200)"
full_status before.txt
KV_BEFORE=$(kv_count "$OUT/before.txt")
[ "$KV_BEFORE" = 1 ] || abort register "KV is registered $KV_BEFORE time(s) before the arm (want 1, V's path b)"

# 3. the arm on V's path a, then V's REGISTER down it
if [ "$ARM" != link ]; then
    on "$V" 20 "tc qdisc replace dev $VNIC_A root netem delay ${DELAY_MS}ms limit 1000000 && echo TC_OK" > "$OUT/tc_on_$V.txt"
    grep -q TC_OK "$OUT/tc_on_$V.txt" || abort arm "the egress delay on $V $VNIC_A did not take"
    ARM_ON=1
fi
case "$ARM" in
    zombie) timeout 30 scripts/san_net.sh mute "$V" a on >> "$OUT/links.log" 2>&1 || abort arm "mute $V a on failed"; ARM_ON=1 ;;
    link)   timeout 30 scripts/san_net.sh link "$V" a down >> "$OUT/links.log" 2>&1 || abort arm "link $V a down failed"; ARM_ON=1 ;;
esac
say "ARM $ARM on $V path a"
T_SEND=$(date +%s%N)
( on "$V" $(( DELAY_MS / 1000 + 60 )) "t0=\$(date +%s%N); sg_persist -n --out --register --param-sark=$KV $VSD_A; rc=\$?; echo VREG rc=\$rc ms=\$(( (\$(date +%s%N) - t0) / 1000000 ))" > "$OUT/vreg.txt" ) &
VREG_PID=$!
sleep 1

# 4. the fence: W preempts and aborts KV
on "$W" 30 "sg_persist -n --out --preempt-abort --prout-type=5 --param-rk=$KW --param-sark=$KV $WSD_B; echo PA=\$?" > "$OUT/preempt.txt"
say "PREEMPT AND ABORT of KV by W: $(grep -a '^PA=' "$OUT/preempt.txt")"
full_status after_preempt.txt

# 5. THE READ, after V's frames reached the target (still muted/cut)
left=$(( (DELAY_MS + LAND_SLACK_MS) - ($(date +%s%N) - T_SEND) / 1000000 ))
[ "$left" -le 0 ] || sleep "$(awk -v m="$left" 'BEGIN { printf "%.3f", m / 1000 }')"
full_status after_land.txt
say "after_land read at +$(( ($(date +%s%N) - T_SEND) / 1000000 )) ms from V's send"

# 6. lift the arm, let V's session recover
restore_arm
wait "$VREG_PID"
say "V's REGISTER: $(grep -a '^VREG ' "$OUT/vreg.txt" | tail -1)"
for i in $(seq 1 "$RECOVER_S"); do
    on "$V" 10 "sh /src/mxfs/tests/mpath/pathstate.sh $DEV" > "$OUT/paths_${V}_after.txt"
    [ "$(awk -v p="$PORTAL_A" '/^PATH / && $0 ~ "portal=" p " " && /dev=running/' "$OUT/paths_${V}_after.txt" | wc -l)" -ge 1 ] && break
    sleep 1
done
full_status after_restore.txt

# 7. cleanup of the test keys
on "$W" 30 "for d in $WSD_A $WSD_B; do sg_turs \$d; sg_turs \$d; done > /dev/null 2>&1; sg_persist -n --out --preempt --prout-type=5 --param-rk=$KW --param-sark=$KV $WSD_B; echo P=\$?; sg_persist -n --out --register-ignore --param-sark=0 $WSD_A; echo UA=\$?; sg_persist -n --out --register-ignore --param-sark=0 $WSD_B; echo UB=\$?" > "$OUT/cleanup_W.txt"
on "$V" 30 "for d in $VSD_A $VSD_B; do sg_turs \$d; sg_turs \$d; done > /dev/null 2>&1; sg_persist -n --out --register-ignore --param-sark=0 $VSD_A; echo UA=\$?; sg_persist -n --out --register-ignore --param-sark=0 $VSD_B; echo UB=\$?" > "$OUT/cleanup_V.txt"
on "$W" 30 "sg_persist -n --in --read-keys $WSD_B" > "$OUT/keys_end.txt"
LEFT=$(grep -ci ' 0x7e57' "$OUT/keys_end.txt")

VLINE=$(grep -a '^VREG ' "$OUT/vreg.txt" | tail -1)
VRC=$(echo "$VLINE" | sed -n 's/.*rc=\([0-9-]*\).*/\1/p'); VMS=$(echo "$VLINE" | sed -n 's/.*ms=\([0-9]*\).*/\1/p')
# what V was told, from sg_persist's own text: its exit status was 0 on a transport failure (lapq_prlate2)
if grep -aqiE 'transport:|Host_status|sense key|error|aborted' "$OUT/vreg.txt"; then
    VOUT=failed:$(grep -aoiE 'DID_[A-Z_]+|Sense key: [A-Za-z ]+' "$OUT/vreg.txt" | head -2 | tr ' \n' '_,')
else
    VOUT=good
fi
say "RESULT: MEASURED $TAG kv_before=$KV_BEFORE kv_after_preempt=$(kv_count "$OUT/after_preempt.txt") kv_after_land=$(kv_count "$OUT/after_land.txt") kv_after_restore=$(kv_count "$OUT/after_restore.txt") v_outcome=$VOUT v_rc=${VRC:-none} v_ms=${VMS:-none} preempt_rc=$(sed -n 's/^PA=//p' "$OUT/preempt.txt") test_keys_left=$LEFT out=$OUT"
