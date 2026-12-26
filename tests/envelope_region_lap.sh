#!/bin/bash
# tests/envelope_region_lap.sh <label>
#
# D-ENVELOPE-SUPER-UNCHECKED-CAN-ZERO-SLIFE-OFFSET-AND-SKIP-THE-READY-GATE's directed lap.  One pool node, MXFS_CONFIG
# (default 1/disk/caw/direct): prep, unmount, a fresh format, then by MODE:
#   clear-slife | zero-slife-offset | break-crc
#       tests/envelope_edit.py damages the envelope super that way (TEST ONLY: the flag cleared with the CRC rewritten;
#       slife_offset 0 with the CRC rewritten; the flag cleared with the old CRC left), then the module is loaded with
#       envelope_region_strict=$STRICT and the volume mounted.
#       STRICT=0 (control): it mounts as a volume without the lifecycle region (P-SLIFE-LEGACY), the claim-time zero
#                skipped -- the defect.  RESULT: PASS reproduced.
#       STRICT=1 (fix): the mount is refused with 'P-ENVELOPE-REFUSED reason=<no-slife|slife-offset|crc>' and no
#                P-SLIFE-LEGACY.  RESULT: PASS clean.
#   plain   the fresh volume mounted with no module argument: the claim takes the slice INIT_REQUIRED -> READY, no
#           P-ENVELOPE-REFUSED / P-SLIFE-LEGACY, envelope_region_strict reads 1, unmount 0, cold chk_mxfs -n 0.
#   resize  the same on a volume formatted with its data area capped (-d 10G) and grown to the device's end by
#           tools/resize_mxfs (which rewrites the envelope super and its CRC).
# RESULT lines carry mode= and strict=.  RESULT: FAIL otherwise; ABORT for an instrument failure.
# Bound (derived, as tests/slife_enodev_lap.sh's): power-up 102 s (+ host lock, recorded) + prep 300 + format 120 +
#   resize 60 + mount 180 + chk 2 x 130 + captures 60 = 1082 s; line bound 1100 s.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
MODE=${MODE:?MODE (clear-slife, zero-slife-offset, break-crc, plain, resize)}
STRICT=${STRICT:-default}
case "$MODE" in
    clear-slife) WANT=no-slife ;; zero-slife-offset) WANT=slife-offset ;; break-crc) WANT=crc ;;
    plain|resize) WANT=""; case "$STRICT" in 0|1) ;; *) STRICT=default ;; esac ;;
    *) echo "RESULT: ABORT label=$LABEL stage=args unknown MODE $MODE"; exit 2 ;;
