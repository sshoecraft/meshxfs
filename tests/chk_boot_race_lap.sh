#!/bin/bash
# tests/chk_boot_race_lap.sh <label>
#
# D-CHK-MXFS-REPAIR-AND-MXFS-ADMIN-WRITE-WITHOUT-THE-OFFLINE-RUN-EXCLUSION's boot case: fsck.mxfs (chk_mxfs -a) runs on
# every node of a cluster at once at boot, on a volume that needs a repair.  With the offline run claim
# (tools/mxfs_offline.h) one node marks the primary superblock by COMPARE AND WRITE and repairs; every other node's
# claim is refused as contention and it prints 'nothing repaired here' and exits 0.  The control (CHK_EXCL=0:
# chk_mxfs as before) lets every node write the superblock.
#
# STEPS: power up the pool's nodes (MXFS_NODE_LIST, N >= 2); prep (format, module); unmount all; the primary
# superblock's sb_fdblocks set off by 1000 with its CRC refreshed (tools/xfs_block_patch.py, a counter chk -a
# repairs); every node runs chk_mxfs -a at once, each held 5 s before its first write (CHK_MXFS_TEST_HOLD=prewrite)
# so all of them are inside the window together; then: how many repaired, how many left it, the mark clear, a cold
# chk_mxfs -n clean, every node mounts and unmounts, no fault line in any node's kernel log from the lap's mark.
# RESULT: PASS | FAIL <checks> | ABORT (an instrument failed).  Control: PASS = more than one node wrote (exposed).
# Env: MXFS_CONFIG (default 4/disk/caw/direct), MXFS_NODE_LIST/MXFS_POOL_NODES, CHK_EXCL (default 1), CONTROL=1,
#   DEFECT=sb|agf, STAGGER=0|1|2, CLAIM_GEN (default 1; 0 = the run generation's control: a release leaves it as it
#   found it -- with DEFECT=agf STAGGER=2 the held nodes' COMPARE AND WRITE then passes over the first node's whole
#   repair, the ABA the generation closes).
# Bound (derived): power-up 102 s (+ the host power lock 240 s) + prep 300 + N unmounts 90 each in parallel + the
#   patch 30 + chk -a in parallel (a 10 GiB volume's check measured ~2 s, held 5 s; 120 s each) + chk -n 130 +
#   N mounts 180 each in turn + N unmounts 90 + captures 120 = 1392 s at N=4; line bound 1500 s.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
IFS=, read -r -a ALL <<<"$MXFS_NODE_LIST"
[ "${#ALL[@]}" -ge 2 ] || { echo "RESULT: ABORT label=$LABEL stage=nodes MXFS_NODE_LIST names ${#ALL[@]} nodes, the lap needs 2 or more"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-4/disk/caw/direct}
case "$MXFS_CONFIG" in */disk/*) TRANSPORT=caw ;; *) TRANSPORT=tcp ;; esac
CX=${CHK_EXCL:-1}
MNT=/mnt/shared
# chk_mxfs as the lap runs it (a frozen copy for a proof; a node-visible path)
CHK_BIN=${CHK_BIN:-/src/$TREE/tools/chk_mxfs}
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_chkboot_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
KO=/src/$TREE/mxfs.ko; KO_MD5=$(md5sum mxfs.ko | awk '{print $1}')
if [ -n "${MXFS_KO:-}" ] && [ -r "$MXFS_KO" ]; then KO=$MXFS_KO; KO_MD5=$(md5sum "$MXFS_KO" | awk '{print $1}'); fi
FAULTRX='shutting down filesystem|Shutting down filesystem|BUG:|Oops|WARNING:|[Cc]orruption|Metadata CRC error|I/O error|Structure needs cleaning|P-ENVELOPE-REFUSED'
MARK="CHB-$LABEL-$$"
echo "=== chk_boot_race_lap label=$LABEL nodes=${ALL[*]} config=$MXFS_CONFIG chk_excl=$CX chk=$CHK_BIN($(md5sum "$CHK_BIN" | cut -c1-12)) ko_md5=$KO_MD5 $(date -u +%FT%TZ) ==="

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "${ALL[@]}" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of ${ALL[*]}"
for n in "${ALL[@]}"; do ensure_src_or_abort "$n"; done
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
declare -A LUN
for n in "${ALL[@]}"; do
    LUN[$n]=$(rs 15 "$n" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
    [ -n "${LUN[$n]}" ] || abort device "$n has no mxfs mount after the prep"
done
umount_all() {  # <tag>
    local n
    for n in "${ALL[@]}"; do
        ( rsx 110 "$n" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?" > "$OUT/umount_$1_$n.txt" 2>&1 ) &
    done
    wait
    for n in "${ALL[@]}"; do
        [ "$(field "$OUT/umount_$1_$n.txt" UMOUNT_RC)" = 0 ] || abort umount "the unmount ($1) on $n: $(tail -1 "$OUT/umount_$1_$n.txt")"
    done
}
umount_all prep
for n in "${ALL[@]}"; do rs 15 "$n" "echo '$MARK' > /dev/kmsg" > /dev/null; done
A=${ALL[0]}
# the envelope's xfs_data_offset, from the resize tool's dry run (it prints it)
OFF=$(rs 40 "$A" "timeout 30 /src/$TREE/tools/resize_mxfs -n -v ${LUN[$A]} 2>&1" | sed -n 's/.*xfs_data_offset=\([0-9]*\).*/\1/p' | head -1)
[ -n "$OFF" ] || abort geom "no xfs_data_offset from the dry run on $A"
# a fresh format's lazy superblock counter is corrected by any first chk -y (the checker counts freeblks + flcount +
# btreeblks): settled here, so the race's repair touches only the defect planted below (with DEFECT=agf the first
# node's repair must leave the superblock alone, or its own counter fix changes the sector and the ABA case is gone)
rsx 130 "$A" "timeout 120 $CHK_BIN -y ${LUN[$A]} > /dev/null 2>&1; echo SETTLE_RC=\$?" > "$OUT/settle.txt" 2>&1
case $(field "$OUT/settle.txt" SETTLE_RC) in 0|1) ;; *) abort settle "the settling chk_mxfs -y on $A: $(tail -1 "$OUT/settle.txt")" ;; esac
# DEFECT=sb (default): the superblock's sb_fdblocks off by 1000 (its repair rewrites the superblock);
# DEFECT=agf: AG 1's AGF CRC moved by one, unrecomputed (its repair never touches the superblock, so only the run
# generation a release leaves tells a later claim that a run happened -- the review's ABA case)
LBSN=$(rs 15 "$A" "blockdev --getss ${LUN[$A]}" | tr -dc '0-9')
AGB=$(rs 40 "$A" "timeout 30 /src/$TREE/tools/resize_mxfs -n -v ${LUN[$A]} 2>&1" | sed -n 's/.*agblocks=\([0-9]*\).*/\1/p' | head -1)
[ -n "$LBSN" ] && [ -n "$AGB" ] || abort geom "no sector size or agblocks from $A"
case ${DEFECT:-sb} in
    sb)  rsx 60 "$A" "timeout 50 python3 /src/$TREE/tools/xfs_block_patch.py ${LUN[$A]} $OFF $LBSN 224 144 8 -1000 2>&1" > "$OUT/spoil.txt" 2>&1 ;;
    agf) rsx 60 "$A" "timeout 50 python3 /src/$TREE/tools/xfs_block_patch.py ${LUN[$A]} $(( OFF + AGB * 4096 + LBSN )) $LBSN -1 216 4 +1 2>&1" > "$OUT/spoil.txt" 2>&1 ;;
    *)   abort args "DEFECT must be sb or agf" ;;
