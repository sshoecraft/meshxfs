#!/bin/bash
# fenced_ledger_rig_lap.sh — does a node whose authority over the LUN has closed
# keep writing ledger pages its peers still ask it for, on a real target?
#
# WHY THIS EXISTS.  D-SELF-FENCED-NODE-LEDGER-PUBLISHER-RETRIES-FOREVER-ON-RESERVATION-CONFLICT:
# test21 on 8/net/mesh/mpath, its filesystem shut down and its PR key gone, kept
# its mount and its peers kept routing to it; each request on a page it held
# activated the page, the target refused the write (P-TAUTH-PUBLISH-FAIL rc=-52,
# one 'Reservation conflict' on the host each), and the page's FREEZE_REQ /
# FROZEN hand-offs activated it again: 31,510 refused publishes in five minutes,
# until the node was powered off.  The fix parks a page request and answers no
# hand-off on a node whose authority is closed (dl_auth_closed_park, dlm/dlm.c
# dlm_page_ensure_mine and the hand-off handler).  Its in-process harness
# (tests/tauth/fenced_node_ledger_test.sh) has a store that never refuses a
# write, so it never met the refused-write loop; this lap runs the module on the
# rig against the target.
#
# SHAPE (V = first node, P = last node of MXFS_NODE_LIST):
#   1. prep the pair; both run tests/mpath/pathload.py in the mount for WARM_S,
#      so V holds ledger pages P's operations need.
#   2. V's dl_auth_closed_park is set to PARK at run time (1, the fix; 0, as
#      before: the control) and P-TAUTH-PAGE-AUTH-CLOSED's debug line is
#      enabled on V.
#   3. the injection closes V's authority while P still names it:
#        preempt  P removes V's key out of band (plain PREEMPT, as a false-death
#                 fence does; tests/fence_live_node.sh's preempt mode)
#        hbpause  V's heartbeat pauses HB_PAUSE_MS (dl_inject_hb_pause_ms) while
#                 its data path runs: P expires it and fences it with its own
#                 PREEMPT AND ABORT, and V finds its key gone
#        shutdown V's filesystem is shut down under its load (XFS_IOC_GOINGDOWN,
#                 NOLOGFLUSH), so V declares a voluntary death (P-WITHDRAW, its
#                 heartbeat stopped, P163-WITHDRAW-STAMP) and a peer fences it on
#                 the stamp: the incident's order.  test21 shut down first (a
#                 metadata read failed in a transaction, 19:56:11), its key was
#                 gone 3 s later, and its 31,510 refused publishes began 5 s after
#                 that (/mxfs/evidence/flood_test21_20261022T200054Z/
#                 test21_kernlog_boot.gz, decompressed lines 819048-819197); the
#                 preempt and pause arms withdraw V through P277 or the lease
#                 instead, and reached nothing at 2 or 8 nodes
#   4. P's load runs on OBS_S, then both loads stop.
#   EXPOSED  V logged P290-AUTH-CLOSED and, after it, a peer's page request or
#            hand-off reached V's ledger (P-TAUTH-PUBLISH-FAIL,
#            P-TAUTH-FROZEN-NOT-CONSUMED, P-TAUTH-PAGE-AUTH-CLOSED or
#            P-TAUTH-HANDOFF-AUTH-CLOSED).
#   PASS     V refused no ledger publish later than GRACE_S after its closure
#            (no P-TAUTH-PUBLISH-FAIL), the target logged no 'Reservation
#            conflict' from V's initiator from TP + LATE_S to the window's end,
#            P's load had no operation over the 30 s stall limit
#            (data/release_policy.json), and neither node logged BUG or Oops.
#
# GRADE=reason grades why V shut down instead
# (D-FENCED-NODE-INODE-LOCK-EIO-SHUTS-DOWN-AS-IN-CORE-CORRUPTION): the target's
# refusal of V's ledger writes came up to the inode lock as -EIO and V shut down
# as in-core corruption.  FENCED_ERRNO, when set, is written to V's
# dl_failstop_fenced_errno with the park switch (1, the fix: the refused grants
# answer -ESHUTDOWN; 0, as before: the control); unset, the module's default.
#   EXPOSED  V shut down (a 'Corruption of in-memory data' line, or 'Fenced by
#            the cluster' / P131-SELF-FENCE) after its ledger fail-stopped on a
#            refused write (P-TAUTH-FAILSTOP).
#   PASS     no 'Corruption of in-memory data' line on V, and no BUG or Oops.
#   VACUOUS  V's ledger never fail-stopped, so no refused grant reached a lock.
#
# GRADE=survivors grades what the survivors' operations do once V's recovery
# is declared RECOVERY_BLOCKED
# (D-8NETMESH-RECOVERY-BLOCKED-LEAVES-QUEUED-SURVIVOR-ACQUIRES-PARKED-FOREVER).
# At 3 nodes or more an out-of-band preempt leaves the prover unable to prove
# exclusion (the key absent, no ledger entry naming a successor, the prover not
# the sole member), and after its bounded series the recovery is BLOCKED; a wait
# queued at a master behind an older conflicting waiter that was then removed
# was kept on every re-send and never granted.  RESEND_REDECIDE and
# RBLK_DENY_RESEND, when set, are written to every node's dl_resend_redecide and
# dl_rblk_deny_resend before the injection (1, the fix; 0, as before: the
# control of each part); unset, the module's defaults.  DIALLOC_RBLK_EIO is
# written to every node's dialloc_rblk_eio the same way: a create whose
# remaining free-inode candidates are all mastered by the blocked node fails
# EIO (1) instead of re-sweeping the allocator for as long as the block stands
# (0, as before: its load never stopped, rb135s1b).
#   EXPOSED  the verdict reached P (P238-FENCE-BLOCKED or -IMPORTED in its
#            followed log) within VERDICT_S of the injection.
#   PASS     every survivor's load stopped and reported within the stop window,
#            and no survivor operation that started after the verdict reached P
#            took over the 30 s stall limit, with an error or without; no BUG or
#            Oops.  (The stall from the death to the verdict, the fence's
#            bounded series, is printed, not graded here.)
#   VACUOUS  no verdict within VERDICT_S.
#
# PROVER_DEATH=1 (GRADE=survivors, 4 nodes or more) makes the second death the
# prover's (D-FENCE-TAKEOVER-LIFTS-BLOCKED-VERDICT-NEW-PROVER-NEVER-REDECLARES):
# when the survivor that declared the verdict died, the survivor that took its
# attempt over cleared the verdict on the descriptor, every other survivor
# lifted its imported block, and the new prover re-drove at the blocked pace
# and never declared it again (r9cf1, 8/net/mesh/direct: operations 78-372 s).
# Once the verdict reaches P the lap finds the node that declared it (its own
# 'P238-FENCE-BLOCKED slot=' line, not an import) and shuts that node's
# filesystem down.  PROVER_DEATH_VIA=godown (the default): every survivor ran
# tests/lib/godown_holder.py from before the injection, holding the mount open,
# and the prover's holder issues XFS_IOC_GOINGDOWN when triggered, needing none
# of the grants the verdict refuses.  PROVER_DEATH_VIA=create arms the prover's
# dbg_dialloc_shutdown instead, so its load's next create shuts it down (a dirty
# dialloc cancel, as r9cf1's second death was); that fires only if a create on
# the prover gets through its allocation, and in tkf1 none did (every operation
# refused at the entry gate for an inode the dead node mastered).  4 nodes leave two
# survivors after it, so the new prover is not the sole survivor and V's
# exclusion stays unprovable.  TKO_KEEP, when set, is written to every node's
# dl_tko_keep_blocked before the injection (1, the fix: the takeover keeps the
# verdict and the new prover adopts it; 0, as before: the control).  OBS_S
# defaults to 90: the prover's death to the others' unblock measured about
# 10-15 s in r9cf1, then the 30 s limit, doubled.
#   EXPOSED  the prover's filesystem shut down after the arm and a remaining
#            survivor took over an attempt whose dead term had declared the
#            verdict (P236-FENCE-ATTEMPT-TAKEOVER ... dead_term_blocked=1).
#   PASS     the survivors' grade above, over the survivors that remain (every
#            node but V and the prover).  The takeover's blocked_kept, the new
#            prover's P238-FENCE-BLOCKED-ADOPTED and each remaining survivor's
#            P238-FENCE-UNBLOCKED-IMPORTED after the takeover are printed.
#   VACUOUS  no verdict, no node declared it, the prover did not shut down, or
#            no remaining survivor took its attempt over within the window.
#
# SURV_DEATHS=N (GRADE=survivors, N+3 nodes or more) shuts N survivors down at
# the same instant once the verdict reaches P
# (D-PR-TOPOLOGY-CHECK-COUNTS-DEAD-MEMBERS-AS-LIVE-SO-A-LATER-DEATH-IS-NEVER-FENCED):
# never P and never the node that declared the verdict, each through the
# shutdown holder every survivor opened before the injection
# (XFS_IOC_GOINGDOWN, needing none of the grants the verdict refuses).  V's key
# is absent and V stays in the lease while its recovery is BLOCKED, so the fence
# of a victim that reads the keys after another victim's key was preempted meets
# two absent keys of lease-ACTIVE members: the plain topology count
# (fence_topo_excl_dead=0) refuses it ('has N key(s) for M live member(s)') and
# the exclusion (the default) leaves both out and fences.  Second deaths from
# dirty creates (alloc_rblk_skip_ag=0) came 1 s apart in hof1 and never
# overlapped in the six lapq_prt1 laps, so no exclusion there met two
# declared-dead members.  Printed per victim, not graded: its node id, its
# fence certified or not, its ADVISORY_TOPOLOGY attempts, P-PR-TOPO-EXCL lines
# with declared_dead >= 2, and its recovery declared BLOCKED or not.  OBS_S
# defaults to 90, as for PROVER_DEATH.
#   EXPOSED  as above, and every victim shut down.
#   PASS     the survivors' grade above, over the survivors that remain (every
#            node but V and the victims).
#   VACUOUS  no verdict, or a victim did not shut down.
#
# GRADE=certify grades whether the survivors prove V's exclusion at all after an
# out-of-band removal of its key (INJECT=preempt: a plain PREEMPT, no MXFS fence
# behind it) at 3 nodes or more
# (D-OUT-OF-BAND-KEY-REMOVAL-AT-3-PLUS-NODES-FENCE-SERIES-STALLS-SURVIVORS-126S):
# the prover found the key absent with no successor named and no sole-survivor
# gate, re-drove 22 times over 126 s into RECOVERY_BLOCKED, and survivor
# operations stalled the whole time.  The fix (module parameter pr_surrender,
# dlm/v5_mount.c v5_pr_surrender_tick): V, once nothing of it can write,
# registers its key again, so the prover's re-drive finds it and certifies with
# PREEMPT AND ABORT.  SURRENDER, when set, is written to V's pr_surrender before
# the injection (1, the fix; 0, as before: the control); unset, the module's
# default.  OBS_S must cover the death window, the fence and its re-drives.
#   EXPOSED  V found its own key gone (P277) and a survivor fenced V
#            (P236-FENCEKIND): the out-of-band removal reached a fence.  Whether
#            that fence met the key absent (P-PR-FENCE-ABSENT) is printed, not
#            graded: the fix registers the key again before the fence reads it,
#            so the fence meets it present, and an exposure that required the
#            absent read graded every lap of the fix VACUOUS (attempt 21, c21e1
#            and c21q1).
#   PASS     a survivor certified V's fence (P236-FENCE-CERTIFIED), none declared
#            the recovery blocked (P238-FENCE-BLOCKED), and no survivor
#            operation took over the 30 s stall limit; no BUG or Oops.
#   VACUOUS  V never found its key gone, or no survivor fenced V.
#   The surrender window, graded on its own line (LAP surrender_window): while
#   V's key stands again (from its P-PR-SURRENDER rc=0 to its
#   P-PR-SURRENDER-PREEMPTED or -RETURNED), nothing of V may write.  The target
#   counts every command of V's sessions as it finishes, by data direction,
#   refused or not; this host samples V's write and bidi counts every 0.1 s
#   (FLEDGER_TGT_WRITES=1, the default; 0 samples nothing), V's kernel stamps
#   are put on the wall clock by its mark, and the counts inside the window less
#   250 ms at each end must not move.  The V-to-host clock offset is printed,
#   read on the first command the target refused V.  VACUOUS when the window
#   could not be measured.
#
# GRADE=gate (INJECT=shutdown, 4 nodes or more) grades whether survivors keep
# working while a node that shut its filesystem down stays mounted and beacons
# (D-NETMESH-SHARED-DIR-LOCK-QUEUE-JAMS-60S-AFTER-PEER-WITHDRAWS, R2): such a
# node goes on beaconing the view it froze at, so after any later membership
# change it read as a live member still reporting another view, the settle gate
# held every non-NL acquire up to 60 s, the recovery of that very node could not
# take the AG lock its open EFI obligation needed, and it never completed.  The
# lap builds that order: V arms dbg_efd_hold_ms=GATE_HOLD_MS and removes a 4 MiB
# file (its EFI durable, its EFD held, P-EFD-HOLD start), W (the second node of
# MXFS_NODE_LIST) shuts down, and a second later V shuts down with the EFD still
# held: V's frozen view names W, W's recovery changes the view, and V's slice
# carries an open obligation.  SETTLE_SKIP, when set, is written to every node's
# dl_settle_skip_withdrawn (1, the fix; 0, as before: the control).  OBS_S
# defaults to 150 here: twice the 74 s the incident's survivors stopped.
#   EXPOSED  V logged P-EFD-HOLD start, W's shutdown took, and a survivor found
#            V's open EFI obligation (P226 '... open EFI obligation').
#   PASS     no survivor (every node but V and W) logged 'obligation completion
#            did not finish', every survivor's load stopped and reported, and no
#            survivor operation took over the 30 s stall limit; no BUG or Oops.
#            The settle gate's refusals naming a withdrawn member
#            (pending_withdrawn=1) are printed, not graded.
#   VACUOUS  the hold was not seen, W did not shut down, or no survivor found
#            the obligation.
#
# Bounds (derived): prep on a pair measured 53-104 s, bound 120, and 8 s more for
# each node past two (PREP_BOUND): at 8 nodes the prep's steps measured 47-50 s,
# its pre-prep 3-28 s, and the marker's serial read of every node's parameters
# 2.3 s a node (18 s), after which a 120 s bound killed six of eight laps of lane
# rbx_g8 (2026-10-25) with the cluster already formed; 168 s at 8.  The load start
# 30 a node; WARM_S 10; the injection 30 (ssh) or the pause's arm 12; OBS_S 40
# (hbpause: the 12 s death window, the fence and replay, measured under 25 s on a
# pair, then 15 s of P's load on); the loads' stop 60; reads 30 each; the
# release of every node at the end (below) 30 a node at once, and for a node that
# does not release its stacks 30 and a power cycle 112 (destroy, then
# lab_power's up, measured 45-56 s inside run.sh's teardown, doubled).  Caller
# bound 2 x the precheck's wall.
#
# EVERY NODE RELEASED AT THE END.  This lap's faults can leave a node whose mxfs
# will not let go: the self-fenced victim (P-BUFLOCK-STUCK on its superblock
# buffer, D-SELF-FENCED-VICTIM-HOLDS-SB-BUFFER-AND-ITS-MXFS-NEVER-RELEASES-AT-TEARDOWN)
# or survivors the recovery-blocked control arm parks.  Left to the next lap's
# prep, run.sh's teardown power-cycled them inside that prep's 120 s bound and
# the next lap ended INCOMPLETE
# (D-FLEDGER-LAP-PREP-BOUND-LEAVES-NO-ROOM-FOR-THE-PREVIOUS-LAPS-WEDGED-NODES).
# So every exit unmounts each node, and a node whose mount is still in
# /proc/mounts afterwards (or that does not answer) is reported EXPOSED-WEDGE and
# LEFT-WEDGED, its D-state tasks' stacks and its umount's stack are kept as
# <node>_wedged_stacks.txt, and it is power-cycled here.  FLEDGER_RELEASE_END=0
# makes the same release attempt and keeps the same stacks but leaves a node it
# could not free for the next prep, as before: the control.  FLEDGER_END_PREP=1
# (row lap:fledger_release) then runs the next lap's prep at the lap's end under
# the same 120 s bound and grades it: 'LAP fledger_release PASS|FAIL'; exposure
# is an EXPOSED-WEDGE line.  After a failed end prep, graded, the lap forms the
# cluster again under 300 s so the batch's next lap starts on a formed cluster.
# That adds 120 s to the bound, and 300 more after a failed end prep.
#
# EVERY NODE'S RECORD AND LOG ARE READ BEFORE A CAPTURE CAN END THE LAP
# (D-FLEDGER-LAP-CAPTURE-ABORT-DISCARDS-EVERY-NODES-KERNEL-LOG).  A load record
# read that did not complete used to abort the lap before any node's followed
# kernel log was read: rby1a's one timed-out read discarded all eight logs while
# six survivors sat wedged.  Now each node's load record and each node's log are
# acquired under their own bounds first; a capture that holds no remote output
# at all is then the ABORT it was, with every log kept, and a load record that
# timed out after its command ran is graded like any other (a load that did not
# stop reads as the wedge it is).  FLEDGER_CAPTURE_ALL=0 aborts at the first
# incomplete capture, as before: the control.  TEST ONLY:
# FLEDGER_FAULT_LOADREC=<node> issues that node's load-record read to a host
# that does not resolve, so the abort is certain.
#
# A WEDGED SURVIVOR IS A FAIL, AND AN OPERATION IN FLIGHT IS A STALL
# (D-FLEDGER-GATE-LAP-GRADES-A-SURVIVOR-WEDGE-VACUOUS-AND-COUNTS-ONLY-RETURNED-OPS).
# A survivor's load that does not stop and report within the stop window is
# wedged whatever the injection reached, so an unexposed lap with one is graded
# FAIL stage=wedged instead of VACUOUS (sbk0d was VACUOUS with both survivors
# wedged); and the operation such a load is in counts as a stall of (read time -
# its last completed operation's end), since pathload.py runs one operation at
# a time and logs each only when it returns (sbk0d's max_op_ms=588 counted the
# returned ones only).  FLEDGER_WEDGE_GRADE=0 grades as before: the control.
# TEST ONLY: FLEDGER_FAULT_STOP_LOAD=<node> stops that node's load (SIGSTOP)
# just before the stop request, so it can neither finish nor report; every exit
# continues it (SIGCONT) before the loads are ended.
#
# Usage: fenced_ledger_rig_lap.sh <label>
# Env:   MXFS_NODE_LIST (test17,test18), MXFS_CONFIG (2/net/mesh/direct), MXFS_GROUP,
#        INJECT (preempt|hbpause|shutdown, preempt), PARK (1), WARM_S (10), OBS_S (40),
#        HB_PAUSE_MS (45000), GRACE_S (5), LATE_S (15), GRADE (ledger|reason|
#        survivors, ledger), FENCED_ERRNO (unset), RESEND_REDECIDE (unset),
#        RBLK_DENY_RESEND (unset), DIALLOC_RBLK_EIO (unset), SETTLE_SKIP (unset),
#        IUNL_OVERLAY_SOLE (unset: the module's default; written to every node's
#        iunl_overlay_sole before the injection, 0 the control of
#        D-SOLE-SURVIVOR-REAP-FOLLOWS-A-STALE-UNLINKED-POINTER-IFREE-EINVAL-SHUTS-DOWN,
#        graded by tests/d_sole_survivor_iunl_lap.sh),
#        IUNL_FOSSIL_SOLE (unset: the module's default; written to every node's
#        iunl_fossil_sole before the injection, 0 the control),
#        FLEDGER_SOLE_KNOBS ("<param>=<value> ..."; unset: none): written on P only once
#        its followed log, past the lap's mark, names it the sole survivor
#        (P-SOLE-SURVIVOR), waited for at most FLEDGER_SOLE_WAIT_S (60) of OBS_S, so a
#        test-only knob such as iunl_fossil_inject acts in the survivor's single-node
#        period alone; the wait comes out of OBS_S, and a P never named sole is
#        recorded (SOLE_LINES=0) with nothing written,
#        PROVER_DEATH (0; 1 with GRADE=survivors), PROVER_DEATH_VIA (godown; create the
#        dbg_dialloc_shutdown way), SURV_DEATHS (0; N with GRADE=survivors), TKO_KEEP (unset; written to every node's
#        dl_tko_keep_blocked before the injection, 0 the control),
#        GATE_HOLD_MS (30000; GRADE=gate), VERDICT_S (200), SURRENDER (unset; GRADE=certify), LAP_LOAD_STOP and LAP_LOAD_CLEAN (1; 0 the
#        controls of tests/lib/lap_load.sh), LAP_ABORT_AFTER_LOAD (0; 1 ABORTs after the warm-up),
#        FLEDGER_RELEASE_END (1; 0 the control), FLEDGER_END_PREP (0; 1 grades the next prep),
#        FLEDGER_POWER_ONE (1: the wedged nodes power up in one lab_power.sh call; 0 one call each, the control),
#        FLEDGER_CAPTURE_ALL (1; 0 the control), FLEDGER_WEDGE_GRADE (1; 0 the control),
#        FLEDGER_FAULT_LOADREC and FLEDGER_FAULT_STOP_LOAD (<node>; TEST ONLY, unset),
#        FLEDGER_VMHOLD (1: every node held for the lap's lifetime; 0 the control)
# Exit 0 PASS, 1 FAIL, 2 ABORT, 3 VACUOUS.
set -u
LABEL=${1:?label}
cd "$(dirname "$0")" || exit 2
HERE=$(pwd)
# the tree root is the directory above this lap that holds run.sh and tests/lib/rig.sh
while { [ ! -f run.sh ] || [ ! -f tests/lib/rig.sh ]; } && [ "$(pwd)" != / ]; do cd ..; done
[ -f run.sh ] || { echo "ABORT: no tree root above $0"; exit 2; }
LL=tests/lib/lap_load.sh
NREPO=/src/$(basename "$(pwd)")
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-test17,test18}
export MXFS_CONFIG=${MXFS_CONFIG:-2/net/mesh/direct}
V=${MXFS_NODE_LIST%%,*}
P=${MXFS_NODE_LIST##*,}
# every node runs the load and has its log followed; V is fenced, P preempts it, and the others
# (at 3 nodes or more) are survivors that did not do the fencing
IFS=, read -r -a NODES <<< "$MXFS_NODE_LIST"
SURV=("${NODES[@]:1}")
MNT=/mnt/shared
PARM=/sys/module/mxfs/parameters
INJECT=${INJECT:-preempt}
PARK=${PARK:-1}
WARM_S=${WARM_S:-10}
HB_PAUSE_MS=${HB_PAUSE_MS:-45000}
GRACE_S=${GRACE_S:-5}
LATE_S=${LATE_S:-15}
GRADE=${GRADE:-ledger}
PROVER_DEATH=${PROVER_DEATH:-0}
SURV_DEATHS=${SURV_DEATHS:-0}
TKO_KEEP=${TKO_KEEP:-}
if [ "$GRADE" = gate ]; then OBS_S=${OBS_S:-150}
elif [ "$PROVER_DEATH" = 1 ] || [ "$SURV_DEATHS" != 0 ]; then OBS_S=${OBS_S:-90}
else OBS_S=${OBS_S:-40}; fi
SETTLE_SKIP=${SETTLE_SKIP:-}
IUNL_OVERLAY_SOLE=${IUNL_OVERLAY_SOLE:-}
IUNL_FOSSIL_SOLE=${IUNL_FOSSIL_SOLE:-}
SOLE_KNOBS=${FLEDGER_SOLE_KNOBS:-}
SOLE_WAIT_S=${FLEDGER_SOLE_WAIT_S:-60}
GATE_HOLD_MS=${GATE_HOLD_MS:-30000}
FENCED_ERRNO=${FENCED_ERRNO:-}
RESEND_REDECIDE=${RESEND_REDECIDE:-}
RBLK_DENY_RESEND=${RBLK_DENY_RESEND:-}
DIALLOC_RBLK_EIO=${DIALLOC_RBLK_EIO:-}
VERDICT_S=${VERDICT_S:-200}
SURRENDER=${SURRENDER:-}
case $INJECT in preempt|hbpause|shutdown) ;; *) echo "INJECT must be preempt, hbpause or shutdown"; exit 2;; esac
case $GRADE in ledger|reason|survivors|certify|gate) ;; *) echo "GRADE must be ledger, reason, survivors, certify or gate"; exit 2;; esac
for v in "$FENCED_ERRNO" "$RESEND_REDECIDE" "$RBLK_DENY_RESEND" "$DIALLOC_RBLK_EIO" "$SURRENDER" "$SETTLE_SKIP" "$TKO_KEEP"; do
    case $v in ''|0|1) ;; *) echo "FENCED_ERRNO, RESEND_REDECIDE, RBLK_DENY_RESEND, DIALLOC_RBLK_EIO, SURRENDER, SETTLE_SKIP and TKO_KEEP must be 0 or 1"; exit 2;; esac
