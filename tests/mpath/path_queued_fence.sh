#!/bin/bash
# tests/mpath/path_queued_fence.sh [<config>] — a node loses every path while
# its writes are queued in dm-multipath, is declared dead, fenced and recovered,
# a survivor writes newer data over the same blocks, and the node's paths come
# back WHILE ITS OLD WRITES ARE STILL QUEUED.  Does any of them land?
#
# The hazard (D-32CAWMPATH-DIR-REUSE-ROUND7-RANK9-FAILED-WITH-READDIR-AND-
# LOOKUPS-WHOLE, route 1): with every path gone, dm-multipath queues a node's
# I/O for no_path_retry (tools/mpath_settings.sh, 20 s), longer than the 12 s
# death window.  Its peers fence it (PREEMPT AND ABORT of its key), replay its
# journal slice and release its grants; a peer then rewrites what it held.  If
# one of the node's queued writes reached the LUN after that, it would put old
# bytes over newer data: silent corruption.  What stops it is the fence: under
# the Write Exclusive reservation MXFS holds, a write from a nexus whose
# registration was preempted ends in RESERVATION CONFLICT, which dm-multipath
# does not retry on another path (blk_path_error is false for
# BLK_STS_RESV_CONFLICT, drivers/md/dm-mpath.c multipath_end_io) and returns.
# This row puts queued writes in front of the target after the fence and reads
# what the platter holds.
#
#   1. QF_HOLD_QUEUE=1 (the default): the victim's multipath settings become
#      tools/mpath_settings.sh's with no_path_retry queue, applied while its
#      paths are healthy and read back ('on'); restored to the shipped text when
#      the row ends, however it ends, and read back.  Why: on this rig a path
#      that comes back is reinstated ~17-18 s after its link returns (iscsid's
#      relogin; r1pf2a test3: link up 10:44:16, 'Reinstating path' 10:44:34),
#      so with the shipped 20 s queue every queued write has already failed when
#      the paths return after a fence (cut at t0, paths fail ~t0+5 s, queue
#      expires ~t0+25 s, fence ~t0+13 s, reinstatement >= t0+30 s).  A site
#      whose relogin is faster dispatches them; the hold makes this rig do it.
#      QF_HOLD_QUEUE=0 runs the shipped settings unchanged (and records whether
#      anything was still queued when the paths came back).
#   2. every node runs tests/mpath/pathload.py; the first node (W) creates
#      $MNT/qfence/S (QF_MB MiB, every 4 KiB block tagged 'W gen=0'), and the
#      victim (last node, V) overwrites it in place pass after pass, each pass
#      fsynced (tests/mpath/qfence_writer.py loop, tag V), and samples its map's
#      in-flight requests (/sys/block/dm-N/inflight) every 0.2 s
#   3. both of V's paths are taken down (T0)
#   4. the target is read every second until V's registrations are gone (TF:
#      the fence, read from the target itself)
#   5. W rewrites every block of S with tag W1 and fsyncs (its open waits until
#      V's grants are released by the recovery): the newer data, on the platter
#   6. V's paths are restored, multipathd reinstates them, and V's map drains
#      (in-flight 0); every queued write has now been answered by the target
#   7. two survivors drop their caches and read S cold: every block must carry
#      W1 (a block carrying V is a write V queued that landed after the fence)
#   8. for 30 s the target holds only the survivors' registrations; V stopped by
#      itself, a write on it is refused, nothing it wrote after TF was
#      acknowledged (pathload and the S writer both); V remounts and runs the
#      load; every acknowledged file reads back with its checksum; every node
#      unmounts and tools/chk_mxfs checks the volume (read-only)
#
# EXPOSURE (printed, graded by the lap's READ): inflight_w_fence = V's queued
# writes at the sample nearest TF (on V's clock, clock_off), inflight_w_restore
# = at the last sample before its links came back, resv_conflict = 'reservation
# conflict' lines in V's kernel log after the row's mark (one per refused SCSI
# command), dm_eio = 'I/O error, dev dm-' lines (a queued write failed at the
# initiator, never sent), qf_v = blocks of S carrying V after step 6.
#
# What a PASS claims: V was fenced (its keys left the target) and the survivors
# resumed; W's newer data was fsynced before V's paths came back; V's map
# drained after the paths returned; both survivors read every block of S as W1
# (no V block, no bad or short block); the target held only the survivors'
# registrations at every sample after the return; V stopped by itself, its probe
# write failed and returned, and neither its load nor its S writer acknowledged
# a write started after TF; V remounted, every acknowledged file read back; the
# volume checked clean after every node unmounted; the hold (QF_HOLD_QUEUE=1)
# read 'on' before the cut and V's settings read back shipped at the end.
# A PASS with inflight_w_fence=0 or resv_conflict=0 measured nothing about
# queued writes: the lap's READ grades it VACUOUS.
#
# Run from a lap queue with '#@pool 3' (or more), after a prep of the same
# configuration on that pool:
#   tests/mpath/path_queued_fence.sh 3/disk/caw/mpath
# Env: QF_HOLD_QUEUE (1) QF_MB (8) QF_PRECUT_S (5: V's writer runs this long
# before the cut) plus lib.sh's (PF_WARM_S, PF_KEEP_KMSG, ...).
#
# derived time budget (3 nodes; expected / bounded waits): start gate ~20 s;
# hold set and read back 5 s (bound 40); S created ~3 s; load warm-up 20 s;
# pre-cut 5 s; fence ~15 s (12 s death window + PREEMPT AND ABORT ~0.4-0.9 s +
# 1 s sampling; bound 60); W's rewrite waits for the replay and grant release,
# ~10 s (bound 90); reinstatement ~18-20 s (bound 90); drain ~2 s (bound 60);
# two cold reads of 8 MiB ~5 s; key hold 30 s; victim checks ~20 s; remount
# ~15 s (bound 100); load 20 s; stop and read-back ~40 s; health ~15 s;
# unmount and chk ~40 s; restore 10 s: ~315 s expected, a lap line of 480 s.
set -u
ROW=path_queued_fence
# From a lap queue: the pool's nodes, a run id and the configuration, as run.sh hands a host row.
if [ -z "${MXFS_NODES:-}" ]; then
    [ -n "${MXFS_NODE_LIST:-}" ] || { echo "RESULT: ABORT label=$ROW stage=pool (no MXFS_NODE_LIST: run it from a lap queue with a '#@pool' line)"; exit 2; }
    MXFS_NODES=$(printf '%s\n' "${MXFS_NODE_LIST//,/$'\n'}" | grep -c .)
    export MXFS_NODES
