#!/bin/bash
# tests/mkfs_latewrite_lap.sh <label>
#
# D-MKFS-REGION-WRITES-ON-MULTIPATH-CAN-BE-OVERTAKEN-BY-A-LATE-REQUEUED-COPY, on a real late execution (nothing
# injected): mkfs_mxfs -f runs on the multipath map while one path's frames are held DELAY_MS in a FIFO netem qdisc
# on the guest's NIC of that path (tests/dir_reuse_path_flap.sh's FLAP_MODE=delay).  dm-multipath fails the path at
# the NOP-Out timeout and requeues an ordinary write onto the other path, while the original's frames reach the target
# DELAY_MS after they were sent and execute there.  The format zeroes regions and then writes records over them (the
# TCP authority ledger's pages, the bootstrap record, the clean-table certificates), so a zeroing executed late
# erases a record the format already wrote, after the format said it was done.
#
# ONE POOL NODE on MXFS_CONFIG (default 1/disk/caw/mpath).  The lap: prep, unmount; the format started with two
# holds (MXFS_OFF_TEST_HOLD=HOLD_AT:HOLD_S,prerelease:PRE_S).  HOLD_AT (default 'disklock': the next writes zero
# the recovery manifests and the ledger, then write the ledger's pages, zero and write the bootstrap record, zero the
# slice lifecycle region) is only a mark: a watcher on the node puts the delay on CUT_NET's NIC (a or b) the moment
# that hold ends, so the format's next writes are in flight on the cut path while dm-multipath still uses it (the
# path fails at the NOP-Out timeout, a few seconds later, and what it carried is requeued).  The delay is kept
# DELAY_MS/1000 + 6 s (every held frame reaches the target before the qdisc goes: a qdisc removed earlier drops what
# it holds) and then removed.  'prerelease' holds the run after its last write and before it lets its PR key go:
# READ0, an md5 of every MiB of [0, xfs_data_offset) (every MXFS region) read with O_DIRECT, is taken there; the
# qdisc comes off during that hold, so the cut path is back before the run unregisters its key on every path (a run
# cannot let its key go on a path whose session is down, and lapq_mkl1's runs all stopped there).  READ1, after the
# format returns and SETTLE_S more: the same reads.  A MiB that differs is a write that landed after the format's
# last write.
#
# lapq_mkl1 (2026-12-03) cut at the START of an 8 s hold: the cut path's session failed during the hold, before any
# write was queued on it (its qdisc carried 434 bytes), so no lap exercised the cause; this shape cuts at the hold's
# end and takes READ0 before the release instead of after the return.
#
# lapq_mkl2 (2026-12-03) measured nothing, for three reasons this shape answers:
#   (1) READ0/READ1 hashed whole MiBs up to ceil(XOFF), so the last MiB held the primary superblock sector at XOFF,
#       whose run mark the format's own release clears after 'prerelease': every lap read one changed MiB that was
#       the format's legitimate last write.  The reads now hash exactly [0, XOFF) (the last MiB is a partial one).
#   (2) The map runs path_grouping_policy failover (tools/mpath_settings.sh): one path carries every I/O, and a fixed
#       CUT_NET a/b cut the idle path in five laps of eight.  CUT_NET=active cuts the path that is carrying the map's
#       I/O, found just before the format: the path whose read counter (tests/mpath/pathstate.sh) rises by a 256-read
#       O_DIRECT burst on the map.
#   (3) After the disklock hold the format writes each block once, so a late duplicate lands the same bytes and shows
#       nothing.  HOLD_AT=claimed cuts as the claim's last hold ends: the next writes are the stub and the envelope
#       invalidation at byte 0, which the format rewrites at 'committed', so a late invalidation executing after that
#       rewrite changes MiB 0 (and the volume no longer mounts).
#
# lapq_mkl3 (2026-12-03) showed what a lap must keep to be graded and attributed:
#   (4) its validity rule (the cut path's qdisc 'Sent' >= 4096 bytes) was wrong both ways: every lap sent 1570-1630
#       bytes, a lap whose cut caught only a READ included.  What rode the cut path is in the node's kernel log: the
#       write failed there after the session recovery timeout ('I/O error, dev sda, sector 106505 op 0x1:(WRITE)' in c1;
#       a READ in c2 and c4; a WRITE_ZEROES over the disklock region, zeros landing on zeros, in c3).  The lap now keeps
#       the node's kernel log from a mark set before the cut and prints the failed WRITE / WRITE_ZEROES commands of the
#       cut path's sd (failed_writes=op:lba,...): an ordinary write rode the cut path exactly when there is one.  A
#       passthrough command's failure is never printed there (the fix arm's stop line is its record), so a failed
#       ordinary write in a fix lap is a write that did not go the passthrough way.
#   (5) c1 changed MiB 52 -- journal slot 52's header, the sector of the failed write -- and chk_mxfs then found an
#       error, though the format writes that header once.  The lap now keeps READ0 and READ1 as raw images on the node
#       and prints, for each changed MiB, the sectors that differ and where else in READ0 the new bytes occur
#       (tests/mkfs_latewrite_diff.py; the images are removed after), names the region of each changed MiB from the
#       format's layout, says whether a changed sector lies in a failed write's span (attributed=), and keeps
#       chk_mxfs's whole output (chk_full.txt).
#
# Arms:
#   fix      the frozen tools (writes by SCSI passthrough).  PASS: the run reached 'prerelease' and READ1 == READ0
#            (exposed=no: no passthrough command failed on the cut path), or it stopped on a passthrough failure
#            ('outcome unknown') before 'prerelease' (exposed=yes); then the lap waits out the window (the stopped
#            run's own command can still execute at the target: D-RESIZE-STOPPED-RUN-QUEUED-WRITE-NOT-ABORTED's
#            hazard, kept out of this lap) and formats again with no cut, and that format must complete.  Either way
#            chk_mxfs -n exits 0 and the volume mounts.  A rerun refused 'registering this run's PR key ... (rc 24)'
#            is D-OFFLINE-RERUN-REFUSED-WHEN-A-STOPPED-RUNS-KEY-SURVIVES-ON-ONE-MULTIPATH-NEXUS: RESULT BLOCKED, not
#            graded here.  A failed ordinary write on the cut path in a fix lap is a FAIL.
#   control  MKFS_MXFS_SG_WRITES=0, the ordinary writes.  The run must reach 'prerelease'.  READ1 != READ0: 'PASS
#            reproduced' (the defect: a write landed after the format's last write) with valid= (an ordinary write
#            failed on the cut path) and attributed= (a changed sector lies in that write's span) for the queue to
#            grade.  READ1 == READ0: VACUOUS, valid=yes (a write rode the cut path and landed nothing new) or valid=no
#            (no ordinary write rode it).
# RESULT: PASS | FAIL | VACUOUS | BLOCKED | ABORT (an instrument failed).
# Bound (derived; walls from tests/resize_latewrite_lap.sh's lapq_lw3 laps and lapq_mkl1's laps, the format's writes
#   9 s after its first hold): power-up 102 s (+ host lock 240) + prep 300 + the held format HOLD_S 2 + writes 30 +
#   PRE_S 40 + release 10 = 82 (the window and READ0 run inside the prerelease hold) + a second format and its window
#   66 + reads 3 x 15 + SETTLE_S 10 + chk 2 x 11 + mount 180 + dm and captures 60 = 1107 s, + the raw images and their
#   diff 40 (311 MiB written twice to the node's disk, one python pass) = 1147 s.  Line bound 1147 s.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
ARM=${ARM:-fix}
case "$ARM" in fix|control) ;; *) echo "RESULT: ABORT label=$LABEL stage=args ARM is fix or control"; exit 2 ;; esac
CUT_NET=${CUT_NET:-a}
case "$CUT_NET" in a|b|active) ;; *) echo "RESULT: ABORT label=$LABEL stage=args CUT_NET is a, b or active"; exit 2 ;; esac
DELAY_MS=${DELAY_MS:-20000}
HOLD_AT=${HOLD_AT:-disklock}
HOLD_S=${HOLD_S:-2}
PRE_S=${PRE_S:-40}
SETTLE_S=${SETTLE_S:-10}
# how often the watcher on the node looks for the hold's end; the cut lands within one look of it
WATCH_POLL_S=${WATCH_POLL_S:-0.05}
WIN_S=$(( DELAY_MS / 1000 + 6 ))
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
A=${MXFS_NODE_LIST%%,*}
[ -n "$A" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes no pool node"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-1/disk/caw/mpath}
case "$MXFS_CONFIG" in */disk/*) TRANSPORT=caw ;; *) TRANSPORT=tcp ;; esac
case "$MXFS_CONFIG" in */mpath*) ;; *) echo "RESULT: ABORT label=$LABEL stage=args $MXFS_CONFIG has no multipath map"; exit 2 ;; esac
TOOLS=${MXFS_TOOLS_DIR:?MXFS_TOOLS_DIR: the frozen tools copy}
MNT=/mnt/shared
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_mkfslw_${ARM}_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=$1 evidence=$OUT"; exit 2; }
KO=/src/$TREE/mxfs.ko; KO_MD5=$(md5sum mxfs.ko | awk '{print $1}')
if [ -n "${MXFS_KO:-}" ] && [ -r "$MXFS_KO" ]; then KO=$MXFS_KO; KO_MD5=$(md5sum "$MXFS_KO" | awk '{print $1}'); fi
ED="python3 /src/$TREE/tests/envelope_edit.py"
SGENV=""; [ "$ARM" = control ] && SGENV="MKFS_MXFS_SG_WRITES=0"
echo "=== mkfs_latewrite_lap label=$LABEL arm=$ARM config=$MXFS_CONFIG A=$A cut=$CUT_NET delay_ms=$DELAY_MS hold_at=$HOLD_AT watch_poll_s=$WATCH_POLL_S tools=$TOOLS ko_md5=$KO_MD5 $(date -u +%FT%TZ) ==="

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A"
ensure_src_or_abort "$A"
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
LUN=$(rs 15 "$A" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
[ -n "$LUN" ] || abort device "$A has no mxfs mount after the prep"
case "$LUN" in /dev/mapper/*|/dev/dm-*) ;; *) abort device "the volume on $A is $LUN, not a multipath map: not this lap's configuration" ;; esac
value_now_into urc "$A" 110 "$OUT/umount0.txt" '^UMOUNT_RC=[0-9]+$' "the unmount on $A" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
[ "${urc#UMOUNT_RC=}" = 0 ] || abort umount "the first unmount on $A failed"
if [ "$CUT_NET" = active ]; then
    # the path carrying the map's I/O: the one whose completed-read counter rises by a 256-read O_DIRECT burst (the
    # idle path sees at most its checker's reads); its session's bound NIC is the one to cut
    pathrows() { sed -n 's/^PATH sd=\([^ ]*\) portal=[^ ]* nic=\([^ ]*\) .* reads=\([0-9]*\) writes=.*/\1 \2 \3/p' "$1" | sort; }
    measure "$A" 20 "$OUT/active0.txt" '^PATH ' "the map's paths on $A before the read burst" "sh /src/$TREE/tests/mpath/pathstate.sh $LUN"
    value_now_into ddrc "$A" 40 "$OUT/active_dd.txt" '^DD_RC=[0-9]+$' "the read burst on $A" "timeout 30 dd if=$LUN of=/dev/null bs=4k count=256 iflag=direct status=none; echo DD_RC=\$?"
    [ "${ddrc#DD_RC=}" = 0 ] || abort nic "the read burst on $A failed"
    measure "$A" 20 "$OUT/active1.txt" '^PATH ' "the map's paths on $A after the read burst" "sh /src/$TREE/tests/mpath/pathstate.sh $LUN"
    join <(pathrows "$OUT/active0.txt") <(pathrows "$OUT/active1.txt") | awk '{print $1, $4, $5 - $3}' > "$OUT/active_delta.txt"
    act=$(awk '$3 >= 128' "$OUT/active_delta.txt")
    [ "$(printf '%s' "$act" | grep -c .)" = 1 ] || abort nic "not exactly one path carried the read burst on $A: $(tr '\n' ';' < "$OUT/active_delta.txt")"
    NIC=$(awk '{print $2}' <<<"$act")
    case "$NIC" in ''|unbound|'?') abort nic "the active path on $A ($act) has no bound NIC to cut" ;; esac
    echo "  ACTIVE path on $A: $(awk '{print $1 " nic=" $2 " burst_reads=" $3}' <<<"$act") (all: $(tr '\n' ';' < "$OUT/active_delta.txt"))"
