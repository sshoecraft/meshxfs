#!/bin/bash
# tests/dir_reuse_path_flap.sh <label> [<config>] — dir_reuse_coherency with the storage paths flapping
# under it: a targeted reproducer for D-32CAWMPATH-DIR-REUSE-ROUND7-RANK9-FAILED-WITH-READDIR-AND-LOOKUPS-WHOLE.
#
# The record's round 7 failed on rank 9 with readdir whole (128/128) and no lookup failed, so its only remaining
# predicate is content_bad (tests/suite/dir_reuse_coherency.sh content check: wrong bytes, or an open/read error,
# cmp_rc 1 or 2).  Two ranks failed in that one round (states FAIL=2).  The external consult ranked a transient
# EIO from a multipath path event as one mechanism, and it fits two nodes failing at once.  Measured so far, every
# other ranked mechanism has been run on this workload's own shape: the poisoned FILE recycle (zero exposure,
# 16 runs), the pre-fix poison-retire loop (344 exposures in 49 rounds, no ESTALE), the 0.75.46 stale unlogged
# fork (0 repairs of an unlogged fork in the kept rings of two 32-node and one 8-node run).  The path rows
# (path_flap, path_fabric) assert no op error and an intact read-back under path faults, but never on this
# workload's cold read of a reused inode number.  This puts the two together.
#
# What it does: starts './run.sh <config> --pool dir_reuse_coherency' (MXFS_KEEP_ARTIFACTS=1) on the pool the
# enclosing lap queue holds (MXFS_NODE_LIST), and while that row runs, takes storage network a down on every node
# at once for FLAP_S seconds and brings it back, then waits (bounded 60 s) until every node is on 2 usable paths
# again before the next cut; network b stays up throughout (scripts/san_net.sh link, as tests/mpath/path_flap.sh
# flaps one path).  Each flap is one whole failover and reinstatement under the row's reads, and no node is ever
# left without a path.  At the end every node must be back on 2 usable paths (paths_back=1), or the next prep could
# meet a failing device.
#
# RESULT (one line, then exit):
#   REPRODUCED      a round failed with readdir whole and no lookup failure (run.sh's ROUND_FAIL reason), or
#                   any node's kept ring holds an mxfs-drc-CONTENT line: the record's signature.  exit 0
#   NOT-REPRODUCED  the row passed and at least MIN_FLAPS flaps landed inside it.  exit 1
#   VACUOUS         fewer than MIN_FLAPS flaps landed inside the row (it ended too soon, or links failed).  exit 3
#   EIO-SURFACED    (FLAP_NET=active) an I/O error reached the multipath device's users or the filesystem under
#                   the cuts (r1 dm_eio or fs_eio > 0): candidate R1's mechanism on the shipped settings.  exit 5
#   PLATTER-BAD     a file read straight from the LUN after its round's cold verify did not hold its round's bytes
#                   (mxfs-drc-PLATTER, tests/suite/dir_reuse_coherency.sh drc_platter_check), or a write failed
#                   below the application (P-IOEND-ERR, mxfs-drc-WRERR): wrong or lost data, whether or not a
#                   sampled reader saw it.  exit 6
#   FAIL-OTHER      the row failed without the content signature (a barrier or budget failure under path
#                   faults is a path-fault stall, reported with run.sh's own line, never charged here).  exit 4
#   ABORT           a precondition failed (no pool, a link could not be set up).  exit 2
#
# Env: FLAP_S (4) GAP_S (4) MIN_FLAPS (3: each flap is the cut, the settle and the gap, ~15-30 s, so a 120 s row
# holds 4-6), NOFLAP (0; 1 = the control arm: the same row, kept rings and grading with no cut, no flap minimum) and
# anything run.sh reads (MXFS_EXTRA_MODARGS, ...).
# FLAP_NET (a): which network a flap cuts.  'a' cuts network a on every node at once, as before.  'active' cuts, on
# each node, the network whose path is carrying that node's I/O right now (read from its path counters over 1 s,
# tests/mpath/pathstate.sh), so every cut forces a failover.  Why: the shipped settings (tools/mpath_settings.sh) are
# path_grouping_policy failover with failback manual, so after the first cut of a the I/O stays on b and every later
# cut of a fails only the idle path -- lapq_dfl2's 'flaps=4' were one real failover and three idle-path cuts per node.
# With 'active' each cut is written to $OUT/cuts.txt per node (the network cut, the I/O-carrying network before it and
# after the settle), and after the row tests/path_flap_read_exposure.py reads the kept rings: how many cuts were real
# (on the I/O-carrying path), how many failed the I/O over, how many stalled that node's path while its cold reads ran
# (the cut's stall overlapping its dc-done..verify-done window), and every I/O error that reached the multipath device,
# the filesystem or the application (dm_eio, fs_eio, content_err).  Its line is the RESULT's r1=[...] field.  A cut
# window is safe because each node keeps its other path: the cut is made only when every node shows 2 usable paths.
# 'pt' is 'active' with the path chosen differently: on each node, the path the module sends its SCSI passthrough
# commands down (WRITE(16)/READ(16) FUA, COMPARE AND WRITE, PR), from its newest P-MPATH-RESOLVE line (pt_net, below).
# The path counters 'active' reads count bio requests only on the guests' 6.8 kernel, never passthrough, and the
# module caches its passthrough path per map, so it need not be dm-multipath's active path: lapq_pfd1/pfd2 cut the bio
# path 60 times and failed no passthrough write (D-MPATH-PASSTHROUGH-WRITE-FALLS-BACK-TO-A-BIO-WHILE-ITS-COPY-MAY-STILL-
# EXECUTE).  Everything said below of FLAP_NET=active holds for pt too.
# CUT_AT (empty: free-running): 'wrbar' paces every FLAP_NET=active cut on the round's write barrier.  The cold reads
# (dc-done..verify-done) take under 1 s of a ~7 s round and a flap cycle is ~35 s (the cut path's iSCSI re-login is
# most of it), so a free-running cut lands in a node's cold reads by chance: lapq_r1pf1 lap 7 put 0 of 24 real cuts
# there.  With 'wrbar' the flapper follows the first node's mxfs-DRCph marks (dmesg -w over one ssh, $OUT/pace.txt),
# reads every node's I/O-carrying path first, then waits for the next 'PHASE=wrbar-done' and cuts at once.  Every
# node leaves the same barrier, then syncs, drops caches and starts its cold reads ~1 s later, so the cut path's 2 s
# stall (session recovery timeout, then dm-multipath retries on the other path) covers them.  Each paced cut is
# written to $OUT/flaps.txt with the mark it followed.  Needs FLAP_NET=active.
# 'wave1' paces the cut on 'PHASE=wave1-done' instead: every node has just written its first half-wave into page
# cache and starts its sync at once, so the cut path's stall covers that writeback (data, then the inode and
# directory metadata) and the second wave's creates -- the write-phase exposure (the grader's cut_in_write, cuts
# overlapping a node's wave1-done..create-done window), where a lost write, not a failed read, would show.
# Bounds: run.sh enforces the row's own budget (tests/suite/manifest: 120 s for dir_reuse_coherency) plus its
# config-lock wait; the flapper stops when run.sh exits, puts every link up (each san_net.sh call bounded at 30 s)
# and waits up to 60 s for every node's paths.  A caller bound of the lock wait + 120 s + 60 s + ~20 s of reads.
set -u
LABEL=${1:?usage: tests/dir_reuse_path_flap.sh <label> [<config>]}
CONFIG=${2:-8/disk/caw/mpath}
FLAP_S=${FLAP_S:-4}
GAP_S=${GAP_S:-4}
MIN_FLAPS=${MIN_FLAPS:-3}
FLAP_NET=${FLAP_NET:-a}
case "$FLAP_NET" in a|active|pt) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (FLAP_NET is a, active or pt)"; exit 2 ;; esac
PERNODE=0; [ "$FLAP_NET" = a ] || PERNODE=1   # active and pt both cut one path per node
CUT_AT=${CUT_AT:-}
case "$CUT_AT" in ""|wrbar|wave1) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (CUT_AT is empty, wrbar or wave1)"; exit 2 ;; esac
[ -z "$CUT_AT" ] || [ "$PERNODE" = 1 ] || { echo "RESULT: ABORT label=$LABEL stage=args (CUT_AT needs FLAP_NET=active)"; exit 2; }
# FLAP_MODE (link): how a FLAP_NET=active cut is made.
#   link    the NIC's cable is pulled (scripts/san_net.sh link down), as before.  Taking a NIC down resets its qdisc, so
#           a frame already queued on that path is dropped, never delivered late.
#   zombie  (D-32CAWMPATH-DIR-REUSE-ROUND7 class 3: a write abandoned on a failing path landing after its retry) the
#           path is NOT unplugged: a FIFO netem delay of DELAY_MS (10000) is put on the guest's egress of that path's
#           NIC, and the host mutes the NIC toward the guest (scripts/san_net.sh mute on: the guest's frames still reach
#           the target, the target's answers never reach the guest).  The initiator hears no NOP-Out answer, fails the
#           session (tools/mpath_settings.sh T=2: detection <= 4 s, recovery 2 s) and dm-multipath retries the I/O on
#           the other path, while the original command frames sit DELAY_MS in the qdisc and then reach the target in
#           order, ahead of the connection's FIN/RST.  Held HOLD_S (DELAY_MS/1000 + 6), then the mute is lifted and the
#           qdisc removed.  The target's per-session write_cmd_count (SCST sysfs) is sampled every 0.2 s on the host
#           for the whole row ($OUT/scst_sess.txt): growth on the muted path's session more than LATE_AFTER_S (7) after
#           the mute is a write the target executed after the initiator had failed that path over (the exposure).
#   delay   the control of zombie: the same delay, no mute (the session never fails; nothing is retried).
# CREATE_LOAD (0): 1 = while the row runs, each node also creates empty files in its own directory
#   (/mnt/shared/ptcreate_<label>_<node>, 5000 to a subdirectory, at most CREATE_MAX=200000), bounded at CREATE_S
#   (the row's 120 s budget plus the config-lock wait).  Every 64 new inodes allocate an inode chunk, which the module
#   initialises with SCSI passthrough writes (xfs/libxfs/xfs_ialloc.c syncinit), so cuts of the passthrough path
#   (FLAP_NET=pt) meet passthrough writes in flight; the dir_reuse row alone issued 5 in two whole laps (lapq_ptf1).
#   Every node's /sys/module/mxfs/parameters/passthru_stats is kept before the first cut and after the row in
#   $OUT/passthru_stats.txt, with or without the load.
CREATE_LOAD=${CREATE_LOAD:-0}
CREATE_MAX=${CREATE_MAX:-200000}
CREATE_S=${CREATE_S:-$(( ${MXFS_CONFIG_LOCK_WAIT_S:-0} + 120 ))}
FLAP_MODE=${FLAP_MODE:-link}
case "$FLAP_MODE" in link|zombie|delay) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (FLAP_MODE is link, zombie or delay)"; exit 2 ;; esac
[ "$FLAP_MODE" = link ] || [ "$PERNODE" = 1 ] || { echo "RESULT: ABORT label=$LABEL stage=args (FLAP_MODE=$FLAP_MODE needs FLAP_NET=active)"; exit 2; }
DELAY_MS=${DELAY_MS:-10000}
HOLD_S=${HOLD_S:-$(( DELAY_MS / 1000 + 6 ))}
LATE_AFTER_S=${LATE_AFTER_S:-7}
# Item round7-late-write-shape-and-natural-reach (D-32CAWMPATH-DIR-REUSE-ROUND7); every knob below defaults to
# today's behaviour.
#   SYNC1_HOLD_S       (arm A) the suite keeps each round's first half-wave of file data dirty this long after
#                      PHASE=wave1-done before its sync (DRC_SYNC1_HOLD_S), so a cut paced on wave1 is in place when
#                      that DATA is written; without it the sync ends ~25 ms after the mark, before any cut lands.
#   MAPLOG=1           (arm A) the suite logs every file's LUN sectors with the times its data was durable and read
#                      back (DRC_MAPLOG, mxfs-drc-MAP); after the row tests/round7_a_reuse_match.py matches each
#                      abandoned DATA write (IOTRACE=1) against the file that held its sectors when it landed.
#   ZOMBIE_PRERESOLVE=1 each node's MAC, NIC and address on both networks are looked up once before the row, so a
#                      cut is one ssh (the qdisc) and the host mute instead of four lookups first (~1.5 s).
#   SCSI_TMO_S         (arm C2, slow-but-alive) while a cut holds, the cut path's SCSI command timeout on that node
#                      (/sys/block/<sd>/device/timeout) is set to this many seconds, and restored after.  With
#                      FLAP_MODE=delay and DELAY_MS below the NOP-Out timeout (tools/mpath_settings.sh T=2 s) the
#                      session stays up while commands time out and are aborted: SCSI timeouts with the session up,
#                      and commands that executed whose answer the initiator had already given up on (a lost COMPARE
#                      AND WRITE answer included).
#   TCP_SSAI           (arm A) net.ipv4.tcp_slow_start_after_idle on every node of the pool for the lap (the value
#                      each had is restored after).  With the default 1 a connection idle for an RTO restarts at a
#                      10-segment window, so a cut paced on a quiet moment (SYNC1_HOLD_S makes one) lets almost
#                      nothing onto the delayed wire: cr3a1z1's holds sent 5-17 packets, and the target executed none
#                      of its 25 abandoned DATA writes.  0 keeps the window the connection had grown, as iSCSI hosts
#                      are commonly tuned.
#   SYNC1_GO=1         (arm A, with SYNC1_HOLD_S) the command that puts a cut's qdisc on a node also creates
#                      /dev/shm/drc_sync1_go there, and the suite ends its hold on it (DRC_SYNC1_GO_FILE): the data
#                      burst leaves within ~10 ms of the delay.  Without it the burst left ~2.4 s after (a cut lands
#                      ~0.5 s after the mark), when the path's first retransmission timeout had already collapsed
#                      the window to one retransmitted segment: lapq_cr3a2's holds sent 5-12 packets even with
#                      TCP_SSAI=0, and almost none of 140 abandoned DATA writes executed late.
#   PT_PRE_MS          (exposure of the passthrough-write records) a netem egress delay of this many ms put on each
#                      node's to-be-cut SAN NIC PT_PRE_HOLD_MS (1000) before its cut (FLAP_MODE zombie or delay,
#                      ZOMBIE_PRERESOLVE=1).  The cut's own netem then replaces it in place (netem to netem is a change:
#                      frames already queued keep their send times and reach the target), and the mute drops the
#                      answers, so every command sent in the delay's last PT_PRE_MS is unanswered when the session
#                      fails.  A row is exposed only when a passthrough write is in flight on the cut path at the cut:
#                      at ~20-25 writes/s answered in ~0.6-2.4 ms (lapq_bif1 lap 5 passthru_stats) one is in flight
#                      ~1-5% of the time, and 7 of 8 rows of lapq_bvf1/lapq_bif1 had none (D-BMBT-LEAF-IMAGE-ZEROED-
#                      IN-MEMORY-THEN-WRITTEN-BY-PASSTHROUGH-FALLBACK).  A delay on every command for the whole row
#                      does not do it: 15 ms stalled a dir_reuse rm 20.4 s (SYSCALL_HANG, lapq_lat2 lap 2) and 100 ms
#                      kept round 1 past the row (lapq_lat1 lap 2), both rows without a cut.  Empty (default) = no
#                      delay.  Recorded in the row's variant term.
PT_PRE_MS=${PT_PRE_MS:-}
case "$PT_PRE_MS" in ""|[1-9]|[1-9][0-9]|[1-9][0-9][0-9]) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (PT_PRE_MS is 1-999 ms)"; exit 2 ;; esac
PT_PRE_HOLD_MS=${PT_PRE_HOLD_MS:-1000}
case "$PT_PRE_HOLD_MS" in [1-9][0-9]|[1-9][0-9][0-9]|[1-9][0-9][0-9][0-9]) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (PT_PRE_HOLD_MS is 10-9999 ms)"; exit 2 ;; esac
SYNC1_HOLD_S=${SYNC1_HOLD_S:-}
SYNC1_GO=${SYNC1_GO:-0}
[ "$SYNC1_GO" != 1 ] || [ -n "$SYNC1_HOLD_S" ] || { echo "RESULT: ABORT label=$LABEL stage=args (SYNC1_GO needs SYNC1_HOLD_S)"; exit 2; }
TCP_SSAI=${TCP_SSAI:-}
case "$TCP_SSAI" in ""|0|1) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (TCP_SSAI is 0 or 1)"; exit 2 ;; esac
MAPLOG=${MAPLOG:-0}
ZOMBIE_PRERESOLVE=${ZOMBIE_PRERESOLVE:-0}
SCSI_TMO_S=${SCSI_TMO_S:-}
case "$SYNC1_HOLD_S" in ""|[0-9]|[0-9][0-9]) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (SYNC1_HOLD_S is whole seconds)"; exit 2 ;; esac
case "$SCSI_TMO_S" in ""|[1-9]|[1-9][0-9]) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (SCSI_TMO_S is whole seconds, 1-99)"; exit 2 ;; esac
[ -z "$SCSI_TMO_S" ] || [ "$FLAP_MODE" != link ] || { echo "RESULT: ABORT label=$LABEL stage=args (SCSI_TMO_S needs FLAP_MODE zombie or delay)"; exit 2; }
[ -z "$PT_PRE_MS" ] || { [ "$FLAP_MODE" != link ] && [ "$ZOMBIE_PRERESOLVE" = 1 ]; } || { echo "RESULT: ABORT label=$LABEL stage=args (PT_PRE_MS needs FLAP_MODE zombie or delay and ZOMBIE_PRERESOLVE=1)"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
# A flapping arm is a variant: run.sh records MXFS_TEST_ENV (tests/lib/run_variant.sh) and the board never grades a
# release from it.  Without this the flap arms of lapq_dfl1 landed as plain default dir_reuse_coherency runs, and a
# failure under an injected path fault turned the release row red
# (D-HARNESS-HOST-LOAD-AND-PATH-FLAP-ARMS-BOARD-AS-PLAIN-DEFAULT-RUNS).  run.sh hands MXFS_TEST_ENV to every row as
# NAME=value assignments, so the term is one assignment with no spaces that no row reads.  NOFLAP=1 (the control
# arm, no cut) stays a plain run.  MXFS_VARIANT_SELFTEST=1 prints the variant run.sh would record and exits before
# anything touches a link or the pool (tests/harness_variant_selftest.sh).
if [ "$FLAP_MODE" = link ]; then fterm=net_${FLAP_NET}_down${FLAP_S}s; else fterm=net_${FLAP_NET}_${FLAP_MODE}${DELAY_MS}ms_hold${HOLD_S}s${SCSI_TMO_S:+_scsitmo${SCSI_TMO_S}s}${TCP_SSAI:+_ssai$TCP_SSAI}${PT_PRE_MS:+_pre${PT_PRE_MS}ms_for${PT_PRE_HOLD_MS}ms}; fi
[ "${NOFLAP:-0}" = 1 ] || export MXFS_TEST_ENV="${MXFS_TEST_ENV:+$MXFS_TEST_ENV }MXFS_INJECT_PATH_FLAP=${fterm}_gap${GAP_S}s${CUT_AT:+_at$CUT_AT}"
# IOTRACE=1 also has the row log each round's directory block map (DRC_DIR_BMAP, tests/suite/dir_reuse_coherency.sh)
[ "${IOTRACE:-0}" = 1 ] && export MXFS_TEST_ENV="${MXFS_TEST_ENV:+$MXFS_TEST_ENV }DRC_DIR_BMAP=1"
# the suite's own test knobs travel the same way (run.sh hands each NAME=value to the row)
[ -z "$SYNC1_HOLD_S" ] || [ "$SYNC1_HOLD_S" = 0 ] || export MXFS_TEST_ENV="${MXFS_TEST_ENV:+$MXFS_TEST_ENV }DRC_SYNC1_HOLD_S=$SYNC1_HOLD_S"
[ "$SYNC1_GO" != 1 ] || export MXFS_TEST_ENV="${MXFS_TEST_ENV:+$MXFS_TEST_ENV }DRC_SYNC1_GO_FILE=/dev/shm/drc_sync1_go"
[ "$MAPLOG" != 1 ] || export MXFS_TEST_ENV="${MXFS_TEST_ENV:+$MXFS_TEST_ENV }DRC_MAPLOG=1"
if [ "${MXFS_VARIANT_SELFTEST:-0}" = 1 ]; then
    MXFS_KEEP_ARTIFACTS=1 MXFS_PRINT_VARIANT=1 ./run.sh "$CONFIG" --pool dir_reuse_coherency < /dev/null
    exit $?
fi
NODES_CSV=${MXFS_NODE_LIST:-}
[ -n "$NODES_CSV" ] || { echo "RESULT: ABORT label=$LABEL stage=pool (no MXFS_NODE_LIST: run it from a lap queue with a '#@pool' line)"; exit 2; }
NODES=${NODES_CSV//,/ }
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_drcflap_$LABEL
mkdir -p "$OUT" || exit 2
say() { echo "$(date -u +%FT%TZ) $*" | tee -a "$OUT/log"; }
setlink() {  # <a|b> <up|down>: that network on every node at once; 0 only if every node took it
    local n p pids=() bad=0
    for n in $NODES; do
        timeout 30 scripts/san_net.sh link "$n" "$1" "$2" >> "$OUT/links.log" 2>&1 &
        pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p" || bad=1; done
    echo "$(date -u +%FT%T.%3NZ) network $1 $2 rc=$bad" >> "$OUT/flaps.txt"
    return "$bad"
}
allup() { setlink a up; setlink b up; }
# FLAP_NET=active: each node's I/O-carrying network, from its path counters over 1 s (the path whose completed
# reads+writes moved more; the heartbeat alone moves it every second), as 'a', 'b' or '?'
PORTAL_A=""; PORTAL_B=""
if [ "$PERNODE" = 1 ]; then
    . tools/mxfs_lab.sh
    PORTAL_A="$(lab_need san a | cut -d, -f2).1"; PORTAL_B="$(lab_need san b | cut -d, -f2).1"
fi
active_net() {  # <node> -> a | b | ?
    [ "$FLAP_NET" = pt ] && { pt_net "$1"; return; }
    timeout 20 tools/mxfs_sshpass.sh "$1" "sh /src/mxfs/tests/mpath/pathstate.sh ${MXFS_DEV:-/dev/mapper/mpatha}; sleep 1; sh /src/mxfs/tests/mpath/pathstate.sh ${MXFS_DEV:-/dev/mapper/mpatha}" < /dev/null 2>/dev/null |
        awk -v pa="$PORTAL_A" -v pb="$PORTAL_B" '
            /^PATH / { p = ""; r = 0; w = 0
                       for (i = 2; i <= NF; i++) { split($i, kv, "="); if (kv[1] == "portal") p = kv[2]; if (kv[1] == "reads") r = kv[2]; if (kv[1] == "writes") w = kv[2] }
                       if (p in first) d[p] = r + w - first[p]; else first[p] = r + w }
            END { da = (pa in d) ? d[pa] : -1; db = (pb in d) ? d[pb] : -1
                  if (da > db && da > 0) print "a"; else if (db > da && db > 0) print "b"; else print "?" }'
}
# FLAP_NET=pt: each node's PASSTHROUGH network -- the path the module resolved for its SCSI passthrough commands, from
# its newest 'P-MPATH-RESOLVE stacked bdev M:m -> SCSI backing path H:C:T:L' line (pal/linux/kern.c
# mxfs_bdev_to_sdev, cached per map until that path goes offline or is passed over): H:C:T:L -> its sd device
# (/sys/class/scsi_device/H:C:T:L/device/block) -> the portal pathstate.sh gives that sd -> a | b | ?.
pt_net() {  # <node> -> a | b | ?
    timeout 20 tools/mxfs_sshpass.sh "$1" "h=\$(dmesg | grep -a 'P-MPATH-RESOLVE stacked bdev' | tail -1 | sed -n 's/.*SCSI backing path \\([0-9:]*\\).*/\\1/p'); s=\$(ls /sys/class/scsi_device/\$h/device/block/ 2>/dev/null | head -1); echo \"PTSD hctl=\${h:-none} sd=\${s:-none}\"; sh /src/mxfs/tests/mpath/pathstate.sh ${MXFS_DEV:-/dev/mapper/mpatha}" < /dev/null 2>/dev/null |
        awk -v pa="$PORTAL_A" -v pb="$PORTAL_B" '
            /^PTSD / { split($3, kv, "="); want = kv[2] }
            /^PATH / { s = ""; p = ""
                       for (i = 2; i <= NF; i++) { split($i, kv, "="); if (kv[1] == "sd") s = kv[2]; if (kv[1] == "portal") p = kv[2] }
                       if (s != "" && s == want) got = p }
            END { if (got == pa) print "a"; else if (got == pb) print "b"; else print "?" }'
}
# Every wait below names its own pids: a bare 'wait' also waits for the row (run.sh, $rpid) and the counter sampler,
# so lapq_r1pf1 lap 3's first cut came only after the row had ended (flaps=0, VACUOUS) and 'wait $rpid' returned 127.
PACE=$OUT/pace.txt
ROUNDS_SEEN=0
wait_mark() {  # CUT_AT: 0 once a new 'PHASE=<CUT_AT>-done' mark reaches the pace stream; 1 if the row ends first,
    # or its rounds stop: 30 s with no new mark of any phase once the row's rounds have begun (a round is ~7-12 s).
    # Until the first mark of THIS row arrives, the wait is bounded only by the pace stream's own bound ($pb): the
    # row's mount and setup before round 1 is not a stop.  lapq_g32b's three 32-node flap rows (2026-11-16) gave up
    # here at 03:52:46 with the old flat 30 s, while their round 1 began ~03:54:00 (run.sh's 'marked 1 PENDING ...
    # dir_reuse_coherency' line, which ends the start wait below, comes ~3 min before 32 nodes start round 1): 0 cuts,
    # every flap row VACUOUS.  The lines dmesg -w replays from the ring at the stream's start (earlier rows' marks) are
    # already in the file before the first call, so they are inside n0 and never count as this row's rounds.
    local n0 s=$SECONDS m n nl last=$SECONDS
    n0=$(wc -l < "$PACE"); nl=$n0
    while :; do
        kill -0 "$rpid" 2>/dev/null || return 1
        m=$(tail -n +$((n0 + 1)) "$PACE" | grep -a -m1 "PHASE=${CUT_AT}-done")
        [ -n "$m" ] && { ROUNDS_SEEN=1; echo "$(date -u +%FT%T.%3NZ) paced on [${m:0:120}]" >> "$OUT/flaps.txt"; return 0; }
        n=$(wc -l < "$PACE")
        [ "$n" != "$nl" ] && { nl=$n; last=$SECONDS; ROUNDS_SEEN=1; }
        if [ "$ROUNDS_SEEN" = 1 ]; then
            [ $((SECONDS - last)) -lt 30 ] || return 1
        else
            [ $((SECONDS - s)) -lt "${pb:-360}" ] || return 1
        fi
        sleep 0.1
    done
}
pt_pre_set() {  # <node> <a|b>: PT_PRE_MS's egress delay on that node's NIC of that network, ahead of its cut
    local rc=0 mac nic ip4
    read -r mac nic ip4 < "$OUT/zcache/${1}_$2" 2>/dev/null
    if [ -n "$nic" ]; then
        timeout 20 tools/mxfs_sshpass.sh "$1" "tc qdisc replace dev $nic root netem delay ${PT_PRE_MS}ms limit 1000000 && echo TC_OK" < /dev/null 2>&1 | grep -q TC_OK || rc=1
    else
        rc=1
    fi
    echo "$(date -u +%FT%T.%3NZ) epoch=$(date +%s.%N) node=$1 net=$2 act=pre-delay nic=${nic:-?} delay_ms=$PT_PRE_MS hold_ms=$PT_PRE_HOLD_MS rc=$rc" >> "$OUT/cuts.txt"
    return "$rc"
}
zombie_set() {  # <node> <a|b> <on|off> <active_before>: FLAP_MODE zombie/delay on one node's path (see FLAP_MODE)
    # on: the guest's qdisc delay on that NIC, then (zombie) the host mute; off: the mute lifted, then the qdisc's
    # counters kept ($OUT/tc_<node>.txt: how many frames it sent while the path was failed) and the qdisc removed
    local n=$1 k=$2 mac nic rc=0 ip4="" portal scsi=""
    if [ "$ZOMBIE_PRERESOLVE" = 1 ] && [ -s "$OUT/zcache/${n}_$k" ]; then
        read -r mac nic ip4 < "$OUT/zcache/${n}_$k"
    else
        mac=$(timeout 30 scripts/san_net.sh mac "$n" "$k" 2>/dev/null | tr -d '\r\n' | tr 'A-F' 'a-f')
        nic=$(timeout 20 tools/mxfs_sshpass.sh "$n" "ip -o link" < /dev/null 2>/dev/null | awk -v m="$mac" 'tolower($0) ~ m { sub(":$", "", $2); print $2; exit }')
    fi
    [ -n "$mac" ] && [ -n "$nic" ] || { echo "$(date -u +%FT%T.%3NZ) node=$n net=$k act=$FLAP_MODE-$3 NO-NIC mac=[$mac]" >> "$OUT/cuts.txt"; return 1; }
    if [ "$k" = a ]; then portal=$PORTAL_A; else portal=$PORTAL_B; fi
    if [ "$3" = on ]; then
        [ -n "$ip4" ] || ip4=$(timeout 20 tools/mxfs_sshpass.sh "$n" "ip -4 -o addr show dev $nic" < /dev/null 2>/dev/null | awk '{ sub("/.*", "", $4); print $4; exit }')
        if [ "$SYNC1_GO" = 1 ]; then
            timeout 20 tools/mxfs_sshpass.sh "$n" "tc qdisc replace dev $nic root netem delay ${DELAY_MS}ms limit 1000000 && touch /dev/shm/drc_sync1_go && echo TC_OK" < /dev/null 2>&1 | grep -q TC_OK || rc=1
        else
            timeout 20 tools/mxfs_sshpass.sh "$n" "tc qdisc replace dev $nic root netem delay ${DELAY_MS}ms limit 1000000 && echo TC_OK" < /dev/null 2>&1 | grep -q TC_OK || rc=1
        fi
        [ "$FLAP_MODE" = zombie ] && { timeout 30 scripts/san_net.sh mute "$n" "$k" on >> "$OUT/links.log" 2>&1 || rc=1; }
        if [ -n "$SCSI_TMO_S" ]; then
            # the cut path's SCSI device on this node (the path whose portal is this network's), its timeout set
            # for the hold; the value it had is kept beside the cut and put back at the restore
            scsi=$(timeout 20 tools/mxfs_sshpass.sh "$n" "sd=\$(sh /src/mxfs/tests/mpath/pathstate.sh $DEV | awk -v p=$portal '/^PATH / { s = \"\"; q = \"\"; for (i = 2; i <= NF; i++) { split(\$i, kv, \"=\"); if (kv[1] == \"sd\") s = kv[2]; if (kv[1] == \"portal\") q = kv[2] } if (q == p) print s }' | head -1); f=/sys/block/\$sd/device/timeout; w=\$(cat \$f 2>/dev/null); echo $SCSI_TMO_S > \$f 2>/dev/null && echo \"SCSITMO sd=\$sd was=\$w now=\$(cat \$f)\"" < /dev/null 2>/dev/null | grep -a '^SCSITMO ' | tail -1)
            [ -n "$scsi" ] || rc=1
            echo "${scsi:-SCSITMO none}" | awk '{ print $3 }' | cut -d= -f2 > "$OUT/zscsi_${n}_$k"
        fi
        echo "$(date -u +%FT%T.%3NZ) epoch=$(date +%s.%N) node=$n net=$k act=$FLAP_MODE-on nic=$nic ip=${ip4:-?} delay_ms=$DELAY_MS active_before=$4 rc=$rc${SCSI_TMO_S:+ scsi=[${scsi:-none}]}" >> "$OUT/cuts.txt"
    else
        [ "$FLAP_MODE" = zombie ] && { timeout 30 scripts/san_net.sh mute "$n" "$k" off >> "$OUT/links.log" 2>&1 || rc=1; }
        if [ -n "$SCSI_TMO_S" ]; then
            w=$(cat "$OUT/zscsi_${n}_$k" 2>/dev/null); case "$w" in [1-9]*) ;; *) w=30 ;; esac
            scsi=$(timeout 20 tools/mxfs_sshpass.sh "$n" "sd=\$(sh /src/mxfs/tests/mpath/pathstate.sh $DEV | awk -v p=$portal '/^PATH / { s = \"\"; q = \"\"; for (i = 2; i <= NF; i++) { split(\$i, kv, \"=\"); if (kv[1] == \"sd\") s = kv[2]; if (kv[1] == \"portal\") q = kv[2] } if (q == p) print s }' | head -1); f=/sys/block/\$sd/device/timeout; echo $w > \$f 2>/dev/null && echo \"SCSITMO sd=\$sd restored=\$(cat \$f)\"" < /dev/null 2>/dev/null | grep -a '^SCSITMO ' | tail -1)
            [ -n "$scsi" ] || rc=1
        fi
        { echo "== $(date -u +%FT%T.%3NZ) node=$n net=$k nic=$nic"
          timeout 20 tools/mxfs_sshpass.sh "$n" "tc -s qdisc show dev $nic; tc qdisc del dev $nic root && echo TC_DEL_OK" < /dev/null 2>&1; } >> "$OUT/tc_$n.txt"
        grep -q TC_DEL_OK "$OUT/tc_$n.txt" || rc=1
        echo "$(date -u +%FT%T.%3NZ) node=$n net=$k act=$FLAP_MODE-off nic=$nic rc=$rc${SCSI_TMO_S:+ scsi=[${scsi:-none}]}" >> "$OUT/cuts.txt"
    fi
    return "$rc"
}
cut_active() {  # one flap of FLAP_NET=active: every node loses the path carrying its I/O for FLAP_S; 0 if all took
    # it, 3 if CUT_AT is set and the row ended (or its rounds stopped) before the mark came: no cut was made
    local n k p pids=() bad=0 nd=$(mktemp -d)
    for n in $NODES; do ( active_net "$n" > "$nd/$n" ) & pids+=($!); done
    for p in "${pids[@]}"; do wait "$p"; done
    if [ -n "$CUT_AT" ] && ! wait_mark; then
        echo "$(date -u +%FT%T.%3NZ) no ${CUT_AT}-done mark (row ended or rounds stopped): no cut" >> "$OUT/flaps.txt"
        rm -rf -- "$nd"
        return 3
    fi
    pids=()
    if [ -n "$PT_PRE_MS" ]; then
        # the pre-cut delay on each node's to-be-cut NIC, held PT_PRE_HOLD_MS; the cut below replaces it in place
        for n in $NODES; do
            k=$(cat "$nd/$n"); [ "$k" = a ] || [ "$k" = b ] || k=a
            pt_pre_set "$n" "$k" &
            pids+=($!)
        done
        for p in "${pids[@]}"; do wait "$p" || bad=1; done
        pids=()
        sleep "$(awk -v m="$PT_PRE_HOLD_MS" 'BEGIN { printf "%.3f", m / 1000 }')"
    fi
    for n in $NODES; do
        k=$(cat "$nd/$n"); [ "$k" = a ] || [ "$k" = b ] || k=a    # no I/O seen: cut a, recorded as such
        echo "$k" > "$nd/$n.net"
        if [ "$FLAP_MODE" = link ]; then
            echo "$(date -u +%FT%T.%3NZ) node=$n net=$k act=down active_before=$(cat "$nd/$n")" >> "$OUT/cuts.txt"
            timeout 30 scripts/san_net.sh link "$n" "$k" down >> "$OUT/links.log" 2>&1 &
        else
            ( zombie_set "$n" "$k" on "$(cat "$nd/$n")" ) &
        fi
        pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p" || bad=1; done
    if [ "$FLAP_MODE" = link ]; then sleep "$FLAP_S"; else sleep "$HOLD_S"; fi
    pids=()
    for n in $NODES; do
        k=$(cat "$nd/$n.net")
        if [ "$FLAP_MODE" = link ]; then
            echo "$(date -u +%FT%T.%3NZ) node=$n net=$k act=up" >> "$OUT/cuts.txt"
            timeout 30 scripts/san_net.sh link "$n" "$k" up >> "$OUT/links.log" 2>&1 &
        else
            ( zombie_set "$n" "$k" off "" ) &
        fi
        pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p" || bad=2; done
    echo "$(date -u +%FT%T.%3NZ) cut_active rc=$bad" >> "$OUT/flaps.txt"
    rm -rf -- "$nd"
    return "$bad"
}
after_active() {  # after the settle: each node's I/O-carrying network now (a failover moved it)
    local n p pids=() nd=$(mktemp -d)
    for n in $NODES; do ( active_net "$n" > "$nd/$n" ) & pids+=($!); done
    for p in "${pids[@]}"; do wait "$p"; done
    for n in $NODES; do echo "$(date -u +%FT%T.%3NZ) node=$n act=after active_after=$(cat "$nd/$n")" >> "$OUT/cuts.txt"; done
    rm -rf -- "$nd"
}

