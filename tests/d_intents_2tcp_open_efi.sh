#!/bin/bash
# d_intents_2tcp_open_efi.sh — D-FOREIGN-SLICE-INTENTS-ABANDONED on the
# 2-node TCP rig: a victim that dies with an open EFI in its journal slice,
# and what the survivor and the returning victim then experience.
#
# The 32-node CAW arm of this shape lives in tests/d_intents_undischarged_verify.sh
# (sess421-479).  This is the same producer on two nodes and the TCP transport,
# with the CONSEQUENCE measured rather than only the refusal:
#   1. V (the victim) builds 8 fragmented files (4096 single-block extents each,
#      fsync'd) in its own directory; W (the survivor) lists the directory and
#      reads the head of every file so the inodes are PUBLISHED (an unpublished
#      create+remove installs no replay certificate and the rm transactions are
#      refused as unauthorized before the census can decide).
#   2. V arms mxfs.dbg_efd_hold_ms=60000 and removes the files in parallel: the
#      first extent free forces the log (its EFI durable) and holds the EFD
#      transaction; V is virsh-destroyed inside the hold, so its last durable
#      checkpoint carries an EFI whose EFD never landed.
#   3. W: heartbeat expiry -> fence -> replay of V's slice.  The census names the
#      open intent (P226-ICENSUS open>=1, P226-ICENSUS-SPLIT recover/quarantine).
#      CONTROL build (no mxfs.obl_complete_enable knob): nothing can complete a
#      dead peer's EFI, so the slice is refused before any purge
#      (P226-FR-INTENTS-UNDISCHARGED, P241-RECOV-TERMINAL reason=8) and V's
#      domain is quarantined cluster-wide; P163-RECOVERY-COMPLETE for V's slot
#      must be ZERO.
#      FIX build (0.85.0, the obligation custody model): the replay SUCCEEDS with
#      an OPEN obligation case (P226-FR-INTENTS-RECOVERABLE), the list is
#      published in the IMAGES_REPLAYED milestone (P-OBL-PARK, P226-OBL-WRITE),
#      the dead node's grants are retired and its AGs frozen (P-OBL-OPEN,
#      P-OBLF-OPEN), the engine frees every extent in live transactions
#      (P-OBL-ENGINE-EXTENT ... EMPTY->freed), the proof is committed
#      (P-OBL-DONE-WRITE), OBLIGATIONS_DONE lands (P234-RECOV-OBLIGATIONS-DONE,
#      P-OBL-COMPLETE) and only then is the slot published
#      (P163-RECOVERY-COMPLETE >= 1, ZERO P241-RECOV-TERMINAL).
#   4. The consequence on W, measured: W stays mounted with no shutdown; a create
#      in V's directory (V's allocation group, inside the mask) and a create at
#      the root (outside it) are each timed under a 20 s alarm and their rc
#      recorded.  FIX build: both must succeed.  The extents the open EFI named
#      are queried on the platter (chk_mxfs --query-only --free-query on the
#      resolved LUN, from the node that completed the case; no host-side image
#      is read): FIX build with CHURN=0 asserts FREE.
#   5. V is virsh-started and mounts again; the mount's outcome and its kernel
#      lines are recorded.  FIX build: the mount must succeed (prep_rc=0,
#      mounted=1) and V must create in its former directory.  CONTROL: the LUN
#      is left quarantined — re-prep (MXFS_FORCE_PREP=1) before any other test.
#
# Arms (env):
#   CHURN=1     after W's election a loop on W creates/removes small dirs+files
#               inside V's directory (the frozen AG) until the case completes:
#               the freeze must park blocking acquirers and let them proceed
#               (P-OBLF-AG-WAIT/EAGAIN reported), with ZERO churn errors, ZERO
#               P-OBLF-AG-TIMEOUT, no shutdown.  Default 0 (the platter
#               free-query is then a strict assertion; with churn the freed
#               blocks may be legitimately re-allocated before the query).
#   MODE=custodian_kill (FIX build only): W arms mxfs.dbg_obl_engine_hold_ms so
#               the engine holds after its FIRST extent commits; W is
#               virsh-destroyed inside the hold.  Both nodes are then started
#               and re-prepared (V first); the case is taken over by whoever
#               mounts first and must complete from the same durable list with
#               entry 0 reading FULL->already-free and the rest EMPTY->freed;
#               both nodes end mounted, V's slot published, nothing terminal.
#               W's death is a total outage: the first node back meets the
#               dead custodian's single-holder Write Exclusive gate on the LUN
#               and must prove the holder dead over one full dead window
#               before it can preempt it (P-PR-DEADGATE-*, 0.85.1), then fence
#               and replay W's slot under a gate of its own and take V's case
#               over (P239-GATE-REPROVE-* when the first node back is W's own
#               successor).  The second node back joins a live member that may
#               still hold the gate until the case publishes: a refusal at its
#               PR-ledger publish with P-PR-DEADGATE-LIVE on its log is the
#               designed admission refusal, so rejoin() retries the prep once
#               after a bounded wait and reports the retry as MEASURED.
#   MODE=rerun_reuse (FIX build; D-OBLIGATION-COMPLETION-RERUN-CAN-FREE-A-
#               REUSED-EXTENT-A-SECOND-TIME, the re-run positive control): W arms
#               mxfs.dbg_obl_engine_reuse=1 (after entry 0 is freed the engine
#               puts exactly that extent on the AGFL, as a later freelist refill
#               can) and mxfs.dbg_obl_engine_rerun_after=1 (the run then ends
#               -EAGAIN and the worker runs the case again), with
#               mxfs.obl_progress_enable=$PROGRESS (default 1; restored to 1 at
#               exit).  PROGRESS=0 is the control: the re-run decides entry 0
#               again, reads it EMPTY (it is on the AGFL) and frees it a second
#               time.  PROGRESS=1 is the fix: the re-run resumes from the
#               progress record (P-OBL-PROGRESS-RESUME done=1) and decides entry
#               0 once.  Graded by the platter, never by "recovery completed":
#               W unmounts (V stays destroyed) and a cold chk_mxfs -n must find
#               the reused block both on the AGFL and free (control) or no AGFL
#               block also free and a clean check (fix).  The lap ends there;
#               the LUN must be re-prepared after the control.
#   MODE=refill_take (FIX build; the same defect, hazard H1: a re-run's own
#               freelist refill takes the entry it is about to decide): W arms
#               mxfs.dbg_obl_prog_fail_after=1 (entry 0's free commits and is
#               forced, its progress record is not written, and the run ends;
#               the worker's re-run decides entry 0 again with the extent free)
#               and mxfs.dbg_obl_refill_takes_entry=1 (the first engine refill
#               made while the entry it serves is free takes exactly that extent
#               onto the AGFL, the choice a size-based refill can make), with
#               mxfs.obl_decide_first=$DECIDE (default 1; restored to 1 at exit).
#               DECIDE=0 is the control: the re-run refills first, the refill
#               takes the free extent (P-OBL-DBG-REFILL-TAKE rc=0), the decision
#               then reads it EMPTY and frees it a second time.  DECIDE=1 is the
#               fix: the re-run decides first, reads the extent FULL and neither
#               refills nor frees, so the armed take is never consumed.  Graded
#               by the platter as rerun_reuse is: W unmounts (V stays destroyed)
#               and a cold chk_mxfs -n must find that block both on the AGFL and
#               free (control) or a clean check (fix).  The LUN must be
#               re-prepared after the control.
#   MODE=terminal_rejoin (FIX build; D-SOLE-SURVIVOR-GATE-NEVER-RESTORED-
#               AFTER-A-TERMINAL-REFUSAL): W's completion is switched off
#               (mxfs.obl_complete_enable=0, restored at exit) so the replay
#               is terminally REFUSED as on the control build, and the lap
#               measures what happens to the sole-survivor gate afterwards.
#               W installs the gate for V (V's key already purged by the
#               target: P-PR-GATE-ISSUE), publishes the terminal verdict and
#               clears its dependant (P-PR-GATE-DEP-CLEAR why=refused-
#               terminal).  Before 0.87.12 nothing then drove the restore:
#               WE(1) stayed on the LUN, and the returned V (a new
#               incarnation) was refused at its PR-ledger publish
#               (P-PRKEY-PUBLISHED rc=-52, mount aborted) for the survivor's
#               lifetime (s610h).  Since 0.87.12 the terminal publication
#               drives the restore (P-PR-GATE-RESTORE site=refused-terminal)
#               and V rejoins: prep_rc=0, mounted=1, it imports the verdict
#               (P241-RECOV-TERMINAL-IMPORT) and its create in its former
#               directory is refused by the quarantine (P240-QUAR-NSOP-
#               REFUSE, rc!=0) while a create at the root succeeds; W stays
#               mounted.  EXPECT=refuse is the control on a build without the
#               restore: V's remount refused with rc=-52 and no restore line.
#               The arm is REACHED only if the gate was installed (the
#               target must have purged V's key before W fenced it — the
#               QNAP does in ~30-40 s, inside the 62 s heartbeat expiry);
#               otherwise the lap is INCONCLUSIVE.  The LUN carries a
#               quarantined slice afterwards: re-prep before any other test.
#   KINTENT=1 (MODE=custodian_kill only; D-HANDED-OPEN-CASE-FREEZE-STALLS-THE-
#               OWNERS-OWN-LOG-RECOVERY-IN-THE-FROZEN-AG, the positive control):
#               the dead custodian's own slice must carry an undischarged
#               intent in the AG V's case froze, so that the first node back,
#               which mounts that slice as its own log K, recovers it inside
#               its own mount.  V writes a fragmented file it keeps (each node
#               allocates in AGs of its own, so its blocks land beside the
#               files whose EFI goes open; a file W writes lands elsewhere) and
#               W reads it; once V is inside its own EFD hold, and before V's
#               destroy, W arms dbg_efd_hold_ms=180000 and punches the whole
#               file, so W's first free forces W's EFI durable and holds its
#               EFD before __xfs_free_extent takes the AG grant (the engine's
#               quiesce does not wait on it); W is then destroyed inside both
#               holds.  EXPOSED only when W's held extent (P-EFD-HOLD agno=)
#               lies in the case's ag_mask; otherwise the lap is INCONCLUSIVE
#               (the control exits 3 there, the fix arm runs on).
#               KEXPECT=stall is the control (REJOIN_MODARGS=obl_settle_enable=0):
#               the returning owner's mount task must park on the freeze
#               (P-OBLF-AG-WAIT comm=mount), the mount must not finish inside
#               the prep's 180 s, and the freeze budget must expire on it
#               (P-OBLF-AG-TIMEOUT); the lap then destroys the wedged node and
#               ends without W's return (re-prep before any other test).
#               KEXPECT=settle (default) is the fix: P-OBL-SETTLE and
#               P-OBLF-SETTLED on the returning owner before its own log
#               recovery, ZERO P-OBLF-AG-WAIT from its mount task, both nodes
#               mounted, the case completed after the worker re-froze it.
#               The bootstrap owner's barrier hands the case with no freeze
#               installed; the disklock monitor installs it a few hundred ms
#               later, racing the owner's own log recovery.  dbg_settle_hold_ms=N
#               in REJOIN_MODARGS holds the mount N ms after the settle (one
#               shot) so that install always lands first; with it the lap also
#               grades the freeze union the mount carried into its own log
#               recovery (P-DBG-SETTLE-HOLD-END freeze_union): a control must
#               show the case's AGs frozen there, the fix must show them free.
#               Two controls: obl_settle_enable=0 (no settle) and
#               obl_settle_uninstalled=0 (the settle walks the case but marks
#               nothing when no freeze is installed: P-OBL-SETTLE-NOFREEZE
#               mark_uninstalled=0, then the late install stalls the mount).
#   PREP_GROUP=<group> runs MXFS_FORCE_PREP=1 ./run.sh 2/net/mesh/direct
#               --group <group> prep_cluster (graded by run.sh against its own
#               300 s budget, which includes host lock and VM boot waits)
#               before anything else and ABORTs unless it reports
#               prep_cluster OK, so a lap queue entry is one self-contained lap.
#   COLDCHK=1 (default, MODE=custodian_kill): after the lap both nodes
#               unmount (45 s each) and a cold chk_mxfs -n (170 s) on W must be
#               clean -- the platter, not the recovery's own report, grades the
#               double-free and freeze paths.
#   VJOIN=1 (D-BTREE-BLOCK-FREED-UNLOGGED-CARRIES-AN-UNTYPED-CANCEL-SURVIVOR-
#               REFUSES-SLICE, its certain exposure; default 0): in step 1 V also
#               builds a file of 1024 single-block extents (O_DIRECT, increasing
#               offsets: its bmbt leaves 1 and 2 are full) and W reads it, so it
#               is published; once V is inside its EFD hold, and before V's
#               destroy, V runs tests/lib/node_btree_join.sh join on it: both
#               leaves punched to minrecs, the file fsync'd and the whole AIL
#               pushed, then one punch per shot until a join frees leaf 2 with a
#               retired log item, read and freed unlogged (P-BINVAL-TYPED or
#               P-BINVAL-UNTYPED-CTL on V).  Its CANCEL lands in the slice W
#               replays.  Measured on test2: the first shot hit, in both arms
#               (P-BINVAL-TYPED blkno=2065544 / P-BINVAL-UNTYPED-CTL
#               blkno=2071392, ops=xfs_bmbt; /mxfs/evidence/btj_probe_g2.txt).
#               The step only exposes; the caller grades it.
#   VGETBUF=1 (D-GETBUF-BINVAL-SITES-CAPTURE-AN-UNREAD-UNTYPED-CANCEL-SURVIVOR-
#               REFUSES-SLICE, its reach; default 0): in step 1 V also builds,
#               in $DIR/getbuf, 8 remote symlinks, 4 files with a leaf-format
#               attribute fork and 2 with a node-format one, forces the log and
#               pushes the AIL so each block's log item is retired, and W reads
#               every one of them (readlink, every xattr), so they are
#               published; once V is inside its EFD hold, and before V's
#               destroy, V removes them: each inactivation frees its blocks
#               through xfs_trans_get_buf + xfs_trans_binval (one P-BINVAL-BOUND,
#               -UNBOUND-CTL or -BIND-REFUSED line per site call on V), and V
#               forces the log so those transactions are in the slice W replays
#               (tests/lib/node_getbuf_reach.sh).  The step only exposes; the
#               caller grades it (tests/d_getbuf_binval_lap.sh).
#               VGETBUF_SHARD=N (default 0) adds N sharded directories of 16
#               containers to V's build (the format must carry -D and V
#               mxfs.dirshard_mkdir_enable=1: the caller's prep and switches);
#               W lists each and reads its INFO, so the parent, its locator
#               holder and its containers are published, and V's removal
#               rmdirs them: each frees its holder's manifest block through
#               get_buf (site=dirshard-holder).  VGETBUF_RETIRE=1 has each
#               rmdir retire the manifest's log item between the containers'
#               frees and the holder's (TEST ONLY
#               mxfs.dbg_dirshard_holder_hold_ms, tests/lib/node_getbuf_reach.sh
#               'retire'), so the holder free meets a fresh, untyped item.
#               VGETBUF_AGFL=1 adds a sparse file W reads, and inside the hold
#               V writes one O_DIRECT block into its hole with the TEST ONLY
#               mxfs.dbg_agfl_pop_userdata=1: that allocation pops an AGFL
#               block for user data (site=agfl-userdata).
#
# derived time budget (MODE=complete): file build ~3 s + publish ~3 s + hold
# wait <=30 s (typically <5 s) + destroy + heartbeat expiry ~62 s + fence/replay
# ~15-25 s + engine <=5 s + chk_mxfs free-query (measured on the 128 GB image)
# + probes <=40 s + V restart ~60 s + V mount <=60 s + captures ~10 s
# => ~300 s; caller bound 420 s (VJOIN=1 adds the join file's build and read,
# 0.7 s measured, and the join, 1.9 s measured with one shot of a 1 s settle,
# at most 60 s bounded).  custodian_kill: ~102 s to the custodian's
# death + V restart ~15 s + V mount (dead-gate window ~65 s + fence, replay
# and takeover ~40 s; measured 67 s to the preempt on s614b) + W restart ~15 s
# + W mount ~90 s (measured s614b) + one admission retry <=60 s + engine
# <=5 s + free-query + probes ~40 s + captures ~10 s => ~440 s; caller bound
# 600 s.  A timeout IS a failure.
#
# TRANSPORT=caw runs the same producer on the COMPARE AND WRITE lock manager
# (D-CAW-FOREIGN-REPLAY-REFUSES-AN-OPEN-EFI-AND-QUARANTINES-THE-AG): the pair
# must already be mounted on CAW (force_transport=0), and a returning node joins
# with prep_node.sh caw.  On CAW the verdict flip also needs obl_caw_complete=1
# on W, the survivor that replays V's slice, so a CAW lap's class follows W's
# value; OBL_CAW=0|1 writes it on W for the lap (put back at exit), 0 being the
# same-build control of that record.  CLASS=control|fix overrides the class
# the knobs imply: a build from before the switch refuses on CAW whatever
# obl_complete_enable says, so its CAW lap is a control only when said so.
#
# derived time budget with PREP_GROUP, KINTENT=1 and COLDCHK=1 on top of
# MODE=custodian_kill: prep <=300 s (run.sh's own prep_cluster budget, which
# includes host lock and VM boot waits; 29-31 s measured with none) + the
# KINTENT producer <=70 s (W's build ~3 s, V's read ~1 s, W's hold <=30 s,
# window ~5 s) + the custodian_kill lap's 600 s + the cold check (two unmounts
# <=60 s each, chk <=200 s) => caller bound 1290 s.  The KINTENT control
# (KEXPECT=stall) ends after V's return: prep 300 + ~110 s to the custodian's
# death + V restart ~15 s + the remount's 200 s + the 150 s wait for the freeze
# timeout + ~30 s of windows and the destroy => ~805 s.
#
# derived time budget (MODE=rerun_reuse): MODE=complete's path to the
# completion (~30 s measured) + one re-run after the worker's retry delay
# (30 s measured) + the unmount (<=45 s) + a cold chk_mxfs -n (170 s, the
# bound tests/foreign_replay_ag_lap.sh uses on this rig class; <1 s measured
# on the 20 GB pool LUN) => ~280 s worst case; measured walls 63 s and 65 s
# (20261103T193222Z_intents2tcp_rrctl, 20261103T193509Z_intents2tcp_rrfix).
# MODE=refill_take takes the same path (one re-run after the worker's 30 s
# retry delay, an unmount, the cold check) => the same ~280 s worst case and
# the same caller bound.
#
# REJOIN_MODARGS='name=value ...' is added to the insmod line of every node
# rejoin() restarts (prep_node.sh MXFS_EXTRA_MODARGS).  A restarted node loads
# a fresh module, so a switch a control arm needs on the node that comes back
# (MODE=custodian_kill: boot_finish_handed=0, boot_k_exclude_replayed=0) can
# only be set this way; a sysfs write before the kill dies with the VM.
# W and V are positional: the node that mounts first takes slot 0, so
# 'test2 test1' puts the victim in slot 0, the slot a bootstrap owner would
# choose as its own log K when nothing passes a replayed slice over.
#
# Usage: [TRANSPORT=tcp|caw] [CLASS=control|fix] [CHURN=0|1] [MODE=complete|custodian_kill|rerun_reuse|refill_take] [PROGRESS=0|1] [DECIDE=0|1] [REJOIN_MODARGS=...] tests/d_intents_2tcp_open_efi.sh <label> [W=test1] [V=test2]
# Exit 0 = every assertion met, 1 = an assertion failed, 2 = ABORT (precondition),
# 3 = INCONCLUSIVE (the KINTENT control was not exposed).
set -u
LABEL=${1:?label}; W=${2:-test1}; V=${3:-test2}
CHURN=${CHURN:-0}; MODE=${MODE:-complete}
REJOIN_MODARGS=${REJOIN_MODARGS:-}
KINTENT=${KINTENT:-0}; KEXPECT=${KEXPECT:-settle}; PREP_GROUP=${PREP_GROUP:-}; COLDCHK=${COLDCHK:-1}
case "$KINTENT/$KEXPECT" in 0/*|1/stall|1/settle) ;; *) echo "ABORT: KINTENT must be 0|1 and KEXPECT stall|settle (got $KINTENT/$KEXPECT)"; exit 2 ;; esac
[ "$KINTENT" = 1 ] && [ "$MODE" != custodian_kill ] && { echo "ABORT: KINTENT=1 needs MODE=custodian_kill"; exit 2; }
VJOIN=${VJOIN:-0}
case "$VJOIN" in 0|1) ;; *) echo "ABORT: VJOIN must be 0 or 1 (got '$VJOIN')"; exit 2 ;; esac
VGETBUF=${VGETBUF:-0}
case "$VGETBUF" in 0|1) ;; *) echo "ABORT: VGETBUF must be 0 or 1 (got '$VGETBUF')"; exit 2 ;; esac
VGETBUF_SHARD=${VGETBUF_SHARD:-0}
case "$VGETBUF_SHARD" in ''|*[!0-9]*) echo "ABORT: VGETBUF_SHARD must be a count (got '$VGETBUF_SHARD')"; exit 2 ;; esac
[ "$VGETBUF_SHARD" -gt 0 ] && [ "$VGETBUF" != 1 ] && { echo "ABORT: VGETBUF_SHARD needs VGETBUF=1"; exit 2; }
VGETBUF_AGFL=${VGETBUF_AGFL:-0}; VGETBUF_RETIRE=${VGETBUF_RETIRE:-0}
case "$VGETBUF_AGFL/$VGETBUF_RETIRE" in 0/0|0/1|1/0|1/1) ;; *) echo "ABORT: VGETBUF_AGFL and VGETBUF_RETIRE must be 0 or 1 (got '$VGETBUF_AGFL/$VGETBUF_RETIRE')"; exit 2 ;; esac
[ "$VGETBUF_AGFL$VGETBUF_RETIRE" != 00 ] && [ "$VGETBUF" != 1 ] && { echo "ABORT: VGETBUF_AGFL/VGETBUF_RETIRE need VGETBUF=1"; exit 2; }
GBR_FLAGS="$([ "$VGETBUF_AGFL" = 1 ] && echo agfl) $([ "$VGETBUF_RETIRE" = 1 ] && echo retire)"
TRANSPORT=${TRANSPORT:-tcp}
case "$TRANSPORT" in
    tcp) FT=1 ;;
    caw) FT=0 ;;
    *) echo "ABORT: TRANSPORT must be tcp or caw (got '$TRANSPORT')"; exit 2 ;;
esac
cd "$(dirname "$0")/.." || exit 2
SSH=tools/mxfs_sshpass.sh
VIRSH="sudo virsh -c qemu:///system"
MNT=${MXFS_MNT:-/mnt/shared}
P=/sys/module/mxfs/parameters
# Hold both domains for the lap's lifetime: tools/vm_pool.sh shuts off a VM
# nobody holds once the grace after the run.sh that started it has run out
# (600 s), and this lap, with a prep and a cold check, can outlast that.  The
# release after this shell exits is lap_chain.sh's: a next lap takes the hold
# back within seconds, the last one leaves the domains to the grace.
. "$(dirname "$0")/lib/runlock.sh"
vmhold_take "d_intents_2tcp_open_efi $LABEL" "$W" "$V" || { echo "ABORT: could not hold the VMs $W $V"; exit 2; }
( setsid tools/vm_pool.sh release --after $$ "$W" "$V" </dev/null >/dev/null 2>&1 & )
if [ -n "$PREP_GROUP" ]; then
    PREPLOG=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_intents2tcp_${LABEL}_prep.log
    # No outer timeout: run.sh grades prep_cluster against its own budget
    # (tests/suite/manifest, 300 s).  The 150 s outer bound this replaced also
    # counted the host power-lock, pool-lock and VM boot waits ahead of the
    # prep: lap ksfix2 ABORTed with rc=124 on a 31 s prep behind 114 s of
    # them (/mxfs/evidence/20261103T213635Z_intents2tcp_ksfix2_prep.log).
    MXFS_FORCE_PREP=1 ./run.sh 2/net/mesh/direct --group "$PREP_GROUP" prep_cluster > "$PREPLOG" 2>&1; prc=$?
    echo "  MEASURED prep (group $PREP_GROUP): rc=$prc $(grep -a 'prep_cluster OK' "$PREPLOG" | tail -1 | cut -c1-160) log=$PREPLOG"
    [ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$PREPLOG" || { echo "ABORT: prep_cluster on group $PREP_GROUP did not report OK (rc=$prc)"; echo "RESULT d_intents_2tcp_open_efi label=$LABEL ABORT prep rc=$prc"; exit 2; }
fi
# the device under test by identity, not by path: the LUN this rig declares
# (data/rigs.json), verified by its WWID on the node, and the node's live mxfs
# mount when it has one; MXFS_DEV names a candidate that must be that LUN.
# mxfs_dev_resolve (tests/lib/rig.sh) ABORTs on anything else, never defaults
. "$(dirname "$0")/lib/rig.sh"
mxfs_dev_resolve "$W"; MXFS_DEV=$MXFS_DEV_RESOLVED
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_intents2tcp_$LABEL
mkdir -p "$OUT"
fails=0
# rs/rsx/measure/capture_require (tests/lib/rig.sh; rs and rsx both close
# stdin): every capture a verdict is counted from crosses the boundary in
# the parent shell first; a failed acquisition is an ABORT, never a count of
# zero.
. "$(dirname "$0")/lib/rig.sh"
# ck: tests/lib/rig.sh (sourced above) provides it, and its version ABORTs on an EMPTY value instead of printing a FAIL about MXFS
ge1() { [ "${1:-0}" -ge 1 ] 2>/dev/null && echo yes || echo no; }
cnt() { rs 20 "$1" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -ac '$2'" | tr -dc '0-9'; }
waitfor() { local i=0; while [ $i -lt "$3" ]; do [ "$(cnt "$1" "$2")" -ge 1 ] 2>/dev/null && { echo $i; return 0; }; sleep 3; i=$((i+3)); done; echo timeout; return 1; }
t0=$(date +%s); el() { echo $(( $(date +%s) - t0 )); }
SV=$(modinfo mxfs.ko 2>/dev/null | sed -n 's/^srcversion: *//p')
MARK="I2T-$LABEL-$$"
echo "=== d_intents_2tcp_open_efi label=$LABEL W=$W V=$V mode=$MODE churn=$CHURN sv=$SV rejoin_modargs=[${REJOIN_MODARGS}] out=$OUT $(date -u +%FT%TZ) ==="

