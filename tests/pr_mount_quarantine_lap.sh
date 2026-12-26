#!/bin/bash
# tests/pr_mount_quarantine_lap.sh <configuration> <label> -- a mount whose REGISTER on one path got no answer: is that
# path kept out of service, so a late execution of the REGISTER after the node's fence gives the node no way to write?
# (D-REGISTER-OF-UNKNOWN-OUTCOME-CAN-LAND-AFTER-THE-NODES-FENCE-AND-IS-TRUSTED, part (d): pr_mount_quarantine.)
#
# WHY.  lapq_prlate3 measured (3 of 3) that at this rig's SCST target a REGISTER the initiator abandoned (~2.7 s,
# DID_TRANSPORT_DISRUPTED) executes when its frames arrive, after a peer's PREEMPT AND ABORT of the key, and leaves the
# key registered on that nexus.  The mount (pal/linux/kern.c mxfs_pr_mp_register) went on with the other paths and left
# the unanswered one in service; the late-path fill then probes it with REGISTER rk=key sark=key, which answers GOOD on
# exactly that late registration, and adopts it.  pr_mount_quarantine=1 takes the path offline at mount instead.
#
# SHAPE (V = the first pool node, the one that mounts and is fenced; W = the second, the fencer, unmounted, with a test
# key 0x7e57...; MXFS on V alone, so no peer's recovery is involved: what is graded is whether V's node can still put
# a command through the path):
#   1. both nodes unmount MXFS; each node's two path devices are resolved by portal.
#   2. V: pr_mount_quarantine=Q and dbg_pr_mount_register_pause_ms=PAUSE_MS (one-shot); V mounts in the background.
#   3. LEAD_MS before the pause ends (a waiter on V polls its kernel log for P-DBG-PR-MOUNT-REGISTER-PAUSE), the
#      zombie arm goes on V's path a: the guest's egress on that NIC delayed DELAY_MS (netem), then the host mutes the
#      NIC toward the guest (scripts/san_net.sh mute).  The pause ends and the mount's REGISTERs go out: path b
#      answers, path a's frames reach the target DELAY_MS late and V hears nothing (its command is failed back: the
#      outcome it never learns).  Armed earlier, the session fails first and the path is transport-offline before
#      the REGISTER, which is then never sent (prmq1_a: armed ~6 s early, outcome_unknown=0).
#   4. V's mount returns.  FENCE=1 only: W registers KW on both its paths and sends PREEMPT AND ABORT of V's key
#      (read from V's P-PR-PATHS-REGISTERED line).  FENCE=0, the default: no fence.  A fenced V meets RESERVATION
#      CONFLICT on path b, withdraws within seconds (P277) and its surrender registers its key again, which a probe
#      cannot tell from the late REGISTER (prmq1_a); without the fence, what the lap grades is the mount's own
#      handling of the path: quarantined, or left in service and adopted by the fill once the late REGISTER landed.
#   5. At DELAY_MS + LAND_SLACK_MS after the arm, still muted: W reads FULL STATUS (after_land): V's key on a nexus
#      again means the late REGISTER executed after the fence.
#   6. The arm is lifted; V's path a session gets RECOVER_S to log in.  Then: path a's device state on V, V's kernel
#      log (P-PR-PATH-QUARANTINED / P-PR-PATH-ADOPTED), and THE PROBE: V reads the device's last block down path a's
#      own sd device and writes the same bytes back (sg_dd, direct, nothing changes on the volume): a write the target
#      accepts from V's nexus after V's fence.
#   6b. RESCAN=1 (default): V rescans its iSCSI sessions while still mounted.  A removed path (pr_quarantine_durable=1)
#      comes back as a new device at the quarantined address and the fill must quarantine it again
#      (P-PR-PATH-QUARANTINE-RETURNED), never adopt it; rescan_state is path a's state RESCAN_WAIT_S (15) later.
#      Why the device is removed at all: OFFLINE is undone by the transport (a session failure blocks an OFFLINE
#      device and the unblock sets it running) and by iscsid on session reopen (lapq_prnm1 line 2: offline_rc=0, then
#      running and adopted 190 ms after the re-login).
#   7. Cleanup: V unmounts (bounded), path a set running on V, its sessions rescanned (a removed path returns), W
#      preempts V's key, every test key and V's key go; READ KEYS shows neither.
#
# RESULT: PASS|EXPOSED|INVALID|ABORT q=<Q> mount_rc= unknown= quarantined_line= adopted_line= kv_after_preempt=
#   kv_after_land= path_a_state= probe=<refused_local|accepted|conflict|failed:...> keys_left= out=<dir>
#   PASS (q=1): the mount's REGISTER on path a had no known outcome (unknown>=1), the path was quarantined, nothing
#     adopted it, its device is offline or removed after the arm lifts and (RESCAN=1) after the rescan (and, FENCE=1,
#     the probe was refused before reaching the target).
#   EXPOSED: the fill adopted the path (P-PR-PATH-ADOPTED: a REGISTER rk=key sark=key probe, which cannot tell a
#     registration that preceded a fence from one that landed after it, was taken as proof), or (FENCE=1) the probe
#     write was accepted, or (q=1, RESCAN=1) path a is running after the rescan.  Expected of q=0 (the control).
#     kv_after_land 2 there says the late REGISTER executed.
#   INVALID: the mount failed, its REGISTER on path a answered or was never sent (unknown=0: the arm missed the
#     window), or (FENCE=1) the PREEMPT did not succeed.
#   Raw outputs under /mxfs/evidence/<ts>_prmq_<label>/.
#
# BOUNDS (per lap, after the queue's prep): unmount 2 x 60 s worst; setup ~20 s; mount PAUSE_MS + the failed-back
#   REGISTER ~3 s + mount ~10 s; fence ~5 s; the land wait DELAY_MS + up to LAND_WAIT_S + LAND_SLACK_MS (42 s at the
#   defaults, counted from the arm; prmq2_b's REGISTER executed ~25 s after it was sent); recovery RECOVER_S 30 + the
#   fill's look ~10 s; probe ~5 s; RESCAN=1 ~25 s (the rescan + RESCAN_WAIT_S); cleanup ~40 s + the path restore
#   ~10 s: 375 s whole.
#
# Env: Q (0|1, required), OVQ (pr_offline_via_quiesce to set on V; unset = the module's), DUR (pr_quarantine_durable,
#      likewise), RESCAN (1), RESCAN_WAIT_S (15), FENCE (0), PAUSE_MS (8000), LEAD_MS (700), DELAY_MS (15000), LAND_SLACK_MS (5000), RECOVER_S (30),
#      MXFS_NODE_LIST (from the lap queue's #@pool line), MXFS_DEV (/dev/mapper/mpatha), MXFS_MNT (/mnt/shared),
#      MXFS_MOUNT_OPTS.
set -u
cd "$(dirname "$0")/.." || exit 2
CONFIG=${1:?usage: pr_mount_quarantine_lap.sh <configuration> <label>}
LABEL=${2:?usage: pr_mount_quarantine_lap.sh <configuration> <label>}
Q=${Q:-}
case "$Q" in 0|1) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (Q is 0 or 1)"; exit 2 ;; esac
case "$CONFIG" in */mpath*) ;; *) echo "RESULT: ABORT label=$LABEL stage=args ($CONFIG is not a multipath configuration)"; exit 2 ;; esac
PAUSE_MS=${PAUSE_MS:-8000}
LEAD_MS=${LEAD_MS:-700}
FENCE=${FENCE:-0}
OVQ=${OVQ:-}
DUR=${DUR:-}
RESCAN=${RESCAN:-1}
case "$FENCE" in 0|1) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (FENCE is 0 or 1)"; exit 2 ;; esac
DELAY_MS=${DELAY_MS:-10000}
LAND_SLACK_MS=${LAND_SLACK_MS:-2000}
LAND_WAIT_S=${LAND_WAIT_S:-30}
RECOVER_S=${RECOVER_S:-30}
DEV=${MXFS_DEV:-/dev/mapper/mpatha}
MNT=${MXFS_MNT:-/mnt/shared}
MOPT=${MXFS_MOUNT_OPTS:+-o $MXFS_MOUNT_OPTS}
KW=0x7e57000000000022
NODES_CSV=${MXFS_NODE_LIST:-}
[ -n "$NODES_CSV" ] || { echo "RESULT: ABORT label=$LABEL stage=pool (no MXFS_NODE_LIST: run it from a lap queue with a '#@pool' line)"; exit 2; }
read -r V W rest <<< "${NODES_CSV//,/ }"
[ -n "${W:-}" ] || { echo "RESULT: ABORT label=$LABEL stage=pool (two nodes needed, got [$NODES_CSV])"; exit 2; }
. tools/mxfs_lab.sh
PORTAL_A="$(lab_need san a | cut -d, -f2).1"; PORTAL_B="$(lab_need san b | cut -d, -f2).1"
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_prmq_$LABEL
mkdir -p "$OUT" || exit 2
TAG="label=$LABEL q=$Q ovq=${OVQ:-default} fence=$FENCE config=$CONFIG V=$V W=$W"
MARK="PRMQ-MARK-$LABEL-$(date +%s%N)"
say() { echo "$(date -u +%FT%T.%3NZ) $*" | tee -a "$OUT/log"; }
on() {  # <node> <timeout s> <command>: the command on the node, its output only
    timeout "$2" tools/mxfs_sshpass.sh "$1" "$3" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you'
}
vklog() {  # V's kernel lines since this lap's mark, matching <ERE>
    on "$V" 20 "dmesg | awk -v m='$MARK' 'index(\$0, m) { f = 1 } f' | grep -aE '$1'"
}
ARM_ON=0
restore_arm() {
    [ "$ARM_ON" = 1 ] || return 0
    timeout 30 scripts/san_net.sh mute "$V" a off >> "$OUT/links.log" 2>&1
    on "$V" 20 "tc -s qdisc show dev $VNIC_A; tc qdisc del dev $VNIC_A root && echo TC_DEL_OK" >> "$OUT/tc_$V.txt"
    ARM_ON=0
}
restore_paths() {  # V unmounted: a quarantined path's removed device comes back with a rescan; multipathd's checker is set up again
    on "$V" 110 "for m in \$(awk '\$3 == \"mxfs\" { print \$2 }' /proc/mounts); do timeout 60 umount \$m; echo UMOUNT \$m rc=\$?; done; sh /src/mxfs/tests/mpath/path_heal.sh $DEV 20; echo HEAL_RC=\$?" >> "$OUT/restore_paths_$V.txt"
}
abort() { say "RESULT: ABORT $TAG stage=$1 ($2) out=$OUT"; restore_arm; [ "${MOUNT_STARTED:-0}" = 1 ] && restore_paths; exit 2; }
say "START $TAG dev=$DEV pause_ms=$PAUSE_MS delay_ms=$DELAY_MS land_slack_ms=$LAND_SLACK_MS portals a=$PORTAL_A b=$PORTAL_B"