fi
export MXFS_CONFIG=${MXFS_CONFIG:-${1:-3/disk/caw/mpath}}
export MXFS_RUN_ID=${MXFS_RUN_ID:-$(date -u +%Y%m%dT%H%M%SZ)-qf}
. "$(dirname "$0")/lib.sh"
HOLD=${QF_HOLD_QUEUE:-1}
QF_MB=${QF_MB:-8}
QSTOP=/run/mxfs_qfence.$RUN.stop
QDIR=$MNT/qfence
QW=/src/mxfs/tests/mpath/qfence_writer.py

# qf_settings <queue|shipped>: V's multipath settings, applied with a reconfigure and read back as
# 'QFQ <map> <queueing>' (multipathd show maps %Q: 'on' for no_path_retry queue, '<n> chk' healthy
# under the shipped count, 'off' once a count ran out)
qf_settings() {
    local txt
    txt=$(tools/mpath_settings.sh multipath) || return 1
    [ "$1" = queue ] && txt=$(printf '%s\n' "$txt" | sed 's/^\( *no_path_retry \).*/\1queue/')
    rs 40 "$V" "echo $(printf '%s\n' "$txt" | base64 -w0) | base64 -d > /etc/multipath/conf.d/mxfs.conf && timeout 20 multipathd reconfigure >/dev/null 2>&1; sleep 4; echo QFQ \$(timeout 10 multipathd show maps format '%n %Q' 2>/dev/null | awk '\$1 == \"mpatha\"')"
}

