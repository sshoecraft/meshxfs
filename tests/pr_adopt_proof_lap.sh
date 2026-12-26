#!/bin/bash
# tests/pr_adopt_proof_lap.sh <configuration> <label> -- a path the node does not know comes back holding the node's key
# while the paths it registered at mount no longer do: does the late-path fill adopt it?
# (D-REGISTER-OF-UNKNOWN-OUTCOME-CAN-LAND-AFTER-THE-NODES-FENCE-AND-IS-TRUSTED, part (a): pr_adopt_proof.)
#
# WHY.  The fill (pal/linux/kern.c mxfs_pal_scsi_pr_fill_paths) probes a path it does not know with REGISTER rk=key
# sark=key and adopted it on GOOD.  GOOD cannot tell a registration that outlived its session from one a late REGISTER
# made after a peer's PREEMPT AND ABORT (lapq_prlate3: that order happens at this target, 3 of 3).  pr_adopt_proof=1
# counts the path only when a path the map already knows proves, after that answer, that its own nexus still holds
# the key; a refusal there means fenced, and the late registration is undone.
#
# SHAPE (V = the first pool node, mounted alone; W = the second, unmounted, reads the target's state):
#   1. both nodes unmount MXFS; path devices and path a's SCSI address resolved; V sets pr_adopt_proof=PROOF and
#      pr_known_path_check=0 (so the inspection on conflicts does not withdraw V first: part (b) is graded by
#      tests/pr_known_path_lap.sh), and mounts.  registered=2 required.
#   2. V's userspace sends PREEMPT AND ABORT naming V's own key down path a: the key stays on nexus a only (what a
#      fence followed by a late REGISTER on nexus a leaves).  W reads FULL STATUS: one nexus.
#   3. V deletes path a's SCSI device and, DROP_S (0) later, rescans its sessions: path a comes back as a new device at
#      the same address, unknown to the map, holding V's key.  No gap by default: one fill pass forgets the deleted
#      device and meets the new one, and with path b (preempted) V's only path meanwhile, V's writes all conflict and
#      its own lease self-fences it within ~14 s (prap1 lines 2-5, DROP_S 10: the shutdown came before the fill saw
#      the returned path).
#   4. Up to WATCH_S: V's kernel log for P-PR-PATH-ADOPTED, P-PR-PATH-ADOPT-REFUSED, P-PR-PATH-ADOPT-UNPROVEN, and the
#      withdrawal (P277-FENCED-SELF-WITHDRAW / 'hutting down filesystem').
#   5. Cleanup: V unmounts (bounded), rescans and sets every offline path running; V's key goes from both paths.
#
# RESULT: PASS|EXPOSED|INVALID|ABORT proof=<PROOF> mount_rc= registered= key= preempt_rc= kv_after= back= adopted_line=
#   refused_line= unproven_lines= withdraw_ms= keys_left= out=<dir>
#   PASS (proof=1): P-PR-PATH-ADOPT-REFUSED, no P-PR-PATH-ADOPTED, and V withdrew within WATCH_S of the rescan.
#   EXPOSED: P-PR-PATH-ADOPTED (a registration that came after the fence was counted).  Expected of proof=0.
#   INVALID: the mount failed or registered fewer than 2 paths, the preempt failed, the key was not on exactly one nexus
#     after it, path a did not come back after the rescan, or neither line appeared.
#   Raw outputs under /mxfs/evidence/<ts>_prap_<label>/.
#
# BOUNDS (per lap, after the queue's prep): unmount 2 x 60 s worst; setup ~15 s; mount ~15 s; preempt + read ~5 s;
#   delete + DROP_S 10 s + rescan ~5 s; the watch WATCH_S 30 s; cleanup ~50 s: 250 s whole.
#
# MODE=foreign (chain (3) of the record, pr_foreign_quarantine): step 2 instead REPLACES V's key on nexus a with a
#   foreign test key KF (REGISTER AND IGNORE EXISTING KEY down path a: what a predecessor key of this host put back by
#   a late REGISTER after that incarnation's fence leaves), then path a is deleted and rescanned.  The fill must find
#   the foreign registration (REGISTER rk=0 sark=0 refused) and quarantine the path durably
#   (P-PR-PATH-FOREIGN-REGISTRATION, path removed); the control FQ=0 takes it offline only.  Then V forces every offline
#   device running (what iscsid and the transport do) and at once writes the LUN's last logical block back, unchanged,
#   down path a: under a
#   registrants-only reservation the target accepts it from a nexus holding KF.
#   RESULT for MODE=foreign: PASS (FQ=1): the foreign line, path a removed after the watch and after the forced
#   running, the write refused locally (no device).  EXPOSED: the write accepted, or path a adopted.  INVALID: the
#   replace failed or W did not see KF registered, or path a did not come back after the rescan.
# Env: MODE (adopt|foreign, adopt), FQ (pr_foreign_quarantine to set on V; unset = the module's), PROOF (0|1, required), DROP_S (10), WATCH_S (30), MXFS_NODE_LIST (from the lap queue's #@pool line),
#      MXFS_DEV (/dev/mapper/mpatha), MXFS_MNT (/mnt/shared), MXFS_MOUNT_OPTS.
set -u
cd "$(dirname "$0")/.." || exit 2
CONFIG=${1:?usage: pr_adopt_proof_lap.sh <configuration> <label>}
LABEL=${2:?usage: pr_adopt_proof_lap.sh <configuration> <label>}
PROOF=${PROOF:-}
case "$PROOF" in 0|1) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (PROOF is 0 or 1)"; exit 2 ;; esac
case "$CONFIG" in */mpath*) ;; *) echo "RESULT: ABORT label=$LABEL stage=args ($CONFIG is not a multipath configuration)"; exit 2 ;; esac
DROP_S=${DROP_S:-0}
MODE=${MODE:-adopt}
FQ=${FQ:-}
KF=0x7e57000000000033
case "$MODE" in adopt|foreign) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (MODE is adopt or foreign)"; exit 2 ;; esac
WATCH_S=${WATCH_S:-30}
DEV=${MXFS_DEV:-/dev/mapper/mpatha}
MNT=${MXFS_MNT:-/mnt/shared}
MOPT=${MXFS_MOUNT_OPTS:+-o $MXFS_MOUNT_OPTS}
NODES_CSV=${MXFS_NODE_LIST:-}
[ -n "$NODES_CSV" ] || { echo "RESULT: ABORT label=$LABEL stage=pool (no MXFS_NODE_LIST: run it from a lap queue with a '#@pool' line)"; exit 2; }
read -r V W rest <<< "${NODES_CSV//,/ }"
[ -n "${W:-}" ] || { echo "RESULT: ABORT label=$LABEL stage=pool (two nodes needed, got [$NODES_CSV])"; exit 2; }
. tools/mxfs_lab.sh
PORTAL_A="$(lab_need san a | cut -d, -f2).1"; PORTAL_B="$(lab_need san b | cut -d, -f2).1"
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_prap_$LABEL
mkdir -p "$OUT" || exit 2
TAG="label=$LABEL mode=$MODE proof=$PROOF config=$CONFIG V=$V W=$W"
MARK="PRAP-MARK-$LABEL-$(date +%s%N)"
say() { echo "$(date -u +%FT%T.%3NZ) $*" | tee -a "$OUT/log"; }
on() {  # <node> <timeout s> <command>: the command on the node, its output only
    timeout "$2" tools/mxfs_sshpass.sh "$1" "$3" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you'
}
vklog() {  # V's kernel lines since this lap's mark, matching <ERE>
    on "$V" 20 "dmesg | awk -v m='$MARK' 'index(\$0, m) { f = 1 } f' | grep -aE '$1'"
}
path_field() {  # <node> <portal> <field> [file]
    awk -v p="$2" -v f="$3" '/^PATH / { v = ""; q = ""; for (i = 2; i <= NF; i++) { split($i, kv, "="); if (kv[1] == f) v = kv[2]; if (kv[1] == "portal") q = kv[2] } if (q == p) print v }' "${4:-$OUT/paths_$1.txt}" | head -1
}
KV=""
cleanup() {
    on "$V" 120 "for m in \$(awk '\$3 == \"mxfs\" { print \$2 }' /proc/mounts); do timeout 60 umount \$m; echo UMOUNT \$m rc=\$?; done; echo 1 > /sys/module/mxfs/parameters/pr_known_path_check; echo 1 > /sys/module/mxfs/parameters/pr_adopt_proof; echo MXFS_LEFT=\$(awk '\$3 == \"mxfs\"' /proc/mounts | wc -l); sh /src/mxfs/tests/mpath/path_heal.sh $DEV 20; echo HEAL_RC=\$?" > "$OUT/cleanup_V_umount.txt"
    local a b
    a=$(path_field "$V" "$PORTAL_A" sd "$OUT/cleanup_V_umount.txt"); b=$(path_field "$V" "$PORTAL_B" sd "$OUT/cleanup_V_umount.txt")
    [ -n "$KV" ] && on "$V" 30 "for d in ${a:+/dev/$a} ${b:+/dev/$b}; do sg_turs \$d; sg_turs \$d; done > /dev/null 2>&1; for d in ${a:+/dev/$a} ${b:+/dev/$b}; do sg_persist -n --out --register --param-rk=$KV --param-sark=0 \$d; echo U \$d=\$?; sg_persist -n --out --register --param-rk=$KF --param-sark=0 \$d > /dev/null 2>&1; done" > "$OUT/cleanup_V.txt"
    on "$W" 30 "sg_persist -n --in --read-keys $WSD_B; sg_persist -n --in --read-reservation $WSD_B" > "$OUT/keys_end.txt"
}
abort() { say "RESULT: ABORT $TAG stage=$1 ($2) out=$OUT"; [ "${MOUNT_STARTED:-0}" = 1 ] && cleanup; exit 2; }
say "START $TAG dev=$DEV drop_s=$DROP_S watch_s=$WATCH_S portals a=$PORTAL_A b=$PORTAL_B"