# 1. unmount MXFS on both nodes (bounded), resolve the path devices
for n in $V $W; do
    on "$n" 60 "for m in \$(awk '\$3 == \"mxfs\" { print \$2 }' /proc/mounts); do timeout 50 umount \$m; echo UMOUNT \$m rc=\$?; done; echo MXFS_LEFT=\$(awk '\$3 == \"mxfs\"' /proc/mounts | wc -l)" > "$OUT/umount_$n.txt"
    grep -q '^MXFS_LEFT=0$' "$OUT/umount_$n.txt" || abort umount "$n still has an MXFS mount: $(tr '\n' ' ' < "$OUT/umount_$n.txt" | cut -c1-200)"
    on "$n" 20 "sh /src/mxfs/tests/mpath/pathstate.sh $DEV" > "$OUT/paths_$n.txt"
done
path_field() {  # <node> <portal> <field> [file]
    awk -v p="$2" -v f="$3" '/^PATH / { v = ""; q = ""; for (i = 2; i <= NF; i++) { split($i, kv, "="); if (kv[1] == f) v = kv[2]; if (kv[1] == "portal") q = kv[2] } if (q == p) print v }' "${4:-$OUT/paths_$1.txt}" | head -1
}
VSD_A=$(path_field "$V" "$PORTAL_A" sd); VSD_B=$(path_field "$V" "$PORTAL_B" sd)
WSD_A=$(path_field "$W" "$PORTAL_A" sd); WSD_B=$(path_field "$W" "$PORTAL_B" sd)
VNIC_A=$(path_field "$V" "$PORTAL_A" nic)
say "paths V a=$VSD_A(nic $VNIC_A) b=$VSD_B; W a=$WSD_A b=$WSD_B"
[ -n "$VSD_A" ] && [ -n "$VSD_B" ] && [ -n "$WSD_A" ] && [ -n "$WSD_B" ] || abort paths "a path device is missing (paths_*.txt)"
VSDN_A=$VSD_A
# path a's SCSI address: a removed device rescanned comes back at it, possibly under another sd name
VHCTL_A=$(on "$V" 10 "basename \$(readlink -f /sys/block/$VSDN_A/device)" | grep -m1 -E '^[0-9]+:[0-9]+:[0-9]+:[0-9]+$')
[ -n "$VHCTL_A" ] || abort paths "path a's SCSI address on $V is unreadable"
VSD_A=/dev/$VSD_A; VSD_B=/dev/$VSD_B; WSD_A=/dev/$WSD_A; WSD_B=/dev/$WSD_B
case "$VNIC_A" in ""|unbound) abort paths "V's path a session is not bound to a NIC ($VNIC_A): it would reconnect around the cut" ;; esac
on "$W" 20 "echo LBS=\$(blockdev --getss $WSD_B) BYTES=\$(blockdev --getsize64 $WSD_B)" > "$OUT/geom.txt"
LBS=$(sed -n 's/^LBS=\([0-9]*\) .*/\1/p' "$OUT/geom.txt"); BYTES=$(sed -n 's/.* BYTES=\([0-9]*\)$/\1/p' "$OUT/geom.txt")
[ -n "$LBS" ] && [ -n "$BYTES" ] && [ "$LBS" -gt 0 ] || abort geometry "$(tr '\n' ' ' < "$OUT/geom.txt")"
LBA=$(( BYTES / LBS - 1 ))
on "$W" 30 "sg_persist -n --in --read-keys $WSD_B" > "$OUT/keys_start.txt"
grep -qi ' 0x7e57' "$OUT/keys_start.txt" && abort keys "a test key is registered before the lap: $(tr '\n' ' ' < "$OUT/keys_start.txt" | cut -c1-200)"