else
    # the cut path's NIC on the node, from the SAN network's MAC (scripts/san_net.sh, as dir_reuse_path_flap.sh finds it)
    MAC=$(timeout 30 scripts/san_net.sh mac "$A" "$CUT_NET" 2>/dev/null | tr -d '\r\n' | tr 'A-F' 'a-f')
    NIC=$(rs 20 "$A" "ip -o link" | awk -v m="$MAC" 'tolower($0) ~ m { sub(":$", "", $2); print $2; exit }')
    [ -n "$MAC" ] && [ -n "$NIC" ] || abort nic "no NIC on $A for SAN network $CUT_NET (mac=[$MAC])"
fi
trap 'rs 20 "$A" "tc qdisc del dev '"$NIC"' root 2>/dev/null; timeout 30 umount '$MNT' 2>/dev/null" > /dev/null 2>&1' EXIT
measure "$A" 20 "$OUT/paths0.txt" '^PATH ' "the map's paths on $A" "sh /src/$TREE/tests/mpath/pathstate.sh $LUN"
# the cut path's sd: what failed on it is read from the node's kernel log, kept from this mark on
CUTSD=$(sed -n "s/^PATH sd=\([^ ]*\) portal=[^ ]* nic=$NIC .*/\1/p" "$OUT/paths0.txt" | head -1)
[ -n "$CUTSD" ] || abort nic "no path of the map on $A is bound to $NIC: $(grep -a '^PATH ' "$OUT/paths0.txt" | tr '\n' ';')"
KMARK="MLW-START-$LABEL-$$"
rs 15 "$A" "echo $KMARK > /dev/kmsg && echo KMARK_OK" | grep -q KMARK_OK || abort kmsg "the kernel log mark on $A"
# region_of <byte offset>: the format's region holding it, from its layout lines ('  Journal:    4096 - 67117055 (...)')
region_of() {
    awk -v o="$1" '/^ +[A-Za-z][A-Za-z ]*: +[0-9]+ - [0-9]+/ { split($0, p, ":"); n = p[1]; sub(/^ +/, "", n); gsub(/ /, "_", n); split(p[2], q, " "); if (o + 0 >= q[1] + 0 && o + 0 <= q[3] + 0) { print n; exit } }' "$OUT/mkfs_one_pre.txt"
}