OBL_CAW_LOADED=""
if [ -n "${OBL_CAW:-}" ]; then
    [ "$TRANSPORT" = caw ] || { echo "ABORT: OBL_CAW applies to TRANSPORT=caw only"; exit 2; }
    case "$OBL_CAW" in 0|1) ;; *) echo "ABORT: OBL_CAW must be 0 or 1 (got '$OBL_CAW')"; exit 2 ;; esac
    OBL_CAW_LOADED=$(rs 15 "$W" "cat $P/obl_caw_complete 2>/dev/null" | grep -ao '^[01]$' | head -1)
    [ -n "$OBL_CAW_LOADED" ] || { echo "ABORT: $W does not expose obl_caw_complete"; exit 2; }
    v=$(rs 15 "$W" "echo $OBL_CAW > $P/obl_caw_complete && cat $P/obl_caw_complete")
    [ "$v" = "$OBL_CAW" ] || { echo "ABORT: $W did not take obl_caw_complete=$OBL_CAW (read back '$v')"; exit 2; }
fi
FIX=0; CAWOFF=0
for n in $W $V; do
    info=$(rs 20 "$n" "echo sv=\$(cat /sys/module/mxfs/srcversion) ft=\$(cat $P/force_transport) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) hold=\$(test -w $P/dbg_efd_hold_ms && echo 1 || echo 0) fix=\$(test -w $P/obl_complete_enable && echo \$(cat $P/obl_complete_enable) || echo 0) cawc=\$(cat $P/obl_caw_complete 2>/dev/null || echo absent) ehold=\$(test -w $P/dbg_obl_engine_hold_ms && echo 1 || echo 0) tok=\$(cat $P/foreign_replay_token_enforce)" | tr -d '\n')
    echo "  INFO $n $info"
    [[ "$info" == *"sv=$SV"* ]] || { echo "ABORT: $n srcversion != tree $SV"; exit 2; }
    [[ "$info" == *"ft=$FT"* ]] || { echo "ABORT: $n not on $TRANSPORT (force_transport != $FT)"; exit 2; }
    [[ "$info" == *"m=1"* ]]   || { echo "ABORT: $n not mounted"; exit 2; }
    [[ "$info" == *"hold=1"* ]] || { echo "ABORT: $n lacks dbg_efd_hold_ms"; exit 2; }
    [[ "$info" == *"fix=1"* ]] && FIX=1
    [ "$TRANSPORT" = caw ] && [ "$n" = "$W" ] && [[ "$info" != *"cawc=1 "* ]] && CAWOFF=1
