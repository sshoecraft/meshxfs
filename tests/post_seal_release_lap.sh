#!/bin/bash
# tests/post_seal_release_lap.sh — one lap of
# D-UNMOUNT-AFTER-KILLED-WORKLOAD-DIRTIED-AFTER-SB-SEAL-NODE-CANNOT-REMOUNT: does a
# lock a peer asks for after this node's SB summary seal dirty its clean departure?
#
# THE DEFECT.  put_super's final SB summary sync quiesces the log under the cluster
# summary lock and then SEALS the mount (m_mxfs_sb_sealed): a transaction after the
# seal makes the sealed quiesce refuse the unmount record (P-SB-LATE-DIRTY-COVER), so
# the departure is dirty, the slot is kept, and the node cannot mount again until a
# peer fences it and replays its slice.  The node's DLM still serves peers after the
# seal, until the inode-cluster purge and the AG force-release that follow it, and a
# release served there published its clean-release marker: a transaction.  Measured
# (run 20261030T083948Z-g2c, 2/disk/caw/direct): test29 'P-SB-SEALED' 09:01:31,
# 'P-SB-SEAL-TRANS ... comm=kworker/0:6 caller=mxfs_relmark_publish+0x118' 09:01:34
# while test30 unmounted, then 'P-SB-LATE-DIRTY-COVER ... trans=1' and a refused
# remount.  THE FIX (relmark_skip_sealed, default 1): after a clean seal the covered
# log holds no image a marker could classify, so the release publishes none
# (P-RELMARK-SKIP-SEALED); relmark_skip_sealed=0 is the same-build control.
#
# THE SHAPE.  A and B are MXFS_NODE_LIST's two nodes.  A writes NFILES files in a
# fresh directory (inodes, clusters and extents in A's own AGs, so A holds those
# tenures EX at its unmount) and syncs; B does not touch them.  A is armed with
# dbg_post_seal_park_ms=PARK_MS (test only, one-shot: put_super parks right after
# the seal while the DLM still serves) and unmounts in the background.  Once A logs
# P-DBG-POST-SEAL-PARK, B removes A's directory (the inode clusters and the AGs its
# extents free into are A's: AG and cluster releases A serves after its seal) and
# then unmounts (its final sync asks for the summary key), both inside A's park: the
# incident's simultaneous unmount, made certain.  A's park ends and its unmount
# completes; the departure is graded from A's kernel log and the platter.
#   ARM=ctl  relmark_skip_sealed=0 on A.  Expected (the record's failure): between
#            A's park lines, P-SB-SEAL-TRANS ... caller=mxfs_relmark_publish; then
#            P-SB-LATE-DIRTY-COVER and no P-SB-SEAL-OK; the cold check finds a
#            journal slice NOT REPLAYED.
#   ARM=fix  relmark_skip_sealed=1 (the default).  Expected: P-RELMARK-SKIP-SEALED
#            between A's park lines, no P-SB-SEAL-TRANS after the seal, no
#            P-SB-LATE-DIRTY-COVER, P-SB-SEAL-OK; A's unmount, B's removal and B's
#            unmount return 0; the cold check is clean with no slice unreplayed;
#            A mounts again alone and unmounts cleanly.
#   EXPOSED  a release on A was served after its seal: the control's
#            P-SB-SEAL-TRANS caller=mxfs_relmark_publish, the fix's
#            P-RELMARK-SKIP-SEALED, both between A's park lines.  Unexposed is
#            VACUOUS, never a PASS.
# The pr_debug probes graded here print because the rig loads mxfs with dyndbg=+p
# (tests/setup/prep_node.sh); A's P-SB-SEALED line is required as proof.
#
# Derived time budget: prep (run.sh's own prep_cluster budget, 300 s, which counts
# the host lock and VM boot waits; 34-84 s measured for this pair without them) +
# switches and followers ~30 s + A's writes (NFILES=64 x 256 KiB) <=10 s + A's
# unmount up to its seal <=15 s (12.8 s measured for a whole loaded unmount) + the
# park PARK_MS=25 s, inside which B's removal and B's unmount run (each bounded
# below) + A's unmount after the park <=15 s + windows ~10 s + the cold check
# <=170 s + the fix's remount and unmount <=60 s => ~635 s worst case with no lock
# or boot waits; caller bound 720 s.  A timeout IS a failure.
#
# Usage: ARM=ctl|fix MXFS_NODE_LIST=A,B [MXFS_GROUP=g2d] [MXFS_CONFIG=2/disk/caw/direct]
#        [PARK_MS=25000] [NFILES=64] tests/post_seal_release_lap.sh <label>
# Exit 0 = the arm's expectation met, 1 = not met, 2 = ABORT or VACUOUS.
set -u
LABEL=${1:?label}
ARM=${ARM:-}
case "$ARM" in ctl|fix) ;; *) echo "ABORT: ARM must be ctl or fix (got '$ARM')"; exit 2 ;; esac
cd "$(dirname "$0")/.." || exit 2
SSH=tools/mxfs_sshpass.sh
MNT=${MXFS_MNT:-/mnt/shared}
P=/sys/module/mxfs/parameters
CONFIG=${MXFS_CONFIG:-2/disk/caw/direct}
NODES=${MXFS_NODE_LIST:?MXFS_NODE_LIST=A,B}
A=${NODES%%,*}; B=${NODES##*,}
[ "$A" != "$B" ] && [ "${NODES//[^,]/}" = "," ] || { echo "ABORT: MXFS_NODE_LIST must name two nodes (got '$NODES')"; exit 2; }
PARK_MS=${PARK_MS:-25000}
NFILES=${NFILES:-64}
. "$(dirname "$0")/lib/runlock.sh"
vmhold_take "post_seal_release $LABEL" "$A" "$B" || { echo "ABORT: could not hold the VMs $A $B"; exit 2; }
( setsid tools/vm_pool.sh release --after $$ "$A" "$B" </dev/null >/dev/null 2>&1 & )
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_postseal_$LABEL
mkdir -p "$OUT"
t0=$(date +%s); el() { echo $(( $(date +%s) - t0 )); }
SV=$(modinfo -F srcversion mxfs.ko 2>/dev/null)
echo "=== post_seal_release label=$LABEL arm=$ARM config=$CONFIG A=$A B=$B park_ms=$PARK_MS nfiles=$NFILES sv=$SV out=$OUT $(date -u +%FT%TZ) ==="
# No outer timeout: run.sh grades prep_cluster against its own budget.
MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" ${MXFS_GROUP:+--group "$MXFS_GROUP"} prep_cluster < /dev/null > "$OUT/prep.log" 2>&1; prc=$?
echo "  MEASURED prep: rc=$prc $(grep -a 'prep_cluster OK' "$OUT/prep.log" | tail -1 | cut -c1-160)"
[ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=prep rc=$prc evidence=$OUT"; exit 2; }
. "$(dirname "$0")/lib/rig.sh"
fails=0
MARK="PSR-$LABEL-$$"
KF=/root/postseal.$LABEL.kmsg
UF=/root/postseal.$LABEL.umount
D=$MNT/.postseal_$LABEL

# ── 0. the build, the switches and each node's device
declare -A DEV
for n in $A $B; do
    value_now_into info "$n" 20 "$OUT/info_$n.txt" '^INFO ' "the build, switches and device on $n" \
        "echo INFO sv=\$(cat /sys/module/mxfs/srcversion) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) skip=\$(cat $P/relmark_skip_sealed 2>/dev/null) park=\$(cat $P/dbg_post_seal_park_ms 2>/dev/null) dev=\$(awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts) end"
    echo "  $info ($n)"
    [[ "$info" == *"sv=$SV "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=build ($n srcversion is not the tree's $SV) evidence=$OUT"; exit 2; }
    [[ "$info" == *" m=1 skip=1 park=0 dev=/"* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: not mounted, the build lacks relmark_skip_sealed or dbg_post_seal_park_ms, or a default changed) evidence=$OUT"; exit 2; }
    DEV[$n]=$(echo "$info" | grep -ao 'dev=[^ ]*' | cut -d= -f2)
done
restore() {
    for n in $A $B; do
        rs 15 "$n" "echo 0 > $P/dbg_post_seal_park_ms; echo 1 > $P/relmark_skip_sealed; kill \$(cat $KF.pid 2>/dev/null) 2>/dev/null; rm -f $KF $KF.pid $UF" > /dev/null 2>&1
    done
}
trap restore EXIT
for n in $A $B; do rs 15 "$n" "for p in /root/postseal.*.kmsg.pid; do [ -f \"\$p\" ] && kill \$(cat \"\$p\") 2>/dev/null; done; rm -f /root/postseal.*.kmsg /root/postseal.*.kmsg.pid /root/postseal.*.umount" > /dev/null 2>&1; done
for n in $A $B; do kmsg_follow_start "$n" "$MARK" "$KF"; done
win() { window_into "$1" "$2" 25 "$MARK" "$KF"; }
WIN_SEQ=0
waitf() {   # <var> <node> <bound s> <pattern>: seconds until <pattern> is in <node>'s follower file, or "timeout"
    local wv=$1 wh=$2 wb=$3 wp=$4 wi=0 wc wfile
    while [ "$wi" -lt "$wb" ]; do
        wc=$(rs 20 "$wh" "sed -n \"/$MARK/,\\\$p\" $KF | grep -ac -- '$wp'" | tr -dc '0-9')
        if [ "${wc:-0}" -ge 1 ] 2>/dev/null; then printf -v "$wv" '%s' "$wi"; return 0; fi
        sleep 1; wi=$((wi + 1))
    done
    WIN_SEQ=$((WIN_SEQ + 1)); wfile=$OUT/wait_${wv}_${WIN_SEQ}_$wh.txt
    win "$wfile" "$wh"
    if grep -qa -- "$wp" "$wfile"; then printf -v "$wv" '%s' "$wb"; else printf -v "$wv" '%s' timeout; fi
}

# ── 1. A's files: inodes, clusters and extents in A's own AGs, held EX by A
measure "$A" 60 "$OUT/a_write.txt" '^WROTE [0-9]+$' "A's files on $A" "mkdir -p $D && python3 - <<'EOF'
import os
d='$D'
n=0
for f in range($NFILES):
    fd=os.open(os.path.join(d,'f%d'%f), os.O_CREAT|os.O_WRONLY|os.O_TRUNC, 0o644)
    os.write(fd, b'\\x5a'*262144)
    os.fsync(fd); os.close(fd)
    n+=1
dfd=os.open(d, os.O_RDONLY); os.fsync(dfd); os.close(dfd)
print('WROTE %d'%n)
EOF"
ck "A wrote all $NFILES files" "$(grep -ao '^WROTE [0-9]*' "$OUT/a_write.txt" | cut -d' ' -f2)" "$NFILES"
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=write evidence=$OUT"; exit 2; }

# ── 2. A's switches: the arm's relmark_skip_sealed and the one-shot park
SKIP=$([ "$ARM" = fix ] && echo 1 || echo 0)
value_now_into armed "$A" 15 "$OUT/arm_A.txt" '^ARMED ' "the switches on $A" \
    "echo $SKIP > $P/relmark_skip_sealed && echo $PARK_MS > $P/dbg_post_seal_park_ms && echo ARMED skip=\$(cat $P/relmark_skip_sealed) park=\$(cat $P/dbg_post_seal_park_ms)"
ck "A's switches are the arm's ($ARM)" "$armed" "ARMED skip=$SKIP park=$PARK_MS"
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=arm evidence=$OUT"; exit 2; }

# ── 3. A unmounts in the background; it parks right after its seal
rs 15 "$A" "rm -f $UF; setsid nohup sh -c 's=\$(date +%s%N); umount $MNT; rc=\$?; echo A_UMOUNT_RC=\$rc ms=\$(( (\$(date +%s%N) - s) / 1000000 )) m=\$(grep -c \" $MNT mxfs \" /proc/mounts) > $UF' >/dev/null 2>&1 < /dev/null & echo started" | grep -q started \
    || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=a-umount-start evidence=$OUT"; exit 2; }
echo "  INFO A's unmount started at +$(el)s"
waitf tpark "$A" 60 "P-DBG-POST-SEAL-PARK slot="
[ "$tpark" != timeout ] || { win "$OUT/kmsg_${A}_nopark.txt" "$A"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=park (A logged no P-DBG-POST-SEAL-PARK within 60 s of its unmount) evidence=$OUT"; exit 2; }
echo "  INFO A parked after its seal ${tpark} s into its unmount (at +$(el)s)"

# ── 4. inside A's park: B removes A's directory, then unmounts
measure "$B" $(( PARK_MS / 1000 + 40 )) "$OUT/b_rm.txt" '^B_RM_RC=' "B's removal of A's files" \
    "s=\$(date +%s%N); rm -rf $D; rc=\$?; echo B_RM_RC=\$rc ms=\$(( (\$(date +%s%N) - s) / 1000000 )) left=\$(ls -A $D 2>/dev/null | wc -l)"
echo "  MEASURED $(grep -a '^B_RM_RC=' "$OUT/b_rm.txt" | tail -1) (at +$(el)s)"
measure "$B" 60 "$OUT/b_umount.txt" '^B_UMOUNT_RC=' "B's unmount" \
    "s=\$(date +%s%N); timeout 45 umount $MNT; rc=\$?; echo B_UMOUNT_RC=\$rc ms=\$(( (\$(date +%s%N) - s) / 1000000 )) m=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
echo "  MEASURED $(grep -a '^B_UMOUNT_RC=' "$OUT/b_umount.txt" | tail -1) (at +$(el)s)"

# ── 5. A's unmount completes after its park
w=0; ares=""
while [ "$w" -lt $(( PARK_MS / 1000 + 60 )) ]; do
    ares=$(rs 15 "$A" "cat $UF 2>/dev/null" | grep -a '^A_UMOUNT_RC=' | tail -1)
    [ -n "$ares" ] && break
    sleep 2; w=$((w + 2))
done
[ -n "$ares" ] || { win "$OUT/kmsg_${A}_noumount.txt" "$A"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=a-umount (A's unmount did not return within $(( PARK_MS / 1000 + 60 )) s of the park) evidence=$OUT"; exit 2; }
value_now_into aum "$A" 15 "$OUT/a_umount.txt" '^A_UMOUNT_RC=' "A's unmount record" "cat $UF"
echo "  MEASURED $aum (at +$(el)s)"

# ── 6. A's kernel log from its seal on
win "$OUT/kmsg_$A.txt" "$A"
win "$OUT/kmsg_$B.txt" "$B"
FA=$OUT/kmsg_$A.txt
sealed=$(cnt "$FA" 'P-SB-SEALED slot=')
pl=$(grep -an 'P-DBG-POST-SEAL-PARK slot=' "$FA" | head -1 | cut -d: -f1)
pe=$(grep -an 'P-DBG-POST-SEAL-PARK-END slot=' "$FA" | head -1 | cut -d: -f1)
[ "${sealed:-0}" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=probes (A logged no P-SB-SEALED: the debug probes are off, so no line this lap grades can be read) evidence=$OUT"; exit 2; }
[ -n "$pl" ] && [ -n "$pe" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=park (the park's start or end line is missing from A's log) evidence=$OUT"; exit 2; }
sed -n "${pl},${pe}p" "$FA" > "$OUT/kmsg_${A}_in_park.txt"
sed -n "${pl},\$p" "$FA" > "$OUT/kmsg_${A}_after_seal.txt"
IP=$OUT/kmsg_${A}_in_park.txt; AS=$OUT/kmsg_${A}_after_seal.txt
grep -a 'P-DBG-POST-SEAL-PARK\|P-SB-SEAL-TRANS\|P-RELMARK-SKIP-SEALED\|P-SB-LATE-DIRTY-COVER\|P-SB-SEAL-OK\|P-SB-SEAL-DIRTY-DEPARTURE\|P277-SLOT-RETAINED' "$AS" | sed 's/.*\(mxfs\|MXFS\)[^:]*: */    A: /' | cut -c1-230 | head -16
mark_trans=$(cnt "$IP" 'P-SB-SEAL-TRANS .*caller=mxfs_relmark_publish')
skips=$(cnt "$IP" 'P-RELMARK-SKIP-SEALED ')
trans_all=$(cnt "$AS" 'P-SB-SEAL-TRANS ')
late=$(cnt "$AS" 'P-SB-LATE-DIRTY-COVER ')
sealok=$(cnt "$AS" 'P-SB-SEAL-OK ')
echo "  MEASURED A after its seal: marker_transactions_in_park=$mark_trans skips_in_park=$skips post_seal_transactions=$trans_all late_dirty_cover=$late seal_ok=$sealok"

# ── 7. the platter, cold: both nodes unmounted
um_b=$(grep -ao 'm=[0-9]*' "$OUT/b_umount.txt" | tail -1 | cut -d= -f2)
um_a=$(echo "$aum" | grep -ao 'm=[0-9]*' | cut -d= -f2)
if [ "$um_a" = 0 ] && [ "$um_b" = 0 ]; then
    measure "$B" 200 "$OUT/chk_cold.txt" '^chk_rc=' "the cold chk_mxfs -n on $B" \
        "timeout 170 /src/mxfs/tools/chk_mxfs -n ${DEV[$B]} > /tmp/chk_cold_$LABEL.txt 2>&1; echo chk_rc=\$?; grep -a 'Journals\|ERROR' /tmp/chk_cold_$LABEL.txt | head -12; tail -3 /tmp/chk_cold_$LABEL.txt"
    chk_rc=$(grep -ao '^chk_rc=[0-9]*' "$OUT/chk_cold.txt" | cut -d= -f2)
    unrep=$(cnt "$OUT/chk_cold.txt" 'NOT REPLAYED')
    echo "  MEASURED cold chk_mxfs -n rc=${chk_rc:-none} slices_not_replayed_lines=$unrep"
else
    chk_rc=unmounted-not; unrep=unmeasured
    echo "  MEASURED no cold check: A mounted=$um_a B mounted=$um_b"
fi

# ── 8. the arm's verdict
if [ "$ARM" = ctl ]; then
    if [ "$mark_trans" -lt 1 ]; then
        echo "  UNEXPOSED: no release on A published a marker during its park (P-SB-SEAL-TRANS caller=mxfs_relmark_publish 0)"
        echo "RESULT: VACUOUS label=$LABEL arm=$ARM fails=$fails wall=$(el)s evidence=$OUT"
        exit 2
    fi
    echo "  EXPOSED: $mark_trans marker transaction(s) on A after its seal, inside its park"
    ckge "(control) A's sealed quiesce refused the clean departure (P-SB-LATE-DIRTY-COVER)" "$late" 1
    ck "(control) no P-SB-SEAL-OK on A" "$sealok" "0"
    ckge "(control) the cold check found a journal slice NOT REPLAYED" "${unrep/unmeasured/}" 1
else
    if [ "$skips" -lt 1 ]; then
        echo "  UNEXPOSED: no release on A was served during its park (P-RELMARK-SKIP-SEALED 0)"
        echo "RESULT: VACUOUS label=$LABEL arm=$ARM fails=$fails wall=$(el)s evidence=$OUT"
        exit 2
    fi
    echo "  EXPOSED: $skips release(s) on A served after its seal, inside its park"
    ck "no transaction on A after its seal (ZERO P-SB-SEAL-TRANS)" "$trans_all" "0"
    ck "A's departure was not refused (ZERO P-SB-LATE-DIRTY-COVER)" "$late" "0"
    ckge "A's sealed quiesce wrote nothing (P-SB-SEAL-OK)" "$sealok" 1
    ck "A's unmount returned 0 and left nothing mounted" "$(echo "$aum" | grep -ao 'A_UMOUNT_RC=[0-9]*') m=$um_a" "A_UMOUNT_RC=0 m=0"
    ck "B's removal of A's files returned 0 and left none" "$(grep -ao 'B_RM_RC=[0-9]*' "$OUT/b_rm.txt" | tail -1) $(grep -ao 'left=[0-9]*' "$OUT/b_rm.txt" | tail -1)" "B_RM_RC=0 left=0"
    ck "B's unmount returned 0 and left nothing mounted" "$(grep -ao 'B_UMOUNT_RC=[0-9]*' "$OUT/b_umount.txt" | tail -1) m=$um_b" "B_UMOUNT_RC=0 m=0"
    ck "the cold chk_mxfs -n is clean (rc=0)" "${chk_rc:-none}" "0"
    ck "the cold check found no slice unreplayed" "$unrep" "0"
    if [ "$fails" = 0 ]; then
        measure "$A" 90 "$OUT/a_remount.txt" '^A_REMOUNT_RC=' "A's lone remount" \
            "s=\$(date +%s%N); timeout 60 mount -t mxfs ${DEV[$A]} $MNT; rc=\$?; echo A_REMOUNT_RC=\$rc ms=\$(( (\$(date +%s%N) - s) / 1000000 )) m=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
        echo "  MEASURED $(grep -a '^A_REMOUNT_RC=' "$OUT/a_remount.txt" | tail -1)"
        ck "A mounted again alone" "$(grep -ao 'A_REMOUNT_RC=[0-9]*' "$OUT/a_remount.txt" | tail -1) $(grep -ao 'm=[0-9]*' "$OUT/a_remount.txt" | tail -1)" "A_REMOUNT_RC=0 m=1"
        measure "$A" 60 "$OUT/a_reumount.txt" '^A_REUMOUNT_RC=' "A's unmount after the remount" \
            "timeout 45 umount $MNT; echo A_REUMOUNT_RC=\$? m=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
        ck "A unmounted cleanly after the remount" "$(grep -ao 'A_REUMOUNT_RC=[0-9]* m=[0-9]*' "$OUT/a_reumount.txt" | tail -1)" "A_REUMOUNT_RC=0 m=0"
    fi
fi
for n in $A $B; do
    bug=$(cnt "$OUT/kmsg_$n.txt" '\bBUG: \|Oops\|WARNING: \|Shutting down filesystem')
    ck "$n: no BUG/Oops/WARNING/shutdown" "$bug" "0"
done
echo "=== post_seal_release $LABEL arm=$ARM: fails=$fails wall=$(el)s out=$OUT -- the LUN must be re-prepared before any other test ==="
echo "RESULT: $([ "$fails" = 0 ] && echo PASS || echo FAIL) label=$LABEL arm=$ARM expect=$([ "$ARM" = ctl ] && echo dirty || echo clean) fails=$fails wall=$(el)s evidence=$OUT"
[ "$fails" = 0 ]
