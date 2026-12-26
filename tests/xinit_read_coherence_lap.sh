#!/bin/bash
# tests/xinit_read_coherence_lap.sh <label>
#
# D-RESIZE-RUN-EXCLUSION-ASSUMES-COHERENT-READS-WHERE-FUA-IS-DECLARED-OFF: does a read WITHOUT the FUA bit, on one
# initiator, return another initiator's completed write?  The offline writers' run exclusion is a mark-then-look on
# both sides (tools/mxfs_offline.h; the module's post-claim recheck in pal/linux/xfs_super.c), and the module makes
# its recheck without FUA under fua_disable=1 (pal/linux/kern.c mxfs_pal_cdb_fua), the tools without it on a target
# that refuses the bit.  On a target that serves a plain read from a per-initiator cache, a look could miss the other
# side's mark or claim.  This measures it, on the pool LUN of MXFS_CONFIG (default 2/disk/caw/direct: the SCST pool).
#
# TWO POOL NODES A and B, the volume unmounted on both after the prep.  The block: the LUN's last logical block,
# its original contents read first (FUA) and written back at the end.  ROUNDS times in each direction (A writes, B
# reads; then B writes, A reads):
#   1. the reader warms the block: a plain READ(16) (any per-initiator cache now holds the old contents)
#   2. the writer writes a new pattern with WRITE(16) FUA (tools/fua_verify write), and it completes
#   3. the reader reads it three ways: READ(16) without FUA (fua_verify readplain), READ(16) with FUA (fua_verify read),
#      and an O_DIRECT bio read (dd iflag=direct: what the module's plain envelope and superblock reads are)
# Each read is graded against the pattern just written.  RESULT: PASS coherent (every read of every round returned
# the new pattern) | FAIL stale=<n> (a read returned older contents: the precondition does not hold on this target)
# | ABORT (an instrument failed).  Then chk_mxfs -n on the LUN (the block restored).
# Bound (derived): power-up 102 s (+ host lock 240, recorded) + prep 300 + 2 unmounts 2 x 110 + rounds: each round
#   5 ssh calls of under 1 s measured (rsx round trip on this rig ~0.3 s) -> ROUNDS(30) x 2 directions x 5 x 2 s =
#   600 s + restore/chk 130 + captures 60 = 1412 s.  Line bound 1412 s.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
ROUNDS=${ROUNDS:-30}
# WRITER=fua (default: WRITE(16) FUA, as the tools' marks) | plain (WRITE(16) without FUA: the module's writes under
# fua_disable=1, its slot claim among them, which the tools' FUA looks must see -- the direction the code review of
# the transport fix (/mxfs/evidence/review_transport_fix_code.txt F4) found unmeasured; the project's notes say a FUA
# read on the SCST rig can return the platter older than a cached plain write)
WRITER=${WRITER:-fua}
# | caw (COMPARE AND WRITE without FUA: the module's slot claim itself under fua_disable=1)
case "$WRITER" in fua) WOP=write ;; plain) WOP=writeplain ;; caw) WOP=cawplain ;;
    *) echo "RESULT: ABORT label=$LABEL stage=args WRITER is fua, plain or caw"; exit 2 ;; esac
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
A=${MXFS_NODE_LIST%%,*}; B=$(cut -d, -f2 <<<"$MXFS_NODE_LIST")
[ -n "$A" ] && [ -n "$B" ] && [ "$A" != "$B" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes needs two pool nodes"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-2/disk/caw/direct}
TOOLS=${MXFS_TOOLS_DIR:?MXFS_TOOLS_DIR: the frozen tools copy (fua_verify, chk_mxfs)}
MNT=/mnt/shared
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_xinit_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
FV=$TOOLS/fua_verify
echo "=== xinit_read_coherence_lap label=$LABEL config=$MXFS_CONFIG A=$A B=$B rounds=$ROUNDS $(date -u +%FT%TZ) ==="
[ -x "$FV" ] || abort tools "no fua_verify at $TOOLS"

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" "$B" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A $B"
ensure_src_or_abort "$A"; ensure_src_or_abort "$B"
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
for n in "$A" "$B"; do
    d=$(rs 15 "$n" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
    [ -n "$d" ] || abort device "$n has no mxfs mount after the prep"
    eval "DEV_${n//[^A-Za-z0-9]/_}=$d"
done
DA=$(eval echo \$DEV_${A//[^A-Za-z0-9]/_}); DB=$(eval echo \$DEV_${B//[^A-Za-z0-9]/_})
# unmount B first, then A (the last unmount releases the reservation; no write of ours may meet a live mount)
for n in "$B" "$A"; do
    value_now_into urc "$n" 110 "$OUT/umount_$n.txt" '^UMOUNT_RC=[0-9]+$' "the unmount on $n" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
    [ "${urc#UMOUNT_RC=}" = 0 ] || abort umount "the unmount on $n failed"
done
measure "$A" 30 "$OUT/geom.txt" '^GEOM ' "the LUN geometry on $A" \
    "echo GEOM lbs=\$(blockdev --getss $DA) blocks=\$(( \$(blockdev --getsize64 $DA) / \$(blockdev --getss $DA) ))"
LBS=$(field "$OUT/geom.txt" lbs); NBLK=$(field "$OUT/geom.txt" blocks); LBA=$((NBLK - 1))
[ -n "$LBS" ] && [ "$NBLK" -gt 0 ] 2>/dev/null || abort geom "no geometry: $(cat "$OUT/geom.txt")"
measure "$A" 30 "$OUT/save.txt" '^SAVE_RC=' "saving the block on $A" \
    "timeout 20 dd if=$DA of=/tmp/xinit_saved.blk bs=$LBS skip=$LBA count=1 iflag=direct status=none; echo SAVE_RC=\$? md5=\$(md5sum < /tmp/xinit_saved.blk | cut -c1-12)"
[ "$(field "$OUT/save.txt" SAVE_RC)" = 0 ] || abort save "saving the block failed"
echo "STAGE block lba=$LBA lbs=$LBS saved md5=$(field "$OUT/save.txt" md5)"

# POSITIVE CONTROL: the instrument must see a write the target has NOT got.  A writes a pattern through its own page
# cache and keeps the device open (a block device's last close writes its dirty pages out: lapq_xi1's dd did, and B
# saw it), so the write stays in A's cache while B reads: B's reads must still return the old contents.  Then A's
# holder closes it (the write goes out) and A syncs.
rs 10 "$A" "nohup timeout 20 python3 -c \"import os,time; fd=os.open('$DA', os.O_WRONLY); os.pwrite(fd, bytes([0xe9])*$LBS, $LBA*$LBS); open('/tmp/xinit_ctl_held','w').close(); time.sleep(12); os.close(fd)\" > /dev/null 2>&1 &" > /dev/null
measure "$A" 20 "$OUT/ctl_write.txt" '^CTLW_HELD=' "the held control write on $A" \
    "for i in 1 2 3 4 5 6 7 8 9 10; do [ -e /tmp/xinit_ctl_held ] && break; sleep 0.5; done; [ -e /tmp/xinit_ctl_held ]; echo CTLW_HELD=\$?; rm -f /tmp/xinit_ctl_held"
[ "$(field "$OUT/ctl_write.txt" CTLW_HELD)" = 0 ] || abort control "the control writer on $A never wrote"
rsx 30 "$B" "for m in readplain read; do timeout 15 $FV \$m $DB $LBA | sed -n 's/.* byte_at_64=\(0x..\).*/\1/p' | sed \"s/^/RD \$m /\"; done" > "$OUT/ctl_read.txt" 2>&1
rs 40 "$A" "sleep 12; sync; timeout 20 blockdev --flushbufs $DA" > /dev/null
ctl_seen=$(grep -ac '^RD .* 0xe9' "$OUT/ctl_read.txt")
ctl_reads=$(grep -ac '^RD ' "$OUT/ctl_read.txt")
echo "STAGE control: B read $ctl_reads time(s) after A's unsynced write; saw it $ctl_seen time(s) (must be 0)"
[ "$ctl_reads" = 2 ] || abort control "the control reads on $B did not run: $(tail -2 "$OUT/ctl_read.txt" | tr '\n' ' ')"
ck "control: a write still in A's page cache is not seen by B (the instrument reads the target)" "$ctl_seen" 0

stale=0; reads=0
round() {  # <writer> <writer dev> <reader> <reader dev> <pattern hex> <tag>
    local w=$1 wd=$2 r=$3 rd=$4 p=$5 t=$6 got
    rsx 20 "$r" "timeout 15 $FV readplain $rd $LBA > /dev/null; echo WARM_RC=\$?" > "$OUT/$t.warm" 2>&1
    rsx 20 "$w" "timeout 15 $FV $WOP $wd $LBA $p; echo W_RC=\$?" > "$OUT/$t.write" 2>&1
    [ "$(field "$OUT/$t.write" W_RC)" = 0 ] || abort write "the write on $w ($t) failed: $(tail -2 "$OUT/$t.write" | tr '\n' ' ')"
    rsx 30 "$r" "for m in readplain read; do timeout 15 $FV \$m $rd $LBA | sed -n 's/.* byte_at_64=\(0x..\).*/\1/p' | sed \"s/^/RD \$m /\"; done; timeout 15 dd if=$rd bs=$LBS skip=$LBA count=1 iflag=direct status=none | od -An -tx1 -j100 -N1 | sed 's/^ */RD bio 0x/'" > "$OUT/$t.read" 2>&1
    for kind in readplain read bio; do
        got=$(grep -a "^RD $kind " "$OUT/$t.read" | awk '{print $3}' | head -1)
        [ -n "$got" ] || abort read "no $kind read on $r ($t): $(tail -3 "$OUT/$t.read" | tr '\n' ' ')"
        reads=$((reads + 1))
        if [ "$got" != "0x$p" ]; then
            stale=$((stale + 1)); echo "  STALE $t $kind on $r: got $got want 0x$p"
            eval "stale_$kind=\$(( \${stale_$kind:-0} + 1 ))"
        fi
    done
}
for i in $(seq 1 "$ROUNDS"); do
    pa=$(printf '%02x' $(( (i * 2) % 250 + 3 ))); pb=$(printf '%02x' $(( (i * 2 + 1) % 250 + 3 )))
    round "$A" "$DA" "$B" "$DB" "$pa" "r${i}_ab"
    round "$B" "$DB" "$A" "$DA" "$pb" "r${i}_ba"
done
echo "STAGE rounds=$ROUNDS reads=$reads stale=$stale wall=$(el)s"
rsx 30 "$A" "timeout 20 dd if=/tmp/xinit_saved.blk of=$DA bs=$LBS seek=$LBA count=1 oflag=direct conv=notrunc,fsync status=none; echo PUT_RC=\$?; rm -f /tmp/xinit_saved.blk" > "$OUT/restore.txt" 2>&1
[ "$(field "$OUT/restore.txt" PUT_RC)" = 0 ] || abort restore "restoring the block failed"
rsx 130 "$A" "timeout 120 $TOOLS/chk_mxfs -n $DA > /tmp/xinit_chk.txt 2>&1; echo CHK_RC=\$?; tail -2 /tmp/xinit_chk.txt" > "$OUT/chk.txt" 2>&1
capture_require "$OUT/chk.txt" '^CHK_RC=' "the cold chk_mxfs on $A"
ck "every read of every round returned the write just completed on the other initiator" "$stale" 0
ck "chk_mxfs -n after the block was restored" "$(field "$OUT/chk.txt" CHK_RC)" 0
echo "RESULT: $( [ $fails = 0 ] && echo 'PASS coherent' || echo "FAIL stale=$stale" ) writer=$WRITER stale_plain=${stale_readplain:-0} stale_fua=${stale_read:-0} stale_bio=${stale_bio:-0} reads=$reads rounds=$ROUNDS lbs=$LBS config=$MXFS_CONFIG fails=$fails wall=$(el)s label=$LABEL evidence=$OUT"
[ $fails = 0 ]