say "=== dir_reuse_path_flap label=$LABEL config=$CONFIG nodes=$NODES_CSV flap_s=$FLAP_S gap_s=$GAP_S min_flaps=$MIN_FLAPS out=$OUT ==="
allup || { echo "RESULT: ABORT label=$LABEL stage=links (could not put every path up first; $OUT/links.log) evidence=$OUT"; exit 2; }
SSAI_DONE=0
ssai_restore() {  # once: every node back on the value it had (also on any exit, a lap's bound killing it included)
    [ -n "$TCP_SSAI" ] && [ "$SSAI_DONE" = 0 ] || return 0
    SSAI_DONE=1
    local n w
    for n in $NODES; do
        w=$(awk -v n="$n" '$1 == n && $2 == "SSAI" { sub("was=", "", $3); print $3 }' "$OUT/tcp_ssai.txt" 2>/dev/null | tail -1)
        [ -n "$w" ] && timeout 20 tools/mxfs_sshpass.sh "$n" "sysctl -qw net.ipv4.tcp_slow_start_after_idle=$w; echo \"$n restored=\$(sysctl -n net.ipv4.tcp_slow_start_after_idle)\"" < /dev/null 2>/dev/null | grep -a 'restored=' >> "$OUT/tcp_ssai.txt"
    done
}
if [ -n "$TCP_SSAI" ]; then
    trap 'ssai_restore' EXIT
    trap 'ssai_restore; exit 143' TERM
    trap 'ssai_restore; exit 130' INT
    # each node's value kept beside the evidence and put back after the row
    for n in $NODES; do
        timeout 20 tools/mxfs_sshpass.sh "$n" "w=\$(sysctl -n net.ipv4.tcp_slow_start_after_idle); sysctl -qw net.ipv4.tcp_slow_start_after_idle=$TCP_SSAI && echo \"SSAI was=\$w now=\$(sysctl -n net.ipv4.tcp_slow_start_after_idle)\"" < /dev/null 2>/dev/null | grep -a '^SSAI ' | tail -1 | sed "s/^/$n /" >> "$OUT/tcp_ssai.txt"
    done
    [ "$(grep -c " now=$TCP_SSAI\$" "$OUT/tcp_ssai.txt" 2>/dev/null)" = "$(echo $NODES | wc -w)" ] ||
        { echo "RESULT: ABORT label=$LABEL stage=tcp_ssai (not every node took tcp_slow_start_after_idle=$TCP_SSAI; $OUT/tcp_ssai.txt) evidence=$OUT"; exit 2; }