# fmt <name> <hold>: one format on the node, started detached (the lap acts during its hold), its output and exit
# code in /tmp/mlw_<name>.txt
fmt() {
    local n=$1 hold=$2 envs="$SGENV"
    [ "$hold" = 1 ] && envs="$envs MXFS_OFF_TEST_HOLD=$HOLD_AT:$HOLD_S,prerelease:$PRE_S"
    rs 20 "$A" "rm -f /tmp/mlw_$n.txt; setsid nohup bash -c 'env $envs timeout 120 $TOOLS/mkfs_mxfs -f $LUN > /tmp/mlw_$n.txt 2>&1; echo MKFS_RC=\$? >> /tmp/mlw_$n.txt' < /dev/null > /dev/null 2>&1 & echo STARTED" | grep -q STARTED
}
fmt_wait() {  # <name> <bound s>: until the format's exit code is in its file
    local n=$1 b=$2 t=$SECONDS
    while [ $((SECONDS - t)) -lt "$b" ]; do
        rs 10 "$A" "grep -a '^MKFS_RC=' /tmp/mlw_$n.txt" | grep -q '^MKFS_RC=' && return 0
        sleep 0.5
    done
    return 1
}
read_md5() {  # <file> <image name>: an md5 per MiB of exactly [0, XOFF) with O_DIRECT (the last MiB partial: the sector
    #            at XOFF is the primary superblock, whose run mark the format's release clears after 'prerelease'); the
    #            bytes read are kept raw in /tmp/mlw_<image name>.img on the node for tests/mkfs_latewrite_diff.py
    measure "$A" 60 "$1" '^MD5END ' "the region read on $A" \
        "dd if=$LUN bs=1M count=$(( (XOFF + 1048575) / 1048576 )) iflag=direct status=none | head -c $XOFF | tee /tmp/mlw_$2.img | python3 -c 'import sys, hashlib
lim = $XOFF
off = 0
i = 0
while True:
    b = sys.stdin.buffer.read(1048576)
    if not b:
        break
    if off < lim:
        h = b[:lim - off]
        print(\"MIB\", i, len(h), hashlib.md5(h).hexdigest()); i += 1
    off += len(b)
print(\"MD5END\", i, \"bytes\", min(off, lim))'"
}

# 1. the held format; a watcher on the node cuts the path the moment the HOLD_AT hold ends (the lap's own ssh
#    polling would land the cut a second or more late, after the writes it is meant to catch were sent)
#    (the format's file is removed first: a previous lap's would carry the hold-over line and fire the cut at once)
#    (it looks every WATCH_POLL_S for 80 s: the format reaches its hold after the run exclusion's 10 s liveness check)
WATCH_N=$(awk -v p="$WATCH_POLL_S" 'BEGIN { printf "%d", 80 / p }')
rs 20 "$A" "rm -f /tmp/mlw_cut.txt /tmp/mlw_one.txt /tmp/mlw_read0.img /tmp/mlw_read1.img; setsid nohup bash -c 'for i in \$(seq 1 $WATCH_N); do if grep -qa \"TEST HOLD at $HOLD_AT over\" /tmp/mlw_one.txt 2>/dev/null; then tc qdisc replace dev $NIC root netem delay ${DELAY_MS}ms limit 1000000 && echo CUT \$(date +%s) \$(date -u +%FT%T.%3NZ) > /tmp/mlw_cut.txt || echo CUTFAIL > /tmp/mlw_cut.txt; exit 0; fi; grep -qa \"^MKFS_RC=\" /tmp/mlw_one.txt 2>/dev/null && exit 1; sleep $WATCH_POLL_S; done' < /dev/null > /dev/null 2>&1 & echo WSTARTED" | grep -q WSTARTED \
    || abort cut "the cut watcher on $A did not start"
fmt one 1 || abort format "the format on $A did not start"
t=$SECONDS; cutl=""
while [ $((SECONDS - t)) -lt 90 ]; do
    cutl=$(rs 10 "$A" "cat /tmp/mlw_cut.txt 2>/dev/null" | grep -a '^CUT')
    [ -n "$cutl" ] && break
    rs 10 "$A" "grep -a '^MKFS_RC=' /tmp/mlw_one.txt" | grep -q '^MKFS_RC=' && break
    sleep 0.5
done
case "$cutl" in
    CUTFAIL*) abort cut "netem on $A $NIC failed" ;;
    CUT\ *) ;;
    *) abort hold "the format never ended its $HOLD_AT hold: $(rs 10 "$A" "tail -3 /tmp/mlw_one.txt" | tr '\n' ' ')" ;;