main() {
[ "$N" -ge 3 ] || { why="needs 3 nodes (one victim, one survivor that rewrites the file, another that reads it), got $N"; finish FAIL "nodes=$N"; exit 1; }
PF_DEATH=1
PF_STOPS=$V
OTHERS=$(for n in $NODES; do [ "$n" = "$V" ] || printf '%s ' "$n"; done)
R2=$(for n in $OTHERS; do [ "$n" = "$W" ] || echo "$n"; done | head -1)
echo "  INFO victim=$V rewriter=$W reader=$R2 hold_queue=$HOLD config=$MXFS_CONFIG mb=$QF_MB"

# 1. the victim's queue
hq=""
if [ "$HOLD" = 1 ]; then
    hq=$(qf_settings queue | grep -a '^QFQ ' | tail -1)
    echo "  INFO $V multipath after the hold: ${hq:-unread}"
    ck "$V's map queues with no path left until a path returns (no_path_retry queue, read back 'on')" "$(awk '{print $3}' <<<"$hq")" on
    [ "$fails" = 0 ] || { finish FAIL "stage=hold"; exit 1; }
else
    hq=$(rs 20 "$V" "echo QFQ \$(timeout 10 multipathd show maps format '%n %Q' 2>/dev/null | awk '\$1 == \"mpatha\"')" | grep -a '^QFQ ' | tail -1)
    echo "  INFO $V multipath (shipped, unchanged): ${hq:-unread}"
fi

pf_start_gate

# 2. the file, the load, the victim's writer and its in-flight sampler
measure "$W" 60 "$OUT/qf_init.txt" '^QFINIT ' "the creation of $QDIR/S on $W" \
    "mkdir -p $QDIR && python3 $QW init $QDIR/S $QF_MB W"
pf_load_start
pf_rejoin_hold "$V"
dm=$(rs 15 "$V" "basename \$(readlink -f $DEV)" | tail -1)
case "$dm" in dm-[0-9]*) ;; *) why="$V's map device unreadable (${dm:-nothing})"; finish FAIL "stage=sampler"; exit 1 ;; esac
# Each sample: '<ms> <reads in driver> <writes in driver> <requeue list> <Writeback kB>'.  The first two
# (/sys/block/dm-N/inflight) count only requests in the driver (block/genhd.c part_inflight_show ->
# blk_mq_in_driver_rw); a request dm-multipath holds for want of a path goes back to the requeue list
# idle (DM_MAPIO_DELAY_REQUEUE, re-mapped every 100 ms) and is not counted there, so the requeue list
# (debugfs /sys/kernel/debug/block/dm-N/requeue_list, one line a request; -1 when it cannot be read)
# and the page cache under writeback (/proc/meminfo Writeback: data pages handed to the block layer and
# not yet answered) are what show the queue.
rs 20 "$V" "rm -f $QSTOP $QSTOP.sampler; mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug 2>/dev/null; nohup setsid sh -c 'while [ ! -e $QSTOP.sampler ]; do q=\$(grep -c . /sys/kernel/debug/block/$dm/requeue_list 2>/dev/null) || [ -n \"\$q\" ] || q=-1; echo \$(date +%s%3N) \$(cat /sys/block/$dm/inflight) \$q \$(awk \"/^Writeback:/ {print \\\$2}\" /proc/meminfo); sleep 0.2; done' > $OUT/qf_inflight_$V.txt 2>&1 < /dev/null & nohup setsid python3 $QW loop $QDIR/S V $QSTOP $OUT/qf_$V.log > $OUT/qf_$V.out 2>&1 < /dev/null &" > /dev/null
sleep "${QF_PRECUT_S:-5}"
ck "$V's writer completed passes over S before the cut" "$([ "$(grep -ac ' ok$' "$OUT/qf_$V.log" 2>/dev/null)" -gt 0 ] && echo yes || echo no)" yes
ck "$V's queue sampler is running (5 fields a line)" "$(tail -1 "$OUT/qf_inflight_$V.txt" 2>/dev/null | awk 'NF == 5 {print "yes"; f = 1} END {if (!f) print "no"}')" yes
rql=$(tail -1 "$OUT/qf_inflight_$V.txt" 2>/dev/null | awk 'NF == 5 {print ($4 >= 0 ? "yes" : "no")}')
echo "  INFO $V's requeue list readable: ${rql:-?} (no: the queue is seen through Writeback alone)"
[ "$fails" = 0 ] || { finish FAIL "stage=writer"; exit 1; }