fi
# KEEP_KMSG (1): every node's kernel log followed into a file on the node (dmesg --follow, from a dump of the ring)
# from before the row starts to its end, then kept as $OUT/kmsg_<node>.txt.gz.  run.sh keeps only the ring it reads
# at the row's end (kernlog_<node>.gz), and a row with IOTRACE=1/MAPLOG=1 and the create load writes more than the
# 16 MiB ring holds: lapq_lat3 lap 2's kernlog_test25.gz began at 02:14:01, 36 s after the row's first cut, so that
# cut's passthrough failures, zeroed images or shutdown could not be graded at all.  A follower a killed earlier
# row left behind is stopped first.  0 = no follower (the control: the ring alone).
KEEP_KMSG=${KEEP_KMSG:-1}
KF=/root/drcflap_kmsg.$LABEL.txt
if [ "$KEEP_KMSG" = 1 ]; then
    kpids=()
    for n in $NODES; do
        timeout 20 tools/mxfs_sshpass.sh "$n" "for f in /root/drcflap_kmsg.*.txt.pid; do [ -s \"\$f\" ] && kill \$(cat \"\$f\") 2>/dev/null; rm -f \"\$f\" \"\${f%.pid}\"; done; nohup dmesg --follow -T < /dev/null > $KF 2>/dev/null & echo \$! > $KF.pid; sleep 1; echo \"KF_STARTED pid=\$(cat $KF.pid) lines=\$(wc -l < $KF)\"" < /dev/null 2>/dev/null | grep -a '^KF_STARTED' | sed "s/^/$n /" >> "$OUT/kmsg_follow.txt" &
        kpids+=($!)
    done
    for p in "${kpids[@]}"; do wait "$p"; done
    [ "$(grep -c 'KF_STARTED pid=[0-9]' "$OUT/kmsg_follow.txt" 2>/dev/null)" = "$(echo $NODES | wc -w)" ] ||
        { echo "RESULT: ABORT label=$LABEL stage=kmsg_follow (not every node started its kernel-log follower; $OUT/kmsg_follow.txt) evidence=$OUT"; exit 2; }
    say "KEEP_KMSG: kernel-log followers started on $(echo $NODES | wc -w) nodes ($KF)"
