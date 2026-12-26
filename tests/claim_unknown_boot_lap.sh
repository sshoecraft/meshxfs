#!/bin/bash
# tests/claim_unknown_boot_lap.sh <label> -- D-DISKLOCK-CLAIM-LOST-ANSWER-TAKEN-AS-OWN-STAMP-RECLAIM, stage 2: the
# bootstrap adoption's claim answered as lost.
#
# WHY.  claim_unknown_resolve (dlm/disklock.c hb_claim_outcome) reads a heartbeat slot back when a claim's COMPARE AND
# WRITE answers an outcome unknown, instead of taking the answer as "did not land".  lapq_clu1 verified it at the
# mount-time claim (mxfs_disklock_claim_slot).  The same change went into mxfs_disklock_claim_victim_slot, the claim by
# which the first node back from a whole-cluster outage adopts a certified victim's slot as its own log (the slot's
# slice then replayed in full as that node's own), and no lap reached it: every clu1 prep printed 'P-BOOT-SCAN-VERDICT
# victims=0 ... ordinary path'.  Before the change that claim read any non-zero answer as 'the claim CAW did not land;
# nothing adopted' (P-BOOT-ADOPT-CAS), whatever the slot then held.
#
# THE LAP, on MXFS_NODE_LIST's two nodes A and B (a '#@pool 2' queue), MXFS_CONFIG 2/disk/caw/direct: the whole-cluster
# bootstrap is a CAW path (v5_bootstrap_run is reached only from the CAW arm of mxfs_v5_dlm_init; see
# tests/bootstrap_takeover_2n.sh, whose outage and restart steps this lap takes).
#   1. prep (run.sh prep_cluster, both nodes mounted on the tree build); each node writes and fsyncs NFILES files of its
#      own (sha256 kept), so both slices are dirty
#   2. both VMs destroyed (a whole-cluster outage), started again, the tree's module copied to each (md5 checked)
#   3. B loads the module with the rig's arguments and stays unmounted; A loads it with the rig's arguments plus
#      'dbg_claim_answer_lost=1 claim_unknown_resolve=$RESOLVE' and mounts alone (bound MOUNT_BOUND): its bootstrap
#      claims the term, fences and certifies both victims and adopts one victim slot by a claim whose COMPARE AND WRITE
#      lands and is reported lost (TEST ONLY: P-DBG-CLAIM-ANSWER-LOST bootstrap-adopt)
#   4. A's kernel log from the lap's mark: the claim's lines and what the mount did
#   5. if A mounted: both nodes' files read back on A; B joins (bound JOIN_BOUND) and reads them too; both unmount; then
#      chk_mxfs -n on A
# ARMS: RESOLVE=1 (the fix) or RESOLVE=0 (the control).
# RESULT:
#   PASS (fix)        EXPOSED (P-DBG-CLAIM-ANSWER-LOST bootstrap-adopt, then 'P-CLAIM-UNKNOWN bootstrap-adopt ...
#                     resolve=1' with 'landed'), P-BOOT-ADOPTED, no P-BOOT-ADOPT-CAS, A mounted, every file of both
#                     nodes intact on A and on B, B joined, both unmounted rc 0, chk_mxfs -n rc 0, no fault line
#   PASS control=DEMONSTRATED (control)  EXPOSED with resolve=0 and 'landed' (the slot holds this claim's record) AND
#                     P-BOOT-ADOPT-CAS ('did not land; nothing adopted'): the misreading this record names, at this site.
#                     What the mount then did (mounted or not, the slot it took, its replay lines) is printed and the
#                     volume checks run when it mounted; they grade nothing here
#   VACUOUS (exit 3)  no P-DBG-CLAIM-ANSWER-LOST at the bootstrap-adopt site (no adoption claim ran, or the injection
#                     was spent elsewhere first)
#   FAIL (exit 1)     a fix lap that is not PASS, or a control lap whose claim did not read 'landed'
#   ABORT (exit 2)    a precondition or a capture failed
# Bound (derived; steps from tests/bootstrap_takeover_2n.sh's measured derivation): prep 300 + payload 40 + destroy 15 +
#   boot both 150 + module copy 60 + insmods 2 x 20 + A's bootstrap mount MOUNT_BOUND 300 (two dead-window scans of ~65 s,
#   two slices recovered: tests/bootstrap_full_restart.sh's 32-node mount took 203-206 s) + captures 60 + read-back on A
#   40 + B's join JOIN_BOUND 300 + read-back on B 40 + two unmounts 2 x 30 + chk_mxfs 60 = 1465 s; queue line 1500 s.
# Usage: RESOLVE=1|0 tests/claim_unknown_boot_lap.sh <label>
# Exit 0 PASS, 1 FAIL, 2 ABORT, 3 VACUOUS.
set -u
LABEL=${1:?label}
RESOLVE=${RESOLVE:?RESOLVE=1 (the fix) or 0 (the control)}
case "$RESOLVE" in 0|1) ;; *) echo "RESULT: ABORT label=$LABEL stage=args RESOLVE must be 0 or 1"; exit 2 ;; esac
cd "$(dirname "$0")/.." || exit 2
[ -n "${MXFS_NODE_LIST:-}" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes no MXFS_NODE_LIST: run it from a '#@pool 2' lap queue"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-2/disk/caw/direct}
if [ "$(python3 tools/configuration.py get "$MXFS_CONFIG" transport)" != caw ]; then
    echo "RESULT: ABORT label=$LABEL stage=args $MXFS_CONFIG is not a CAW configuration: the bootstrap adoption runs only on CAW"
    exit 2
fi
A=${MXFS_NODE_LIST%%,*}
B=${MXFS_NODE_LIST##*,}
[ "$A" != "$B" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes two pool nodes needed, got $MXFS_NODE_LIST"; exit 2; }
MNT=/mnt/shared
KO=/root/mxfs.ko.cub
NFILES=${NFILES:-32}
MOUNT_BOUND=${MOUNT_BOUND:-300}
JOIN_BOUND=${JOIN_BOUND:-300}
CHK=/src/mxfs/tools/chk_mxfs
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_claimunkboot_$LABEL
mkdir -p "$OUT"
fails=0
. "$(dirname "$0")/lib/rig.sh"
VIRSH="timeout 30 virsh -c qemu:///system"
MODARGS=${MXFS_MODARGS:-$(mxfs_rig_modargs)}
INJ="dbg_claim_answer_lost=1 claim_unknown_resolve=$RESOLVE"
s0=$(date +%s)
el() { echo $(( $(date +%s) - s0 )); }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL resolve=$RESOLVE stage=$1 evidence=$OUT"; exit 2; }
FAULTS='hutting down filesystem\|Corruption of in-memory\|BUG:\|Oops\|blocked for more than\|Structure needs cleaning'
echo "=== claim_unknown_boot_lap label=$LABEL resolve=$RESOLVE A=$A B=$B config=$MXFS_CONFIG modargs=[$MODARGS] $(date -u +%FT%TZ) ==="
waitboot() {
    local n w=0
    for n in "$@"; do
        until [ "$(timeout 15 tools/mxfs_sshpass.sh "$n" 'test -e /run/nologin && echo booting || echo ready' 2>/dev/null | grep -a 'booting\|ready' | tail -1)" = ready ] || [ $w -ge 40 ]; do
            w=$((w + 1)); sleep 5
        done
    done
    echo "STAGE boot-wait $* polls=$w at +$(el)s"
}
deploy_ko() {  # <node>: the tree's module copied to the node, its md5 checked against the tree's
    local n=$1 got
    value_now_into got "$n" 150 "$OUT/${n}_md5.txt" '^[0-9a-f]{32}$' "the module copy on $n" \
        "for try in 1 2 3 4 5 6; do mountpoint -q /src && break; mkdir -p /src; timeout 12 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp 2>/dev/null; sleep 4; done; cp /src/mxfs/mxfs.ko $KO && md5sum $KO | cut -c1-32"
    [ "$got" = "$MD5" ] || abort deploy "the module on $n ($got) is not the tree's ($MD5)"
}

# ---- 0. the build and the prep
if [ "$(strings -a mxfs.ko | grep -c 'P-DBG-CLAIM-ANSWER-LOST')" = 0 ] || [ "$(strings -a mxfs.ko | grep -c 'bootstrap-adopt')" = 0 ]; then
    abort build "mxfs.ko has no dbg_claim_answer_lost or no bootstrap-adopt claim outcome (not a build with the fix)"
fi
SV=$(modinfo mxfs.ko | sed -n 's/^srcversion: *//p')
MD5=$(md5sum mxfs.ko | cut -c1-32)
waitboot "$A" "$B"
MXFS_FORCE_PREP=1 timeout 300 ./run.sh "$MXFS_CONFIG" prep_cluster > "$OUT/prep.log" 2>&1
prc=$?
echo "STAGE prep rc=$prc wall=$(el)s  $(grep -am1 'prep_cluster OK\|FAIL' "$OUT/prep.log" | cut -c1-140)"
[ $prc = 0 ] || abort prep "prep_cluster failed (rc $prc)"
for n in "$A" "$B"; do
    value_now_into sv "$n" 30 "$OUT/${n}_srcversion.txt" '^[0-9A-F]{16,}$' "the loaded module's srcversion on $n" "cat /sys/module/mxfs/srcversion"
    [ "$sv" = "$SV" ] || abort prep "the prep loaded $sv on $n, not the tree's $SV"
done
mxfs_dev_resolve "$A"; MXFS_DEV=$MXFS_DEV_RESOLVED; export MXFS_DEV

# ---- 1. both slices dirty, then the whole cluster dies
for n in "$A" "$B"; do
    measure "$n" 60 "$OUT/${n}_files.txt" '^FILES_END$' "$n's fsynced files" \
        "d=$MNT/cub_${LABEL}_$n; mkdir -p \$d && for i in \$(seq $NFILES); do printf 'cub %s %s file %s\n' $LABEL $n \$i > \$d/f\$i; done; sync -f $MNT; cd \$d && sha256sum f* | sort; echo FILES_END"
    grep -av '^FILES_END' "$OUT/${n}_files.txt" > "$OUT/${n}_files_sha.txt"
    [ "$(grep -ac '^[0-9a-f]\{64\}  f' "$OUT/${n}_files_sha.txt")" = "$NFILES" ] || abort payload "$n did not fsync $NFILES files"
done
$VIRSH destroy "$A" > /dev/null 2>&1
$VIRSH destroy "$B" > /dev/null 2>&1
echo "STAGE whole-cluster outage: both nodes destroyed at +$(el)s"
sleep 5
$VIRSH start "$A" > /dev/null 2>&1
$VIRSH start "$B" > /dev/null 2>&1
waitboot "$A" "$B"
deploy_ko "$A"
deploy_ko "$B"
measure "$B" 60 "$OUT/B_insmod.txt" '^INSMOD_RC=' "the module load on $B" \
    "lsmod | grep -q '^mxfs ' || insmod $KO dyndbg=+p $MODARGS; echo INSMOD_RC=\$?; mountpoint -q $MNT && echo MOUNTED || echo NOT_MOUNTED"
[ "$(grep -ac '^NOT_MOUNTED' "$OUT/B_insmod.txt")" = 1 ] || abort observer "$B is not loaded-and-unmounted after the outage"

# ---- 2. A alone mounts: the bootstrap, its adoption claim answered as lost
MARK="CUB-MARK-$LABEL-$$"
rsx 60 "$A" "echo $MARK > /dev/kmsg; lsmod | grep -q '^mxfs ' || insmod $KO dyndbg=+p $MODARGS $INJ; echo INSMOD_RC=\$?; echo SW resolve=\$(cat /sys/module/mxfs/parameters/claim_unknown_resolve) inject=\$(cat /sys/module/mxfs/parameters/dbg_claim_answer_lost); nohup bash -c 's=\$(date +%s%N); timeout $MOUNT_BOUND mount -t mxfs $MXFS_DEV $MNT > /run/cub_mount.log 2>&1; echo MOUNT_RC=\$? ms=\$(( (\$(date +%s%N) - s) / 1000000 )) >> /run/cub_mount.log' > /dev/null 2>&1 < /dev/null & echo LAUNCHED" > "$OUT/A_mount_launch.txt"
capture_require "$OUT/A_mount_launch.txt" '^LAUNCHED$' "A's bootstrap mount launch"
grep -a '^SW ' "$OUT/A_mount_launch.txt" | sed 's/^/  /'
[ "$(grep -aoE 'resolve=[0-9]+' "$OUT/A_mount_launch.txt" | head -1)" = "resolve=$RESOLVE" ] || abort switch "claim_unknown_resolve on $A is not $RESOLVE: $(grep -a '^SW ' "$OUT/A_mount_launch.txt")"
t=$SECONDS; mrc=""
while [ $((SECONDS - t)) -lt $((MOUNT_BOUND + 30)) ]; do
    mrc=$(rs 15 "$A" "grep -a '^MOUNT_RC=' /run/cub_mount.log" | grep -a '^MOUNT_RC=' | tail -1)
    [ -n "$mrc" ] && break
    sleep 3
done
[ -n "$mrc" ] || abort mount "A's mount did not return inside $((MOUNT_BOUND + 30)) s"
echo "STAGE A's bootstrap mount returned at +$(el)s: $mrc"
rs 15 "$A" "cat /run/cub_mount.log" > "$OUT/A_mount.txt"
window_into "$OUT/A_window.txt" "$A" 30 "$MARK"
inj=$(cnt "$OUT/A_window.txt" 'P-DBG-CLAIM-ANSWER-LOST bootstrap-adopt')
inj_other=$(grep -a 'P-DBG-CLAIM-ANSWER-LOST' "$OUT/A_window.txt" | grep -avc 'bootstrap-adopt')
unk=$(grep -a 'P-CLAIM-UNKNOWN bootstrap-adopt' "$OUT/A_window.txt" | head -1)
landed=$(printf '%s' "$unk" | grep -ac 'landed')
unkres=$(printf '%s' "$unk" | grep -aoE 'resolve=[0-9]+' | head -1)
adopted=$(cnt "$OUT/A_window.txt" 'P-BOOT-ADOPTED slot')
adoptcas=$(cnt "$OUT/A_window.txt" 'P-BOOT-ADOPT-CAS')
amounted=$(rs 15 "$A" "grep -c ' $MNT mxfs ' /proc/mounts" | tr -dc '0-9')
afaults=$(cnt "$OUT/A_window.txt" "$FAULTS")
echo "  A: injected_at_adopt=$inj injected_elsewhere=$inj_other adopted=$adopted adopt_cas=$adoptcas mounted=${amounted:-?} faults=$afaults"
echo "  A: $(printf '%s' "$unk" | sed 's/.*mxfs: //' | cut -c1-220)"
grep -a 'P-BOOT-\|claimed heartbeat slot\|P311-\|foreign replay of\|P163-RECOVERY-COMPLETE\|DLM init failed\|MXFS mount ABORTED\|adopted log slice' "$OUT/A_window.txt" | sed 's/.*mxfs[^:]*: /    /' | cut -c1-200 | head -24
[ "$afaults" = 0 ] || { echo "  FAULT lines on A:"; grep -a -- "$FAULTS" "$OUT/A_window.txt" | head -3 | cut -c1-200; }

if [ "$inj" = 0 ]; then
    echo "RESULT: VACUOUS label=$LABEL resolve=$RESOLVE no P-DBG-CLAIM-ANSWER-LOST at the bootstrap-adopt claim (injected elsewhere: $inj_other; adopted=$adopted adopt_cas=$adoptcas $mrc) evidence=$OUT"
    exit 3
fi

# ---- 3. what A's mount left: both nodes' files on A, B's join, the volume check
readback() {  # <node> <tag>: both nodes' files on <node>, compared with what they fsynced before the outage
    local n=$1 tag=$2 m bad=0
    for m in "$A" "$B"; do
        measure "$n" 40 "$OUT/rb_${tag}_$m.txt" '^RB_END$' "$m's files read on $n" "cd $MNT/cub_${LABEL}_$m 2>/dev/null && sha256sum f* | sort; echo RB_END"
        grep -av '^RB_END' "$OUT/rb_${tag}_$m.txt" > "$OUT/rb_${tag}_${m}_sha.txt"
        cmp -s "$OUT/${m}_files_sha.txt" "$OUT/rb_${tag}_${m}_sha.txt" || bad=$((bad + 1))
    done
    echo "$bad"
}
rb_a=n/a; rb_b=n/a; joined=n/a; urc_a=n/a; urc_b=n/a; crc=n/a
if [ "${amounted:-0}" = 1 ]; then
    rb_a=$(readback "$A" A)
    rsx $((JOIN_BOUND + 30)) "$B" "echo $MARK-JOIN > /dev/kmsg; s=\$(date +%s%N); timeout $JOIN_BOUND mount -t mxfs $MXFS_DEV $MNT 2>&1 | tail -2; echo JOIN_RC=\${PIPESTATUS[0]} ms=\$(( (\$(date +%s%N) - s) / 1000000 ))" > "$OUT/B_join.txt"
    capture_require "$OUT/B_join.txt" '^JOIN_RC=' "B's join"
    joined=$(grep -aoE '^JOIN_RC=[0-9]+' "$OUT/B_join.txt" | cut -d= -f2)
    echo "  B join: $(grep -a '^JOIN_RC=' "$OUT/B_join.txt")"
    [ "$joined" = 0 ] && rb_b=$(readback "$B" B)
    for n in "$B" "$A"; do
        rsx 40 "$n" "mountpoint -q $MNT || { echo UMOUNT_RC=notmounted; exit 0; }; timeout 30 umount $MNT; echo UMOUNT_RC=\$?" > "$OUT/umount_$n.txt"
    done
    urc_a=$(grep -aoE 'UMOUNT_RC=[a-z0-9]+' "$OUT/umount_$A.txt" | cut -d= -f2)
    urc_b=$(grep -aoE 'UMOUNT_RC=[a-z0-9]+' "$OUT/umount_$B.txt" | cut -d= -f2)
    measure "$A" 70 "$OUT/chk.txt" '^CHK_RC=' "chk_mxfs -n on $A" "timeout 60 $CHK -n $MXFS_DEV > /tmp/cub_chk.txt 2>&1; echo CHK_RC=\$?; cat /tmp/cub_chk.txt"
    crc=$(grep -aoE '^CHK_RC=[0-9]+' "$OUT/chk.txt" | cut -d= -f2)
fi
echo "STAGE after the mount: a_mounted=${amounted:-?} readback_bad_on_A=$rb_a join_rc=$joined readback_bad_on_B=$rb_b umount_A=$urc_a umount_B=$urc_b chk_rc=$crc"

if [ "$RESOLVE" = 1 ]; then
    ck "fix: the adoption claim's outcome read back as landed (resolve=1)" "$landed:$unkres" "1:resolve=1"
    ck "fix: the victim slot adopted (P-BOOT-ADOPTED)" "$adopted" 1
    ck "fix: no 'did not land; nothing adopted' (P-BOOT-ADOPT-CAS)" "$adoptcas" 0
    ck "fix: A mounted" "${amounted:-0}" 1
    ck "fix: both nodes' files intact on A" "$rb_a" 0
    ck "fix: B joined" "$joined" 0
    ck "fix: both nodes' files intact on B" "$rb_b" 0
    ck "fix: A unmounted" "$urc_a" 0
    ck "fix: B unmounted" "$urc_b" 0
    ck "fix: chk_mxfs -n" "$crc" 0
    ck "fix: no fault line on A" "$afaults" 0
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL arm=fix resolve=1 exposed=1 adopted=$adopted adopt_cas=$adoptcas mounted=${amounted:-0} readback_bad=$rb_a/$rb_b join_rc=$joined chk_rc=$crc fails=$fails wall=$(el)s evidence=$OUT"
    [ $fails = 0 ]; exit $?
fi
ck "control: the adoption claim's slot held this claim's record (landed, resolve=0)" "$landed:$unkres" "1:resolve=0"
if [ $fails = 0 ] && [ "$adoptcas" -ge 1 ]; then
    echo "RESULT: PASS label=$LABEL arm=control control=DEMONSTRATED resolve=0 exposed=1 adopt_cas=$adoptcas adopted=$adopted mounted=${amounted:-0} readback_bad=$rb_a/$rb_b join_rc=$joined chk_rc=$crc (the claim landed and was taken as not landed: nothing adopted; what the mount did then is above) wall=$(el)s evidence=$OUT"
    exit 0
fi
echo "RESULT: FAIL label=$LABEL arm=control resolve=0 exposed=1 landed=$landed adopt_cas=$adoptcas adopted=$adopted mounted=${amounted:-0} fails=$fails (the control did not show the misreading: the record says what it did instead) wall=$(el)s evidence=$OUT"
exit 1