done
case $PROVER_DEATH in 0|1) ;; *) echo "PROVER_DEATH must be 0 or 1"; exit 2;; esac
# how the prover dies: godown (each survivor's tests/lib/godown_holder.py, which opened the mount
# before the injection, shuts it down when triggered) or create (dbg_dialloc_shutdown, as tkc1 ran)
PROVER_DEATH_VIA=${PROVER_DEATH_VIA:-godown}
case $PROVER_DEATH_VIA in godown|create) ;; *) echo "PROVER_DEATH_VIA must be godown or create"; exit 2;; esac
GDT=/run/fledger_$LABEL.godown
GDS=$GDT.stop
if [ "$PROVER_DEATH" = 1 ]; then
    [ "$GRADE" = survivors ] || { echo "PROVER_DEATH=1 needs GRADE=survivors"; exit 2; }
    [ "${#NODES[@]}" -ge 4 ] || { echo "PROVER_DEATH=1 needs 4 nodes or more (two survivors must remain after the prover)"; exit 2; }
fi
case $SURV_DEATHS in ''|*[!0-9]*) echo "SURV_DEATHS must be a number"; exit 2;; esac
if [ "$SURV_DEATHS" -gt 0 ]; then
    [ "$GRADE" = survivors ] || { echo "SURV_DEATHS needs GRADE=survivors"; exit 2; }
    [ "$PROVER_DEATH" = 0 ] || { echo "SURV_DEATHS and PROVER_DEATH=1 are separate laps"; exit 2; }
    [ "${#NODES[@]}" -ge $(( SURV_DEATHS + 3 )) ] || { echo "SURV_DEATHS=$SURV_DEATHS needs $(( SURV_DEATHS + 3 )) nodes or more (V, P, the prover and the victims; two survivors must remain)"; exit 2; }