done
# on CAW nothing completes unless W, the replaying survivor, has the CAW flip on
[ "$CAWOFF" = 1 ] && FIX=0
case "${CLASS:-}" in
    control) FIX=0 ;;
    fix) [ $FIX = 1 ] || { echo "ABORT: CLASS=fix but completion is off (obl_complete_enable must be 1, and on CAW obl_caw_complete=1 on $W)"; exit 2; } ;;
    '') ;;
    *) echo "ABORT: CLASS must be control or fix (got '$CLASS')"; exit 2 ;;
esac
echo "  INFO build class: $([ $FIX = 1 ] && echo "FIX (obl_complete_enable=1$([ "$TRANSPORT" = caw ] && echo ', obl_caw_complete=1 on W'))" || echo 'CONTROL (no completion)')${CLASS:+ (CLASS=$CLASS)} transport=$TRANSPORT${OBL_CAW:+ OBL_CAW=$OBL_CAW (loaded $OBL_CAW_LOADED)}"
[ "$MODE" = custodian_kill ] && [ $FIX != 1 ] && { echo "ABORT: MODE=custodian_kill needs the fix build"; exit 2; }
[ "$MODE" = rerun_reuse ] && [ $FIX != 1 ] && { echo "ABORT: MODE=rerun_reuse needs the completion engine (fix build)"; exit 2; }
[ "$MODE" = refill_take ] && [ $FIX != 1 ] && { echo "ABORT: MODE=refill_take needs the completion engine (fix build)"; exit 2; }
PROG=${PROGRESS:-1}
case "$PROG" in 0|1) ;; *) echo "ABORT: PROGRESS must be 0 or 1 (got '$PROG')"; exit 2 ;; esac
DECIDE=${DECIDE:-1}
case "$DECIDE" in 0|1) ;; *) echo "ABORT: DECIDE must be 0 or 1 (got '$DECIDE')"; exit 2 ;; esac
EXPECT=${EXPECT:-fix}
if [ "$MODE" = terminal_rejoin ]; then
    [ $FIX = 1 ] || { echo "ABORT: MODE=terminal_rejoin needs the obl_complete_enable knob (fix build)"; exit 2; }
    rs 15 "$W" "echo 0 > $P/obl_complete_enable && cat $P/obl_complete_enable" | grep -qx 0 || { echo "ABORT: could not switch completion off on $W"; exit 2; }
    # put back by capture() on every exit: a trap set here was replaced by the
    # 'trap capture EXIT' below, which left W's completion off after the lap
    TR_RESTORE=1
    FIX=0
    echo "  INFO $W completion switched OFF for this lap (obl_complete_enable=0): the replay will be terminally refused; expect=$EXPECT"
fi
for n in $W $V; do rs 12 "$n" "echo '$MARK' > /dev/kmsg" >/dev/null; done
TR_RESTORE=${TR_RESTORE:-0}
capture() {
    # the switches this lap wrote on W, put back on every exit
    [ "$TR_RESTORE" = 1 ] && rs 15 "$W" "echo 1 > $P/obl_complete_enable" >/dev/null
    [ -n "$OBL_CAW_LOADED" ] && rs 15 "$W" "echo $OBL_CAW_LOADED > $P/obl_caw_complete" >/dev/null
    rs 40 "$W" "dmesg | sed -n \"/$MARK/,\\\$p\"" > "$OUT/dmesg_${W}.txt" 2>/dev/null
    echo "  INFO capture: $W=$(wc -l < "$OUT/dmesg_${W}.txt") lines (+$(el)s)"
}
trap capture EXIT
trap 'capture; exit 124' TERM

# ── 1. the victim's fragmented files, published to the survivor ──
DIR=$MNT/.icensus_$LABEL
rs 90 "$V" "mkdir -p $DIR && python3 - <<'EOF'
import os
d='$DIR'
for f in range(8):
    fd=os.open(os.path.join(d,'frag%d'%f), os.O_CREAT|os.O_WRONLY|os.O_TRUNC, 0o644)
    for i in range(4096):
        os.pwrite(fd, b'\\xa5'*4096, i*8192)
    os.fsync(fd); os.close(fd)
dfd=os.open(d, os.O_RDONLY); os.fsync(dfd)
print('ok ino=%d'%os.stat(d).st_ino)
EOF" > "$OUT/build.txt"
grep -q '^ok' "$OUT/build.txt" || { echo "ABORT: V fragmented-file build failed: $(cat "$OUT/build.txt")"; exit 2; }
DINO=$(grep -ao 'ino=[0-9]*' "$OUT/build.txt" | cut -d= -f2)
value_now_into ext "$V" 20 "$OUT/rv_ext_1.txt" '^[0-9]+$' "ext on $V" "filefrag -v $DIR/frag0 2>/dev/null | grep -ac '^ *[0-9][0-9]*:' || [ \$? = 1 ]"
echo "  INFO V built 8 files in $DIR (ino $DINO), frag0 extents=$ext (+$(el)s)"
ck "V's files are fragmented (>=2000 extents)" "$([ "${ext:-0}" -ge 2000 ] && echo yes || echo no)" "yes"
measure "$W" 60 "$OUT/rv_pub_2.txt" '^[0-9]+$' "the listing and read of the 8 frag files on $W" "ls -l $DIR | grep -c frag; for f in $DIR/frag*; do head -c 4096 \$f | wc -c; done | grep -c 4096 || [ \$? = 1 ]"; pub=$(cat "$OUT/rv_pub_2.txt")
echo "  INFO published via $W: listed=$(echo "$pub" | sed -n 1p | tr -dc '0-9') read=$(echo "$pub" | sed -n 2p | tr -dc '0-9') (+$(el)s)"
ck "W listed and read all 8 files (published before the rm)" "$(echo "$pub" | sed -n 2p | tr -dc '0-9')" "8"
JFILE=$DIR/vjoin_$LABEL; JN=1024
if [ "$VJOIN" = 1 ]; then
    # The join file: V writes it (its blocks and bmbt in V's AGs) and W reads
    # it, so it is PUBLISHED and the replay of V's punches on it is authorized.
    measure "$V" 60 "$OUT/vjoin_build.txt" '^BTJ-BUILD extents=' "the join file's build on $V" "/src/mxfs/tests/lib/node_btree_join.sh build $JFILE $JN"
    jext=$(grep -ao 'BTJ-BUILD extents=[0-9]*' "$OUT/vjoin_build.txt" | cut -d= -f2)
    value_now_into jread "$W" 30 "$OUT/rv_jpub.txt" '^[0-9]+$' "the read of V's join file on $W" "head -c 4096 $JFILE | wc -c"
    echo "  INFO VJOIN: V built $JFILE ($(grep -ao 'ino=[0-9]*' "$OUT/vjoin_build.txt")), extents=$jext; W read $jread bytes of it (+$(el)s)"
    ck "VJOIN: V's join file has one extent per write" "$jext" "$JN"
    ck "VJOIN: W read V's join file (published before the hold)" "$jread" "4096"
fi
GDIR=$DIR/getbuf
if [ "$VGETBUF" = 1 ]; then
    # V's files whose inactivation frees blocks through get_buf; W reads each,
    # so every inode is PUBLISHED and the replay of V's removals is authorized
    measure "$V" 60 "$OUT/vgetbuf_build.txt" '^GBR-BUILD ok$' "the get_buf reach files' build on $V" "/src/mxfs/tests/lib/node_getbuf_reach.sh build $GDIR 8 4 2 $VGETBUF_SHARD $VGETBUF_AGFL"
    echo "  INFO VGETBUF: $(grep -a '^GBR-BUILD sym=' "$OUT/vgetbuf_build.txt") (+$(el)s)"
    if [ "$VGETBUF_SHARD" -gt 0 ]; then
        ck "VGETBUF: V built $VGETBUF_SHARD published sharded directories" "$(grep -ao ' shard=[0-9]*/[0-9]*' "$OUT/vgetbuf_build.txt" | tr -d ' ')" "shard=$VGETBUF_SHARD/$VGETBUF_SHARD"
    fi
    if [ "$VGETBUF_AGFL" = 1 ]; then
        ck "VGETBUF: V built the sparse AGFL-reach file (2 blocks)" "$(grep -ao ' agfl=[0-9]*/[0-9]*' "$OUT/vgetbuf_build.txt" | tr -d ' ')" "agfl=1/1"
    fi
    measure "$W" 40 "$OUT/rv_gpub.txt" '^GPUB ' "the read of V's get_buf reach files on $W" "python3 -c \"
import os, subprocess, sys
d = sys.argv[1]; s = l = x = sh = ag = 0
for n in sorted(os.listdir(d)):
    p = os.path.join(d, n)
    if n.startswith('gsym_'):
        s += len(os.readlink(p)) > 0
    elif n.startswith(('gleaf_', 'gnode_')):
        x += sum(len(os.getxattr(p, a)) > 0 for a in os.listxattr(p)); l += 1
    elif n.startswith('gshard_'):
        os.listdir(p)
        r = subprocess.run(['python3', '/src/mxfs/tests/dirshard_ioctl.py', 'info', p], capture_output=True, text=True, timeout=20)
        sh += r.returncode == 0 and r.stdout.startswith('state=PUBLISHED nshards=16 ')
    elif n.startswith('gagfl_'):
        with open(p, 'rb') as fh:
            ag += len(fh.read(4096)) == 4096
print('GPUB symlinks=%d attr_files=%d xattrs=%d shards=%d agfl_files=%d' % (s, l, x, sh, ag))
\" $GDIR"
    echo "  INFO VGETBUF published via $W: $(grep -a '^GPUB ' "$OUT/rv_gpub.txt")"
    ck "VGETBUF: W read every symlink and attribute file of V's (8 symlinks, 6 attr files)" "$(grep -ao 'symlinks=[0-9]* attr_files=[0-9]*' "$OUT/rv_gpub.txt")" "symlinks=8 attr_files=6"
    if [ "$VGETBUF_SHARD" -gt 0 ]; then
        ck "VGETBUF: W listed and read the INFO of every sharded directory of V's" "$(grep -ao 'shards=[0-9]*' "$OUT/rv_gpub.txt")" "shards=$VGETBUF_SHARD"
    fi
    if [ "$VGETBUF_AGFL" = 1 ]; then
        ck "VGETBUF: W read V's AGFL-reach file (published before the hold)" "$(grep -ao 'agfl_files=[0-9]*' "$OUT/rv_gpub.txt")" "agfl_files=1"
    fi
fi
WFILE=$DIR/vkeep_$LABEL; wagno=""; KEXPOSED=0
if [ "$KINTENT" = 1 ]; then
    # A fragmented file V writes and does NOT remove: its blocks land where
    # V's allocator puts the files whose EFI goes open.  Each node allocates
    # in AGs of its own, so a file W wrote, even in V's directory, landed
    # elsewhere (ksctl on 6BBBCD22: agno=8 against the case's ag_mask=0x2).
    # W reads it, so it is PUBLISHED and the bootstrap owner's replay of W's
    # punch on it is authorized (an unpublished inode's transactions are
    # refused).
    rs 60 "$V" "python3 - <<'EOF'
import os
p='$WFILE'
fd=os.open(p, os.O_CREAT|os.O_WRONLY|os.O_TRUNC, 0o644)
for i in range(256):
    os.pwrite(fd, b'\\x5a'*4096, i*8192)
