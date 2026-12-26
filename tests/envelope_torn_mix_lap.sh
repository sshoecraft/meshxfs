#!/bin/bash
# tests/envelope_torn_mix_lap.sh <label>
#
# D-ENVELOPE-4K-WRITE-CAN-TEAR-ON-POWER-LOSS-AT-512-BYTE-LUNS: the torn-image table.  The record says a 4 KiB envelope
# write on a LUN with 512-byte logical blocks is eight sector writes, so a power loss may persist a mix of old and new
# sectors whose CRC fails (every mount and tool then refuses the volume) and which chk_mxfs's CRC repair would stamp
# valid.  A guest power cut does not tear a write on this rig (the target completes or drops the whole command), so
# the mixes are built directly: tests/envelope_torn_mix_node.sh takes each in-place envelope writer's envelope before
# and after (resize_mxfs step 11, mxfs_admin -c, mxfs_admin -O dirshard, chk_mxfs -U, chk_mxfs's CRC repair), writes
# every prefix and suffix sector mix onto the LUN with dd, and records the CRC, chk_mxfs -n, mxfs_admin -i,
# resize_mxfs -n and a mount for each (its header says how).
#
# ONE POOL NODE, MXFS_CONFIG (default 1/disk/caw/direct): prep, unmount, a fresh format on a device-mapper linear map
# over the first half of the pool LUN, the map grown to the whole LUN (so resize_mxfs has a grown device to write the
# envelope for), the module loaded by one mount through tests/setup/prep_node.sh and unmounted, then the node script.
# The tools are the frozen copy MXFS_TOOLS_DIR names (built from the tree by the caller; never the tree's tools/ while
# other workers edit them), on a path the node reads alike.
#
# GRADE.  For every writer: its envelope changed (ENVDIFF nbytes > 0, else the writer measured nothing: ABORT); the
# sectors it changed; 16 MIX lines; every mix byte-identical to PRE or POST (class OTHER is a torn state: FAIL); and
# every mix's CRC / chk_mxfs / mxfs_admin / resize_mxfs -n / mount / unmount / refusal result equal to that of the
# reference of its class (prefix k=0 is PRE itself, k=8 POST itself): a mix that behaves differently from the image it
# is byte-identical to would be a measurement fault, and is reported as FAIL with the line.  Then resize_mxfs -r from
# PRE finished the run (rc 0, envelope = POST, chk_mxfs -n 0, mounted) and the final chk_mxfs -n is 0.
#   RESULT: PASS clean sectors=<writer:sectors,...>   no mix is a third state
#   RESULT: FAIL ...                                   a mix not identical to PRE or POST, or a mismatching result
#   RESULT: ABORT ...                                  an instrument failure
# Bound (derived): power-up 102 s + prep 300 + format 120 + first mount 180 + the node script + dm/captures 60.  The
#   node script, from lapq_et1 (2026-11-24, the whole lap 132 s): 80 mixes at most 1 s each, writers at most 11 s,
#   the resume under 1 s; doubled, with the control's 16 mixes and its repair arm: 96 x 2 + 6 x 22 + 2 x 2 = 328 s.
#   Line bound 1090 s.
# Beside the 16 written mixes, ENVSUBSETS classes all 256 subsets of the eight sector writes by their bytes (no
# write: a subset identical to PRE or POST behaves as the reference measured for it).  The positive CONTROL, a
# synthetic writer (tests/envelope_edit.py poke-reserved) whose change spans sectors 0 and 4, must yield third images
# that the mount refuses for their CRC: the proof that the instrument sees a tear when one exists.  CONTROL_REPAIR then
# hands one such mix to chk_mxfs -a and mounts what it leaves (recorded, not graded: the repair arm).
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
NODE_BOUND=${NODE_BOUND:-328}
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
A=${MXFS_NODE_LIST%%,*}
[ -n "$A" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes no pool node"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-1/disk/caw/direct}
case "$MXFS_CONFIG" in */disk/*) TRANSPORT=caw ;; *) TRANSPORT=tcp ;; esac
TOOLS=${MXFS_TOOLS_DIR:?MXFS_TOOLS_DIR: the frozen tools copy}
MNT=/mnt/shared
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_envtorn_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
KO=/src/$TREE/mxfs.ko; KO_MD5=$(md5sum mxfs.ko | awk '{print $1}')
if [ -n "${MXFS_KO:-}" ] && [ -r "$MXFS_KO" ]; then KO=$MXFS_KO; KO_MD5=$(md5sum "$MXFS_KO" | awk '{print $1}'); fi
echo "=== envelope_torn_mix_lap label=$LABEL config=$MXFS_CONFIG A=$A tools=$TOOLS ko_md5=$KO_MD5 $(date -u +%FT%TZ) ==="
( cd "$TOOLS" && md5sum chk_mxfs mxfs_admin resize_mxfs mkfs_mxfs ) > "$OUT/tools.md5" 2>&1 || abort tools "no frozen tools at $TOOLS"
cat "$OUT/tools.md5"

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A"
ensure_src_or_abort "$A"
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
LUN=$(rs 15 "$A" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
[ -n "$LUN" ] || abort device "$A has no mxfs mount after the prep"
value_now_into urc "$A" 110 "$OUT/umount0.txt" '^UMOUNT_RC=[0-9]+$' "the unmount on $A" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
[ "${urc#UMOUNT_RC=}" = 0 ] || abort umount "the first unmount on $A failed"
measure "$A" 30 "$OUT/tools_seen.txt" '^TOOLS_SEEN=' "the frozen tools on $A" \
    "cd $TOOLS 2>/dev/null && md5sum chk_mxfs mxfs_admin resize_mxfs mkfs_mxfs | sed 's/^/  /'; echo TOOLS_SEEN=\$?"
[ "$(field "$OUT/tools_seen.txt" TOOLS_SEEN)" = 0 ] && diff <(awk '{print $1, $2}' "$OUT/tools.md5") \
    <(grep -a '^  ' "$OUT/tools_seen.txt" | awk '{print $1, $2}') > /dev/null || abort tools "$A does not read the frozen tools at $TOOLS alike"
# the volume on a map over the first half of the LUN, the map then grown to the whole LUN (as envelope_region_lap.sh's
# resize mode): every dmsetup on the lab VM only, each bounded by its own timeout
measure "$A" 60 "$OUT/dm_create.txt" '^DM_CREATE_RC=' "the half-size map on $A" \
    "timeout 30 dmsetup remove mxfstorn 2>/dev/null; sz=\$(blockdev --getsz $LUN); timeout 30 dmsetup create mxfstorn --table \"0 \$((sz / 2)) linear $LUN 0\"; echo DM_CREATE_RC=\$? sectors=\$((sz / 2)) of=\$sz lbs=\$(blockdev --getss $LUN)"
[ "$(field "$OUT/dm_create.txt" DM_CREATE_RC)" = 0 ] || abort dm "dmsetup create on $A failed: $(tail -1 "$OUT/dm_create.txt")"
LBS=$(field "$OUT/dm_create.txt" lbs)
DEV=/dev/mapper/mxfstorn
rsx 150 "$A" "MXFS_DEV=$DEV MXFS_LOG_SLICES=32 MXFS_TOOLS_DIR=$TOOLS MXFS_REPO=/src/$TREE bash /src/$TREE/tests/setup/prep_fs.sh 2>&1 | tail -3" > "$OUT/format.txt" 2>&1
capture_require "$OUT/format.txt" '^(FS_PREP_OK|FS_PREP_FAIL)' "the fresh format on $A"
grep -qa '^FS_PREP_OK' "$OUT/format.txt" || abort format "the fresh format on $A failed"
measure "$A" 80 "$OUT/dm_grow.txt" '^DM_GROW_RC=' "the map's growth on $A" \
    "sz=\$(blockdev --getsz $LUN); timeout 30 dmsetup reload mxfstorn --table \"0 \$sz linear $LUN 0\" && timeout 30 dmsetup resume mxfstorn; echo DM_GROW_RC=\$? now=\$(blockdev --getsz $DEV) of=\$sz"
[ "$(field "$OUT/dm_grow.txt" DM_GROW_RC)" = 0 ] || abort dm "dmsetup reload/resume on $A failed: $(tail -1 "$OUT/dm_grow.txt")"
# the module loaded by one ordinary mount, then unmounted: the node script mounts with mount(8) alone
rsx 200 "$A" "MXFS_DEV='$DEV' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_RETIRE_CONTRACT='' timeout 180 bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1; echo PREP_RC=\$?" > "$OUT/mount.txt"
capture_require "$OUT/mount.txt" '^NODE_PREP_(OK|FAIL)' "the first mount on $A"
grep -qa '^NODE_PREP_OK' "$OUT/mount.txt" || abort mount "the first mount on $A failed: $(grep -a NODE_PREP "$OUT/mount.txt" | tail -1)"
value_now_into urc "$A" 110 "$OUT/umount1.txt" '^UMOUNT_RC=[0-9]+$' "the unmount on $A" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
[ "${urc#UMOUNT_RC=}" = 0 ] || abort umount "the unmount after the first mount on $A failed"

NAME="torn-${LABEL//[^A-Za-z0-9._-]/-}"; NAME=${NAME:0:40}
echo "STAGE node script on $A dev=$DEV lbs=$LBS name=$NAME bound=${NODE_BOUND}s at $(el)s"
rsx "$NODE_BOUND" "$A" "DEV=$DEV T=$TOOLS REPO=/src/$TREE NAME=$NAME bash /src/$TREE/tests/envelope_torn_mix_node.sh 2>&1" > "$OUT/node.txt"
capture_require "$OUT/node.txt" '^NODE_DONE fails_to_run=[0-9]+' "the torn-mix node script on $A"
rs 40 "$A" "timeout 30 dmsetup remove mxfstorn; echo DM_REMOVE_RC=\$?" > "$OUT/dm_remove.txt"
N="$OUT/node.txt"
grep -aE '^(WRITER|ENVDIFF|ENVSUBSETS|RESUME|CONTROL_REPAIR|FINAL|INSTRUMENT)' "$N"
[ "$(sed -n 's/^NODE_DONE fails_to_run=\([0-9]*\).*/\1/p' "$N")" = 0 ] || abort instrument "the node script could not run every step: $(grep -a '^INSTRUMENT' "$N" | head -3 | tr '\n' ' ')"

secsum=""
for w in resize admin_c admin_O upgrade repair; do
    grep -qa "^WRITER w=$w " "$N" || abort writer "no WRITER line for $w"
    d=$(grep -a "^ENVDIFF w=$w " "$N" | head -1)
    [ -n "$d" ] || abort writer "no ENVDIFF for $w"
    nb=$(grep -aoE 'nbytes=[0-9]+' <<<"$d" | cut -d= -f2)
    [ "${nb:-0}" -gt 0 ] || abort writer "$w did not change the envelope ($d): it measured nothing"
    secs=$(grep -aoE 'sectors=[^ ]+' <<<"$d" | cut -d= -f2)
    secsum="$secsum$w:$secs,"
    echo "  INFO $w changed bytes $(grep -aoE 'bytes=[^ ]+' <<<"$d" | cut -d= -f2) in sector(s) $secs"
    ck "$w: of all 256 sector subsets none is a third image" \
        "$(grep -a "^ENVSUBSETS w=$w " "$N" | grep -oE 'other=[0-9]+' | head -1)" other=0
    ck "$w: 16 mixes judged" "$(grep -ac "^MIX w=$w " "$N")" 16
    ck "$w: no mix is a third state (class OTHER)" "$(grep -a "^MIX w=$w " "$N" | grep -c ' class=OTHER ')" 0
    # each mix's result must be its class's reference result, field for field
    sig() { sed -E 's/.* (crc_ok=[^ ]+ chk_rc=[^ ]+ admin_rc=[^ ]+ resizen_rc=[^ ]+ mount_rc=[^ ]+ umount_rc=[^ ]+ refused=[^ ]+) .*/\1/'; }
    pre=$(grep -a "^MIX w=$w kind=prefix k=0 " "$N" | sig)
    post=$(grep -a "^MIX w=$w kind=prefix k=8 " "$N" | sig)
    [ -n "$pre" ] && [ -n "$post" ] || abort grade "no reference lines for $w"
    echo "  INFO $w PRE  -> $pre"
    echo "  INFO $w POST -> $post"
    ck "$w: POST's CRC is valid" "$(grep -oE 'crc_ok=[01]' <<<"$post")" crc_ok=1
    bad=0
    while IFS= read -r l; do
        c=$(grep -oE ' class=[A-Z]+ ' <<<"$l" | tr -d ' ' | cut -d= -f2)
        s=$(sig <<<"$l")
        want=$pre; [ "$c" = POST ] && want=$post
        if [ "$s" != "$want" ]; then echo "  MISMATCH $l (want $want)"; bad=$((bad+1)); fi
    done < <(grep -a "^MIX w=$w " "$N")
    ck "$w: every mix behaves as the image it is byte-identical to" "$bad" 0
done
# the positive control (a synthetic writer whose change spans sectors 0 and 4): the instrument must see its tears
grep -qa '^WRITER w=control rc=0 ' "$N" || abort control "the control writer did not run: $(grep -a '^WRITER w=control' "$N")"
ck "control: its change spans sectors 0 and 4" "$(grep -a '^ENVDIFF w=control ' "$N" | grep -oE 'sectors=[^ ]+')" sectors=0,4
ck "control: 128 of the 256 subsets are third images" "$(grep -a '^ENVSUBSETS w=control ' "$N" | grep -oE ' other=[0-9]+' | tr -d ' ')" other=128
ck "control: no third image has a valid CRC" "$(grep -a '^ENVSUBSETS w=control ' "$N" | grep -oE 'other_crc_ok=[0-9]+')" other_crc_ok=0
ck "control: 16 mixes judged" "$(grep -ac '^MIX w=control ' "$N")" 16
ckge "control: the written mixes include third images" "$(grep -a '^MIX w=control ' "$N" | grep -c ' class=OTHER ')" 1
ck "control: every third image is refused by the mount for its CRC" \
    "$(grep -a '^MIX w=control ' "$N" | grep ' class=OTHER ' | grep -vc ' crc_ok=0 .* refused=P-ENVELOPE-REFUSED_reason=crc ')" 0
echo "  INFO control repair arm: $(grep -a '^CONTROL_REPAIR ' "$N" | cut -c1-400)"
# the repair arm is recorded, not graded; but a mount the harness itself got wrong (no -o cluster= for a named volume:
# lapq_et2) is no observation of what a mount does with a repaired mixed envelope
grep -a '^CONTROL_REPAIR ' "$N" | grep -q 'refused=CLUSTER-NAME' && abort control "the control repair arm's mount was not given the volume's cluster name"
ck "repair: the broken-CRC input is refused by the mount for its CRC" \
    "$(grep -a '^MIX w=repair kind=prefix k=0 ' "$N" | grep -oE 'refused=[^ ]+')" "refused=P-ENVELOPE-REFUSED_reason=crc"
ck "resize -r from PRE finished the run" "$(grep -a '^RESUME ' "$N" | grep -oE ' rc=[0-9]+' | head -1 | tr -d ' ')" "rc=0"
ck "resize -r left the envelope POST" "$(grep -a '^RESUME ' "$N" | grep -oE 'class=[A-Z]+')" class=POST
ck "resize -r: chk_mxfs -n clean" "$(grep -a '^RESUME ' "$N" | grep -oE 'chk_rc=[0-9]+')" chk_rc=0
ck "resize -r: mounted" "$(grep -a '^RESUME ' "$N" | grep -oE ' mount_rc=[0-9]+' | head -1 | tr -d ' ')" mount_rc=0
ck "final chk_mxfs -n clean" "$(grep -a '^FINAL ' "$N" | grep -oE 'chk_rc=[0-9]+')" chk_rc=0
mw=$(grep -a '^MIX ' "$N" | grep -oE 'wall=[0-9]+' | cut -d= -f2 | sort -n | tail -1)
echo "RESULT: $( [ $fails = 0 ] && echo 'PASS clean' || echo FAIL ) sectors=${secsum%,} lbs=$LBS mixes=$(grep -ac '^MIX ' "$N") max_mix_wall=${mw:-?}s fails=$fails wall=$(el)s label=$LABEL evidence=$OUT"
[ $fails = 0 ]
