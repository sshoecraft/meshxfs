#!/bin/bash
# tests/pr_residue_lap.sh <configuration> <label> -- a previous boot's PR key is registered again on one nexus after
# that boot ended, as a REGISTER that executed late at the target leaves it: is it removed, and does it still refuse
# mounts?  (D-REGISTER-OF-UNKNOWN-OUTCOME-CAN-LAND-AFTER-THE-NODES-FENCE-AND-IS-TRUSTED, part (c).)
#
# WHY.  lapq_prlate3 measured it at this target: a REGISTER the initiator was told failed executed ~25 s later, after a
# peer's PREEMPT AND ABORT of the key, and left the key on that nexus.  Nothing removed such a key.  A previous boot's
# key left on a path that is down when the host's next boot mounts was accepted for writes when the path came back
# (lapq_prres_d line 1: the write was accepted) and was not covered by a fence of the new key; with the path up, the
# new boot's mount was refused when the old key's ledger entry was FENCED (self-succession takes only a REGISTERED
# predecessor), or, when the entry was a clean departure's (still REGISTERED), the succession swapped the key on that one
# nexus and the mount went on with that path alone; and a whole-cluster bootstrap was refused on a FENCED key as
# unclassifiable.
#
# THE TWO PREVIOUS-BOOT STATES (STATE=):
#   clean   V unmounts cleanly, then its VM is destroyed.  Its ledger entry stays REGISTERED (the unregister follows the
#           last ledger write) and its slot record is EMPTY.
#   fenced  V's VM is destroyed mounted; W's recovery fences V's key (W logs P-PRKEY-FENCED key=<it>).
#
# SHAPE (V = the first pool node, W = the second; both start unmounted after the queue's prep):
#   MODE=down|up (V's own previous boot's key KO):
#     1. W mounts, V mounts; KO from V's P-PR-PATHS-REGISTERED line.  2. the STATE above.
#     3. V starts (a new boot), loads the tree's module, sets PARAM=SW, and registers KO on path a's nexus from userspace
#        (REGISTER sark=KO, what the late REGISTER leaves).  W reads FULL STATUS: KO on one nexus.
#     4. down: path a set offline, V mounts, W reads KO's registrations (path a still down), then path a set running and
#        at once the LUN's last block written back, unchanged, down it.  up: V mounts with path a up, then 5 s for the
#        path fill.
#   MODE=boot (W's FENCED key KW in a whole-cluster restart):
#     1. W mounts, V mounts; KW read.  2. W's VM destroyed mounted; V fences KW.  3. W starts, and registers KW on its
#     path a nexus from userspace (W stays unmounted).  4. V's VM destroyed mounted alone (its slot dirty: the next mount
#     is a whole-cluster bootstrap); V starts, loads the module, sets PARAM=SW, mounts.
#   5. Cleanup: V and W unmount; the staged key is taken off every path of the node that staged it; paths healed.
#
# PARAM defaults: down pr_residue_self_preempt; up/clean pr_succession_register_rest; up/fenced
#   pr_residue_self_unregister; boot pr_residue_boot.  PARAM= names another switch (pr_residue_clean_departure).
#
# RESULT: PASS|EXPOSED|INVALID|FAIL|ABORT mode= state= sw= param= mount_rc= staged= residue_after_mount= ... out=
#   down: PASS = mount rc 0, P-PR-RESIDUE-PREEMPTED after=ABSENT, KO on 0 nexuses after the mount, the write down path
#     a not accepted.  EXPOSED = KO still registered after the mount, or the write accepted.
#   up/clean: PASS = mount rc 0, P305-PR-SUCCESSION-REST rc=0 and a P-PR-PATHS-REGISTERED registered=2 line, KO on 0
#     nexuses.  EXPOSED = mount rc 0 and a path taken offline as holding no registration (P-PR-PATH-LATE-OFFLINE).
#   up/fenced: PASS = mount rc 0 with P305-PR-RESIDUE-UNREGISTERED register_rc=0, KO on 0 nexuses.  EXPOSED = refused.
#   boot: PASS = mount rc 0 with P-BOOT-KEY-RESIDUE, KW on 0 nexuses.  EXPOSED = P-BOOT-KEY-UNCLASSIFIED.
#   SW=0 is the control and is expected EXPOSED.  FAIL = a PASS with a BUG/Oops or filesystem shutdown line.
#   INVALID: the residue not staged on exactly one nexus, the state not reached, or none of the verdict's lines.
#   Raw outputs under /mxfs/evidence/<ts>_prres_<label>/.
#
# BOUNDS (per lap, after the queue's prep): unmounts 2 x 90 s; two mounts 2 x 40 s; a fence wait 60 s; per restart
#   (one, or two in boot mode): destroy + boot 180 s, /src and the map 150 s, module 30 s; staging 20 s; the mount 120 s;
#   the down arm's return and write 40 s; cleanup 250 s.  Whole, worst case: down/up 1150 s, boot 1480 s.
# Env: MODE (down|up|boot, required), SW (0|1, required), STATE (clean|fenced, clean; boot is always fenced),
#      PARAM (see above), MXFS_NODE_LIST (from the lap queue's #@pool line), MXFS_DEV (/dev/mapper/mpatha),
#      MXFS_MNT (/mnt/shared).
set -u
cd "$(dirname "$0")/.." || exit 2
CONFIG=${1:?usage: pr_residue_lap.sh <configuration> <label>}
LABEL=${2:?usage: pr_residue_lap.sh <configuration> <label>}
MODE=${MODE:-}
SW=${SW:-}
STATE=${STATE:-clean}
case "$MODE" in down|up|boot) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (MODE is down, up or boot)"; exit 2 ;; esac
case "$SW" in 0|1) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (SW is 0 or 1)"; exit 2 ;; esac
case "$STATE" in clean|fenced) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (STATE is clean or fenced)"; exit 2 ;; esac
case "$CONFIG" in */mpath*) ;; *) echo "RESULT: ABORT label=$LABEL stage=args ($CONFIG is not a multipath configuration)"; exit 2 ;; esac
[ "$MODE" = boot ] && STATE=fenced
case "$MODE/$STATE" in
    down/*) DEFPARAM=pr_residue_self_preempt ;;
    up/clean) DEFPARAM=pr_succession_register_rest ;;
    up/fenced) DEFPARAM=pr_residue_self_unregister ;;
    boot/*) DEFPARAM=pr_residue_boot ;;
esac
PARAM=${PARAM:-$DEFPARAM}
case "$CONFIG" in */caw/*) FT=0 ;; *) FT=1 ;; esac
DEV=${MXFS_DEV:-/dev/mapper/mpatha}
MNT=${MXFS_MNT:-/mnt/shared}
NODES_CSV=${MXFS_NODE_LIST:-}
[ -n "$NODES_CSV" ] || { echo "RESULT: ABORT label=$LABEL stage=pool (no MXFS_NODE_LIST: run it from a lap queue with a '#@pool' line)"; exit 2; }
read -r V W rest <<< "${NODES_CSV//,/ }"
[ -n "${W:-}" ] || { echo "RESULT: ABORT label=$LABEL stage=pool (two nodes needed, got [$NODES_CSV])"; exit 2; }
. tools/mxfs_lab.sh
PORTAL_A="$(lab_need san a | cut -d, -f2).1"; PORTAL_B="$(lab_need san b | cut -d, -f2).1"
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_prres_$LABEL
mkdir -p "$OUT" || exit 2
TREE_SV=$(modinfo mxfs.ko 2>/dev/null | awk '/srcversion/ { print $2 }')
TAG="label=$LABEL mode=$MODE state=$STATE sw=$SW param=$PARAM config=$CONFIG V=$V W=$W"
MARK="PRRES-MARK-$LABEL-$(date +%s%N)"
say() { echo "$(date -u +%FT%T.%3NZ) $*" | tee -a "$OUT/log"; }
on() {  # <node> <timeout s> <command>: the command on the node, its output only
    timeout "$2" tools/mxfs_sshpass.sh "$1" "$3" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you'
}
klog() {  # <node> <ERE>: the node's kernel lines since this lap's mark
    on "$1" 20 "dmesg | awk -v m='$MARK' 'index(\$0, m) { f = 1 } f' | grep -aE '$2'"
}
path_field() {  # <portal> <field> <file>
    awk -v p="$1" -v f="$2" '/^PATH / { v = ""; q = ""; for (i = 2; i <= NF; i++) { split($i, kv, "="); if (kv[1] == f) v = kv[2]; if (kv[1] == "portal") q = kv[2] } if (q == p) print v }' "$3" | head -1
}
umount_all() {  # <node> <file>
    on "$1" 90 "for m in \$(awk '\$3 == \"mxfs\" { print \$2 }' /proc/mounts); do timeout 60 umount \$m; echo UMOUNT \$m rc=\$?; done; echo MXFS_LEFT=\$(awk '\$3 == \"mxfs\"' /proc/mounts | wc -l)" > "$2"
}
mount_on() {  # <node> <file>: prints the mount's rc
    on "$1" 120 "mkdir -p $MNT; t0=\$(date +%s%N); timeout 110 mount -t mxfs $DEV $MNT; rc=\$?; echo MOUNT_RC=\$rc ms=\$(( (\$(date +%s%N) - t0) / 1000000 ))" > "$2"
    sed -n 's/^MOUNT_RC=\([0-9]*\).*/\1/p' "$2" | tail -1
}
reg_key() {  # <node>: the key of the node's last P-PR-PATHS-REGISTERED line since the mark
    klog "$1" 'P-PR-PATHS-REGISTERED' | tail -1 | sed -n 's/.* key=\(0x[0-9a-f]*\) .*/\1/p'
}
nexus_count() {  # <key> <file>: registrations of key in a FULL STATUS read
    grep -aci "Key=$1\$" "$2"
}
node_boot() {  # <node>: start it, wait for the boot to finish, /src and the map's two paths; paths into paths_<node>_boot.txt
    local n=$1 i up=0
    tools/node_power.sh start "$n" > "$OUT/start_$n.txt" 2>&1
    for i in $(seq 1 60); do
        if on "$n" 8 "test ! -e /run/nologin && echo BOOTED" | grep -q BOOTED; then up=1; break; fi
        sleep 3
    done
    say "$n booted=$up after ~$(( i * 3 )) s"
    [ "$up" = 1 ] || return 1
    on "$n" 150 "for try in 1 2 3 4 5 6; do mountpoint -q /src && break; mkdir -p /src; timeout 12 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp 2>/dev/null; sleep 4; done; for try in \$(seq 1 20); do [ -b $DEV ] && [ \$(multipath -ll 2>/dev/null | grep -c 'active ready running') -ge 2 ] && break; multipath > /dev/null 2>&1; sleep 3; done; mountpoint -q /src && echo SRC_OK; [ -b $DEV ] && echo DEV_OK; sh /src/mxfs/tests/mpath/pathstate.sh $DEV" > "$OUT/paths_${n}_boot.txt"
    grep -q SRC_OK "$OUT/paths_${n}_boot.txt" && grep -q DEV_OK "$OUT/paths_${n}_boot.txt"
}
node_module() {  # <node> [param sw]: the tree's module loaded fresh (a boot may have loaded one), mark, switch
    local set=""
    [ -n "${2:-}" ] && set="echo $3 > /sys/module/mxfs/parameters/$2; "
    on "$1" 40 "[ -d /sys/module/mxfs ] && rmmod mxfs; modprobe libcrc32c 2>/dev/null; insmod /root/mxfs.ko.prep force_transport=$FT target_cache_protected=1 dyndbg=+p; echo INSMOD_RC=\$?; ${set}echo $MARK > /dev/kmsg; echo SV=\$(cat /sys/module/mxfs/srcversion) SW=\$(cat /sys/module/mxfs/parameters/${2:-pr_residue_boot})" > "$OUT/insmod_$1.txt"
    grep -q "^SV=$TREE_SV SW=${3:-[01]}\$" "$OUT/insmod_$1.txt"
}
STAGER=""; SKEY=""; WSD_B=""
cleanup() {
    umount_all "$V" "$OUT/cleanup_umount_$V.txt"
    umount_all "$W" "$OUT/cleanup_umount_$W.txt"
    # heal first: a quarantined path's device is removed, and the unstage must reach its nexus (prres2 d_b, d_c, d_f
    # left the key registered when the unstage ran before the heal)
    for n in $V $W; do on "$n" 60 "sh /src/mxfs/tests/mpath/path_heal.sh $DEV 20; echo HEAL_RC=\$?" > "$OUT/cleanup_heal_$n.txt"; done
    if [ -n "$STAGER" ] && [ -n "$SKEY" ]; then
        on "$STAGER" 40 "for d in \$(ls /sys/block | grep '^sd'); do sg_persist -n --out --register --param-rk=$SKEY --param-sark=0 /dev/\$d > /dev/null 2>&1; echo U \$d=\$?; done" > "$OUT/cleanup_unstage.txt"
    fi
    [ -n "$WSD_B" ] && on "$W" 20 "sg_persist -n --in --read-full-status $WSD_B" > "$OUT/keys_end.txt"
}
abort() { say "RESULT: ABORT $TAG stage=$1 ($2) out=$OUT"; cleanup; exit 2; }
invalid() { say "RESULT: INVALID $TAG stage=$1 ($2) out=$OUT"; cleanup; exit 3; }
say "START $TAG dev=$DEV tree=$TREE_SV portals a=$PORTAL_A b=$PORTAL_B"