fi
touch "$OUT/start.stamp"
MXFS_KEEP_ARTIFACTS=1 ./run.sh "$CONFIG" --pool dir_reuse_coherency > "$OUT/run.log" 2>&1 < /dev/null &
rpid=$!
# the row's own preflight and mount check run first; the flapping starts once the row's workload has begun
for i in $(seq 1 60); do
    grep -aq -E 'dir_reuse_coherency|ROUND|round' "$OUT/run.log" 2>/dev/null && break
    kill -0 "$rpid" 2>/dev/null || break
    sleep 1
done
sleep 5
# Only network a flaps; b stays up.  lapq_dfl1 (2026-11-10) alternated a and b with 4 s gaps: a cut path's iSCSI
# session times out its recovery in 2 s, the SCSI device goes offline, and it is back only after iscsid logs the
# session in again, which took longer than the gap, so b's cut left every node with no path at all (test1:
# 'Failing path 8:0' 03:00:48, 'Failing path 8:16' 03:00:56, then dm-1 I/O errors and 'log I/O error -5') - a
# total outage, not a path fault, and the later preps found the device still failing (EIO).  Now each cut of a is
# followed, once a is back up, by a bounded wait for every node to show 2 usable paths again (pathstate.sh, as the
# path rows' wait_usable), so every flap is one whole failover and reinstatement under the row's reads.
DEV=${MXFS_DEV:-/dev/mapper/mpatha}
# the volume's AG count against the node count: with fewer AGs than nodes, inode allocation folds two nodes onto
# one AG (mxfs_ag_inode_owned: slot % agcount), so their inodes can share an inode cluster (the 2026-09-04 rig LUN
# had 24-25 AGs for 32 nodes; today's 32-node pool LUN has more AGs than nodes)
first=${NODES%% *}
# (the build under test's own checker when run.sh is handed one: MXFS_TOOLS_DIR, an old release's tools)
agcount=$(timeout 30 tools/mxfs_sshpass.sh "$first" "${MXFS_TOOLS_DIR:-/src/mxfs/tools}/chk_mxfs --geometry $DEV 2>/dev/null" < /dev/null 2>/dev/null | grep -a -o 'agcount=[0-9]*' | head -1 | cut -d= -f2)
say "geometry: agcount=${agcount:-unread} nodes=$(echo $NODES | wc -w) (read on $first)"
# CUT_AT: the first node's round marks as they are written, for wait_mark.  Bounded on both ends by the row's own
# bound (its config-lock wait + 120 s budget + 60 s settle + 60 s of reads): the remote dmesg cannot outlive it.
PACEPID=""
if [ -n "$CUT_AT" ]; then
    : > "$PACE"
    pb=$(( ${MXFS_CONFIG_LOCK_WAIT_S:-0} + 240 ))
    timeout "$pb" tools/mxfs_sshpass.sh "$first" "timeout $pb dmesg -w | grep -a --line-buffered mxfs-DRCph" < /dev/null >> "$PACE" 2>/dev/null &
    PACEPID=$!
    say "pace: following $first's mxfs-DRCph marks (bound ${pb}s) into $PACE, cuts on PHASE=${CUT_AT}-done"
