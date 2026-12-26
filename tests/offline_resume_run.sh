#!/bin/bash
# tests/offline_resume_run.sh <label>
#
# Takes over a stopped offline run (resize_mxfs -r, or chk_mxfs -y -r) on the pool LUN of ONE pool node, with a
# frozen tool set, and records what the takeover did.
#
# WHY.  A lap that stops resize_mxfs or chk_mxfs mid-run (tests/offline_takeover_latewrite.sh) and fails before its
#   own takeover finishes leaves the pool LUN marked in progress, with the stopped run's key registered, and every
#   later prep on that node refuses on the mark (lapq_tka3 lap 5: mkfs_mxfs -f returned 1).  The way out a user has is
#   the takeover itself, so that is what this runs, and its output is evidence of the takeover on a real stopped run.
#
# THE RIG.  MXFS_POOL_NODES=V (the lap queue's #@pool line).  The pool LUN's multipath map on V, exactly one.
#
# STEPS.  V powered up; the tool set copied onto V's disk; the map found; the mark, keys and reservation read; the
#   dry run's geometry; the takeover (TOOL=resize: resize_mxfs -r -v; TOOL=chk: chk_mxfs -y -r -v); the mark, keys
#   and reservation read again; a cold chk_mxfs -n.
# READ.
#   PASS: the takeover ended 0 (resize) or 0/1 (chk), the mark is clear after it, no reservation and no run key
#     ('MXOR', 0x4d584f52...) left registered, chk_mxfs -n 0.  With TOOL=resize and the takeover preempt on (no
#     MXFS_OFF_TAKEOVER_PREEMPT=0 in the environment): the stopped run's key retired before the settle
#     (P-TAKEOVER-RETIRED) and no plain unregister of it ("the stopped run's run key (...) let go").
#   VACUOUS: the volume was not marked at the start (nothing to take over).
#   ABORT: an instrument or a precondition failed.
# Env: TOOLSET (required, scripts/freeze_tools.sh), TOOL=resize|chk (default resize).
# Bound (derived): power-up 102 (+240 host-load lock wait) + /src 60 + tool copy 40 + the map 20 + geometry 40 +
#   two sector and key reads 120 + the takeover 130 + chk -n 70 = 582 s (822 with the lock wait).
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
NODES=${MXFS_POOL_NODES:-${MXFS_NODE_LIST:-}}
V=${NODES%%,*}
[ -n "$V" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes one pool node needed (got '$NODES')"; exit 2; }
TOOLSET=${TOOLSET:?TOOLSET: the frozen tool set (/mxfs/evidence/tools/<label>)}
TOOL=${TOOL:-resize}
case "$TOOL" in chk|resize) ;; *) echo "RESULT: ABORT label=$LABEL stage=args TOOL must be chk or resize (got '$TOOL')"; exit 2 ;; esac
NT=/var/tmp/orr_tools_$LABEL
VTK=/var/tmp/orr_take_$LABEL.out
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_orr_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
READER="python3 /src/$TREE/tests/lib/offline_sector_read.py"
echo "=== offline_resume_run label=$LABEL tool=$TOOL V=$V toolset=$TOOLSET $(date -u +%FT%TZ) ==="
( cd "$TOOLSET" && md5sum chk_mxfs mkfs_mxfs resize_mxfs ) > "$OUT/tools.md5" 2>&1 || abort tools "no frozen tool set at $TOOLSET"

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$V" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $V"
ensure_src_or_abort "$V"
measure "$V" 40 "$OUT/tools_v.txt" '^PUSHED=0' "the tool set's copy onto $V" \
    "mkdir -p $NT && cp -f $TOOLSET/chk_mxfs $TOOLSET/mkfs_mxfs $TOOLSET/resize_mxfs $NT/ && sync && cd $NT && md5sum chk_mxfs mkfs_mxfs resize_mxfs | sed 's/^/  /'; echo PUSHED=\$?"
diff <(awk '{print $1, $2}' "$OUT/tools.md5") <(grep -a '^  ' "$OUT/tools_v.txt" | awk '{print $1, $2}') > /dev/null || abort tools "$V does not hold the frozen tool set ($NT)"
measure "$V" 20 "$OUT/map.txt" '^MAPS=' "the pool LUN's multipath map" \
    "n=0; for d in /sys/block/dm-*; do [ \"\$(cut -c1-6 \$d/dm/uuid 2>/dev/null)\" = mpath- ] || continue; n=\$((n+1)); echo MAP=/dev/mapper/\$(cat \$d/dm/name) PATHS=\$(ls \$d/slaves | wc -l); done; echo MAPS=\$n"
