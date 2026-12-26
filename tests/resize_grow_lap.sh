#!/bin/bash
# tests/resize_grow_lap.sh <label>
#
# D-RESIZE-MXFS-LEAVES-OLD-LAST-AG-SHORT-SO-THE-GROWN-VOLUME-WONT-MOUNT's rig proof: a volume grown by RESIZE (default
# tools/resize_mxfs; the shipped binary as the control) mounts on two nodes, keeps every file it had, takes new files
# past its old end, and checks clean.  Two pool nodes A and B, MXFS_CONFIG (default 2/disk/caw/direct).
#
# SHAPE (tests/resize_offline_check.sh proves the same four on loop devices without a mount):
#   a  the old last AG short, growth past several AGs; the old volume filled to ~90% first (on the rig its last AG
#      still kept a free extent at its end, so the extension merged: the append path, and a two-level tree, come
#      from CRAFT below)
#   b  the old size an exact multiple of the AG size (mkfs -d caps the data area at whole AGs)
#   c  growth smaller than what fills the old last AG
#   d  growth that leaves a remainder below the 64-block minimum AG after whole AGs
# STEPS: power up; prep (for the LUN and the module); unmount; on both nodes a device-mapper linear map 'mxfsgrow' over
#   the first half of each node's LUN; format it on A (MXFS_MKFS_OPTS for b); mount A and B; each writes files whose
#   every 4 KiB names its file and offset (tests/fill_verify.py); [new tool only: with B still mounted, RESIZE on A
#   must refuse naming an ACTIVE slot]; unmount both; grow both maps to the shape's size; RESIZE -v on A; mount A then B;
#   every file verified on both; each node fills ~85% of the free space (past the old end); every file verified again
#   on both; unmount both; cold chk_mxfs -n; the maps removed.  Each node's kernel log is kept from the lap's mark and
#   scanned for a fault line.
# RESULT: PASS (every check) | FAIL <the checks> | ABORT (an instrument failed: the grow did not happen, a map, a
#   capture).  A control run that cannot mount the grown volume is the defect reproduced: RESULT: FAIL with
#   'mount after resize' among its checks.
# CRAFT=append|merge (TEST ONLY): after the format, tests/agbt_tool.py craft makes the old last AG's bnobt and cntbt two
#   levels deep (~1200 one-block free extents; append: the AG's last block allocated, so the extension is a new
#   record; merge: free to the end), and tests/agbt_tool.py check reads both trees whole after the resize and again
#   after the last unmount, when the kernel's allocator has used them.  The blocks the craft leaves allocated are
#   owned by nothing (a leak, which neither the kernel nor chk_mxfs refuses).  front|cross: the last free extent the
#   first record of a middle cntbt leaf (tests/agbt_tool.py), so the merge edits a cntbt node key.
# STOP=<stage> (TEST ONLY): the grow runs stopped at that stage first (see the grow below); the mount must be refused on
#   the in-progress mark and chk_mxfs must call the volume unclean, and the rerun must finish it.
# Env: SHAPE (a|b|c|d, required), RESIZE (node-visible path), MXFS_CONFIG, MXFS_NODE_LIST / MXFS_POOL_NODES (2 nodes).
# Bound (derived): power-up 102 s (+ the host power lock, 240 s, recorded) + prep 300 + formats 150 (shape b: up to 5)
#   + 6 mounts x 180 + fills: the old volume's ~9 GiB at the rig's ~200 MB/s x 2 = 90 s, ~8 GiB after = 80 s, bounded
#   at 150 s each + verifies (both nodes at once, each reading up to ~17 GiB, 170 s x 2) 340 s each x 2 + chk 130 +
#   captures 120 = 3402 s for shape b, 2802 s otherwise; line bound 3450 s.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
SHAPE=${SHAPE:?SHAPE (a, b, c or d)}
case $SHAPE in a|b|c|d) ;; *) echo "RESULT: ABORT label=$LABEL stage=args SHAPE $SHAPE"; exit 2 ;; esac
RESIZE=${RESIZE:-/src/$TREE/tools/resize_mxfs}
# chk_mxfs and mxfs_admin as the lap runs them (a frozen copy for a proof; node-visible paths)
CHK_BIN=${CHK_BIN:-/src/$TREE/tools/chk_mxfs}
ADMIN_BIN=${ADMIN_BIN:-/src/$TREE/tools/mxfs_admin}
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
IFS=, read -r -a ALL <<<"$MXFS_NODE_LIST"
[ "${#ALL[@]}" = 2 ] || { echo "RESULT: ABORT label=$LABEL stage=nodes MXFS_NODE_LIST names ${#ALL[@]} nodes, the lap needs 2"; exit 2; }
A=${ALL[0]}; B=${ALL[1]}
export MXFS_CONFIG=${MXFS_CONFIG:-2/disk/caw/direct}
case "$MXFS_CONFIG" in */disk/*) TRANSPORT=caw ;; *) TRANSPORT=tcp ;; esac
MNT=/mnt/shared
FV="python3 /src/$TREE/tests/fill_verify.py"
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_resizegrow_${SHAPE}_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL shape=$SHAPE stage=$1 evidence=$OUT"; exit 2; }
KO=/src/$TREE/mxfs.ko; KO_MD5=$(md5sum mxfs.ko | awk '{print $1}')
if [ -n "${MXFS_KO:-}" ] && [ -r "$MXFS_KO" ]; then KO=$MXFS_KO; KO_MD5=$(md5sum "$MXFS_KO" | awk '{print $1}'); fi
FAULTRX='shutting down filesystem|Shutting down filesystem|BUG:|Oops|WARNING:|[Cc]orruption|Metadata CRC error|I/O error|xfs_validate_ag_length|Structure needs cleaning|P-ENVELOPE-REFUSED'
MARK="RSZ-$LABEL-$$"
echo "=== resize_grow_lap label=$LABEL shape=$SHAPE resize=$RESIZE ($(md5sum "$RESIZE" 2>/dev/null | cut -c1-12)) config=$MXFS_CONFIG A=$A B=$B ko_md5=$KO_MD5 $(date -u +%FT%TZ) ==="
[ -x "$RESIZE" ] || abort args "RESIZE $RESIZE is not an executable this host (and the nodes, through /src or /mxfs) can see"

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" "$B" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A $B"
for n in "$A" "$B"; do ensure_src_or_abort "$n"; done
# the map this lap makes must not outlive it on either node, however the lap ends: a map left behind held the LUN, so
# every later lap's prep failed and its own 'dmsetup create' found the name taken (lapq_rgd1 laps 8-9, lapq_rgk1 all).
# On the lab VMs only, every umount and dmsetup under its own timeout.
drop_maps() {  # <tag>
    local n
    for n in "$A" "$B"; do
        rs 50 "$n" "if [ -e /dev/mapper/mxfsgrow ]; then grep -q ' $MNT mxfs ' /proc/mounts && timeout 40 umount $MNT; timeout 30 dmsetup remove mxfsgrow; echo DM_DROP_RC=\$?; else echo DM_DROP_RC=none; fi" > "$OUT/dm_drop_$1_$n.txt" 2>&1
    done
}
drop_maps start
trap 'drop_maps exit' EXIT
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
for n in "$A" "$B"; do
    l=$(rs 15 "$n" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
    [ -n "$l" ] || abort device "$n has no mxfs mount after the prep"
    printf -v "LUN_$n" '%s' "$l"
done
umount_node() {  # <node> <tag>
    local u
    value_now_into u "$1" 110 "$OUT/umount_$2.txt" '^UMOUNT_RC=[0-9]+$' "the unmount ($2) on $1" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
    printf -v UM_RC '%s' "${u#UMOUNT_RC=}"
}
umount_node "$B" prep_b; umount_node "$A" prep_a
for n in "$A" "$B"; do rs 15 "$n" "echo '$MARK' > /dev/kmsg" > /dev/null; done

lun_of() { local v="LUN_$1"; echo "${!v}"; }
map_set() {  # <node> <create|reload> <sectors> <tag>
    local lun; lun=$(lun_of "$1")
    if [ "$2" = create ]; then
        measure "$1" 60 "$OUT/dm_$4_$1.txt" '^DM_RC=' "the map on $1" \
            "timeout 30 dmsetup create mxfsgrow --table \"0 $3 linear $lun 0\"; echo DM_RC=\$? now=\$(blockdev --getsz /dev/mapper/mxfsgrow)"
    else
        measure "$1" 80 "$OUT/dm_$4_$1.txt" '^DM_RC=' "the map's growth on $1" \
            "timeout 30 dmsetup reload mxfsgrow --table \"0 $3 linear $lun 0\" && timeout 30 dmsetup resume mxfsgrow; echo DM_RC=\$? now=\$(blockdev --getsz /dev/mapper/mxfsgrow)"
    fi
    [ "$(field "$OUT/dm_$4_$1.txt" DM_RC)" = 0 ] && [ "$(field "$OUT/dm_$4_$1.txt" now)" = "$3" ] ||
        abort dm "dmsetup $2 on $1 to $3 sectors: $(tail -1 "$OUT/dm_$4_$1.txt")"
}
LUNSZ=$(rs 15 "$A" "blockdev --getsz $(lun_of "$A")" | tr -dc '0-9')
LUNSZ_B=$(rs 15 "$B" "blockdev --getsz $(lun_of "$B")" | tr -dc '0-9')
[ -n "$LUNSZ" ] && [ "$LUNSZ" = "$LUNSZ_B" ] || abort lun "the LUN reads $LUNSZ sectors on $A and $LUNSZ_B on $B"
HALF=$(( LUNSZ / 2 / 8 * 8 ))
for n in "$A" "$B"; do map_set "$n" create "$HALF" half; done
DEV=/dev/mapper/mxfsgrow

# geometry from the tool's own dry run on A: xfs_data_offset dblocks agblocks agcount
geom_into() {  # <tag>
    rs 40 "$A" "timeout 30 /src/$TREE/tools/resize_mxfs -n -v $DEV 2>&1" > "$OUT/geom_$1.txt"
    G_OFF=$(sed -n 's/.*xfs_data_offset=\([0-9]*\).*/\1/p' "$OUT/geom_$1.txt" | head -1)
    G_DB=$(sed -n 's/.*dblocks=\([0-9]*\) agcount=.*/\1/p' "$OUT/geom_$1.txt" | head -1)
    G_AC=$(sed -n 's/.*dblocks=[0-9]* agcount=\([0-9]*\) agblocks=.*/\1/p' "$OUT/geom_$1.txt" | head -1)
    G_AG=$(sed -n 's/.*agblocks=\([0-9]*\) fdblocks=.*/\1/p' "$OUT/geom_$1.txt" | head -1)
    [ -n "$G_OFF" ] && [ -n "$G_DB" ] && [ -n "$G_AC" ] && [ -n "$G_AG" ] || abort geom "no geometry ($1) from the dry run on $A: $(tail -2 "$OUT/geom_$1.txt" | tr '\n' ' ')"
}
format_a() {  # [mkfs opts]
    # formatted by the mkfs_mxfs beside the lap's chk_mxfs (a frozen copy for a proof)
    rsx 150 "$A" "MXFS_DEV=$DEV MXFS_LOG_SLICES=32 MXFS_MKFS_OPTS='$*' MXFS_TOOLS_DIR=$(dirname "$CHK_BIN") MXFS_REPO=/src/$TREE bash /src/$TREE/tests/setup/prep_fs.sh 2>&1 | tail -3" > "$OUT/format.txt" 2>&1
    capture_require "$OUT/format.txt" '^(FS_PREP_OK|FS_PREP_FAIL)' "the format on $A"
    grep -qa '^FS_PREP_OK' "$OUT/format.txt" || abort format "the format on $A failed: $(tail -2 "$OUT/format.txt" | tr '\n' ' ')"
}
format_a
geom_into fmt0
if [ "$SHAPE" = b ]; then
    # cap the data area at whole AGs, again with the agblocks the capped format chose, until its last AG is whole
    try=0
    while [ $(( G_DB - (G_AC - 1) * G_AG )) != "$G_AG" ] && [ "$try" -lt 5 ]; do
        format_a -d $(( (G_DB / G_AG) * G_AG * 4096 ))
        geom_into fmt$((try + 1))
        try=$((try + 1))
    done
    [ $(( G_DB - (G_AC - 1) * G_AG )) = "$G_AG" ] || abort shape "shape b: the capped format's last AG stayed $(( G_DB - (G_AC - 1) * G_AG )) of $G_AG blocks"