# 2. V's switches, the mark, the mount in the background
ovq_cmd=""
[ -n "$OVQ" ] && ovq_cmd="echo $OVQ > /sys/module/mxfs/parameters/pr_offline_via_quiesce && "
[ -n "$DUR" ] && ovq_cmd="${ovq_cmd}echo $DUR > /sys/module/mxfs/parameters/pr_quarantine_durable && "
on "$V" 20 "${ovq_cmd}echo $Q > /sys/module/mxfs/parameters/pr_mount_quarantine && echo $PAUSE_MS > /sys/module/mxfs/parameters/dbg_pr_mount_register_pause_ms && echo $MARK > /dev/kmsg && echo Q=\$(cat /sys/module/mxfs/parameters/pr_mount_quarantine) PAUSE=\$(cat /sys/module/mxfs/parameters/dbg_pr_mount_register_pause_ms) OVQ=\$(cat /sys/module/mxfs/parameters/pr_offline_via_quiesce 2>/dev/null || echo absent) DUR=\$(cat /sys/module/mxfs/parameters/pr_quarantine_durable 2>/dev/null || echo absent)" > "$OUT/switches.txt"
grep -q "^Q=$Q PAUSE=$PAUSE_MS OVQ=" "$OUT/switches.txt" || abort switches "$(tr '\n' ' ' < "$OUT/switches.txt" | cut -c1-200) (a module without pr_mount_quarantine?)"
OVQ_NOW=$(sed -n 's/.* OVQ=\([a-z0-9]*\).*/\1/p' "$OUT/switches.txt" | tail -1)
[ -z "$OVQ" ] || [ "$OVQ_NOW" = "$OVQ" ] || abort switches "pr_offline_via_quiesce reads $OVQ_NOW, want $OVQ"
DUR_NOW=$(sed -n 's/.* DUR=\([a-z0-9]*\).*/\1/p' "$OUT/switches.txt" | tail -1)
[ -z "$DUR" ] || [ "$DUR_NOW" = "$DUR" ] || abort switches "pr_quarantine_durable reads $DUR_NOW, want $DUR"
TAG="$TAG dur=$DUR_NOW"
MOUNT_STARTED=1
( on "$V" 120 "t0=\$(date +%s%N); timeout 110 mount -t mxfs $MOPT $DEV $MNT; rc=\$?; echo MOUNT_RC=\$rc ms=\$(( (\$(date +%s%N) - t0) / 1000000 ))" > "$OUT/mount.txt" ) &
MOUNT_PID=$!