# 1. unmount, resolve, switches, mount
for n in $V $W; do
    on "$n" 60 "for m in \$(awk '\$3 == \"mxfs\" { print \$2 }' /proc/mounts); do timeout 50 umount \$m; echo UMOUNT \$m rc=\$?; done; echo MXFS_LEFT=\$(awk '\$3 == \"mxfs\"' /proc/mounts | wc -l)" > "$OUT/umount_$n.txt"
    grep -q '^MXFS_LEFT=0$' "$OUT/umount_$n.txt" || abort umount "$n still has an MXFS mount: $(tr '\n' ' ' < "$OUT/umount_$n.txt" | cut -c1-200)"
    on "$n" 20 "sh /src/mxfs/tests/mpath/pathstate.sh $DEV" > "$OUT/paths_$n.txt"
done
VSDN_A=$(path_field "$V" "$PORTAL_A" sd); VSDN_B=$(path_field "$V" "$PORTAL_B" sd)
WSD_B=$(path_field "$W" "$PORTAL_B" sd)
say "paths V a=$VSDN_A b=$VSDN_B; W b=$WSD_B"
[ -n "$VSDN_A" ] && [ -n "$VSDN_B" ] && [ -n "$WSD_B" ] || abort paths "a path device is missing (paths_*.txt)"
WSD_B=/dev/$WSD_B
VHCTL_A=$(on "$V" 10 "basename \$(readlink -f /sys/block/$VSDN_A/device)" | grep -m1 -E '^[0-9]+:[0-9]+:[0-9]+:[0-9]+$')
[ -n "$VHCTL_A" ] || abort paths "path a's SCSI address on $V is unreadable"
fq_cmd=""
[ -n "$FQ" ] && fq_cmd="echo $FQ > /sys/module/mxfs/parameters/pr_foreign_quarantine && "
on "$V" 20 "${fq_cmd}echo $PROOF > /sys/module/mxfs/parameters/pr_adopt_proof && echo 0 > /sys/module/mxfs/parameters/pr_known_path_check && echo $MARK > /dev/kmsg && echo PROOF=\$(cat /sys/module/mxfs/parameters/pr_adopt_proof) CHECK=\$(cat /sys/module/mxfs/parameters/pr_known_path_check) FQ=\$(cat /sys/module/mxfs/parameters/pr_foreign_quarantine 2>/dev/null || echo absent)" > "$OUT/switches.txt"
grep -q "^PROOF=$PROOF CHECK=0 FQ=" "$OUT/switches.txt" || abort switches "$(tr '\n' ' ' < "$OUT/switches.txt" | cut -c1-200) (a module without pr_adopt_proof?)"
MOUNT_STARTED=1
on "$V" 120 "t0=\$(date +%s%N); timeout 110 mount -t mxfs $MOPT $DEV $MNT; rc=\$?; echo MOUNT_RC=\$rc ms=\$(( (\$(date +%s%N) - t0) / 1000000 ))" > "$OUT/mount.txt"
MOUNT_RC=$(sed -n 's/^MOUNT_RC=\([0-9]*\).*/\1/p' "$OUT/mount.txt" | tail -1)
FQ_NOW=$(sed -n 's/.* FQ=\([a-z0-9]*\).*/\1/p' "$OUT/switches.txt" | tail -1)
[ -z "$FQ" ] || [ "$FQ_NOW" = "$FQ" ] || abort switches "pr_foreign_quarantine reads $FQ_NOW, want $FQ"
TAG="$TAG fq=$FQ_NOW"
[ "$MOUNT_RC" = 0 ] || abort mount "$(tr '\n' ' ' < "$OUT/mount.txt" | cut -c1-200)"
REGL=$(vklog 'P-PR-PATHS-REGISTERED' | tail -1)
echo "$REGL" > "$OUT/register_line.txt"
KV=$(sed -n 's/.* key=\(0x[0-9a-f]*\) .*/\1/p' <<< "$REGL")
REGISTERED=$(sed -n 's/.* registered=\([0-9]*\).*/\1/p' <<< "$REGL")
say "V's register line: $(cut -c1-220 <<< "$REGL")"
[ -n "$KV" ] && [ "${REGISTERED:-0}" = 2 ] || abort register "V did not register its key on both paths (registered=${REGISTERED:-none})"
on "$W" 15 "sg_persist -n --in --read-reservation $WSD_B" > "$OUT/resv_before.txt"
RTYPE=5
case "$(grep -ai 'type:' "$OUT/resv_before.txt" | head -1)" in
    *"Write Exclusive, registrants only"*) RTYPE=5 ;;
    *"Exclusive Access, registrants only"*) RTYPE=6 ;;
    *"Write Exclusive, all registrants"*) RTYPE=7 ;;
    *"Exclusive Access, all registrants"*) RTYPE=8 ;;
    *"Exclusive Access"*) RTYPE=3 ;;
    *"Write Exclusive"*) RTYPE=1 ;;
