#!/bin/bash
# resize_mxrz_mpath_check.sh <label> -- resize_mxfs's removal of a leftover short-lived (MXRZ) PR key that a
# MULTIPATHED host registered, so READ KEYS lists it once per path.
#
# Why: one PREEMPT AND ABORT removes every registration of a key, so a loop that preempts each READ KEYS entry gets
# RESERVATION CONFLICT on the key's second entry and refuses (review /mxfs/evidence/review_resize_r_final_code.txt F1:
# resize_mxfs.c rsz_clear_tool_keys and the stale-claim settle).  Step 4a of every non-dry run removes such a leftover
# before anything else, so the defect made EVERY run refuse while one stood.  tests/resize_grow_lap.sh cannot show it:
# its grow map (dm-linear) over a multipath map is a stacking the module refuses to mount on (ledger publish -95,
# lapq_rtf6 laps 8-9), so this check uses the multipath map itself and a volume with nothing to grow: step 4a runs
# before step 5's 'nothing to do', which is the run's end.
#
# Steps, on two pool nodes A and B at MXFS_CONFIG (default 2/disk/caw/mpath):
#   prep the pair, unmount both; format the LUN with the frozen tool set's mkfs (dirname CHK_BIN) and stamp it in
#   the run-exclusion format (chk_mxfs -U); on B register KEY (an MXRZ key) down EVERY path of B's multipath map
#   (sg_persist on each slave); on A read the keys (KEY must be listed once per B path, at least 2, else VACUOUS);
#   run RESIZE -v on A; read the keys again; chk_mxfs -n on A; remove anything left of KEY from B.
# Verdicts:
#   FIX (default): PASS when RESIZE printed KEY 'preempted', did not print 'could not be removed', ended at step 5's
#     'nothing to do' (rc 1), no MXRZ key is registered after it, and chk_mxfs -n is 0.
#   CONTROL=1 (RESIZE a binary from before the fix): PASS (= the defect reproduced) when RESIZE preempted KEY (its
#     first READ KEYS entry: one preempt removes every registration of it) and then refused with 'could not be
#     removed' (the second entry's preempt failed), rc 1.  KEY is then gone: the defect is the refusal, which every
#     run repeated while such a leftover stood (lapq_rtf7 line 2).
#   FIX step 5: on a volume with nothing to grow the run ends at 'is not larger than the current filesystem'.
# Env: RESIZE, CHK_BIN (node-visible), MXFS_CONFIG, MXFS_NODE_LIST / MXFS_POOL_NODES (2 nodes), CONTROL, KEY.
# Bound (derived): power-up 102 s (+ the host power lock, 240 s) + prep 300 + 2 unmounts 220 + format 150 + stamp 130
#   + key plant/reads 4 x 30 + resize 60 + chk 130 + cleanup 30 = 1482 s; queue line bound 1500 s.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
RESIZE=${RESIZE:-/src/$TREE/tools/resize_mxfs}
CHK_BIN=${CHK_BIN:-/src/$TREE/tools/chk_mxfs}
CONTROL=${CONTROL:-0}
KEY=${KEY:-0x4d58525a0000c0de}
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
IFS=, read -r -a ALL <<<"$MXFS_NODE_LIST"
[ "${#ALL[@]}" = 2 ] || { echo "RESULT: ABORT label=$LABEL stage=nodes MXFS_NODE_LIST names ${#ALL[@]} nodes, the check needs 2"; exit 2; }
A=${ALL[0]}; B=${ALL[1]}
export MXFS_CONFIG=${MXFS_CONFIG:-2/disk/caw/mpath}
MNT=/mnt/shared
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_mxrzmpath_$LABEL
mkdir -p "$OUT"
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
fails=0
ck() {  # <what> <got> <want>
    if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 got=$2 want=$3"; fails=$((fails + 1)); fi
}
KEYRX=$(printf '%s' "${KEY#0x}" | tr 'A-F' 'a-f')
echo "=== resize_mxrz_mpath_check label=$LABEL resize=$RESIZE ($(md5sum "$RESIZE" 2>/dev/null | cut -c1-12)) chk=$CHK_BIN control=$CONTROL key=$KEY config=$MXFS_CONFIG A=$A B=$B $(date -u +%FT%TZ) ==="
[ -x "$RESIZE" ] || abort args "RESIZE $RESIZE is not executable"
[ -x "$CHK_BIN" ] && [ -x "$(dirname "$CHK_BIN")/mkfs_mxfs" ] || abort args "CHK_BIN $CHK_BIN (and a mkfs_mxfs beside it) must be executable"
case "$MXFS_CONFIG" in */mpath) ;; *) abort args "MXFS_CONFIG $MXFS_CONFIG is not a multipath attachment" ;; esac

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" "$B" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A $B"
for n in "$A" "$B"; do ensure_src_or_abort "$n"; done
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
for n in "$A" "$B"; do
    l=$(rs 15 "$n" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
    [ -n "$l" ] || abort device "$n has no mxfs mount after the prep"
    case "$l" in /dev/mapper/*|/dev/dm-*) ;; *) abort device "$n mounts $l, not a multipath map" ;; esac
    printf -v "LUN_$n" '%s' "$l"
done
v="LUN_$A"; DEV_A=${!v}; v="LUN_$B"; DEV_B=${!v}
for n in "$B" "$A"; do
    rs 110 "$n" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?" > "$OUT/umount_$n.txt" 2>&1
    [ "$(field "$OUT/umount_$n.txt" UMOUNT_RC)" = 0 ] || abort umount "the unmount on $n: $(tail -1 "$OUT/umount_$n.txt")"
done
rs 15 "$A" "command -v sg_persist >/dev/null && echo SGP=1 || echo SGP=0" > "$OUT/sgp_a.txt" 2>&1
rs 15 "$B" "command -v sg_persist >/dev/null && echo SGP=1 || echo SGP=0" > "$OUT/sgp_b.txt" 2>&1
[ "$(field "$OUT/sgp_a.txt" SGP)" = 1 ] && [ "$(field "$OUT/sgp_b.txt" SGP)" = 1 ] || abort tools "sg_persist missing on a node"

# the frozen set's own mkfs, then the run-exclusion stamp every offline writer of this tree requires
rs 150 "$A" "MXFS_DEV=$DEV_A MXFS_LOG_SLICES=32 MXFS_MKFS_OPTS='' MXFS_TOOLS_DIR=$(dirname "$CHK_BIN") MXFS_REPO=/src/$TREE bash /src/$TREE/tests/setup/prep_fs.sh 2>&1 | tail -3" > "$OUT/format.txt" 2>&1
grep -qa '^FS_PREP_OK' "$OUT/format.txt" || abort format "the format on $A: $(tail -2 "$OUT/format.txt" | tr '\n' ' ')"
rs 130 "$A" "timeout 120 $CHK_BIN -U $DEV_A 2>&1 | tail -3; echo CHKU_RC=\${PIPESTATUS[0]}" > "$OUT/chkU.txt" 2>&1
[ "$(field "$OUT/chkU.txt" CHKU_RC)" = 0 ] || abort format "chk_mxfs -U on $A: $(tail -3 "$OUT/chkU.txt" | tr '\n' ' ')"

readkeys() {  # <node> <dev> <tag>
    rs 30 "$1" "timeout 20 sg_persist --in -k -d $2 2>&1; echo READ_RC=\$?" > "$OUT/keys_$3.txt" 2>&1
}
# KEY down every path of B's map: the registration a multipathed host's interrupted run would leave
rs 30 "$B" "d=\$(basename \$(readlink -f $DEV_B)); np=0; nok=0; for s in /sys/block/\$d/slaves/*; do np=\$((np+1)); timeout 10 sg_persist --out --register --param-sark=$KEY -d /dev/\$(basename \$s) >/dev/null 2>&1 && nok=\$((nok+1)); done; echo PATHS=\$np REGISTERED=\$nok" > "$OUT/plant.txt" 2>&1
np=$(field "$OUT/plant.txt" PATHS); nok=$(field "$OUT/plant.txt" REGISTERED)
cleanup() {
    rs 30 "$B" "d=\$(basename \$(readlink -f $DEV_B)); for s in /sys/block/\$d/slaves/*; do timeout 10 sg_persist --out --register --param-rk=$KEY --param-sark=0 -d /dev/\$(basename \$s) >/dev/null 2>&1; done; timeout 20 sg_persist --in -k -d $DEV_B 2>&1 | grep -aci '$KEYRX' | sed 's/^/LEFT_AFTER_CLEANUP=/'" > "$OUT/cleanup.txt" 2>&1
}
trap cleanup EXIT
[ -n "$np" ] && [ "$np" -ge 2 ] && [ "$nok" = "$np" ] || abort plant "KEY not registered down every path of B's map: $(cat "$OUT/plant.txt" | tr '\n' ' ')"
readkeys "$A" "$DEV_A" before
nbefore=$(grep -aci "$KEYRX" "$OUT/keys_before.txt")
[ "$(field "$OUT/keys_before.txt" READ_RC)" = 0 ] && [ "$nbefore" -ge 2 ] || abort vacuous "A's READ KEYS lists KEY $nbefore time(s) (rc $(field "$OUT/keys_before.txt" READ_RC)); the duplicate the check needs is not there"
echo "KEY $KEY registered down $nok path(s) of B's map; A's READ KEYS lists it $nbefore time(s)"

rs 60 "$A" "timeout 50 $RESIZE -v $DEV_A > /tmp/rsz_mxrz.txt 2>&1; echo RESIZE_RC=\$?; cat /tmp/rsz_mxrz.txt; rm -f /tmp/rsz_mxrz.txt" > "$OUT/resize.txt" 2>&1
grep -qa '^RESIZE_RC=' "$OUT/resize.txt" || abort capture "no RESIZE_RC from the run on $A"
rrc=$(field "$OUT/resize.txt" RESIZE_RC)
readkeys "$A" "$DEV_A" after
nafter=$(grep -aci "$KEYRX" "$OUT/keys_after.txt")
nmxrz=$(grep -aci '0x4d58525a' "$OUT/keys_after.txt")
[ "$(field "$OUT/keys_after.txt" READ_RC)" = 0 ] || abort capture "A's READ KEYS after the run failed"
rs 140 "$A" "timeout 130 $CHK_BIN -n $DEV_A > /tmp/chk_mxrz.txt 2>&1; echo CHK_RC=\$?; tail -5 /tmp/chk_mxrz.txt; rm -f /tmp/chk_mxrz.txt" > "$OUT/chk.txt" 2>&1
crc=$(field "$OUT/chk.txt" CHK_RC)
grep -a 'preempted\|could not be removed\|nothing to do\|refused\|let go' "$OUT/resize.txt" | cut -c1-240 | sed 's/^/  resize: /'

if [ "$CONTROL" = 1 ]; then
    # the defect's signature: the first entry's preempt removed KEY (every registration of it), the second entry's
    # preempt then failed and the run refused -- as every run would while such a leftover stood
    ck "the first preempt removed KEY" "$(grep -aqi "${KEYRX}.*preempted" "$OUT/resize.txt" && echo 1 || echo 0)" 1
    ck "the run then refused: the leftover key could not be removed" "$(grep -qa 'could not be removed' "$OUT/resize.txt" && echo 1 || echo 0)" 1
    ck "the run ended rc 1" "$rrc" 1
else
    ck "the run preempted KEY" "$(grep -aqi "${KEYRX}.*preempted" "$OUT/resize.txt" && echo 1 || echo 0)" 1
    ck "the run did not refuse on the leftover" "$(grep -qa 'could not be removed' "$OUT/resize.txt" && echo 0 || echo 1)" 1
    # step 5 on a volume with nothing to grow: 'is not larger than the current filesystem' (or 'nothing to do'),
    # both past step 4b, rc 1
    ck "the run reached step 5 (rc 1, nothing to grow)" "$([ "$rrc" = 1 ] && grep -qa 'not larger than the current filesystem\|nothing to do' "$OUT/resize.txt" && echo 1 || echo 0)" 1
    ck "no MXRZ key registered after the run" "$nmxrz" 0
    ck "chk_mxfs -n clean" "$crc" 0
fi
cleanup; trap - EXIT
echo "cleanup: $(tr '\n' ' ' < "$OUT/cleanup.txt")"
v=PASS; [ "$fails" = 0 ] || v=FAIL
echo "RESULT: $v label=$LABEL control=$CONTROL paths=$nok listed_before=$nbefore listed_after=$nafter mxrz_after=$nmxrz resize_rc=$rrc chk_rc=$crc fails=$fails evidence=$OUT"
[ "$v" = PASS ]