fi
if [ "$SHAPE" != b ]; then
    # a short last AG.  mkfs_mxfs makes agblocks dblocks / agcount rounded up, so a last AG is short by fewer blocks
    # than there are AGs, or exactly full when dblocks divides (lapq_rgk2: the half-LUN format on the 4096-byte LUN);
    # the measured defect was a last AG 3 blocks short.  A map set to end half way into the last AG gets a geometry of
    # its own, the same way (lapq_rgd2: five such formats walked the map down to 3.9 GiB, where mkfs gave up).  So
    # the map loses one 4 KiB block at a time until the format's last AG is short.
    try=0
    while [ $(( G_DB - (G_AC - 1) * G_AG )) = "$G_AG" ]; do
        [ "$try" -lt 4 ] || abort shape "shape $SHAPE: the last AG stayed whole ($G_AG blocks) after $try formats"
        HALF=$(( HALF - 8 ))
        for n in "$A" "$B"; do map_set "$n" reload "$HALF" trim$try; done
        format_a
        geom_into fmtt$try
        try=$((try + 1))
    done
fi
OLD_DB=$G_DB; OLD_AC=$G_AC; AG=$G_AG; OFF=$G_OFF
LASTLEN=$(( OLD_DB - (OLD_AC - 1) * AG ))
case $SHAPE in
    a|c|d) [ "$LASTLEN" -lt "$AG" ] || abort shape "shape $SHAPE needs a short last AG; the format's is $LASTLEN of $AG" ;;
esac
# the grown size, in 512-byte sectors (a whole 4 KiB block), never past the LUN; shape c grows inside the last AG's
# gap, by half of it (at least one block)
case $SHAPE in
    a|b) NEWB=$(( (LUNSZ * 512 - OFF) / 4096 )) ;;
    c)   g=$(( (AG - LASTLEN) / 2 )); [ "$g" -ge 1 ] || g=1; NEWB=$(( OLD_DB + g )) ;;
    d)   NEWB=$(( (OLD_AC + 1) * AG + 10 )) ;;
esac
NEWSZ=$(( (OFF + NEWB * 4096) / 512 ))
[ "$NEWSZ" -le "$LUNSZ" ] && [ "$NEWSZ" -gt "$HALF" ] || abort shape "shape $SHAPE wants $NEWSZ sectors; the map has $HALF, the LUN $LUNSZ"
# what the kernel's growfs makes of the same space (xfs_growfs_data_private)
if [ $(( NEWB % AG )) -ge 64 ]; then WANT_AC=$(( NEWB / AG + 1 )); WANT_DB=$NEWB
else WANT_AC=$(( NEWB / AG )); WANT_DB=$(( NEWB / AG * AG )); fi
echo "STAGE format: dblocks=$OLD_DB agcount=$OLD_AC agblocks=$AG last=$LASTLEN off=$OFF; grow to $NEWSZ sectors -> want dblocks=$WANT_DB agcount=$WANT_AC"
# ---- SBKEEP=1 (D-RESIZE-MXFS-COMMIT-ZEROES-QUOTA-INODES-STRIPE-GEOMETRY-AND-META-UUID): the superblock bytes a grow
# keeps.  The volume is labelled offline (ADMIN_BIN -L, the one non-default superblock value an MXFS tool writes; the
# mounts below have the kernel stamp sb_lsn).  The primary and AG 1's secondary are read raw on A before the grow, and
# after it with the last new AG's secondary (tests/sb_field_diff.py):
#   the primary may change only in dblocks, agcount, fdblocks, crc and the run generation (mxfs_gen);
#   a secondary after the grow may differ from the primary after it only in what a secondary carries instead (rootino,
#   rbmino, rsumino, icount, ifree, inprogress, crc, mxfs_owner, mxfs_gen; and fdblocks for a new AG's, written before
#   the tool recounts it);
#   the label and sb_lsn the same after the grow as before it, and sb_lsn not 0 before it (else the lap did not
#   expose it: VACUOUS for that check); the label still there after the post-grow mounts and unmounts.
# A control (the tool before the fix, or the fix's build with RESIZE_ENV=RESIZE_MXFS_SB_FROM_IMAGE=0) is the defect
# reproduced: its primary check fails naming fname and lsn (lapq_rsk1 laps 1-4).  RESIZE_ENV is passed to the grow's
# resize only.
SBKEEP=${SBKEEP:-}
SBLABEL=rszkeep
SFD="python3 $HERE/tests/sb_field_diff.py"
SS=$(rs 15 "$A" "blockdev --getss $DEV" | tr -dc '0-9')
sb_cap() {  # <tag> <agno>: AG <agno>'s superblock sector (0: the primary), read raw on A, into $OUT/sb_<tag>.bin
    rs 40 "$A" "timeout 30 dd if=$DEV bs=$SS count=1 skip=$(( OFF + $2 * AG * 4096 )) iflag=direct,skip_bytes status=none | base64 -w0; echo" |
        grep -aE '^[A-Za-z0-9+/=]{100,}$' | tail -1 | base64 -d > "$OUT/sb_$1.bin" 2>/dev/null
    [ "$(stat -c %s "$OUT/sb_$1.bin" 2>/dev/null)" = "$SS" ] || abort sbcap "the superblock capture $1 (AG $2, $SS bytes) on $A"
}
sb_field() { $SFD show "$OUT/sb_$1.bin" "$2" | sed -n "s/^SBFIELD $2=\([0-9a-f]*\).*/\1/p"; }
if [ -n "$SBKEEP" ]; then
    rsx 60 "$A" "timeout 50 $ADMIN_BIN -L $SBLABEL $DEV 2>&1 | tail -3; echo ADMIN_RC=\${PIPESTATUS[0]}" > "$OUT/sb_label.txt" 2>&1
    capture_require "$OUT/sb_label.txt" '^ADMIN_RC=' "the label on $A"
    [ "$(field "$OUT/sb_label.txt" ADMIN_RC)" = 0 ] || abort sblabel "mxfs_admin -L on $A: $(tail -2 "$OUT/sb_label.txt" | tr '\n' ' ')"
    sb_cap labelled 0
    [ "$($SFD show "$OUT/sb_labelled.bin" fname | sed -n 's/.*text=//p')" = "$SBLABEL" ] || abort sblabel "the label is not in the primary after mxfs_admin -L"
    echo "STAGE sbkeep: labelled $SBLABEL, sector $SS bytes, resize env [${RESIZE_ENV:-}]"
fi
CRAFT=${CRAFT:-}
EXCL=${EXCL:-}
agbt_check() {  # <tag>: tests/agbt_tool.py check of the old last AG on A; 0 when 'AGBT OK' at two levels
    rsx 120 "$A" "timeout 110 python3 /src/$TREE/tests/agbt_tool.py check $DEV $(( OLD_AC - 1 )) 2>&1" > "$OUT/agbt_$1.txt" 2>&1
    echo "STAGE agbt $1: $(grep -a '^AGBT' "$OUT/agbt_$1.txt" | tail -1 | cut -c1-200)"
    grep -qa '^AGBT OK .* bno_level=2 cnt_level=2 ' "$OUT/agbt_$1.txt"
}
if [ -n "$CRAFT" ]; then
    case $CRAFT in append|merge) cx="" ;; front|cross) cx="--extents 400" ;; *) abort args "CRAFT must be append, merge, front or cross" ;; esac
    rsx 120 "$A" "timeout 110 python3 /src/$TREE/tests/agbt_tool.py craft $DEV $(( OLD_AC - 1 )) $CRAFT $cx 2>&1" > "$OUT/craft.txt" 2>&1
    grep -qa '^AGBT CRAFTED' "$OUT/craft.txt" || abort craft "the craft on $A failed: $(tail -2 "$OUT/craft.txt" | tr '\n' ' ')"
    echo "STAGE $(grep -a '^AGBT CRAFTED' "$OUT/craft.txt" | cut -c1-200)"
    agbt_check crafted || abort craft "the crafted trees do not check"
fi

mount_node() {  # <node> <tag> [module args]: 0 when mounted; the window's fault lines counted into MOUNT_FAULTS
    local mk="RSZ-$2-$LABEL-$$"
    rsx 200 "$1" "echo '$mk' > /dev/kmsg; MXFS_DEV='$DEV' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_RETIRE_CONTRACT='' MXFS_EXTRA_MODARGS='${3:-}' timeout 180 bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1; echo PREP_RC=\$?" > "$OUT/mount_$2.txt"
    capture_require "$OUT/mount_$2.txt" '^NODE_PREP_(OK|FAIL)' "the mount ($2) on $1"
    window_into "$OUT/win_$2.txt" "$1" 40 "$mk"
    MOUNT_FAULTS=$(grep -acE "$FAULTRX" "$OUT/win_$2.txt")
    grep -qa '^NODE_PREP_OK' "$OUT/mount_$2.txt"
}
both_fv() {  # <tag> <verify|fill-args...>: run fill_verify.py on A and B at once, each into $OUT/fv_<tag>_<node>.txt
    local tag=$1 bound=$2; shift 2
    for n in "$A" "$B"; do
        ( rsx "$bound" "$n" "cd $MNT && timeout $(( bound - 10 )) $FV $(echo "$@" | sed "s/@N@/$n/g"); echo FV_RC=\$?" > "$OUT/fv_${tag}_$n.txt" 2>&1 ) &
    done
    wait
    for n in "$A" "$B"; do capture_require "$OUT/fv_${tag}_$n.txt" '^FV_RC=' "fill_verify ($tag) on $n"; done
}

# ---- before the grow: files from both nodes
mount_node "$A" a0 || abort mount "the first mount on $A failed: $(tail -2 "$OUT/mount_a0.txt" | tr '\n' ' ')"
mount_node "$B" b0 || abort mount "the first mount on $B failed: $(tail -2 "$OUT/mount_b0.txt" | tr '\n' ' ')"
rs 15 "$A" "mkdir -p $MNT/rg" > /dev/null
if [ "$SHAPE" = a ] && [ -z "$CRAFT" ]; then PRE=$(( OLD_DB * 4096 * 9 / 10 / 2 )); else PRE=$(( 256 * 1048576 )); fi
both_fv pre 160 fill rg pre_@N@ "$PRE"
for n in "$A" "$B"; do
    ck "pre-grow fill on $n: no error" "$(field "$OUT/fv_pre_$n.txt" errors)" 0
done
for n in "$A" "$B"; do rs 60 "$n" "sync -f $MNT/rg" > /dev/null; done
# the old volume's capacity as statvfs counts it (f_blocks: dblocks less the internal log), the baseline 'past the old
# end' is measured against (lapq_rgd2 lap 4 compared used blocks with dblocks, which carries the 2 GiB log)
OLD_FB=$(rs 20 "$A" "stat -f -c '%b' $MNT" | tr -dc '0-9')
# the new tool must refuse while B still has the volume mounted (its heartbeat slot ACTIVE)
umount_node "$A" a0
if [ "$RESIZE" = "/src/$TREE/tools/resize_mxfs" ]; then
    rsx 60 "$A" "timeout 50 $RESIZE -v $DEV 2>&1; echo RESIZE_RC=\$?" > "$OUT/resize_refuse.txt" 2>&1
    capture_require "$OUT/resize_refuse.txt" '^RESIZE_RC=' "the refused resize on $A"
    ck "with $B mounted the resize refuses (rc != 0, an ACTIVE slot named)" "$( [ "$(field "$OUT/resize_refuse.txt" RESIZE_RC)" != 0 ] && grep -qa 'refused.*ACTIVE' "$OUT/resize_refuse.txt" && echo 1 || echo 0)" 1