# 3. no path left
T0=$(now_ms)
link "$V" a down
link "$V" b down
echo "  INFO both paths of $V DOWN at $(date -u +%T.%3N)"

# 4. fenced: the target itself says when
tf=999; s=$SECONDS
while [ $((SECONDS - s)) -lt 60 ]; do
    keys fence_poll
    [ "$(grep -c . "$OUT/keys_fence_poll.txt")" = "$(( 2 * (N - 1) ))" ] && { tf=$((SECONDS - s)); break; }
    sleep 1
done
TF=$(now_ms)
cklt "the others fenced $V: its registrations left the target, seconds after its paths went down" "$tf" 61
echo "  INFO fence seen at $(date -u +%T.%3N), $(( (TF - T0) / 1000 )) s after the cut"
[ "$fails" = 0 ] || { finish FAIL "stage=fence"; exit 1; }

# 5. the newer data, on the platter, before V's paths come back
measure "$W" 100 "$OUT/qf_once.txt" '^QFONCE ' "$W's rewrite of $QDIR/S" "timeout 90 python3 $QW once $QDIR/S W1"
TW=$(now_ms)
echo "  INFO $W $(grep -a '^QFONCE ' "$OUT/qf_once.txt" | tail -1) host_done=$(date -u +%T.%3N)"
ck "$W rewrote every block of S and fsynced it after the fence" "$(grep -a '^QFONCE ' "$OUT/qf_once.txt" | tail -1 | sed -n 's/.* rc=\([0-9]*\).*/\1/p')" 0
[ "$fails" = 0 ] || { finish FAIL "stage=rewrite"; exit 1; }

# 6. the paths return; whatever V still has queued now reaches the target
TR=$(now_ms)
link "$V" a up
link "$V" b up
ru=$(wait_usable "$V" paths_back 90)
cklt "multipathd reinstated both of $V's paths, seconds" "$ru" 91
# drained: nothing in the driver and nothing on the requeue list, three samples running (0.6 s)
dr=999; s=$SECONDS
while [ $((SECONDS - s)) -lt 60 ]; do
    l=$(tail -3 "$OUT/qf_inflight_$V.txt" 2>/dev/null)
    [ "$(awk 'NF == 5 && $2 + $3 + ($4 > 0 ? $4 : 0) == 0 {z++} END {print z + 0}' <<<"$l")" = 3 ] && { dr=$((SECONDS - s)); break; }
    sleep 1
done
ck "$V's map drained after its paths returned (in the driver and on the requeue list 0 within 60 s; last samples: $(tr '\n' ';' <<<"${l:-none}"))" "$([ "$dr" -lt 999 ] && echo yes || echo no)" yes
sleep 3

# exposure, from V's own samples on V's clock: the requeue list and the page cache under writeback at
# the sample nearest before TF, the same at the last sample before the links came back, and the most
# requests the requeue list held between the cut and the restore
off=$(clock_off "$V")
read -r rqf wbf fms < <(awk -v t="$((TF + off))" 'NF == 5 && $1 <= t {q = ($4 > 0 ? $4 : 0); w = $5; m = $1} END {print q + 0, w + 0, m + 0}' "$OUT/qf_inflight_$V.txt")
read -r rqr wbr rms < <(awk -v t="$((TR + off))" 'NF == 5 && $1 <= t {q = ($4 > 0 ? $4 : 0); w = $5; m = $1} END {print q + 0, w + 0, m + 0}' "$OUT/qf_inflight_$V.txt")
rqmax=$(awk -v a="$((T0 + off))" -v b="$((TR + off))" 'NF == 5 && $1 >= a && $1 <= b && $4 > m {m = $4} END {print m + 0}' "$OUT/qf_inflight_$V.txt")
echo "  INFO exposure: $V at the fence: requeue list ${rqf}, writeback ${wbf} kB (sample $(( TF + off - fms )) ms before TF); at the restore: requeue list ${rqr}, writeback ${wbr} kB; requeue list at most ${rqmax} between cut and restore"