esac
cut_epoch=$(awk '{print $2}' <<<"$cutl")
echo "$(awk '{print $3}' <<<"$cutl") cut node=$A net=$CUT_NET nic=$NIC delay_ms=$DELAY_MS at=the end of the $HOLD_AT hold" > "$OUT/cuts.txt"
# 2. READ0 at 'prerelease' (the run's last write done, its key not yet let go); a run that stops before it has none
t=$SECONDS; pre=0
while [ $((SECONDS - t)) -lt 90 ]; do
    rs 10 "$A" "grep -ac 'TEST HOLD at prerelease for' /tmp/mlw_one.txt" | grep -q '^[1-9]' && { pre=1; break; }
    rs 10 "$A" "grep -a '^MKFS_RC=' /tmp/mlw_one.txt" | grep -q '^MKFS_RC=' && break
    sleep 0.5
done
pre_epoch=$(date +%s)
XOFF=""
if [ "$pre" = 1 ]; then
    rs 20 "$A" "cat /tmp/mlw_one.txt" > "$OUT/mkfs_one_pre.txt"
    # [0, xfs_data_offset): the format's own layout line ('XFS data:   <start> - <end>'), so the read does not depend
    # on the envelope, which is marked in progress until the release
    XOFF=$(sed -n 's/^ *XFS data: *\([0-9][0-9]*\) - .*/\1/p' "$OUT/mkfs_one_pre.txt" | head -1)
    [ -n "$XOFF" ] || abort env "no 'XFS data:' line in the format's output"
    read_md5 "$OUT/read0.txt" read0