# 0. unmount, resolve paths, mark
for n in $V $W; do
    umount_all "$n" "$OUT/umount_$n.txt"
    grep -q '^MXFS_LEFT=0$' "$OUT/umount_$n.txt" || abort umount "$n still has an MXFS mount"
    on "$n" 20 "sh /src/mxfs/tests/mpath/pathstate.sh $DEV; echo $MARK > /dev/kmsg; cat /sys/module/mxfs/srcversion" > "$OUT/paths_$n.txt"
    grep -q "^$TREE_SV" "$OUT/paths_$n.txt" || abort module "$n does not run the tree's module $TREE_SV"
done
WSD_B=/dev/$(path_field "$PORTAL_B" sd "$OUT/paths_$W.txt")
[ "$WSD_B" != /dev/ ] || abort paths "W's path b device is missing"

# 1. both mount; the keys
[ "$(mount_on "$W" "$OUT/mount1_$W.txt")" = 0 ] || abort mount1 "W's first mount failed"
[ "$(mount_on "$V" "$OUT/mount1_$V.txt")" = 0 ] || abort mount1 "V's first mount failed"
KO=$(reg_key "$V"); KW=$(reg_key "$W")
say "first mounts: V key $KO, W key $KW"
[ -n "$KO" ] && [ -n "$KW" ] || abort keys "a P-PR-PATHS-REGISTERED key is missing"