fi
umount_node "$B" b0
ck "both unmounted before the grow" "$UM_RC" 0
if [ -n "$SBKEEP" ]; then
    sb_cap p_pre 0; sb_cap s1_pre 1
    SB_LSN0=$(sb_field p_pre lsn)
    echo "STAGE sbkeep before the grow: lsn=$SB_LSN0 label=[$($SFD show "$OUT/sb_p_pre.bin" fname | sed -n 's/.*text=//p')]"
    ck "sbkeep: the primary's sb_lsn is not 0 before the grow (the mounts stamped it: exposure)" "$( [ -n "$SB_LSN0" ] && [ "$SB_LSN0" != 0000000000000000 ] && echo 1 || echo 0)" 1
fi

# ---- the grow
for n in "$A" "$B"; do map_set "$n" reload "$NEWSZ" grown; done

# ---- EXCL=mount|resize2|caw|kill (D-RESIZE-MXFS-RACES-A-MOUNT-OR-RESIZE-BEFORE-ITS-IN-PROGRESS-MARK): a second node
# acts inside the run's window.  RUN_EXCLUSION (the tool's RESIZE_MXFS_RUN_EXCLUSION, default 1) and RECHECK (the
# module's resize_mark_recheck on B, default 1); 0 and 0 are the control, today's order.
#   mount    B's mount is held between its superblock read and its slot claim (dbg_preclaim_delay_ms); A's resize starts
#            once B has read the superblock and holds after its second look (RESIZE_MXFS_TEST_HOLD=scanned) while B
#            claims.  Fix: B refused naming the mark (P-MOUNT-OFFLINE-TOOL-MARK), A finishes.  Control: B ADMITTED.
#   resize2  A's resize holds after its second look; a resize on B runs meanwhile (stopped at its mark, so a control
#            run edits nothing).  Fix: B refuses (the mark found).  Control: B passes its looks and marks (rc 3).
#   caw      (fix only) A's resize holds after reading the superblock, before its COMPARE AND WRITE mark; a full resize
#            on B grows the volume meanwhile.  A's mark must miscompare and A refuse with nothing written.
#   kill     A's resize is killed (SIGKILL) while it holds its mark after the second look.  B's mount is refused on the
#            mark, chk_mxfs names it, a rerun without -r refuses, resize_mxfs -r finishes.
# EXPECT=refused|admitted|passed (what B's action must do); CONTROL=1 marks a control lap, whose expectation is the
# defect reproduced (admitted / passed): its lap ends after the race, the volume it leaves is not graded.
#   mountfull, plan, resize2mark: see their blocks below.
# Bounds: B's hold 20 s (dbg_preclaim_delay_ms) inside A's 45 s hold; each tool call 110 s as the grow's.
if [ -n "$EXCL" ]; then
    RX=${RUN_EXCLUSION:-1}; RC=${RECHECK:-1}; EXPECT=${EXPECT:-}
    case $EXCL in mount|mountfull|plan|slotchg|resize2|resize2mark|caw|kill|chkrace|admrace|admmount|chkkill|chkag0|takeover|claimkill) ;;
        *) abort args "EXCL must be mount, mountfull, plan, slotchg, resize2, resize2mark, caw, kill, chkrace, admrace, admmount, chkkill, chkag0, takeover or claimkill" ;; esac
    # a refused mount gave back what it claimed: no ACTIVE heartbeat slot and no registered PR key left behind (the
    # tool's dry run refuses on either, before it looks at the geometry)
    refused_left_nothing() {
        rsx 60 "$A" "timeout 50 $RESIZE -n -v $DEV 2>&1 | grep -aE 'refused' | head -2; echo DRY_RC=\$?" > "$OUT/after_refusal.txt" 2>&1
        echo "STAGE after B's refused mount: $(grep -a 'refused' "$OUT/after_refusal.txt" | head -1 | cut -c1-200)"
        ck "B's refused mount left no ACTIVE slot and no PR key behind" "$(grep -ac 'refused' "$OUT/after_refusal.txt")" 0
    }
    # the resize on <node> in the background.  Its output goes to /tmp/rsz_excl.out on the node (rsx hands back a
    # command's output only when it ends, and the race needs to see the hold begin), and its own pid -- the tool's,
    # not a wrapper's, so a SIGKILL reaches it -- to /tmp/rsz_excl.pid.  Bounded by rsx's 150 s: the longest hold 60 s
    # plus the run.
    tool_bg() {  # <node> <outfile> <env...>  (TBOUND: the call's bound, default 150 s)
        local n=$1 f=$2; shift 2
        ( rsx "${TBOUND:-150}" "$n" "rm -f /tmp/rsz_excl.out /tmp/rsz_excl.pid; sh -c 'echo \$\$ > /tmp/rsz_excl.pid; exec env RESIZE_MXFS_RUN_EXCLUSION=$RX $* $RESIZE -v $DEV' > /tmp/rsz_excl.out 2>&1; rc=\$?; cat /tmp/rsz_excl.out; echo RESIZE_RC=\$rc" > "$f" 2>&1 ) &
    }
    # any command on <node> in the background, the same way (its own pid in /tmp/rsz_excl.pid, its output in
    # /tmp/rsz_excl.out until it ends): the chk_mxfs and mxfs_admin races
    cmd_bg() {  # <node> <outfile> <command...>  (TBOUND as tool_bg)
        local n=$1 f=$2; shift 2
        ( rsx "${TBOUND:-150}" "$n" "rm -f /tmp/rsz_excl.out /tmp/rsz_excl.pid; sh -c 'echo \$\$ > /tmp/rsz_excl.pid; exec $*' > /tmp/rsz_excl.out 2>&1; rc=\$?; cat /tmp/rsz_excl.out; echo CMD_RC=\$rc" > "$f" 2>&1 ) &
    }
    # the primary superblock's sb_fdblocks off by 1000, its CRC refreshed: a counter chk_mxfs -y repairs (it must
    # write the primary superblock, the sector a resize rewrites)
    spoil_sb() {
        rsx 60 "$A" "timeout 50 python3 /src/$TREE/tools/xfs_block_patch.py $DEV $OFF \$(blockdev --getss $DEV) 224 144 8 -1000 2>&1" > "$OUT/spoil.txt" 2>&1
        grep -qa '^PATCHED' "$OUT/spoil.txt" || abort excl "the superblock patch on $A failed: $(tail -1 "$OUT/spoil.txt")"
    }
    wait_line() {  # <node> <regex> <seconds>: 0 once the node's /tmp/rsz_excl.out holds the line
        local t=0
        while [ "$t" -lt "$3" ]; do
            rs 15 "$1" "grep -cE '$2' /tmp/rsz_excl.out 2>/dev/null" | grep -q '^[1-9]' && return 0
            sleep 1; t=$((t + 1))
        done
        return 1
    }
    # B's mount reached its hold between its superblock read and its claim -- in THIS mount's kernel lines (from the
    # mark mount_node writes), not a line an earlier lap left in B's ring (lapq_rgx1 lap 4 started the tool on lap 2's
    # line, before B had read anything, and B refused on the first read instead of the recheck)
    wait_preclaim() {
        local t=0
        while [ "$t" -lt 120 ]; do
            rs 15 "$B" "dmesg | sed -n '/RSZ-bwin-$LABEL-$$/,\$p' | grep -c 'P-DBG-PRECLAIM-DELAY'" 2>/dev/null | grep -q '^[1-9]' && return 0
            sleep 1; t=$((t + 1))
        done
        return 1
    }
    case $EXCL in
    mount)
        ( mount_node "$B" bwin "resize_mark_recheck=$RC dbg_preclaim_delay_ms=20000" ) &
        bpid=$!
        wait_preclaim || { wait "$bpid"; abort excl "B's mount never reached its pre-claim hold: $(tail -3 "$OUT/mount_bwin.txt" | tr '\n' ' ')"; }
        tool_bg "$A" "$OUT/resize.txt" RESIZE_MXFS_TEST_HOLD=scanned:45
        wait "$bpid"
        wait
        bres=$(grep -qa '^NODE_PREP_OK' "$OUT/mount_bwin.txt" && echo admitted || echo refused)
        window_into "$OUT/win_bwinfull.txt" "$B" 40 "RSZ-bwin-$LABEL-$$"
        why=$(grep -aoE 'P-MOUNT-OFFLINE-TOOL-MARK|Offline file system operation in progress' "$OUT/win_bwinfull.txt" | sort -u | tr '\n' ' ')
        echo "STAGE EXCL mount run_exclusion=$RX recheck=$RC: B's mount $bres ($why); A's resize rc=$(field "$OUT/resize.txt" RESIZE_RC) $(grep -aE 'TEST HOLD|refused' "$OUT/resize.txt" | tr '\n' '|' | cut -c1-200)"
        ck "B's mount inside the window: ${EXPECT:-refused}" "$bres" "${EXPECT:-refused}"
        if [ "$bres" = refused ]; then
            ck "B's refusal names the offline tool's mark" "$(grep -ac 'P-MOUNT-OFFLINE-TOOL-MARK' "$OUT/win_bwinfull.txt" | awk '{print ($1 > 0)}')" 1
            refused_left_nothing
        else
            umount_node "$B" bwin
        fi
        ;;
    mountfull)
        # a COMPLETE resize inside B's window between its superblock read and its claim: the mark is set and
        # cleared again before B claims, so only a recheck of the whole superblock (not of the mark) refuses B
        ( mount_node "$B" bwin "resize_mark_recheck=$RC dbg_preclaim_delay_ms=40000" ) &
        bpid=$!
        wait_preclaim || { wait "$bpid"; abort excl "B's mount never reached its pre-claim hold: $(tail -3 "$OUT/mount_bwin.txt" | tr '\n' ' ')"; }
        rsx 120 "$A" "timeout 110 env RESIZE_MXFS_RUN_EXCLUSION=$RX $RESIZE -v $DEV 2>&1 | tail -25; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/resize.txt" 2>&1
        # the whole run must have ended inside B's hold, or the lap measures the mount race, not this one
        bheld=$(rs 15 "$B" "dmesg | sed -n '/RSZ-bwin-$LABEL-$$/,\$p' | grep -c 'P-MOUNT-OFFLINE-TOOL-MARK\\|claimed heartbeat slot'" | tr -dc '0-9')
        [ "${bheld:-1}" = 0 ] || echo "STAGE mountfull: B had claimed before A's resize ended (the lap is VACUOUS for a whole run inside the window)"
        ck "A's whole resize ended while B was still held before its claim" "${bheld:-x}" 0
        wait "$bpid"
        bres=$(grep -qa '^NODE_PREP_OK' "$OUT/mount_bwin.txt" && echo admitted || echo refused)
        window_into "$OUT/win_bwinfull.txt" "$B" 40 "RSZ-bwin-$LABEL-$$"
        echo "STAGE EXCL mountfull run_exclusion=$RX recheck=$RC: A's resize rc=$(field "$OUT/resize.txt" RESIZE_RC) (finished while B held); B's mount $bres ($(grep -aoE 'P-MOUNT-OFFLINE-TOOL-MARK.*-- [a-z ()_]*' "$OUT/win_bwinfull.txt" | head -1 | cut -c1-160))"
        ck "A's resize finished inside B's window (rc 0)" "$(field "$OUT/resize.txt" RESIZE_RC)" 0
        ck "B's mount after a whole resize inside its window: ${EXPECT:-refused}" "$bres" "${EXPECT:-refused}"
        if [ "$bres" = refused ]; then
            ck "B's refusal names the changed superblock" "$(grep -ac 'P-MOUNT-OFFLINE-TOOL-MARK.*the superblock changed' "$OUT/win_bwinfull.txt" | awk '{print ($1 > 0)}')" 1
            refused_left_nothing
        else
            umount_node "$B" bwin
        fi
        ;;
    plan)
        # the plan made, then B mounts, writes into the old volume's free space and unmounts before A marks: A's plan
        # is stale.  Fix (RUN_EXCLUSION=1): held before its mark (premark), A must refuse after it.  Control
        # (RUN_EXCLUSION=0): held after its look (scanned), A writes the stale plan -- exposed when chk or a verify
        # fails afterwards
        # the hold: B's mount 180 s at most (mount_node's bound) + its fill (~9 GiB at the rig's ~200 MB/s x 2 = 90 s)
        # + its unmount 90 s = 360 s
        if [ "$RX" = 1 ]; then hold=premark:360; else hold=scanned:360; fi
        TBOUND=480 tool_bg "$A" "$OUT/resize.txt" RESIZE_MXFS_TEST_HOLD=$hold
        wait_line "$A" "TEST HOLD at ${hold%%:*} for" 120 || { wait; abort excl "A's resize never reached its hold: $(tail -3 "$OUT/resize.txt" | tr '\n' ' ')"; }
        mount_node "$B" bplan || { wait; abort excl "B's mount during A's hold failed: $(tail -2 "$OUT/mount_bplan.txt" | tr '\n' ' ')"; }
        # most of the old volume's free space, so the old last AG is allocated from
        read -r BFREE <<<"$(rs 20 "$B" "stat -f -c '%a %S' $MNT" | awk '{printf "%d\n", $1 * $2 * 0.9}')"
        rsx 120 "$B" "cd $MNT && timeout 110 $FV fill rg plan_$B ${BFREE:-0}; echo FV_RC=\$?; sync -f $MNT/rg" > "$OUT/fv_plan_$B.txt" 2>&1
        umount_node "$B" bplan
        wait
        arc=$(field "$OUT/resize.txt" RESIZE_RC)
        echo "STAGE EXCL plan run_exclusion=$RX: B wrote $(field "$OUT/fv_plan_$B.txt" bytes) bytes during A's hold; A's resize rc=$arc ($(grep -aE 'refused' "$OUT/resize.txt" | head -1 | cut -c1-200))"
        if [ "$RX" = 1 ]; then
            # which leg refused: the superblock compared before the hold, the COMPARE AND WRITE (B's unmount rewrote
            # the superblock during the hold), or the slot table / envelope after the mark
            leg=$(grep -aoE 'changed since this run read it|COMPARE AND WRITE miscompared|heartbeat slot [0-9]+ changed|envelope changed' "$OUT/resize.txt" | head -1)
            echo "STAGE plan: A refused by: ${leg:-nothing recognised}"
            ck "A refuses its stale plan" "$( [ "$arc" = 1 ] && [ -n "$leg" ] && echo 1 || echo 0)" 1
            # nothing was edited: the grow below is a fresh run on what B left (the -r if A left its mark)
            rsx 120 "$A" "timeout 110 $RESIZE \$(grep -q 'mark stays\\|could NOT be cleared' /tmp/rsz_excl.out && echo -r) -v $DEV 2>&1 | tail -25; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/resize.txt" 2>&1
        else
            rsx 130 "$A" "timeout 120 $CHK_BIN -n $DEV > /tmp/rsz_chkp.txt 2>&1; echo CHK_RC=\$?; grep -a 'ERROR' /tmp/rsz_chkp.txt | head -5; rm -f /tmp/rsz_chkp.txt" > "$OUT/chkplan.txt" 2>&1
            ck "control: A wrote its stale plan (rc 0) and chk_mxfs finds the damage" "$( [ "$arc" = 0 ] && [ "$(field "$OUT/chkplan.txt" CHK_RC)" != 0 ] && echo 1 || echo 0)" 1
        fi
        ;;
    resize2)
        # A is held inside its window between its last read and its mark -- the same window in both arms: in the
        # control after its second look and before its plain mark (scanned), in the fix after the superblock read
        # its COMPARE AND WRITE compares against and before it (premark).  B's resize runs meanwhile, stopped at its
        # mark.  Control: B passes its looks and marks (rc 3), and A then marks too: two runs.  Fix: B marks (rc 3)
        # and A's COMPARE AND WRITE miscompares: one run, A refused.  B's stopped run is then finished with -r.
        if [ "$RX" = 1 ]; then hold=premark:45; else hold=scanned:45; fi
        tool_bg "$A" "$OUT/resize_a.txt" RESIZE_MXFS_TEST_HOLD=$hold
        wait_line "$A" "TEST HOLD at ${hold%%:*} for" 120 || { wait; abort excl "A's resize never reached its hold: $(tail -3 "$OUT/resize_a.txt" | tr '\n' ' ')"; }
        rsx 120 "$B" "timeout 110 env RESIZE_MXFS_RUN_EXCLUSION=$RX RESIZE_MXFS_TEST_STOP=mark $RESIZE -v $DEV 2>&1 | tail -8; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/resize_b.txt" 2>&1
        wait
        brc=$(field "$OUT/resize_b.txt" RESIZE_RC); arc=$(field "$OUT/resize_a.txt" RESIZE_RC)
        bres=$(case $brc in 1) echo refused ;; 3) echo passed ;; *) echo "rc$brc" ;; esac)
        echo "STAGE EXCL resize2 run_exclusion=$RX hold=${hold%%:*}: B's resize $bres ($(grep -aE 'refused|marked in progress|TEST STOP' "$OUT/resize_b.txt" | head -2 | tr '\n' '|' | cut -c1-200)); A's resize rc=$arc ($(grep -aE 'COMPARE AND WRITE|refused|changed' "$OUT/resize_a.txt" | head -1 | cut -c1-160))"
        ck "B's resize inside A's window: ${EXPECT:-passed}" "$bres" "${EXPECT:-passed}"
        if [ "$RX" = 1 ]; then
            ck "A's mark miscompares on B's and A refuses (one run)" "$( [ "$arc" = 1 ] && grep -qa 'COMPARE AND WRITE miscompared' "$OUT/resize_a.txt" && echo 1 || echo 0)" 1
            rsx 120 "$A" "timeout 110 $RESIZE -r -v $DEV 2>&1 | tail -25; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/resize.txt" 2>&1
        else
            ck "control: A marks and runs too (two runs)" "$arc" 0
        fi
        ;;
    slotchg)
        # the slot-table leg of A's second look, on the rig's SCSI path (FUA reads): A holds between its mark and its
        # second look (marked); B writes a released heartbeat record into slot 63 (as a node that mounted and left
        # would leave it, with the superblock untouched); A must refuse naming slot 63 and clear its mark by COMPARE
        # AND WRITE.  The grow below is then a fresh run.
        # control (RUN_EXCLUSION=0): held after its look, before its mark (scanned), the old order compares nothing
        # and A goes on (exposed when A runs to the end)
        if [ "$RX" = 1 ]; then hold=marked:45; else hold=scanned:45; fi
        tool_bg "$A" "$OUT/resize_a.txt" RESIZE_MXFS_TEST_HOLD=$hold
        wait_line "$A" "TEST HOLD at ${hold%%:*} for" 120 || { wait; abort excl "A's resize never reached its hold: $(tail -3 "$OUT/resize_a.txt" | tr '\n' ' ')"; }
        rsx 60 "$B" "timeout 50 python3 /src/$TREE/tests/hb_slot_write.py $DEV 63 --save /tmp/rsz_slot63.blk 2>&1" > "$OUT/slotw.txt" 2>&1
        wait
        arc=$(field "$OUT/resize_a.txt" RESIZE_RC)
        echo "STAGE EXCL slotchg run_exclusion=$RX: $(grep -a SLOTW "$OUT/slotw.txt" | head -1); A's resize rc=$arc ($(grep -a 'refused' "$OUT/resize_a.txt" | head -1 | cut -c1-220))"
        grep -qa '^SLOTW_OK' "$OUT/slotw.txt" || abort excl "B's slot write failed: $(tail -2 "$OUT/slotw.txt" | tr '\n' ' ')"
        # the slot as it was before the lap wrote it, so no later mount meets the made-up record
        rsx 60 "$B" "timeout 50 python3 /src/$TREE/tests/hb_slot_write.py $DEV 63 --restore /tmp/rsz_slot63.blk 2>&1; rm -f /tmp/rsz_slot63.blk" > "$OUT/slotr.txt" 2>&1
        grep -qa '^SLOTW_RESTORED' "$OUT/slotr.txt" || abort excl "B's slot restore failed: $(tail -2 "$OUT/slotr.txt" | tr '\n' ' ')"
        if [ "$RX" = 1 ]; then
            ck "A refuses on the changed slot after its mark" "$( [ "$arc" = 1 ] && grep -qa 'heartbeat slot 63 changed' "$OUT/resize_a.txt" && echo 1 || echo 0)" 1
            ck "A cleared its mark by COMPARE AND WRITE" "$(grep -ac 'the mark is cleared' "$OUT/resize_a.txt" | awk '{print ($1 > 0)}')" 1
            rsx 120 "$A" "timeout 110 $RESIZE -v $DEV 2>&1 | tail -25; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/resize.txt" 2>&1
        else
            ck "control: A goes on past the changed slot (rc 0)" "$arc" 0
        fi
        ;;
    chkrace)
        # D-CHK-MXFS-REPAIR-AND-MXFS-ADMIN-WRITE-WITHOUT-THE-OFFLINE-RUN-EXCLUSION, H14: chk_mxfs -y on B (a primary
        # superblock counter to repair) held just before its first write; a whole resize_mxfs runs on A meanwhile.
        # Control (CHK_EXCL=0: chk_mxfs as before): chk writes the superblock image it read before the resize and the
        # primary goes back to the old geometry (exposed).  Fix: chk refuses (rc 8, the superblock changed), the
        # resize's geometry stays and the lap grades the grown volume.
        spoil_sb
        cmd_bg "$B" "$OUT/chk_b.txt" env CHK_MXFS_RUN_EXCLUSION=${CHK_EXCL:-1} CHK_MXFS_TEST_HOLD=prewrite:60 $CHK_BIN -y $DEV
        wait_line "$B" 'TEST HOLD at prewrite for' 120 || { wait; abort excl "B's chk_mxfs never reached its hold: $(tail -3 "$OUT/chk_b.txt" | tr '\n' ' ')"; }
        rsx 120 "$A" "timeout 110 $RESIZE -v $DEV 2>&1 | tail -25; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/resize.txt" 2>&1
        geom_into midrace
        wait
        crc=$(field "$OUT/chk_b.txt" CMD_RC)
        geom_into afterchk
        echo "STAGE EXCL chkrace chk_excl=${CHK_EXCL:-1}: A's resize rc=$(field "$OUT/resize.txt" RESIZE_RC) dblocks $OLD_DB -> $(sed -n 's/.*dblocks=\([0-9]*\) agcount=.*/\1/p' "$OUT/geom_midrace.txt" | head -1) (after the resize) -> $G_DB (after B's chk_mxfs, rc $crc: $(grep -aE 'changed since this run|claimed|REPAIRED: XFS superblock' "$OUT/chk_b.txt" | head -2 | tr '\n' '|' | cut -c1-200))"
        if [ "${CONTROL:-0}" = 1 ]; then
            ck "control: chk_mxfs's write took the primary back to the old geometry" "$( [ "$(field "$OUT/resize.txt" RESIZE_RC)" = 0 ] && [ "$G_DB" = "$OLD_DB" ] && echo 1 || echo 0)" 1
        else
            ck "B's chk_mxfs refuses (rc 8): the superblock changed since it read it" "$( [ "$crc" = 8 ] && grep -qa 'changed since this run read it' "$OUT/chk_b.txt" && echo 1 || echo 0)" 1
        fi
        ;;
    admrace)
        # H15, the tool's side: mxfs_admin -c on A held after its liveness proof, just before its envelope write; B
        # mounts meanwhile.  Control (ADM_EXCL=0): what stops today's mxfs_admin -- 'rewritten' (rc 0: the envelope
        # rewritten under B's mount, exposed) or 'lun-refused' (the write failed with EIO: B's SCSI PR reservation
        # refuses an unregistered initiator's write, so the window is closed below the tool; measured 2026-11-23 on
        # 2/disk/caw and 2/net/mesh at 512 and 4096); EXPECT names which the queue's READ predicts.  Fix: mxfs_admin
        # refuses before any write (its claim's look finds B's slot or PR key), B unmounts, the grow follows.
        rsx 30 "$A" "dd if=$DEV bs=4096 count=1 iflag=direct 2>/dev/null | md5sum | cut -c1-32" > "$OUT/env_before.txt" 2>&1
        TBOUND=300 cmd_bg "$A" "$OUT/adm_a.txt" env MXFS_ADMIN_RUN_EXCLUSION=${ADM_EXCL:-1} MXFS_ADMIN_TEST_HOLD=prewrite:150 $ADMIN_BIN -c rgname $DEV
        wait_line "$A" 'TEST HOLD at prewrite for' 120 || { wait; abort excl "A's mxfs_admin never reached its hold: $(tail -3 "$OUT/adm_a.txt" | tr '\n' ' ')"; }
        bm=0; mount_node "$B" badm && bm=1
        wait
        arc=$(field "$OUT/adm_a.txt" CMD_RC)
        rsx 30 "$A" "dd if=$DEV bs=4096 count=1 iflag=direct 2>/dev/null | md5sum | cut -c1-32" > "$OUT/env_after.txt" 2>&1
        envsame=$( [ -s "$OUT/env_before.txt" ] && cmp -s "$OUT/env_before.txt" "$OUT/env_after.txt" && echo 1 || echo 0)
        if [ "$arc" = 0 ]; then aout=rewritten
        elif grep -qa 'writing the MXFS envelope failed: Input/output error' "$OUT/adm_a.txt"; then aout=lun-refused
        elif grep -qaE 'refus' "$OUT/adm_a.txt"; then aout=tool-refused
        else aout="rc$arc"; fi
        echo "STAGE EXCL admrace adm_excl=${ADM_EXCL:-1}: B's mount during the hold $( [ $bm = 1 ] && echo ADMITTED || echo refused); mxfs_admin $aout rc=$arc envelope_unchanged=$envsame ($(grep -aE 'refus|cluster name|failed' "$OUT/adm_a.txt" | head -2 | tr '\n' '|' | cut -c1-220))"
        ck "B mounted during mxfs_admin's hold" "$bm" 1
        if [ "${CONTROL:-0}" = 1 ]; then
            ck "control: today's mxfs_admin under B's mount: ${EXPECT:-rewritten}" "$aout" "${EXPECT:-rewritten}"
            [ "$aout" = lun-refused ] && ck "control: the refused write left the envelope as it was" "$envsame" 1
        else
            ck "mxfs_admin refuses with B mounted, before any write" "$aout" tool-refused
            ck "the envelope is as it was" "$envsame" 1
        fi
        [ "$bm" = 1 ] && umount_node "$B" badm
        rsx 120 "$A" "timeout 110 $RESIZE -v $DEV 2>&1 | tail -25; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/resize.txt" 2>&1
        ;;
    admmount)
        # H15, the mount's side: B's mount held between its envelope/superblock read and its claim
        # (dbg_preclaim_delay_ms) while mxfs_admin -c rewrites the envelope on A.  Fix (RECHECK=1): B refused, its
        # recheck finding the envelope changed.  Control (RECHECK=0): B admitted on the stale envelope (exposed).
        ( mount_node "$B" bwin "resize_mark_recheck=$RC dbg_preclaim_delay_ms=40000" ) &
        bpid=$!
        wait_preclaim || { wait "$bpid"; abort excl "B's mount never reached its pre-claim hold: $(tail -3 "$OUT/mount_bwin.txt" | tr '\n' ' ')"; }
        rsx 60 "$A" "timeout 50 env MXFS_ADMIN_RUN_EXCLUSION=${ADM_EXCL:-1} $ADMIN_BIN -c rgname $DEV 2>&1 | tail -4; echo ADM_RC=\${PIPESTATUS[0]}" > "$OUT/adm_a.txt" 2>&1
        wait "$bpid"
        bres=$(grep -qa '^NODE_PREP_OK' "$OUT/mount_bwin.txt" && echo admitted || echo refused)
        window_into "$OUT/win_bwinfull.txt" "$B" 40 "RSZ-bwin-$LABEL-$$"
        echo "STAGE EXCL admmount recheck=$RC: mxfs_admin rc=$(field "$OUT/adm_a.txt" ADM_RC); B's mount $bres ($(grep -aoE 'P-MOUNT-OFFLINE-TOOL-MARK.*-- [a-z ()_]*' "$OUT/win_bwinfull.txt" | head -1 | cut -c1-160))"
        ck "mxfs_admin rewrote the envelope while B was held (rc 0)" "$(field "$OUT/adm_a.txt" ADM_RC)" 0
        ck "B's mount after the envelope changed in its window: ${EXPECT:-refused}" "$bres" "${EXPECT:-refused}"
        if [ "$bres" = refused ]; then
            # today's mxfs_admin claims first (its mark and run generation change the superblock sector before the
            # envelope), so the recheck's first difference is the superblock's; with ADM_EXCL=0 it is the envelope's
            if [ "${ADM_EXCL:-1}" = 0 ]; then rwhat='the envelope changed'; else rwhat='the superblock changed \(an offline tool ran\)'; fi
            ck "B's refusal names what the offline tool changed ($rwhat)" "$(grep -acE "P-MOUNT-OFFLINE-TOOL-MARK.*$rwhat" "$OUT/win_bwinfull.txt" | awk '{print ($1 > 0)}')" 1
            refused_left_nothing
        else
            umount_node "$B" bwin
        fi
        # the cluster name back off, so every later mount needs no -o cluster=
        rsx 60 "$A" "timeout 50 $ADMIN_BIN -c '' $DEV 2>&1 | tail -2; echo ADM_RC=\${PIPESTATUS[0]}" > "$OUT/adm_reset.txt" 2>&1
        [ "$(field "$OUT/adm_reset.txt" ADM_RC)" = 0 ] || abort excl "clearing the cluster name failed: $(tail -2 "$OUT/adm_reset.txt" | tr '\n' ' ')"
        rsx 120 "$A" "timeout 110 $RESIZE -v $DEV 2>&1 | tail -25; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/resize.txt" 2>&1
        ;;
    chkag0)
        # the review's dirty-page case (512-byte sectors on SCSI): AG 0's AGF CRC broken (chk repairs it with a
        # buffered write into the 4 KiB page that also holds the superblock sector) and the superblock's counter off
        # (repaired later, by COMPARE AND WRITE).  The superblock repair must reach the platter and the release find
        # its own mark: chk -y rc 1, the mark clear after, chk -n clean.  The grow follows.
        spoil_sb
        lbsn=$(rs 15 "$A" "blockdev --getss $DEV" | tr -dc '0-9')
        [ -n "$lbsn" ] || abort excl "no logical block size from $A"
        # AG 0's AGF is the second sector of the data area; its CRC field (byte 216) moved by one, left unrecomputed
        rsx 60 "$A" "timeout 50 python3 /src/$TREE/tools/xfs_block_patch.py $DEV $(( OFF + lbsn )) $lbsn -1 216 4 +1 2>&1" > "$OUT/spoil_agf.txt" 2>&1
        grep -qa '^PATCHED' "$OUT/spoil_agf.txt" || abort excl "the AGF patch on $A failed: $(tail -1 "$OUT/spoil_agf.txt")"
        # CLAIM_SETTLE=0 is the control: no flush of the page cache before the superblock's COMPARE AND WRITE
        rsx 130 "$A" "timeout 120 env MXFS_OFF_CLAIM_SETTLE=${CLAIM_SETTLE:-1} $CHK_BIN -y $DEV 2>&1 | grep -aE 'REPAIRED|claimed|refused|stopped|clearing|sb_inprogress|error' | head -12; echo CHK_RC=\${PIPESTATUS[0]}" > "$OUT/chk_ag0.txt" 2>&1
        rsx 30 "$A" "python3 -c 'import os,sys,mmap; fd=os.open(sys.argv[1],os.O_RDONLY|os.O_DIRECT); b=mmap.mmap(-1,4096); os.preadv(fd,[b],int(sys.argv[2])); print(\"INPROGRESS\", b[126])' $DEV $OFF" > "$OUT/ip_ag0.txt" 2>&1
        rsx 130 "$A" "timeout 120 $CHK_BIN -n $DEV > /tmp/rsz_chk0.txt 2>&1; echo CHKN_RC=\$?; grep -a 'ERROR' /tmp/rsz_chk0.txt | head -3; rm -f /tmp/rsz_chk0.txt" > "$OUT/chkn_ag0.txt" 2>&1
        echo "STAGE EXCL chkag0: chk -y rc=$(field "$OUT/chk_ag0.txt" CHK_RC) ($(grep -aE 'REPAIRED' "$OUT/chk_ag0.txt" | tr '\n' '|' | cut -c1-200)); inprogress after=$(sed -n 's/^INPROGRESS //p' "$OUT/ip_ag0.txt"); chk -n rc=$(field "$OUT/chkn_ag0.txt" CHKN_RC)"
        if [ "${CONTROL:-0}" = 1 ]; then
            # exposed: the superblock repair lost to the dirty page written back after its COMPARE AND WRITE (chk -n
            # still finds it, or the release miscompared and the mark stayed)
            ck "control: the superblock repair did not survive (chk -n unclean or the mark left)" "$( [ "$(field "$OUT/chkn_ag0.txt" CHKN_RC)" != 0 ] || [ "$(sed -n 's/^INPROGRESS //p' "$OUT/ip_ag0.txt")" != 0 ] && echo 1 || echo 0)" 1
        else
            ck "chk -y repaired the AGF and the superblock (rc 1)" "$(field "$OUT/chk_ag0.txt" CHK_RC)" 1
            ck "chk -y repaired both (two REPAIRED lines, AGF and superblock)" "$( [ "$(grep -ac 'REPAIRED' "$OUT/chk_ag0.txt")" -ge 2 ] && echo 1 || echo 0)" 1
            ck "the mark is clear after the run (its release found its own mark)" "$(sed -n 's/^INPROGRESS //p' "$OUT/ip_ag0.txt")" 0
            ck "chk -n after is clean (both repairs on the platter)" "$(field "$OUT/chkn_ag0.txt" CHKN_RC)" 0
        fi
        rsx 120 "$A" "timeout 110 $RESIZE -v $DEV 2>&1 | tail -25; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/resize.txt" 2>&1
        ;;
    chkkill)
        # chk_mxfs -y killed (SIGKILL) holding its claim: B's mount refused on the mark, chk_mxfs -n names
        # chk_mxfs -y -r, resize_mxfs refuses naming it, chk_mxfs -y without -r refuses, chk_mxfs -y -r finishes;
        # then the grow and the rest of the lap
        spoil_sb
        cmd_bg "$A" "$OUT/chk_k.txt" env CHK_MXFS_TEST_HOLD=claimed:60 $CHK_BIN -y $DEV
        wait_line "$A" 'TEST HOLD at claimed for' 120 || { wait; abort excl "A's chk_mxfs never reached its hold: $(tail -3 "$OUT/chk_k.txt" | tr '\n' ' ')"; }
        rs 15 "$A" "kill -9 \$(cat /tmp/rsz_excl.pid); echo KILL_RC=\$?" > "$OUT/kill.txt" 2>&1
        wait
        ck "chk_mxfs was killed holding its claim" "$(field "$OUT/kill.txt" KILL_RC)" 0
        bres=refused; mount_node "$B" bkill && bres=admitted
        ck "B's mount after the kill is refused on the mark" "$bres" refused
        [ "$bres" = admitted ] && umount_node "$B" bkill
        rsx 130 "$A" "timeout 120 $CHK_BIN -n $DEV 2>&1 | grep -a 'sb_inprogress' | head -2; true" > "$OUT/chkn_kill.txt" 2>&1
        rsx 120 "$A" "timeout 110 $RESIZE -v $DEV 2>&1 | tail -4; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/resize_onchk.txt" 2>&1
        rsx 130 "$A" "timeout 120 $CHK_BIN -y $DEV 2>&1 | tail -3; echo CHK_RC=\${PIPESTATUS[0]}" > "$OUT/chky_nor.txt" 2>&1
        rsx 130 "$A" "timeout 120 $CHK_BIN -y -r $DEV 2>&1 | tail -3; echo CHK_RC=\${PIPESTATUS[0]}" > "$OUT/chky_r.txt" 2>&1
        echo "STAGE EXCL chkkill: B $bres; chk -n names -r: $(grep -ac 'chk_mxfs -y -r' "$OUT/chkn_kill.txt"); resize rc=$(field "$OUT/resize_onchk.txt" RESIZE_RC); chk -y rc=$(field "$OUT/chky_nor.txt" CHK_RC); chk -y -r rc=$(field "$OUT/chky_r.txt" CHK_RC)"
        ck "chk_mxfs -n names chk_mxfs -y -r" "$(grep -ac 'chk_mxfs -y -r' "$OUT/chkn_kill.txt" | awk '{print ($1 > 0)}')" 1
        ck "resize_mxfs refuses the chk_mxfs mark, naming chk_mxfs -y -r" "$( [ "$(field "$OUT/resize_onchk.txt" RESIZE_RC)" = 1 ] && grep -qa 'chk_mxfs -y -r' "$OUT/resize_onchk.txt" && echo 1 || echo 0)" 1
        ck "chk_mxfs -y without -r refuses (rc 8)" "$(field "$OUT/chky_nor.txt" CHK_RC)" 8
        ck "chk_mxfs -y -r finishes (rc 0 or 1)" "$(case $(field "$OUT/chky_r.txt" CHK_RC) in 0|1) echo 1 ;; *) echo 0 ;; esac)" 1
        rsx 120 "$A" "timeout 110 $RESIZE -v $DEV 2>&1 | tail -25; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/resize.txt" 2>&1
        ;;
    takeover)
        # D-RESIZE-MXFS-R-TAKEOVER-OF-A-STALLED-LIVE-RUN-CAN-INTERLEAVE-ITS-WRITES: A's run is stalled inside its
        # envelope phase (RESIZE_MXFS_TEST_HOLD=envelope-write: its phase check passed, its write not yet made); both
        # maps grow again, to the whole LUN, so a run B made would differ from A's; B tries -r while A is stalled;
        # then A resumes.  PROOF (RESIZE_MXFS_TAKEOVER_PROOF on both, default 1).  Control (PROOF=0, CONTROL=1): B
        # takes the run over and commits, and A's envelope write lands after B's commit (exposed: the envelope block
        # is no longer B's).  Fix: B's -r refuses, A's run cannot be shown over from B's host; A resumes and finishes
        # its own run (rc 0), and the lap grades A's grown volume.  Use SHAPE=c (A's growth inside the last AG; B's,
        # had it run, to the whole LUN).  Bounds: A's hold 90 s (B's -r ~10 s and two map reloads of 80 s each at
        # most, measured ~2 s); each call 150 s.
        PF=${PROOF:-1}
        # the proof tells hosts apart by machine identity (/etc/machine-id, as the module's host_uuid): A's and B's
        # must differ, or the lap measures a rig defect (cloned identities), not the tool
        for n in "$A" "$B"; do rs 15 "$n" "cat /etc/machine-id" | tr -dc '0-9a-f' > "$OUT/machineid_$n.txt"; done
        echo "STAGE takeover machine-ids: $A=$(cat "$OUT/machineid_$A.txt") $B=$(cat "$OUT/machineid_$B.txt")"
        [ -s "$OUT/machineid_$A.txt" ] && ! cmp -s "$OUT/machineid_$A.txt" "$OUT/machineid_$B.txt" ||
            abort excl "the two nodes' /etc/machine-id are equal or unreadable: hosts cannot be told apart"
        TBOUND=200 tool_bg "$A" "$OUT/resize_a.txt" RESIZE_MXFS_TEST_HOLD=envelope-write:90 RESIZE_MXFS_TAKEOVER_PROOF=$PF
        wait_line "$A" 'TEST HOLD at envelope-write for' 150 || { wait; abort excl "A's resize never reached its hold: $(tail -3 "$OUT/resize_a.txt" | tr '\n' ' ')"; }
        TKSZ=$(( (OFF + (LUNSZ * 512 - OFF) / 4096 * 4096) / 512 ))
        for n in "$A" "$B"; do map_set "$n" reload "$TKSZ" takeover; done
        rsx 30 "$A" "dd if=$DEV bs=4096 count=1 iflag=direct 2>/dev/null | md5sum | cut -c1-32" > "$OUT/env_pre_b.txt" 2>&1
        rsx 150 "$B" "timeout 140 env RESIZE_MXFS_TAKEOVER_PROOF=$PF $RESIZE -r -v $DEV 2>&1 | tail -25; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/resize_b.txt" 2>&1
        rsx 30 "$A" "dd if=$DEV bs=4096 count=1 iflag=direct 2>/dev/null | md5sum | cut -c1-32" > "$OUT/env_b.txt" 2>&1
        wait
        rsx 30 "$A" "dd if=$DEV bs=4096 count=1 iflag=direct 2>/dev/null | md5sum | cut -c1-32" > "$OUT/env_a.txt" 2>&1
        arc=$(field "$OUT/resize_a.txt" RESIZE_RC); brc=$(field "$OUT/resize_b.txt" RESIZE_RC)
        envsame=$( [ -s "$OUT/env_b.txt" ] && cmp -s "$OUT/env_b.txt" "$OUT/env_a.txt" && echo 1 || echo 0)
        rsx 130 "$A" "timeout 120 $CHK_BIN -n $DEV > /tmp/rsz_chkt.txt 2>&1; echo CHK_RC=\$?; grep -aE 'ERROR|envelope' /tmp/rsz_chkt.txt | head -4; rm -f /tmp/rsz_chkt.txt" > "$OUT/chk_takeover.txt" 2>&1
        echo "STAGE EXCL takeover proof=$PF: B's -r rc=$brc ($(grep -aE 'refused|over' "$OUT/resize_b.txt" | head -1 | cut -c1-200)); A resumed rc=$arc ($(grep -aE 'RESERVATION CONFLICT|failed|no longer this run|done' "$OUT/resize_a.txt" | head -2 | tr '\n' '|' | cut -c1-200)); envelope unchanged after B=$envsame; chk -n rc=$(field "$OUT/chk_takeover.txt" CHK_RC)"
        if [ "${CONTROL:-0}" = 1 ]; then
            ck "control: B's takeover (-r) committed (rc 0)" "$brc" 0
            ck "control: A's stalled envelope write landed after B's commit (the envelope block is no longer B's)" "$( [ "$envsame" = 0 ] && echo 1 || echo 0)" 1
        else
            ck "B's -r refused: A's run cannot be shown over from B's host" "$( [ "$brc" = 1 ] && grep -qa 'cannot be shown over' "$OUT/resize_b.txt" && echo 1 || echo 0)" 1
            ck "B's refused -r wrote nothing (the envelope block as before it)" "$( [ -s "$OUT/env_pre_b.txt" ] && ! grep -q d41d8cd98f00b204e9800998ecf8427e "$OUT/env_pre_b.txt" && cmp -s "$OUT/env_pre_b.txt" "$OUT/env_b.txt" && echo 1 || echo 0)" 1
            ck "A, resumed, finished its own run (rc 0)" "$arc" 0
            ck "chk_mxfs -n after A's run is clean" "$(field "$OUT/chk_takeover.txt" CHK_RC)" 0
            # the grow graded below is A's
            cp "$OUT/resize_a.txt" "$OUT/resize.txt"
        fi
        ;;
    claimkill)
        # D-MOUNT-DEAD-BETWEEN-CLAIM-AND-RECHECK-UNDER-A-RESIZE-MARK-STRANDS-ITS-SLOT: B's mount reads the superblock
        # and holds before its claim (dbg_preclaim_delay_ms); A marks, looks (B not claimed yet) and holds
        # (scanned); B claims and holds before its recheck (dbg_prerecheck_delay_ms) and is DESTROYED there (virsh);
        # A's run is killed (SIGKILL): the mark set, B's slot ACTIVE and its key registered.  Then -r on A, with
        # SETTLE (RESIZE_MXFS_SETTLE_CLAIMS, default 1).  Control (SETTLE=0, CONTROL=1): -r refuses on B's ACTIVE
        # slot and a mount on A refuses on the mark (exposed: nothing shipped gets the volume back).  Fix: -r frees
        # B's slot (its claim never got past its recheck) and finishes; B is powered up again and the lap grades the
        # grown volume.  Bounds: B's holds 30 s and 120 s; A's hold 150 s (B's DLM init up to the 15 s membership
        # settle, measured mounts 20-40 s); the power-up 102 s (+ 240 s host power lock); -r adds the watched window
        # (the writer's own, 12 s on SCSI, + 2 s).
        # (its own output file: B dies inside it, and the capture's abort must not print a RESULT into the lap's)
        ( mount_node "$B" bck "dbg_preclaim_delay_ms=30000 dbg_prerecheck_delay_ms=120000" ) > "$OUT/bck_bg.txt" 2>&1 &
        bpid=$!
        # (this mount's own kmsg mark: wait_preclaim looks for the bwin mount's)
        t=0
        until rs 15 "$B" "dmesg | sed -n '/RSZ-bck-$LABEL-$$/,\$p' | grep -c 'P-DBG-PRECLAIM-DELAY'" 2>/dev/null | grep -q '^[1-9]'; do
            t=$((t + 1)); [ "$t" -lt 120 ] || { wait "$bpid"; abort excl "B's mount never reached its pre-claim hold: $(tail -3 "$OUT/mount_bck.txt" | tr '\n' ' ')"; }; sleep 1
        done
        TBOUND=220 tool_bg "$A" "$OUT/resize_k.txt" RESIZE_MXFS_TEST_HOLD=scanned:150
        wait_line "$A" 'TEST HOLD at scanned for' 150 || { wait; abort excl "A's resize never reached its hold: $(tail -3 "$OUT/resize_k.txt" | tr '\n' ' ')"; }
        t=0
        until rs 15 "$B" "dmesg | sed -n '/RSZ-bck-$LABEL-$$/,\$p' | grep -c 'P-DBG-PRERECHECK-DELAY'" 2>/dev/null | grep -q '^[1-9]'; do
            t=$((t + 1)); [ "$t" -lt 120 ] || { wait; abort excl "B never reached its pre-recheck hold (claimed)"; }; sleep 1
        done
        rs 15 "$B" "dmesg | sed -n '/RSZ-bck-$LABEL-$$/,\$p' | grep -aE 'P-DBG-PRERECHECK-DELAY|claimed heartbeat slot' | tail -2" > "$OUT/b_claimed.txt" 2>&1
        timeout 20 virsh -c qemu:///system destroy "$B" > "$OUT/destroy_b.txt" 2>&1
        rs 15 "$A" "kill -9 \$(cat /tmp/rsz_excl.pid); echo KILL_RC=\$?" > "$OUT/kill.txt" 2>&1
        echo "STAGE EXCL claimkill: B claimed and destroyed in its pre-recheck hold ($(tr '\n' '|' < "$OUT/b_claimed.txt" | cut -c1-200)); A's run killed rc=$(field "$OUT/kill.txt" KILL_RC)"
        ck "B was destroyed inside its pre-recheck hold" "$( [ -s "$OUT/b_claimed.txt" ] && [ "$(timeout 15 virsh -c qemu:///system domstate "$B" 2>/dev/null | head -1)" = "shut off" ] && echo 1 || echo 0)" 1
        ck "A's run was killed holding its mark" "$(field "$OUT/kill.txt" KILL_RC)" 0
        am=0; mount_node "$A" ack && am=1
        ck "a mount on A is refused on the mark" "$am" 0
        [ "$am" = 1 ] && umount_node "$A" ack
        rsx 200 "$A" "timeout 190 env RESIZE_MXFS_SETTLE_CLAIMS=${SETTLE:-1} $RESIZE -r -v $DEV 2>&1 | tail -30; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/resize.txt" 2>&1
        rrc=$(field "$OUT/resize.txt" RESIZE_RC)
        echo "STAGE EXCL claimkill settle=${SETTLE:-1}: -r rc=$rrc ($(grep -aE 'freed|refused|preempted|stale' "$OUT/resize.txt" | head -3 | tr '\n' '|' | cut -c1-300))"
        if [ "${CONTROL:-0}" = 1 ]; then
            ck "control: -r refuses on B's ACTIVE slot" "$( [ "$rrc" = 1 ] && grep -qa 'refused.*ACTIVE' "$OUT/resize.txt" && echo 1 || echo 0)" 1
        else
            ck "-r freed B's slot (its claim never got past its recheck)" "$(grep -ac 'heartbeat slot [0-9]* freed' "$OUT/resize.txt" | awk '{print ($1 > 0)}')" 1
            ck "-r preempted B's PR key" "$(grep -ac "(the stale claim's) preempted" "$OUT/resize.txt" | awk '{print ($1 > 0)}')" 1
            ck "-r finished the run (rc 0)" "$rrc" 0
            ck "-r took over A's killed run as proven over (this host, its pid gone)" "$(grep -ac 'is gone: it is over' "$OUT/resize.txt" | awk '{print ($1 > 0)}')" 1
            # no key left behind by the settle: the tool's own dry run refuses, naming them, on any registered key
            # (step 4b, resize_mxfs.c).  Past 4b, on the volume -r just grew, it ends in step 5 (rc 1) at 'is not
            # larger than the current filesystem' or 'nothing to do' -- printed only after 4b's writer look passed,
            # so one of those lines (or rc 0) is the positive mark (lapq_rtf6 laps 5 and 7, lapq_rtf7 laps 7 and 9:
            # DRY_RC=1 there with no key named)
            rsx 60 "$A" "timeout 50 $RESIZE -n -v $DEV > /tmp/rsz_dry.txt 2>&1; echo DRY_RC=\$?; tail -40 /tmp/rsz_dry.txt; rm -f /tmp/rsz_dry.txt" > "$OUT/keys_after.txt" 2>&1
            capture_require "$OUT/keys_after.txt" '^DRY_RC=' "the dry run after -r on $A"
            drc=$(field "$OUT/keys_after.txt" DRY_RC)
            ck "no PR key left registered after -r (the dry run passes its writer look: rc 0, or rc 1 in step 5; names none)" "$( { [ "$drc" = 0 ] || { [ "$drc" = 1 ] && grep -qa 'not larger than the current filesystem\|nothing to do' "$OUT/keys_after.txt"; }; } && [ "$(grep -ac 'registered PR key' "$OUT/keys_after.txt")" = 0 ] && echo 1 || echo 0)" 1
        fi
        wait
        # B back, for the rest of the lap: powered up, its LUN found again by the volume's fsid, its map remade
        lap_wait_bounded 102 $((102 + 240)) "$OUT/power_b2.waits" scripts/lab_power.sh up "$B" < /dev/null > "$OUT/power_b2.log" 2>&1 || abort power "power-up of $B after the kill"
        ensure_src_or_abort "$B"
        measure "$A" 20 "$OUT/ident_a.txt" '^IDENT ' "the volume's identity on $A" "echo $(base64 -w0 < tests/setup/dev_identity.sh) | base64 -d | sh -s '$DEV'"
        FSID=$(grep -a '^IDENT ' "$OUT/ident_a.txt" | tail -1 | sed -n 's/.* fsid=\([^ ]*\).*/\1/p')
        measure "$B" 40 "$OUT/dev_b2.txt" '^BDEV=' "$B's LUN with fsid $FSID" \
            "for c in /dev/mapper/mpath* /dev/sd[a-z] /dev/sd[a-z][a-z]; do [ -b \"\$c\" ] || continue; sh /src/$TREE/tests/setup/dev_identity.sh \"\$c\" | grep -q ' fsid=$FSID ' && { echo BDEV=\$c; exit 0; }; done; echo BDEV="
        BDEV=$(field "$OUT/dev_b2.txt" BDEV)
        [ -n "$BDEV" ] || abort device "no LUN on $B carries fsid $FSID after its boot"
        printf -v "LUN_$B" '%s' "$BDEV"
        map_set "$B" create "$NEWSZ" b2
        ;;
    resize2mark)
        # B starts after A's mark: the found mark refuses B (it may be a run live on this other node)
        tool_bg "$A" "$OUT/resize.txt" RESIZE_MXFS_TEST_HOLD=scanned:45
        wait_line "$A" 'TEST HOLD at scanned for' 120 || { wait; abort excl "A's resize never reached its hold: $(tail -3 "$OUT/resize.txt" | tr '\n' ' ')"; }
        rsx 120 "$B" "timeout 110 env RESIZE_MXFS_RUN_EXCLUSION=$RX RESIZE_MXFS_TEST_STOP=mark $RESIZE -v $DEV 2>&1 | tail -8; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/resize_b.txt" 2>&1
        wait
        brc=$(field "$OUT/resize_b.txt" RESIZE_RC)
        echo "STAGE EXCL resize2mark: B's resize rc=$brc ($(grep -aE 'marked in progress' "$OUT/resize_b.txt" | head -1 | cut -c1-200)); A's resize rc=$(field "$OUT/resize.txt" RESIZE_RC)"
        ck "B refuses on A's mark, naming it" "$( [ "$brc" = 1 ] && grep -qa 'marked in progress' "$OUT/resize_b.txt" && echo 1 || echo 0)" 1
        ;;
    caw)
        tool_bg "$A" "$OUT/resize_a.txt" RESIZE_MXFS_TEST_HOLD=premark:45
        wait_line "$A" 'TEST HOLD at premark for' 120 || { wait; abort excl "A's resize never reached its hold: $(tail -3 "$OUT/resize_a.txt" | tr '\n' ' ')"; }
        rsx 120 "$B" "timeout 110 $RESIZE -v $DEV 2>&1 | tail -25; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/resize.txt" 2>&1
        wait
        arc=$(field "$OUT/resize_a.txt" RESIZE_RC)
        echo "STAGE EXCL caw: B's resize rc=$(field "$OUT/resize.txt" RESIZE_RC); A's resize rc=$arc ($(grep -aE 'COMPARE AND WRITE|changed' "$OUT/resize_a.txt" | head -1 | cut -c1-200))"
        ck "B's resize (the one that marked) rc" "$(field "$OUT/resize.txt" RESIZE_RC)" 0
        ck "A's mark miscompares and A refuses" "$( [ "$arc" = 1 ] && grep -qa 'COMPARE AND WRITE miscompared' "$OUT/resize_a.txt" && echo 1 || echo 0)" 1
        ;;
    kill)
        tool_bg "$A" "$OUT/resize_k.txt" RESIZE_MXFS_TEST_HOLD=scanned:60
        wait_line "$A" 'TEST HOLD at scanned for' 120 || { wait; abort excl "A's resize never reached its hold: $(tail -3 "$OUT/resize_k.txt" | tr '\n' ' ')"; }
        rs 15 "$A" "kill -9 \$(cat /tmp/rsz_excl.pid); echo KILL_RC=\$?" > "$OUT/kill.txt" 2>&1
        wait
        ck "the resize was killed while holding its mark" "$(field "$OUT/kill.txt" KILL_RC)" 0
        bres=refused; mount_node "$B" bkill && bres=admitted
        echo "STAGE EXCL kill: B's mount after the kill $bres ($(grep -aoE 'Offline file system operation in progress' "$OUT/win_bkill.txt" | sort -u))"
        ck "B's mount after the kill is refused on the mark" "$bres" refused
        [ "$bres" = admitted ] && umount_node "$B" bkill
        rsx 130 "$A" "timeout 120 $CHK_BIN -n $DEV > /tmp/rsz_chkk.txt 2>&1; echo CHK_RC=\$?; grep -a 'sb_inprogress' /tmp/rsz_chkk.txt | head -2; rm -f /tmp/rsz_chkk.txt" > "$OUT/chkkill.txt" 2>&1
        ck "chk_mxfs names the mark after the kill" "$(grep -ac 'sb_inprogress=1' "$OUT/chkkill.txt" | awk '{print ($1 > 0)}')" 1
        rsx 120 "$A" "timeout 110 $RESIZE -v $DEV 2>&1 | tail -4; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/resize_norr.txt" 2>&1
        ck "a rerun without -r refuses" "$( [ "$(field "$OUT/resize_norr.txt" RESIZE_RC)" = 1 ] && grep -qa 'run again with -r' "$OUT/resize_norr.txt" && echo 1 || echo 0)" 1
        rsx 120 "$A" "timeout 110 $RESIZE -r -v $DEV 2>&1 | tail -25; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/resize.txt" 2>&1
        ;;
    esac
    # the race's refused mounts are expected: the lap's fault scan starts after them
    MARK="RSZ-postexcl-$LABEL-$$"
    for n in "$A" "$B"; do rs 15 "$n" "echo '$MARK' > /dev/kmsg" > /dev/null; done
    if [ "${CONTROL:-0}" = 1 ]; then
        # the control: the defect reproduced or not is its whole verdict; the volume it leaves is not graded
        echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL excl=$EXCL control run_exclusion=$RX recheck=$RC exposed=$( [ $fails = 0 ] && echo 1 || echo 0 ) fails=$fails wall=$(el)s evidence=$OUT"
        exit $( [ $fails = 0 ] && echo 0 || echo 1 )
    fi