# 3. the arm, at the END of the mount's pause: LEAD_MS before its REGISTERs go out.  Armed early, the session
# notices the stall and the path is transport-offline before the REGISTER, which then is never sent (-ENOLINK, an
# outcome the mount knows): prmq1_a armed ~6 s early and measured outcome_unknown=0.  So a waiter on V itself polls
# its kernel log every 0.1 s for the pause line, sleeps PAUSE_MS - LEAD_MS, and applies the delay.
# The sleep is timed from the pause line's own kernel timestamp against /proc/uptime, not from when the waiter
# noticed the line: prmq1_d noticed it ~1 s late (a dmesg read per poll), slept PAUSE_MS - LEAD_MS from there, and
# armed after the REGISTERs had gone out (registered=2).  printk's clock and /proc/uptime agree on a guest that
# never suspends.  LEAD_ACTUAL_MS is what the arm left before the REGISTERs.
on "$V" $(( PAUSE_MS / 1000 + 80 )) "seen=0; for i in \$(seq 1 600); do if dmesg | awk -v m='$MARK' 'index(\$0, m) { f = 1 } f' | grep -aq 'P-DBG-PR-MOUNT-REGISTER-PAUSE'; then seen=1; break; fi; sleep 0.1; done; [ \$seen = 1 ] || { echo NO_PAUSE; exit 1; }; ts=\$(dmesg | awk -v m='$MARK' 'index(\$0, m) { f = 1 } f' | grep -a 'P-DBG-PR-MOUNT-REGISTER-PAUSE' | tail -1 | sed -n 's/^\[ *\([0-9.]*\)\].*/\1/p'); now=\$(cut -d' ' -f1 /proc/uptime); s=\$(awk -v t=\$ts -v n=\$now -v p=$PAUSE_MS -v l=$LEAD_MS 'BEGIN { x = t + (p - l) / 1000 - n; if (x < 0) x = 0; printf \"%.3f\", x }'); sleep \$s; tc qdisc replace dev $VNIC_A root netem delay ${DELAY_MS}ms limit 1000000 && { up=\$(cut -d' ' -f1 /proc/uptime); echo TC_OK pause_ts=\$ts seen_up=\$now slept_s=\$s armed_up=\$up LEAD_ACTUAL_MS=\$(awk -v t=\$ts -v a=\$up -v p=$PAUSE_MS 'BEGIN { printf \"%d\", (t + p / 1000 - a) * 1000 }'); }; dmesg | awk -v m='$MARK' 'index(\$0, m) { f = 1 } f' | grep -a 'P-DBG-PR-MOUNT-REGISTER-PAUSE' | tail -1" > "$OUT/tc_on_$V.txt"
grep -a 'P-DBG-PR-MOUNT-REGISTER-PAUSE' "$OUT/tc_on_$V.txt" > "$OUT/pause_line.txt"
if grep -q NO_PAUSE "$OUT/tc_on_$V.txt"; then
    wait "$MOUNT_PID"; on "$V" 10 "echo 0 > /sys/module/mxfs/parameters/dbg_pr_mount_register_pause_ms"
    abort pause "V's mount never reached its REGISTERs in 60 s ($(tr '\n' ' ' < "$OUT/mount.txt" | cut -c1-160))"