wait_fenced() {  # <fencer> <key>: the fencer logs P-PRKEY-FENCED for key within 60 s
    local i
    for i in $(seq 1 60); do
        if klog "$1" "P-PRKEY-FENCED .*key=$2 " | grep -aq 'P-PRKEY-FENCED'; then say "$1 fenced $2 after $i s"; return 0; fi
        sleep 1
    done
    return 1
}

# 2. the previous boot's end
if [ "$MODE" = boot ]; then
    tools/node_power.sh destroy "$W" > "$OUT/destroy_$W.txt" 2>&1; say "W destroyed mounted rc=$?"
    wait_fenced "$V" "$KW" || invalid fence "V logged no P-PRKEY-FENCED for $KW within 60 s"
    klog "$V" 'P-PRKEY-FENCED|P236|P309' > "$OUT/v_fence_lines.txt"
    node_boot "$W" || abort boot "W did not come back with /src and $DEV"
    WSD_B=/dev/$(path_field "$PORTAL_B" sd "$OUT/paths_${W}_boot.txt"); WSD_A=/dev/$(path_field "$PORTAL_A" sd "$OUT/paths_${W}_boot.txt")
    [ "$WSD_B" != /dev/ ] && [ "$WSD_A" != /dev/ ] || abort paths "W's path devices are missing after its restart"
    on "$W" 20 "for m in \$(awk '\$3 == \"mxfs\" { print \$2 }' /proc/mounts); do echo STILL_MOUNTED \$m; done; sg_turs $WSD_A > /dev/null 2>&1; sg_persist -n --out --register --param-sark=$KW $WSD_A; echo ST=\$?" > "$OUT/stage.txt"
    STAGER=$W; SKEY=$KW
    tools/node_power.sh destroy "$V" > "$OUT/destroy_$V.txt" 2>&1; say "V destroyed mounted alone rc=$?"