fi
# GRADE=gate: W is the second node and shuts down too; the survivors graded are the rest
W=
GSURV=()
if [ "$GRADE" = gate ]; then
    [ "$INJECT" = shutdown ] || { echo "GRADE=gate needs INJECT=shutdown"; exit 2; }
    [ "${#NODES[@]}" -ge 4 ] || { echo "GRADE=gate needs 4 nodes or more"; exit 2; }
    W=${NODES[1]}
    GSURV=("${NODES[@]:2}")
fi
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_fledger_$LABEL
mkdir -p "$OUT"
fails=0
. tests/lib/rig.sh
. "$LL"
MARK="FLEDGER-MARK-$LABEL-$$"
LD=/run/fledger_$LABEL
KL=/root/fledger.$LABEL.$$.kmsg
# The follower's `cat /dev/kmsg` starts at the oldest record still in the ring, so $KL begins with
# the lines of earlier laps of the same boot; a wait that read the whole file found an earlier
# lap's P238-FENCE-BLOCKED at once (attempt 21, f21s1: P's first match at 629.8 s, its mark at
# 759.1 s), stamped the verdict at the injection and graded the fence series as stall after it.
# Every wait on a line reads from this lap's mark on.  FLEDGER_KL_SINCE_MARK=0 reads the whole
# file, as before: the control.
if [ "${FLEDGER_KL_SINCE_MARK:-1}" = 0 ]; then
    KS="cat $KL"
else
    KS="awk '/$MARK\$/{f=1} f' $KL"