fi
grep -q TC_OK "$OUT/tc_on_$V.txt" || abort arm "the egress delay on $V $VNIC_A did not take: $(tr '\n' ' ' < "$OUT/tc_on_$V.txt" | cut -c1-200)"
ARM_ON=1
timeout 30 scripts/san_net.sh mute "$V" a on >> "$OUT/links.log" 2>&1 || abort arm "mute $V a on failed"
T_ARM=$(date +%s%N)
LEAD_ACT=$(sed -n 's/.*LEAD_ACTUAL_MS=\(-*[0-9]*\).*/\1/p' "$OUT/tc_on_$V.txt" | tail -1)
say "ARM zombie on $V path a, inside the mount's pause, lead_actual_ms=${LEAD_ACT:-unread} ($(grep -a TC_OK "$OUT/tc_on_$V.txt" | cut -c1-200))"

# 4. the mount returns; the fence
wait "$MOUNT_PID"
MOUNT_RC=$(sed -n 's/^MOUNT_RC=\([0-9]*\).*/\1/p' "$OUT/mount.txt" | tail -1)
say "V's mount: $(grep -a '^MOUNT_RC=' "$OUT/mount.txt" | tail -1) at +$(( ($(date +%s%N) - T_ARM) / 1000000 )) ms from the arm"
vklog 'P-PR-PATHS-REGISTERED|P-PR-MOUNT-REGISTER-UNKNOWN|P-PR-PATH-QUARANTINED' > "$OUT/register_lines.txt"
REGL=$(grep -a 'P-PR-PATHS-REGISTERED' "$OUT/register_lines.txt" | tail -1)
KV=$(sed -n 's/.* key=\(0x[0-9a-f]*\) .*/\1/p' <<< "$REGL")
UNKNOWN=$(sed -n 's/.* outcome_unknown=\([0-9]*\).*/\1/p' <<< "$REGL")
say "V's register line: $(cut -c1-220 <<< "$REGL")"
if [ "$FENCE" = 1 ] && [ "$MOUNT_RC" = 0 ] && [ -n "$KV" ]; then
    on "$W" 30 "for d in $WSD_A $WSD_B; do sg_turs \$d; sg_turs \$d; done > /dev/null 2>&1; sg_persist -n --out --register-ignore --param-sark=$KW $WSD_A; echo RA=\$?; sg_persist -n --out --register-ignore --param-sark=$KW $WSD_B; echo RB=\$?; sg_persist -n --out --preempt-abort --prout-type=5 --param-rk=$KW --param-sark=$KV $WSD_B; echo PA=\$?" > "$OUT/fence_W.txt"
    say "W's fence of V's key $KV: $(grep -a -E '^(RA|RB|PA)=' "$OUT/fence_W.txt" | tr '\n' ' ') at +$(( ($(date +%s%N) - T_ARM) / 1000000 )) ms from the arm"
    on "$W" 30 "sg_persist -n --in --read-full-status $WSD_B" > "$OUT/after_preempt.txt"