fi
# STOP=<stage> (TEST ONLY): the grow first runs stopped at that stage (RESIZE_MXFS_TEST_STOP), as an interruption would
# leave it; the kernel must then refuse to mount the volume on the in-progress mark, and chk_mxfs -n must call it
# unclean naming sb_inprogress.  The grow below is then the rerun that must finish it, graded as every lap is.
if [ -n "${STOP:-}" ]; then
    rsx 120 "$A" "timeout 110 env RESIZE_MXFS_TEST_STOP=$STOP $RESIZE -v $DEV 2>&1 | tail -25; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/stopped.txt" 2>&1
    capture_require "$OUT/stopped.txt" '^RESIZE_RC=' "the stopped resize on $A"
    ck "the stopped run exits 3 at its stop ($STOP)" "$(field "$OUT/stopped.txt" RESIZE_RC)" 3
    ms=0
    mount_node "$A" a0stop && ms=1
    echo "STAGE stopped at $STOP: rc=$(field "$OUT/stopped.txt" RESIZE_RC); mount on $A $( [ "$ms" = 1 ] && echo SUCCEEDED || echo refused) ($(grep -aoE 'Offline file system operation in progress|[Cc]orruption|Structure needs cleaning' "$OUT/win_a0stop.txt" | sort -u | tr '\n' ' '))"
    ck "the stopped volume's mount is refused" "$ms" 0
    ck "the refusal names the in-progress mark" "$(grep -ac 'Offline file system operation in progress' "$OUT/win_a0stop.txt" | awk '{print ($1 > 0)}')" 1
    [ "$ms" = 1 ] && umount_node "$A" a0stop
    rsx 130 "$A" "timeout 120 $CHK_BIN -n $DEV > /tmp/rsz_chkstop.txt 2>&1; echo CHK_RC=\$?; grep -a 'sb_inprogress' /tmp/rsz_chkstop.txt | head -2; rm -f /tmp/rsz_chkstop.txt" > "$OUT/chkstop.txt" 2>&1
    capture_require "$OUT/chkstop.txt" '^CHK_RC=' "the chk_mxfs of the stopped volume on $A"
    ck "chk_mxfs -n of the stopped volume is not clean" "$( [ "$(field "$OUT/chkstop.txt" CHK_RC)" != 0 ] && echo 1 || echo 0)" 1
    ck "chk_mxfs names sb_inprogress" "$(grep -ac 'sb_inprogress=1' "$OUT/chkstop.txt" | awk '{print ($1 > 0)}')" 1
    # the refused mount's lines are expected: the lap's fault scan starts after it
    MARK="RSZ-poststop-$LABEL-$$"
    for n in "$A" "$B"; do rs 15 "$n" "echo '$MARK' > /dev/kmsg" > /dev/null; done
