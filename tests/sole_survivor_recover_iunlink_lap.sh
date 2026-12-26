#!/bin/bash
# tests/sole_survivor_recover_iunlink_lap.sh <label>
#
# D-SOLE-SURVIVOR-SHUTS-DOWN-ON-PEER-RESIDUE-THE-MULTI-PATH-HEALS, site 59 (MXFS_SS_RECOVER_IUNLINK_BUCKETS,
# xfs/xfs_log_recover.c xlog_recover_iunlink_ag): a mount-time log recovery whose unlinked-bucket pass runs after the
# mount has had a peer that is gone again.  The multi-node step sweeps only this node's slot bucket (every other
# bucket is a live peer's, or a dead node's that the elected survivor sweeps after replaying its slice); the
# single-node step sweeps all 64.
#
# HOW THE PASS COMES TO RUN ON A SOLE SURVIVOR.  A node's DLM starts before xfs_mountfs (pal/linux/xfs_super.c:6679,
#   7065) and a peer sighted before mxfs_dlm_cache_init registers the join callback is admitted directly
#   (dlm/v5_mount.c:20373-20406), so a peer can join while the node's own log recovery runs.  dbg_recover_iunlink_hold_ms
#   (TEST ONLY, xfs/xfs_mxfs_relbar.c) parks the recovery just before the pass; B mounts and unmounts inside the park;
#   writing 0 releases it.  A's own log needs recovery because A is destroyed while mounted ALONE (nobody replays its
#   slice; its next mount reclaims its own stamp and replays the slice as its own log) holding open-unlinked files.
# WHAT THE LAP ALSO RECORDS.  Whether B is admitted at all while A's recovery is parked (b_mount=), and A's and B's
#   kernel lines for it: a peer admitted while a member's mount-time recovery is unfinished is a question of its own.
#
# STEPS.  Power up the two pool nodes; prep (format, module, mount).
#     1. B unmounts (A alone, never a peer since its mount... A's NEXT mount is the one graded);
#     2. A makes N files, takes their handles, unlinks each while holding it open (tests/handle_reopen.py make) and
#        syncs (N zombies on A's slot bucket, the unlinks in A's slice);
#     3. A is destroyed and started again; /src on A;
#     4. A's mount runs detached with MXFS_ARM_MODARGS 'dbg_recover_iunlink_hold_ms=HOLD_MS sole_survivor_count=1
#        sole_survivor_sites=<arm>'; the lap waits for P-DBG-RECOVER-IUNLINK-HOLD in A's log;
#     5. B mounts (bounded) and, if it mounted, unmounts;
#     6. A's hold released (0); the lap waits for A's mount to finish (NODE_PREP_OK in its detached output);
#     7. A's counters for site 59, its kernel log from the boot, a write and sync on A;
#     8. A unmounts; chk_mxfs -n (its orphan audit: bucket zombies left); both mount and unmount.
# READ.
#   EXPOSED: the hold reached, the pass after the hold on a sole survivor (P-DBG-RECOVER-IUNLINK-HOLD-END alone_now=1
#     single=0, which is B's admission inside the park whether or not B's mount then finished), and
#     ran_n[59] + skipped_n[59] >= 1.
#     Otherwise RESULT: VACUOUS naming which.
#   control PASS (exposed): skipped_n[59] >= 1 (the single-node sweep of all 64 buckets ran); its harm, if any, is
#     printed (shutdown lines, chk, zombies) and not required: B's bucket is empty after B's clean unmount.
#   fix PASS: ran_n[59] >= 1, skipped_n[59] = 0, no shutdown line on A or B, A's mount finished, the write on A
#     succeeds, chk_mxfs -n clean with no bucket zombie (A's N zombies swept), both mount after.
# Env: ARM=control|fix (default fix), N (default 8), HOLD_MS (default 90000), MXFS_CONFIG (default 2/net/mesh/direct),
#      MXFS_NODE_LIST/MXFS_POOL_NODES.
# Bound (derived): power-up, prep_cluster and probe steps 234 (as tests/sole_survivor_difree_lap.sh); B's unmount 30,
#   A's make and sync 40, the destroy 60, A's restart and ssh 240 (its cap; ~30 typical), /src 30, the hold wait 120
#   (a TCP mount 71, lapq_rx6's CAW mount as the cap), B's mount 200 (prep_node's cap), B's unmount 100, the released
#   mount 120, counters 20, the write 30, kernel log 40 = 1030; the closing unmount 30, chk_mxfs -n 22, two mounts
#   2 x 71, two unmounts 2 x 30 = 254.  Sum 234 + 1030 + 254 = 1518 s.  Line bound 1520 s.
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
N=${N:-8}
HOLD_MS=${HOLD_MS:-90000}
ALL=18446744073709551615
CTL=$(python3 -c 'print((2**64 - 1) & ~(1 << 59))')
case "$ARM" in control) SITES=$CTL ;; fix) SITES=$ALL ;; *) echo "RESULT: ABORT label=$LABEL stage=args ARM must be control or fix (got '$ARM')"; exit 2 ;; esac
MNT=/mnt/shared
D=$MNT/ssri_$LABEL
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_ssrecoveriunlink_$LABEL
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
echo "=== sole_survivor_recover_iunlink_lap label=$LABEL arm=$ARM sites=$SITES n=$N hold_ms=$HOLD_MS config=$MXFS_CONFIG A=$A B=$B ko_md5=$KO_MD5 $(date -u +%FT%TZ) ==="

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" "$B" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A,$B"
ensure_src_or_abort "$A"
ensure_src_or_abort "$B"
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
lun_of() { rs 15 "$1" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n'; }
LA=$(lun_of "$A"); LB=$(lun_of "$B")
[ -n "$LA" ] && [ -n "$LB" ] || abort device "no mxfs mount after the prep (A '$LA', B '$LB')"
A_DOWN=0
trap 'rs 20 "$A" "[ -w $PARAMS/dbg_recover_iunlink_hold_ms ] && echo 0 > $PARAMS/dbg_recover_iunlink_hold_ms" > /dev/null; [ "$A_DOWN" = 1 ] && tools/node_power.sh start "$A" > /dev/null 2>&1; true' EXIT
prep_on() {  # <node> <lun> <timeout> <outfile> [modargs]: load and mount through prep_node
    rsx "$3" "$1" "MXFS_DEV='$2' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_RETIRE_CONTRACT='' MXFS_ARM_MODARGS='${5:-}' timeout $(( $3 - 20 )) bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1 | tail -3; echo PREP_RC=\${PIPESTATUS[0]}" > "$4" 2>&1
}

# 1. B leaves; 2. A's open-unlinked files and their unlinks in A's slice
value_now_into urc "$B" 110 "$OUT/umount_b0.txt" '^UMOUNT_RC=[0-9]+$' "B's unmount (A alone)" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
[ "${urc#UMOUNT_RC=}" = 0 ] || abort umount "B's first unmount failed"
measure "$A" 40 "$OUT/a_make.txt" '^STEP_RC=[0-9]+$' "A's make of $N open-unlinked files" \
    "mkdir -p $D && (setsid nohup python3 /src/$TREE/tests/handle_reopen.py make $D $N /var/tmp/ssri_h_$LABEL /var/tmp/ssri_p_$LABEL 900 > /var/tmp/ssri_make_$LABEL.out 2>&1 < /dev/null &); for i in \$(seq 1 40); do grep -q '^HANDLES' /var/tmp/ssri_make_$LABEL.out 2>/dev/null && break; sleep 0.5; done; cat /var/tmp/ssri_make_$LABEL.out; sync; echo STEP_RC=\$?"
grep -qa "^HANDLES made=$N held=$N" "$OUT/a_make.txt" || abort make "A's make did not report $N held files: $(tr '\n' ' ' < "$OUT/a_make.txt" | cut -c1-240)"

# 3. A destroyed and started again
tools/node_power.sh destroy "$A" > "$OUT/kill.txt" 2>&1; krc=$?
echo "KILL $A rc=$krc" >> "$OUT/kill.txt"
[ "$krc" = 0 ] || abort kill "the destroy of $A failed: $(tr '\n' ' ' < "$OUT/kill.txt" | cut -c1-200)"
A_DOWN=1
sleep 3
b0=$(date +%s); up=no
if tools/node_power.sh start "$A" >> "$OUT/kill.txt" 2>&1; then
    while [ $(( $(date +%s) - b0 )) -lt 240 ]; do
        rs 10 "$A" "echo NODE_UP" | grep -q NODE_UP && { up=yes; break; }
        sleep 5
    done
fi
echo "RESTART $A up=$up wall=$(( $(date +%s) - b0 ))s" >> "$OUT/kill.txt"
[ "$up" = yes ] || abort restart "$A did not answer ssh within 240 s of its restart"
A_DOWN=0
ensure_src_or_abort "$A"
BOOTMK="SSRI-BOOT-$LABEL-$$"
BMK="SSRI-B-$LABEL-$$"
rs 15 "$A" "echo $BOOTMK > /dev/kmsg" > /dev/null

# 4. A's mount, detached, parked before the pass
ARGS="dbg_recover_iunlink_hold_ms=$HOLD_MS sole_survivor_count=1 sole_survivor_sites=$SITES"
rs 20 "$A" "(setsid nohup bash -c \"MXFS_DEV='$LA' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_RETIRE_CONTRACT='' MXFS_ARM_MODARGS='$ARGS' timeout 400 bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT; echo PREP_RC=\\\$?\" > /var/tmp/ssri_amount_$LABEL.out 2>&1 < /dev/null &); echo LAUNCHED" > "$OUT/a_launch.txt"
grep -qa LAUNCHED "$OUT/a_launch.txt" || abort mount "A's detached mount was not launched"
wait_for_into wh "$A" 120 "$BOOTMK" 'P-DBG-RECOVER-IUNLINK-HOLD slot='
HOLD_LINE=""
if [ "$wh" != timeout ]; then
    # 5. B joins inside the park, then leaves
    rs 15 "$B" "echo $BMK > /dev/kmsg" > /dev/null
    prep_on "$B" "$LB" 200 "$OUT/b_mount.txt"
    BM=1; grep -qa '^NODE_PREP_OK' "$OUT/b_mount.txt" && BM=0
    BU=na
    if [ "$BM" = 0 ]; then
        value_now_into bu "$B" 110 "$OUT/umount_b1.txt" '^UMOUNT_RC=[0-9]+$' "B's unmount inside A's park" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
        BU=${bu#UMOUNT_RC=}
    fi
else
    BM=skipped; BU=na
fi
# 6. the park released; A's mount finishes
measure "$A" 20 "$OUT/release.txt" '^HOLD_NOW=' "A's park released" "[ -w $PARAMS/dbg_recover_iunlink_hold_ms ] && echo 0 > $PARAMS/dbg_recover_iunlink_hold_ms; echo HOLD_NOW=\$(cat $PARAMS/dbg_recover_iunlink_hold_ms 2>&1 | tr ' ' _)"
AM=1; i=0
while [ "$i" -lt 120 ]; do
    rs 15 "$A" "cat /var/tmp/ssri_amount_$LABEL.out" > "$OUT/a_mount.txt"
    grep -qa '^PREP_RC=' "$OUT/a_mount.txt" && break
    sleep 5; i=$((i + 5))
done
grep -qa '^NODE_PREP_OK' "$OUT/a_mount.txt" && AM=0
# 7. counters, a write, the logs
measure "$A" 20 "$OUT/ctr.txt" '^RAN59=' "A's site-59 counters" \
    "echo RAN59=\$(cut -d, -f60 $PARAMS/sole_survivor_ran_n) SKIP59=\$(cut -d, -f60 $PARAMS/sole_survivor_skipped_n)"
measure "$A" 30 "$OUT/a_write.txt" '^AWRITE_RC=[0-9]+$' "a write on A" "timeout 20 sh -c 'echo x > $MNT/ssri_after_$LABEL && sync'; echo AWRITE_RC=\$?"
AWR=$(field "$OUT/a_write.txt" AWRITE_RC)
window_into "$OUT/kmsg_a.txt" "$A" 40 "$BOOTMK"
[ "$BM" != skipped ] && window_into "$OUT/kmsg_b.txt" "$B" 40 "$BMK"
for v in RAN59 SKIP59; do case "$(field "$OUT/ctr.txt" "$v")" in ''|*[!0-9]*) abort counters "A's site-59 counter $v is not a number: $(tr '\n' ' ' < "$OUT/ctr.txt" | cut -c1-120)" ;; esac; done
RAN=$(field "$OUT/ctr.txt" RAN59); SKIP=$(field "$OUT/ctr.txt" SKIP59)   # module loaded at this boot: absolute = this mount's
HEND=$(grep -a 'P-DBG-RECOVER-IUNLINK-HOLD-END' "$OUT/kmsg_a.txt" | head -1)
HALONE=$(sed -n 's/.* alone_now=\([-0-9]*\) single=\([-0-9]*\).*/\1:\2/p' <<<"$HEND")
HSTART=$(grep -a 'P-DBG-RECOVER-IUNLINK-HOLD slot=' "$OUT/kmsg_a.txt" | head -1 | sed -n 's/.* alone_now=\([-0-9]*\) single=\([-0-9]*\).*/\1:\2/p')
scope=$(grep -ac 'P86-UNL-RECOVERY-SCOPE-SKIP' "$OUT/kmsg_a.txt")
shut=$(grep -acE 'hutting down filesystem|Internal error' "$OUT/kmsg_a.txt")
grep -aE 'P-DBG-RECOVER|P86-UNL|recover.*unlinked|hutting down|Internal error|Starting recovery|Ending recovery' "$OUT/kmsg_a.txt" | head -12 | sed 's/^/  A: /' | cut -c1-260
echo "STAGE pass: hold_wait=$wh hold_start(alone:single)=${HSTART:-?} hold_end=${HALONE:-?} b_mount=$BM b_umount=$BU a_mount=$AM site59 ran=$RAN skipped=$SKIP scope_skip_lines=$scope shutdown_lines=$shut a_write_rc=$AWR"

# 8. the volume
rs 100 "$A" "timeout 90 umount $MNT" > /dev/null
value_now_into r "$A" 60 "$OUT/chk_n.txt" '^CHK_RC=[0-9]+$' "the cold chk_mxfs -n on A" "timeout 50 /src/$TREE/tools/chk_mxfs -n $LA > /var/tmp/ssri_chk_$LABEL.txt 2>&1; echo CHK_RC=\$?; grep -a 'Orphan inode audit' /var/tmp/ssri_chk_$LABEL.txt; tail -5 /var/tmp/ssri_chk_$LABEL.txt"
CN=${r#CHK_RC=}
ZOMB=$(grep -aoE '[0-9]+ (on unlinked buckets|bucketed zombies)' "$OUT/chk_n.txt" | head -1 | grep -oE '^[0-9]+')
nm=0
for n in "$A" "$B"; do
    l=$LA; [ "$n" = "$B" ] && l=$LB
    prep_on "$n" "$l" 200 "$OUT/mount_end_$n.txt"
    grep -qa '^NODE_PREP_OK' "$OUT/mount_end_$n.txt" && nm=$((nm + 1))
done
for n in "$A" "$B"; do rs 100 "$n" "timeout 90 umount $MNT" > /dev/null; done

common="arm=$ARM n=$N hold_wait=$wh hold_start=${HSTART:-?} hold_end=${HALONE:-?} b_mount=$BM b_umount=$BU a_mount=$AM site59_ran=$RAN site59_skipped=$SKIP scope_skip_lines=$scope shutdown_lines=$shut a_write_rc=$AWR chk_n=$CN bucket_zombies=${ZOMB:-?} mounted_end=$nm/2 wall=$(el)s evidence=$OUT"
[ "$wh" = timeout ] && { echo "RESULT: VACUOUS label=$LABEL why=no-recovery-hold (A's mount never reached the pass: no log recovery?) $common"; exit 3; }
# B's admission is what the hold-end line proves (single=0: the mount has had a peer; alone_now=1: it is gone again).
# B's own mount may still fail: its root lookup is bounded at 25 s and A's mount is parked inside its recovery
# (D-2TCP-REMOUNT-ROOT-INODE-EIO-AT-25S-DEADLINE, lapq_ssri1 f1/c1: b_mount=1 with hold_end=1:0).  b_mount is printed,
# not required.
[ "$HALONE" = 1:0 ] ||{ echo "RESULT: VACUOUS label=$LABEL why=pass-not-on-a-sole-survivor $common"; exit 3; }
if [ $((RAN + SKIP)) -lt 1 ]; then echo "RESULT: VACUOUS label=$LABEL why=site-59-never-reached $common"; exit 3; fi
if [ "$ARM" = control ]; then
    ck "control: the sole survivor skipped site 59" "$( [ "$SKIP" -ge 1 ] && echo 1 || echo 0)" 1
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL control harm=$( { [ "$shut" -ge 1 ] || [ "$AM" != 0 ] || [ "$AWR" != 0 ] || [ "$CN" != 0 ]; } && echo 1 || echo 0 ) $common"
    exit $( [ $fails = 0 ] && echo 0 || echo 1 )
fi
ck "fix: the sole survivor ran site 59" "$( [ "$RAN" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: and never skipped it" "$SKIP" 0
ck "fix: no shutdown on A" "$shut" 0
ck "fix: A's mount finished" "$AM" 0
ck "fix: a write on A" "$AWR" 0
ck "fix: cold chk_mxfs -n" "$CN" 0
ck "fix: no bucket zombie (A's swept)" "${ZOMB:-1}" 0
ck "fix: both nodes mount after" "$nm" 2
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fix fails=$fails $common"
[ $fails = 0 ]