elif [ "$STATE" = clean ]; then
    umount_all "$V" "$OUT/umount2_$V.txt"
    grep -q '^MXFS_LEFT=0$' "$OUT/umount2_$V.txt" || abort umount2 "V did not unmount"
    klog "$V" 'P-PRKEY-|P301|P302' > "$OUT/v_prev_boot_lines.txt"
    tools/node_power.sh destroy "$V" > "$OUT/destroy_$V.txt" 2>&1; say "V unmounted cleanly, destroyed rc=$?"
else
    tools/node_power.sh destroy "$V" > "$OUT/destroy_$V.txt" 2>&1; say "V destroyed mounted rc=$?"
    wait_fenced "$W" "$KO" || invalid fence "W logged no P-PRKEY-FENCED for $KO within 60 s"
    klog "$W" 'P-PRKEY-FENCED|P236|P309' > "$OUT/w_fence_lines.txt"
fi

# 3. V's next boot
node_boot "$V" || abort boot "V did not come back with /src and $DEV"
VSDN_A=$(path_field "$PORTAL_A" sd "$OUT/paths_${V}_boot.txt"); VSDN_B=$(path_field "$PORTAL_B" sd "$OUT/paths_${V}_boot.txt")
[ -n "$VSDN_A" ] && [ -n "$VSDN_B" ] || abort paths "V's path devices are missing after boot"
VHCTL_A=$(on "$V" 10 "basename \$(readlink -f /sys/block/$VSDN_A/device)" | grep -m1 -E '^[0-9]+:[0-9]+:[0-9]+:[0-9]+$')
[ -n "$VHCTL_A" ] || abort paths "path a's SCSI address on V is unreadable"
node_module "$V" "$PARAM" "$SW" || abort insmod "$(tr '\n' ' ' < "$OUT/insmod_$V.txt" | cut -c1-200) (want $TREE_SV, $PARAM=$SW)"
if [ "$MODE" != boot ]; then
    on "$V" 20 "sg_turs /dev/$VSDN_A > /dev/null 2>&1; sg_persist -n --out --register --param-sark=$KO /dev/$VSDN_A; echo ST=\$?" > "$OUT/stage.txt"
    STAGER=$V; SKEY=$KO