fi
[ -z "$EXCL" ] && rsx 120 "$A" "timeout 110 ${RESIZE_ENV:+env $RESIZE_ENV }$RESIZE ${STOP:+-r} -v $DEV 2>&1 | tail -25; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/resize.txt" 2>&1
capture_require "$OUT/resize.txt" '^RESIZE_RC=' "the resize on $A"
geom_into after
if [ -n "$CRAFT" ]; then
    agbt_check resized; ck "after the resize: the old last AG's two-level trees check whole" "$?" 0
    case $CRAFT in
        append) ck "append: the extension is the AG's last record on its own" "$(grep -ac "last=\[$LASTLEN,$AG)" "$OUT/agbt_resized.txt")" 1 ;;
        merge|front|cross) ck "$CRAFT: the AG's last free extent runs to its new end" "$(grep -acE "last=\[[0-9]+,$AG\)" "$OUT/agbt_resized.txt")" 1 ;;
    esac
fi
echo "STAGE resize rc=$(field "$OUT/resize.txt" RESIZE_RC): dblocks $OLD_DB -> $G_DB agcount $OLD_AC -> $G_AC | $(grep -aE 'Extending AG|Repairing AG|free extent|extended from' "$OUT/resize.txt" | tr '\n' '|' | cut -c1-300)"
# a grow that did not happen is the instrument's failure, not a verdict (lapq_env1 lap 11)
[ "$G_DB" -gt "$OLD_DB" ] || abort grow "the volume did not grow (dblocks $OLD_DB -> $G_DB, resize rc $(field "$OUT/resize.txt" RESIZE_RC): $(tail -3 "$OUT/resize.txt" | tr '\n' ' '))"
ck "resize rc" "$(field "$OUT/resize.txt" RESIZE_RC)" 0
ck "dblocks as the kernel's growfs would make it" "$G_DB" "$WANT_DB"
ck "agcount as the kernel's growfs would make it" "$G_AC" "$WANT_AC"
if [ -n "$SBKEEP" ]; then
    SECALLOW=rootino,rbmino,rsumino,icount,ifree,inprogress,crc,mxfs_owner,mxfs_gen
    sb_cap p_post 0; sb_cap s1_post 1
    $SFD diff "$OUT/sb_p_pre.bin" "$OUT/sb_p_post.bin" --allow dblocks,agcount,fdblocks,crc,mxfs_gen > "$OUT/sbdiff_p.txt"; sp=$?
    $SFD diff "$OUT/sb_p_post.bin" "$OUT/sb_s1_post.bin" --allow "$SECALLOW" > "$OUT/sbdiff_s1.txt"; ss1=$?
    $SFD diff "$OUT/sb_s1_pre.bin" "$OUT/sb_s1_post.bin" > "$OUT/sbdiff_s1_prepost.txt"
    echo "STAGE sbkeep primary: $(tail -1 "$OUT/sbdiff_p.txt")"
    echo "STAGE sbkeep AG 1 secondary vs primary: $(tail -1 "$OUT/sbdiff_s1.txt")"
    ck "sbkeep: the primary changed only in the grow's own fields" "$sp" 0
    ck "sbkeep: AG 1's secondary is the primary but for a secondary's own fields" "$ss1" 0
    if [ "$G_AC" -gt "$OLD_AC" ]; then
        sb_cap sn_post $(( G_AC - 1 ))
        $SFD diff "$OUT/sb_p_post.bin" "$OUT/sb_sn_post.bin" --allow "$SECALLOW,fdblocks" > "$OUT/sbdiff_sn.txt"; ssn=$?
        echo "STAGE sbkeep AG $(( G_AC - 1 )) (new) secondary vs primary: $(tail -1 "$OUT/sbdiff_sn.txt")"
        ck "sbkeep: the new last AG's secondary is the primary but for a secondary's own fields" "$ssn" 0
    fi
    # bracketed: an empty label is the defect, a value ck must judge, not an empty measurement
    ck "sbkeep: the label after the grow" "[$($SFD show "$OUT/sb_p_post.bin" fname | sed -n 's/.*text=//p')]" "[$SBLABEL]"
    ck "sbkeep: sb_lsn after the grow as before it" "$(sb_field p_post lsn)" "$SB_LSN0"