os.fsync(fd); os.close(fd)
print('ok ino=%d'%os.stat(p).st_ino)
EOF" > "$OUT/wbuild.txt"
    grep -q '^ok' "$OUT/wbuild.txt" || { echo "ABORT: V's kept fragmented file build failed: $(cat "$OUT/wbuild.txt")"; echo "RESULT: ABORT label=$LABEL stage=kintent-build evidence=$OUT"; exit 2; }
    value_now_into wext "$V" 20 "$OUT/rv_wext.txt" '^[0-9]+$' "wext on $V" "filefrag -v $WFILE 2>/dev/null | grep -ac '^ *[0-9][0-9]*:' || [ \$? = 1 ]"
    value_now_into wread "$W" 30 "$OUT/rv_wpub.txt" '^[0-9]+$' "the read of V's kept file on $W" "head -c 4096 $WFILE | wc -c"
    echo "  INFO KINTENT: V built $WFILE ($(grep -ao 'ino=[0-9]*' "$OUT/wbuild.txt")), extents=$wext; W read $wread bytes of it (+$(el)s)"
    ck "V's kept file is fragmented (>=128 extents)" "$([ "${wext:-0}" -ge 128 ] && echo yes || echo no)" "yes"
    ck "W read V's kept file (published before the punch)" "$wread" "4096"
fi

# ── 2. the open EFI: arm the hold, start the removal, kill inside the hold ──
if [ "$MODE" = custodian_kill ]; then
    rs 15 "$W" "echo 90000 > $P/dbg_obl_engine_hold_ms && cat $P/dbg_obl_engine_hold_ms" | grep -qx 90000 || { echo "ABORT: could not arm dbg_obl_engine_hold_ms on $W"; exit 2; }
    echo "  INFO $W armed dbg_obl_engine_hold_ms=90000 (the custodian will be destroyed inside the hold)"
fi
if [ "$MODE" = rerun_reuse ]; then
    armed=$(rs 15 "$W" "test -w $P/obl_progress_enable && test -w $P/dbg_obl_engine_reuse && test -w $P/dbg_obl_engine_rerun_after && echo $PROG > $P/obl_progress_enable && echo 1 > $P/dbg_obl_engine_reuse && echo 1 > $P/dbg_obl_engine_rerun_after && echo armed=\$(cat $P/obl_progress_enable)\$(cat $P/dbg_obl_engine_reuse)\$(cat $P/dbg_obl_engine_rerun_after)" | tr -d '\r')
    [ "$armed" = "armed=${PROG}11" ] || { echo "ABORT: could not arm the re-run positive control on $W (got '$armed')"; exit 2; }
    trap 'rs 15 "$W" "echo 1 > $P/obl_progress_enable; echo 0 > $P/dbg_obl_engine_reuse; echo 0 > $P/dbg_obl_engine_rerun_after" >/dev/null 2>&1; capture' EXIT
    echo "  INFO $W armed the re-run positive control: obl_progress_enable=$PROG dbg_obl_engine_reuse=1 dbg_obl_engine_rerun_after=1 ($([ "$PROG" = 0 ] && echo 'CONTROL: the re-run must free the reused extent a second time' || echo 'FIX: the re-run must skip the recorded extent'))"
fi
if [ "$MODE" = refill_take ]; then
    armed=$(rs 15 "$W" "test -w $P/obl_decide_first && test -w $P/dbg_obl_refill_takes_entry && test -w $P/dbg_obl_prog_fail_after && echo $DECIDE > $P/obl_decide_first && echo 1 > $P/dbg_obl_refill_takes_entry && echo 1 > $P/dbg_obl_prog_fail_after && echo armed=\$(cat $P/obl_decide_first)\$(cat $P/dbg_obl_refill_takes_entry)\$(cat $P/dbg_obl_prog_fail_after)\$(cat $P/obl_progress_enable)" | tr -d '\r')
    [ "$armed" = "armed=${DECIDE}111" ] || { echo "ABORT: could not arm the refill-take positive control on $W (got '$armed')"; echo "RESULT: ABORT label=$LABEL mode=$MODE decide=$DECIDE stage=arm evidence=$OUT"; exit 2; }
    trap 'rs 15 "$W" "echo 1 > $P/obl_decide_first; echo 0 > $P/dbg_obl_refill_takes_entry; echo 0 > $P/dbg_obl_prog_fail_after" >/dev/null 2>&1; capture' EXIT
    echo "  INFO $W armed the refill-take positive control: obl_decide_first=$DECIDE dbg_obl_refill_takes_entry=1 dbg_obl_prog_fail_after=1 obl_progress_enable=1 ($([ "$DECIDE" = 0 ] && echo 'CONTROL: the re-run must refill first, take the free entry onto the AGFL and free it a second time' || echo 'FIX: the re-run must decide the free entry FULL before any refill'))"
fi
# KINTENT adds W's own hold (<=70 s) between V's hold and V's destroy, so V's
# hold must outlast it
VHOLD=60000; [ "$KINTENT" = 1 ] && VHOLD=150000
rs 15 "$V" "echo $VHOLD > $P/dbg_efd_hold_ms && cat $P/dbg_efd_hold_ms" | grep -qx $VHOLD || { echo "ABORT: could not arm dbg_efd_hold_ms on $V"; exit 2; }
rs 15 "$V" "setsid nohup sh -c 'for f in $DIR/frag*; do rm -f \$f & done; wait' >/dev/null 2>&1 & echo started" | grep -q started || { echo "ABORT: could not start the unlink burst on $V"; exit 2; }
wait_for_into t "$V" 30 "$MARK" "P-EFD-HOLD start"; ck "V entered the EFD hold with a durable EFI (${t}s)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
[ "$t" != timeout ] || { echo "ABORT: no P-EFD-HOLD on $V — nothing to destroy into"; rs 10 "$V" "echo 0 > $P/dbg_efd_hold_ms"; exit 2; }
if [ "$KINTENT" = 1 ]; then
    # V is inside its own hold and issues nothing more.  W punches the whole
    # of V's kept file with its own hold armed: W's first free forces W's EFI
    # durable and holds its EFD before __xfs_free_extent takes any AG grant.
    # A punch, not an unlink: it needs neither the directory nor the AGI,
    # which V's unlinks may still hold.
    rs 15 "$W" "echo 180000 > $P/dbg_efd_hold_ms && cat $P/dbg_efd_hold_ms" | grep -qx 180000 || { echo "ABORT: could not arm dbg_efd_hold_ms on $W"; echo "RESULT: ABORT label=$LABEL stage=kintent-arm evidence=$OUT"; exit 2; }
    rs 15 "$W" "setsid nohup fallocate -p -o 0 -l $((256*8192)) $WFILE >/dev/null 2>&1 < /dev/null & echo started" | grep -q started || { echo "ABORT: could not start W's punch"; echo "RESULT: ABORT label=$LABEL stage=kintent-punch evidence=$OUT"; exit 2; }
    wait_for_into t "$W" 30 "$MARK" "P-EFD-HOLD start"; ck "KINTENT: W entered its own EFD hold with a durable EFI (${t}s)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
    [ "$t" != timeout ] || { echo "ABORT: no P-EFD-HOLD on $W -- its slice would carry no open intent"; rs 10 "$W" "echo 0 > $P/dbg_efd_hold_ms"; echo "RESULT: ABORT label=$LABEL stage=kintent-hold evidence=$OUT"; exit 2; }
    window_into "$OUT/win_whold.txt" "$W" 20 "$MARK"
    whold=$(grep -a 'P-EFD-HOLD start' "$OUT/win_whold.txt" | head -1)
    wagno=$(echo "$whold" | grep -ao ' agno=[0-9]*' | cut -d= -f2)
    echo "  INFO KINTENT W: $(echo "$whold" | cut -c1-200)"
    [ -n "$wagno" ] || { echo "ABORT: W's P-EFD-HOLD line carries no agno= (a build older than the probe)"; echo "RESULT: ABORT label=$LABEL stage=kintent-agno evidence=$OUT"; exit 2; }
fi
if [ "$VJOIN" = 1 ]; then
    # Inside V's hold (the held EFI pins V's log tail, so everything V commits
    # from here is in the slice W replays): the join that frees a bmbt leaf
    # read with a retired log item.  Bounded: up to 6 shots of a 1 s settle.
    measure "$V" 60 "$OUT/vjoin.txt" '^BTJ-RESULT ' "the btree join on $V inside its hold" "/src/mxfs/tests/lib/node_btree_join.sh join $JFILE $JN 6 1"
    grep -a '^BTJ-' "$OUT/vjoin.txt" | cut -c1-240 | sed 's/^/  MEASURED VJOIN /'
fi
if [ "$VGETBUF" = 1 ]; then
    # Inside V's hold: the removals whose inactivation frees through get_buf,
    # then a log force.  Bounded: the removals plus up to 15 s for the lines.
    measure "$V" 60 "$OUT/vgetbuf.txt" '^GBR-RESULT ' "the get_buf reach removals on $V inside its hold" "/src/mxfs/tests/lib/node_getbuf_reach.sh remove $GDIR 15 $GBR_FLAGS"
    grep -a '^GBR-' "$OUT/vgetbuf.txt" | cut -c1-240 | sed 's/^/  MEASURED VGETBUF /'
fi
# The whole log since the mark, unfiltered: this is the victim's last word, and
# the survivor's replay is judged against what the victim did before it.  A
# filter of seven probes kept no line of any release, so a replay that refused
# tenures the victim had released could not be traced to the release that
# ended them.
measure "$V" 15 "$OUT/dmesg_${V}_prekill.txt" '^DMESG_END$' "the victim's pre-kill kernel log on $V" "dmesg | sed -n \"/$MARK/,\\\$p\"; echo DMESG_END"
echo "  INFO victim pre-kill capture: $(wc -l < "$OUT/dmesg_${V}_prekill.txt") lines; $(grep -a 'P-EFD-HOLD start' "$OUT/dmesg_${V}_prekill.txt" | head -1 | cut -c1-160)"
$VIRSH destroy "$V" >/dev/null 2>&1; KILL_T=$(date +%s); echo "  INFO virsh destroy $V rc=$? at $(date -u +%T) (+$(el)s)"

