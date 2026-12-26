#!/bin/bash
# tests/sole_survivor_difree_lap.sh <label>
#
# D-SOLE-SURVIVOR-SHUTS-DOWN-ON-PEER-RESIDUE-THE-MULTI-PATH-HEALS, site 54 (MXFS_SS_DIFREE_ALREADY_FREE,
# xfs/libxfs/xfs_ialloc.c xfs_difree_inobt): a second inactivation, on the survivor, of an inode whose unlink and free
# the departed peer already completed.  The inobt bit is already set; the multi-node path aborts the ifree with
# -ESTALE (xfs_inactive_ifree turns that into a clean skip), the single-node path falls through to 'ir_free |= mask;
# ir_freecount++' for a bit already set: agi_freecount desynced from the mask, then a shutdown at the AGI bucket.
#
# WHY BIT 41 IS CLEAR IN BOTH ARMS.  Site 41 (MXFS_SS_INACTIVE_DBLFREE_GUARD, xfs_inactive's double-free guard) is the
#   outer guard: on a sole survivor running the multi-node checks it skips the inactivation of a shell whose home the
#   peer already freed (disk mode 0) before xfs_difree_inobt is ever called.  Site 54 is the inner one, reached only
#   when that guard is passed, so the lap passes it in both arms (the record's own recipe for site 54) and grades
#   site 54 alone: the fix runs it, the control (bit 54 also clear) skips it.
# WHY A ONLY CACHES F.  lapq_ssdf1 (4 laps, all VACUOUS, site 54 never reached) held F open on A: an open on a peer
#   defers the unlinker's free (P90-OPEN-PUBLISH), so B never freed F, and A's last close alone skipped the free
#   (INACT-SKIP-STALE reason=no-authority-unlocked-not-unlinked, disk_mode live).  Site 54 needs B's free to complete,
#   so A holds no open: it reads F (caching the inode), and B's remove then frees it.
#
# STEPS.  Power up the two pool nodes; prep (format, module, mount).  On A: sole_survivor_count=1 and
#   sole_survivor_sites with bit 41 clear (fix) or bits 41 and 54 clear (control); dynamic debug for xfs_ialloc.c
#   (P-DIFREE-DBL).  A mark in A's kernel log.
#     1. B creates F (4 KiB) in a directory of its own and syncs;
#     2. A reads F and stats it (F's inode cached on A; nothing held open);
#     3. B removes F and syncs (B's unlink and free complete: no open of F anywhere);
#     4. B unmounts cleanly (A alone, a sole survivor);
#     5. A drops its caches (the cached shell of F, nlink 0 after the reload, is evicted: a second inactivation);
#     6. A's counters for site 54, its kernel log from the mark, a write and sync on A;
#     7. both unmount; chk_mxfs -n (its orphan audit line kept); both mount and unmount.
# READ.
#   EXPOSED: A reached the site: sole_survivor_ran_n[54] + sole_survivor_skipped_n[54] >= 1 (the already-free branch
#     taken on a sole survivor).  Otherwise RESULT: VACUOUS with the counters and A's P-DIFREE lines.
#   control PASS (exposed=1): skipped_n[54] >= 1 and the single-node path's harm shown: a shutdown line on A, the write
#     on A failing, or chk_mxfs -n not clean.
#   fix PASS: ran_n[54] >= 1, skipped_n[54] = 0, no shutdown line on A, the write on A succeeds, chk_mxfs -n clean,
#     both mount.
# SHAPE=held (default cache: the steps above).  lapq_ssdf2 showed why caching alone never reaches site 54: B's free
#   reaches A through the eviction ring and flags the shell, whose eviction is then no second inactivation.  The held
#   shape builds the order the site needs, step by step:
#     1. B creates F (as above);
#     2h. A keeps F's inode in core through an O_PATH descriptor (tests/opath_hold.py: no open, so B's free is not
#        deferred), and A's dbg_evict_ring_skip_ino is set to F's number (TEST ONLY: A does not apply B's ring free,
#        the order of a peer that left before A's monitor read its ring);
#     3h. B opens F and holds it, then removes F and syncs (F is unlinked, nlink 0, its free deferred by B's own open);
#        A fstats its descriptor (A adopts nlink 0 from the platter: STAT nlink=0 is the step's proof);
#        B closes F (B's inactivation frees it) and syncs;
#     4. B unmounts (A alone);
#     5h. A closes its descriptor (A's last reference to an nlink-0 shell whose free it never learned of: the second
#        inactivation), then drops caches as in step 5.
#   The READ is the same.  A held lap whose STAT is not nlink=0 says so in its RESULT (adopt=<n>).
# Env: ARM=control|fix (default fix), SHAPE=cache|held (default cache), MXFS_CONFIG (default 2/net/mesh/direct),
#      MXFS_NODE_LIST/MXFS_POOL_NODES.
# Bound (derived): power-up, prep_cluster and probe steps 234 (lapq_cgo1, 101 and 117 s doubled); steps 1-6, ssh and
#   small file operations, 6 x 10 = 60 plus B's unmount 30 and A's inactivation settle 10; kernel log 40; the closing
#   unmounts 2 x 30, chk_mxfs -n 22, two mounts 2 x 71 (a CAW mount, lapq_rx6; a TCP mount is shorter), two unmounts
#   2 x 30 = 284.  Sum 234 + 100 + 40 + 284 = 658 s.  Line bound 660 s.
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
ALL=18446744073709551615
FIX=$(python3 -c 'print((2**64 - 1) & ~(1 << 41))')
CTL=$(python3 -c 'print((2**64 - 1) & ~(1 << 41) & ~(1 << 54))')
case "$ARM" in control) SITES=$CTL ;; fix) SITES=$FIX ;; *) echo "RESULT: ABORT label=$LABEL stage=args ARM must be control or fix (got '$ARM')"; exit 2 ;; esac
SHAPE=${SHAPE:-cache}
case "$SHAPE" in cache|held) ;; *) echo "RESULT: ABORT label=$LABEL stage=args SHAPE must be cache or held (got '$SHAPE')"; exit 2 ;; esac
CUE=/var/tmp/ssdf_cue_$LABEL
BHOLD=/var/tmp/ssdf_bhold_$LABEL.pid
MNT=/mnt/shared
D=$MNT/ssdf_$LABEL
HOLDOUT=/var/tmp/ssdf_hold_$LABEL.out
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_ssdifree_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
KO=/src/$TREE/mxfs.ko; KO_MD5=$(md5sum mxfs.ko | awk '{print $1}')
if [ -n "${MXFS_KO:-}" ] && [ -r "$MXFS_KO" ]; then KO=$MXFS_KO; KO_MD5=$(md5sum "$MXFS_KO" | awk '{print $1}'); fi
HARDRX='shutting down filesystem|Shutting down filesystem|BUG:|Oops|[Cc]orruption|Metadata CRC error|Structure needs cleaning'
PARAMS=/sys/module/mxfs/parameters
echo "=== sole_survivor_difree_lap label=$LABEL arm=$ARM sites=$SITES config=$MXFS_CONFIG A=$A B=$B ko_md5=$KO_MD5 $(date -u +%FT%TZ) ==="

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" "$B" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A,$B"
ensure_src_or_abort "$A"
ensure_src_or_abort "$B"
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
lun_of() { rs 15 "$1" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n'; }
LA=$(lun_of "$A"); LB=$(lun_of "$B")
[ -n "$LA" ] && [ -n "$LB" ] || abort device "no mxfs mount after the prep (A '$LA', B '$LB')"
trap 'rs 20 "$A" "echo $ALL > $PARAMS/sole_survivor_sites; echo 0 > $PARAMS/sole_survivor_count; [ -w $PARAMS/dbg_evict_ring_skip_ino ] && echo 0 > $PARAMS/dbg_evict_ring_skip_ino; echo \"file xfs_ialloc.c -p\" > /sys/kernel/debug/dynamic_debug/control; [ -s $HOLDOUT.pid ] && kill \$(cat $HOLDOUT.pid) 2>/dev/null" > /dev/null; rs 20 "$B" "[ -s $BHOLD ] && kill \$(cat $BHOLD) 2>/dev/null" > /dev/null; true' EXIT

mk="SSDF-$LABEL-$$"
measure "$A" 20 "$OUT/knobs.txt" '^SITES_NOW=' "the switches and dynamic debug on A" \
    "echo $SITES > $PARAMS/sole_survivor_sites; echo 1 > $PARAMS/sole_survivor_count; echo 'file xfs_ialloc.c +p' > /sys/kernel/debug/dynamic_debug/control; echo DD_RC=\$?; echo MULTI=\$(cat $PARAMS/sole_survivor_multi); echo SITES_NOW=\$(cat $PARAMS/sole_survivor_sites); echo '$mk' > /dev/kmsg"
[ "$(field "$OUT/knobs.txt" SITES_NOW)" = "$SITES" ] || abort knobs "sole_survivor_sites on A reads '$(field "$OUT/knobs.txt" SITES_NOW)', not $SITES"
[ "$(field "$OUT/knobs.txt" MULTI)" = 1 ] || abort knobs "sole_survivor_multi on A reads '$(field "$OUT/knobs.txt" MULTI)', not 1 (the default this lap's arms assume)"
site54() {  # <tag>: A's two counters for site 54 (array index 54 of the comma lists)
    measure "$A" 20 "$OUT/ctr_$1.txt" '^RAN54=' "A's site-54 counters ($1)" \
        "echo RAN54=\$(cut -d, -f55 $PARAMS/sole_survivor_ran_n) SKIP54=\$(cut -d, -f55 $PARAMS/sole_survivor_skipped_n)"
}
site54 start

# bstep/astep <tag> <cmd>: one step on that node
bstep() { measure "$B" 30 "$OUT/b_$1.txt" '^STEP_RC=[0-9]+$' "step $1 on B" "$2; echo STEP_RC=\$?"; }
astep() { measure "$A" 30 "$OUT/a_$1.txt" '^STEP_RC=[0-9]+$' "step $1 on A" "$2; echo STEP_RC=\$?"; }
bstep 1 "mkdir -p $D && head -c 4096 /dev/urandom > $D/F && sync && echo INO=\$(stat -c %i $D/F)"
INO=$(field "$OUT/b_1.txt" INO)
[ -n "$INO" ] || abort step1 "no inode number for F"
ADOPT=na
if [ "$SHAPE" = cache ]; then
    astep 2 "cat $D/F > /dev/null && echo CACHED ino=\$(stat -c %i $D/F)"
    grep -qa "^CACHED ino=$INO" "$OUT/a_2.txt" || abort cache "A did not read F (ino $INO): $(tr '\n' ' ' < "$OUT/a_2.txt" | cut -c1-200)"
    bstep 3 "rm -f $D/F && sync && sleep 2 && sync"
else
    astep 2h "rm -rf $CUE; mkdir -p $CUE; : > $HOLDOUT; setsid nohup python3 /src/$TREE/tests/opath_hold.py $D/F $CUE $HOLDOUT 240 > /dev/null 2>&1 < /dev/null & echo \$! > $HOLDOUT.pid; sleep 1; cat $HOLDOUT; echo $INO > $PARAMS/dbg_evict_ring_skip_ino && echo SKIP_NOW=\$(cat $PARAMS/dbg_evict_ring_skip_ino)"
    grep -qa "^HELD ino=$INO " "$OUT/a_2h.txt" || abort hold "A's O_PATH holder did not report F (ino $INO): $(tr '\n' ' ' < "$OUT/a_2h.txt" | cut -c1-200)"
    [ "$(field "$OUT/a_2h.txt" SKIP_NOW)" = "$INO" ] || abort knobs "dbg_evict_ring_skip_ino on A reads '$(field "$OUT/a_2h.txt" SKIP_NOW)', not $INO (a module without the test switch?)"
    # exec sleep: the holder IS the process that keeps fd 3, so killing its pid closes F (lapq_ssdf3 lap 2: a
    # 'sh -c ...; sleep' left the sleep child holding F open after the kill, and B's unmount failed busy)
    bstep 3h "setsid nohup sh -c 'exec 3< $D/F; exec sleep 240' > /dev/null 2>&1 < /dev/null & echo \$! > $BHOLD; sleep 1; rm -f $D/F && sync && echo B_UNLINKED"
    grep -qa '^B_UNLINKED' "$OUT/b_3h.txt" || abort unlink "B's held unlink of F: $(tr '\n' ' ' < "$OUT/b_3h.txt" | cut -c1-200)"
    astep 3a "touch $CUE/stat; sleep 2; cat $HOLDOUT"
    ADOPT=$(grep -aoE '^STAT nlink=[0-9]+' "$OUT/a_3a.txt" | head -1 | cut -d= -f2)
    bstep 3b "kill \$(cat $BHOLD) && sleep 2 && sync && sleep 2 && sync && echo B_CLOSED"
    grep -qa '^B_CLOSED' "$OUT/b_3b.txt" || abort close "B's close of F: $(tr '\n' ' ' < "$OUT/b_3b.txt" | cut -c1-200)"
fi
value_now_into urc "$B" 110 "$OUT/umount_b.txt" '^UMOUNT_RC=[0-9]+$' "B's unmount (A alone)" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
[ "${urc#UMOUNT_RC=}" = 0 ] || abort umount "B's unmount failed"
site54 alone
[ "$SHAPE" = held ] && astep 5h "touch $CUE/close; sleep 3; cat $HOLDOUT"
astep 5 "sleep 3; echo 2 > /proc/sys/vm/drop_caches; sleep 3; sync; sleep 2"
site54 after
measure "$A" 30 "$OUT/a_write.txt" '^AWRITE_RC=[0-9]+$' "a write on A after the close" "timeout 20 sh -c 'echo x > $D/a_after && sync'; echo AWRITE_RC=\$?"
AWR=$(field "$OUT/a_write.txt" AWRITE_RC)
window_into "$OUT/kmsg_a.txt" "$A" 40 "$mk"
for v in ctr_after:RAN54 ctr_start:RAN54 ctr_after:SKIP54 ctr_start:SKIP54; do
    case "$(field "$OUT/${v%%:*}.txt" "${v#*:}")" in ''|*[!0-9]*) abort counters "A's site-54 counter ${v#*:} in ${v%%:*} is not a number: $(tr '\n' ' ' < "$OUT/${v%%:*}.txt" | cut -c1-120)" ;; esac
done
RAN=$(( $(field "$OUT/ctr_after.txt" RAN54) - $(field "$OUT/ctr_start.txt" RAN54) ))
SKIP=$(( $(field "$OUT/ctr_after.txt" SKIP54) - $(field "$OUT/ctr_start.txt" SKIP54) ))
dbl=$(grep -ac "P-DIFREE-DBL .*agino=" "$OUT/kmsg_a.txt")
shut=$(grep -acE 'hutting down filesystem' "$OUT/kmsg_a.txt")
grep -aE 'P-DIFREE|hutting down|EFSCORRUPTED|xfs_inactive' "$OUT/kmsg_a.txt" | head -8 | sed 's/^/  A: /' | cut -c1-260
echo "STAGE close: ino=$INO site54 ran=$RAN skipped=$SKIP difree_dbl_lines=$dbl shutdown_lines=$shut a_write_rc=$AWR"

# 7. the volume
for n in "$A"; do rs 100 "$n" "timeout 90 umount $MNT" > /dev/null; done
value_now_into r "$A" 60 "$OUT/chk_n.txt" '^CHK_RC=[0-9]+$' "the cold chk_mxfs -n on A" "timeout 50 /src/$TREE/tools/chk_mxfs -n $LA > /var/tmp/ssdf_chk_$LABEL.txt 2>&1; echo CHK_RC=\$?; grep -a 'Orphan inode audit' /var/tmp/ssdf_chk_$LABEL.txt; tail -5 /var/tmp/ssdf_chk_$LABEL.txt"
CN=${r#CHK_RC=}
ZOMB=$(grep -aoE '[0-9]+ (on unlinked buckets|bucketed zombies)' "$OUT/chk_n.txt" | head -1 | grep -oE '^[0-9]+')
nm=0
for n in "$A" "$B"; do
    l=$LA; [ "$n" = "$B" ] && l=$LB
    rsx 200 "$n" "MXFS_DEV='$l' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_RETIRE_CONTRACT='' timeout 180 bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1 | tail -3; echo PREP_RC=\${PIPESTATUS[0]}" > "$OUT/mount_end_$n.txt" 2>&1
    grep -qa '^NODE_PREP_OK' "$OUT/mount_end_$n.txt" && nm=$((nm + 1))
done
for n in "$A" "$B"; do rs 100 "$n" "timeout 90 umount $MNT" > /dev/null; done

common="arm=$ARM shape=$SHAPE adopt=${ADOPT:-none} ino=$INO site54_ran=$RAN site54_skipped=$SKIP difree_dbl_lines=$dbl shutdown_lines=$shut a_write_rc=$AWR chk_n=$CN bucket_zombies=${ZOMB:-?} mounted_end=$nm/2 wall=$(el)s evidence=$OUT"
if [ $((RAN + SKIP)) -lt 1 ]; then echo "RESULT: VACUOUS label=$LABEL why=site-54-never-reached $common"; exit 3; fi
if [ "$ARM" = control ]; then
    ck "control: the sole survivor skipped site 54" "$( [ "$SKIP" -ge 1 ] && echo 1 || echo 0)" 1
    ck "control: the single-node path did harm (a shutdown, a failed write, or chk_mxfs -n not clean)" "$( { [ "$shut" -ge 1 ] || [ "$AWR" != 0 ] || [ "$CN" != 0 ]; } && echo 1 || echo 0)" 1
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL control exposed=$( [ $fails = 0 ] && echo 1 || echo 0 ) $common"
    exit $( [ $fails = 0 ] && echo 0 || echo 1 )
fi
ck "fix: the sole survivor ran site 54" "$( [ "$RAN" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: and never skipped it" "$SKIP" 0
ck "fix: no shutdown on A" "$shut" 0
ck "fix: a write on A after the close" "$AWR" 0
ck "fix: cold chk_mxfs -n" "$CN" 0
ck "fix: both nodes mount after" "$nm" 2
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fix fails=$fails $common"
[ $fails = 0 ]