fi

# 5. THE READ, after V's late frames reached the target (still muted).  The arm stays on until the late REGISTER is
# SEEN executed (V's key on two nexuses), or LAND_WAIT_S after DELAY_MS: prmq2_b lifted it at +20 s, the fill looked
# at the path at once and took it offline as holding no registration (P-PR-PATH-LATE-OFFLINE, the existing
# protection), and the REGISTER executed ~25 s after it was sent, after the fill (SCST: PERSISTENT RESERVE OUT
# FINISHED at the nexus loss).  The hazard the switch removes is the other order: the late registration first, then
# the fill's probe.  Under q=1 the mount's unregister follows the REGISTER down the same path, so two may never be
# seen there; landed_ms says when it was.
left=$(( DELAY_MS - ($(date +%s%N) - T_ARM) / 1000000 ))
[ "$left" -le 0 ] || sleep "$(awk -v m="$left" 'BEGIN { printf "%.3f", m / 1000 }')"
LANDED_MS=none
for i in $(seq 1 "$LAND_WAIT_S"); do
    on "$W" 15 "sg_persist -n --in --read-full-status $WSD_B" > "$OUT/after_land.txt"
    if [ -n "$KV" ] && [ "$(grep -c "Key=$KV" "$OUT/after_land.txt")" -ge 2 ]; then
        LANDED_MS=$(( ($(date +%s%N) - T_ARM) / 1000000 )); break
    fi
    sleep 1
done
sleep "$(awk -v m="$LAND_SLACK_MS" 'BEGIN { printf "%.3f", m / 1000 }')"
on "$W" 15 "sg_persist -n --in --read-full-status $WSD_B" > "$OUT/after_land_slack.txt"
say "after_land: key on two nexuses at +$LANDED_MS ms from the arm; final read at +$(( ($(date +%s%N) - T_ARM) / 1000000 )) ms"

# 6. lift the arm; path a's state, the kernel log, THE PROBE
restore_arm
for i in $(seq 1 "$RECOVER_S"); do
    on "$V" 10 "sh /src/mxfs/tests/mpath/pathstate.sh $DEV; echo SDEV_STATE=\$(cat /sys/class/scsi_device/$VHCTL_A/device/state 2>/dev/null || { [ -e /sys/class/scsi_device/$VHCTL_A ] || echo removed; }); iscsiadm -m session 2>/dev/null | wc -l" > "$OUT/paths_${V}_after.txt"
    grep -q -E '^SDEV_STATE=(offline|removed)$' "$OUT/paths_${V}_after.txt" && break
    [ "$(awk -v p="$PORTAL_A" '/^PATH / && $0 ~ "portal=" p " " && /dev=running/' "$OUT/paths_${V}_after.txt" | wc -l)" -ge 1 ] && break
    sleep 1
