#!/bin/bash
# tests/slife_enodev_lap.sh <label>
#
# D-SLIFE-RECORD-IO-ENODEV-TAKEN-AS-LEGACY-SKIPS-THE-READY-GATE: a slice lifecycle record whose read fails with -ENODEV
# (what the block layer answers for I/O to an offline device) must not be taken for a volume without the lifecycle
# region.  One pool node, MXFS_CONFIG (default 1/disk/caw/direct): prep, unmount, a fresh format (every slice
# INIT_REQUIRED), then the module loaded with dbg_slife_enodev_n=1 (TEST ONLY: the next lifecycle read or claim fails
# -ENODEV in place of the operation) and slife_enodev_strict=$STRICT, and a mount:
#   STRICT=0 (control): P-SLIFE-IO-ENODEV ... strict=0, then P-SLIFE-LEGACY -- the claim-time zero skipped on a volume
#            that carries the region (the defect).  RESULT: PASS reproduced when both lines are in the mount's window.
#   STRICT=1 (fix): P-SLIFE-IO-ENODEV ... strict=1 and P-SLIFE-REFUSED ... rc=-5, the mount refused, no P-SLIFE-LEGACY;
#            then the module reloaded without the injector and mounted: P-SLIFE ... before=INIT_REQUIRED after=READY, no
#            refusal; unmount rc 0 and a cold chk_mxfs -n rc 0.  RESULT: PASS clean.
# RESULT: FAIL otherwise; ABORT for an instrument failure.
# Bound (derived): power-up 102 s (+ host lock, recorded) + prep 300 + format 120 + 2 mounts x 180 + chk 130 + captures
#   60 = 1072 s; line bound 1100 s.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
STRICT=${STRICT:?STRICT (1 the fix, 0 the control, plain = no module argument and no injector)}
case "$STRICT" in 0|1|plain) ;; *) echo "RESULT: ABORT label=$LABEL stage=args STRICT must be 0, 1 or plain"; exit 2 ;; esac
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
A=${MXFS_NODE_LIST%%,*}
[ -n "$A" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes no pool node"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-1/disk/caw/direct}
case "$MXFS_CONFIG" in */disk/*) TRANSPORT=caw ;; *) TRANSPORT=tcp ;; esac
MNT=/mnt/shared
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_slifeenodev_s${STRICT}_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
KO=/src/$TREE/mxfs.ko; KO_MD5=$(md5sum mxfs.ko | awk '{print $1}')
if [ -n "${MXFS_KO:-}" ] && [ -r "$MXFS_KO" ]; then KO=$MXFS_KO; KO_MD5=$(md5sum "$MXFS_KO" | awk '{print $1}'); fi
echo "=== slife_enodev_lap label=$LABEL mode=${MODE:-claim} strict=$STRICT config=$MXFS_CONFIG A=$A ko_md5=$KO_MD5 $(date -u +%FT%TZ) ==="

# ---- MODE=foreign_read: the injection lands on a FOREIGN recovery's record read (xfs/xfs_log.c, the lifecycle state
# read before the snapshot and xlog_recover; op=read), not on the own-mount claim.  Two pool nodes, MXFS_CONFIG
# (default 2/disk/caw/direct): prep, both mounted; on A slife_enodev_strict=$STRICT and dbg_slife_enodev_n=1 set at run
# time (sysfs, no reload); B writes a 40-file witness, synced, and is destroyed; A recovers B's slice.
#   STRICT=0 (control): P-SLIFE-IO-ENODEV ... op=read strict=0 and no P-SLIFE-FOREIGN-UNREADABLE: the read was taken
#            for 'no lifecycle region' and the replay ran ungated (the defect).  RESULT: PASS reproduced mode=foreign_read.
#   STRICT=1 (fix): P-SLIFE-IO-ENODEV ... op=read strict=1, then P-SLIFE-FOREIGN-UNREADABLE ... rc=-5 once (no replay
#            on that attempt), no quarantine or terminal verdict published, and the retry with the injector spent
#            replays: A lists all 40 witness files with their content; B powered up and mounted again; both unmounted;
#            cold chk_mxfs -n 0.  RESULT: PASS clean mode=foreign_read.
# Bound (derived): power-ups 2 x 102 s (+ host lock, recorded) + prep 300 + witness 60 + recovery wait 180 (the reap
#   retry is 30 s, MXFS_REAP_RETRY_MS) + B's mount 180 + unmounts 2 x 110 + chk 130 + captures 80 = 1354 s; bound 1400.
if [ "${MODE:-claim}" = foreign_read ]; then
    case "$STRICT" in 0|1) ;; *) abort args "mode=foreign_read needs STRICT 0 or 1" ;; esac
    [ "$MXFS_CONFIG" = 1/disk/caw/direct ] && MXFS_CONFIG=2/disk/caw/direct
    export MXFS_CONFIG
    case "$MXFS_CONFIG" in */disk/*) TRANSPORT=caw ;; *) TRANSPORT=tcp ;; esac
    B=${MXFS_NODE_LIST#*,}; B=${B%%,*}
    [ -n "$B" ] && [ "$B" != "$A" ] || abort nodes "mode=foreign_read needs two pool nodes (got [$MXFS_NODE_LIST])"
    lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" "$B" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A $B"
    ensure_src_or_abort "$A" "$B"
    MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
    DEV=$(rs 15 "$A" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
    BDEV=$(rs 15 "$B" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
    [ -n "$DEV" ] && [ -n "$BDEV" ] || abort device "no mxfs mount on $A or $B after the prep"
    MK="SEN-foreign-$LABEL-$$"
    measure "$A" 20 "$OUT/arm.txt" '^ARMED ' "the injector arm on $A" "echo '$MK' > /dev/kmsg; echo $STRICT > /sys/module/mxfs/parameters/slife_enodev_strict && echo 1 > /sys/module/mxfs/parameters/dbg_slife_enodev_n && echo ARMED strict=\$(cat /sys/module/mxfs/parameters/slife_enodev_strict) inj=\$(cat /sys/module/mxfs/parameters/dbg_slife_enodev_n)"
    ck "A armed strict=$STRICT" "$(field "$OUT/arm.txt" strict)" "$STRICT"
    ck "A armed one injection" "$(field "$OUT/arm.txt" inj)" 1
    rsx 60 "$B" "mkdir -p $MNT/w_b && cd $MNT/w_b && for i in \$(seq 1 40); do echo wb\$i > f\$i; done; sync -f $MNT/w_b; echo WB_DONE" > "$OUT/witness_b.txt" 2>&1
    capture_require "$OUT/witness_b.txt" '^WB_DONE' "the witness on $B"
    timeout 20 virsh -c qemu:///system destroy "$B" > "$OUT/destroy_b.txt" 2>&1
    [ "$(timeout 15 virsh -c qemu:///system domstate "$B" 2>/dev/null | head -1)" = "shut off" ] || abort destroy "$B did not shut off"
    echo "STAGE $B destroyed with its witness synced (+$(el)s)"
    rsx 200 "$A" "n=0; for t in \$(seq 1 90); do n=\$(timeout 30 ls $MNT/w_b 2>/dev/null | wc -l); [ \"\$n\" = 40 ] && break; sleep 2; done; echo PEER_N=\$n PEER_F40=\$(timeout 30 cat $MNT/w_b/f40 2>/dev/null) INJ_LEFT=\$(cat /sys/module/mxfs/parameters/dbg_slife_enodev_n) SEEN=\$(cat /sys/module/mxfs/parameters/slife_enodev_seen_n)" > "$OUT/peer.txt" 2>&1
    capture_require "$OUT/peer.txt" '^PEER_N=' "the recovery read on $A"
    window_into "$OUT/win_peer.txt" "$A" 40 "$MK"
    W="$OUT/win_peer.txt"
    io=$(grep -acE "P-SLIFE-IO-ENODEV .*op=read strict=$STRICT" "$W"); unread=$(grep -acE 'P-SLIFE-FOREIGN-UNREADABLE .*rc=-5' "$W")
    pub=$(grep -acE 'P240-QUAR|P241-RECOV-TERMINAL|quarantined by|P227-FR-TORN|Shutting down|BUG:|Oops' "$W")
    pn=$(field "$OUT/peer.txt" PEER_N); pf=$(field "$OUT/peer.txt" PEER_F40)
    echo "STAGE foreign recovery on $A: io_enodev_read=$io unreadable=$unread published=$pub peer_n=$pn peer_f40=$pf $(grep -a '^PEER_N' "$OUT/peer.txt" | grep -o 'INJ_LEFT=[0-9]* SEEN=[0-9]*') | $(grep -aE 'P-SLIFE' "$W" | sed 's/.*MXFS: //;s/.*mxfs: //' | cut -c1-110 | tr '\n' '|')"
    if [ "$STRICT" = 0 ]; then
        summary="mode=foreign_read strict=0 io_enodev_read=$io unreadable=$unread peer_n=$pn"
        if [ "$io" -ge 1 ] && [ "$unread" = 0 ]; then echo "RESULT: PASS reproduced $summary label=$LABEL evidence=$OUT"; exit 0; fi
        echo "RESULT: FAIL not reproduced $summary label=$LABEL evidence=$OUT"; exit 1
    fi
    ck "fix: the injected -ENODEV on the foreign read was named an I/O error" "$io" 1
    ck "fix: that recovery attempt was refused as unreadable (no replay)" "$unread" 1
    ck "fix: nothing published (no quarantine / terminal / torn verdict, no shutdown)" "$pub" 0
    ck "fix: the retry replayed: A lists all 40 witness files" "$pn" 40
    ck "fix: the last witness file has its content" "$pf" wb40
    lap_wait_bounded 102 $((102 + 240)) "$OUT/power_b.waits" scripts/lab_power.sh up "$B" < /dev/null > "$OUT/power_b.log" 2>&1 || abort power-b "power-up of $B"
    ensure_src_or_abort "$B"
    MKB="SEN-bmount-$LABEL-$$"
    rsx 200 "$B" "echo '$MKB' > /dev/kmsg; MXFS_DEV='$BDEV' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_RETIRE_CONTRACT='' timeout 180 bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1; echo PREP_RC=\$?" > "$OUT/mount_b.txt"
    capture_require "$OUT/mount_b.txt" '^NODE_PREP_(OK|FAIL)' "the remount on $B"
    ck "fix: $B mounted again" "$(grep -ac '^NODE_PREP_OK' "$OUT/mount_b.txt")" 1
    for n in "$B" "$A"; do
        value_now_into urc "$n" 110 "$OUT/umount_$n.txt" '^UMOUNT_RC=[0-9]+$' "the unmount on $n" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
        ck "fix: $n unmounted" "${urc#UMOUNT_RC=}" 0
    done
    rsx 130 "$A" "timeout 120 /src/$TREE/tools/chk_mxfs -n $DEV > /tmp/sen_chk.txt 2>&1; echo CHK_RC=\$?; tail -3 /tmp/sen_chk.txt; rm -f /tmp/sen_chk.txt" > "$OUT/chk.txt" 2>&1
    capture_require "$OUT/chk.txt" '^CHK_RC=' "the cold chk_mxfs on $A"
    ck "fix: cold chk_mxfs -n" "$(field "$OUT/chk.txt" CHK_RC)" 0
    echo "RESULT: $( [ $fails = 0 ] && echo 'PASS clean' || echo FAIL ) mode=foreign_read strict=1 io_enodev_read=$io unreadable=$unread published=$pub peer_n=$pn chk_rc=$(field "$OUT/chk.txt" CHK_RC) fails=$fails wall=$(el)s label=$LABEL evidence=$OUT"
    [ $fails = 0 ]; exit $?
fi

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A"
ensure_src_or_abort "$A"
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
DEV=$(rs 15 "$A" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
[ -n "$DEV" ] || abort device "$A has no mxfs mount after the prep"
value_now_into urc "$A" 110 "$OUT/umount0.txt" '^UMOUNT_RC=[0-9]+$' "the unmount on $A" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
[ "${urc#UMOUNT_RC=}" = 0 ] || abort umount "the first unmount on $A failed"
rsx 150 "$A" "MXFS_DEV=$DEV MXFS_LOG_SLICES=32 MXFS_TOOLS_DIR=/src/$TREE/tools MXFS_REPO=/src/$TREE bash /src/$TREE/tests/setup/prep_fs.sh 2>&1 | tail -3" > "$OUT/format.txt" 2>&1
capture_require "$OUT/format.txt" '^(FS_PREP_OK|FS_PREP_FAIL)' "the fresh format on $A"
grep -qa '^FS_PREP_OK' "$OUT/format.txt" || abort format "the fresh format on $A failed"

mount_try() {  # <tag> <modargs>: load + mount, the window kept
    local mk="SEN-$1-$LABEL-$$"
    rsx 200 "$A" "echo '$mk' > /dev/kmsg; MXFS_DEV='$DEV' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_RETIRE_CONTRACT='' MXFS_EXTRA_MODARGS='$2' timeout 180 bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1; echo PREP_RC=\$?" > "$OUT/mount_$1.txt"
    # (a refused mount is the fix arm's expected outcome: prep_node.sh exits 1 then, and rsx's status contract would
    # read that as a failed capture -- lapq_sen1 F1/F2 ABORTed so; the PREP_RC line carries it instead)
    capture_require "$OUT/mount_$1.txt" '^NODE_PREP_(OK|FAIL)' "the mount ($1) on $A"
    window_into "$OUT/win_$1.txt" "$A" 40 "$mk"
    echo "STAGE mount $1: $(grep -a '^NODE_PREP_' "$OUT/mount_$1.txt" | head -1 | cut -c1-140) | $(grep -aE 'P-SLIFE' "$OUT/win_$1.txt" | sed 's/.*mxfs: //;s/.*MXFS: //' | cut -c1-110 | tr '\n' '|')"
}
chk_into() {  # <var>: a cold chk to a real verdict (rc 8 is chk's 'not a verdict': mount/unmount once, check again)
    local r
    rsx 130 "$A" "timeout 120 /src/$TREE/tools/chk_mxfs -n $DEV > /tmp/sen_chk.txt 2>&1; echo CHK_RC=\$?; tail -3 /tmp/sen_chk.txt; rm -f /tmp/sen_chk.txt" > "$OUT/chk.txt" 2>&1
    capture_require "$OUT/chk.txt" '^CHK_RC=' "the cold chk_mxfs on $A"
    r=$(field "$OUT/chk.txt" CHK_RC)
    if [ "$r" = 8 ]; then
        mount_try chkpass "slife_enodev_strict=1"
        value_now_into urc "$A" 110 "$OUT/umount_chk.txt" '^UMOUNT_RC=[0-9]+$' "the unmount on $A" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
        rsx 130 "$A" "timeout 120 /src/$TREE/tools/chk_mxfs -n $DEV > /tmp/sen_chk.txt 2>&1; echo CHK_RC=\$?; tail -3 /tmp/sen_chk.txt; rm -f /tmp/sen_chk.txt" > "$OUT/chk.txt" 2>&1
        capture_require "$OUT/chk.txt" '^CHK_RC=' "the second cold chk_mxfs on $A"
        r=$(field "$OUT/chk.txt" CHK_RC)
    fi
    printf -v "$1" '%s' "$r"
}
if [ "$STRICT" = plain ]; then
    # the default must not refuse a healthy volume: no module argument, no injector
    mount_try plain ""
    ck "plain: mounted" "$(grep -ac '^NODE_PREP_OK' "$OUT/mount_plain.txt")" 1
    ck "plain: the claim took the slice INIT_REQUIRED -> READY" "$(grep -acE 'P-SLIFE slot=[0-9]+ slice=[0-9]+ before=INIT_REQUIRED after=READY' "$OUT/win_plain.txt")" 1
    ck "plain: no P-SLIFE-IO-ENODEV / refusal / legacy / uuid / corruption line" "$(grep -acE 'P-SLIFE-IO-ENODEV|P-SLIFE-REFUSED|P-SLIFE-LEGACY|mismatched uuid|[Cc]orruption|Shutting down|BUG:|Oops' "$OUT/win_plain.txt")" 0
    rsx 20 "$A" "echo STRICT_RB=\$(cat /sys/module/mxfs/parameters/slife_enodev_strict) INJ_RB=\$(cat /sys/module/mxfs/parameters/dbg_slife_enodev_n)" > "$OUT/rb.txt" 2>&1
    ck "plain: slife_enodev_strict reads 1 by default" "$(field "$OUT/rb.txt" STRICT_RB)" 1
    ck "plain: no injector armed" "$(field "$OUT/rb.txt" INJ_RB)" 0
    value_now_into urc "$A" 110 "$OUT/umount_plain.txt" '^UMOUNT_RC=[0-9]+$' "the unmount on $A" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
    ck "plain: unmounted" "${urc#UMOUNT_RC=}" 0
    chk_into crc
    ck "plain: cold chk_mxfs -n" "$crc" 0
    echo "RESULT: $( [ $fails = 0 ] && echo 'PASS plain' || echo FAIL ) label=$LABEL strict=plain chk_rc=$crc fails=$fails wall=$(el)s evidence=$OUT"
    [ $fails = 0 ]; exit $?
fi
mount_try inj "slife_enodev_strict=$STRICT dbg_slife_enodev_n=1"
W="$OUT/win_inj.txt"
io=$(grep -ac "P-SLIFE-IO-ENODEV .*strict=$STRICT" "$W"); legacy=$(grep -ac 'P-SLIFE-LEGACY' "$W"); refused=$(grep -acE 'P-SLIFE-REFUSED .*rc=-5' "$W")
okm=$(grep -ac '^NODE_PREP_OK' "$OUT/mount_inj.txt")
echo "STAGE injected mount: io_enodev=$io legacy=$legacy refused_eio=$refused mounted=$okm"
if [ "$STRICT" = 0 ]; then
    summary="strict=0 io_enodev=$io legacy=$legacy refused=$refused mounted=$okm evidence=$OUT"
    if [ "$io" -ge 1 ] && [ "$legacy" -ge 1 ]; then echo "RESULT: PASS reproduced label=$LABEL $summary"; exit 0; fi
    echo "RESULT: FAIL not reproduced label=$LABEL $summary"; exit 1
fi
ck "strict=1: the injected -ENODEV was named an I/O error" "$io" 1
ck "strict=1: the mount refused with -EIO" "$refused" 1
ck "strict=1: never taken for a legacy volume" "$legacy" 0
ck "strict=1: the injected mount did not mount" "$okm" 0
rs 30 "$A" "grep -q ' $MNT ' /proc/mounts && timeout 30 umount $MNT; true" > /dev/null
mount_try clean "slife_enodev_strict=1"
ck "clean mount: mounted" "$(grep -ac '^NODE_PREP_OK' "$OUT/mount_clean.txt")" 1
ck "clean mount: the claim took the slice INIT_REQUIRED -> READY" "$(grep -acE 'P-SLIFE slot=[0-9]+ slice=[0-9]+ before=INIT_REQUIRED after=READY' "$OUT/win_clean.txt")" 1
ck "clean mount: no refusal / legacy / uuid / corruption line" "$(grep -acE 'P-SLIFE-REFUSED|P-SLIFE-LEGACY|mismatched uuid|[Cc]orruption|Shutting down|BUG:|Oops' "$OUT/win_clean.txt")" 0
value_now_into urc "$A" 110 "$OUT/umount1.txt" '^UMOUNT_RC=[0-9]+$' "the unmount on $A" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
ck "unmounted" "${urc#UMOUNT_RC=}" 0
chk_into crc
ck "cold chk_mxfs -n" "$crc" 0
echo "RESULT: $( [ $fails = 0 ] && echo 'PASS clean' || echo FAIL ) label=$LABEL strict=1 io_enodev=$io refused=$refused legacy=$legacy fails=$fails wall=$(el)s evidence=$OUT"
[ $fails = 0 ]