fi
on "$W" 20 "sg_persist -n --in --read-full-status $WSD_B" > "$OUT/staged_status.txt"
STAGED=$(nexus_count "$SKEY" "$OUT/staged_status.txt")
say "staged $SKEY by $STAGER ($(grep -a ST= "$OUT/stage.txt")): on $STAGED nexus(es)"
[ "$STAGED" = 1 ] || invalid stage "the residue key is on $STAGED nexuses, want 1"

# 4. the mount under test
if [ "$MODE" = down ]; then
    on "$V" 10 "echo offline > /sys/class/scsi_device/$VHCTL_A/device/state; cat /sys/class/scsi_device/$VHCTL_A/device/state" > "$OUT/path_a_down.txt"
    grep -qx offline "$OUT/path_a_down.txt" || abort path_down "path a would not go offline"
fi
MOUNT_RC=$(mount_on "$V" "$OUT/mount_test.txt")
on "$W" 20 "sg_persist -n --in --read-full-status $WSD_B" > "$OUT/after_mount_status.txt"
AFTER=$(nexus_count "$SKEY" "$OUT/after_mount_status.txt")
say "V's mount rc=${MOUNT_RC:-none} ($(tr '\n' ' ' < "$OUT/mount_test.txt" | cut -c1-80)); residue on $AFTER nexus(es) after it"
WRITE=none
if [ "$MODE" = down ]; then
    # path a back as iscsid or an operator brings it back, then at once a write of unchanged data down it (only into a
    # block device: a write to a removed device's name creates a file)
    on "$V" 40 "echo running > /sys/class/scsi_device/$VHCTL_A/device/state; d=\$(ls /sys/class/scsi_device/$VHCTL_A/device/block 2>/dev/null | head -1); echo DEV=\$d; if [ -n \"\$d\" ] && [ -b /dev/\$d ]; then lbs=\$(blockdev --getss /dev/\$d); lba=\$(( \$(blockdev --getsize64 /dev/\$d) / lbs - 1 )); dd if=/dev/\$d of=/root/prres_blk.bin bs=\$lbs skip=\$lba count=1 iflag=direct status=none; echo RD=\$?; sg_dd if=/root/prres_blk.bin of=/dev/\$d bs=\$lbs seek=\$lba count=1 blk_sgio=1 2>&1 | tail -n 3; echo WR=\${PIPESTATUS[0]}; else echo NOT_A_BLOCK_DEVICE; echo WR=2; fi; sleep 3; cat /sys/class/scsi_device/$VHCTL_A/device/state 2>/dev/null || echo removed" > "$OUT/write_down_a.txt"
    if grep -q '^WR=0$' "$OUT/write_down_a.txt"; then WRITE=accepted
    elif grep -aqi 'reservation conflict' "$OUT/write_down_a.txt"; then WRITE=conflict
    elif grep -q NOT_A_BLOCK_DEVICE "$OUT/write_down_a.txt"; then WRITE=refused_local
    else WRITE=failed; fi
    say "path a back; write down it: $WRITE"
elif [ "$MODE" = up ]; then
    sleep 5         # the path fill's look at any path the mount did not register