esac

# 2. adopt: V's key on nexus a alone.  foreign: nexus a holds KF instead of V's key.
if [ "$MODE" = foreign ]; then
    on "$V" 20 "sg_turs /dev/$VSDN_A > /dev/null 2>&1; sg_persist -n --out --register-ignore --param-sark=$KF /dev/$VSDN_A; echo PA=\$?" > "$OUT/preempt_V.txt"
else
    on "$V" 20 "sg_turs /dev/$VSDN_A > /dev/null 2>&1; sg_persist -n --out --preempt-abort --prout-type=$RTYPE --param-rk=$KV --param-sark=$KV /dev/$VSDN_A; echo PA=\$?" > "$OUT/preempt_V.txt"
fi
PA=$(sed -n 's/^PA=//p' "$OUT/preempt_V.txt" | tail -1)
on "$W" 15 "sg_persist -n --in --read-full-status $WSD_B" > "$OUT/after_preempt.txt"
KV_AFTER=$(grep -c "Key=$KV" "$OUT/after_preempt.txt")
KF_AFTER=$(grep -c "Key=$KF" "$OUT/after_preempt.txt")
[ "$MODE" = foreign ] && KV_AFTER=$(( KF_AFTER == 1 && KV_AFTER == 1 ? 1 : 0 ))  # foreign: KF on a, KV on b
say "V's own-key preempt down path a: PA=${PA:-none} type=$RTYPE; V's key on $KV_AFTER nexus(es) after it"