esac
grep -qa '^PATCHED' "$OUT/spoil.txt" || abort spoil "the patch on $A failed: $(tail -1 "$OUT/spoil.txt")"
echo "STAGE spoiled (${DEFECT:-sb}): $(grep -a '^PATCHED' "$OUT/spoil.txt" | cut -c1-160)"

# every node at once, each held before its first write so all of them read before any marks; STAGGER=1: the first
# node starts alone and holds its claim 30 s (CHK_MXFS_TEST_HOLD=claimed), the others start once it holds it -- they
# read a live mark (another node's repair in progress) and must leave it to that node
if [ "${STAGGER:-0}" = 1 ]; then
    ( rsx 150 "$A" "timeout 140 env CHK_MXFS_RUN_EXCLUSION=$CX MXFS_OFF_CLAIM_GEN=${CLAIM_GEN:-1} CHK_MXFS_TEST_HOLD=claimed:30 $CHK_BIN -a ${LUN[$A]} 2>&1 | tail -6; echo CHK_RC=\${PIPESTATUS[0]}" > "$OUT/chk_$A.txt" 2>&1 ) &
    t=0
    while [ "$t" -lt 120 ]; do
        rs 15 "$A" "python3 -c 'import os,sys,mmap; fd=os.open(sys.argv[1],os.O_RDONLY|os.O_DIRECT); b=mmap.mmap(-1,4096); os.preadv(fd,[b],int(sys.argv[2])); print(b[126])' ${LUN[$A]} $OFF" | grep -q '^[1-9]' && break
        sleep 1; t=$((t + 1))
    done
    [ "$t" -lt 120 ] || { wait; abort stagger "the first node never held its mark"; }
    for n in "${ALL[@]:1}"; do
        ( rsx 120 "$n" "timeout 110 env CHK_MXFS_RUN_EXCLUSION=$CX MXFS_OFF_CLAIM_GEN=${CLAIM_GEN:-1} $CHK_BIN -a ${LUN[$n]} 2>&1 | tail -6; echo CHK_RC=\${PIPESTATUS[0]}" > "$OUT/chk_$n.txt" 2>&1 ) &
    done