esac
[ -z "$WANT" ] || case "$STRICT" in 0|1) ;; *) echo "RESULT: ABORT label=$LABEL stage=args mode=$MODE needs STRICT 0 or 1"; exit 2 ;; esac
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
A=${MXFS_NODE_LIST%%,*}
[ -n "$A" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes no pool node"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-1/disk/caw/direct}
case "$MXFS_CONFIG" in */disk/*) TRANSPORT=caw ;; *) TRANSPORT=tcp ;; esac
MNT=/mnt/shared
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_envregion_${MODE}_s${STRICT}_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL mode=$MODE stage=$1 evidence=$OUT"; exit 2; }
KO=/src/$TREE/mxfs.ko; KO_MD5=$(md5sum mxfs.ko | awk '{print $1}')
if [ -n "${MXFS_KO:-}" ] && [ -r "$MXFS_KO" ]; then KO=$MXFS_KO; KO_MD5=$(md5sum "$MXFS_KO" | awk '{print $1}'); fi
echo "=== envelope_region_lap label=$LABEL mode=$MODE strict=$STRICT config=$MXFS_CONFIG A=$A ko_md5=$KO_MD5 $(date -u +%FT%TZ) ==="

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A"
ensure_src_or_abort "$A"
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
DEV=$(rs 15 "$A" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
[ -n "$DEV" ] || abort device "$A has no mxfs mount after the prep"
value_now_into urc "$A" 110 "$OUT/umount0.txt" '^UMOUNT_RC=[0-9]+$' "the unmount on $A" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
[ "${urc#UMOUNT_RC=}" = 0 ] || abort umount "the first unmount on $A failed"
# resize: resize_mxfs grows a volume only when its DEVICE has grown (lapq_env1 lap 11: a data area capped with -d on
# an unchanged LUN gave it nothing to do, RESIZE_RC=1).  So the volume is made on a device-mapper linear map over the
# first half of the LUN, the map is reloaded to the whole LUN, and resize_mxfs grows the volume into it -- on the lab
# VM only, every dmsetup bounded by its own timeout.
LUN=$DEV
if [ "$MODE" = resize ]; then
    measure "$A" 60 "$OUT/dm_create.txt" '^DM_CREATE_RC=' "the half-size map on $A" \
        "sz=\$(blockdev --getsz $LUN); timeout 30 dmsetup create mxfsgrow --table \"0 \$((sz / 2)) linear $LUN 0\"; echo DM_CREATE_RC=\$? sectors=\$((sz / 2)) of=\$sz"
    [ "$(field "$OUT/dm_create.txt" DM_CREATE_RC)" = 0 ] || abort dm "dmsetup create on $A failed: $(tail -1 "$OUT/dm_create.txt")"
    DEV=/dev/mapper/mxfsgrow
fi
rsx 150 "$A" "MXFS_DEV=$DEV MXFS_LOG_SLICES=32 MXFS_TOOLS_DIR=/src/$TREE/tools MXFS_REPO=/src/$TREE bash /src/$TREE/tests/setup/prep_fs.sh 2>&1 | tail -3" > "$OUT/format.txt" 2>&1
capture_require "$OUT/format.txt" '^(FS_PREP_OK|FS_PREP_FAIL)' "the fresh format on $A"
grep -qa '^FS_PREP_OK' "$OUT/format.txt" || abort format "the fresh format on $A failed"
if [ "$MODE" = resize ]; then
    measure "$A" 80 "$OUT/dm_grow.txt" '^DM_GROW_RC=' "the map's growth on $A" \
        "sz=\$(blockdev --getsz $LUN); timeout 30 dmsetup reload mxfsgrow --table \"0 \$sz linear $LUN 0\" && timeout 30 dmsetup resume mxfsgrow; echo DM_GROW_RC=\$? now=\$(blockdev --getsz $DEV) of=\$sz"
    [ "$(field "$OUT/dm_grow.txt" DM_GROW_RC)" = 0 ] || abort dm "dmsetup reload/resume on $A failed: $(tail -1 "$OUT/dm_grow.txt")"
    # the XFS data blocks before and after, from the tool's own dry run: a grow that did not happen leaves this lap
    # nothing to measure (lapq_env1 lap 11: RESIZE_RC=1 on a device that had not grown), an ABORT, never a grade
    db_now() { rs 40 "$A" "timeout 30 /src/$TREE/tools/resize_mxfs -n -v $DEV 2>&1" | sed -n 's/.*dblocks=\([0-9]*\) agcount=.*/\1/p' | head -1; }
    DB0=$(db_now)
    rsx 90 "$A" "timeout 80 /src/$TREE/tools/resize_mxfs -v $DEV 2>&1 | tail -6; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/resize.txt" 2>&1
    capture_require "$OUT/resize.txt" '^RESIZE_RC=' "the resize on $A"
    DB1=$(db_now)
    echo "STAGE resize rc=$(field "$OUT/resize.txt" RESIZE_RC) dblocks ${DB0:-?} -> ${DB1:-?}"
    [ -n "$DB0" ] && [ -n "$DB1" ] && [ "$DB1" -gt "$DB0" ] ||
        abort grow "the volume did not grow (dblocks ${DB0:-?} -> ${DB1:-?}, resize rc $(field "$OUT/resize.txt" RESIZE_RC): $(tail -2 "$OUT/resize.txt" | tr '\n' ' '))"
    ck "resize_mxfs grew the volume into the grown device" "$(field "$OUT/resize.txt" RESIZE_RC)" 0
fi
if [ -n "$WANT" ]; then
    rsx 30 "$A" "python3 /src/$TREE/tests/envelope_edit.py $MODE $DEV" > "$OUT/edit.txt" 2>&1
    capture_require "$OUT/edit.txt" '^ENVEDIT ' "the envelope edit on $A"
    grep -qa "^ENVEDIT $MODE ok" "$OUT/edit.txt" || abort edit "the envelope edit did not apply: $(tail -1 "$OUT/edit.txt")"
    echo "STAGE $(grep -a '^ENVEDIT' "$OUT/edit.txt" | cut -c1-300)"
fi
rsx 30 "$A" "python3 /src/$TREE/tests/envelope_edit.py show $DEV" > "$OUT/show.txt" 2>&1

MK="ENV-$MODE-$LABEL-$$"
# plain/resize run at the default unless STRICT is given (a control run of the same volume shape)
MODARGS=""; [ "$STRICT" != default ] && MODARGS="envelope_region_strict=$STRICT"
rsx 200 "$A" "echo '$MK' > /dev/kmsg; MXFS_DEV='$DEV' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_RETIRE_CONTRACT='' MXFS_EXTRA_MODARGS='$MODARGS' timeout 180 bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1; echo PREP_RC=\$?" > "$OUT/mount.txt"
capture_require "$OUT/mount.txt" '^NODE_PREP_(OK|FAIL)' "the mount on $A"
window_into "$OUT/win.txt" "$A" 40 "$MK"
W="$OUT/win.txt"
mounted=$(grep -ac '^NODE_PREP_OK' "$OUT/mount.txt")
legacy=$(grep -ac 'P-SLIFE-LEGACY' "$W")
refused=$(grep -acE "P-ENVELOPE-REFUSED reason=${WANT:-NONE}( |$)" "$W")
anyref=$(grep -ac 'P-ENVELOPE-REFUSED' "$W")
claim=$(grep -acE 'P-SLIFE slot=[0-9]+ slice=[0-9]+ before=INIT_REQUIRED after=READY' "$W")
echo "STAGE mount: mounted=$mounted legacy=$legacy refused_${WANT:-none}=$refused any_refused=$anyref claim_ready=$claim | $(grep -aE 'P-ENVELOPE|P-SLIFE' "$W" | sed 's/.*MXFS: //;s/.*mxfs: //' | cut -c1-120 | tr '\n' '|')"
summary="mode=$MODE strict=$STRICT mounted=$mounted legacy=$legacy refused=$refused claim_ready=$claim"

if [ -n "$WANT" ] && [ "$STRICT" = 0 ]; then
    if [ "$mounted" = 1 ] && [ "$legacy" -ge 1 ]; then echo "RESULT: PASS reproduced $summary label=$LABEL evidence=$OUT"; exit 0; fi
    echo "RESULT: FAIL not reproduced $summary label=$LABEL evidence=$OUT"; exit 1
fi
if [ -n "$WANT" ]; then
    ck "strict=1: refused with reason=$WANT" "$refused" 1
    ck "strict=1: not mounted" "$mounted" 0
    ck "strict=1: never taken for a legacy volume" "$legacy" 0
    echo "RESULT: $( [ $fails = 0 ] && echo 'PASS clean' || echo FAIL ) $summary fails=$fails label=$LABEL evidence=$OUT"
    [ $fails = 0 ]; exit $?
fi
ck "$MODE: mounted" "$mounted" 1
ck "$MODE: the claim took the slice INIT_REQUIRED -> READY" "$claim" 1
ck "$MODE: no envelope refusal / legacy / uuid / corruption line" "$(grep -acE 'P-ENVELOPE-REFUSED|P-SLIFE-LEGACY|P-SLIFE-REFUSED|mismatched uuid|[Cc]orruption|Shutting down|BUG:|Oops' "$W")" 0
rsx 20 "$A" "echo STRICT_RB=\$(cat /sys/module/mxfs/parameters/envelope_region_strict)" > "$OUT/rb.txt" 2>&1
ck "$MODE: envelope_region_strict reads ${STRICT/default/1 (the default)}" "$(field "$OUT/rb.txt" STRICT_RB)" "${STRICT/default/1}"
value_now_into urc "$A" 110 "$OUT/umount1.txt" '^UMOUNT_RC=[0-9]+$' "the unmount on $A" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
ck "$MODE: unmounted" "${urc#UMOUNT_RC=}" 0
rsx 130 "$A" "timeout 120 /src/$TREE/tools/chk_mxfs -n $DEV > /tmp/env_chk.txt 2>&1; echo CHK_RC=\$?; tail -3 /tmp/env_chk.txt; rm -f /tmp/env_chk.txt" > "$OUT/chk.txt" 2>&1
capture_require "$OUT/chk.txt" '^CHK_RC=' "the cold chk_mxfs on $A"
ck "$MODE: cold chk_mxfs -n" "$(field "$OUT/chk.txt" CHK_RC)" 0
[ "$MODE" = resize ] && rs 40 "$A" "timeout 30 dmsetup remove mxfsgrow; echo DM_REMOVE_RC=\$?" > "$OUT/dm_remove.txt"
echo "RESULT: $( [ $fails = 0 ] && echo "PASS $MODE" || echo FAIL ) $summary chk_rc=$(field "$OUT/chk.txt" CHK_RC) fails=$fails wall=$(el)s label=$LABEL evidence=$OUT"
[ $fails = 0 ]