# 3. path a leaves the map and comes back unknown
T0=$(date +%s%N)
on "$V" 40 "echo 1 > /sys/class/scsi_device/$VHCTL_A/device/delete; echo DEL=\$?; sleep $DROP_S; iscsiadm -m session -R > /dev/null 2>&1; echo RESCAN_RC=\$?; sleep 1; cat /sys/class/scsi_device/$VHCTL_A/device/state 2>/dev/null || echo absent" > "$OUT/rescan_V.txt"
cp "$OUT/rescan_V.txt" "$OUT/delete_V.txt"
BACK=$(grep -m1 -E '^(running|offline|absent|transport-offline|blocked)$' "$OUT/rescan_V.txt"); BACK=${BACK:-unread}
say "path a deleted ($(grep -a DEL= "$OUT/delete_V.txt")), rescanned ($(grep -a RESCAN_RC "$OUT/rescan_V.txt")): state $BACK"

# 4. the watch
WITHDRAW_MS=none
for i in $(seq 1 "$WATCH_S"); do
    vklog 'P277-FENCED-SELF-WITHDRAW|hutting down filesystem' > "$OUT/withdraw_lines.txt"
    # the ssh wrapper can leave blank lines: match the line itself, never test for a non-empty file
    if grep -aqE 'P277-FENCED-SELF-WITHDRAW|hutting down filesystem' "$OUT/withdraw_lines.txt"; then WITHDRAW_MS=$(( ($(date +%s%N) - T0) / 1000000 )); break; fi
    if vklog 'P-PR-PATH-ADOPTED' | grep -aq 'P-PR-PATH-ADOPTED'; then break; fi
    sleep 1