[ "$(field "$OUT/map.txt" MAPS)" = 1 ] || abort map "not exactly one multipath map on $V: $(tr '\n' ' ' < "$OUT/map.txt")"
DEV=$(field "$OUT/map.txt" MAP); NPATHS=$(field "$OUT/map.txt" PATHS)
measure "$V" 40 "$OUT/geom.txt" 'xfs_data_offset=' "the dry run's geometry" "timeout 30 $NT/resize_mxfs -n -v $DEV 2>&1; echo GEOM_RC=\$?"
OFF=$(sed -n 's/.*xfs_data_offset=\([0-9]*\).*/\1/p' "$OUT/geom.txt" | head -1)
LBSN=$(rs 15 "$V" "blockdev --getss $DEV" | tr -dc '0-9')
[ -n "$OFF" ] && [ -n "$LBSN" ] || abort geom "no xfs_data_offset or sector size"
state() {
    measure "$V" 30 "$OUT/sb_$1.txt" '^SB ip=[0-9]+ ' "the superblock sector ($1)" "timeout 20 $READER sb $DEV $OFF $LBSN"
    measure "$V" 30 "$OUT/keys_$1.txt" '^RESV ' "the LUN's keys ($1)" \
        "echo KEYS \$(sg_persist --in -k $DEV 2>&1 | tail -n +3 | tr '\n' ' '); echo RESV \$(sg_persist --in -r $DEV 2>&1 | tail -n +3 | tr '\n' ' ')"
}
state before
echo "STAGE before: dev=$DEV paths=$NPATHS sector=[$(grep -a '^SB ' "$OUT/sb_before.txt")] $(tr '\n' ' ' < "$OUT/keys_before.txt" | cut -c1-240)"
if [ "$(field "$OUT/sb_before.txt" ip)" = 0 ]; then
    echo "RESULT: VACUOUS label=$LABEL why=not-marked dev=$DEV evidence=$OUT"; exit 0
fi
TAKECMD="$NT/resize_mxfs -r -v $DEV"; [ "$TOOL" = chk ] && TAKECMD="$NT/chk_mxfs -y -r -v $DEV"
value_now_into trc "$V" 130 "$OUT/take_rc.txt" '^TAKE_RC=[0-9]+$' "the takeover ($TOOL)" \
    "timeout 120 $TAKECMD > $VTK 2>&1; echo TAKE_RC=\$?"
rs 20 "$V" "cat $VTK" > "$OUT/take.txt"
TRC=${trc#TAKE_RC=}
grep -aE '(P-RETIRE-CLASS|P-TAKEOVER|refused|preempted|let go|claimed|holding)' "$OUT/take.txt" | head -16 | sed 's/^/  takeover: /' | cut -c1-300
state after
value_now_into cn "$V" 70 "$OUT/chk_end.txt" '^CHK_RC=[0-9]+$' "the cold chk_mxfs -n" "timeout 60 $NT/chk_mxfs -n $DEV > /dev/null 2>&1; echo CHK_RC=\$?"
runkeys=$(grep -a '^KEYS ' "$OUT/keys_after.txt" | grep -aoc '0x4d584f52')
noresv=$(grep -ac 'NO reservation held' "$OUT/keys_after.txt")
retired=$(grep -ac 'P-TAKEOVER-RETIRED' "$OUT/take.txt")
plain=$(grep -ac "the stopped run's run key (0x[0-9a-f]*, this host's) let go" "$OUT/take.txt")
if [ "$TOOL" = resize ]; then
    ck "the resize takeover finished (rc 0)" "$TRC" 0
else
    ck "the chk takeover ended 0 or 1" "$( { [ "$TRC" = 0 ] || [ "$TRC" = 1 ]; } && echo 1 || echo 0)" 1
fi
ck "the mark is clear after it" "$(field "$OUT/sb_after.txt" ip)" 0
ck "no reservation is held afterwards" "$( [ "$noresv" -ge 1 ] && echo 1 || echo 0)" 1
ck "no run key is registered afterwards" "$runkeys" 0
ck "cold chk_mxfs -n" "${cn#CHK_RC=}" 0
if [ "$TOOL" = resize ] && [ -z "${MXFS_OFF_TAKEOVER_PREEMPT:-}" ]; then
    ck "resize: the stopped run's commands retired before the settle" "$( [ "$retired" -ge 1 ] && echo 1 || echo 0)" 1
    ck "resize: no plain unregister of the stopped run's key" "$plain" 0
fi
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fails=$fails tool=$TOOL dev=$DEV paths=$NPATHS take_rc=$TRC retired=$retired plain_unregister=$plain run_keys_after=$runkeys no_resv_after=$noresv sb_before=[$(grep -a '^SB ' "$OUT/sb_before.txt" | sed 's/^SB //')] sb_after=[$(grep -a '^SB ' "$OUT/sb_after.txt" | sed 's/^SB //')] chk_n=${cn#CHK_RC=} wall=$(el)s evidence=$OUT"
[ $fails = 0 ]; exit $?