fi
usable_all() {  # <bound_s> -> 0 once every node shows 2 usable paths
    # every node is asked at once: one ssh per node in turn took ~1 s each, 32+ s a pass at 32 nodes, which alone
    # used up most of a flap cycle and left a 200 s row short of its MIN_FLAPS
    local s=$SECONDS n u ok p pids nd
    while [ $((SECONDS - s)) -lt "$1" ]; do
        nd=$(mktemp -d); pids=()
        for n in $NODES; do
            ( timeout 20 tools/mxfs_sshpass.sh "$n" "sh /src/mxfs/tests/mpath/pathstate.sh $DEV" < /dev/null 2>/dev/null | sed -n 's/^PATHS .* usable=\([0-9]*\).*/\1/p' | tail -1 > "$nd/$n" ) &
            pids+=($!)
        done
        for p in "${pids[@]}"; do wait "$p"; done
        ok=1
        for n in $NODES; do
            u=$(cat "$nd/$n" 2>/dev/null)
            [ "${u:-0}" -ge 2 ] || { ok=0; break; }
        done
        rm -rf -- "$nd"
        [ "$ok" = 1 ] && return 0
        sleep 2
    done
    return 1
}
flaps=0; settle_fail=0
# the fork-audit counters are module parameters, and run.sh's re-prep unloads the module before this script reads
# them after the row (lapq_dfl1 read 'none' on every node), so they are sampled every 10 s while the row runs and
# the last sample taken with the module loaded is reported
FSAMP=$OUT/fork_samples.txt
# Each counter is printed as name=value, 'none' where the loaded module lacks it.  stale_total / btree_audits: the
# inode-flush fork audit; unlogged_ext / unlogged_btree: of its hits, the forks NOT logged in that flush (each one a
# stale fork a build before 0.75.46 wrote to the platter; dbg_iflush_fork_publish_skip=1 leaves them stale today);
# reload_protect: reloads that kept a cluster buffer carrying uncheckpointed changes to a co-resident inode (the
# precondition of that stale fork).  publish_skip is the arm's switch as the module reads it.  slot_skip is the
# other one (dbg_kept_slot_whole_skip: the protected reload leaves the kept slot as it was), and slot_refreshed /
# slot_skipped count the kept slots that reload rewrote or, with slot_skip, left stale: without slot_skip=1 the
# refresh keeps every kept slot fresh and no stale fork can form (lapq_dfs1).  slot_stale_tracked /
# slot_stale_written: kept slots left stale, and inode-cluster writes that carried one unchanged on behalf of another
# inode (the cluster-write route, which unlogged_ext cannot see; xfs/xfs_mxfs_reload.c mxfs_kept_slot_stale_write_check).
# gen_g1 / gen_g2: the two pre-0.89.76 generation-order switches as the module reads them (dbg_recycle_gen_newer_only,
# dbg_evict_ring_gen_le); flip_reg / flip_open: their uncapped exposure counters, counted in every setting
# (recycle_gen_flip_reg: a regular-file recycle the old order decides the other way; ring_gen_flip_open: an open
# other-incarnation shell the old ring order would poison); flip_regshell: of flip_reg, those whose in-core shell was a
# regular file too (recycle_gen_flip_regshell, the R3 case without a directory's shell reused as a file).  rhold: dbg_reclaim_hold as the module reads it (the R3
# forcing: evicted inodes stay reclaimable shells across the round's drop_caches, no reference taken).  sz_above /
# sz_sever: reloads of a regular file whose VFS size was above the platter's, without and with pending data
# (reload_size_above_disk / reload_size_sever_seen; counting only, the R2 instrument).
# The emulated 2026-09-04 release state, read back so a row shows it ran it: rland / pcwg (reg_release_land,
# pub_claim_write_guard: 0/0 is the build before the regular-file release landing and the publish-claim write mask),
# ipu (incarn_poison_unexposed: 0 = only exposed shells poisoned), tee (tenure_end_evict: 0 = extent-tree blocks kept
# across a grant's end, before 0.87.6); rel_undurable: regular-file EX releases that returned with the core not landed
# (reg_rel_undurable, the natural route by which a writer's dirty core outlives its release).
# R5, the free from a dead life's extent map (H-LC1, fixed by recycle_poisoned_reread): reread / sideread /
# adopt_refuse / prw are the four switches as the module reads them (recycle_poisoned_reread, recycle_stale_sideread,
# recycle_adopt_fail_refuse, poison_retire_wait: all 0 is the code as it was before those fixes); rp_kept / rp_adopted /
# rp_refused count poisoned-shell recycles kept unread, re-read and adopted, or refused (the entry); fo_susp / fo_stale
# / fo_kept count inode-attributed frees that failed the owner check, those from a map marked stale (i_dlm_stale
# over-approximates: it is set on every grant release), and those from a life whose poisoned recycle was kept (the
# effect: a dead life's map freeing); skip_dblfree counts P3-SKIP-DBLFREE (a free that found its range already free,
# the victim's later free).  The dead-incarnation reason (why & 0x4) has no counter; the kept rings are read for it
# below (fo_dead).  rp_current: poisoned recycles whose re-read found the shell's own live generation.  fp_left /
# fp_shots: dbg_recycle_force_poison's remaining budget and the shots it took since load (the forcing that turns a
# file shell's non-create recycle into the poisoned, unmarked shape; with dbg_reclaim_hold it has shells to act on).
# The round-7 reachability census (counting only, every one since load; xfs/xfs_icache.c, xfs/xfs_mxfs_bast.c):
# inact_stale (inact_stalemap_seen): inactivations that reached the truncate with the map marked stale, R5's other
# entry beside fo_stale; c_exrel (census_ex_rel_reg): regular-file EX releases reaching the release's core flush, the
# population rel_undurable is drawn from; for R3, of regular-file shells: c3_rcl / c3_rcl_fg the reclaim walk freed
# (all, and in a task's own context: drop_caches or direct reclaim), c3_sk_<why> it left in cache (sick, the hold,
# ILOCK busy, flushing, log-pinned, dirty, a publication obligation) and c3_sk_fg of those in a task's own context,
# c3_rec / c3_rec_nc / c3_rec_unread recycled (all, non-create, non-create with neither stale mark nor poison: image
# kept unread), c3_rec_other re-reads that met a live image of another incarnation (R3's event), and c3_shells the
# shells/dirty/pinned/flushing/pubob/live gauge at the sample.
# The round-7 revert controls (/mxfs/evidence/round7_revert_candidates.txt): bsw / ivs are the switches as the module
# reads them (dbg_bmbt_scan_write_stale, the 0.87.5 stale-buffer skip undone; dbg_iomap_valid_skip, the 0.89.60
# buffered-write mapping revalidation undone); bs_written / bs_skip count stale held bmbt buffers the scan wrote home
# or declined (bmbt_scan_stale_written / bmbt_scan_stale_skip), iv_skipped the mappings handed out with no revalidation
# hook, iv_refused the mappings the hook found stale (the default arm's exposure).  A build without them reads 'none'.
# The lookup-rebind check (xfs/xfs_mxfs_ag_unlock.c, xfs/xfs_inode.c): lrv is lookup_rebind_verify as the module reads
# it (0 = a lookup returns the inode unchecked, the control); lrb counts lookups whose directory grant was lost
# between reading the entry and getting the inode, and it counts in both arms, so it is the exposure; lrb_chg counts
# those whose entry, read again, was gone or named another number or incarnation: the lookups the control would have
# bound to the wrong inode (counted only with lrv=1); lrb_exh lookups that gave up with ESTALE; lrb_agr those settled
# by two agreeing reads.  owg is dir_owed_reload_gate, owed / owed_unl the operations it held for an owed directory
# reload and those whose reload never landed.
# The round-7 open-question census (r7_census, xfs/xfs_mxfs_dir_evict.c; 0 = off, every counter then stays 0): r7 is
# the switch as the module reads it.  A6a r7_zrel / r7_zhit / r7_zbuf: EX directory releases counted, those with a
# DATA/LEAF buffer still IN_AIL after the release's data-block flush, and the buffers.  A6b r7_clwr / r7_clwr_reg:
# inode-cluster writes FUA-verified and those carrying a regular-file slot; r7_clob_log / _bli / _rec / _oth /
# r7_clob_nonreg: slots written behind the platter (regular file logged, buffer-logged only, recovery-owned,
# whole/merged path; non-regular).  B6 r7_lsh / r7_lsh_pg / r7_lsh_regpg: live mode-0 shells reloaded in place, those
# holding pages, those adopted as a regular file with the pages kept.  A1Q2 r7_ret119 / r7_ret17b: regular files
# retired by the P119/P17B flush skips; r7_eo / r7_eo_join / r7_eo_behind / r7_eo_rdfail: EX regular-file release
# early-outs, those after a retire, those whose platter core was behind, failed side reads.  A8 r7_seedp /
# r7_seed_behind / r7_seed_rdfail: change-count seeds from a protected cached copy, those below the platter, failed
# side reads.  Class 1 (cached-cluster installs, item round7-cached-cluster-install-loop): r7_ocs is
# inode_cluster_owned_skip as the module reads it (0 = the same-build control); r7_ci_p91 / r7_ci_own regular files an
# iget cache miss built from a cached cluster buffer with no platter read (P91 keep, owned-skip case); r7_ci_gen (of
# which r7_ci_gen_pfree with the platter slot free) / r7_ci_ccb / r7_ci_cca / r7_ci_size how the cached image differed
# from a platter side read (generation, r7_ci_gen_ahead those with the cached changecount above the platter's: the
# node's own unlanded life, not counted as differing; same life, platter or cached changecount higher; size);
# r7_ci_reload those followed by a completed reload that read the platter and adopted it before their first data map,
# r7_ci_reload_kept those whose only completed reloads kept the image; r7_fm first data maps (r7_fm_eof first reads
# at or past the in-core size, which map nothing), r7_fm_norel with no adopting reload before, r7_fm_diff /
# r7_fm_diff_norel whose install had differed (and with no adopting reload), r7_fm_ex under the node's own EX (not
# compared), r7_fm_behind maps from an in-core image the platter had moved past (P-R7-CINST-BEHIND; r7_fm_behind_pfree
# with the platter slot free, a number freed after the lookup), r7_fm_gen_ahead another life with the in-core count
# above the platter's, r7_fm_size same changecount but another size; _rdfail failed side reads.  Class 2 (the cluster-write path): r7_c2_cp* the
# cluster-authority passenger totals (writes with passengers, unlogged, PR-held, generation mismatch, no in-core, and
# slots skipped / declined / refused), r7_c2_incarn_mm logged images of another incarnation (P-LOGWR-INCARN-MISMATCH),
# r7_c2_lwr / r7_c2_lwr_noc logged slots written and those with no in-core inode, r7_c2_ub1_found / _regr,
# r7_c2_rs1_landed, r7_c2_relmark_regr and r7_c2_pcw_masked the module's own counters of those names (the _regr ones
# count only with r7_census or dino_clobber_check on).  The sparse-record inode pick (xfs/libxfs/xfs_ialloc.c): dph is dbg_dialloc_pick_holes (1 = the hole-blind
# pick, the control), fsc dbg_force_sparse_carve; hmask counts sparse records met with hole bits under a free inode
# (the exposure, both arms), hpick picks that landed in a hole (control only).
CNT_CMD='p=/sys/module/mxfs/parameters; for c in reg_release_land:rland pub_claim_write_guard:pcwg incarn_poison_unexposed:ipu tenure_end_evict:tee reg_rel_undurable:rel_undurable dbg_reclaim_hold:rhold reload_size_above_disk:sz_above reload_size_sever_seen:sz_sever iflush_fork_stale_total:stale_total iflush_fork_btree_audits:btree_audits iflush_fork_unlogged_ext:unlogged_ext iflush_fork_unlogged_btree:unlogged_btree reload_protect_total:reload_protect dbg_iflush_fork_publish_skip:publish_skip dbg_kept_slot_whole_skip:slot_skip kept_slot_whole_refreshed:slot_refreshed kept_slot_whole_skipped:slot_skipped kept_slot_stale_tracked:slot_stale_tracked kept_slot_stale_written:slot_stale_written dbg_recycle_gen_newer_only:gen_g1 dbg_evict_ring_gen_le:gen_g2 recycle_gen_flip_reg:flip_reg recycle_gen_flip_regshell:flip_regshell ring_gen_flip_open:flip_open recycle_poisoned_reread:reread recycle_stale_sideread:sideread recycle_adopt_fail_refuse:adopt_refuse poison_retire_wait:prw recycle_poisoned_kept:rp_kept recycle_poisoned_adopted:rp_adopted recycle_poisoned_refused:rp_refused recycle_poisoned_current:rp_current dbg_recycle_force_poison:fp_left recycle_force_poison_n:fp_shots free_owner_suspect:fo_susp free_owner_stalemap:fo_stale free_owner_kept:fo_kept skip_dblfree_count:skip_dblfree inact_stalemap_seen:inact_stale census_ex_rel_reg:c_exrel census_r3_rcl:c3_rcl census_r3_rcl_fg:c3_rcl_fg census_r3_skip_sick:c3_sk_sick census_r3_skip_hold:c3_sk_hold census_r3_skip_ilock:c3_sk_ilock census_r3_skip_flushing:c3_sk_flush census_r3_skip_pinned:c3_sk_pin census_r3_skip_dirty:c3_sk_dirty census_r3_skip_pubob:c3_sk_pubob census_r3_skip_fg:c3_sk_fg census_r3_rec:c3_rec census_r3_rec_nc:c3_rec_nc census_r3_rec_unread:c3_rec_unread census_r3_rec_otherinc:c3_rec_other census_r3_shells:c3_shells dbg_bmbt_scan_write_stale:bsw bmbt_scan_stale_written:bs_written bmbt_scan_stale_skip:bs_skip dbg_iomap_valid_skip:ivs iomap_valid_skipped:iv_skipped iomap_valid_refused:iv_refused lookup_rebind_verify:lrv lookup_rebind_n:lrb lookup_rebind_changed_n:lrb_chg lookup_rebind_exhausted_n:lrb_exh lookup_rebind_agreed_n:lrb_agr dir_owed_reload_gate:owg dir_owed_n:owed dir_owed_unlanded_n:owed_unl r7_census:r7 r7_zombie_rel_n:r7_zrel r7_zombie_rel_hit_n:r7_zhit r7_zombie_buf_n:r7_zbuf r7_clwr_n:r7_clwr r7_clwr_reg_n:r7_clwr_reg r7_clob_reg_logged_n:r7_clob_log r7_clob_reg_bli_n:r7_clob_bli r7_clob_reg_recov_n:r7_clob_rec r7_clob_reg_other_n:r7_clob_oth r7_clob_nonreg_n:r7_clob_nonreg r7_liveshell_n:r7_lsh r7_liveshell_pages_n:r7_lsh_pg r7_liveshell_reg_pages_n:r7_lsh_regpg r7_reg_retire_p119_n:r7_ret119 r7_reg_retire_p17b_n:r7_ret17b r7_reg_earlyout_n:r7_eo r7_reg_earlyout_joined_n:r7_eo_join r7_reg_earlyout_behind_n:r7_eo_behind r7_reg_earlyout_readfail_n:r7_eo_rdfail r7_seed_protected_n:r7_seedp r7_seed_behind_n:r7_seed_behind r7_seed_readfail_n:r7_seed_rdfail inode_cluster_owned_skip:r7_ocs r7_cinst_p91_n:r7_ci_p91 r7_cinst_owned_n:r7_ci_own r7_cinst_readfail_n:r7_ci_rdfail r7_cinst_gen_n:r7_ci_gen r7_cinst_gen_pfree_n:r7_ci_gen_pfree r7_cinst_cc_behind_n:r7_ci_ccb r7_cinst_cc_ahead_n:r7_ci_cca r7_cinst_size_n:r7_ci_size r7_cinst_gen_ahead_n:r7_ci_gen_ahead r7_cinst_reload_n:r7_ci_reload r7_cinst_reload_kept_n:r7_ci_reload_kept r7_fmap_n:r7_fm r7_fmap_eof_n:r7_fm_eof r7_fmap_behind_pfree_n:r7_fm_behind_pfree r7_fmap_gen_ahead_n:r7_fm_gen_ahead r7_fmap_noreload_n:r7_fm_norel r7_fmap_diff_n:r7_fm_diff r7_fmap_diff_noreload_n:r7_fm_diff_norel r7_fmap_ex_n:r7_fm_ex r7_fmap_behind_n:r7_fm_behind r7_fmap_size_n:r7_fm_size r7_fmap_readfail_n:r7_fm_rdfail r7_c2_clpass_writes:r7_c2_cpw r7_c2_clpass_unlogged:r7_c2_cpunl r7_c2_clpass_pr:r7_c2_cppr r7_c2_clpass_genmm:r7_c2_cpgen r7_c2_clpass_nocore:r7_c2_cpnoc r7_c2_clpass_skipped:r7_c2_cpskip r7_c2_clpass_declined:r7_c2_cpdecl r7_c2_clpass_refused:r7_c2_cpref r7_c2_logwr_incarn_mm:r7_c2_incarn_mm r7_c2_logwr_written:r7_c2_lwr r7_c2_logwr_nocore:r7_c2_lwr_noc unstaged_logged_found:r7_c2_ub1_found unstaged_logged_regressed:r7_c2_ub1_regr stale_stage_rf_landed:r7_c2_rs1_landed logwr_relmark_regressed:r7_c2_relmark_regr pub_claim_write_masked:r7_c2_pcw_masked dbg_dialloc_pick_holes:dph dbg_force_sparse_carve:fsc dialloc_holemask_n:hmask dialloc_holepick_n:hpick; do v=$(cat $p/${c%%:*} 2>/dev/null) || v=none; printf "%s=%s " ${c#*:} "${v:-none}"; done; echo'
( while kill -0 "$rpid" 2>/dev/null; do
      for n in $NODES; do
          # the line starts with rhold= (CNT_CMD's first counter), so stale_total= is matched anywhere in it:
          # a '^stale_total=' match kept no sample at all in lapq_drh1 (every node 'unread')
          v=$(timeout 10 tools/mxfs_sshpass.sh "$n" "$CNT_CMD" < /dev/null 2>/dev/null | grep -a -E '(^| )stale_total=[0-9]' | tail -1)
          [ -n "$v" ] && echo "$(date -u +%T) $n $v" >> "$FSAMP"
      done
      sleep 10
  done ) &