done
sleep 10    # the reservation worker's fill looks at a returned path on its own beat
pa_state_cmd="cat /sys/class/scsi_device/$VHCTL_A/device/state 2>/dev/null || { [ -e /sys/class/scsi_device/$VHCTL_A ] || echo removed; }"
on "$V" 10 "$pa_state_cmd; multipath -ll $DEV 2>/dev/null | head -12" > "$OUT/path_a_final_$V.txt"
# the remote output can open with blank lines (the ssh wrapper's filtered banner): take the first state word.
# removed: the quarantine removed the path's SCSI device (pr_quarantine_durable=1), so no /sys/block entry is left
PATH_A_STATE=$(grep -m1 -E '^(running|offline|transport-offline|blocked|created|cancel|deleted|quiesce|created-blocked|removed)$' "$OUT/path_a_final_$V.txt"); PATH_A_STATE=${PATH_A_STATE:-unread}
# blk_sgio=1: the write goes to the path's sd device as a SCSI WRITE through SG_IO, so the target's answer (GOOD or
# RESERVATION CONFLICT) is what comes back; an offline device refuses the open
# only into a block device: with the device removed, sg_dd of=/dev/sdX creates a regular file there (a 20 GiB sparse
# one at the last LBA), and when the path returns the kernel cannot make its node, so multipathd's checker fails on it
# ('tur checker doesn't support this device') and the next prep finds one path (lapq_prmq4 lines 5-7, test3)
on "$V" 40 "if [ -b $VSD_A ]; then dd if=$VSD_A of=/root/prmq_blk.bin bs=$LBS skip=$LBA count=1 iflag=direct status=none; echo RD=\$?; sg_dd if=/root/prmq_blk.bin of=$VSD_A bs=$LBS seek=$LBA count=1 blk_sgio=1 verbose=1 2>&1 | tail -n 6; echo WR=\${PIPESTATUS[0]}; else echo NOT_A_BLOCK_DEVICE $VSD_A; echo RD=2; echo WR=2; fi" > "$OUT/probe.txt"
if grep -q '^RD=0$' "$OUT/probe.txt" && grep -q '^WR=0$' "$OUT/probe.txt"; then
    PROBE=accepted
elif grep -aqi 'reservation conflict' "$OUT/probe.txt"; then
    PROBE=conflict
elif grep -aqiE 'No such device|offline|No such device or address|not ready|Input/output error|No such file or directory|NOT_A_BLOCK_DEVICE' "$OUT/probe.txt" &&
     { [ "$PATH_A_STATE" = offline ] || [ "$PATH_A_STATE" = removed ]; }; then
    PROBE=refused_local
else
    PROBE=failed:$(grep -aE '^(RD|WR)=' "$OUT/probe.txt" | tr '\n' ',')
fi
# 6b. RESCAN=1: V rescans its sessions while still mounted, so a removed path comes back as a new device at the
# quarantined address (and an offline one stays as it is).  The fill must quarantine it again, not adopt it
# (P-PR-PATH-QUARANTINE-RETURNED); rescan_state is path a's state RESCAN_WAIT_S later.
RESCAN_STATE=none
if [ "$RESCAN" = 1 ]; then
    on "$V" 30 "iscsiadm -m session -R > /dev/null 2>&1; echo RESCAN_RC=\$?" > "$OUT/rescan_$V.txt"
    sleep "${RESCAN_WAIT_S:-15}"
    on "$V" 10 "$pa_state_cmd; sh /src/mxfs/tests/mpath/pathstate.sh $DEV" > "$OUT/path_a_rescan_$V.txt"
    RESCAN_STATE=$(grep -m1 -E '^(running|offline|transport-offline|blocked|created|cancel|deleted|quiesce|created-blocked|removed)$' "$OUT/path_a_rescan_$V.txt"); RESCAN_STATE=${RESCAN_STATE:-unread}
    say "rescan: $(grep -a RESCAN_RC "$OUT/rescan_$V.txt") path a state after ${RESCAN_WAIT_S:-15} s: $RESCAN_STATE"
fi
vklog 'P-PR-PATH-QUARANTINE|P-PR-PATH-ADOPTED|P-PR-PATH-LATE-OFFLINE|P-PR-PATH-OFFLINE-VIA-QUIESCE|P-PR-PATH-FILL|P277|P131-SELF-FENCE|hutting down filesystem|BUG:|Oops' > "$OUT/v_lines.txt"
QLINE=$(grep -ac 'P-PR-PATH-QUARANTINED' "$OUT/v_lines.txt")
ALINE=$(grep -ac 'P-PR-PATH-ADOPTED' "$OUT/v_lines.txt")
RLINE=$(grep -ac 'P-PR-PATH-QUARANTINE-RETURNED' "$OUT/v_lines.txt")
BUGS=$(grep -acE 'BUG:|Oops' "$OUT/v_lines.txt")
say "path a: state=$PATH_A_STATE probe=$PROBE rescan_state=$RESCAN_STATE quarantined_lines=$QLINE returned_lines=$RLINE adopted_lines=$ALINE bug_lines=$BUGS"