fi

# ---- REPAIR_WITH (the way back for a volume an earlier resize_mxfs grew): the grown volume's refused mount is
# recorded, then REPAIR_WITH runs on the same device with no growth, and everything below is graded on the volume it
# leaves (the files written before the grow included)
ma=0; mb=0
if [ -n "${REPAIR_WITH:-}" ]; then
    mount_node "$A" a1pre && ma=1
    echo "STAGE before the repair: mount on $A $( [ "$ma" = 1 ] && echo succeeded || echo refused) ($MOUNT_FAULTS fault line(s): $(grep -aoE 'xfs_validate_ag_length|Structure needs cleaning|Metadata corruption' "$OUT/win_a1pre.txt" | sort -u | tr '\n' ' '))"
    ck "the grown volume's mount is refused before the repair (the defect)" "$ma" 0
    [ "$ma" = 1 ] && { umount_node "$A" a1pre; ma=0; }
    rsx 120 "$A" "timeout 110 $REPAIR_WITH -v $DEV 2>&1 | tail -15; echo RESIZE_RC=\${PIPESTATUS[0]}" > "$OUT/repair.txt" 2>&1
    capture_require "$OUT/repair.txt" '^RESIZE_RC=' "the repair on $A"
    echo "STAGE repair rc=$(field "$OUT/repair.txt" RESIZE_RC): $(grep -aE 'Repairing AG|extended from' "$OUT/repair.txt" | tr '\n' '|' | cut -c1-240)"
    ck "the repair rc" "$(field "$OUT/repair.txt" RESIZE_RC)" 0
    ck "the repair extended a short AG" "$(grep -ac 'Repairing AG [0-9]*: ' "$OUT/repair.txt")" 1
    # the refused mount's corruption lines are the defect, expected: the lap's fault scan starts after the repair
    MARK="RSZ-postrepair-$LABEL-$$"
    for n in "$A" "$B"; do rs 15 "$n" "echo '$MARK' > /dev/kmsg" > /dev/null; done