SAMPID=$!
# FLAP_MODE zombie/delay: the target's own count of the writes each session executed, every 0.2 s on this host, with
# each session's connection addresses every second, for tests/zombie_late_writes.py.  Bounded by the row's bound.
SCSTPID=""
if [ "$FLAP_MODE" != link ]; then
    ( sb=$(( ${MXFS_CONFIG_LOCK_WAIT_S:-0} + 400 )); s0=$SECONDS; i=0
      while [ $((SECONDS - s0)) -lt "$sb" ] && kill -0 "$rpid" 2>/dev/null; do
          t=$(date +%s.%N)
          for f in /sys/kernel/scst_tgt/targets/iscsi/*/sessions/*/write_cmd_count; do
              [ -r "$f" ] && echo "W $t ${f%/write_cmd_count} $(cat "$f" 2>/dev/null)"
          done
          if [ $((i % 5)) = 0 ]; then
              for f in /sys/kernel/scst_tgt/targets/iscsi/*/sessions/*/*/ip; do
                  [ -r "$f" ] && echo "IP $t $(dirname "$(dirname "$f")") $(cat "$f" 2>/dev/null)"
              done
          fi
          i=$((i + 1)); sleep 0.2
      done ) > "$OUT/scst_sess.txt" 2>/dev/null &
    SCSTPID=$!
fi
# IOTRACE=1 (D-MPATH-ABANDONED-PATH-WRITE-EXECUTES-AFTER-ITS-RETRY-AND-LOSES-ENTRIES; default 0 = as before): every
# node streams the kernel's block request events for writes (block_rq_issue / _complete / _requeue / _error, tracefs,
# no blktrace needed) to /root/iotrace.<label>.txt for the row, with trace_clock tai and a trace_marker line carrying
# the node's realtime at start and end (so each event maps to wall time), and its path devices ('PATHDEV <sdX> <maj,min>
# portal=<ip>') and a host/node clock exchange ('CLOCK host_before node host_after') beside it.  Collected after the
# row as $OUT/iotrace_<node>.txt: which sectors each path carried, which failed there and were requeued, and when the
# same sectors were written again, to set against $OUT/scst_sess.txt's late executions.
IOTRACE=${IOTRACE:-0}
IOT_REMOTE='f=$1; b=$2; t=/sys/kernel/tracing; [ -d $t/events ] || t=/sys/kernel/debug/tracing
echo 0 > $t/tracing_on; echo > $t/trace; echo 16384 > $t/buffer_size_kb; echo tai > $t/trace_clock
for e in block_rq_issue block_rq_complete block_rq_requeue block_rq_error; do
    [ -d $t/events/block/$e ] || continue
    echo "rwbs ~ \"*W*\"" > $t/events/block/$e/filter; echo 1 > $t/events/block/$e/enable