# 7. what the platter holds
for n in "$W" "$R2"; do
    measure "$n" 60 "$OUT/qf_check_$n.txt" '^QFCHECK ' "the cold read of S on $n" \
        "sync; echo 3 > /proc/sys/vm/drop_caches; timeout 50 python3 $QW check $QDIR/S W1 $QF_MB"
    q=$(grep -a '^QFCHECK ' "$OUT/qf_check_$n.txt" | tail -1)
    echo "  INFO $n: $q"
    ck "$n reads every block of S as $W's rewrite (no block of $V's, none bad or short)" "$(sed -n 's/.* foreign=\([0-9]*\) bad=\([0-9]*\) short=\([0-9]*\).*/\1 \2 \3/p' <<<"$q")" "0 0 0"
done
qfv=$(grep -a '^QFCHECK ' "$OUT"/qf_check_*.txt 2>/dev/null | sed -n 's/.*foreign_tags=\[\([^]]*\)\].*/\1/p' | tr ',' '\n' | awk -F: '$1 == "V" {s += $2} END {print s + 0}')

# 8. nothing comes back, and the victim stopped
pf_keys_hold $(( 2 * (N - 1) )) 30 after_return
PF_BOUND_MS=$DEATH_BOUND_MS pf_window loss "$T0" "$(now_ms)" "$OTHERS"
kv=$(rs 30 "$V" "sed -n '/$PFMARK/,\$p' $KFILE 2>/dev/null > /run/qf_k.$RUN; echo QFK resv=\$(grep -ac 'reservation conflict' /run/qf_k.$RUN) ebade=\$(grep -ac 'P-EBADE-BOUNDARY' /run/qf_k.$RUN) dm_eio=\$(grep -ac 'I/O error, dev dm-' /run/qf_k.$RUN) failing=\$(grep -ac 'Failing path' /run/qf_k.$RUN) reinstating=\$(grep -ac 'Reinstating path' /run/qf_k.$RUN); rm -f /run/qf_k.$RUN" | grep -a '^QFK ' | tail -1)
echo "  INFO $V kernel log after the mark: ${kv:-unread}"
[ -n "$kv" ] || { why="$V's kernel log could not be read for the conflicts"; finish FAIL "stage=conflicts"; exit 1; }
rs 15 "$V" "touch $QSTOP $QSTOP.sampler" > /dev/null
i=0; while [ $i -lt 30 ] && ! grep -aq '^QFLOOP ' "$OUT/qf_$V.out" 2>/dev/null; do sleep 1; i=$((i + 1)); done
echo "  INFO $V's writer: $(grep -a '^QFLOOP ' "$OUT/qf_$V.out" 2>/dev/null | tail -1)"
ck "$V's writer of S ended when told" "$(grep -ac '^QFLOOP ' "$OUT/qf_$V.out" 2>/dev/null)" 1
ck "no pass of $V's writer that started after the fence was acknowledged" "$(awk -v t="$((TF + off))" '$1 >= t && $4 == "ok"' "$OUT/qf_$V.log" 2>/dev/null | grep -c .)" 0
pf_victim_stopped lost "$TF"

