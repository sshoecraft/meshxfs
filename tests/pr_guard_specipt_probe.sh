#!/bin/bash
# tests/pr_guard_specipt_probe.sh <label>
#
# A measurement before a design (D-RELEASED-OFFLINE-TOOL-STALLED-ACROSS-A-WHOLE-RUN-WRITES-AFTER-IT, shape S4 of
# /mxfs/evidence/design_released_inflight_runexcl.txt): can a persistent guard reservation be held by a registrant
# that is NO host's initiator?  S4 was rejected partly because the guard key had to be registered on some host's
# I_T nexus, and every process on that host -- a released offline tool included -- then writes through it.  A
# REGISTER with SPEC_I_PT names other initiators' TransportIDs; if the target registers an iSCSI name no host uses,
# and a Write Exclusive - All Registrants reservation then outlives the registering nexus's own unregistration, every
# real initiator is unregistered and refused, while any node that registers (a mount, a run) writes.
#
# STEPS (on the pool pair's LUN, nothing mounted; the LUN is reformatted by the next prep):
#   0. power up, prep_cluster (format and mount), unmount both.  A's capabilities (sg_persist --in -c).
#   1. A: REGISTER its own nexus with the guard key G and SPEC_I_PT naming iqn.2026-11.invalid.mxfs:guard (APTPL).
#      B: READ FULL STATUS -- which registrants exist and with which TransportIDs.
#   2. A: RESERVE type 7 (WE-AR) under G.  A: REGISTER with RK=G SARK=0 (unregisters A's nexus only).
#      B: READ FULL STATUS and READ RESERVATION.
#   3. Writes, each of one 4 KiB block read first and written back unchanged (O_DIRECT) at an LBA inside the volume's
#      envelope gap (block 2): from B (unregistered), from A (unregistered after step 2).
#   4. B: REGISTER its own key KB; the same write from B.
#   5. B: PR CLEAR under KB (removes every registration and the reservation); READ KEYS and RESERVATION.
# READ (raw, per step): the registrant list with TransportIDs, the reservation holder and type, each write's dd rc
#   and the kernel's 'reservation conflict' count on that node across the write.
#   SHAPE HOLDS iff: after step 2 the only registrant is the guard name, a type-7 reservation is held, both
#   unregistered writes fail with a reservation conflict, B's write after it registered succeeds, and step 5 leaves
#   no key and no reservation.  Anything else: SHAPE FAILS, with the step.
# Env: MXFS_CONFIG (default 2/net/mesh/direct), MXFS_NODE_LIST/MXFS_POOL_NODES (two nodes).
# Bound (derived): power-up and prep_cluster measured 101 and 117 s (lapq_cgo1), doubled 234; unmounts 4; 16 ssh
#   steps of at most 5 s = 80.  Sum 318 s.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
A=${MXFS_NODE_LIST%%,*}
B=$(echo "$MXFS_NODE_LIST" | cut -d, -f2)
[ -n "$A" ] && [ -n "$B" ] && [ "$A" != "$B" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes two pool nodes needed (got '$MXFS_NODE_LIST')"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-2/net/mesh/direct}
MNT=/mnt/shared
G=0x4d58474400000047          # "MXGD": no module or tool key carries the prefix
KB=0x4d5847440000b001
# the guard initiator: an iSCSI name no host uses, as a PORT identifier (TransportID format 01b: name plus ISID).
# A bare name (format 00b) is a wildcard SCST applies only to sessions already logged in under it
# (scst_pres.c scst_pr_register_with_spec_i_pt): lapq_prg1 sent one and nothing was registered for it.
GBASE=iqn.2026-11.invalid.mxfs:guard
GNAME="$GBASE,i,0x4d5847440001"
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_prguard_$LABEL
mkdir -p "$OUT"
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
echo "=== pr_guard_specipt_probe label=$LABEL config=$MXFS_CONFIG A=$A B=$B $(date -u +%FT%TZ) ==="

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" "$B" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A,$B"
ensure_src_or_abort "$A"
ensure_src_or_abort "$B"
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
lun_of() { rs 15 "$1" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n'; }
LA=$(lun_of "$A"); LB=$(lun_of "$B")
[ -n "$LA" ] && [ -n "$LB" ] || abort device "no mxfs mount after the prep (A '$LA', B '$LB')"
for n in "$A" "$B"; do
    value_now_into urc "$n" 110 "$OUT/umount_$n.txt" '^UMOUNT_RC=[0-9]+$' "the unmount on $n" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
    [ "${urc#UMOUNT_RC=}" = 0 ] || abort umount "the unmount on $n failed"
done
# with every mount gone the module has let its keys go; whatever is left is printed
st() { measure "$B" 20 "$OUT/status_$1.txt" '^ST_END' "the LUN's PR state ($1) from B" \
    "echo '--- full status'; sg_persist --in -s $LB 2>&1; echo '--- reservation'; sg_persist --in -r $LB 2>&1; echo ST_END"; }
# wr <tag> <node> <dev>: read block 2 and write it back unchanged, O_DIRECT; dd rc and the conflict count across it
wr() { measure "$2" 30 "$OUT/write_$1.txt" '^WR_END' "the write ($1) from $2" \
    "c0=\$(dmesg | grep -c 'reservation conflict'); dd if=$3 of=/var/tmp/prg_blk_$LABEL bs=4096 skip=2 count=1 iflag=direct 2>/dev/null; echo READ_RC=\$?; dd if=/var/tmp/prg_blk_$LABEL of=$3 bs=4096 seek=2 count=1 oflag=direct conv=notrunc 2>&1 | tail -1; echo WRITE_RC=\${PIPESTATUS[0]}; c1=\$(dmesg | grep -c 'reservation conflict'); echo CONFLICTS=\$((c1 - c0)); rm -f /var/tmp/prg_blk_$LABEL; echo WR_END"; }
measure "$A" 20 "$OUT/caps.txt" '^CAPS_RC=' "the target's PR capabilities from A" "sg_persist --in -c $LA 2>&1; echo CAPS_RC=\$?"
st start
# 1. the guard key: A's nexus and the named initiator
measure "$A" 20 "$OUT/s1_register.txt" '^S1_RC=' "A: REGISTER G with SPEC_I_PT" \
    "sg_persist --out --register --param-sark=$G --param-aptpl --transport-id=$GNAME $LA 2>&1; echo S1_RC=\$?"
st s1
# 2. the reservation under G, then A's own nexus unregistered
measure "$A" 20 "$OUT/s2_reserve.txt" '^S2_RC=' "A: RESERVE WE-AR under G, then unregister A's nexus" \
    "sg_persist --out --reserve --param-rk=$G --prout-type=7 $LA 2>&1; echo RESV_RC=\$?; sg_persist --out --register --param-rk=$G --param-sark=0 $LA 2>&1; echo S2_RC=\$?"
st s2
# 3. unregistered writes
wr B_unreg "$B" "$LB"
wr A_unreg "$A" "$LA"
# 4. B registers and writes
measure "$B" 20 "$OUT/s4_register.txt" '^S4_RC=' "B: REGISTER KB" "sg_persist --out --register --param-sark=$KB $LB 2>&1; echo S4_RC=\$?"
wr B_reg "$B" "$LB"
st s4
# 5. clean up
measure "$B" 20 "$OUT/s5_clear.txt" '^S5_RC=' "B: CLEAR under KB" "sg_persist --out --clear --param-rk=$KB $LB 2>&1; echo S5_RC=\$?"
st end

f() { grep -aoE "(^| )$2=[^ ]*" "$OUT/$1" | head -1 | cut -d= -f2; }
# registrants are the Key= lines of the full status only; the reservation section prints its own (Key=0x0 for an
# all-registrants reservation), which lapq_prg2's first grade counted as a second registrant
regs_s2=$(awk '/^--- full status/{f=1;next} /^--- reservation/{f=0} f && /Key=0x/' "$OUT/status_s2.txt" | wc -l)
guard_s2=$(grep -aic "$GBASE" "$OUT/status_s2.txt")
type7_s2=$(grep -aic 'Write Exclusive, all registrants' "$OUT/status_s2.txt")
keys_end=$(grep -ac 'Key=0x\|0x[0-9a-f]\{16\}' "$OUT/status_end.txt")
noresv_end=$(grep -aic 'NO reservation held\|no reservation' "$OUT/status_end.txt")
echo "STEP1 rc=$(f s1_register.txt S1_RC) registrants_after: $(grep -a 'Key=0x\|iSCSI name\|Transport Id' "$OUT/status_s1.txt" | tr -s ' \n' ' ' | cut -c1-300)"
echo "STEP2 resv_rc=$(f s2_reserve.txt RESV_RC) unreg_rc=$(f s2_reserve.txt S2_RC) registrants=$regs_s2 guard_name_seen=$guard_s2 type7=$type7_s2: $(grep -a 'Key=0x\|iSCSI name\|Transport Id\|reservation' "$OUT/status_s2.txt" | tr -s ' \n' ' ' | cut -c1-400)"
for t in B_unreg A_unreg B_reg; do echo "WRITE $t read_rc=$(f write_$t.txt READ_RC) write_rc=$(f write_$t.txt WRITE_RC) conflicts=$(f write_$t.txt CONFLICTS)"; done
echo "STEP5 clear_rc=$(f s5_clear.txt S5_RC) keys_left_lines=$keys_end no_reservation=$noresv_end"
holds=1
[ "$(f s1_register.txt S1_RC)" = 0 ] || holds=0
[ "$(f s2_reserve.txt RESV_RC)" = 0 ] && [ "$(f s2_reserve.txt S2_RC)" = 0 ] || holds=0
[ "$regs_s2" = 1 ] && [ "$guard_s2" -ge 1 ] && [ "$type7_s2" -ge 1 ] || holds=0
[ "$(f write_B_unreg.txt WRITE_RC)" != 0 ] && [ "$(f write_B_unreg.txt CONFLICTS)" -ge 1 ] 2>/dev/null || holds=0
[ "$(f write_A_unreg.txt WRITE_RC)" != 0 ] && [ "$(f write_A_unreg.txt CONFLICTS)" -ge 1 ] 2>/dev/null || holds=0
[ "$(f write_B_reg.txt WRITE_RC)" = 0 ] || holds=0
[ "$noresv_end" -ge 1 ] || holds=0
echo "RESULT: $( [ $holds = 1 ] && echo 'SHAPE-HOLDS' || echo 'SHAPE-FAILS' ) label=$LABEL wall=$(el)s evidence=$OUT"
exit 0