elif [ "${STAGGER:-0}" = 2 ]; then
    # the ABA order: the other nodes snap first and hold before their first write (40 s) while the first node runs a
    # whole repair and releases; their claims must then miscompare on the run generation the release left
    for n in "${ALL[@]:1}"; do
        ( rsx 150 "$n" "timeout 140 env CHK_MXFS_RUN_EXCLUSION=$CX MXFS_OFF_CLAIM_GEN=${CLAIM_GEN:-1} CHK_MXFS_TEST_HOLD=prewrite:40 $CHK_BIN -a ${LUN[$n]} 2>&1 | tail -6; echo CHK_RC=\${PIPESTATUS[0]}" > "$OUT/chk_$n.txt" 2>&1 ) &
    done
    sleep 10            # every other node has read the volume and holds (each check takes ~2 s)
    rsx 120 "$A" "timeout 110 env CHK_MXFS_RUN_EXCLUSION=$CX MXFS_OFF_CLAIM_GEN=${CLAIM_GEN:-1} $CHK_BIN -a ${LUN[$A]} 2>&1 | tail -6; echo CHK_RC=\${PIPESTATUS[0]}" > "$OUT/chk_$A.txt" 2>&1
elif [ "${STAGGER:-0}" = 3 ]; then
    # THE BOOT SHAPE (D-MOUNT-ON-OFFLINE-MARK-EFSCORRUPTED-NAMES-RESIZE): the first node holds its claim CLAIM_HOLD_S
    # (default 15 s) as a repair in progress; every other node runs chk_mxfs -a the moment the mark is on the platter
    # and then, at once, its mount (tests/setup/prep_node.sh, the module reloaded as at boot) -- what fsck.mxfs and the
    # mount unit do at boot.  The first node mounts after its own run the same way.  BOOT_AUTOWAIT sets
    # CHK_MXFS_AUTO_WAIT_S on the nodes (0 = the tools control: no wait); BOOT_MODARGS goes to the reloaded module
    # (offrun_busy=0 offrun_names=0 = the kernel control).  Each node's chk output and its mount's end land in one file.
    H3=${CLAIM_HOLD_S:-15}
    BOOTENV="CHK_MXFS_RUN_EXCLUSION=$CX MXFS_OFF_CLAIM_GEN=${CLAIM_GEN:-1}${BOOT_AUTOWAIT:+ CHK_MXFS_AUTO_WAIT_S=$BOOT_AUTOWAIT}"
    bootmount() {  # <node>: the node's mount right after its check, its result in BOOTMOUNT_RC
        echo "MXFS_DEV='${LUN[$1]}' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_RETIRE_CONTRACT='' MXFS_ARM_MODARGS='${BOOT_MODARGS:-}' timeout 180 bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1 | tail -4; echo BOOTMOUNT_RC=\${PIPESTATUS[0]}"
    }
    ( rsx $((H3 + 330)) "$A" "timeout $((H3 + 110)) env $BOOTENV CHK_MXFS_TEST_HOLD=claimed:$H3 $CHK_BIN -a ${LUN[$A]} 2>&1 | tail -8; echo CHK_RC=\${PIPESTATUS[0]}; $(bootmount "$A")" > "$OUT/chk_$A.txt" 2>&1 ) &
    t=0
    while [ "$t" -lt 120 ]; do
        rs 15 "$A" "python3 -c 'import os,sys,mmap; fd=os.open(sys.argv[1],os.O_RDONLY|os.O_DIRECT); b=mmap.mmap(-1,4096); os.preadv(fd,[b],int(sys.argv[2])); print(b[126])' ${LUN[$A]} $OFF" | grep -q '^[1-9]' && break
        sleep 1; t=$((t + 1))
    done
    [ "$t" -lt 120 ] || { wait; abort stagger "the first node never held its mark"; }
    for n in "${ALL[@]:1}"; do
        ( rsx 330 "$n" "timeout 140 env $BOOTENV $CHK_BIN -a ${LUN[$n]} 2>&1 | tail -8; echo CHK_RC=\${PIPESTATUS[0]}; $(bootmount "$n")" > "$OUT/chk_$n.txt" 2>&1 ) &
    done