# ── 3. the survivor's replay: census, then refusal (control) or completion (fix) ──
wait_for_into t "$W" 110 "$MARK" "elected (slot"; ck "W elected to replay V's slice (${t}s after the kill)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
vline=$(rs 20 "$W" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -a 'lease expired/died' | head -1")
vslot=$(echo "$vline" | grep -ao '(slot [0-9]*' | tr -dc '0-9'); vid=$(echo "$vline" | grep -ao 'node [0-9]* (slot' | tr -dc '0-9')
echo "  INFO victim node=$vid slot=$vslot"
[ -n "$vslot" ] || { echo "ABORT: could not parse the victim's slot"; exit 2; }
CHURN_PID=""
if [ "$CHURN" = 1 ]; then
    # the survivor's ordinary work inside the frozen AG, from the election to
    # the completion: every op must either proceed or park on the freeze and
    # then proceed — never fail, never time out
    rs 15 "$W" "mkdir -p $DIR/churn 2>/dev/null; rm -f /tmp/churn_$LABEL.log; touch /tmp/churn_go_$LABEL; setsid nohup sh -c 'i=0; n=0; e=0; while [ -f /tmp/churn_go_$LABEL ]; do d=$DIR/churn/c\$i; if mkdir \$d 2>>/tmp/churn_$LABEL.err && echo x > \$d/f 2>>/tmp/churn_$LABEL.err && rm -rf \$d 2>>/tmp/churn_$LABEL.err; then n=\$((n+1)); else e=\$((e+1)); fi; i=\$((i+1)); echo \"ops=\$n errs=\$e\" > /tmp/churn_$LABEL.log; done' >/dev/null 2>&1 & echo started" | grep -q started && CHURN_PID=1
    echo "  INFO churn arm on $W in $DIR/churn: $([ -n "$CHURN_PID" ] && echo started || echo NOT started) (+$(el)s)"
fi
wait_for_into t "$W" 90 "$MARK" "P226-ICENSUS victim_slot=$vslot "; ck "census summary printed for slot $vslot (${t}s)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
cl=$(rs 20 "$W" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -a 'P226-ICENSUS victim_slot=$vslot ' | tail -1")
echo "  INFO $(echo "$cl" | cut -c1-230)"
open=$(echo "$cl" | grep -ao ' open=[0-9]*' | tr -dc '0-9'); intents=$(echo "$cl" | grep -ao ' intents=[0-9]*' | tr -dc '0-9')
nextents=$(echo "$cl" | grep -ao ' extents=[0-9]*' | tr -dc '0-9')
ck "census saw intents in the slice (intents>=1)" "$(ge1 "$intents")" "yes"
ck "census left >=1 intent undischarged" "$(ge1 "$open")" "yes"
split=$(rs 20 "$W" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -a 'P226-ICENSUS-SPLIT victim_slot=$vslot ' | tail -1")
echo "  INFO $(echo "$split" | cut -c1-230)"
rs 20 "$W" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -a 'P226-ICENSUS-CLASS' | head -8 | cut -c1-230" | sed 's/^/  INFO /'
agmask=""
if [ $FIX = 1 ]; then
    wait_for_into t "$W" 60 "$MARK" "P226-FR-INTENTS-RECOVERABLE slot $vslot"; ck "replay SUCCEEDED with an OPEN obligation case (P226-FR-INTENTS-RECOVERABLE, ${t}s)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
    if [ "$t" = timeout ]; then
        rs 20 "$W" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -a 'P226-FR-INTENTS\|P241-RECOV-TERMINAL\|P226-OBL' | head -4 | cut -c1-260" | sed 's/^/  INFO /'
        echo "=== d_intents_2tcp_open_efi $LABEL: fails=$fails wall=$(el)s out=$OUT — the verdict did not flip; nothing else can be measured (the LUN carries a quarantined slice: re-prep) ==="
        exit 1
    fi
    rs 20 "$W" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -a 'P226-FR-INTENTS-RECOVERABLE\|P-OBL-PARK\|P226-OBL-WRITE\|P234-RECOV-IMAGES-REPLAYED\|P-OBL-OPEN \|P-OBLF-\|P-COMPLETE-RETIRE-TIMING' | head -12 | cut -c1-230" | sed 's/^/  INFO /'
    window_count_into wc1 "$W" 20 "$MARK" "P-OBL-PARK count=" "OPEN obligation list parked for the ladder (P-OBL-PARK)"
    ck "OPEN obligation list parked for the ladder (P-OBL-PARK)" "$(ge1 "$wc1")" "yes"
    window_count_into wc2 "$W" 20 "$MARK" "P-OBL-OPEN slot=$vslot" "ladder took the OPEN branch (P-OBL-OPEN: grants retired, AGs frozen)"
    ck "ladder took the OPEN branch (P-OBL-OPEN: grants retired, AGs frozen)" "$(ge1 "$wc2")" "yes"
    window_count_into wc3 "$W" 20 "$MARK" "P-OBLF-INSTALL slot=$vslot" "freeze installed on the survivor (P-OBLF-INSTALL)"
    ck "freeze installed on the survivor (P-OBLF-INSTALL)" "$(ge1 "$wc3")" "yes"
    agmask=$(rs 20 "$W" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -a 'P-OBL-OPEN slot=$vslot' | tail -1" | grep -ao 'ag_mask=0x[0-9a-f]*' | head -1 | cut -d= -f2)
    if [ "$KINTENT" = 1 ]; then
        if [ -n "$agmask" ] && [ -n "$wagno" ] && [ $(( (agmask >> wagno) & 1 )) = 1 ]; then KEXPOSED=1; fi
        echo "  MEASURED KINTENT exposure: W's held extent agno=$wagno, V's case ag_mask=${agmask:-?} -> EXPOSED=$KEXPOSED"
    fi
    if [ "$MODE" = custodian_kill ]; then
        wait_for_into t "$W" 60 "$MARK" "P-OBL-ENGINE-HOLD slot=$vslot"; ck "engine committed entry 0 and entered the hold (${t}s)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
        [ "$t" != timeout ] || { echo "ABORT: no engine hold on $W — cannot kill the custodian inside it"; exit 2; }
        rs 20 "$W" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -a 'P-OBL-ENGINE-' | cut -c1-230" > "$OUT/dmesg_${W}_engine_prekill.txt" 2>/dev/null
        sed 's/^/  INFO W(pre-kill): /' "$OUT/dmesg_${W}_engine_prekill.txt" | head -6
        capture
        $VIRSH destroy "$W" >/dev/null 2>&1; echo "  INFO virsh destroy $W (the custodian, inside the hold) rc=$? at $(date -u +%T) (+$(el)s)"
    else
        wait_for_into t "$W" 120 "$MARK" "P-OBL-COMPLETE slot=$vslot"; ck "engine completed the case (P-OBL-COMPLETE, ${t}s)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
    fi
else
    wait_for_into t "$W" 60 "$MARK" "P241-RECOV-TERMINAL slot=$vslot .*REFUSED"; ck "terminal verdict REFUSED durable on slot $vslot (${t}s)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
    tl=$(rs 20 "$W" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -a 'P241-RECOV-TERMINAL slot=$vslot ' | tail -1")
    reason=$(echo "$tl" | grep -ao 'reason=[0-9]*' | head -1 | tr -dc '0-9')
    echo "  INFO terminal: $(echo "$tl" | cut -c1-230)"
    ck "refusal reason is INTENTS-UNDISCHARGED(8) or POLICY-REFUSED(1)" "$([ "${reason:-0}" = 8 ] || [ "${reason:-0}" = 1 ] && echo yes || echo no)" "yes"
    und=$(rs 20 "$W" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -a 'P226-FR-INTENTS-UNDISCHARGED slot $vslot' | tail -1")
    echo "  INFO $(echo "$und" | cut -c1-300)"
    window_count_into wc4 "$W" 20 "$MARK" "P226-FR-INTENTS-UNDISCHARGED slot $vslot" "P226-FR-INTENTS-UNDISCHARGED printed for slot  vslot"
    ck "P226-FR-INTENTS-UNDISCHARGED printed for slot $vslot" "$(ge1 "$wc4")" "yes"
    refl=$(rs 20 "$W" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -a 'slice replay refused' | tail -1")
    echo "  INFO $(echo "$refl" | cut -c1-260)"
    agmask=$(echo "$refl" | grep -ao 'ag_mask=0x[0-9a-f]*' | head -1 | cut -d= -f2)
    window_count_into wc5 "$W" 20 "$MARK" "P163-RECOVERY-COMPLETE slot=$vslot" "ZERO P163-RECOVERY-COMPLETE for slot  vslot (never published as recove"
    ck "ZERO P163-RECOVERY-COMPLETE for slot $vslot (never published as recovered)" "$wc5" "0"
fi

# the completion's evidence, on the node that completed it (W, or after a
# custodian kill, whichever node took the case over)
CNODE=$W
completion_asserts() {
    local n=$1
    measure "$n" 20 "$OUT/dmesg_${n}_completion.txt" '^DMESG_END$' "the completion kernel log on $n" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -a 'P-OBL-ENGINE-\|P-OBL-PROGRESS-\|P-OBL-DONE-WRITE\|P234-RECOV-OBLIGATIONS-DONE\|P-OBL-COMPLETE\|P-OBLF-\|P163-RECOVERY-COMPLETE slot=$vslot\|P-COMPLETE-RETIRE-TIMING\|P-OBL-CAW-RETIRED' | cut -c1-230; echo DMESG_END"
    # on CAW the OPEN branch also clears the dead node's lock bits (a resumable
    # purge and flush, v5_caw_obl_retire) before its case can complete
    [ "$TRANSPORT" = caw ] && ck "the OPEN branch retired the dead node's CAW bits on $n (P-OBL-CAW-RETIRED)" "$(ge1 "$(grep -ac 'P-OBL-CAW-RETIRED slot='"$vslot" "$OUT/dmesg_${n}_completion.txt")")" "yes"
    sed 's/^/  INFO /' "$OUT/dmesg_${n}_completion.txt" | head -24
    local freed full resumed
    freed=$(grep -ac 'P-OBL-ENGINE-EXTENT slot='"$vslot"' .*EMPTY->freed' "$OUT/dmesg_${n}_completion.txt")
    full=$(grep -ac 'P-OBL-ENGINE-EXTENT slot='"$vslot"' .*FULL->already-free' "$OUT/dmesg_${n}_completion.txt")
    # the dead custodian's progress record: the entries it recorded are not
    # decided again (since 0.90.138), so they show as done=, not as FULL
    resumed=$(grep -a 'P-OBL-PROGRESS-RESUME slot='"$vslot"' done=' "$OUT/dmesg_${n}_completion.txt" | head -1 | grep -ao 'done=[0-9]*' | cut -d= -f2)
    echo "  MEASURED engine on $n: freed=$freed already_free=$full resumed_done=${resumed:-0} census_extents=${nextents:-?}"
    if [ "$MODE" = custodian_kill ]; then
        if [ "${resumed:-0}" -ge 1 ] 2>/dev/null; then
            ck "successor resumed from the dead custodian's progress record (P-OBL-PROGRESS-RESUME done>=1)" "yes" "yes"
            ck "successor decided only the unrecorded extents (recorded + freed + already_free == census extents)" "$(( resumed + freed + full ))" "${nextents:-0}"
        else
            ck "successor found entry 0 FULL (the dead custodian's committed free replayed home)" "$(ge1 "$full")" "yes"
            ck "successor freed the remaining extents (freed + already_free == census extents)" "$(( freed + full ))" "${nextents:-0}"
        fi
    else
        ck "engine freed every census extent (EMPTY->freed == extents)" "$freed" "${nextents:-0}"
        ck "no extent read FULL on a first completion" "$full" "0"
    fi
    ck "no SPARSE extent" "$(grep -ac 'P-OBL-ENGINE-SPARSE' "$OUT/dmesg_${n}_completion.txt")" "0"
    ck "completion proof COMMITTED and read back (P-OBL-DONE-WRITE)" "$(ge1 "$(grep -ac 'P-OBL-DONE-WRITE slot='"$vslot" "$OUT/dmesg_${n}_completion.txt")")" "yes"
    ck "OBLIGATIONS_DONE durable (P234-RECOV-OBLIGATIONS-DONE)" "$(ge1 "$(grep -ac 'P234-RECOV-OBLIGATIONS-DONE slot='"$vslot" "$OUT/dmesg_${n}_completion.txt")")" "yes"
    ck "P-OBL-COMPLETE on $n" "$(ge1 "$(grep -ac 'P-OBL-COMPLETE slot='"$vslot" "$OUT/dmesg_${n}_completion.txt")")" "yes"
    wait_for_into t "$n" 90 "$MARK" "P163-RECOVERY-COMPLETE slot=$vslot"; ck "slot $vslot PUBLISHED as recovered only after DONE (P163-RECOVERY-COMPLETE, ${t}s)" "$([ "$t" != timeout ] && echo yes || echo no)" "yes"
    window_count_into wc6 "$n" 20 "$MARK" 'P241-RECOV-TERMINAL' "ZERO P241-RECOV-TERMINAL on  n (nothing quarantined)"
    ck "ZERO P241-RECOV-TERMINAL on $n (nothing quarantined)" "$wc6" "0"
    window_count_into wc7 "$n" 20 "$MARK" 'P-OBLF-AG-TIMEOUT' "ZERO P-OBLF-AG-TIMEOUT on  n (no acquirer outlived the freeze budget)"
    ck "ZERO P-OBLF-AG-TIMEOUT on $n (no acquirer outlived the freeze budget)" "$wc7" "0"
    window_count_into wc8 "$n" 20 "$MARK" "P-OBLF-LIFT slot=$vslot" "freeze lifted on  n (P-OBLF-LIFT after DONE)"
    ck "freeze lifted on $n (P-OBLF-LIFT after DONE)" "$(ge1 "$wc8")" "yes"
    local fwait feagain
    window_count_into fwait "$n" 20 "$MARK" 'P-OBLF-AG-WAIT' "freeze_wait"
    window_count_into feagain "$n" 20 "$MARK" 'P-OBLF-AG-EAGAIN' "freeze_eagain"
    echo "  MEASURED freeze traffic on $n: P-OBLF-AG-WAIT=$fwait P-OBLF-AG-EAGAIN=$feagain"
    window_count_into wc11 "$n" 20 "$MARK" 'Shutting down filesystem' "n not shut down"
    ck "$n not shut down" "$wc11" "0"
    window_count_into wc12 "$n" 20 "$MARK" 'Corruption of in-memory' "n no in-memory corruption line"
    ck "$n no in-memory corruption line" "$wc12" "0"
    window_into "$OUT/rv_rv3_3.txt" "$n" 20 "$MARK"; rv3=$(cat "$OUT/rv_rv3_3.txt" | grep -ac '\bBUG: \|Oops\|WARNING: ' | tr -dc '0-9')
    ck "$n no kernel BUG/Oops/WARNING" "$rv3" "0"
}
free_query() {
    # the platter answer for every extent the engine touched: FREE afterwards
    local n=$1 q="" line
    while read -r line; do
        q="$q --free-query $(echo "$line" | grep -ao 'agno=[0-9]*' | cut -d= -f2):$(echo "$line" | grep -ao 'agbno=[0-9]*' | cut -d= -f2):$(echo "$line" | grep -ao 'len=[0-9]*' | cut -d= -f2)"
    done < <(grep -a 'P-OBL-ENGINE-EXTENT slot='"$vslot" "$OUT/dmesg_${n}_completion.txt" | head -16)
    [ -n "$q" ] || { echo "  MEASURED free-query: no engine extent lines to query"; return; }
    local tq=$(date +%s)
    # s70: the query used to be asked of the host image (MXFS_SCST_IMG), which
    # on the qnap rig is the OTHER rig's filesystem — a well-formed FREE from
    # the wrong device.  It is asked of the resolved LUN on the node that
    # completed the case, through the checker's query-only mode (no exclusion,
    # so a mounted node may answer; the cached pages are dropped first).
    measure "$n" 300 "$OUT/chk_free_query.txt" '^  FREE-QUERY ' "the free query on $n" "/src/mxfs/tools/chk_mxfs --query-only $q $MXFS_DEV 2>&1"
    echo "  INFO chk_mxfs free-query on $n wall=$(( $(date +%s) - tq ))s: $(grep -a 'FREE-QUERY' "$OUT/chk_free_query.txt" | tr '\n' ';' | cut -c1-300)"
    local nq nf
    nq=$(grep -ac 'FREE-QUERY' "$OUT/chk_free_query.txt"); nf=$(grep -ac 'FREE-QUERY.*: FREE ' "$OUT/chk_free_query.txt")
    if [ "$CHURN" = 1 ]; then
        echo "  MEASURED platter: $nf of $nq obligation extents FREE (churn may have re-allocated them legitimately; reported, not asserted)"
    else
        ck "every obligation extent reads FREE on the platter (chk_mxfs --free-query)" "$nf/$nq" "$nq/$nq"
        ck "free-query answered every extent" "$(ge1 "$nq")" "yes"
    fi
}
if [ "$MODE" = rerun_reuse ]; then
    measure "$W" 20 "$OUT/dmesg_${W}_completion.txt" '^DMESG_END$' "the completion kernel log on $W" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -a 'P-OBL-ENGINE-\|P-OBL-PROGRESS-\|P-OBL-DBG-\|P-OBL-DONE-WRITE\|P234-RECOV-OBLIGATIONS-DONE\|P-OBL-COMPLETE\|P163-RECOVERY-COMPLETE slot=$vslot\|obligation completion did not finish' | cut -c1-260; echo DMESG_END"
    sed 's/^/  INFO /' "$OUT/dmesg_${W}_completion.txt" | head -30
    reuse_line=$(grep -a "P-OBL-DBG-REUSE slot=$vslot entry 0 " "$OUT/dmesg_${W}_completion.txt" | head -1)
    reuse_rc=$(echo "$reuse_line" | grep -ao ' rc=-*[0-9]*' | head -1 | cut -d= -f2)
    x_ag=$(echo "$reuse_line" | grep -ao 'agno=[0-9]*' | cut -d= -f2); x_bno=$(echo "$reuse_line" | grep -ao 'agbno=[0-9]*' | cut -d= -f2)
    rerun=$(grep -ac "P-OBL-DBG-RERUN slot=$vslot after entry 0" "$OUT/dmesg_${W}_completion.txt")
    e0=$(grep -ac "P-OBL-ENGINE-EXTENT slot=$vslot entry 0 " "$OUT/dmesg_${W}_completion.txt")
    resume=$(grep -ac "P-OBL-PROGRESS-RESUME slot=$vslot done=1/" "$OUT/dmesg_${W}_completion.txt")
    complete=$(grep -ac "P-OBL-COMPLETE slot=$vslot" "$OUT/dmesg_${W}_completion.txt")
    echo "  MEASURED re-run control on $W (progress=$PROG): reuse_rc=${reuse_rc:-none} reused=${x_ag:-?}/${x_bno:-?} rerun=$rerun entry0_decisions=$e0 resume_done1=$resume complete=$complete"
    if [ "${reuse_rc:-x}" != 0 ] || [ "${rerun:-0}" -lt 1 ]; then
        fails=$((fails+1))
        echo "  RESULT rerun_reuse INCONCLUSIVE: the reuse (rc=${reuse_rc:-none}) or the forced re-run ($rerun) did not happen -- this lap says nothing about the double free"
        echo "=== d_intents_2tcp_open_efi $LABEL: fails=$fails wall=$(el)s out=$OUT -- re-prepare the LUN before any other test ==="
        exit 1
    fi
    ck "the case completed after the forced re-run (P-OBL-COMPLETE)" "$(ge1 "$complete")" "yes"
    if [ "$PROG" = 0 ]; then
        ck "(control) the re-run decided entry 0 again from the free-space btrees" "$e0" "2"
    else
        ck "the re-run resumed from the progress record (P-OBL-PROGRESS-RESUME done=1)" "$(ge1 "$resume")" "yes"
        ck "entry 0 was decided once (the re-run did not decide it again)" "$e0" "1"
    fi
    wait_for_into t "$W" 90 "$MARK" "P163-RECOVERY-COMPLETE slot=$vslot"; echo "  MEASURED slot $vslot published after the completion: ${t}s"
    # THE ORACLE: the platter, cold.  V stays destroyed; W unmounts.
    measure "$W" 60 "$OUT/rv_umount.txt" '^umount_rc=' "the unmount of $W" "timeout 45 umount $MNT; echo umount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
    echo "  MEASURED $W unmount: $(tr '\n' ' ' < "$OUT/rv_umount.txt")"
    ck "$W unmounted for the cold check" "$(grep -ao 'mounted=[0-9]*' "$OUT/rv_umount.txt" | cut -d= -f2)" "0"
    tq=$(date +%s)
    measure "$W" 200 "$OUT/chk_cold.txt" '^chk_rc=' "the cold chk_mxfs -n on $W" "timeout 170 /src/mxfs/tools/chk_mxfs -n $MXFS_DEV > /tmp/chk_cold_$LABEL.txt 2>&1; echo chk_rc=\$?; grep -a 'AGFL aliasing\|ERROR' /tmp/chk_cold_$LABEL.txt | head -24; tail -3 /tmp/chk_cold_$LABEL.txt"
    echo "  INFO cold chk_mxfs -n on $W wall=$(( $(date +%s) - tq ))s:"
    sed 's/^/    /' "$OUT/chk_cold.txt" | head -30
    chk_rc=$(grep -ao '^chk_rc=[0-9]*' "$OUT/chk_cold.txt" | cut -d= -f2)
    x_alias=$(grep -ac "AG ${x_ag:-x} block ${x_bno:-x} is on the AGFL AND free in the BNO btree" "$OUT/chk_cold.txt")
    alias_ok=$(grep -ac 'AGFL aliasing \.* OK' "$OUT/chk_cold.txt")
    if [ "$PROG" = 0 ]; then
        ck "(control) the cold check finds the reused block both on the AGFL and free" "$(ge1 "$x_alias")" "yes"
        ck "(control) chk_mxfs -n reports errors" "$([ "${chk_rc:-0}" != 0 ] && echo yes || echo no)" "yes"
    else
        ck "the cold check finds no AGFL block also free (AGFL aliasing OK)" "$(ge1 "$alias_ok")" "yes"
        ck "the reused block is not also free" "$x_alias" "0"
        ck "chk_mxfs -n is clean (rc=0)" "${chk_rc:-none}" "0"
    fi
    window_into "$OUT/rv_rr_bug.txt" "$W" 20 "$MARK"; rrb=$(grep -ac '\bBUG: \|Oops\|WARNING: ' "$OUT/rv_rr_bug.txt" | tr -dc '0-9')
    ck "$W no kernel BUG/Oops/WARNING" "$rrb" "0"
    echo "=== d_intents_2tcp_open_efi $LABEL: fails=$fails wall=$(el)s out=$OUT -- re-prepare the LUN before any other test ==="
    echo "RESULT: label=$LABEL mode=$MODE progress=$PROG fails=$fails evidence=$OUT"
    [ "$fails" -eq 0 ]
    exit
fi
if [ "$MODE" = refill_take ]; then
    measure "$W" 20 "$OUT/dmesg_${W}_completion.txt" '^DMESG_END$' "the completion kernel log on $W" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -a 'P-OBL-ENGINE-\|P-OBL-PROGRESS-\|P-OBL-DBG-\|P-OBL-FREEZE-PROOF\|P-OBL-DONE-WRITE\|P234-RECOV-OBLIGATIONS-DONE\|P-OBL-COMPLETE\|P163-RECOVERY-COMPLETE slot=$vslot\|obligation completion did not finish' | cut -c1-260; echo DMESG_END"
    sed 's/^/  INFO /' "$OUT/dmesg_${W}_completion.txt" | head -30
    # the switch's state after the case: consumed (0) only if a refill ran
    # while the entry it served was free
    measure "$W" 15 "$OUT/refill_switch.txt" '^SWITCH ' "the refill-take switch on $W after the case" "echo SWITCH take=\$(cat $P/dbg_obl_refill_takes_entry) decide=\$(cat $P/obl_decide_first) pfail=\$(cat $P/dbg_obl_prog_fail_after)"
    pf_line=$(grep -a "P-OBL-DBG-PROG-FAIL slot=$vslot entry 0 " "$OUT/dmesg_${W}_completion.txt" | head -1)
    x_ag=$(echo "$pf_line" | grep -ao 'agno=[0-9]*' | cut -d= -f2); x_bno=$(echo "$pf_line" | grep -ao 'agbno=[0-9]*' | cut -d= -f2)
    starts=$(grep -ac "P-OBL-ENGINE-START slot=$vslot " "$OUT/dmesg_${W}_completion.txt")
    take_line=$(grep -a "P-OBL-DBG-REFILL-TAKE agno=${x_ag:-x} agbno=${x_bno:-x} " "$OUT/dmesg_${W}_completion.txt" | head -1)
    take_rc=$(echo "$take_line" | grep -ao ' rc=-*[0-9]*' | head -1 | cut -d= -f2)
    takes=$(grep -ac "P-OBL-DBG-REFILL-TAKE " "$OUT/dmesg_${W}_completion.txt")
    e0_freed=$(grep -ac "P-OBL-ENGINE-EXTENT slot=$vslot entry 0 agno=${x_ag:-x} agbno=${x_bno:-x} .*EMPTY->freed" "$OUT/dmesg_${W}_completion.txt")
    e0_full=$(grep -ac "P-OBL-ENGINE-EXTENT slot=$vslot entry 0 agno=${x_ag:-x} agbno=${x_bno:-x} .*FULL->already-free" "$OUT/dmesg_${W}_completion.txt")
    complete=$(grep -ac "P-OBL-COMPLETE slot=$vslot" "$OUT/dmesg_${W}_completion.txt")
    sw_take=$(grep -ao 'take=[0-9]*' "$OUT/refill_switch.txt" | cut -d= -f2)
    echo "  MEASURED refill-take control on $W (decide_first=$DECIDE): entry0=${x_ag:-?}/${x_bno:-?} runs=$starts refill_takes=$takes take_rc=${take_rc:-none} entry0_EMPTY_freed=$e0_freed entry0_FULL=$e0_full complete=$complete switch_after=${sw_take:-?}"
    if [ -z "$pf_line" ] || [ "${starts:-0}" -lt 2 ]; then
        fails=$((fails+1))
        echo "  RESULT refill_take INCONCLUSIVE: entry 0's progress record did not fail (${pf_line:+fired}${pf_line:-no P-OBL-DBG-PROG-FAIL}) or the case was not run again (runs=$starts) -- this lap says nothing about the refill"
        echo "=== d_intents_2tcp_open_efi $LABEL: fails=$fails wall=$(el)s out=$OUT -- re-prepare the LUN before any other test ==="
        echo "RESULT: INCONCLUSIVE label=$LABEL mode=$MODE decide=$DECIDE fails=$fails evidence=$OUT"
        exit 1
    fi
    if [ "$DECIDE" = 0 ] && [ "${take_rc:-x}" != 0 ]; then
        fails=$((fails+1))
        echo "  RESULT refill_take INCONCLUSIVE: the control's re-run refill did not take entry 0's free extent (take_rc=${take_rc:-none}) -- the control was not exposed"
        echo "=== d_intents_2tcp_open_efi $LABEL: fails=$fails wall=$(el)s out=$OUT -- re-prepare the LUN before any other test ==="
        echo "RESULT: INCONCLUSIVE label=$LABEL mode=$MODE decide=$DECIDE fails=$fails evidence=$OUT"
        exit 1
    fi
    ck "the case completed after the re-run (P-OBL-COMPLETE)" "$(ge1 "$complete")" "yes"
    if [ "$DECIDE" = 0 ]; then
        ck "(control) the re-run's refill took entry 0's free extent onto the AGFL (P-OBL-DBG-REFILL-TAKE rc=0)" "${take_rc:-none}" "0"
        ck "(control) entry 0 was decided EMPTY and freed in both runs" "$e0_freed" "2"
    else
        ck "the re-run read entry 0 FULL (free) before any refill" "$e0_full" "1"
        ck "entry 0 was freed once (the first run only)" "$e0_freed" "1"
        ck "no engine refill ran while its entry was free (ZERO P-OBL-DBG-REFILL-TAKE)" "$takes" "0"
        ck "the armed take was never consumed (dbg_obl_refill_takes_entry still 1)" "${sw_take:-?}" "1"
    fi
    wait_for_into t "$W" 90 "$MARK" "P163-RECOVERY-COMPLETE slot=$vslot"; echo "  MEASURED slot $vslot published after the completion: ${t}s"
    # THE ORACLE: the platter, cold.  V stays destroyed; W unmounts.
    measure "$W" 60 "$OUT/rv_umount.txt" '^umount_rc=' "the unmount of $W" "timeout 45 umount $MNT; echo umount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
    echo "  MEASURED $W unmount: $(tr '\n' ' ' < "$OUT/rv_umount.txt")"
    ck "$W unmounted for the cold check" "$(grep -ao 'mounted=[0-9]*' "$OUT/rv_umount.txt" | cut -d= -f2)" "0"
    tq=$(date +%s)
    measure "$W" 200 "$OUT/chk_cold.txt" '^chk_rc=' "the cold chk_mxfs -n on $W" "timeout 170 /src/mxfs/tools/chk_mxfs -n $MXFS_DEV > /tmp/chk_cold_$LABEL.txt 2>&1; echo chk_rc=\$?; grep -a 'AGFL aliasing\|ERROR' /tmp/chk_cold_$LABEL.txt | head -24; tail -3 /tmp/chk_cold_$LABEL.txt"
    echo "  INFO cold chk_mxfs -n on $W wall=$(( $(date +%s) - tq ))s:"
    sed 's/^/    /' "$OUT/chk_cold.txt" | head -30
    chk_rc=$(grep -ao '^chk_rc=[0-9]*' "$OUT/chk_cold.txt" | cut -d= -f2)
    x_alias=$(grep -ac "AG ${x_ag:-x} block ${x_bno:-x} is on the AGFL AND free in the BNO btree" "$OUT/chk_cold.txt")
    alias_ok=$(grep -ac 'AGFL aliasing \.* OK' "$OUT/chk_cold.txt")
    if [ "$DECIDE" = 0 ]; then
        ck "(control) the cold check finds entry 0's block both on the AGFL and free" "$(ge1 "$x_alias")" "yes"
        ck "(control) chk_mxfs -n reports errors" "$([ "${chk_rc:-0}" != 0 ] && echo yes || echo no)" "yes"
    else
        ck "the cold check finds no AGFL block also free (AGFL aliasing OK)" "$(ge1 "$alias_ok")" "yes"
        ck "entry 0's block is not on the AGFL and free" "$x_alias" "0"
        ck "chk_mxfs -n is clean (rc=0)" "${chk_rc:-none}" "0"
    fi
    window_into "$OUT/rv_rt_bug.txt" "$W" 20 "$MARK"; rtb=$(grep -ac '\bBUG: \|Oops\|WARNING: ' "$OUT/rv_rt_bug.txt" | tr -dc '0-9')
    ck "$W no kernel BUG/Oops/WARNING" "$rtb" "0"
    echo "=== d_intents_2tcp_open_efi $LABEL: fails=$fails wall=$(el)s out=$OUT -- re-prepare the LUN before any other test ==="
    echo "RESULT: label=$LABEL mode=$MODE decide=$DECIDE fails=$fails evidence=$OUT"
    [ "$fails" -eq 0 ]
    exit
fi
if [ $FIX = 1 ] && [ "$MODE" != custodian_kill ]; then
    if [ -n "$CHURN_PID" ]; then
        rs 15 "$W" "rm -f /tmp/churn_go_$LABEL; sleep 2; cat /tmp/churn_$LABEL.log; echo errlines=\$(wc -l < /tmp/churn_$LABEL.err 2>/dev/null || echo 0); head -3 /tmp/churn_$LABEL.err 2>/dev/null" > "$OUT/churn.txt" 2>/dev/null
        echo "  MEASURED churn on $W: $(tr '\n' ' ' < "$OUT/churn.txt")"
        ck "churn ran (ops>=1)" "$(ge1 "$(grep -ao 'ops=[0-9]*' "$OUT/churn.txt" | cut -d= -f2)")" "yes"
        ck "churn saw ZERO errors through the freeze" "$(grep -ao 'errs=[0-9]*' "$OUT/churn.txt" | cut -d= -f2)" "0"
    fi
    completion_asserts "$W"
    free_query "$W"
elif [ $FIX = 0 ]; then
    window_count_into wc13 "$W" 20 "$MARK" 'Shutting down filesystem' "W not shut down"
    ck "W not shut down" "$wc13" "0"
    window_count_into wc14 "$W" 20 "$MARK" 'Corruption of in-memory' "W no in-memory corruption line"
    ck "W no in-memory corruption line" "$wc14" "0"
fi

# ── 4. the consequence on the survivor: creates inside and outside the mask ──
if [ "$MODE" != custodian_kill ]; then
    measure "$W" 60 "$OUT/rv_probe_4.txt" '^listed_dir=' "probe on $W" "t=\$(date +%s%N); e=\$(timeout 20 mkdir $DIR/w_in_mask_$LABEL 2>&1); echo in_rc=\$? in_ms=\$(( (\$(date +%s%N)-t)/1000000 )) in_err=[\$e]; t=\$(date +%s%N); e=\$(timeout 20 mkdir $MNT/w_out_mask_$LABEL 2>&1); echo out_rc=\$? out_ms=\$(( (\$(date +%s%N)-t)/1000000 )) out_err=[\$e]; echo listed_dir=\$(ls $DIR 2>&1 | head -3 | tr '\n' ' ')"; probe=$(cat "$OUT/rv_probe_4.txt" | tr '\n' ' ')
    echo "  MEASURED survivor after the verdict (ag_mask=${agmask:-?}, V's dir ino $DINO): $probe"
    rs 20 "$W" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -a 'P240-QUAR' | tail -4 | cut -c1-230" | sed 's/^/  INFO /'
    if [ $FIX = 1 ]; then
        ck "survivor's create INSIDE the former mask succeeds" "$(echo "$probe" | grep -ao 'in_rc=[0-9]*' | cut -d= -f2)" "0"
        ck "survivor's create outside the mask succeeds" "$(echo "$probe" | grep -ao 'out_rc=[0-9]*' | cut -d= -f2)" "0"
        window_count_into wc15 "$W" 20 "$MARK" 'P240-QUAR' "ZERO P240-QUAR lines on W"
        ck "ZERO P240-QUAR lines on W" "$wc15" "0"
    else
        echo "  MEASURED open obligations: $(echo "$und" | grep -ao '[0-9]* intent obligation(s)' | head -1); $(echo "$split" | grep -ao 'recover=[0-9]* recover_mask=0x[0-9a-f]* quarantine=[0-9]*')"
    fi
fi

# ── 5. the victim returns (and, after a custodian kill, the custodian too) ──
KO_MD5=$(md5sum mxfs.ko | cut -c1-32)
rejoin() {
    local n=$1 i=0 vm
    $VIRSH start "$n" >/dev/null 2>&1; echo "  INFO virsh start $n rc=$? (+$(el)s)"
    while [ $i -lt 120 ]; do rs 8 "$n" "echo up" 2>/dev/null | grep -q up && break; sleep 5; i=$((i+5)); done
    echo "  INFO $n ssh back after ${i}s"
    [ $i -lt 120 ] || { echo "  MEASURED $n remount: did not come back within 120 s"; return 1; }
    # A freshly booted node has no module: the join is exactly what the fleet
    # prep does per node (NFS-mount the tree, copy and insmod its mxfs.ko
    # with the transport's force_transport, mount).  prep_node.sh does not format.
    measure "$n" 200 "$OUT/rv_vm_$n.txt" '^prep_rc=' "the remount of $n" "mountpoint -q /src || { mkdir -p /src; mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }; echo '$MARK' > /dev/kmsg 2>/dev/null; t=\$(date +%s%N); MXFS_DEV='$MXFS_DEV' MXFS_KO_MD5='$KO_MD5' MXFS_EXTRA_MODARGS='$REJOIN_MODARGS' timeout 180 bash /src/mxfs/tests/setup/prep_node.sh $TRANSPORT > /tmp/prep_node_$LABEL.log 2>&1; rc=\$?; echo prep_rc=\$rc prep_ms=\$(( (\$(date +%s%N)-t)/1000000 )) mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts); tail -3 /tmp/prep_node_$LABEL.log | tr '\n' ' '"; vm=$(tr '\n' ' ' < "$OUT/rv_vm_$n.txt")
    echo "  MEASURED $n remount (prep_node.sh $TRANSPORT): $vm"
    if [ "$MODE" = custodian_kill ] && [[ "$vm" != *"mounted=1"* ]] &&
       [ "$(rs 20 "$n" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -ac 'P-PR-DEADGATE-LIVE'")" -ge 1 ] 2>/dev/null; then
        # the live member still holds the sole-survivor gate (the case has
        # not published yet): the designed refusal at admission.  One
        # bounded retry; the refusal itself stays on the record above.
        echo "  MEASURED $n was refused under a LIVE gate holder (P-PR-DEADGATE-LIVE); retrying the prep once after 20 s (+$(el)s)"
        sleep 20
        measure "$n" 200 "$OUT/rv_vm_5.txt" '^prep_rc=' "vm on $n" "echo '$MARK' > /dev/kmsg 2>/dev/null; t=\$(date +%s%N); MXFS_DEV='$MXFS_DEV' MXFS_KO_MD5='$KO_MD5' MXFS_EXTRA_MODARGS='$REJOIN_MODARGS' timeout 180 bash /src/mxfs/tests/setup/prep_node.sh $TRANSPORT > /tmp/prep_node_${LABEL}_retry.log 2>&1; rc=\$?; echo prep_rc=\$rc prep_ms=\$(( (\$(date +%s%N)-t)/1000000 )) mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts); tail -3 /tmp/prep_node_${LABEL}_retry.log | tr '\n' ' '"; vm=$(cat "$OUT/rv_vm_5.txt" | tr '\n' ' ')
        echo "  MEASURED $n remount retry (prep_node.sh $TRANSPORT): $vm"
    fi
    rs 30 "$n" "dmesg | sed -n \"/$MARK/,\\\$p\"" > "$OUT/dmesg_${n}_remount.txt" 2>/dev/null
    grep -a 'REFUSED\|QUARANT\|P234\|P238\|P241\|P163\|refus\|Ending clean mount\|barrier\|P-OBL\|P-OBLF' "$OUT/dmesg_${n}_remount.txt" | tail -10 | cut -c1-230 | sed "s/^/  INFO $n: /"
    LAST_VM=$vm
    if [ $FIX = 1 ] && [ "${REJOIN_STALL:-0}" != 1 ]; then
        ck "$n remounted (prep_rc=0)" "$(echo "$vm" | grep -ao 'prep_rc=[0-9]*' | cut -d= -f2)" "0"
        ck "$n mounted" "$(echo "$vm" | grep -ao 'mounted=[0-9]*' | cut -d= -f2)" "1"
    fi
    return 0
}
# the KINTENT control's returning owner is expected to wedge in its own log
# recovery: its mount is graded by the stall, not by prep_rc
REJOIN_STALL=0; [ "$KINTENT/$KEXPECT" = 1/stall ] && REJOIN_STALL=1
rejoin "$V"
REJOIN_STALL=0
if [ "$KINTENT" = 1 ]; then
    # the returning owner mounted W's slice as its own log K; K carries W's
    # undischarged punch EFI in the AG the handed case froze
    vm_mounted=$(echo "$LAST_VM" | grep -ao 'mounted=[0-9]*' | cut -d= -f2)
    if [ "$KEXPECT" = stall ] && [ "$KEXPOSED" = 1 ]; then
        # the freeze budget (120 s) runs from the mount task's first wait;
        # the prep gave up at 180 s, the wait began ~130 s in (the bootstrap's
        # dead windows), so up to ~110 s more before the timeout can print
        wait_for_into t "$V" 150 "$MARK" "P-OBLF-AG-TIMEOUT agno=[0-9]* comm=mount "
        echo "  MEASURED KINTENT control: P-OBLF-AG-TIMEOUT from the mount task after a further ${t}s"
    fi
    window_into "$OUT/win_kintent_v.txt" "$V" 30 "$MARK"
    count_file_into kwait "$OUT/win_kintent_v.txt" 'P-OBLF-AG-WAIT agno=[0-9]* comm=mount '
    count_file_into ktmo "$OUT/win_kintent_v.txt" 'P-OBLF-AG-TIMEOUT agno=[0-9]* comm=mount '
    count_file_into ksettle "$OUT/win_kintent_v.txt" "P-OBL-SETTLE slot=$vslot "
    count_file_into ksettled "$OUT/win_kintent_v.txt" "P-OBLF-SETTLED slot=$vslot "
    count_file_into knot "$OUT/win_kintent_v.txt" 'P-OBL-SETTLE-KEPT\|P-OBL-SETTLE-DEFER\|P-OBL-SETTLE-SPARSE\|P-OBL-SETTLE-WRITE-FAIL\|P-OBL-SETTLE-NOFREEZE'
    count_file_into klmf "$OUT/win_kintent_v.txt" 'log mount finish failed\|P-EFI-AGWAIT'
    count_file_into kmarkoff "$OUT/win_kintent_v.txt" "P-OBL-SETTLE-NOFREEZE slot=$vslot .*mark_uninstalled=0"
    # the test hold after the settle (dbg_settle_hold_ms): the freeze union
    # the mount carried into its own log recovery, against the case's AGs
    KHOLD=0; case " $REJOIN_MODARGS " in *" dbg_settle_hold_ms="[1-9]*) KHOLD=1 ;; esac
    count_file_into khold "$OUT/win_kintent_v.txt" 'P-DBG-SETTLE-HOLD open='
    khunion=$(grep -a 'P-DBG-SETTLE-HOLD-END' "$OUT/win_kintent_v.txt" | tail -1 | grep -ao 'freeze_union=0x[0-9a-f]*' | head -1 | cut -d= -f2)
    kcover=none
    if [ -n "$khunion" ] && [ -n "$agmask" ]; then
        kcover=$(( (khunion & agmask) != 0 ? 1 : 0 ))
    fi
    ksettled_inst=$(grep -a "P-OBLF-SETTLED slot=$vslot " "$OUT/win_kintent_v.txt" | grep -ao 'installed=[01]' | head -1 | cut -d= -f2)
    grep -a 'P-OBL-SETTLE\|P-OBLF-\|P-DBG-SETTLE-HOLD\|P-EFI-AGWAIT\|log mount finish\|P-BOOT-FINISH\|P-BOOT-ADOPT' "$OUT/win_kintent_v.txt" | cut -c1-230 | head -16 | sed "s/^/  INFO $V: /"
    echo "  MEASURED KINTENT on the returning owner $V: exposed=$KEXPOSED mounted=${vm_mounted:-?} mount_task_waits=$kwait mount_task_timeouts=$ktmo settle=$ksettle settled=$ksettled settled_installed=${ksettled_inst:-none} not_settled=$knot mark_off=$kmarkoff efi_agwait_or_lmf=$klmf hold_armed=$KHOLD hold=$khold hold_end_union=${khunion:-none} case_mask=${agmask:-none} union_covers_case=$kcover"
    if [ "$KEXPOSED" != 1 ]; then
        echo "  NOTE KINTENT: W's held extent is outside the case's AGs; this lap says nothing about the settle"
        if [ "$KEXPECT" = stall ]; then
            # the control's bound covers the stall, not the rest of the lap
            echo "=== d_intents_2tcp_open_efi $LABEL: fails=$fails wall=$(el)s out=$OUT -- KINTENT control INCONCLUSIVE (unexposed); re-prep before any other test ==="
            echo "RESULT: INCONCLUSIVE label=$LABEL mode=$MODE kintent=1 kexpect=stall exposed=0 fails=$fails evidence=$OUT"
            exit 3
        fi
    elif [ "$KEXPECT" = stall ]; then
        if [ "$KHOLD" = 1 ]; then
            ck "(control) the test hold ran after the settle, before the owner's own log recovery (P-DBG-SETTLE-HOLD)" "$(ge1 "$khold")" "yes"
            ck "(control) the case's AGs were frozen when the mount went on to its own log recovery (P-DBG-SETTLE-HOLD-END freeze_union & case ag_mask)" "$kcover" "1"
        fi
        case " $REJOIN_MODARGS " in
            *" obl_settle_uninstalled=0 "*)
                ck "(control) the settle walked the case (P-OBL-SETTLE)" "$(ge1 "$ksettle")" "yes"
                ck "(control) the settle marked nothing with no freeze installed (P-OBL-SETTLE-NOFREEZE mark_uninstalled=0)" "$(ge1 "$kmarkoff")" "yes" ;;
        esac
        ck "(control) the returning owner's mount task parked on the handed case's freeze (P-OBLF-AG-WAIT comm=mount)" "$(ge1 "$kwait")" "yes"
        ck "(control) the mount did not finish inside the prep's 180 s" "${vm_mounted:-}" "0"
        ck "(control) the freeze budget expired on the mount task (P-OBLF-AG-TIMEOUT comm=mount)" "$(ge1 "$ktmo")" "yes"
        ck "(control) nothing was settled (P-OBLF-SETTLED)" "$ksettled" "0"
        $VIRSH destroy "$V" >/dev/null 2>&1; echo "  INFO virsh destroy $V (its mount is wedged in the freeze by this control) rc=$? (+$(el)s)"
        echo "=== d_intents_2tcp_open_efi $LABEL: fails=$fails wall=$(el)s out=$OUT -- KINTENT control ends here; both domains are off: re-prep before any other test ==="
        echo "RESULT: label=$LABEL mode=$MODE kintent=1 kexpect=stall exposed=$KEXPOSED fails=$fails evidence=$OUT"
        [ "$fails" -eq 0 ]
        exit
    else
        ck "the returning owner settled the handed case before its own log recovery (P-OBL-SETTLE)" "$(ge1 "$ksettle")" "yes"
        ck "the settle lifted this node's freeze for the case (P-OBLF-SETTLED)" "$(ge1 "$ksettled")" "yes"
        ck "no settle refusal (P-OBL-SETTLE-KEPT/-DEFER/-SPARSE/-WRITE-FAIL/-NOFREEZE)" "$knot" "0"
        if [ "$KHOLD" = 1 ]; then
            ck "the test hold ran after the settle, before the owner's own log recovery (P-DBG-SETTLE-HOLD)" "$(ge1 "$khold")" "yes"
            ck "the case's AGs were free when the mount went on to its own log recovery (P-DBG-SETTLE-HOLD-END freeze_union & case ag_mask)" "$kcover" "0"
        fi
        ck "the mount task never parked on the freeze (ZERO P-OBLF-AG-WAIT comm=mount)" "$kwait" "0"
        ck "no EFI requeue and no failed log mount finish on the returning owner" "$klmf" "0"
    fi
fi
if [ "$MODE" = terminal_rejoin ]; then
    window_count_into gate "$W" 20 "$MARK" 'P-PR-GATE-ISSUE\|P-PR-GATE-ALREADY' "gate"; window_count_into depc "$W" 20 "$MARK" "P-PR-GATE-DEP-CLEAR slot=$vslot why=refused-terminal" "depc"
    window_count_into rest "$W" 20 "$MARK" 'P-PR-GATE-RESTORE site=refused-terminal' "rest"; window_count_into restany "$W" 20 "$MARK" 'P-PR-GATE-RESTORE site=' "restany"
    window_count_into owed "$W" 20 "$MARK" 'P-PR-GATE-RESTORE-OWED' "owed"; window_count_into heldl "$W" 20 "$MARK" 'P-PR-GATE-RESTORE-HELD' "heldl"; window_count_into pend "$W" 20 "$MARK" 'P-PR-GATE-RESTORE-PENDING' "pend"
    rs 20 "$W" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -a 'P-PR-GATE\|P241-RECOV-TERMINAL slot=$vslot\|P303-FENCECAP-WRONGTYPE' | cut -c1-230" | sed "s/^/  INFO $W: /"
    vrc=$(echo "$LAST_VM" | grep -ao 'prep_rc=[0-9]*' | cut -d= -f2); vmnt=$(echo "$LAST_VM" | grep -ao 'mounted=[0-9]*' | cut -d= -f2)
    vref=$(grep -ac 'P-PRKEY-PUBLISHED.*rc=-52' "$OUT/dmesg_${V}_remount.txt"); vimp=$(grep -ac 'P241-RECOV-TERMINAL-IMPORT\|P241-RECOV-TERMINAL-SCAN' "$OUT/dmesg_${V}_remount.txt")
    echo "  RESULT terminal_rejoin GATE_INSTALLED=$gate DEP_CLEAR_TERMINAL=$depc RESTORE_TERMINAL=$rest RESTORE_ANY=$restany OWED=$owed HELD=$heldl PENDING=$pend V_prep_rc=${vrc:-none} V_mounted=${vmnt:-none} V_PUBLISH_REFUSED=$vref V_IMPORTED_VERDICT=$vimp"
    if [ "${gate:-0}" -ge 1 ]; then
        reached=1
        ck "W published the terminal verdict and released its gate dependant (DEP-CLEAR why=refused-terminal)" "$(ge1 "$depc")" "yes"
        if [ "$EXPECT" = refuse ]; then
            ck "(control) nothing drove the restore after the verdict (RESTORE=0)" "${restany:-na}" "0"
            ck "(control) the returned victim was refused at its PR-ledger publish (rc=-52)" "$(ge1 "$vref")" "yes"
            ck "(control) the returned victim did not mount" "${vmnt:-none}" "0"
        else
            ck "the terminal publication drove the restore (P-PR-GATE-RESTORE site=refused-terminal)" "$(ge1 "$rest")" "yes"
            ck "the returned victim was not refused at its PR-ledger publish" "${vref:-na}" "0"
            ck "the returned victim remounted (prep_rc=0)" "${vrc:-none}" "0"
            ck "the returned victim is mounted" "${vmnt:-none}" "1"
            ck "the returned victim imported the terminal verdict (P241-RECOV-TERMINAL-IMPORT)" "$(ge1 "$vimp")" "yes"
            measure "$V" 60 "$OUT/rv_vc_6.txt" '^[0-9]+$' "vc on $V" "t=\$(date +%s%N); e=\$(timeout 20 mkdir $DIR/v_back_$LABEL 2>&1); echo in_rc=\$? in_ms=\$(( (\$(date +%s%N)-t)/1000000 )) in_err=[\$e]; t=\$(date +%s%N); e=\$(timeout 20 mkdir $MNT/v_out_$LABEL 2>&1); echo out_rc=\$? out_ms=\$(( (\$(date +%s%N)-t)/1000000 )) out_err=[\$e]; dmesg | sed -n \"/$MARK/,\\\$p\" | grep -ac 'P240-QUAR-NSOP-REFUSE\|P240-QUAR-REFUSE' || [ \$? = 1 ]"; vc=$(cat "$OUT/rv_vc_6.txt" | tr '\n' ' ')
            echo "  MEASURED returned victim: $vc"
            ck "the quarantine is still in force on the returned victim (create in its former directory refused, rc!=0)" "$([ "$(echo "$vc" | grep -ao 'in_rc=[0-9]*' | cut -d= -f2)" != 0 ] && echo yes || echo no)" "yes"
            ck "the returned victim logged the quarantine refusal (P240-QUAR-*-REFUSE >= 1)" "$(ge1 "$(echo "$vc" | awk '{print $NF}')")" "yes"
            ck "the returned victim creates outside the quarantined domain" "$(echo "$vc" | grep -ao 'out_rc=[0-9]*' | cut -d= -f2)" "0"
            window_into "$OUT/rv_rv7_7.txt" "$V" 20 "$MARK"; rv7=$(cat "$OUT/rv_rv7_7.txt" | grep -ac '\bBUG: \|Oops\|WARNING: ' | tr -dc '0-9')
            ck "V no kernel BUG/Oops/WARNING" "$rv7" "0"
        fi
        value_now_into rv8 "$W" 15 "$OUT/rv_rv8_8.txt" '^[0-9]+$' "rv8 on $W" "grep -c ' $MNT mxfs ' /proc/mounts || [ \$? = 1 ]"
        ck "W still mounted" "$rv8" "1"
        window_count_into wc23 "$W" 20 "$MARK" 'Shutting down filesystem' "W not shut down after the victim s return"
        ck "W not shut down after the victim's return" "$wc23" "0"
    else
        reached=0
        echo "  NOTE the gate was never installed on $W (V's key was still registered when W fenced it, or W was not the sole survivor): this lap says nothing about the gate restore"
    fi
fi
if [ "$MODE" = custodian_kill ]; then
    rejoin "$W"
    # whichever node took the case over completes it; both are up now
    for n in $V $W; do
        if [ "$(waitfor "$n" "P-OBL-COMPLETE slot=$vslot" 6)" != timeout ]; then CNODE=$n; break; fi
    done
    if [ "$CNODE" = "$W" ] && [ "$(cnt "$W" "P-OBL-COMPLETE slot=$vslot")" = 0 ]; then
        wait_for_into t "$V" 180 "$MARK" "P-OBL-COMPLETE slot=$vslot"; [ "$t" != timeout ] && CNODE=$V
        [ "$t" = timeout ] && { wait_for_into t "$W" 60 "$MARK" "P-OBL-COMPLETE slot=$vslot"; [ "$t" != timeout ] && CNODE=$W; }
    fi
    echo "  INFO the takeover completion ran on $CNODE (+$(el)s)"
    window_count_into wc24 "$CNODE" 20 "$MARK" "P-OBL-COMPLETE slot=$vslot" "the case was completed after the custodian s death (P-OBL-COMPLETE on"
    ck "the case was completed after the custodian's death (P-OBL-COMPLETE on a successor)" "$(ge1 "$wc24")" "yes"
    completion_asserts "$CNODE"
    free_query "$CNODE"
    if [ "$KINTENT" = 1 ]; then
        window_count_into kuns "$CNODE" 20 "$MARK" "P-OBLF-UNSETTLE slot=$vslot " "kintent unsettle"
        echo "  MEASURED KINTENT: the worker on $CNODE took the settled case up (P-OBLF-UNSETTLE)=$kuns"
    fi
    for n in $V $W; do
        value_now_into rv9 "$n" 15 "$OUT/rv_rv9_9.txt" '^[0-9]+$' "rv9 on $n" "grep -c ' $MNT mxfs ' /proc/mounts || [ \$? = 1 ]"
        ck "$n mounted at the end" "$rv9" "1"
    done
fi
if [ $FIX = 1 ]; then
    measure "$V" 40 "$OUT/rv_vc_10.txt" '^listed=' "vc on $V" "t=\$(date +%s%N); e=\$(timeout 20 mkdir $DIR/v_back_$LABEL 2>&1); echo v_rc=\$? v_ms=\$(( (\$(date +%s%N)-t)/1000000 )) v_err=[\$e]; echo listed=\$(ls $DIR 2>&1 | wc -l)"; vc=$(cat "$OUT/rv_vc_10.txt" | tr '\n' ' ')
    echo "  MEASURED returned victim creates in its former directory: $vc"
    ck "returned victim creates in its former directory" "$(echo "$vc" | grep -ao 'v_rc=[0-9]*' | cut -d= -f2)" "0"
    window_into "$OUT/rv_rv11_11.txt" "$V" 20 "$MARK"; rv11=$(cat "$OUT/rv_rv11_11.txt" | grep -ac '\bBUG: \|Oops\|WARNING: ' | tr -dc '0-9')
    ck "V no kernel BUG/Oops/WARNING" "$rv11" "0"
fi
if [ "$MODE" = custodian_kill ] && [ "$COLDCHK" = 1 ]; then
    # the platter, cold: both nodes unmount, then chk_mxfs -n on W
    for n in $V $W; do
        measure "$n" 60 "$OUT/rv_umount_$n.txt" '^umount_rc=' "the unmount of $n" "timeout 45 umount $MNT; echo umount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
        echo "  MEASURED $n unmount: $(tr '\n' ' ' < "$OUT/rv_umount_$n.txt")"
        ck "$n unmounted for the cold check" "$(grep -ao 'mounted=[0-9]*' "$OUT/rv_umount_$n.txt" | cut -d= -f2)" "0"
    done
    tq=$(date +%s)
    measure "$W" 200 "$OUT/chk_cold.txt" '^chk_rc=' "the cold chk_mxfs -n on $W" "timeout 170 /src/mxfs/tools/chk_mxfs -n $MXFS_DEV > /tmp/chk_cold_$LABEL.txt 2>&1; echo chk_rc=\$?; grep -a 'ERROR\|AGFL aliasing' /tmp/chk_cold_$LABEL.txt | head -24; tail -3 /tmp/chk_cold_$LABEL.txt"
    echo "  INFO cold chk_mxfs -n on $W wall=$(( $(date +%s) - tq ))s:"
    sed 's/^/    /' "$OUT/chk_cold.txt" | head -30
    ck "cold chk_mxfs -n is clean (rc=0)" "$(grep -ao '^chk_rc=[0-9]*' "$OUT/chk_cold.txt" | cut -d= -f2)" "0"
fi

echo "=== d_intents_2tcp_open_efi $LABEL: fails=$fails wall=$(el)s out=$OUT$([ $FIX = 0 ] && echo ' — the LUN carries a quarantined slice: re-prep before any other test') ==="
echo "RESULT: label=$LABEL mode=$MODE kintent=$KINTENT kexpect=$KEXPECT exposed=$KEXPOSED fails=$fails evidence=$OUT"
[ "$fails" -eq 0 ]