done
sleep 2
FORCED=none; FPROBE=none
if [ "$MODE" = foreign ]; then
    # what iscsid and the transport do to an offline device, then at once a write down path a (only into a block
    # device: sg_dd of= on a removed device creates a file)
    on "$V" 40 "for s in /sys/class/scsi_device/*/device/state; do [ \"\$(cat \$s)\" = offline ] && echo running > \$s && echo SET_RUNNING \$s; done; d=\$(ls /sys/class/scsi_device/$VHCTL_A/device/block 2>/dev/null | head -1); echo DEV=\$d; if [ -n \"\$d\" ] && [ -b /dev/\$d ]; then lbs=\$(blockdev --getss /dev/\$d); lba=\$(( \$(blockdev --getsize64 /dev/\$d) / lbs - 1 )); dd if=/dev/\$d of=/root/prap_blk.bin bs=\$lbs skip=\$lba count=1 iflag=direct status=none; echo RD=\$?; sg_dd if=/root/prap_blk.bin of=/dev/\$d bs=\$lbs seek=\$lba count=1 blk_sgio=1 2>&1 | tail -n 3; echo WR=\${PIPESTATUS[0]}; else echo NOT_A_BLOCK_DEVICE; echo RD=2; echo WR=2; fi; sleep 5; cat /sys/class/scsi_device/$VHCTL_A/device/state 2>/dev/null || echo removed" > "$OUT/forced_V.txt"
    FORCED=$(grep -m1 -E '^(running|offline|removed|transport-offline|blocked)$' "$OUT/forced_V.txt"); FORCED=${FORCED:-unread}
    if grep -q '^WR=0$' "$OUT/forced_V.txt"; then FPROBE=accepted
    elif grep -aqi 'reservation conflict' "$OUT/forced_V.txt"; then FPROBE=conflict
    elif grep -q NOT_A_BLOCK_DEVICE "$OUT/forced_V.txt"; then FPROBE=refused_local
    else FPROBE=failed; fi
    say "forced running: path a state 5 s later $FORCED, write down path a $FPROBE"