fi
# 3. the window: every held frame sent, the qdisc removed (its counters kept); with the run held at 'prerelease' the
#    cut path comes back before the run lets its key go
while [ $(( $(date +%s) - cut_epoch )) -lt "$WIN_S" ]; do sleep 1; done
rs 20 "$A" "tc -s qdisc show dev $NIC; tc qdisc del dev $NIC root && echo TC_DEL_OK" > "$OUT/tc.txt"
grep -q TC_DEL_OK "$OUT/tc.txt" || abort cut "removing the qdisc on $A $NIC failed"
echo "$(date -u +%FT%T.%3NZ) lifted node=$A net=$CUT_NET nic=$NIC held_s=$(( $(date +%s) - cut_epoch )) prerelease_after_cut_s=$( [ "$pre" = 1 ] && echo $(( pre_epoch - cut_epoch )) || echo none)" >> "$OUT/cuts.txt"
fmt_wait one $(( PRE_S + 60 )) || abort format "the format on $A ran past its bound"
done_epoch=$(date +%s)
echo "$(date -u +%FT%T.%3NZ) format returned format_done_after_cut_s=$(( done_epoch - cut_epoch ))" >> "$OUT/cuts.txt"
rs 20 "$A" "cat /tmp/mlw_one.txt" > "$OUT/mkfs_one.txt"
capture_require "$OUT/mkfs_one.txt" '^MKFS_RC=' "the held format on $A"
rc1=$(field "$OUT/mkfs_one.txt" MKFS_RC)
completed=0; grep -qa 'formatted successfully' "$OUT/mkfs_one.txt" && [ "$rc1" = 0 ] && completed=1
stopped=$(grep -ac 'its outcome unknown; nothing more is written' "$OUT/mkfs_one.txt")
sgcmds=$(sed -n 's/^Writes: \([0-9]*\) SCSI passthrough.*/\1/p' "$OUT/mkfs_one.txt" | head -1)
# the arm's write path, from the run's own banner (printed before its first write, so a stopped run says it too)
ctlline=$(grep -ac 'TEST CONTROL in effect: MKFS_MXFS_SG_WRITES=0' "$OUT/mkfs_one.txt")
sleep "$SETTLE_S"
measure "$A" 20 "$OUT/paths1.txt" '^PATH ' "the map's paths on $A after the cut" "sh /src/$TREE/tests/mpath/pathstate.sh $LUN"
changed=""; regions=""
if [ "$pre" = 1 ]; then
    read_md5 "$OUT/read1.txt" read1
    changed=$(diff <(grep -a '^MIB ' "$OUT/read0.txt") <(grep -a '^MIB ' "$OUT/read1.txt") | grep -c '^>')
    first=$(diff <(grep -a '^MIB ' "$OUT/read0.txt") <(grep -a '^MIB ' "$OUT/read1.txt") | awk '/^>/ {print $3; exit}')
    echo "STAGE READ1 vs READ0: changed_mib=$changed first_changed_mib=${first:-none} (MiB index into [0, $XOFF); the layout is mkfs_one.txt's header)"
    if [ "$changed" -gt 0 ]; then
        # what landed in each changed MiB, byte by byte, and where else in READ0 those bytes are
        mibs=$(diff <(grep -a '^MIB ' "$OUT/read0.txt") <(grep -a '^MIB ' "$OUT/read1.txt") | awk '/^>/ {print $3}' | tr '\n' ' ')
        rs 90 "$A" "timeout 80 python3 /src/$TREE/tests/mkfs_latewrite_diff.py /tmp/mlw_read0.img /tmp/mlw_read1.img $mibs" > "$OUT/diff.txt"
        capture_require "$OUT/diff.txt" '^DIFFEND' "the byte diff on $A"
        while read -r mib lbas; do
            l1=${lbas%%,*}
            regions="$regions${regions:+,}mib$mib:$( [ "$l1" = none ] && echo none || region_of $(( l1 * 512 )) )"
            echo "  CHANGED mib=$mib region=$( [ "$l1" = none ] && echo none || region_of $(( l1 * 512 )) ) lbas=$lbas"
        done < <(sed -n 's/^DIFF mib=\([0-9]*\) .* lbas=\([0-9a-z,]*\)$/\1 \2/p' "$OUT/diff.txt")
        sed -n 's/^SECTOR lba=\([0-9]*\) .*read1_source=read0_offset=\([0-9]*\).*/\1 \2/p' "$OUT/diff.txt" | while read -r lba src; do
            echo "  SOURCE lba=$lba region=$(region_of $(( lba * 512 ))): its new bytes are READ0's at byte $src (region $(region_of "$src"))"
        done
    fi
