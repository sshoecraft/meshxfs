#!/bin/bash
# tests/sole_survivor_headleak_lap.sh <label>
#
# D-SOLE-SURVIVOR-SHUTS-DOWN-ON-PEER-RESIDUE-THE-MULTI-PATH-HEALS, site 55 (MXFS_SS_IUNLINK_INSERT_HEAL,
# xfs/libxfs/xfs_inode_util.c xfs_iunlink_insert_inode): an unlink, on a sole survivor, of an inode whose number its
# own unlinked bucket's head already names: a leaked head from the number's prior life (an inactivation skip whose
# unleak could not run, a multi-node-era leak), met when the reused number is unlinked.  The multi-node step adopts
# the leaked entry as this insert (P-IUNLINK-RECYCLE-HEAL: the platter already equals the post-insert state); the
# single-node step returns -EFSCORRUPTED inside xfs_droplink's dirty transaction: a shutdown.
#
# HOW THE LEAK IS MADE.  dbg_iunl_head_leak_ino (TEST ONLY, xfs/xfs_mxfs_relbar.c) set to F's number makes F's
#   removal from its bucket, as the bucket's only member, skip the head write once: F is freed with the head still
#   naming it.  Nothing else unlinks on A between the leak and the reuse (any other insert into that bucket would meet
#   the leaked head as a corrupt chain); the lap only creates.
# WHY A IS ALONE FIRST.  Site 55 counts on a sole survivor (the mount has had a peer, the peer gone); B mounts, writes
#   in the shared directory, and unmounts cleanly before the leak.
#
# STEPS.  Power up the two pool nodes; prep (format, module, mount).  On A: sole_survivor_count=1 and
#   sole_survivor_sites all (fix) or all but bit 55 (control); a mark in A's log.
#     1. B creates a directory and a file in it and syncs; A lists it;
#     2. B unmounts cleanly (A alone, a sole survivor);
#     3. A creates F in the directory and syncs; dbg_iunl_head_leak_ino = F's number; A removes F and syncs, and
#        waits for P-DBG-IUNL-HEAD-LEAK (the switch reads 0 after);
#     4. A creates files in the directory one at a time until one gets F's number (at most REUSE_N);
#     5. A removes that file and syncs (the insert that meets head == agino), then drops caches;
#     6. A's counters for site 55, its kernel log from the mark, a write and sync on A;
#     7. A unmounts; chk_mxfs -n; both mount and unmount.
# READ.
#   EXPOSED: the leak made (P-DBG-IUNL-HEAD-LEAK for F), F's number reused, and ran_n[55] + skipped_n[55] >= 1.
#     Otherwise RESULT: VACUOUS naming which (leak=, reuse_at=).
#   control PASS (exposed): skipped_n[55] >= 1 and the single-node step's harm: a shutdown line on A, the remove of
#     the reused file failing, the write on A failing, or chk_mxfs -n not clean.
#   fix PASS: ran_n[55] >= 1, skipped_n[55] = 0, P-IUNLINK-RECYCLE-HEAL for F's number, no shutdown line on A, the
#     remove and the write succeed, chk_mxfs -n clean with no bucket zombie, both mount.
# Env: ARM=control|fix (default fix), REUSE_N (default 300), MXFS_CONFIG (default 2/net/mesh/direct),
#      MXFS_NODE_LIST/MXFS_POOL_NODES.
# Bound (derived, as tests/sole_survivor_difree_lap.sh): power-up, prep_cluster and probe steps 234; steps 1-3 and 5-6,
#   ssh and small file operations, 6 x 10 = 60, B's unmount 30, the leak wait 20, the reuse loop 60 (300 creates and
#   stats in one ssh); kernel log 40; the closing unmount 30, chk_mxfs -n 22, two mounts 2 x 71, two unmounts 2 x 30
#   = 254.  Sum 234 + 170 + 40 + 254 = 698 s.  Line bound 700 s.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
A=${MXFS_NODE_LIST%%,*}
B=$(echo "$MXFS_NODE_LIST" | cut -d, -f2)
[ -n "$A" ] && [ -n "$B" ] && [ "$A" != "$B" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes two pool nodes needed (got '$MXFS_NODE_LIST')"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-2/net/mesh/direct}
case "$MXFS_CONFIG" in */disk/*) TRANSPORT=caw ;; *) TRANSPORT=tcp ;; esac
ARM=${ARM:-fix}
REUSE_N=${REUSE_N:-300}
ALL=18446744073709551615
CTL=$(python3 -c 'print((2**64 - 1) & ~(1 << 55))')
case "$ARM" in control) SITES=$CTL ;; fix) SITES=$ALL ;; *) echo "RESULT: ABORT label=$LABEL stage=args ARM must be control or fix (got '$ARM')"; exit 2 ;; esac
MNT=/mnt/shared
D=$MNT/sshl_$LABEL
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_ssheadleak_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
KO=/src/$TREE/mxfs.ko; KO_MD5=$(md5sum mxfs.ko | awk '{print $1}')
if [ -n "${MXFS_KO:-}" ] && [ -r "$MXFS_KO" ]; then KO=$MXFS_KO; KO_MD5=$(md5sum "$MXFS_KO" | awk '{print $1}'); fi
PARAMS=/sys/module/mxfs/parameters
echo "=== sole_survivor_headleak_lap label=$LABEL arm=$ARM sites=$SITES config=$MXFS_CONFIG A=$A B=$B ko_md5=$KO_MD5 $(date -u +%FT%TZ) ==="

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" "$B" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A,$B"
ensure_src_or_abort "$A"
ensure_src_or_abort "$B"
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
lun_of() { rs 15 "$1" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n'; }
LA=$(lun_of "$A"); LB=$(lun_of "$B")
[ -n "$LA" ] && [ -n "$LB" ] || abort device "no mxfs mount after the prep (A '$LA', B '$LB')"
trap 'rs 20 "$A" "echo 0 > $PARAMS/dbg_iunl_head_leak_ino; echo $ALL > $PARAMS/sole_survivor_sites; echo 0 > $PARAMS/sole_survivor_count" > /dev/null; true' EXIT

mk="SSHL-$LABEL-$$"
measure "$A" 20 "$OUT/knobs.txt" '^LEAK_NOW=' "the switches on A" \
    "echo $SITES > $PARAMS/sole_survivor_sites; echo 1 > $PARAMS/sole_survivor_count; echo MULTI=\$(cat $PARAMS/sole_survivor_multi); echo SITES_NOW=\$(cat $PARAMS/sole_survivor_sites); echo LEAK_NOW=\$(cat $PARAMS/dbg_iunl_head_leak_ino 2>&1 | tr ' ' _); echo '$mk' > /dev/kmsg"
[ "$(field "$OUT/knobs.txt" SITES_NOW)" = "$SITES" ] || abort knobs "sole_survivor_sites on A reads '$(field "$OUT/knobs.txt" SITES_NOW)', not $SITES"
[ "$(field "$OUT/knobs.txt" MULTI)" = 1 ] || abort knobs "sole_survivor_multi on A reads '$(field "$OUT/knobs.txt" MULTI)', not 1 (the default this lap's arms assume)"
[ "$(field "$OUT/knobs.txt" LEAK_NOW)" = 0 ] || abort knobs "dbg_iunl_head_leak_ino on A reads '$(field "$OUT/knobs.txt" LEAK_NOW)', not 0 (a module without the test switch?)"
site55() {  # <tag>: A's two counters for site 55 (array index 55 of the comma lists)
    measure "$A" 20 "$OUT/ctr_$1.txt" '^RAN55=' "A's site-55 counters ($1)" \
        "echo RAN55=\$(cut -d, -f56 $PARAMS/sole_survivor_ran_n) SKIP55=\$(cut -d, -f56 $PARAMS/sole_survivor_skipped_n)"
}
site55 start

bstep() { measure "$B" 30 "$OUT/b_$1.txt" '^STEP_RC=[0-9]+$' "step $1 on B" "$2; echo STEP_RC=\$?"; }
astep() { measure "$A" "${3:-30}" "$OUT/a_$1.txt" '^STEP_RC=[0-9]+$' "step $1 on A" "$2; echo STEP_RC=\$?"; }
# 1-2. B's work in the directory, then B leaves
bstep 1 "mkdir -p $D && head -c 4096 /dev/urandom > $D/b0 && sync"
astep 1 "ls -l $D > /dev/null"
value_now_into urc "$B" 110 "$OUT/umount_b.txt" '^UMOUNT_RC=[0-9]+$' "B's unmount (A alone)" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
[ "${urc#UMOUNT_RC=}" = 0 ] || abort umount "B's unmount failed"
# 3. the leak
# the keeper holds F's inode chunk allocated: lapq_sshl1 c1's F (2097280) was the only inode of a fresh chunk, the
# chunk went with F's free, and 300 creates never met the number again (VACUOUS number-not-reused)
astep 3 ": > $D/keep && head -c 4096 /dev/urandom > $D/F && sync && I=\$(stat -c %i $D/F) && echo INO=\$I && echo \$I > $PARAMS/dbg_iunl_head_leak_ino && echo ARMED=\$(cat $PARAMS/dbg_iunl_head_leak_ino) && rm -f $D/F && sync && for i in \$(seq 1 20); do dmesg | sed -n '/$mk/,\$p' | grep -q \"P-DBG-IUNL-HEAD-LEAK ino=\$I \" && break; sleep 1; done; echo LEAKED=\$(dmesg | sed -n '/$mk/,\$p' | grep -c \"P-DBG-IUNL-HEAD-LEAK ino=\$I \") LEAK_AFTER=\$(cat $PARAMS/dbg_iunl_head_leak_ino)" 40
INO=$(field "$OUT/a_3.txt" INO)
[ -n "$INO" ] || abort leak "no inode number for F: $(tr '\n' ' ' < "$OUT/a_3.txt" | cut -c1-200)"
[ "$(field "$OUT/a_3.txt" ARMED)" = "$INO" ] || abort knobs "dbg_iunl_head_leak_ino did not take F's number: $(tr '\n' ' ' < "$OUT/a_3.txt" | cut -c1-200)"
LEAKED=$(field "$OUT/a_3.txt" LEAKED)
# 4. the reuse: creates only
REUSE=none
if [ "${LEAKED:-0}" -ge 1 ]; then
    astep 4 "for i in \$(seq 1 $REUSE_N); do : > $D/g\$i || { echo CREATE_FAIL=\$i; break; }; [ \"\$(stat -c %i $D/g\$i)\" = $INO ] && { echo REUSE_AT=\$i; break; }; done" 60
    REUSE=$(field "$OUT/a_4.txt" REUSE_AT)
fi
# 5. the unlink of the reused number
RMRC=na
if [ -n "$REUSE" ] && [ "$REUSE" != none ]; then
    astep 5 "rm $D/g$REUSE; echo RM_RC=\$?; sync; sleep 3; echo 2 > /proc/sys/vm/drop_caches; sleep 2; sync"
    RMRC=$(field "$OUT/a_5.txt" RM_RC)
fi
# 6. counters, a write, A's log
site55 after
measure "$A" 30 "$OUT/a_write.txt" '^AWRITE_RC=[0-9]+$' "a write on A" "timeout 20 sh -c 'echo x > $MNT/sshl_after_$LABEL && sync'; echo AWRITE_RC=\$?"
AWR=$(field "$OUT/a_write.txt" AWRITE_RC)
window_into "$OUT/kmsg_a.txt" "$A" 40 "$mk"
for v in ctr_after:RAN55 ctr_start:RAN55 ctr_after:SKIP55 ctr_start:SKIP55; do
    case "$(field "$OUT/${v%%:*}.txt" "${v#*:}")" in ''|*[!0-9]*) abort counters "A's site-55 counter ${v#*:} in ${v%%:*} is not a number: $(tr '\n' ' ' < "$OUT/${v%%:*}.txt" | cut -c1-120)" ;; esac
done
RAN=$(( $(field "$OUT/ctr_after.txt" RAN55) - $(field "$OUT/ctr_start.txt" RAN55) ))
SKIP=$(( $(field "$OUT/ctr_after.txt" SKIP55) - $(field "$OUT/ctr_start.txt" SKIP55) ))
heal=$(grep -ac "P-IUNLINK-RECYCLE-HEAL ino=0x$(printf '%x' "$INO") " "$OUT/kmsg_a.txt")
shut=$(grep -acE 'hutting down filesystem|Internal error' "$OUT/kmsg_a.txt")
grep -aE 'P-DBG-IUNL|P-IUNLINK-RECYCLE|agi-recycle|hutting down|Internal error|EFSCORRUPTED' "$OUT/kmsg_a.txt" | head -10 | sed 's/^/  A: /' | cut -c1-260
echo "STAGE unlink: ino=$INO leaked=${LEAKED:-?} reuse_at=$REUSE rm_rc=$RMRC site55 ran=$RAN skipped=$SKIP heal_lines=$heal shutdown_lines=$shut a_write_rc=$AWR"

# 7. the volume
rs 100 "$A" "timeout 90 umount $MNT" > /dev/null
value_now_into r "$A" 60 "$OUT/chk_n.txt" '^CHK_RC=[0-9]+$' "the cold chk_mxfs -n on A" "timeout 50 /src/$TREE/tools/chk_mxfs -n $LA > /var/tmp/sshl_chk_$LABEL.txt 2>&1; echo CHK_RC=\$?; grep -a 'Orphan inode audit' /var/tmp/sshl_chk_$LABEL.txt; tail -5 /var/tmp/sshl_chk_$LABEL.txt"
CN=${r#CHK_RC=}
ZOMB=$(grep -aoE '[0-9]+ (on unlinked buckets|bucketed zombies)' "$OUT/chk_n.txt" | head -1 | grep -oE '^[0-9]+')
nm=0
for n in "$A" "$B"; do
    l=$LA; [ "$n" = "$B" ] && l=$LB
    rsx 200 "$n" "MXFS_DEV='$l' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_RETIRE_CONTRACT='' timeout 180 bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1 | tail -3; echo PREP_RC=\${PIPESTATUS[0]}" > "$OUT/mount_end_$n.txt" 2>&1
    grep -qa '^NODE_PREP_OK' "$OUT/mount_end_$n.txt" && nm=$((nm + 1))
done
for n in "$A" "$B"; do rs 100 "$n" "timeout 90 umount $MNT" > /dev/null; done

common="arm=$ARM ino=$INO leaked=${LEAKED:-?} reuse_at=$REUSE rm_rc=$RMRC site55_ran=$RAN site55_skipped=$SKIP heal_lines=$heal shutdown_lines=$shut a_write_rc=$AWR chk_n=$CN bucket_zombies=${ZOMB:-?} mounted_end=$nm/2 wall=$(el)s evidence=$OUT"
if [ "${LEAKED:-0}" -lt 1 ]; then echo "RESULT: VACUOUS label=$LABEL why=no-leak $common"; exit 3; fi
if [ "$REUSE" = none ] || [ -z "$REUSE" ]; then echo "RESULT: VACUOUS label=$LABEL why=number-not-reused-in-$REUSE_N $common"; exit 3; fi
if [ $((RAN + SKIP)) -lt 1 ]; then echo "RESULT: VACUOUS label=$LABEL why=site-55-never-reached $common"; exit 3; fi
if [ "$ARM" = control ]; then
    ck "control: the sole survivor skipped site 55" "$( [ "$SKIP" -ge 1 ] && echo 1 || echo 0)" 1
    ck "control: the single-node step did harm (a shutdown, a failed remove or write, or chk_mxfs -n not clean)" "$( { [ "$shut" -ge 1 ] || [ "$RMRC" != 0 ] || [ "$AWR" != 0 ] || [ "$CN" != 0 ]; } && echo 1 || echo 0)" 1
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL control exposed=$( [ $fails = 0 ] && echo 1 || echo 0 ) $common"
    exit $( [ $fails = 0 ] && echo 0 || echo 1 )
fi
ck "fix: the sole survivor ran site 55" "$( [ "$RAN" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: and never skipped it" "$SKIP" 0
ck "fix: the heal named F's number" "$( [ "$heal" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: no shutdown on A" "$shut" 0
ck "fix: the remove of the reused file" "$RMRC" 0
ck "fix: a write on A" "$AWR" 0
ck "fix: cold chk_mxfs -n" "$CN" 0
ck "fix: no bucket zombie" "${ZOMB:-1}" 0
ck "fix: both nodes mount after" "$nm" 2
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fix fails=$fails $common"
[ $fails = 0 ]