# 7. cleanup: V unmounts, path a running, V's key and the test keys go
on "$V" 70 "for m in \$(awk '\$3 == \"mxfs\" { print \$2 }' /proc/mounts); do timeout 60 umount \$m; echo UMOUNT \$m rc=\$?; done; echo running > /sys/block/$VSDN_A/device/state; echo 0 > /sys/module/mxfs/parameters/dbg_pr_mount_register_pause_ms; echo 1 > /sys/module/mxfs/parameters/pr_mount_quarantine; [ -w /sys/module/mxfs/parameters/pr_offline_via_quiesce ] && echo 1 > /sys/module/mxfs/parameters/pr_offline_via_quiesce; [ -w /sys/module/mxfs/parameters/pr_quarantine_durable ] && echo 1 > /sys/module/mxfs/parameters/pr_quarantine_durable; echo MXFS_LEFT=\$(awk '\$3 == \"mxfs\"' /proc/mounts | wc -l); echo STATE=\$(cat /sys/block/$VSDN_A/device/state)" > "$OUT/cleanup_V_umount.txt"
# a removed path comes back with the rescan (V is unmounted now, so nothing quarantines it); its name may differ
restore_paths
VSD_A2=$(path_field "$V" "$PORTAL_A" sd "$OUT/restore_paths_$V.txt")
[ -n "$VSD_A2" ] && VSD_A=/dev/$VSD_A2
sleep 5
on "$W" 30 "for d in $WSD_A $WSD_B; do sg_turs \$d; sg_turs \$d; done > /dev/null 2>&1; [ -n '$KV' ] && sg_persist -n --out --preempt --prout-type=5 --param-rk=$KW --param-sark=$KV $WSD_B; echo P=\$?; sg_persist -n --out --register-ignore --param-sark=0 $WSD_A; echo UA=\$?; sg_persist -n --out --register-ignore --param-sark=0 $WSD_B; echo UB=\$?" > "$OUT/cleanup_W.txt"
on "$V" 30 "for d in $VSD_A $VSD_B; do sg_turs \$d; sg_turs \$d; done > /dev/null 2>&1; for d in $VSD_A $VSD_B; do sg_persist -n --out --register-ignore --param-sark=0 \$d; echo U=\$?; done" > "$OUT/cleanup_V.txt"
on "$W" 30 "sg_persist -n --in --read-keys $WSD_B; sg_persist -n --in --read-reservation $WSD_B" > "$OUT/keys_end.txt"
LEFT=$(grep -ci ' 0x7e57' "$OUT/keys_end.txt")
[ -n "$KV" ] && LEFT=$(( LEFT + $(grep -ci " ${KV}\$" "$OUT/keys_end.txt") ))

kvc() { [ -n "$KV" ] && [ -f "$1" ] || { echo none; return; }; grep -c "Key=$KV" "$1"; }
KV_PRE=$(kvc "$OUT/after_preempt.txt"); KV_LAND=$(kvc "$OUT/after_land.txt"); KV_SLACK=$(kvc "$OUT/after_land_slack.txt")
PA=$(sed -n 's/^PA=//p' "$OUT/fence_W.txt" 2>/dev/null | tail -1)
if [ "$MOUNT_RC" != 0 ] || [ -z "$KV" ] || [ "${UNKNOWN:-0}" -lt 1 ] || { [ "$FENCE" = 1 ] && [ "$PA" != 0 ]; }; then
    V_=INVALID
elif [ "$ALINE" -gt 0 ] || { [ "$FENCE" = 1 ] && [ "$PROBE" = accepted ]; } ||
     { [ "$Q" = 1 ] && [ "$RESCAN_STATE" = running ]; }; then
    V_=EXPOSED
elif [ "$Q" = 1 ] && [ "$QLINE" -ge 1 ] && { [ "$PATH_A_STATE" = offline ] || [ "$PATH_A_STATE" = removed ]; } &&
     [ "$BUGS" = 0 ] && { [ "$FENCE" = 0 ] || [ "$PROBE" = refused_local ]; } &&
     { [ "$RESCAN" != 1 ] || [ "$RESCAN_STATE" = offline ] || [ "$RESCAN_STATE" = removed ]; }; then
    V_=PASS
else
    V_=INVALID
fi
say "RESULT: $V_ $TAG mount_rc=${MOUNT_RC:-none} lead_actual_ms=${LEAD_ACT:-unread} unknown=${UNKNOWN:-none} key=${KV:-none} quarantined_line=$QLINE adopted_line=$ALINE kv_after_preempt=$KV_PRE kv_after_land=$KV_LAND kv_after_slack=$KV_SLACK landed_ms=$LANDED_MS path_a_state=$PATH_A_STATE probe=$PROBE rescan_state=$RESCAN_STATE returned_line=$RLINE preempt_rc=${PA:-none} bug_lines=$BUGS keys_left=$LEFT out=$OUT"
case "$V_" in PASS) exit 0 ;; EXPOSED) exit 1 ;; *) exit 3 ;; esac