fi
rs 20 "$A" "rm -f /tmp/mlw_read0.img /tmp/mlw_read1.img" > /dev/null
# 4. a stopped format: the rerun after the window, no cut
rerun_rc=""; rerun_blocked=0
if [ "$completed" = 0 ]; then
    fmt two 0 || abort format "the rerun on $A did not start"
    fmt_wait two 150 || abort format "the rerun on $A ran past its bound"
    rs 20 "$A" "cat /tmp/mlw_two.txt" > "$OUT/mkfs_two.txt"
    capture_require "$OUT/mkfs_two.txt" '^MKFS_RC=' "the rerun on $A"
    rerun_rc=$(field "$OUT/mkfs_two.txt" MKFS_RC)
    grep -qa "registering this run's PR key .* failed (rc 24)" "$OUT/mkfs_two.txt" && rerun_blocked=1
fi
rs 130 "$A" "timeout 120 $TOOLS/chk_mxfs -n $LUN > /tmp/mlw_chk.txt 2>&1; echo CHK_RC=\$?; tail -2 /tmp/mlw_chk.txt" > "$OUT/chk.txt" 2>&1
capture_require "$OUT/chk.txt" '^CHK_RC=' "chk_mxfs on $A"
crc=$(field "$OUT/chk.txt" CHK_RC)
rs 20 "$A" "cat /tmp/mlw_chk.txt" > "$OUT/chk_full.txt"
MK="MLW-$ARM-$LABEL-$$"
rsx 200 "$A" "echo '$MK' > /dev/kmsg; MXFS_DEV='$LUN' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' timeout 180 bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1; echo PREP_RC=\$?" > "$OUT/mount.txt"
capture_require "$OUT/mount.txt" '^NODE_PREP_(OK|FAIL)' "the mount on $A"
mounted=$(grep -ac '^NODE_PREP_OK' "$OUT/mount.txt")
[ "$mounted" = 1 ] && rs 110 "$A" "timeout 90 umount $MNT" > /dev/null
rs 30 "$A" "dmesg | awk '/$KMARK/ {f = 1} f'" > "$OUT/kmsg.txt"
capture_require "$OUT/kmsg.txt" "$KMARK" "the kernel log on $A"
# the ordinary writes that failed on the cut path, op:lba (a passthrough command's failure is never printed there)
fw=$(grep -aoE "error, dev $CUTSD, sector [0-9]+ op 0x[0-9a-f]+:\((WRITE|WRITE_ZEROES)\)" "$OUT/kmsg.txt" | sed -E 's/.*sector ([0-9]+) op 0x[0-9a-f]+:\(([A-Z_]+)\)/\2:\1/' | tr '\n' ',' | sed 's/,$//')
nfw=$(tr ',' '\n' <<<"$fw" | grep -c .)
valid=no; [ "$nfw" -gt 0 ] && valid=yes
attributed=n/a
if [ "${changed:-0}" -gt 0 ]; then
    # a changed sector inside a failed write's span (the format's largest single command is 4 MiB, 8192 sectors)
    attributed=no
    for L in $(sed -n 's/^DIFF .* lbas=\([0-9,]*\)$/\1/p' "$OUT/diff.txt" | tr ',' ' '); do
        for w in $(tr ',' ' ' <<<"$fw"); do
            S=${w#*:}
            [ "$L" -ge "$S" ] && [ "$L" -lt $(( S + 8192 )) ] && attributed=yes
        done
    done
fi
tcsent=$(grep -aoE 'Sent [0-9]+ bytes [0-9]+ pkt' "$OUT/tc.txt" | head -1)
echo "STAGE arm=$ARM rc=$rc1 prerelease=$pre completed=$completed stopped=$stopped sg_cmds=${sgcmds:-none} control_line=$ctlline changed_mib=${changed:-n/a} regions=[${regions:-none}] cut_sd=$CUTSD failed_writes=[${fw:-none}] valid=$valid attributed=$attributed rerun_rc=${rerun_rc:-n/a} rerun_blocked=$rerun_blocked chk_rc=$crc mounted=$mounted qdisc=[${tcsent:-?}]"
if [ "$ARM" = fix ]; then
    ck "fix: the format's writes went the passthrough way (no control banner)" "$ctlline" 0
    ck "fix: no ordinary write failed on the cut path (the node's kernel log)" "$nfw" 0
    if [ "$pre" = 1 ]; then
        ck "fix: nothing landed in the regions after the format's last write" "$changed" 0
        [ "$completed" = 1 ] && ckge "fix: the format's writes went out as passthrough" "${sgcmds:-0}" 1
        exposed="no (no passthrough command failed on the cut path: the run reached its release)"
    else
        ck "fix: the format stopped on a passthrough failure, its outcome unknown" "$stopped" 1
        exposed="yes (the cut path carried a passthrough command; the run stopped before any commit)"
    fi
    if [ "$rerun_blocked" = 1 ]; then
        echo "  INFO fix: exposed=$exposed; the rerun was refused (rc 24): D-OFFLINE-RERUN-REFUSED-WHEN-A-STOPPED-RUNS-KEY-SURVIVES-ON-ONE-MULTIPATH-NEXUS"
        echo "RESULT: BLOCKED arm=fix exposed=${exposed%% *} fails=$fails rerun_rc=$rerun_rc by=D-OFFLINE-RERUN-REFUSED-WHEN-A-STOPPED-RUNS-KEY-SURVIVES-ON-ONE-MULTIPATH-NEXUS wall=$(el)s label=$LABEL evidence=$OUT"
        exit 4
    fi
    [ "$completed" = 0 ] && ck "fix: the rerun after the window completed" "$rerun_rc" 0
    ck "fix: chk_mxfs -n" "$crc" 0
    ck "fix: the volume mounts" "$mounted" 1
    echo "  INFO fix: exposed=$exposed"
    echo "RESULT: $( [ $fails = 0 ] && echo 'PASS fixed' || echo FAIL ) arm=fix exposed=${exposed%% *} changed_mib=${changed:-n/a} failed_writes=[${fw:-none}] chk_rc=$crc mounted=$mounted fails=$fails wall=$(el)s label=$LABEL evidence=$OUT"
else
    ck "control: the format went the ordinary way (its control banner)" "$ctlline" 1
    if [ "$pre" != 1 ]; then
        abort control "the control's format stopped before its last write (rc=$rc1): $(grep -a 'mkfs.mxfs:' "$OUT/mkfs_one.txt" | tail -2 | tr '\n' ' ')"
    fi
    echo "  INFO control: completed=$completed rc=$rc1, chk_mxfs -n rc=$crc, mounted=$mounted (recorded, not graded)"
    if [ "${changed:-0}" -gt 0 ]; then
        echo "RESULT: $( [ $fails = 0 ] && echo 'PASS reproduced' || echo FAIL ) arm=control changed_mib=$changed valid=$valid attributed=$attributed regions=[$regions] failed_writes=[${fw:-none}] chk_rc=$crc mounted=$mounted fails=$fails wall=$(el)s label=$LABEL evidence=$OUT"
    else
        echo "RESULT: VACUOUS arm=control changed_mib=0 valid=$valid failed_writes=[${fw:-none}] ($( [ "$valid" = yes ] && echo 'an ordinary write rode the cut path and landed nothing new' || echo 'no ordinary write rode the cut path')) chk_rc=$crc mounted=$mounted wall=$(el)s label=$LABEL evidence=$OUT"
        exit 3
    fi
fi
[ $fails = 0 ]