done
echo 1 > $t/tracing_on; echo "IOTRACE-SYNC start realtime=$(date +%s.%N)" > $t/trace_marker
nohup timeout $b cat $t/trace_pipe > $f 2>/dev/null < /dev/null & echo $! > $f.pid
for d in /sys/block/sd*; do s=${d##*/}; echo "PATHDEV $s $(cat $d/dev)"; done > $f.paths
sh /src/mxfs/tests/mpath/pathstate.sh $3 >> $f.paths 2>&1
echo IOT_STARTED'
IOT_STOP='f=$1; t=/sys/kernel/tracing; [ -d $t/events ] || t=/sys/kernel/debug/tracing
echo "IOTRACE-SYNC end realtime=$(date +%s.%N)" > $t/trace_marker; sleep 1
kill $(cat $f.pid 2>/dev/null) 2>/dev/null
for e in block_rq_issue block_rq_complete block_rq_requeue block_rq_error; do
    [ -d $t/events/block/$e ] && { echo 0 > $t/events/block/$e/enable; echo 0 > $t/events/block/$e/filter; }
done
echo 0 > $t/tracing_on; echo local > $t/trace_clock; echo 1408 > $t/buffer_size_kb; echo IOT_STOPPED'
iot_clock() {  # <node>: host realtime before, node realtime, host realtime after
    local h0 nd h1
    h0=$(date +%s.%N); nd=$(timeout 15 tools/mxfs_sshpass.sh "$1" "date +%s.%N" < /dev/null 2>/dev/null | grep -aE '^[0-9]+\.[0-9]+$' | tail -1); h1=$(date +%s.%N)
    echo "CLOCK $1 host_before=$h0 node=${nd:-none} host_after=$h1"
}
if [ "$IOTRACE" = 1 ]; then
    iotb=$(( ${MXFS_CONFIG_LOCK_WAIT_S:-0} + 460 ))
    for n in $NODES; do
        timeout 30 tools/mxfs_sshpass.sh "$n" "bash -c '$IOT_REMOTE' i /root/iotrace.$LABEL.txt $iotb ${MXFS_DEV:-/dev/mapper/mpatha}" < /dev/null > "$OUT/iotrace_start_$n.txt" 2>&1
        iot_clock "$n" >> "$OUT/iotrace_clock.txt"
        grep -q IOT_STARTED "$OUT/iotrace_start_$n.txt" || say "IOTRACE: the trace did not start on $n ($OUT/iotrace_start_$n.txt)"
    done
fi
# A cut of a is safe only while every node's b path is usable: confirm both paths before the first cut, and stop
# flapping (never cut a again) once a node fails to get back to 2 usable paths, so no cut can leave a node with
# none.  A run that stops early that way has fewer flaps and grades VACUOUS below, never a filesystem result.
if [ "$ZOMBIE_PRERESOLVE" = 1 ] && [ "$FLAP_MODE" != link ] && [ "${NOFLAP:-0}" != 1 ]; then
    # each node's MAC, NIC and address on both networks, looked up now so a cut costs one ssh and the host mute
    mkdir -p "$OUT/zcache"
    zp=()
    for n in $NODES; do
        for k in a b; do
            ( m=$(timeout 30 scripts/san_net.sh mac "$n" "$k" 2>/dev/null | tr -d '\r\n' | tr 'A-F' 'a-f')
              c=$(timeout 20 tools/mxfs_sshpass.sh "$n" "ip -o link" < /dev/null 2>/dev/null | awk -v m="$m" 'tolower($0) ~ m { sub(":$", "", $2); print $2; exit }')
              a=""; [ -n "$c" ] && a=$(timeout 20 tools/mxfs_sshpass.sh "$n" "ip -4 -o addr show dev $c" < /dev/null 2>/dev/null | awk '{ sub("/.*", "", $4); print $4; exit }')
              [ -n "$m" ] && [ -n "$c" ] && [ -n "$a" ] && echo "$m $c $a" > "$OUT/zcache/${n}_$k" ) &
            zp+=($!)
        done
    done
    for p in "${zp[@]}"; do wait "$p"; done
    say "zombie pre-resolve: $(ls "$OUT/zcache" | wc -l) of $(( $(echo $NODES | wc -w) * 2 )) node/network entries cached"
fi
pt_stats() {  # <tag>: every node's passthrough counters ($OUT/passthru_stats.txt, one line a node)
    local n
    for n in $NODES; do
        echo "$1 $n $(timeout 15 tools/mxfs_sshpass.sh "$n" "cat /sys/module/mxfs/parameters/passthru_stats" < /dev/null 2>/dev/null | tr -d '\r' | tail -1)" >> "$OUT/passthru_stats.txt"
    done
}
pt_stats before
CLPIDS=()
if [ "$CREATE_LOAD" = 1 ]; then
    # each node creates empty files in its own directory for as long as the row runs (bounded like the row), 5000 to a
    # subdirectory, at most CREATE_MAX; every 64 new inodes allocate a chunk, initialised by passthrough writes
    for n in $NODES; do
        timeout $(( CREATE_S + 30 )) tools/mxfs_sshpass.sh "$n" "d=/mnt/shared/ptcreate_${LABEL}_$n; mkdir -p \$d && cd \$d && timeout $CREATE_S bash -c 'i=0; while [ \$i -lt $CREATE_MAX ]; do s=\$((i / 5000)); [ -d \$s ] || mkdir \$s; : > \$s/f\$i || exit 1; i=\$((i + 1)); done'; echo CREATE_DONE node=$n rc=\$? files=\$(ls \$d/*/ 2>/dev/null | grep -c '^f')" < /dev/null > "$OUT/create_$n.txt" 2>&1 &
        CLPIDS+=($!)
    done
    say "CREATE_LOAD: a create load started on $NODES (bound ${CREATE_S}s, at most $CREATE_MAX files a node)"
fi
if [ "${NOFLAP:-0}" = 1 ]; then
    # the no-flap control arm (lapq_dfl2): the same row, the same kept rings and grading, no cut at all
    say "NOFLAP=1: no flap is made; waiting for the row"
    while kill -0 "$rpid" 2>/dev/null; do sleep 2; done     # the wait below collects its exit code
elif ! usable_all 60; then
    settle_fail=1; say "not every node shows 2 usable paths before the first cut: no flap is made"
else
    while kill -0 "$rpid" 2>/dev/null; do
        if [ "$PERNODE" = 1 ]; then
            cut_active; crc=$?
            [ "$crc" = 3 ] && { say "no ${CUT_AT}-done mark before the row ended or its rounds stopped: flapping stops"; break; }
            [ "$crc" = 0 ] || { say "a node's I/O-carrying path could not be cut and restored (cut_active, $OUT/links.log)"; break; }
        else
            setlink a down || { say "could not take network a down on every node"; break; }
            sleep "$FLAP_S"
            setlink a up || { say "could not bring network a back on every node"; break; }
        fi
        kill -0 "$rpid" 2>/dev/null && flaps=$((flaps + 1))
        if ! usable_all 60; then
            settle_fail=$((settle_fail + 1))
            say "a node is not back on 2 usable paths 60 s after its cut path came up (flap $flaps): flapping stops here"
            break
        fi
        [ "$PERNODE" = 1 ] && after_active
        sleep "$GAP_S"
    done
fi
wait "$rpid"; rrc=$?
for p in "${CLPIDS[@]}"; do wait "$p"; done
pt_stats after
if [ "$KEEP_KMSG" = 1 ]; then
    # each follower stopped, its file brought back gzip'd (base64 between markers: the ssh helper's banner lines
    # share the stream) and removed from the node
    kpids=()
    for n in $NODES; do
        { timeout 120 tools/mxfs_sshpass.sh "$n" "[ -s $KF.pid ] && kill \$(cat $KF.pid) 2>/dev/null; echo KF_BEGIN; gzip -1 -c $KF | base64 -w0; echo; echo KF_END; rm -f $KF $KF.pid" < /dev/null 2>/dev/null |
              sed -n '/^KF_BEGIN$/,/^KF_END$/p' | sed '1d;$d' | base64 -d > "$OUT/kmsg_$n.txt.gz" 2>/dev/null
          echo "$n KF_KEPT bytes=$(stat -c %s "$OUT/kmsg_$n.txt.gz" 2>/dev/null) lines=$(zcat "$OUT/kmsg_$n.txt.gz" 2>/dev/null | wc -l)" >> "$OUT/kmsg_follow.txt"; } &
        kpids+=($!)
    done
    for p in "${kpids[@]}"; do wait "$p"; done
    say "KEEP_KMSG: $(grep -a 'KF_KEPT' "$OUT/kmsg_follow.txt" | tr '\n' ' ')"
fi
# the pace stream ends with the row (the bare 'wait' below would otherwise sit on it until its bound)
[ -n "$PACEPID" ] && { kill "$PACEPID" 2>/dev/null; wait "$PACEPID" 2>/dev/null; }
[ -n "$SCSTPID" ] && { kill "$SCSTPID" 2>/dev/null; wait "$SCSTPID" 2>/dev/null; }
if [ "$IOTRACE" = 1 ]; then
    for n in $NODES; do
        iot_clock "$n" >> "$OUT/iotrace_clock.txt"
        timeout 30 tools/mxfs_sshpass.sh "$n" "bash -c '$IOT_STOP' i /root/iotrace.$LABEL.txt" < /dev/null > "$OUT/iotrace_stop_$n.txt" 2>&1
        # (the helper's SCP only sends to the node: a trace comes back through cat)
        timeout 60 tools/mxfs_sshpass.sh "$n" "cat /root/iotrace.$LABEL.txt" < /dev/null > "$OUT/iotrace_$n.txt" 2>/dev/null ||
            say "IOTRACE: could not copy $n's trace"
        timeout 30 tools/mxfs_sshpass.sh "$n" "cat /root/iotrace.$LABEL.txt.paths" < /dev/null > "$OUT/iotrace_${n}_paths.txt" 2>/dev/null
        timeout 15 tools/mxfs_sshpass.sh "$n" "rm -f /root/iotrace.$LABEL.txt /root/iotrace.$LABEL.txt.pid /root/iotrace.$LABEL.txt.paths" < /dev/null > /dev/null 2>&1
    done
fi
if [ "$FLAP_MODE" != link ]; then
    # whatever the loop left: no mute on any node's NIC, no netem qdisc on any of its SAN NICs (NOFLAP=1 made no cut,
    # so there is nothing to undo, and at 32 nodes the sweep alone is ~100 s of sequential calls)
    [ "${NOFLAP:-0}" = 1 ] && say "NOFLAP=1: no cut was made, no mute or qdisc to undo"
    for n in $( [ "${NOFLAP:-0}" = 1 ] || echo $NODES ); do
        for k in a b; do
            [ "$FLAP_MODE" = zombie ] && timeout 30 scripts/san_net.sh mute "$n" "$k" off >> "$OUT/links.log" 2>&1
            mac=$(timeout 30 scripts/san_net.sh mac "$n" "$k" 2>/dev/null | tr -d '\r\n' | tr 'A-F' 'a-f')
            nic=$(timeout 20 tools/mxfs_sshpass.sh "$n" "ip -o link" < /dev/null 2>/dev/null | awk -v m="$mac" 'tolower($0) ~ m { sub(":$", "", $2); print $2; exit }')
            [ -n "$nic" ] && timeout 20 tools/mxfs_sshpass.sh "$n" "tc qdisc del dev $nic root 2>/dev/null; tc qdisc show dev $nic" < /dev/null >> "$OUT/tc_final.txt" 2>&1
        done
        # SCSI_TMO_S: every path device of the node back on the SCSI timeout a cut recorded before it changed it
        # (the rig's guests run 180 s, not the kernel's 30 s default: a guessed value would change the next lap)
        if [ -n "$SCSI_TMO_S" ]; then
            w=$(cat "$OUT"/zscsi_${n}_[ab] 2>/dev/null | grep -E '^[1-9][0-9]*$' | sort -n | tail -1)
            if [ -n "$w" ]; then
                timeout 20 tools/mxfs_sshpass.sh "$n" "for d in /sys/block/sd*/device/timeout; do echo $w > \$d; echo \"\$d \$(cat \$d)\"; done" < /dev/null >> "$OUT/scsi_final.txt" 2>&1
            else
                echo "$n: no cut recorded a SCSI timeout; left as it is" >> "$OUT/scsi_final.txt"
            fi
        fi
    done
    python3 tests/zombie_late_writes.py "$OUT" "$LATE_AFTER_S" > "$OUT/late.txt" 2>&1
    say "zombie: $(grep -a '^ZOMBIE ' "$OUT/late.txt" | tail -1)"
    # the target's own account of the row, stamped in epoch seconds: each write it refused ('Reservation conflict'),
    # each session it closed (TM fn NEXUS_LOSS_SESS) and each command it aborted there.  The session count above rises
    # for a write the close aborted as it does for one that executed; tests/iotrace_late_writes.py tells them apart
    # with these lines.  One read of the journal from the row's start, 30 s at most.
    timeout 30 journalctl -k -o short-unix --no-pager --since "@$(stat -c %Y "$OUT/start.stamp")" 2>/dev/null |
        grep -a -E 'scst|close_conn' > "$OUT/host_scst.txt"
    [ -s "$OUT/host_scst.txt" ] || { rm -f "$OUT/host_scst.txt"; say "host target log: no scst line read from the journal; every late finish is counted an execution"; }
    if [ "$IOTRACE" = 1 ]; then
        python3 tests/iotrace_late_writes.py "$OUT" "$LATE_AFTER_S" > "$OUT/iotrace_late.txt" 2>&1
        say "iotrace: $(grep -a '^IOTRACE ' "$OUT/iotrace_late.txt" | tail -1)"
    fi
fi
allup || say "WARNING: a link did not come back up ($OUT/links.log)"
ssai_restore
paths_back=1
usable_all 60 || { paths_back=0; say "WARNING: not every node is back on 2 usable paths 60 s after the row: the next prep may meet a failing device"; }
# the inode-flush fork audit's own counters, per node, since the module's load (the run's own prep reloads
# it): iflush_fork_stale_total counts every staged fork that differed from the in-core one, whether or not
# its ratelimited P-IFLUSH-FORK-STALE line was printed; iflush_fork_btree_audits counts the btree-root audits
fdir=$(mktemp -d)
for n in $NODES; do
    ( timeout 15 tools/mxfs_sshpass.sh "$n" "$CNT_CMD" < /dev/null 2>/dev/null | grep -a -E '(^| )stale_total=' | tail -1 > "$fdir/$n" ) &
done
wait
kill "$SAMPID" 2>/dev/null
forks=""
for n in $NODES; do
    v=$(tr -d '\n' < "$fdir/$n"); v=${v% }; v=${v// /,}
    # after the row the module is often unloaded ('stale_total=none'): the last sample taken while it ran stands in
    case "$v" in ""|*stale_total=none*)
        s=$(grep -a -E "^[0-9:]+ $n .*stale_total=[0-9]" "$FSAMP" 2>/dev/null | tail -1 | cut -d' ' -f3- | sed 's/ *$//; s/ /,/g')
        [ -n "$s" ] && v="$s(sampled)" ;;
    esac
    forks="$forks $n:${v:-unread}"
done
rm -rf -- "$fdir"
say "fork audit counters:$forks"
row=$(grep -a -E '^  (PASS|FAIL|FLAKY|SKIP)  dir_reuse_coherency' "$OUT/run.log" | tail -1 | cut -c1-400)
logs=$(grep -a -o 'logs: /mxfs/evidence/run_dir_reuse_coherency_[^ ]*' "$OUT/run.log" | tail -1 | cut -d' ' -f2)
# arm A (MAPLOG=1 with IOTRACE=1): every abandoned write set against the file that held its sectors when it landed
aline=""
if [ "$MAPLOG" = 1 ] && [ "$IOTRACE" = 1 ] && [ -n "$logs" ] && [ -d "$logs" ]; then
    timeout 120 python3 tests/round7_a_reuse_match.py "$OUT" "$logs" "$DELAY_MS" > "$OUT/a_reuse.txt" 2>&1
    aline=$(grep -a '^AREUSE ' "$OUT/a_reuse.txt" | tail -1 | sed 's/^AREUSE //')
    say "areuse: ${aline:-none ($OUT/a_reuse.txt)}"
fi
# part B2 (NOFLAP=1 with the target sampler, FLAP_MODE zombie or delay): the row's own path failures, sessions the
# target lost, and writes it executed on a failed session after the failure
nline=""
if [ "${NOFLAP:-0}" = 1 ] && [ "$FLAP_MODE" != link ] && [ -n "$logs" ] && [ -d "$logs" ]; then
    timeout 120 python3 tests/zombie_late_writes.py "$OUT" "$LATE_AFTER_S" --natural "$logs" > "$OUT/natural.txt" 2>&1
    nline=$(grep -a '^NATURAL ' "$OUT/natural.txt" | tail -1 | sed 's/^NATURAL //')
    say "natural: ${nline:-none ($OUT/natural.txt)}"
fi
content=0; drcfail=0; windowed=0; skipln=0; fodead=0; fokeptln=0; xoverlap=0; forcedln=0; keptunm=0; genold=0
cmax=0; slowc=0; rmin=""; shdrops=0; shkept=0; shsum=0; shmax=0
plln=0; plchk=0; plbad=0; plunm=0; plranks=0; wioerr=0; ioenderr=0; wrerr=0
if [ -n "$logs" ] && [ -d "$logs" ]; then
    # only this run's lines: a kept ring holds the node's whole boot, earlier runs included, so lines are
    # counted from the artifact's UTC start stamp to now, by the ring's '[Sun Nov  8 16:38:18 2026]' guest
    # UTC stamps (tests/drc_recycle_grade.sh windows the same way)
    st=$(printf '%s' "${logs##*/}" | awk 'match($0,/[0-9]{8}T[0-9]{6}Z/) { s=substr($0,RSTART,15); sub("T","",s); print s }')
    en=$(date -u +%Y%m%d%H%M%S)
    if [ -n "$st" ]; then
        windowed=1
        for f in "$logs"/kernlog_*.gz; do
            [ -f "$f" ] || continue
            # also, windowed the same way: P3-SKIP-DBLFREE lines (sk), owner-check frees whose why= carries the
            # dead-incarnation bit 0x4 (fd) or the kept-recycle bit 0x10 (fk), and mxfs-drc-XOVERLAP lines (xo, two
            # files of one round sharing a block); each such line goes to r5_lines.txt with its node's ring name
            # and P-DBG-RECYCLE-FORCE-POISON shots (fs) and P-RECYCLE-POISONED stale_in=0 outcome=kept lines (ku, a
            # file shell handed out with its own, possibly dead, image; written to r5_lines.txt with its ino)
            # and P-RECYCLE-GEN-FLIP decided=old on a regular-file shell (go: the pre-0.89.76 generation order
            # deciding a reused number's file image, the R3 entry; uncapped while that switch is set), each copied
            # to r5_lines.txt with its ino, i_flags and i_count
            # and the row's own create times (tests/suite/dir_reuse_coherency.sh drc_create): the worst single create
            # from mxfs-drc-CREATEMS max_ms= and mxfs-drc-SLOWCREATE ms= (cm), the count of SLOWCREATE lines (a
            # create of 1 s or more, sc), and the rounds this node finished (PHASE=ls-done, ld; the row's least is
            # what grading reads as exposure)
            # and the round-7 census's per-drop lines (mxfs-drc-SHELLS reg=shells/dirty/pinned/flushing/pubob/live,
            # read right after each round's drop_caches): drops seen (sd), drops that left a regular-file shell (sp,
            # each such line copied to r5_lines.txt), the shells summed over drops (ss) and the most one drop left (sm)
            # and the out-of-filesystem platter check (mxfs-drc-PLATTER lines, pl, each copied to r5_lines.txt; the
            # per-rank mxfs-drc-PLATSTAT totals: ranks reporting pr, files checked pc, bad pb, unmapped pu), path-level
            # WRITE I/O errors (wi, the exposure a swallowed write needs), P-IOEND-ERR (ie) and mxfs-drc-WRERR (we),
            # the last two copied to r5_lines.txt
            read -r c d sk fd fk xo fs ku go cm sc ld sd sp ss sm pl pr pc pb pu wi ie we < <(zcat -f "$f" 2>/dev/null | awk -v st="$st" -v en="$en" -v ring="${f##*/}" -v r5="$OUT/r5_lines.txt" '
                BEGIN { split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", m, " "); for (i = 1; i <= 12; i++) mon[m[i]] = i; c = 0; d = 0; sk = 0; fd = 0; fk = 0; xo = 0; fs = 0; ku = 0; go = 0; cm = 0; sc = 0; ld = 0; sd = 0; sp = 0; ss = 0; sm = 0; pl = 0; pr = 0; pc = 0; pb = 0; pu = 0; wi = 0; ie = 0; we = 0 }
                /^\[/ { s = substr($0, 2, index($0, "]") - 2); n = split(s, f, /[ :]+/)
                        if (n >= 7 && (f[2] in mon)) key = sprintf("%04d%02d%02d%02d%02d%02d", f[7], mon[f[2]], f[3], f[4], f[5], f[6]) }
                key == "" || key < st || key > en { next }
                /mxfs-drc-CONTENT/ && /MISMATCH/ { c++; print substr($0, index($0, "mxfs-drc"), 330) > "/dev/stderr" }
                /mxfs-drc-FAIL/ { d++ }
                /P3-SKIP-DBLFREE/ { sk++; print ring ": " substr($0, 1, 300) >> r5 }
                /mxfs-drc-XOVERLAP/ { xo++; print ring ": " substr($0, 1, 300) >> r5 }
                /P-FREE-OWNER-SUSPECT n=/ && match($0, /why=0x[0-9a-f]+/) {
                        w = substr($0, RSTART + 6, RLENGTH - 6); lo = substr(w, length(w), 1); hi = (length(w) > 1) ? substr(w, length(w) - 1, 1) : "0"
                        dead = index("4567cdef", lo) > 0; kept = index("13579bdf", hi) > 0
                        if (dead) fd++; if (kept) fk++
                        if (dead || kept) print ring ": " substr($0, 1, 300) >> r5 }
                /P-DBG-RECYCLE-FORCE-POISON / { fs++ }
                /P-RECYCLE-POISONED / && / stale_in=0 / && / outcome=kept / { ku++; print ring ": " substr($0, 1, 300) >> r5 }
                /P-RECYCLE-GEN-FLIP / && / incore_mode=0100644 / && / decided=old / { go++; print ring ": " substr($0, 1, 330) >> r5 }
                /mxfs-drc-CREATEMS / && match($0, / max_ms=[0-9]+/) { v = substr($0, RSTART + 8, RLENGTH - 8) + 0; if (v > cm) cm = v }
                /mxfs-drc-SLOWCREATE / && match($0, / ms=[0-9]+/) { sc++; v = substr($0, RSTART + 4, RLENGTH - 4) + 0; if (v > cm) cm = v }
                /mxfs-DRCph / && / PHASE=ls-done/ { ld++ }
                /mxfs-drc-SHELLS / && match($0, / reg=[0-9]+\//) { sd++; v = substr($0, RSTART + 5, RLENGTH - 6) + 0; ss += v; if (v > sm) sm = v
                        if (v > 0) { sp++; print ring ": " substr($0, 1, 300) >> r5 } }
                /mxfs-drc-PLATTER / { pl++; print ring ": " substr($0, 1, 400) >> r5 }
                /mxfs-drc-PLATSTAT / { pr++
                        if (match($0, / checks=[0-9]+/)) pc += substr($0, RSTART + 8, RLENGTH - 8)
                        if (match($0, / bad=[0-9]+/)) pb += substr($0, RSTART + 5, RLENGTH - 5)
                        if (match($0, / unmapped=[0-9]+/)) pu += substr($0, RSTART + 10, RLENGTH - 10) }
                /I\/O error, dev sd[a-z]+, sector [0-9]+ op 0x1:\(WRITE\)/ { wi++ }
                /P-IOEND-ERR / { ie++; print ring ": " substr($0, 1, 300) >> r5 }
                /mxfs-drc-WRERR / { we++; print ring ": " substr($0, 1, 300) >> r5 }
                END { print c, d, sk, fd, fk, xo, fs, ku, go, cm, sc, ld, sd, sp, ss, sm, pl, pr, pc, pb, pu, wi, ie, we }' 2>> "$OUT/content_lines.txt")
            content=$((content + ${c:-0})); drcfail=$((drcfail + ${d:-0}))
            skipln=$((skipln + ${sk:-0})); fodead=$((fodead + ${fd:-0})); fokeptln=$((fokeptln + ${fk:-0})); xoverlap=$((xoverlap + ${xo:-0}))
            forcedln=$((forcedln + ${fs:-0})); keptunm=$((keptunm + ${ku:-0})); genold=$((genold + ${go:-0}))
            [ "${cm:-0}" -gt "$cmax" ] && cmax=${cm:-0}
            slowc=$((slowc + ${sc:-0}))
            shdrops=$((shdrops + ${sd:-0})); shkept=$((shkept + ${sp:-0})); shsum=$((shsum + ${ss:-0}))
            [ "${sm:-0}" -gt "$shmax" ] && shmax=${sm:-0}
            if [ -z "$rmin" ] || [ "${ld:-0}" -lt "$rmin" ]; then rmin=${ld:-0}; fi
            plln=$((plln + ${pl:-0})); plranks=$((plranks + ${pr:-0})); plchk=$((plchk + ${pc:-0}))
            plbad=$((plbad + ${pb:-0})); plunm=$((plunm + ${pu:-0}))
            wioerr=$((wioerr + ${wi:-0})); ioenderr=$((ioenderr + ${ie:-0})); wrerr=$((wrerr + ${we:-0}))
        done
    fi
fi
sig=$(grep -a -o 'ROUND_FAIL rank=[0-9]* round=[0-9]* readdir=\([0-9]*\)/\1 lookup_fail=0' "$OUT/run.log" | head -3 | tr '\n' ';')
# R1 exposure and I/O-error count (FLAP_NET=active only; see the header)
r1=""
if [ "$PERNODE" = 1 ] && [ "$windowed" = 1 ]; then
    timeout 120 python3 tests/path_flap_read_exposure.py "$OUT" "$logs" > "$OUT/r1_exposure.txt" 2>&1
    r1=$(head -1 "$OUT/r1_exposure.txt")
    grep -a '^EX ' "$OUT/r1_exposure.txt" | head -6 | while IFS= read -r l; do say "r1 $l"; done
fi
zline=$(grep -a '^ZOMBIE ' "$OUT/late.txt" 2>/dev/null | tail -1 | sed 's/^ZOMBIE //')
per="flap_mode=$FLAP_MODE${zline:+ zombie=[$zline]}${aline:+ areuse=[$aline]}${nline:+ natural=[$nline]}${SYNC1_HOLD_S:+ sync1_hold_s=$SYNC1_HOLD_S}${SCSI_TMO_S:+ scsi_tmo_s=$SCSI_TMO_S} flap_net=$FLAP_NET cut_at=${CUT_AT:-free} paced=$(grep -ac ' paced on ' "$OUT/flaps.txt" 2>/dev/null) r1=[${r1}] agcount=${agcount:-unread} flaps=$flaps settle_fail=$settle_fail paths_back=$paths_back run_rc=$rrc content_mismatch=$content drc_fail=$drcfail r5=[skip_dblfree_lines=$skipln fo_dead_lines=$fodead fo_kept_lines=$fokeptln xoverlap_lines=$xoverlap forced_lines=$forcedln kept_unmarked_lines=$keptunm gen_old_lines=$genold] creates=[max_ms=$cmax slow_lines=$slowc rounds_min=${rmin:-unread}] shells=[drops=$shdrops drops_left_shells=$shkept shells_sum=$shsum shells_max=$shmax] plat=[ranks=$plranks checks=$plchk bad=$plbad unmapped=$plunm lines=$plln write_ioerr=$wioerr ioend_err=$ioenderr wrerr=$wrerr] windowed=$windowed sig=[${sig}] row=[${row}] forks=[${forks# }] logs=${logs:-none}"
say "$per"
# without the run's kept rings the content count reads nothing: never a NOT-REPRODUCED
[ "$windowed" = 1 ] || { echo "RESULT: VACUOUS label=$LABEL (no kept kernel rings to read: run.sh kept no artifacts) $per evidence=$OUT"; exit 3; }
if [ -n "$sig" ] || [ "$content" -gt 0 ]; then
    echo "RESULT: REPRODUCED label=$LABEL $per evidence=$OUT"; exit 0
fi
# an I/O error the multipath device or the filesystem returned upward under a path cut is R1's mechanism itself
# (a single path lost must fail over, never fail), whatever the row's verdict
r1v() { printf '%s' "$r1" | grep -o "\b$1=[0-9]*" | cut -d= -f2; }
r1dm=$(r1v dm_eio); r1fs=$(r1v fs_eio)
if [ "${r1dm:-0}" -gt 0 ] || [ "${r1fs:-0}" -gt 0 ]; then
    echo "RESULT: EIO-SURFACED label=$LABEL $per evidence=$OUT"; exit 5
fi
# wrong bytes on the platter for a synced file, or a write lost below the application, is a data fault whether
# or not a sampled cold read happened to land on that file
if [ "$plbad" -gt 0 ] || [ "$plln" -gt 0 ] || [ "$ioenderr" -gt 0 ] || [ "$wrerr" -gt 0 ]; then
    echo "RESULT: PLATTER-BAD label=$LABEL $per evidence=$OUT"; exit 6
fi
if [ "${NOFLAP:-0}" != 1 ] && [ "$flaps" -lt "$MIN_FLAPS" ]; then
    echo "RESULT: VACUOUS label=$LABEL (only $flaps flaps inside the row, want $MIN_FLAPS) $per evidence=$OUT"; exit 3
fi
case "$row" in
    "  PASS  "*) echo "RESULT: NOT-REPRODUCED label=$LABEL $per evidence=$OUT"; exit 1 ;;
esac
echo "RESULT: FAIL-OTHER label=$LABEL $per evidence=$OUT"
exit 4