# a new incarnation
pf_remount "$V" rejoin
[ "$fails" = 0 ] || { finish FAIL "stage=rejoin"; exit 1; }
pf_load_start "$V"
keys rejoined
ck "every node is registered on both paths once $V is back ($(( 2 * N )))" "$(grep -c . "$OUT/keys_rejoined.txt")" "$(( 2 * N ))"
pf_load_stop "$OTHERS"
stop_loads "$V"
i=0; while [ $i -lt 45 ] && ! grep -aq '^PATHLOAD ' "$OUT/load_$V/run.out" 2>/dev/null; do sleep 1; i=$((i + 1)); done
pl=$(grep -a '^PATHLOAD ' "$OUT/load_$V/run.out" 2>/dev/null | tail -1)
echo "  INFO $V after rejoining: ${pl:-no PATHLOAD line}"
[ -n "$pl" ] || pf_stuck_capture "$V"
ck "$V's load after rejoining completed operations and returned no error" "$(echo "$pl" | grep -c ' err=0 ')" 1
PF_VERIFY_ON=$V pf_verify "$OTHERS"
PF_VERIFY_ON=$W pf_verify "$V"
PF_NO_KEYCMP=1 pf_health

# the volume, every node unmounted
for n in $NODES; do ( rs 60 "$n" "timeout 45 umount $MNT; echo UMOUNT_RC=\$?" > "$OUT/umount_$n.txt" ) & done; wait
for n in $NODES; do ck "$n unmounted at the end" "$(grep -a '^UMOUNT_RC=' "$OUT/umount_$n.txt" | tail -1)" UMOUNT_RC=0; done
measure "$W" 200 "$OUT/chk_end.txt" '^CHK_RC=[0-9]+$' "the volume check on $W" "timeout 180 /src/mxfs/tools/chk_mxfs -v $DEV > /run/qf_chk.$RUN 2>&1; r=\$?; tail -40 /run/qf_chk.$RUN; rm -f /run/qf_chk.$RUN; echo CHK_RC=\$r"
ck "tools/chk_mxfs finds the volume clean after every node unmounted (rc 0)" "$(grep -a '^CHK_RC=' "$OUT/chk_end.txt" | tail -1)" CHK_RC=0

# EXPOSED: V held writes for want of a path when it was fenced (requeue list or writeback > 0 at the
# sample nearest before TF) and the target refused commands of V's after its paths came back
exposed=no
[ "$((rqf + wbf))" -gt 0 ] 2>/dev/null && [ "$(sed -n 's/.*resv=\([0-9]*\).*/\1/p' <<<"$kv")" -gt 0 ] 2>/dev/null && exposed=yes
pf_done "hold=$HOLD queueing=[$(awk '{print $3, $4}' <<<"$hq")] victim=$V fenced_s=$tf rewrite_s=$(( (TW - TF) / 1000 )) reinstate_s=$ru drain_s=$dr requeue_fence=$rqf wb_kb_fence=$wbf requeue_restore=$rqr wb_kb_restore=$wbr requeue_max=$rqmax ${kv#QFK } qf_v=$qfv exposed=$exposed other_stall_ms=$(stall_of loss "$W")"
}
main 2>&1 | tee "$OUT/row.log"
rc=${PIPESTATUS[0]}
# however the row ended: the victim's links up, its writer and sampler told to stop, and its multipath
# settings back to the shipped text
timeout 30 scripts/san_net.sh link "$V" a up >> "$OUT/links.log" 2>&1
timeout 30 scripts/san_net.sh link "$V" b up >> "$OUT/links.log" 2>&1
rs 15 "$V" "touch $QSTOP $QSTOP.sampler" > /dev/null
if [ "$HOLD" = 1 ]; then
    back=$(qf_settings shipped | grep -a '^QFQ ' | tail -1)
    echo "  INFO $V multipath restored: ${back:-unread}" | tee -a "$OUT/row.log"
    case "$(awk '{print $3}' <<<"$back")" in
        [0-9]*) ;;
        *) echo "RESULT: ABORT label=$LABEL stage=restore-queue ($V's multipath settings did not read back shipped: '${back:-unread}'; the next prep must rebind it) evidence=$OUT" | tee -a "$OUT/row.log"; exit 2 ;;
    esac
fi
exit "$rc"