fi

# ---- after: both mount, everything reads back, new files past the old end
mount_node "$A" a1 && ma=1
ck "mount after resize on $A" "$ma" 1
ck "a1: no fault line" "$MOUNT_FAULTS" 0
if [ "$ma" = 1 ]; then
    mount_node "$B" b1 && mb=1
    ck "mount after resize on $B" "$mb" 1
    ck "b1: no fault line" "$MOUNT_FAULTS" 0
fi
if [ "$ma" = 1 ] && [ "$mb" = 1 ]; then
    both_fv v1 350 verify rg
    for n in "$A" "$B"; do
        ck "old files read back whole on $n (bad)" "$(field "$OUT/fv_v1_$n.txt" bad)" 0
        ck "old files read back on $n (errors)" "$(field "$OUT/fv_v1_$n.txt" errors)" 0
    done
    # fill 85% of the free space, or past the old volume's capacity by 64 MiB when that is more, never past 97%
    read -r FREE USED_NOW <<<"$(rs 20 "$A" "stat -f -c '%a %b %f %S' $MNT" | awk '{print $1 * $4, ($2 - $3) * $4}')"
    FILL=$(awk -v f="${FREE:-0}" -v u="${USED_NOW:-0}" -v ob="${OLD_FB:-0}" 'BEGIN {
        t = f * 0.85; past = ob * 4096 - u + 67108864; if (past > t) t = past; if (t > f * 0.97) t = f * 0.97
        printf "%d\n", t / 2 }')
    echo "STAGE after the grow: free=${FREE:-?} used=${USED_NOW:-?} bytes, old capacity ${OLD_FB:-?} blocks; each node fills $FILL"
    both_fv post 160 fill rg post_@N@ "$FILL"
    for n in "$A" "$B"; do ck "post-grow fill on $n: no error" "$(field "$OUT/fv_post_$n.txt" errors)" 0; done
    for n in "$A" "$B"; do rs 60 "$n" "sync -f $MNT/rg" > /dev/null; done
    both_fv v2 350 verify rg
    # past the old end, by counting: the files' data alone (every byte verified below, in 4 KiB blocks) against the
    # old volume's statvfs capacity -- more blocks than the old volume had means some lie in the new space.  Not a
    # statfs of used blocks: on a cluster mount one node's counters do not see the other's allocations (lapq_rgd3/
    # lapq_rgk3 shape d read A's own half), and the comparison in parentheses (a bare '>' in awk's print redirects).
    USED_END=$(awk -v b="$(field "$OUT/fv_v2_$A.txt" bytes)" -v ob="${OLD_FB:-0}" 'BEGIN { print ((b / 4096 > ob) ? 1 : 0) }')
    if [ "$SHAPE" = c ]; then
        # shape c grows by a few blocks inside the last AG's gap: the fill cannot be told apart from the old space
        echo "STAGE shape c: past-the-old-end not graded (the growth is $(( G_DB - OLD_DB )) block(s))"
    else
        ck "the files' data takes more blocks than the old volume held (past its old end)" "${USED_END:-0}" 1
    fi
    for n in "$A" "$B"; do
        ck "every file reads back whole on $n (bad)" "$(field "$OUT/fv_v2_$n.txt" bad)" 0
        ck "every file reads back on $n (errors)" "$(field "$OUT/fv_v2_$n.txt" errors)" 0
    done
    ck "both nodes read the same files" "$(field "$OUT/fv_v2_$A.txt" files)" "$(field "$OUT/fv_v2_$B.txt" files)"
    umount_node "$B" b1; ck "unmount $B" "$UM_RC" 0