else
    for n in "${ALL[@]}"; do
        ( rsx 120 "$n" "timeout 110 env CHK_MXFS_RUN_EXCLUSION=$CX MXFS_OFF_CLAIM_GEN=${CLAIM_GEN:-1} CHK_MXFS_TEST_HOLD=prewrite:5 $CHK_BIN -a ${LUN[$n]} 2>&1 | tail -6; echo CHK_RC=\${PIPESTATUS[0]}" > "$OUT/chk_$n.txt" 2>&1 ) &
    done
fi
wait
nrep=0; nleft=0; nother=0; summary=""
for n in "${ALL[@]}"; do
    capture_require "$OUT/chk_$n.txt" '^CHK_RC=' "chk_mxfs -a on $n"
    rc=$(field "$OUT/chk_$n.txt" CHK_RC)
    if grep -qa 'nothing repaired here' "$OUT/chk_$n.txt" && [ "$rc" = 0 ]; then nleft=$((nleft + 1)); what=left
    elif [ "$rc" = 1 ]; then nrep=$((nrep + 1)); what=repaired
    else nother=$((nother + 1)); what="rc$rc"; fi
    summary="$summary $n:$what"
done
echo "STAGE chk -a on every node at once:$summary (repaired $nrep, left $nleft, other $nother)"
nboot=-; booted=()
if [ "${STAGGER:-0}" = 3 ]; then
    nboot=0
    for n in "${ALL[@]}"; do
        capture_require "$OUT/chk_$n.txt" '^BOOTMOUNT_RC=' "the boot mount on $n"
        if grep -qa '^NODE_PREP_OK' "$OUT/chk_$n.txt"; then nboot=$((nboot + 1)); booted+=("$n"); fi
    done
    echo "STAGE boot mounts, each right after its node's check: $nboot/${#ALL[@]} mounted (${booted[*]:-none})"
    for n in "${ALL[@]}"; do
        grep -aE 'waiting up to|mark cleared after|mark still stands|NODE_PREP_FAIL|mount:' "$OUT/chk_$n.txt" | head -4 | sed "s/^/  $n: /" | cut -c1-240
    done
    for n in "${booted[@]}"; do
        ( rsx 110 "$n" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?" > "$OUT/umount_boot_$n.txt" 2>&1 ) &
    done
    wait
    for n in "${booted[@]}"; do
        [ "$(field "$OUT/umount_boot_$n.txt" UMOUNT_RC)" = 0 ] || abort umount "the unmount after the boot mount on $n: $(tail -1 "$OUT/umount_boot_$n.txt")"
    done
fi
if [ "${CONTROL:-0}" = 1 ]; then
    ck "control: more than one node wrote the superblock" "$( [ "$nrep" -gt 1 ] && echo 1 || echo 0)" 1
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL control chk_excl=$CX repaired=$nrep left=$nleft other=$nother exposed=$( [ $fails = 0 ] && echo 1 || echo 0 ) wall=$(el)s evidence=$OUT"
    exit $( [ $fails = 0 ] && echo 0 || echo 1 )
fi
ck "exactly one node repaired" "$nrep" 1
ck "every other node left it to that one (rc 0, 'nothing repaired here')" "$nleft" $(( ${#ALL[@]} - 1 ))
rsx 30 "$A" "python3 -c 'import os,sys; fd=os.open(sys.argv[1],os.O_RDONLY|os.O_DIRECT); import mmap; b=mmap.mmap(-1,4096); os.preadv(fd,[b],int(sys.argv[2])); print(\"INPROGRESS\", b[126])' ${LUN[$A]} $OFF" > "$OUT/inprogress.txt" 2>&1
ck "the mark is clear after the runs" "$(sed -n 's/^INPROGRESS //p' "$OUT/inprogress.txt")" 0
rsx 130 "$A" "timeout 120 $CHK_BIN -n ${LUN[$A]} > /tmp/chb_chk.txt 2>&1; echo CHK_RC=\$?; grep -a 'ERROR' /tmp/chb_chk.txt | head -3; rm -f /tmp/chb_chk.txt" > "$OUT/chk_n.txt" 2>&1
ck "cold chk_mxfs -n after" "$(field "$OUT/chk_n.txt" CHK_RC)" 0
nm=0
for n in "${ALL[@]}"; do
    rsx 200 "$n" "MXFS_DEV='${LUN[$n]}' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_RETIRE_CONTRACT='' timeout 180 bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1 | tail -3; echo PREP_RC=\${PIPESTATUS[0]}" > "$OUT/mount_$n.txt" 2>&1
    grep -qa '^NODE_PREP_OK' "$OUT/mount_$n.txt" && nm=$((nm + 1))
done
ck "every node mounts after" "$nm" "${#ALL[@]}"
umount_all after
kf=0
for n in "${ALL[@]}"; do
    window_into "$OUT/kmsg_$n.txt" "$n" 40 "$MARK"
    c=$(grep -acE "$FAULTRX" "$OUT/kmsg_$n.txt"); kf=$((kf + c))
    [ "$c" = 0 ] || grep -aE "$FAULTRX" "$OUT/kmsg_$n.txt" | head -3 | sed "s/^/  $n: /" | cut -c1-240
done
ck "no fault line in any node's kernel log" "$kf" 0
# the boot shape's refused mounts, as the module logged them (P-MOUNT-OFFLINE-MARK busy=<0|1> owner=[...]):
# busy1_chk = refused EBUSY naming the first node's chk_mxfs run; busy0_old = refused as before (EFSCORRUPTED,
# 'an offline tool (resize_mxfs)')
om_busy1_chk=0; om_busy0_old=0; om_all=0
if [ "${STAGGER:-0}" = 3 ]; then
    for n in "${ALL[@]}"; do
        om_all=$((om_all + $(grep -ac 'P-MOUNT-OFFLINE-MARK busy=' "$OUT/kmsg_$n.txt")))
        om_busy1_chk=$((om_busy1_chk + $(grep -aE 'P-MOUNT-OFFLINE-MARK busy=1 owner=\[chk_mxfs \(host [^,]*, pid [0-9]+\)\]' "$OUT/kmsg_$n.txt" | grep -ac "host $A")))
        om_busy0_old=$((om_busy0_old + $(grep -ac 'P-MOUNT-OFFLINE-MARK busy=0 owner=\[an offline tool (resize_mxfs)\]' "$OUT/kmsg_$n.txt")))
        grep -a 'P-MOUNT-OFFLINE-MARK' "$OUT/kmsg_$n.txt" | head -2 | sed "s/^/  $n: /" | cut -c1-240
    done
    case ${BOOT_EXPECT:-fix} in
        fix)    ck "boot shape (fix): every node's boot mount succeeded" "$nboot" "${#ALL[@]}"
                ck "boot shape (fix): no mount met a mark" "$om_all" 0 ;;
        tools0) ck "boot shape (tools control): a boot mount was refused" "$( [ "$nboot" -lt "${#ALL[@]}" ] && echo 1 || echo 0)" 1
                ck "boot shape (tools control): every refusal EBUSY, naming the first node's chk_mxfs" "$( [ "$om_all" -ge 1 ] && [ "$om_busy1_chk" = "$om_all" ] && echo 1 || echo 0)" 1 ;;
        all0)   ck "boot shape (both controls): a boot mount was refused" "$( [ "$nboot" -lt "${#ALL[@]}" ] && echo 1 || echo 0)" 1
                ck "boot shape (both controls): every refusal as before (EFSCORRUPTED, names resize_mxfs)" "$( [ "$om_all" -ge 1 ] && [ "$om_busy0_old" = "$om_all" ] && echo 1 || echo 0)" 1 ;;
        *)      abort args "BOOT_EXPECT must be fix, tools0 or all0" ;;
    esac
fi
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL nodes=${#ALL[@]} repaired=$nrep left=$nleft other=$nother boot_mounted=$nboot/${#ALL[@]} offmark_lines=$om_all busy1_chk=$om_busy1_chk busy0_old=$om_busy0_old boot_expect=${BOOT_EXPECT:--} mounted=$nm/${#ALL[@]} chk_rc=$(field "$OUT/chk_n.txt" CHK_RC) kernel_faults=$kf fails=$fails wall=$(el)s evidence=$OUT"
[ $fails = 0 ]