fi
# The copies of each node's followed log kept as evidence (the end read, KCMD, and the exit copy
# in follow_remove) hold the first FLOOD_KEEP lines since the mark of the entry gate's
# per-operation refusal (P-RBLK-COVERS-DEAD-MASTER) and count the rest into one
# FLEDGER-KMSG-FLOOD line.  Under RECOVERY_BLOCKED, with the rig's log_repeat_limit=0, a refused
# load writes that line thousands of times a second: a node's log since the mark reached
# 0.7-1.1 GB, the 30 s end read of it was cut, and the lap ended FAIL stage=kmsg before any
# grade ran (D-FLEDGER-LAP-KMSG-STAGE-30S-READ-CUT-BY-A-FLOODED-LOG-ENDS-THE-LAP-UNGRADED).  No
# grade counts that line.  FLEDGER_KMSG_FLOOD_KEEP=0 keeps every line, as before: the control.
FLOOD_KEEP=${FLEDGER_KMSG_FLOOD_KEEP:-2000}
KAWK="awk -v keep=$FLOOD_KEEP '/$MARK\$/{f=1} f { if (keep > 0 && index(\$0, \"P-RBLK-COVERS-DEAD-MASTER\") && ++fl > keep) next; print } END { if (keep > 0 && fl > keep) print \"FLEDGER-KMSG-FLOOD sig=P-RBLK-COVERS-DEAD-MASTER kept=\" keep \" dropped=\" (fl - keep) }' $KL"
echo "=== fenced_ledger_rig_lap label=$LABEL config=$MXFS_CONFIG V=$V P=$P inject=$INJECT park=$PARK grade=$GRADE fenced_errno=${FENCED_ERRNO:-default} resend_redecide=${RESEND_REDECIDE:-default} rblk_deny_resend=${RBLK_DENY_RESEND:-default} dialloc_rblk_eio=${DIALLOC_RBLK_EIO:-default} iunl_overlay_sole=${IUNL_OVERLAY_SOLE:-default} prover_death=$PROVER_DEATH surv_deaths=$SURV_DEATHS tko_keep=${TKO_KEEP:-default} obs_s=$OBS_S $(date -u +%FT%TZ) ==="
s0=$(date +%s)
el() { echo $(( $(date +%s) - s0 )); }
field(){ grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
# a count in a kernel-log file from the first line matching $2 onward
cnt_after() { awk -v a="$2" -v p="$3" 'index($0, a) { f = 1 } f && $0 ~ p { n++ } END { print n + 0 }' "$1"; }

GROUPARG=()
[ -n "${MXFS_GROUP:-}" ] && GROUPARG=(--group "$MXFS_GROUP")
PREP_BOUND=$(( 120 + 8 * (${#NODES[@]} - 2) ))
# The bound is the prep's own time: the waits run.sh records on locks other lanes
# hold (MXFS_LAP_WAIT_FILE) extend it, by at most 600 s.  A bare timeout counted
# them, and with another lane's throughput rows holding the host lock the preps
# waited 98-136 s before their first step and were killed at the bound
# (tests/lib/lap_wait_bound.sh; LAP_WAIT_BOUND=0 is the bare timeout: the control).
. tests/lib/lap_wait_bound.sh
# Every node is held for the lap's lifetime
# (D-FLEDGER-LAP-HOLDS-NO-VM-SO-VM-POOL-POWERS-ITS-NODES-OFF-MID-LAP): tools/vm_pool.sh release
# shuts off a VM nobody has held for 600 s after the run.sh that started it exits, and this lap's
# body runs on long after its prep's run.sh: at 8 nodes v8sB0b's capture found all eight nodes going
# down 600 s after its prep (every kernel log lost), and v8rA0a's prep met test7 mid-shutdown.  The
# release after this shell exits leaves the nodes to the same grace; the next lap's run.sh takes
# them back within seconds.  FLEDGER_VMHOLD=0 takes no hold, as before: the control.
. tests/lib/runlock.sh
if [ "${FLEDGER_VMHOLD:-1}" = 1 ]; then
    vmhold_take "fenced_ledger_rig_lap $LABEL" "${NODES[@]}" \
        || { echo "RESULT: ABORT label=$LABEL stage=vmhold wall=$(el)s evidence=$OUT"; exit 2; }
    ( setsid tools/vm_pool.sh release --after $$ "${NODES[@]}" </dev/null >/dev/null 2>&1 & )
    echo "STAGE vmhold held=${#NODES[@]} (FLEDGER_VMHOLD=1)"
else
    echo "STAGE vmhold held=0 (FLEDGER_VMHOLD=0: the control, the nodes are left to tools/vm_pool.sh)"
fi
MXFS_FORCE_PREP=1 lap_wait_bounded $PREP_BOUND $(( PREP_BOUND + 600 )) "$OUT/prep_waits.txt" \
    ./run.sh "$MXFS_CONFIG" "${GROUPARG[@]}" prep_cluster > "$OUT/prep.log" 2>&1
prc=$?
echo "STAGE prep rc=$prc wall=$(el)s waited=$(lap_wait_total "$OUT/prep_waits.txt")s"
[ $prc = 0 ] || { echo "RESULT: ABORT label=$LABEL stage=prep wall=$(el)s evidence=$OUT"; exit 2; }
mxfs_dev_resolve "$P"; DEV=$MXFS_DEV_RESOLVED

# Once the loads may have started, every exit also waits for them to end and removes their /run
# files (tests/lib/lap_load.sh): no exit removed them, and fifteen laps filled a node's /run.
LOADS=0
stop_all() {
    for n in "${NODES[@]}"; do
        rs 15 "$n" "touch $LD.stop; kill -CONT \$(cat $LD/pid 2>/dev/null) 2>/dev/null; kill \$(cat $KL.pid 2>/dev/null) 2>/dev/null; rm -f $KL.pid; echo 1 > $PARM/dl_auth_closed_park 2>/dev/null; echo 0 > $PARM/dl_inject_hb_pause_ms 2>/dev/null; echo 0 > $PARM/dbg_efd_hold_ms 2>/dev/null; echo 0 > $PARM/dbg_dialloc_shutdown 2>/dev/null; if [ -e $GDT.out ]; then touch $GDS; nohup setsid sh -c 'sleep 2; rm -f $GDT $GDT.out $GDS' > /dev/null 2>&1 < /dev/null & fi" > /dev/null 2>&1
    done
    [ "$LOADS" = 1 ] && lap_load_end "$LD" "$OUT" "${NODES[@]}"
    follow_remove
    release_all
    [ "${FLEDGER_END_PREP:-0}" = 1 ] && end_prep
}
# Each node's follower file is removed once this lap holds a whole copy of it from the mark on:
# nothing removed it, and the 2.3-2.6 GB a sole-survivor lap's follower leaves filled test30's and
# test32's 6.1 GB roots, after which every prep there failed to copy mxfs.ko into /root
# (D-LAP-FOLLOWER-FILES-NEVER-REMOVED-FILL-LAB-NODE-ROOTS-AND-ABORT-LAPS).  The copy is the read at
# the end (<node>_kmsg.txt, both marks); a lap that exits before that read, or whose read is not
# whole, copies the file from its mark first (<node>_kmsg_at_exit.txt) and removes it only when
# that copy came back complete.  FLEDGER_KL_KEEP=1 leaves every file, as before: the control.
follow_remove() {
    local n left=()
    [ "${FLEDGER_KL_KEEP:-0}" = 1 ] && { echo "  INFO follower files left on the nodes (FLEDGER_KL_KEEP=1)"; return 0; }
    for n in "${NODES[@]}"; do
        if ! { grep -aq "$MARK\$" "$OUT/${n}_kmsg.txt" 2>/dev/null && grep -aq "$MARK-END\$" "$OUT/${n}_kmsg.txt" 2>/dev/null; }; then
            rsx 60 "$n" "test -e $KL || { echo KL_ABSENT; echo KMSG_END; exit 0; }; $KAWK | cut -c1-700; echo KMSG_END" > "$OUT/${n}_kmsg_at_exit.txt" 2>/dev/null
            grep -q '^KMSG_END$' "$OUT/${n}_kmsg_at_exit.txt" 2>/dev/null || { left+=("$n"); continue; }
        fi
        rs 15 "$n" "rm -f $KL; test -e $KL && echo KL_LEFT || echo KL_GONE" | grep -q '^KL_GONE$' || left+=("$n")
    done
    if [ "${#left[@]}" = 0 ]; then
        echo "  INFO every node's follower file removed ($KL)"
    else
        echo "  INFO follower file kept on ${left[*]}: this lap holds no complete copy of it, or the removal did not answer ($KL)"
    fi
}
# Every node's mount released (fuser -km, umount, umount -f: what run.sh's teardown does first),
# and with the fix a node that still holds it captured and power-cycled (header).  The release
# attempt runs in both arms, so a node it cannot free is the same measurement in each: printed
# EXPOSED-WEDGE.  FLEDGER_RELEASE_END=0 leaves such a node for the next prep, as before.
release_all() {
    local n rc wedged=()
    for n in "${NODES[@]}"; do
        ( rs 30 "$n" "if grep -q ' $MNT ' /proc/mounts; then fuser -km $MNT >/dev/null 2>&1; sleep 1; umount $MNT 2>/dev/null || timeout 20 umount -f $MNT 2>/dev/null; fi; grep -q ' $MNT ' /proc/mounts && echo REL_HELD || echo REL_OK" > "$OUT/${n}_release.txt" 2>&1 ) &
    done
    wait
    for n in "${NODES[@]}"; do
        grep -q '^REL_OK$' "$OUT/${n}_release.txt" 2>/dev/null || wedged+=("$n")
    done
    [ "${#wedged[@]}" = 0 ] && { echo "  INFO every node released its mount at the lap's end"; return 0; }
    for n in "${wedged[@]}"; do
        echo "EXPOSED-WEDGE: $n did not release $MNT at the lap's end ($(tr '\n' ' ' < "$OUT/${n}_release.txt" | cut -c1-120))"
    done
    # the wedged node's stacks, read-only, in both arms (the instrument of H-SFV1/H-SFV2)
    for n in "${wedged[@]}"; do
        rs 30 "$n" "echo w > /proc/sysrq-trigger 2>/dev/null; for p in /proc/[0-9]*; do s=\$(awk '{print \$3}' \$p/stat 2>/dev/null); [ \"\$s\" = D ] || [ \"\$(cat \$p/comm 2>/dev/null)\" = umount ] || continue; echo \"== \${p#/proc/} \$(cat \$p/comm 2>/dev/null) state=\$s\"; cat \$p/stack 2>/dev/null; done; dmesg | tail -150" > "$OUT/${n}_wedged_stacks.txt" 2>&1
    done
    [ "${FLEDGER_RELEASE_END:-1}" = 0 ] && { echo "  INFO left for the next prep (FLEDGER_RELEASE_END=0): ${wedged[*]}"; return 0; }
    # Every wedged node is destroyed, then powered up again by ONE lab_power.sh call: it starts
    # every domain at once under one hold of the host power lock.  A power-up per node queued each
    # behind the others' hold of that lock, so all but the first spent their own 92 s bound waiting
    # for it and were left off for the next prep (rbbc1: 'host power lock held for up (waited
    # 77 s)', six of seven power-ups rc=124).  FLEDGER_POWER_ONE=0 powers each node up on its own,
    # as before: the control.
    for n in "${wedged[@]}"; do
        echo "  LEFT-WEDGED: $n did not release $MNT at the lap's end ($(tr '\n' ' ' < "$OUT/${n}_release.txt" | cut -c1-120))"
        ( timeout 20 virsh -c qemu:///system destroy "$n" > /dev/null 2>&1 ) &
    done
    wait
    # The host power lock another lane's power-up holds is waited out by lab_power.sh (at most
    # its BOOT_S, 240 s) and recorded; lap_wait_bounded takes that wait out of the 92 s
    # (D-LAB-POWER-HOST-LOCK-WAIT-COUNTED-AGAINST-LAP-POWER-UP-BOUNDS).
    if [ "${FLEDGER_POWER_ONE:-1}" = 1 ]; then
        lap_wait_bounded 92 $((92 + 240)) "$OUT/power_cycle.waits" scripts/lab_power.sh up "${wedged[@]}" > "$OUT/power_cycle.txt" 2>&1
        rc=$?
        for n in "${wedged[@]}"; do
            echo "  INFO $n power-cycled at the lap's end rc=$rc (one power-up for ${#wedged[@]} node(s): $(grep -a 'host power lock' "$OUT/power_cycle.txt" | tail -1 | cut -c1-80))"
        done
    else
        for n in "${wedged[@]}"; do
            # the control keeps the bare per-node bound it was written with: it reproduces
            # the power-ups that waited out their 92 s on each other's hold of the lock
            ( timeout 92 scripts/lab_power.sh up "$n" > "$OUT/${n}_power_cycle.txt" 2>&1; echo "  INFO $n power-cycled at the lap's end rc=$? (FLEDGER_POWER_ONE=0)" ) &
        done
        wait
    fi
}
# FLEDGER_END_PREP=1 (the row lap:fledger_release): the next lap's prep, run here under the same
# 120 s bound as every lap's own, so the lap grades what the record's failure was, a prep that a
# previous lap's wedged node made overrun.  It runs after the release (and, with the fix, after
# the power cycle), so in the control arm its teardown meets the node the lap left.
end_prep() {
    local rc t
    t=$(date +%s)
    MXFS_FORCE_PREP=1 timeout -k 10 $PREP_BOUND ./run.sh "$MXFS_CONFIG" "${GROUPARG[@]}" prep_cluster > "$OUT/end_prep.log" 2>&1
    rc=$?
    if [ "$rc" = 0 ]; then
        echo "LAP fledger_release PASS: the next prep formed the cluster in $(( $(date +%s) - t )) s of its $PREP_BOUND s bound"
    else
        echo "LAP fledger_release FAIL: the next prep rc=$rc after $(( $(date +%s) - t )) s of its $PREP_BOUND s bound ($(tail -2 "$OUT/end_prep.log" | tr '\n' ' ' | cut -c1-160))"
        # graded; now form the cluster again under the 300 s a forced prep is given elsewhere, so
        # the batch's next lap does not start on what the overrun left
        MXFS_FORCE_PREP=1 timeout -k 10 300 ./run.sh "$MXFS_CONFIG" "${GROUPARG[@]}" prep_cluster > "$OUT/end_prep_repair.log" 2>&1
        echo "  INFO the cluster formed again after the graded prep: rc=$? ($(tail -1 "$OUT/end_prep_repair.log" | cut -c1-120))"
    fi
}
trap stop_all EXIT

# ---- 1. keys, from the target's own registrant list: which key each initiator holds
measure "$P" 30 "$OUT/full_status_before.txt" '^PRIN_END$' "the registrants before the injection" \
    "sg_persist --in --read-full-status $DEV 2>&1 | grep -v 'Peripheral device type\|SCST_FIO'; echo PRIN_END"
keyof() { awk -v n="$1-mxfs-node" '/Key=/ { k = $0; sub(/.*Key=/, "", k); sub(/[^0-9a-fx].*/, "", k) } index($0, n) && k != "" { print k; exit }' "$OUT/full_status_before.txt"; }
VKEY=$(keyof "$V"); PKEY=$(keyof "$P")
echo "STAGE keys V=$V key=${VKEY:-?} P=$P key=${PKEY:-?}"
[ -n "$VKEY" ] && [ -n "$PKEY" ] || { echo "ABORT: the target lists no key for $V or $P"; echo "RESULT: ABORT label=$LABEL stage=keys wall=$(el)s evidence=$OUT"; exit 2; }

# each node's /dev/kmsg followed into /root from before the mark (raw records: the grace check
# below reads their microsecond stamps); the network lock manager's debug lines rotate a mark out
# of the ring within a run, so the ring read afterwards would hold nothing
for n in "${NODES[@]}"; do
    measure "$n" 30 "$OUT/${n}_follow.txt" '^FOLLOW=[0-9]+$' "$n's kernel-log follower" \
        "rm -f $KL $KL.pid; nohup setsid sh -c 'echo \$\$ > $KL.pid; exec cat /dev/kmsg > $KL' > /dev/null 2>&1 < /dev/null & sleep 1; t0=\$(date +%s%N); echo $MARK > /dev/kmsg; t1=\$(date +%s%N); sleep 1; echo MARKT=\$t0 \$t1; echo FOLLOW=\$(grep -ac '$MARK\$' $KL)"
    ck "$n's follower holds the mark" "$(field "$OUT/${n}_follow.txt" FOLLOW)" 1
done
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL stage=follow wall=$(el)s evidence=$OUT"; exit 2; }

# ---- 2. the load on both nodes
LOADS=1
for n in "${NODES[@]}"; do
    measure "$n" 30 "$OUT/${n}_load_start.txt" '^LOAD_STARTED$' "$n's load started" \
        "rm -rf $LD; mkdir -p $LD; rm -f $LD.stop; nohup setsid python3 $NREPO/tests/mpath/pathload.py run $n $MNT $LD $LD.stop > $LD.out 2>&1 < /dev/null & echo LOAD_STARTED"
done
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL stage=load wall=$(el)s evidence=$OUT"; exit 2; }
# PROVER_DEATH=1 (godown): every survivor opens the mount now, while every grant is healthy, so the
# one that turns out to be the prover can be shut down whatever the verdict refuses it.  Its life is
# bounded on the node (the lap's own 1100 s caller bound, less the prep already spent, rounded up).
if { [ "$PROVER_DEATH" = 1 ] && [ "$PROVER_DEATH_VIA" = godown ]; } || [ "$SURV_DEATHS" -gt 0 ]; then
    for n in "${SURV[@]}"; do
        measure "$n" 20 "$OUT/${n}_godown_arm.txt" '^GODOWN_ARMED' "$n's shutdown holder" \
            "rm -f $GDT $GDS $GDT.out; nohup setsid timeout -k 5 1000 python3 $NREPO/tests/lib/godown_holder.py $MNT $GDT $GDS > $GDT.out 2>&1 < /dev/null & for i in \$(seq 1 20); do grep -q '^GODOWN_ARMED' $GDT.out 2>/dev/null && break; sleep 0.5; done; cat $GDT.out"
    done
    echo "STAGE shutdown holders armed on ${SURV[*]}"
fi
sleep "$WARM_S"
# TEST ONLY: LAP_ABORT_AFTER_LOAD=1 ends the lap here with its loads running, as an ABORT after
# the loads start does (tests/lap_load_end_lap.sh)
[ "${LAP_ABORT_AFTER_LOAD:-0}" = 1 ] && { echo "RESULT: ABORT label=$LABEL stage=forced wall=$(el)s evidence=$OUT"; exit 2; }

# ---- 3. the park switch on V, then the injection
measure "$V" 20 "$OUT/V_park.txt" '^PARK=[0-9]+$' "V's park switch" \
    "echo $PARK > $PARM/dl_auth_closed_park; echo 'format \"P-TAUTH-PAGE-AUTH-CLOSED\" +p' > /sys/kernel/debug/dynamic_debug/control 2>/dev/null; echo PARK=\$(cat $PARM/dl_auth_closed_park)"
ck "V's dl_auth_closed_park reads back" "$(field "$OUT/V_park.txt" PARK)" "$PARK"
if [ -n "$FENCED_ERRNO" ]; then
    measure "$V" 20 "$OUT/V_errno.txt" '^FERRNO=' "V's fail-stop errno switch" \
        "echo $FENCED_ERRNO > $PARM/dl_failstop_fenced_errno; echo FERRNO=\$(cat $PARM/dl_failstop_fenced_errno 2>/dev/null || echo absent)"
    ck "V's dl_failstop_fenced_errno reads back" "$(field "$OUT/V_errno.txt" FERRNO)" "$FENCED_ERRNO"
fi
if [ -n "$SURRENDER" ]; then
    measure "$V" 20 "$OUT/V_surrender.txt" '^SURRENDER=' "V's surrender switch" \
        "echo $SURRENDER > $PARM/pr_surrender; echo SURRENDER=\$(cat $PARM/pr_surrender 2>/dev/null || echo absent)"
    ck "V's pr_surrender reads back" "$(field "$OUT/V_surrender.txt" SURRENDER)" "$SURRENDER"
fi
if [ "$GRADE" = certify ]; then
    # the prover's absent-key line is a debug one
    for n in "${NODES[@]}"; do
        rs 15 "$n" "echo 'format \"P-PR-FENCE-ABSENT\" +p' > /sys/kernel/debug/dynamic_debug/control 2>/dev/null" > /dev/null 2>&1
    done
fi
for pair in "dl_resend_redecide=$RESEND_REDECIDE" "dl_rblk_deny_resend=$RBLK_DENY_RESEND" \
            "dialloc_rblk_eio=$DIALLOC_RBLK_EIO" "dl_settle_skip_withdrawn=$SETTLE_SKIP" \
            "iunl_overlay_sole=$IUNL_OVERLAY_SOLE" "iunl_fossil_sole=$IUNL_FOSSIL_SOLE" \
            "dl_tko_keep_blocked=$TKO_KEEP"; do
    pn=${pair%%=*}; pv=${pair#*=}
    [ -n "$pv" ] || continue
    for n in "${NODES[@]}"; do
        measure "$n" 20 "$OUT/${n}_$pn.txt" '^PARAM=' "$n's $pn" \
            "echo $pv > $PARM/$pn; echo PARAM=\$(cat $PARM/$pn 2>/dev/null || echo absent)"
        ck "$n's $pn reads back" "$(field "$OUT/${n}_$pn.txt" PARAM)" "$pv"
    done
done
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL stage=park wall=$(el)s evidence=$OUT"; exit 2; }
# V's commands as the target counts them, sampled on this host from before the injection to after
# the logs are read (the surrender window, GRADE=certify).  The sampler ends with the lap.
# Each sample also carries every session's own counts under its iSCSI session id (sid=w,b): the
# counts live in the session, and an initiator that logs in again after its key is preempted gets
# a new session (a new sid) whose counts start from zero, so a sum across samples goes backwards
# (oobw1/oobw2 on 8/net/mesh/direct: V's 3811 writes read 1 four seconds in).  The grade adds each
# session's own increments and counts a new sid's whole count as new.
TGTW=${FLEDGER_TGT_WRITES:-1}
if [ "$TGTW" = 1 ]; then
    rm -f "$OUT/tgtw.stop"
    ( while [ ! -e "$OUT/tgtw.stop" ] && kill -0 $$ 2>/dev/null; do
          w=0; b=0; s=0; per=""
          for d in /sys/kernel/scst_tgt/targets/iscsi/*/sessions/*[:.]"$V"-mxfs-node*; do
              [ -r "$d/write_cmd_count" ] || continue
              read -r x < "$d/write_cmd_count"; read -r y < "$d/bidi_cmd_count"
              sid=; read -r sid < "$d/sid" 2>/dev/null
              w=$((w + x)); b=$((b + y)); s=$((s + 1)); per="$per ${sid:-nosid$s}=$x,$y"
          done
          echo "$(date +%s%N) $w $b $s$per"
          sleep 0.1
      done > "$OUT/tgt_writes_V.txt" ) &
    TGTW_PID=$!
fi
# GRADE=gate: V's EFI made durable with its EFD held, before anyone shuts down.  The file is
# written and fsynced first so the removal frees extents; the removal runs detached, since it
# sleeps in the hold.  Bounds: the 4 MiB write 15 s, the hold's start line 15 s (seen within
# 2 s in the noino lap).
if [ "$GRADE" = gate ]; then
    GD=$MNT/fledger_gate_$LABEL
    measure "$V" 45 "$OUT/gate_hold.txt" '^HOLD_SEEN=[0-9]+$' "V's EFD hold" \
        "test -w $PARM/dbg_efd_hold_ms || { echo HOLD_SEEN=0; exit 0; }; mkdir -p $GD && timeout 15 dd if=/dev/urandom of=$GD/F bs=1M count=4 conv=fsync status=none || { echo HOLD_SEEN=0; exit 0; }; echo $GATE_HOLD_MS > $PARM/dbg_efd_hold_ms; nohup setsid rm -f $GD/F > /dev/null 2>&1 < /dev/null & end=\$((SECONDS + 15)); n=0; while [ \$SECONDS -lt \$end ]; do n=\$($KS | grep -ac 'P-EFD-HOLD start='); [ \$n -gt 0 ] && break; sleep 0.5; done; $KS | grep -a 'P-EFD-HOLD start=' | tail -1 | cut -c1-200; echo HOLD_SEEN=\$n"
    echo "STAGE gate hold on V seen=$(field "$OUT/gate_hold.txt" HOLD_SEEN) at +$(el)s"
fi
TP=$(date -u +%FT%T.%3NZ); tp=$(date +%s)
if [ "$INJECT" = preempt ]; then
    # --prout-type is mandatory (SCST answers ILLEGAL REQUEST without it); 7 = WE-AR, the type
    # MXFS reserves with
    measure "$P" 30 "$OUT/inject.txt" '^INJECT_RC=[0-9]+$' "P's preempt of V's key" \
        "sg_persist --out --preempt --prout-type=7 --param-rk=$PKEY --param-sark=$VKEY $DEV 2>&1 | grep -v 'Peripheral device type\|SCST_FIO'; echo INJECT_RC=\${PIPESTATUS[0]}"
elif [ "$INJECT" = shutdown ]; then
    # GRADE=gate: W first, so V's frozen view still names W when W's recovery changes the view
    if [ "$GRADE" = gate ]; then
        measure "$W" 30 "$OUT/inject_w.txt" '^INJECT_RC=[0-9]+$' "W's filesystem shutdown" \
            "python3 -c \"import fcntl, os, struct; d = os.open('$MNT', os.O_RDONLY); fcntl.ioctl(d, 0x8004587d, struct.pack('I', 2)); os.close(d)\" && echo INJECT_RC=0 || echo INJECT_RC=1"
        echo "STAGE inject W=$W shutdown rc=$(field "$OUT/inject_w.txt" INJECT_RC)"
        sleep 1
    fi
    # 0x8004587d = XFS_IOC_GOINGDOWN, flag 2 = NOLOGFLUSH (tests/d379b_dirty_depart_peer_fence.sh:83)
    measure "$V" 30 "$OUT/inject.txt" '^INJECT_RC=[0-9]+$' "V's filesystem shutdown" \
        "python3 -c \"import fcntl, os, struct; d = os.open('$MNT', os.O_RDONLY); fcntl.ioctl(d, 0x8004587d, struct.pack('I', 2)); os.close(d)\" && echo INJECT_RC=0 || echo INJECT_RC=1; sleep 2; $KS | grep -a 'P-WITHDRAW\|P163-WITHDRAW-STAMP' | tail -2 | cut -c1-200"
else
    measure "$V" 30 "$OUT/inject.txt" '^INJECT_RC=[0-9]+$' "V's heartbeat pause" \
        "echo $HB_PAUSE_MS > $PARM/dl_inject_hb_pause_ms || { echo INJECT_RC=1; exit 0; }; for i in 1 2 3 4 5 6; do sleep 2; $KS | grep -aq P-HB-INJECT-PAUSE && break; done; $KS | grep -a P-HB-INJECT-PAUSE | tail -1 | cut -c1-200; $KS | grep -aq P-HB-INJECT-PAUSE && echo INJECT_RC=0 || echo INJECT_RC=2"
fi
echo "STAGE inject $INJECT at $TP rc=$(field "$OUT/inject.txt" INJECT_RC)"
ck "the injection took" "$(field "$OUT/inject.txt" INJECT_RC)" 0
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL stage=inject wall=$(el)s evidence=$OUT"; exit 2; }

# ---- 3b. survivors: the RECOVERY_BLOCKED verdict, as P's followed log shows it (its own
# declaration if P is the prover, the import otherwise); its time on P's clock in ms
TVMS=0
PROVER=
SDEAD=()
if [ "$GRADE" = survivors ]; then
    measure "$P" $(( VERDICT_S + 20 )) "$OUT/verdict.txt" '^VERDICT=' "the RECOVERY_BLOCKED verdict on P" \
        "for i in \$(seq 1 $(( VERDICT_S / 2 ))); do $KS | grep -aq 'P238-FENCE-BLOCKED' && break; sleep 2; done; $KS | grep -a 'P238-FENCE-BLOCKED' | head -1 | cut -c1-220; $KS | grep -aq 'P238-FENCE-BLOCKED' && echo VERDICT=\$(date +%s%3N) || echo VERDICT=none"
    TVMS=$(field "$OUT/verdict.txt" VERDICT)
    echo "STAGE verdict on P: ${TVMS:-none} at +$(el)s"
    case $TVMS in ''|none) TVMS=0 ;; esac
    # what an earlier lap of this boot left in P's followed file before this lap's mark
    measure "$P" 20 "$OUT/verdict_source.txt" '^PRE_MARK_P238=[0-9]+$' "P's verdict lines from before the mark" \
        "awk '/$MARK\$/{exit} /P238-FENCE-BLOCKED/{n++} END{print \"PRE_MARK_P238=\" n+0}' $KL"
    # PROVER_DEATH=1: the node that declared the verdict (its own line, not an import) is shut
    # down through its load's next create, so the second death is the prover's
    if [ "$PROVER_DEATH" = 1 ] && [ "$TVMS" != 0 ]; then
        # -m1: the first line settles it.  A count over the whole followed file read every survivor's
        # log to its end, and after the verdict a refused load writes that log at thousands of lines a
        # second (P-RBLK-COVERS-DEAD-MASTER, log_repeat_limit=0 on the rig).
        for n in "${SURV[@]}"; do
            c=$(rs 20 "$n" "echo PCOUNT=\$($KS | grep -a -m1 -c 'P238-FENCE-BLOCKED slot=')" 2>/dev/null | grep -a '^PCOUNT=' | head -1 | cut -d= -f2)
            [ "${c:-0}" -gt 0 ] 2>/dev/null && { PROVER=$n; break; }
        done
        if [ -n "$PROVER" ]; then
            # Both ways read only what the prover's followed log gained after the trigger (tail -c
            # from its size then): tkf1's prover log reached 268 MB, and a loop re-reading it whole
            # every second ran past this step's 45 s bound.  create (tkc1's way) needs a create on
            # the prover to get through its allocation; in tkf1 every operation of its load was
            # refused at the entry gate for an inode the dead node mastered, so nothing reached
            # dialloc and the one-shot never fired.  godown needs nothing of the prover's grants.
            if [ "$PROVER_DEATH_VIA" = godown ]; then
                PD_TRIG="touch $GDT"; PD_WHAT="the prover's shutdown through its holder"
            else
                PD_TRIG="echo 1 > $PARM/dbg_dialloc_shutdown || { echo SHUT=0; exit 0; }"; PD_WHAT="the prover's shutdown through its next create"
            fi
            measure "$PROVER" 45 "$OUT/prover_death.txt" '^SHUT=[0-9]+$' "$PD_WHAT" \
                "off=\$(stat -c %s $KL 2>/dev/null || echo 0); $PD_TRIG; for i in \$(seq 1 30); do tail -c +\$((off + 1)) $KL | grep -aq 'Shutting down filesystem' && break; sleep 1; done; grep -a '^GODOWN' $GDT.out 2>/dev/null; tail -c +\$((off + 1)) $KL | grep -a 'Shutting down filesystem' | head -1 | cut -c1-200; echo SHUT=\$(tail -c +\$((off + 1)) $KL | grep -ac 'Shutting down filesystem')"
            echo "STAGE prover $PROVER: shutdown via $PROVER_DEATH_VIA, shutdown lines=$(field "$OUT/prover_death.txt" SHUT) at +$(el)s"
        else
            echo "STAGE prover: no survivor logged a P238-FENCE-BLOCKED of its own"
        fi
    fi
    # SURV_DEATHS=N: N survivors shut down at one instant, never P and never the node that
    # declared the verdict, so their fences run together while V's key is absent
    if [ "$SURV_DEATHS" -gt 0 ] && [ "$TVMS" != 0 ]; then
        SPROV=
        for n in "${SURV[@]}"; do
            c=$(rs 20 "$n" "echo PCOUNT=\$($KS | grep -a -m1 -c 'P238-FENCE-BLOCKED slot=')" 2>/dev/null | grep -a '^PCOUNT=' | head -1 | cut -d= -f2)
            [ "${c:-0}" -gt 0 ] 2>/dev/null && { SPROV=$n; break; }
        done
        for n in "${SURV[@]}"; do
            if [ "$n" = "$P" ] || [ "$n" = "$SPROV" ]; then continue; fi
            [ "${#SDEAD[@]}" -lt "$SURV_DEATHS" ] && SDEAD+=("$n")
        done
        echo "STAGE survivor deaths: prover=${SPROV:-none} victims=${SDEAD[*]}"
        # one ssh per victim, all at once, each into its own file with its own bound; waited
        # on by pid (the lap's own background monitors must not be waited for)
        SDPIDS=()
        for n in "${SDEAD[@]}"; do
            rsx 45 "$n" "off=\$(stat -c %s $KL 2>/dev/null || echo 0); touch $GDT; for i in \$(seq 1 30); do tail -c +\$((off + 1)) $KL | grep -aq 'Shutting down filesystem' && break; sleep 1; done; grep -a '^GODOWN' $GDT.out 2>/dev/null; tail -c +\$((off + 1)) $KL | grep -a 'Shutting down filesystem' | head -1 | cut -c1-200; echo SHUT=\$(tail -c +\$((off + 1)) $KL | grep -ac 'Shutting down filesystem')" > "$OUT/${n}_surv_death.txt" &
            SDPIDS+=($!)
        done
        wait "${SDPIDS[@]}"
        for n in "${SDEAD[@]}"; do
            capture_require "$OUT/${n}_surv_death.txt" '^SHUT=[0-9]+$' "$n's shutdown through its holder"
            echo "STAGE survivor death $n: shutdown lines=$(field "$OUT/${n}_surv_death.txt" SHUT) at +$(el)s"
        done
    fi
fi
# the survivors graded: with PROVER_DEATH=1, every node but V and the prover; with
# SURV_DEATHS, every node but V and the victims
GRS=("${SURV[@]}")
if [ -n "$PROVER" ] || [ "${#SDEAD[@]}" -gt 0 ]; then
    GRS=()
    for n in "${SURV[@]}"; do
        [ "$n" = "$PROVER" ] && continue
        for k in "${SDEAD[@]}"; do [ "$n" = "$k" ] && continue 2; done
        GRS+=("$n")
    done
fi

# ---- 4. P's load runs on, then both stop
# FLEDGER_SOLE_KNOBS: written on P only once its log past this lap's mark names it the sole
# survivor, so a test-only knob acts in the single-node period alone; the wait is part of OBS_S
obs_left=$OBS_S
if [ -n "$SOLE_KNOBS" ]; then
    ts0=$(date +%s)
    measure "$P" $((SOLE_WAIT_S + 20)) "$OUT/P_sole_knobs.txt" '^SOLEK_END$' "P's sole-survivor knobs" \
        "found=0; for i in \$(seq 1 $SOLE_WAIT_S); do awk '/$MARK\$/{f=1} f && /P-SOLE-SURVIVOR/{n++} END{exit !n}' $KL && { found=1; break; }; sleep 1; done; echo SOLE_LINES=\$found; if [ \$found = 1 ]; then for kv in $SOLE_KNOBS; do k=\${kv%%=*}; v=\${kv#*=}; echo \$v > $PARM/\$k; echo \"SOLEK \$k=\$(cat $PARM/\$k 2>/dev/null || echo absent)\"; done; fi; echo SOLEK_END"
    echo "STAGE sole-survivor knobs on $P: SOLE_LINES=$(field "$OUT/P_sole_knobs.txt" SOLE_LINES) after $(( $(date +%s) - ts0 ))s: $(grep -a '^SOLEK ' "$OUT/P_sole_knobs.txt" | tr '\n' ' ')"
    if [ "$(field "$OUT/P_sole_knobs.txt" SOLE_LINES)" = 1 ]; then
        for kv in $SOLE_KNOBS; do
            ck "P's sole-survivor knob ${kv%%=*} reads back" "$(grep -a "^SOLEK ${kv%%=*}=" "$OUT/P_sole_knobs.txt" | head -1 | cut -d= -f2)" "${kv#*=}"
        done
    fi
    obs_left=$(( OBS_S - ($(date +%s) - ts0) ))
    [ "$obs_left" -gt 0 ] || obs_left=0
fi
sleep "$obs_left"
TE=$(date -u +%FT%T.%3NZ)
CAPALL=${FLEDGER_CAPTURE_ALL:-1}
WGRADE=${FLEDGER_WEDGE_GRADE:-1}
if [ -n "${FLEDGER_FAULT_STOP_LOAD:-}" ]; then
    echo "  INFO TEST: $FLEDGER_FAULT_STOP_LOAD's load stopped (SIGSTOP) before the stop request: $(rs 15 "$FLEDGER_FAULT_STOP_LOAD" "kill -STOP \$(cat $LD/pid) 2>/dev/null && echo STOPPED || echo NOT-STOPPED" | tr -d '\n')"
fi
# The load record.  A load that reported (its PATHLOAD summary) has nothing in flight; one that
# did not is in the operation it started when its last logged one ended (one operation at a time),
# INFLIGHT_MS ago, and with WGRADE that operation is a stall in MAXOP_MS and, past the verdict, in
# MAXOP_AFTER_MS.
LREC="touch $LD.stop; for t in \$(seq 1 45); do grep -q '^PATHLOAD ' $LD.out 2>/dev/null && break; sleep 1; done; grep '^PATHLOAD ' $LD.out; now=\$(date +%s%3N); last=\$(awk '{ if (\$2>m) m=\$2 } END { print m+0 }' $LD/ops.log); inf=0; grep -q '^PATHLOAD ' $LD.out || inf=\$(( now - last )); echo INFLIGHT_MS=\$inf; [ $WGRADE = 1 ] || inf=0; awk -v inf=\$inf '{ d=\$2-\$1; if (d>m) m=d } END { if (inf>m) m=inf; print \"MAXOP_MS=\" m+0 }' $LD/ops.log; awk -v tv=$TVMS -v inf=\$inf -v now=\$now -v last=\$last 'tv > 0 && \$2 >= tv { s = \$1 < tv ? tv : \$1; d = \$2 - s; if (d > m) m = d } END { if (tv > 0 && inf > 0) { s = last < tv ? tv : last; d = now - s; if (d > m) m = d } print \"MAXOP_AFTER_MS=\" m+0 }' $LD/ops.log; grep -c ' ERR ' $LD/ops.log | sed 's/^/ERRS=/'; echo LOADREC_END"
KCMD="echo '$MARK-END' > /dev/kmsg; sleep 1; kill \$(cat $KL.pid) 2>/dev/null; $KAWK | cut -c1-700; echo KMSG_END"
CAPFAIL=()
for n in "${NODES[@]}"; do
    h=$n; [ "$n" = "${FLEDGER_FAULT_LOADREC:-}" ] && h="$n-unreachable.invalid"
    if [ "$CAPALL" = 0 ]; then
        measure "$h" 60 "$OUT/${n}_load.txt" '^LOADREC_END$' "$n's load record" "$LREC"
    else
        rsx 60 "$h" "$LREC" > "$OUT/${n}_load.txt"
        ( capture_require "$OUT/${n}_load.txt" '^LOADREC_END$' "$n's load record" ) > "$OUT/${n}_load_capture.txt" 2>&1 \
            || CAPFAIL+=("$n")
    fi
done
measure "$P" 30 "$OUT/full_status_after.txt" '^PRIN_END$' "the registrants after the window" \
    "sg_persist --in --read-full-status $DEV 2>&1 | grep -v 'Peripheral device type\|SCST_FIO'; echo PRIN_END"
for n in "${NODES[@]}"; do
    if [ "$CAPALL" = 0 ]; then
        measure "$n" 30 "$OUT/${n}_kmsg.txt" '^KMSG_END$' "$n's kernel log since the mark" "$KCMD"
    else
        rsx 30 "$n" "$KCMD" > "$OUT/${n}_kmsg.txt"
        ( capture_require "$OUT/${n}_kmsg.txt" '^KMSG_END$' "$n's kernel log since the mark" ) > "$OUT/${n}_kmsg_capture.txt" 2>&1 \
            || CAPFAIL+=("$n:kmsg")
    fi
done
if [ -n "${TGTW_PID:-}" ]; then
    touch "$OUT/tgtw.stop"; wait "$TGTW_PID" 2>/dev/null; TGTW_PID=
fi
if [ "${#CAPFAIL[@]}" -gt 0 ]; then
    # every node's record and log has been acquired, each under its own bound; a capture whose
    # remote command never ran (no output of it at all) measured nothing, and is the ABORT it was
    norun=()
    for c in "${CAPFAIL[@]}"; do
        n=${c%%:*}; f=$OUT/${n}_load.txt; s='^MAXOP_MS='
        [ "$c" != "$n" ] && { f=$OUT/${n}_kmsg.txt; s="$MARK\$"; }
        echo "  CAPTURE-INCOMPLETE $c: $(head -2 "$OUT/${n}_$([ "$c" = "$n" ] && echo load || echo kmsg)_capture.txt" | tr '\n' ' ' | cut -c1-300)"
        grep -aqE "$s" "$f" 2>/dev/null || norun+=("$c")
    done
    echo "  INFO captures kept for every node: $(for n in "${NODES[@]}"; do printf '%s=%s/%s ' "$n" "$(grep -ac . "$OUT/${n}_load.txt" 2>/dev/null)" "$(grep -ac . "$OUT/${n}_kmsg.txt" 2>/dev/null)"; done)(load/kmsg lines)"
    if [ "${#norun[@]}" -gt 0 ]; then
        echo "ABORT: the capture of ${norun[*]} holds no output of its remote command; nothing was measured there (every node's log is kept)"
        echo "RESULT: ABORT label=$LABEL stage=capture wall=$(el)s evidence=$OUT"; exit 2
    fi
fi
KINC=()
for n in "${NODES[@]}"; do
    grep -aq "$MARK\$" "$OUT/${n}_kmsg.txt" && grep -aq "$MARK-END\$" "$OUT/${n}_kmsg.txt" || KINC+=("$n")
done
if [ "${#KINC[@]}" -gt 0 ]; then
    echo "LAP fenced_ledger FAIL: the kernel log read of ${KINC[*]} does not hold both of the lap's marks"
    # The load records were read before the logs and do not depend on them, so a lap that ends
    # here still says what its loads measured.  A partial log grades nothing: the lap stays FAIL.
    for n in "${SURV[@]}"; do
        echo "  INFO $n: load reported $(cnt "$OUT/${n}_load.txt" '^PATHLOAD ') time(s); longest operation $(field "$OUT/${n}_load.txt" MAXOP_AFTER_MS) ms after the verdict, $(field "$OUT/${n}_load.txt" MAXOP_MS) ms in all; in flight $(field "$OUT/${n}_load.txt" INFLIGHT_MS) ms at the read"
    done
    echo "RESULT: FAIL label=$LABEL stage=kmsg wall=$(el)s evidence=$OUT"; exit 1
fi
# a survivor whose load did not stop and report is wedged, whatever the injection reached
WEDGED=()
if [ "$WGRADE" = 1 ]; then
    WS=("${GRS[@]}"); [ "$GRADE" = gate ] && WS=("${GSURV[@]}")
    for n in "${WS[@]}"; do
        [ "$(cnt "$OUT/${n}_load.txt" '^PATHLOAD ')" -ge 1 ] && continue
        WEDGED+=("$n")
        echo "WEDGE: $n's load did not stop and report within the stop window; its operation had been in flight $(field "$OUT/${n}_load.txt" INFLIGHT_MS) ms at the read"
    done
fi
# VACUOUS, unless a survivor wedged: an unexposed lap with a wedged survivor is a FAIL on the wedge
vacuous() {
    if [ "${#WEDGED[@]}" -gt 0 ]; then
        echo "LAP fenced_ledger_$GRADE FAIL: not exposed ($1), but survivor(s) ${WEDGED[*]} wedged"
        echo "RESULT: FAIL label=$LABEL stage=wedged fails=$((fails + ${#WEDGED[@]})) wall=$(el)s evidence=$OUT"; exit 1
    fi
    echo "RESULT: VACUOUS label=$LABEL stage=$1 wall=$(el)s evidence=$OUT"; exit 3
}
# the target's refusals of V's commands, from the host's own kernel log
journalctl -k -o short-iso-precise --since "$TP" --until "$TE" 2>/dev/null \
    | grep -a "Reservation conflict.*${V}-mxfs-node" > "$OUT/host_conflicts_V.txt"
TL=$(date -u -d "@$(( tp + LATE_S ))" +%FT%TZ)
CONF_ALL=$(grep -ac . "$OUT/host_conflicts_V.txt")
CONF_LATE=$(journalctl -k --since "$TL" --until "$TE" 2>/dev/null | grep -ac "Reservation conflict.*${V}-mxfs-node")
MAX_MS=$(for n in "${SURV[@]}"; do field "$OUT/${n}_load.txt" MAXOP_MS; done | sort -n | tail -1)
echo "max_stall_ms=${MAX_MS:-0}"

# ---- 4b. why V shut down.  A node fenced off the LUN is shut down as fenced; one that shut
# down as in-core corruption had its refused ledger writes come up as EIO
# (D-FENCED-NODE-INODE-LOCK-EIO-SHUTS-DOWN-AS-IN-CORE-CORRUPTION).  Judged before any VACUOUS
# exit: it needs only V's fence.
CORRUPT=$(cnt "$OUT/${V}_kmsg.txt" 'Corruption of in-memory data')
FENCEDSD=$(cnt "$OUT/${V}_kmsg.txt" 'Fenced by the cluster\|P131-SELF-FENCE')
echo "SHUTDOWN-REASON: V corrupt_incore=$CORRUPT fenced=$FENCEDSD"
if [ "$CORRUPT" -gt 0 ]; then
    echo "REASON FAIL: $V was fenced and shut down as in-core corruption ($CORRUPT line(s))"
elif [ "$FENCEDSD" -gt 0 ]; then
    echo "REASON PASS: $V was fenced and shut down as fenced"
else
    echo "REASON VACUOUS: $V logged no shutdown"
fi
if [ "$GRADE" = reason ]; then
    FSTOP=$(cnt "$OUT/${V}_kmsg.txt" 'P-TAUTH-FAILSTOP')
    grep -a 'P-TAUTH-FAILSTOP\|DLM inode lock unrecoverable\|Corruption of in-memory data\|Fenced by the cluster' "$OUT/${V}_kmsg.txt" | sed 's/.*mxfs: /    /' | cut -c1-240 | head -6
    for n in "${NODES[@]}"; do
        ck "$n: zero BUG / Oops" "$(cnt "$OUT/${n}_kmsg.txt" '^BUG:\|[^E]BUG:\|kernel BUG at\|Oops')" 0
    done
    if [ "$CORRUPT" -gt 0 ]; then
        echo "EXPOSED: V's ledger fail-stopped ($FSTOP line(s)) and V shut down"
        echo "LAP fenced_ledger_reason FAIL: $V was fenced and shut down as in-core corruption"
        echo "RESULT: FAIL label=$LABEL fails=$((fails+1)) wall=$(el)s evidence=$OUT"; exit 1
    fi
    if [ "$FSTOP" = 0 ] || [ "$FENCEDSD" = 0 ]; then
        echo "  V's ledger fail-stopped $FSTOP time(s) and V logged $FENCEDSD fenced shutdown line(s): no refused grant was graded"
        vacuous no-failstop
    fi
    echo "EXPOSED: V's ledger fail-stopped ($FSTOP line(s)) and V shut down"
    if [ $fails = 0 ]; then
        echo "LAP fenced_ledger_reason PASS: $V was fenced and shut down as fenced, not as in-core corruption"
    else
        echo "LAP fenced_ledger_reason FAIL: $fails check(s) failed"
    fi
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fails=$fails wall=$(el)s evidence=$OUT"
    [ $fails = 0 ]; exit
fi
if [ "$GRADE" = gate ]; then
    HOLD=$(field "$OUT/gate_hold.txt" HOLD_SEEN)
    WRC=$(field "$OUT/inject_w.txt" INJECT_RC)
    OBL=0; OBLFAIL=0; REFW=0; REFALL=0; GMAX=0
    for n in "${GSURV[@]}"; do
        OBL=$(( OBL + $(cnt "$OUT/${n}_kmsg.txt" 'open EFI obligation') ))
        OBLFAIL=$(( OBLFAIL + $(cnt "$OUT/${n}_kmsg.txt" 'obligation completion did not finish') ))
        REFALL=$(( REFALL + $(cnt "$OUT/${n}_kmsg.txt" 'P-SETTLE-GATE-REFUSED\|P-D7-SETTLEGATE.*REFUSED') ))
        REFW=$(( REFW + $(cnt "$OUT/${n}_kmsg.txt" 'P-SETTLE-GATE-REFUSED.*pending_withdrawn=1') ))
        m=$(field "$OUT/${n}_load.txt" MAXOP_MS)
        [ -n "$m" ] && [ "$m" -gt "$GMAX" ] && GMAX=$m
    done
    echo "STAGE gate: V hold_seen=${HOLD:-0} W=$W shutdown_rc=${WRC:-?}; survivors (${GSURV[*]}): obligation lines=$OBL completion_failed=$OBLFAIL settle_refused=$REFALL naming_withdrawn=$REFW max_op_ms=$GMAX"
    for n in "${GSURV[@]}"; do
        grep -a 'open EFI obligation\|P-OBL-ENGINE-START\|obligation completion\|P-SETTLE-GATE-REFUSED\|P163-RECOVERY-COMPLETE' "$OUT/${n}_kmsg.txt" | sed "s/.*mxfs: /    $n: /" | cut -c1-220 | head -4
    done
    for n in "${NODES[@]}"; do
        ck "$n: zero BUG / Oops" "$(cnt "$OUT/${n}_kmsg.txt" '^BUG:\|[^E]BUG:\|kernel BUG at\|Oops')" 0
    done
    if [ "${HOLD:-0}" = 0 ] || [ "${WRC:-1}" != 0 ] || [ "$OBL" = 0 ]; then
        echo "  V's hold seen ${HOLD:-0} time(s), W's shutdown rc=${WRC:-?}, the survivors found V's obligation $OBL time(s): the order the record needs was not built"
        vacuous no-obligation
    fi
    echo "EXPOSED: V shut down with its EFD held after W, and a survivor found V's open EFI obligation ($OBL line(s))"
    ck "no survivor's obligation completion failed" "$OBLFAIL" 0
    for n in "${GSURV[@]}"; do ck "$n's load stopped and reported" "$(cnt "$OUT/${n}_load.txt" '^PATHLOAD ')" 1; done
    if [ "$GMAX" -le 30000 ]; then echo "  PASS the survivors' longest operation ${GMAX} ms is within the 30 s stall limit"
    else echo "  FAIL the survivors' longest operation ${GMAX} ms is over the 30 s stall limit"; fails=$((fails+1)); fi
    if [ $fails = 0 ]; then
        echo "LAP fenced_ledger_gate PASS: with V shut down and beaconing after W, V's obligation completed and the survivors' longest operation was ${GMAX} ms"
    else
        echo "LAP fenced_ledger_gate FAIL: $fails check(s) failed (completion_failed=$OBLFAIL settle_refused=$REFALL naming_withdrawn=$REFW max_op_ms=$GMAX)"
    fi
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fails=$fails wall=$(el)s evidence=$OUT"
    [ $fails = 0 ]; exit
fi
if [ "$GRADE" = survivors ]; then
    grep -a 'P238-FENCE-BLOCKED\|P240-QUAR-PARK\|P240-RBLK-EIO-ABORT\|P958-ACQ-RETX-REDECIDE' "$OUT/${P}_kmsg.txt" | sed 's/.*mxfs: /    /' | cut -c1-220 | head -6
    for n in "${NODES[@]}"; do
        ck "$n: zero BUG / Oops" "$(cnt "$OUT/${n}_kmsg.txt" '^BUG:\|[^E]BUG:\|kernel BUG at\|Oops')" 0
    done
    if [ "$TVMS" = 0 ]; then
        echo "  no RECOVERY_BLOCKED verdict reached $P within ${VERDICT_S}s of the injection"
        vacuous no-verdict
    fi
    # The verdict's source, for D-FLEDGER-LAP-VERDICT-WAIT-READS-AN-EARLIER-LAPS-P238-FROM-BEFORE-ITS-MARK:
    # exposed when an earlier lap's verdict precedes the mark in P's followed file; the line the
    # wait took must then be in this lap's own log, the since-mark copy.  Graded apart from the
    # survivors' verdict below.
    PRE=$(field "$OUT/verdict_source.txt" PRE_MARK_P238)
    VL=$(grep -a 'P238-FENCE-BLOCKED' "$OUT/verdict.txt" | head -1 | cut -c1-120)
    if [ "${PRE:-0}" -gt 0 ]; then
        echo "SINCEMARK-EXPOSED: $PRE P238-FENCE-BLOCKED line(s) of earlier laps precede this lap's mark in $P's followed log"
        if [ -n "$VL" ] && grep -aqF -- "$VL" "$OUT/${P}_kmsg.txt"; then
            echo "LAP verdict_source PASS: the verdict the lap waited on is in its own log"
        else
            echo "LAP verdict_source FAIL: the verdict the lap waited on is not in this lap's log: ${VL:-none}"
        fi
    else
        echo "LAP verdict_source VACUOUS: no earlier lap's verdict precedes this lap's mark in $P's followed log"
    fi
    echo "EXPOSED: V's recovery was declared RECOVERY_BLOCKED and the verdict reached $P"
    if [ "$PROVER_DEATH" = 1 ]; then
        if [ -z "$PROVER" ]; then
            echo "  no survivor logged a P238-FENCE-BLOCKED of its own, so no prover was shut down"
            vacuous no-prover
        fi
        # 'Shutting down filesystem' ends the shutdown line of either way (a dirty cancel's
        # 'Corruption of in-memory data ...' and the holder's 'Log I/O Error ...' alike)
        SHUT=$(cnt "$OUT/${PROVER}_kmsg.txt" 'Shutting down filesystem')
        TKO=0; TKOB=0; KEPT=0; ADOPT=0; UNBL=0
        for n in "${GRS[@]}"; do
            TKO=$(( TKO + $(cnt "$OUT/${n}_kmsg.txt" 'P236-FENCE-ATTEMPT-TAKEOVER') ))
            TKOB=$(( TKOB + $(cnt "$OUT/${n}_kmsg.txt" 'P236-FENCE-ATTEMPT-TAKEOVER .*dead_term_blocked=1') ))
            KEPT=$(( KEPT + $(cnt "$OUT/${n}_kmsg.txt" 'P236-FENCE-ATTEMPT-TAKEOVER .*blocked_kept=1') ))
            ADOPT=$(( ADOPT + $(cnt "$OUT/${n}_kmsg.txt" 'P238-FENCE-BLOCKED-ADOPTED') ))
            UNBL=$(( UNBL + $(cnt "$OUT/${n}_kmsg.txt" 'P238-FENCE-UNBLOCKED-IMPORTED') ))
        done
        echo "STAGE prover_death: prover=$PROVER shutdown_lines=$SHUT; remaining survivors (${GRS[*]}): takeovers=$TKO of_a_blocked_term=$TKOB blocked_kept=$KEPT adopted=$ADOPT unblocked_imported=$UNBL"
        for n in "${GRS[@]}"; do
            grep -a 'P236-FENCE-ATTEMPT-TAKEOVER\|P238-FENCE-BLOCKED-ADOPTED\|P238-FENCE-BLOCKED-RESERIES-SPENT\|P238-FENCE-UNBLOCKED' "$OUT/${n}_kmsg.txt" | sed "s/.*mxfs: /    $n: /" | cut -c1-260 | head -4
        done
        if [ "$SHUT" = 0 ] || [ "$TKOB" = 0 ]; then
            echo "  the prover's shutdown lines: $SHUT; takeovers by a remaining survivor of an attempt whose dead term had declared the verdict: $TKOB.  The prover's death did not reach a takeover of its verdict"
            vacuous no-takeover
        fi
        echo "EXPOSED: the prover $PROVER that declared the verdict shut down and a remaining survivor took its attempt over ($TKOB line(s))"
    fi
    if [ "$SURV_DEATHS" -gt 0 ]; then
        [ "${#SDEAD[@]}" -gt 0 ] || { echo "  no survivor could be chosen to shut down"; vacuous no-surv-death; }
        # each victim's node id from its own withdraw stamp; its fence's outcome from the logs of
        # the survivors that remain (the topology refusal names the victim on its P238-FENCE-PENDING
        # line, kind=ADVISORY_TOPOLOGY; the exclusion prints declared_dead)
        SNOSHUT=0; SMET=0
        for k in "${SDEAD[@]}"; do
            kid=$(grep -aoE 'P163-WITHDRAW-STAMP slot=[0-9]+ node=[0-9]+' "$OUT/${k}_kmsg.txt" | head -1 | grep -oE 'node=[0-9]+' | cut -d= -f2)
            kshut=$(cnt "$OUT/${k}_kmsg.txt" 'Shutting down filesystem')
            [ "$kshut" -gt 0 ] || SNOSHUT=$((SNOSHUT + 1))
            kcert=0; kadv=0; kexcl=0; kblk=0
            if [ -n "$kid" ]; then
                for n in "${GRS[@]}"; do
                    kcert=$(( kcert + $(grep -ac "P236-FENCE-CERTIFIED .*victim=$kid " "$OUT/${n}_kmsg.txt") ))
                    kadv=$(( kadv + $(grep -ac "P238-FENCE-PENDING .*node=$kid .*kind=ADVISORY_TOPOLOGY" "$OUT/${n}_kmsg.txt") ))
                    kexcl=$(( kexcl + $(grep -acE "P-PR-TOPO-EXCL victim=$kid .*declared_dead=([2-9]|[1-9][0-9])" "$OUT/${n}_kmsg.txt") ))
                    kblk=$(( kblk + $(grep -acE "P238-FENCE-BLOCKED(-IMPORTED)? slot=[0-9]+ victim=$kid " "$OUT/${n}_kmsg.txt") ))
                done
            fi
            { [ "$kadv" -gt 0 ] || [ "$kexcl" -gt 0 ]; } && SMET=$((SMET + 1))
            echo "  INFO victim $k (node ${kid:-no withdraw stamp}): shutdown_lines=$kshut fence_certified=$kcert advisory_topology_attempts=$kadv topo_excl_two_or_more_dead=$kexcl recovery_blocked_lines=$kblk"
        done
        echo "STAGE survivor_deaths: victims=${#SDEAD[@]} not_shut_down=$SNOSHUT fences_that_met_two_or_more_declared_dead=$SMET (refused by the plain count, or excluded)"
        [ "$SNOSHUT" = 0 ] || { echo "  $SNOSHUT victim(s) did not shut down"; vacuous surv-death-not-shut; }
        echo "EXPOSED: ${#SDEAD[@]} survivor(s) shut down at once while V's recovery was BLOCKED"
    fi
    for n in "${GRS[@]}"; do
        ck "$n's load stopped and reported" "$(cnt "$OUT/${n}_load.txt" '^PATHLOAD ')" 1
        after=$(field "$OUT/${n}_load.txt" MAXOP_AFTER_MS)
        echo "  INFO $n: longest operation ${after:-?} ms after the verdict, $(field "$OUT/${n}_load.txt" MAXOP_MS) ms in all (the fence's series included), errors $(field "$OUT/${n}_load.txt" ERRS)"
        if [ -n "$after" ] && [ "$after" -le 30000 ]; then echo "  PASS $n: no operation took over 30 s after the verdict"
        else echo "  FAIL $n: an operation took ${after:-?} ms after the verdict, over the 30 s stall limit"; fails=$((fails+1)); fi
    done
    if [ $fails = 0 ]; then
        echo "LAP fenced_ledger_survivors PASS: after RECOVERY_BLOCKED every survivor's operations ended within 30 s, with an error or without"
    else
        echo "LAP fenced_ledger_survivors FAIL: $fails check(s) failed"
    fi
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fails=$fails wall=$(el)s evidence=$OUT"
    [ $fails = 0 ]; exit
fi

if [ "$GRADE" = certify ]; then
    VGONE=$(cnt "$OUT/${V}_kmsg.txt" 'P277-PR-FULLSTATUS own key .* ABSENT\|P277-PR-READKEYS own key .* absent')
    SURR=$(cnt "$OUT/${V}_kmsg.txt" 'P-PR-SURRENDER ')
    ABSENT=0; CERT=0; BLOCKED=0; FENCED=0
    for n in "${SURV[@]}"; do
        ABSENT=$(( ABSENT + $(cnt "$OUT/${n}_kmsg.txt" 'P-PR-FENCE-ABSENT') ))
        FENCED=$(( FENCED + $(cnt "$OUT/${n}_kmsg.txt" 'P236-FENCEKIND') ))
        CERT=$(( CERT + $(cnt "$OUT/${n}_kmsg.txt" 'P236-FENCE-CERTIFIED') ))
        BLOCKED=$(( BLOCKED + $(cnt "$OUT/${n}_kmsg.txt" 'P238-FENCE-BLOCKED') ))
    done
    echo "STAGE certify: V key_gone=$VGONE surrender_lines=$SURR; survivors fenced=$FENCED fence_absent=$ABSENT certified=$CERT blocked=$BLOCKED"
    grep -a 'P-PR-SURRENDER\|P277-PR-FULLSTATUS\|P131-SELF-FENCE' "$OUT/${V}_kmsg.txt" | sed 's/.*mxfs: /    /' | cut -c1-220 | head -6
    for n in "${SURV[@]}"; do
        grep -a 'P236-FENCE-CERTIFIED\|P238-FENCE-BLOCKED\|P236-FENCEKIND' "$OUT/${n}_kmsg.txt" | sed "s/.*mxfs: /    $n: /" | cut -c1-220 | head -3
    done
    for n in "${NODES[@]}"; do
        ck "$n: zero BUG / Oops" "$(cnt "$OUT/${n}_kmsg.txt" '^BUG:\|[^E]BUG:\|kernel BUG at\|Oops')" 0
    done
    if [ "$VGONE" = 0 ] || [ "$FENCED" = 0 ]; then
        echo "  V found its key gone $VGONE time(s) and the survivors fenced V $FENCED time(s): the out-of-band removal never reached a fence"
        vacuous no-fence
    fi
    echo "EXPOSED: V found its key gone and the survivors fenced V ($FENCED fence line(s), $ABSENT of them met the key absent)"
    if [ "$CERT" -gt 0 ]; then echo "  PASS a survivor certified V's fence ($CERT line(s))"
    else echo "  FAIL no survivor certified V's fence within the window"; fails=$((fails+1)); fi
    if [ "$BLOCKED" = 0 ]; then echo "  PASS no survivor declared V's recovery blocked"
    else echo "  FAIL a survivor declared V's recovery blocked ($BLOCKED line(s))"; fails=$((fails+1)); fi
    if [ "${MAX_MS:-0}" -le 30000 ] 2>/dev/null; then echo "  PASS the survivors' longest operation ${MAX_MS} ms is within the 30 s stall limit"
    else echo "  FAIL the survivors' longest operation ${MAX_MS:-?} ms is over the 30 s stall limit"; fails=$((fails+1)); fi
    for n in "${SURV[@]}"; do ck "$n's load reported" "$(cnt "$OUT/${n}_load.txt" '^PATHLOAD ')" 1; done
    # The surrender window: while V's key stands again, nothing of V may write (the ruling's
    # precondition, docs/rulings/out-of-band-key-removal-surrender.md).  The target counts every
    # command of V's sessions when it finishes, by data direction, refused or not
    # (scst_targ.c io_stats); V's re-registration (PR OUT) finishes before its P-PR-SURRENDER line
    # and its READ KEYS are reads, so V's write and bidi counts between its P-PR-SURRENDER rc=0
    # and its P-PR-SURRENDER-PREEMPTED (or -RETURNED) must not move.  V's kernel stamps are put on
    # the wall clock by its mark (V's clock read on both sides of the mark's write); host and
    # nodes keep NTP time, and the offset is checked on the first command the target refused V
    # after the injection, read on both sides.  250 ms are left out at each end for that.
    # Graded on its own line (LAP surrender_window), not in the certify verdict above.
    if [ "$TGTW" = 1 ] && [ "$SURR" -gt 0 ]; then
        python3 - "$OUT/${V}_follow.txt" "$OUT/${V}_kmsg.txt" "$OUT/tgt_writes_V.txt" "$OUT/host_conflicts_V.txt" "$MARK" > "$OUT/surrender_window.txt" 2>&1 <<'PYEOF'
import re, sys, datetime
fol, kms, smp, hcf, mark = sys.argv[1:6]
def first(pat, lines, after=None):
    for us, msg in lines:
        if (after is None or us > after) and re.search(pat, msg):
            return us
    return None
t0 = t1 = None
for l in open(fol, errors='replace'):
    m = re.match(r'MARKT=(\d+) (\d+)', l)
    if m:
        t0, t1 = int(m.group(1)), int(m.group(2))
recs = []
mark_us = None
for l in open(kms, errors='replace'):
    m = re.match(r'\d+,\d+,(\d+),[^;]*;(.*)', l.rstrip('\n'))
    if not m:
        continue
    us, msg = int(m.group(1)), m.group(2)
    if msg == mark:
        mark_us = us
    recs.append((us, msg))
if t0 is None or mark_us is None:
    print('WINDOW not measured: no mark time (MARKT %s, mark %s)' % (t0, mark_us)); sys.exit(0)
rt = lambda us: (t0 + t1) // 2 + (us - mark_us) * 1000
s_us = first(r'P-PR-SURRENDER .*rc=0\b', recs)
e_us = first(r'P-PR-SURRENDER-PREEMPTED|P-PR-SURRENDER-RETURNED', recs, s_us) if s_us else None
if s_us is None or e_us is None:
    print('WINDOW not measured: surrender %s end %s' % (s_us, e_us)); sys.exit(0)
# the clock check: V's first refused command after the mark against the target's first refusal
v_conf = first(r'(?i)reservation conflict', recs)
h_conf = None
for l in open(hcf, errors='replace'):
    m = re.match(r'(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d+)([+-]\d\d:?\d\d)', l)
    if m:
        tz = m.group(2).replace(':', '')
        d = datetime.datetime.strptime(m.group(1) + tz, '%Y-%m-%dT%H:%M:%S.%f%z')
        h_conf = int(d.timestamp()) * 10**9 + d.microsecond * 1000
        break
off = None if (v_conf is None or h_conf is None) else (h_conf - rt(v_conf)) / 1e6
S, E = rt(s_us), rt(e_us)
M = 250 * 10**6
# Each sample as (time, cumulative writes, cumulative bidi, sessions): a session's increments are
# added under its sid, and a sid not seen before counts in full (a new session's counts start at
# zero).  A sample file from before the per-session fields (four fields only) is cumulated from
# its sums, a drop read as a new session; that undercounts when the new session's count passes
# the old one's within a sample, so such a file is graded INFO only.
# 'seen' keeps each sid's last counts across every sample, so a session missing from one sample
# (its directory unreadable for an instant) is not counted again in full when it is read next.
samples, cw, cb, seen, legacy = [], 0, 0, None, False
resets = 0
for l in open(smp, errors='replace'):
    f = l.split()
    if len(f) < 4 or not all(x.isdigit() for x in f[:4]):
        continue
    ts, w, b, s = (int(x) for x in f[:4])
    per = {}
    for tok in f[4:]:
        m = re.match(r'([^=]+)=(\d+),(\d+)$', tok)
        if m:
            per[m.group(1)] = (int(m.group(2)), int(m.group(3)))
    if len(f) == 4:
        legacy = True
        per = {'sum': (w, b)}
    if seen is None:
        seen = dict(per)
    for k, (x, y) in per.items():
        if k in seen:
            px, py = seen[k]
            if x < px or y < py:
                resets += 1
                cw += x; cb += y
            else:
                cw += x - px; cb += y - py
        else:
            resets += 1
            cw += x; cb += y
        seen[k] = (x, y)
    samples.append((ts, cw, cb, s))
print('SAMPLER %s, %d new session(s) or count drop(s) seen' % ('sums only (a file from before the per-session fields)' if legacy else 'per-session counts by sid', resets))
inside = [x for x in samples if S + M <= x[0] <= E - M]
print('CLOCK V-to-host offset at V\'s first refused command: %s ms (mark bracket %.1f ms)' % ('%.1f' % off if off is not None else 'unmeasured', (t1 - t0) / 1e6))
if len(inside) < 2:
    print('WINDOW not measured: %d sample(s) inside the window of %.0f ms' % (len(inside), (E - S) / 1e6)); sys.exit(0)
a, b = inside[0], inside[-1]
sess = sorted(set(x[3] for x in inside))
# the sampler is live: V's write commands it saw from its start (V's load, then its refused
# writes) to the window's start
pre = [x for x in samples if x[0] <= S]
live = (pre[-1][1] + pre[-1][2] - samples[0][1] - samples[0][2]) if pre else 0
print('SAMPLER write+bidi before the window: %d over %.0f ms' % (live, ((pre[-1][0] - samples[0][0]) / 1e6) if pre else 0))
print('WINDOW ms=%.0f inside_ms=%.0f samples=%d sessions=%s write=%d bidi=%d' % ((E - S) / 1e6, (b[0] - a[0]) / 1e6, len(inside), ','.join(map(str, sess)), b[1] - a[1], b[2] - a[2]))
if live <= 0:
    print('WINDOW not measured: the sampler saw no write of V\'s before the window')
if off is not None and abs(off) >= 250:
    print('WINDOW not measured: the clock offset %.1f ms is over the 250 ms left at each end' % off)
if legacy:
    print('WINDOW not measured: the sample file has sums only, which a session reinstated inside a sample can undercount')
PYEOF
        cat "$OUT/surrender_window.txt" | sed 's/^/  /'
        if grep -q '^WINDOW not measured' "$OUT/surrender_window.txt" || ! grep -q '^WINDOW ms=' "$OUT/surrender_window.txt"; then
            echo "LAP surrender_window VACUOUS: the window was not measured"
        elif grep -q '^WINDOW ms=.* sessions=[1-9][0-9,]* write=0 bidi=0$' "$OUT/surrender_window.txt"; then
            echo "LAP surrender_window PASS: the target finished no write or bidi command of V's while its surrendered key stood"
        else
            echo "LAP surrender_window FAIL: $(grep '^WINDOW ms=' "$OUT/surrender_window.txt")"
        fi
    fi
    if [ $fails = 0 ]; then
        echo "LAP fenced_ledger_certify PASS: V's key left out of band and the survivors proved its exclusion; longest survivor operation ${MAX_MS} ms"
    else
        echo "LAP fenced_ledger_certify FAIL: $fails check(s) failed (certified=$CERT blocked=$BLOCKED max_op_ms=${MAX_MS:-0})"
    fi
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fails=$fails wall=$(el)s evidence=$OUT"
    [ $fails = 0 ]; exit
fi

# ---- 5. what reached V after its authority closed
VK=$OUT/${V}_kmsg.txt
CLOSED=$(cnt "$VK" 'P290-AUTH-CLOSED')
PUB=$(cnt_after "$VK" 'P290-AUTH-CLOSED' 'P-TAUTH-PUBLISH-FAIL')
FROZ=$(cnt_after "$VK" 'P290-AUTH-CLOSED' 'P-TAUTH-FROZEN-NOT-CONSUMED')
PAGEP=$(cnt_after "$VK" 'P290-AUTH-CLOSED' 'P-TAUTH-PAGE-AUTH-CLOSED')
HANDP=$(cnt_after "$VK" 'P290-AUTH-CLOSED' 'P-TAUTH-HANDOFF-AUTH-CLOSED')
echo "STAGE V: auth_closed=$CLOSED after it: publish_fail=$PUB frozen_not_consumed=$FROZ page_parked=$PAGEP handoff_refused=$HANDP; target conflicts from V: $CONF_ALL in the window, $CONF_LATE after +${LATE_S}s"
grep -a 'P290-AUTH-CLOSED\|P277-FENCED-SELF-WITHDRAW\|P131-SELF-FENCE\|Shutting down\|P-HB-INJECT-PAUSE' "$VK" | sed 's/.*mxfs: /    /' | cut -c1-240 | head -8
if [ "$CLOSED" = 0 ]; then
    echo "  V's authority never closed, so nothing here measures what reaches a closed node"
    vacuous no-close
fi
REACHED=$(( PUB + FROZ + PAGEP + HANDP ))
if [ "$REACHED" = 0 ]; then
    echo "  no page request or hand-off reached V's ledger after its authority closed"
    vacuous no-request
fi
echo "EXPOSED: V's authority closed and $REACHED page request(s) or hand-off(s) reached its ledger after it"

# ---- 6. the verdict
# a publish already in flight at the closure is refused once; one GRACE_S or more after it is
# the loop
CLOSE_T=$(awk '/P290-AUTH-CLOSED/ { split($1, a, ","); print a[3]; exit }' "$VK")
PUB_LATE=$(awk -v c="$CLOSE_T" -v g="$GRACE_S" '/P-TAUTH-PUBLISH-FAIL/ { split($1, a, ","); if (c != "" && a[3] - c > g * 1000000) n++ } END { print n + 0 }' "$VK")
ck "V refused no ledger publish ${GRACE_S}s or more after its closure" "$PUB_LATE" 0
ck "the target refused no command of V's from +${LATE_S}s to the window's end" "$CONF_LATE" 0
for n in "${SURV[@]}"; do ck "$n's load reported" "$(cnt "$OUT/${n}_load.txt" '^PATHLOAD ')" 1; done
if [ "${MAX_MS:-0}" -le 30000 ] 2>/dev/null; then echo "  PASS the survivors' longest operation ${MAX_MS} ms is within the 30 s stall limit"; else echo "  FAIL the survivors' longest operation ${MAX_MS:-?} ms is over the 30 s stall limit"; fails=$((fails+1)); fi
for n in "${NODES[@]}"; do
    # a dynamic-debug line reads "DEBUG:", which a bare 'BUG:' also matches
    ck "$n: zero BUG / Oops" "$(cnt "$OUT/${n}_kmsg.txt" '^BUG:\|[^E]BUG:\|kernel BUG at\|Oops')" 0
done

if [ $fails = 0 ]; then
    echo "LAP fenced_ledger PASS: V's authority closed under P's load and V wrote no ledger page after it; P's longest operation ${MAX_MS} ms"
else
    echo "LAP fenced_ledger FAIL: $fails check(s) failed (publish_fail_late=$PUB_LATE conflicts_late=$CONF_LATE max_op_ms=${MAX_MS:-0})"
fi
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fails=$fails wall=$(el)s evidence=$OUT"
[ $fails = 0 ]