fi
[ "$ma" = 1 ] && { umount_node "$A" a1; ck "unmount $A" "$UM_RC" 0; }
if [ -n "$SBKEEP" ]; then
    sb_cap p_end 0
    echo "STAGE sbkeep after the post-grow mounts: lsn=$(sb_field p_end lsn) label=[$($SFD show "$OUT/sb_p_end.bin" fname | sed -n 's/.*text=//p')]"
    ck "sbkeep: the label after the post-grow mounts and unmounts" "[$($SFD show "$OUT/sb_p_end.bin" fname | sed -n 's/.*text=//p')]" "[$SBLABEL]"
fi
rsx 130 "$A" "timeout 120 $CHK_BIN -n $DEV > /tmp/rsz_chk.txt 2>&1; echo CHK_RC=\$?; grep -a 'ERROR' /tmp/rsz_chk.txt | head -5; tail -3 /tmp/rsz_chk.txt; rm -f /tmp/rsz_chk.txt" > "$OUT/chk.txt" 2>&1
capture_require "$OUT/chk.txt" '^CHK_RC=' "the cold chk_mxfs on $A"
ck "cold chk_mxfs -n" "$(field "$OUT/chk.txt" CHK_RC)" 0
if [ -n "$CRAFT" ]; then
    # the trees again after the kernel's allocator filled through them and the volume was unmounted cleanly; they
    # may have changed shape (a split, a join), so only their consistency is graded
    rsx 120 "$A" "timeout 110 python3 /src/$TREE/tests/agbt_tool.py check $DEV $(( OLD_AC - 1 )) 2>&1" > "$OUT/agbt_final.txt" 2>&1
    echo "STAGE agbt final: $(grep -a '^AGBT' "$OUT/agbt_final.txt" | tail -1 | cut -c1-200)"
    ck "after the fill and the unmount: the old last AG's trees check whole" "$(grep -ac '^AGBT OK ' "$OUT/agbt_final.txt")" 1
fi
# the whole lap's kernel log on both nodes, from the mark
kf=0
for n in "$A" "$B"; do
    window_into "$OUT/kmsg_$n.txt" "$n" 40 "$MARK"
    c=$(grep -acE "$FAULTRX" "$OUT/kmsg_$n.txt"); kf=$((kf + c))
    [ "$c" = 0 ] || grep -aE "$FAULTRX" "$OUT/kmsg_$n.txt" | head -3 | sed "s/^/  $n: /" | cut -c1-260
done
ck "no fault line in either node's kernel log of the lap" "$kf" 0
for n in "$A" "$B"; do rs 40 "$n" "timeout 30 dmsetup remove mxfsgrow; echo DM_REMOVE_RC=\$?" > "$OUT/dm_remove_$n.txt"; done
summary="shape=$SHAPE dblocks=$OLD_DB->$G_DB agcount=$OLD_AC->$G_AC want=$WANT_DB/$WANT_AC mounted=$ma/$mb pre=$(field "$OUT/fv_pre_$A.txt" bytes)+$(field "$OUT/fv_pre_$B.txt" bytes) post=$(field "$OUT/fv_post_$A.txt" bytes)+$(field "$OUT/fv_post_$B.txt" bytes) verify_bad=$(field "$OUT/fv_v2_$A.txt" bad)/$(field "$OUT/fv_v2_$B.txt" bad) chk_rc=$(field "$OUT/chk.txt" CHK_RC) kernel_faults=$kf"
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL $summary fails=$fails wall=$(el)s evidence=$OUT"
[ $fails = 0 ]