fi
klog "$V" 'P-PR-RESIDUE|P305|P-BOOT-KEY|P-BOOT-REG-FENCE|P-PRKEY-RESIDUE|P-PR-PATHS|P-PR-PATH-|hutting down filesystem|BUG:|Oops' > "$OUT/v_lines.txt"
PRE=$(grep -ac 'P-PR-RESIDUE-PREEMPTED .*after=ABSENT' "$OUT/v_lines.txt")
UNR=$(grep -ac 'P305-PR-RESIDUE-UNREGISTERED .*register_rc=0' "$OUT/v_lines.txt")
REST=$(grep -ac 'P305-PR-SUCCESSION-REST rc=0' "$OUT/v_lines.txt")
REG2=$(grep -ac 'P-PR-PATHS-REGISTERED .*registered=2' "$OUT/v_lines.txt")
LATEOFF=$(grep -ac 'P-PR-PATH-LATE-OFFLINE' "$OUT/v_lines.txt")
BRES=$(grep -ac 'P-BOOT-KEY-RESIDUE' "$OUT/v_lines.txt")
BUNC=$(grep -ac 'P-BOOT-KEY-UNCLASSIFIED' "$OUT/v_lines.txt")
BCLS=$(grep -acE 'P-BOOT-KEY-(CLASS|RESIDUE|UNCLASSIFIED)' "$OUT/v_lines.txt")
REFUSED=$(grep -acE 'P305-PR-SELF-SUCCESSION-REFUSED|P305-PR-PREDECESSOR-KEY-PRESENT' "$OUT/v_lines.txt")
BUGS=$(grep -acE 'BUG:|Oops' "$OUT/v_lines.txt")
SHUT=$(grep -ac 'hutting down filesystem' "$OUT/v_lines.txt")
say "lines: preempted_absent=$PRE unregistered=$UNR succession_rest=$REST registered2=$REG2 late_offline=$LATEOFF boot_residue=$BRES boot_unclassified=$BUNC boot_class_lines=$BCLS p305_refused=$REFUSED shutdown=$SHUT bug=$BUGS"

# 5. cleanup
cleanup
LEFT=$(nexus_count "$SKEY" "$OUT/keys_end.txt" 2>/dev/null)

V_=INVALID
case "$MODE/$STATE" in
    down/*)
        if [ "$AFTER" -ge 1 ] || [ "$WRITE" = accepted ]; then V_=EXPOSED
        elif [ "$MOUNT_RC" = 0 ] && [ "$PRE" -ge 1 ] && [ "$AFTER" = 0 ] && [ "$WRITE" != none ]; then V_=PASS; fi ;;
    up/clean)
        if [ "$MOUNT_RC" = 0 ] && [ "$REST" -ge 1 ] && [ "$REG2" -ge 1 ] && [ "$AFTER" = 0 ]; then V_=PASS
        elif [ "$MOUNT_RC" = 0 ] && [ "$LATEOFF" -ge 1 ]; then V_=EXPOSED; fi ;;
    up/fenced)
        if [ "${MOUNT_RC:-1}" != 0 ] && [ "$REFUSED" -ge 1 ]; then V_=EXPOSED
        elif [ "$MOUNT_RC" = 0 ] && [ "$UNR" -ge 1 ] && [ "$AFTER" = 0 ]; then V_=PASS; fi ;;
    boot/*)
        if [ "$BCLS" = 0 ]; then V_=INVALID
        elif [ "$BUNC" -ge 1 ]; then V_=EXPOSED
        elif [ "$MOUNT_RC" = 0 ] && [ "$BRES" -ge 1 ] && [ "$AFTER" = 0 ]; then V_=PASS; fi ;;
esac
[ "$V_" = PASS ] && { [ "$BUGS" = 0 ] && [ "$SHUT" = 0 ] || V_=FAIL; }
say "RESULT: $V_ $TAG mount_rc=${MOUNT_RC:-none} key=$SKEY staged=$STAGED residue_after_mount=$AFTER write_down_a=$WRITE preempted_absent=$PRE unregistered=$UNR succession_rest=$REST registered2=$REG2 late_offline=$LATEOFF boot_residue=$BRES boot_unclassified=$BUNC p305_refused=$REFUSED shutdown=$SHUT bug_lines=$BUGS keys_left=${LEFT:-unread} out=$OUT"
case "$V_" in PASS) exit 0 ;; EXPOSED) exit 1 ;; *) exit 3 ;; esac