fi
vklog 'P277|P-PR-KNOWN-PATH|P-PR-PATH|P-PR-FILL|hutting down filesystem|BUG:|Oops' > "$OUT/v_lines.txt"
ALINE=$(grep -ac 'P-PR-PATH-ADOPTED' "$OUT/v_lines.txt")
RLINE=$(grep -ac 'P-PR-PATH-ADOPT-REFUSED' "$OUT/v_lines.txt")
ULINE=$(grep -ac 'P-PR-PATH-ADOPT-UNPROVEN' "$OUT/v_lines.txt")
BUGS=$(grep -acE 'BUG:|Oops' "$OUT/v_lines.txt")
FLINE=$(grep -ac 'P-PR-PATH-FOREIGN-REGISTRATION' "$OUT/v_lines.txt")
say "watch: foreign_lines=$FLINE adopted_lines=$ALINE refused_lines=$RLINE unproven_lines=$ULINE withdraw_ms=$WITHDRAW_MS bug_lines=$BUGS"

# 5. cleanup
cleanup
LEFT=$(( $(grep -ci " ${KV}\$" "$OUT/keys_end.txt") + $(grep -ci " ${KF}\$" "$OUT/keys_end.txt") ))

# adopt: path a must read running after the rescan, so the fill meets it.  foreign: the fill acts within the second the
# lap waits, so the path already reads absent (removed) or offline; it came back if the fill acted on it (the foreign
# line, or P-PR-PATH-LATE-OFFLINE) or the forced running found a device at its address (vfy3 lines d-g)
CAMEBACK=0
[ "$BACK" = running ] && CAMEBACK=1
if [ "$MODE" = foreign ]; then
    { [ "$FLINE" -ge 1 ] || grep -aq 'P-PR-PATH-LATE-OFFLINE' "$OUT/v_lines.txt" || grep -q '^DEV=sd' "$OUT/forced_V.txt"; } && CAMEBACK=1
fi
if [ "${PA:-x}" != 0 ] || [ "$KV_AFTER" != 1 ] || [ "$CAMEBACK" != 1 ]; then
    V_=INVALID
elif [ "$MODE" = foreign ]; then
    if [ "$ALINE" -gt 0 ] || [ "$FPROBE" = accepted ]; then V_=EXPOSED
    elif [ "$FLINE" -ge 1 ] && [ "$FORCED" = removed ] && [ "$FPROBE" = refused_local ] && [ "$BUGS" = 0 ]; then V_=PASS
    else V_=INVALID; fi
elif [ "$ALINE" -gt 0 ]; then
    V_=EXPOSED
elif [ "$PROOF" = 1 ] && [ "$RLINE" -ge 1 ] && [ "$WITHDRAW_MS" != none ] && [ "$BUGS" = 0 ]; then
    V_=PASS
else
    V_=INVALID
fi
say "RESULT: $V_ $TAG mount_rc=$MOUNT_RC registered=$REGISTERED key=$KV preempt_rc=${PA:-none} kv_after=$KV_AFTER back=$BACK adopted_line=$ALINE refused_line=$RLINE unproven_lines=$ULINE withdraw_ms=$WITHDRAW_MS foreign_line=$FLINE forced_state=$FORCED forced_write=$FPROBE bug_lines=$BUGS keys_left=$LEFT out=$OUT"
case "$V_" in PASS) exit 0 ;; EXPOSED) exit 1 ;; *) exit 3 ;; esac
