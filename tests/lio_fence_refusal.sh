#!/bin/bash
# lio_fence_refusal.sh — on a LIO target, does a node death's fence EXCLUDE the
# victim and then REFUSE to certify, leaving its slice unreplayed while the
# survivor stays up and the data stays whole?
#
# WHAT THIS IS FOR.  LIO selects the commands a PREEMPT AND ABORT aborts by the
# reservation HOLDER's key, not by the preempted nexuses (target_core_pr.c,
# target_core_tmr.c), so on LIO the abort may retire none of a dead node's
# accepted writes.  Before 0.90.138 the fence minted a certificate on it (kind
# 23) and a peer took the dead node's locks while one of its writes could still
# land.  0.90.138 mints a certificate (kind 32) only where the target states, on
# every path, that PREEMPT AND ABORT retires a preempted nexus's commands
# (INQUIRY VPD page 0xC9, PA_NEXUS), and never on a path with LIO evidence
# (vendor LIO-ORG, or an NAA designator with OUI 001405).  On LIO the fence must
# still EXCLUDE the victim -- its registration removed and verified, so the
# target refuses its new commands -- and must then refuse: kind 34
# (RETIRE_CLASS_UNPROVEN), recovery blocked, the victim's slice not replayed,
# no certificate sealed, operations on its grants failing fast with EIO rather
# than stalling, and the survivor still serving what the victim never held.
#
# THE LAP, on the liovm rig (data/rigs.json: LIO on the VM named target_vm, one
# block backstore exported with explicit ACLs for the two nodes):
#   1. the pool's VMs up; the target set up for the two nodes (the pool VMs
#      other than the target VM) and both logged in; a 2-node cluster prepped on
#      the LIO LUN, named by its declared identifier, recorded on a copy of the
#      board kept in the lap's evidence directory;
#   2. B writes NFILES files and one more, 'held', in its own directory and
#      fsyncs them; A reads the NFILES back (A now holds shared grants on those
#      inodes; it never opens 'held') and writes a file in a directory of its
#      own; then B appends to 'held' and fsyncs it, so B holds that inode's
#      grant at the cut;
#   3. B is destroyed (virsh destroy): a silent death;
#   4. A's fence: class reads UNPROVEN with lio=1 before (pa-pre) and after
#      (pa-post) the PREEMPT AND ABORT, P-PR-FENCE-CLASS-UNPROVEN and
#      P238-FENCE-RETIRE-CLASS-UNPROVEN; no 'EXCLUSION PROVED', no sealed
#      certificate, no recovery completed, no shutdown on A;
#   5. the PR table: B's key gone, A's still registered;
#   6. A's write to 'held' fails with EIO inside OP_BOUND (the blocked state's
#      contract for a grant the dead node holds: fail fast, never a stall), and
#      A's new file in its own directory is written, fsynced and read back.
#      'held' and not one of the NFILES: A's reads took those grants back from
#      B before the cut, so a write to one of them is not an operation on B's
#      grants, and whether it is refused at once depends only on which node
#      masters its page (lapq_lfr4 and lapq_rfb1 line 3 were refused in 4 ms on
#      a page B mastered; lapq_rfb1 lines 1-2 were granted f1 after the 20 s
#      membership-settle gate, P-D7-SETTLEGATE ... waited=11500ms then
#      P-ACQ-ATTEMPT-SLOW ... local=1 rc=0, B holding nothing on it);
#   7. THE RETURN (measured, graded separately): B started again and mounted;
#      its fsynced files read back with the sums taken before the cut, on B and
#      on A; A's write to B's file now succeeds; both unmount cleanly.
#
# Usage: tests/lio_fence_refusal.sh <label>
# Env:   MXFS_NODE_LIST  the pool's VMs: the target VM and exactly two nodes
#        MXFS_RIG_TAG    must be liovm (set here when unset)
#        NFILES (32)
#        LFR_RETURN      how step 7 is graded:
#                        mount (default): B mounts, its files read back intact
#                          on both nodes, A's write to its file then succeeds;
#                        refused: B's mount is refused inside the stall limit
#                          (30 s) on the barrier's final-block refusal
#                          (P-ADMIT-FINAL-BLOCK-SEEN for B's old slot, then
#                          'mount ABORTED: P-ADMIT-FINAL-BLOCK');
#                        bound: B's mount is refused at the admission bound
#                          (60 s or more) with no early refusal (a control).
#        LFR_RETURN_VIA  with LFR_RETURN=refused: the via= the barrier's
#                        final-block lines for B's old slot must name.  command:
#                        a verdict of the standing prover's own term; taken-over:
#                        an attempt a standing survivor took over, whose victim
#                        key B read absent (barrier_final_block_taken_over).
#                        Either refusal mode also grades A's durable verdict by
#                        LFR_EXPECT_DURABLE (1: A logs P304-FENCE-BLOCKED-DURABLE
#                        ... cmd_may_have_run=1 for B's slot; 0: it does not).
#        LFR_A_PARAMS    'name=value ...' written to A's
#                        /sys/module/mxfs/parameters after prep, before the cut,
#                        each read back and checked
#        LFR_B_RET_MODARGS 'name=value ...' added to B's insmod at its return,
#                        each read back and checked
#        LFR_IDENT       'VENDOR:PRODUCT:COMPANY_ID': the unit renamed as an
#                        appliance built on LIO may rename it
#                        (tools/lio_bench_target.sh MXFS_BENCH_IDENT): the target
#                        is torn down and set up again under that identity, the
#                        LUN is bound by the identifier both nodes then read
#                        (its NAA carries the company identifier, so it is not
#                        the one data/rigs.json declares), and the fence must
#                        still refuse, on LIO's PR emulation's answer alone (no
#                        path shows LIO's shipped vendor, product or OUI).  The
#                        unit is torn down again at the end, so the next lap's
#                        setup makes it as LIO ships it.
#        Every module that reads the PR emulation's answer (its P-RETIRE-CLASS
#        lines carry liopr=) is also graded on liopr=1 on every path.
#        LFR_A_WALK      1 (default): A walks its own path and B's directory just
#                        before the cut, so it holds a shared grant on each at the
#                        death; 0: whatever the last operations left it holding
#        LFR_FENCE       how step 4 is graded: class (default) the kind-34 refusal
#                        (outcome established, no retirement class stated);
#                        ambiguous: the outcome never established, with
#                        LFR_A_PARAMS='pr_fence_submit_inject=5' (the PREEMPT AND
#                        ABORT completes and its response is lost)
#        LFR_A_UMOUNT    1: A unmounts after step 6, before B returns, so the
#                        blocked verdict's prover is gone when B comes back alone
#                        (with LFR_RETURN refused or bound)
#        LFR_C_SEAL_PROBE <hold_ms>, three nodes: after C's reads following the
#                        death, C seals B on its own (TEST ONLY
#                        dbg_rblk_seal_probe_ms) as a prover's OWNER_SEAL would,
#                        reads B's files inside the hold and after the unseal;
#                        LFR_C_SEAL_EXPECT giveback (rblk_seal_giveback on) or kept
#                        (its control) grades it
#                        (D-READ-ONLY-SHADOW-GRANTS-UNKNOWN-TO-THE-NEW-MASTER-AFTER-A-LIFT-AT-3-NODES)
#        LFR_C_SEAL_READER 1, with LFR_C_SEAL_PROBE: before the seal C starts a
#                        reader (tests/lib/lfr_hold_reader.py) that holds one of
#                        B's files that B masters open and reads it without pause,
#                        so a read-only grant made for B is in C's table when the
#                        seal comes; C otherwise gives its grants up about 2 ms
#                        after each read, and lapq_ssg1 laps 2 and 4 sealed with
#                        none to give back.  giveback: that grant is given back
#                        before the seal answers and the reader's next read is
#                        refused with EIO; kept: the reader reads on through the
#                        hold
#        LFR_A_DEPART    with LFR_A_UMOUNT=1, how A's departure is graded: unset
#                        reports it (FINDING) only; clean: no dirty departure, slot
#                        and key released, the sealed quiesce passed; dirty: the
#                        departure was dirty (P-SB-SEAL-DIRTY-DEPARTURE), the control
#                        of sb_final_nocover_blocked
#                        (D-BLOCKED-SB-SUMMARY-MASTER-MAKES-UNMOUNTS-DIRTY)
#        LFR_A_DESTROY   1: A is destroyed (virsh destroy) after step 6, before B
#                        returns, so the blocked verdict's prover is DEAD, its
#                        slot retained and its key still registered, when B comes
#                        back alone (with LFR_RETURN refused or bound; not with
#                        LFR_A_UMOUNT).  A's kernel log is taken whole just before
#                        its death, and nothing after reads A; A is started again
#                        at the cleanup.  With LFR_RETURN_DELAY_S past the silent-
#                        death detection (~35 s), B's mount measures the dead
#                        prover's slice alone, not the detection of A's death.
#        LFR_RETURN_DELAY_S  B stays down this many more seconds before its return
#        LFR_B_SUMMARY_MASTER=1  the victim is the node that masters the
#                        superblock-summary lock's page (read from each node's
#                        freeze/thaw), so that lock is left behind a blocked
#                        master (D-BLOCKED-SB-SUMMARY-MASTER-MAKES-UNMOUNTS-DIRTY);
#                        no node reading master_self=1 is VACUOUS.  + one
#                        freeze/thaw a node, bound 60 each
#
# THREE NODES.  A pool of the target VM and THREE nodes runs the same lap on a
# 3-node cluster (prep 3/net/mesh/direct): the pool's first and third nodes
# both survive, the second is B.  Which survivor fences B is the cluster's
# choice, so the lap calls the one that logs the fence verdict A (the prover)
# and the other C (a survivor that did not run the fence); the STAGE line
# after the verdict says which VM is which.  Both survivors read B's files and
# walk B's directory before the cut, as A does on two nodes, and LFR_A_PARAMS
# is written to both.  C's reads of B's files after the death, and again after
# B's return when C is still up, are graded by
#        LFR_C_EXPECT    unset (default): reported as FINDINGs only;
#                        all: C reads all NFILES with B's sums;
#                        refused: C reads fewer than NFILES and every file it
#                          does not read is refused with EIO
#                          (D-BLOCKED-RECOVERY-DEAD-MASTERED-FILES-EIO-ON-NON-PROVER-SURVIVORS-AT-3-NODES:
#                          the read-only shadow grants stand only on the
#                          prover's own kind-34 verdict).
# With LFR_A_UMOUNT=1 or LFR_A_DESTROY=1 the prover goes and C stays, so B's
# return joins through a live member that is not the prover
# (D-BLOCKED-SLICE-RETURN-WAITS-TO-BOUND-VIA-A-NON-PROVER-MEMBER-AT-3-NODES);
# whether C adopted the blocked attempt before the return
# (P238-FENCE-BLOCKED-ADOPTED) is reported, and C must neither recover nor
# certify B's slice.
#        LFR_C_DEPART    1, three nodes with LFR_A_UMOUNT=1: what the prover's
#                        clean departure does to the pages B owns and to the ones
#                        C owns while B stays in the view, blocked
#                        (D-BLOCKED-RECOVERY-DEAD-MASTERED-FILES-EIO-ON-NON-PROVER-
#                        SURVIVORS-AT-3-NODES, D-BLOCKED-RECOVERY-REALIGN-ROUTES-
#                        LIVE-PAGES-TO-THE-DEAD-MEMBER).  Both survivors make
#                        NFILES files of their own before the cut.  After the
#                        death C appends a line to each of its own and fsyncs it
#                        (tests/lib/lfr_own_writer.py): a file whose page B
#                        masters is refused, every other one written.  After A's
#                        departure has reached C's view, C reads B's files and
#                        appends to its own again, and reads its own back.
#                        LFR_C_DEPART_EXPECT grades it:
#                          pin (rblk_route_pin on): C reads all of B's files after
#                            the departure, writes every own file it wrote after
#                            the death, and holds none of those under a read-only
#                            grant for B; VACUOUS unless one of B's files sits on
#                            a page the view alone gives C (the exposure: the page
#                            of each file read under a read-only grant after the
#                            death, P-RBLK-SHADOW-MADE page=, mapped over the view
#                            {B, C} by node id) or C's P-RBLK-PIN-VIEW line at the
#                            departure shows the pin kept here a page C holds that
#                            the view alone gives B (kept_mine);
#                          view (rblk_route_pin=0, the control): exactly the files
#                            the exposure names are lost to C's reads, each with
#                            EIO; each own write lost is EIO and that file is then
#                            read under a read-only grant for B; VACUOUS when no
#                            read and no write was lost;
#                          unset: reported as FINDINGs only.
#                        In every mode: an own file refused after the death is
#                        never written after it, every file holds exactly what
#                        was written to it, and every sum C read is B's.
#        LFR_D_STALE     1, FOUR nodes with LFR_C_DEPART=1 (and LFR_A_UMOUNT=1):
#                        the writer/reader half of D-BLOCKED-RECOVERY-REALIGN-
#                        ROUTES-LIVE-PAGES-TO-THE-DEAD-MEMBER.  The pool's first,
#                        third and fourth nodes survive: the prover is A, the
#                        other two are C (the reader) and D (the writer), named
#                        after the fence.  On four nodes each survivor's own
#                        files are in a directory of their own beside its
#                        directory (<dir>own), so the others' reads of them never
#                        touch the directory A writes in after the death.
#                        Before the cut every survivor reads the other two's own
#                        files, so none still holds the exclusive grants it made
#                        them under when the block's writer set is read.  After
#                        the death and C's writes to its own files, D reads C's
#                        own files (C keeps no exclusive grant on the ones it
#                        wrote), then appends a second line to each of its own
#                        and holds it open, unflushed (tests/lib/lfr_hold_writer.py):
#                        exclusive grants made after the writer set was read.
#                        Once A's departure has reached C's view, C reads D's
#                        files first, with TEST ONLY dbg_route_log=1 on C
#                        (P-DBG-ROUTE: each file's page, the master its requests
#                        are routed to and the one the view alone gives it), then
#                        the rest of LFR_C_DEPART's stage; then D's writer is
#                        stopped and D reads its files back.
#                        LFR_D_STALE_EXPECT grades it:
#                          pin (rblk_route_pin on): no file D holds reads on C
#                            without D's second line (a stale read), and each one
#                            the view alone routes to B is routed to a live
#                            member; VACUOUS unless D holds at least one file the
#                            view alone routes to B;
#                          view (rblk_route_pin=0, the control): C reads at least
#                            one file D holds without D's second line, and each
#                            such file is one the view alone routes to B and was
#                            routed there; VACUOUS as above;
#                          unset: reported as FINDINGs only.
#                        In every mode: every sum C reads of D's files is D's
#                        first version or both, D reads back exactly what it
#                        wrote, every D file has a routing line on C, and each
#                        own write the departure cost C was routed to B.
# Exit 0 PASS, 1 FAIL, 2 ABORT/INFRA, 3 VACUOUS.
#
# Budget (derived):
#   VMs up: a lab guest boots in 30-60 s (scripts/lab_power.sh), bound 120
# + the target set up and two logins: every remote step under 1 s measured,
#   bounded at 40-60 s each by tools/lio_bench_target.sh, bound 120
# + prep_cluster on 2 nodes: 41 s measured (lapq_rtcv1 lap 1, 2/net/mesh/direct),
#   72-137 s in tests/lu_reset_fence.sh's derivation, bound 300
# + B's files and A's reads: 32 small files, seconds, bound 90 + 60
# + the fence: silent death declared ~35 s after the last heartbeat
#   (D-SILENT-PEER-DEATH-TAKES-35S-TO-DETECT-SO-SURVIVORS-STALL-OVER-30S) plus the
#   fence's PR commands (under 1 s), 40 s, x2 = FENCE_BOUND 80
# + the windows, PR reads, A's ops, B's held append, the ops' window: bound 30
#   each, 210
# + the return: boot 60 + mount (11-12 s on TCP; the own-boot succession
#   unknown, bound 150) + reads and unmounts 90 = 300
# + logout 60 = 1340 s
# + A's walk before the cut 30, A's reads after the death 60, the window after
#   A's reads following the return 60, the end window 60 = 210 => 1550 s.
#   Caller bound 1570 s.
# With LFR_IDENT: + the teardown before the rename and the one after the logout,
#   each a targetcli batch bounded at 40 s a step by the tool, bound 150 each,
#   300 => 1850 s.  Caller bound 1870 s.
# With LFR_A_UMOUNT=1: + A's unmount 90 and its kernel log after it 30 (and no
#   reads or window after the return, -120), so the caller bound stands.  With LFR_A_DESTROY=1: + A's whole
#   window before its death 60 and the destroy 30 (and no reads, windows or
#   unmount of A after the return, -270), so the caller bound stands.  With
#   LFR_RETURN_DELAY_S: + that delay.
# Three nodes: + the third login and wwid read (inside their bounds), prep on 3
#   nodes 300 (bound kept: run.sh preps nodes in parallel), C's reads before the
#   cut 60, C's walk 30, the fence verdict looked for on two nodes (FENCE_BOUND
#   kept, each poll reads both), C's reads after the death 60 and its window 30,
#   C's window before the return 60, C's reads after the return 60 and its
#   window 60, C's unmount 90 => + 450 s: 2000 s.  Caller bound 2020 s (+ the
#   delay).
# With LFR_C_SEAL_PROBE: + the arm 20, the seal line 20, C's reads and window
#   inside the hold 120, the unseal wait (hold/1000 + 15) and C's reads and window
#   after it 120 => + 295 s + the hold.
# With LFR_C_SEAL_READER as well: + the inode list 30, the reader's start 20
#   and its START line 20, its end 20 => + 90 s.
# With LFR_C_DEPART: + both survivors' own files 60 each, C's writes after the
#   death 90, the departure reaching C's view 30, C's reads after it 60 and its
#   window 60, C's writes after it 90, its read-back 60 => + 510 s.
# With LFR_D_STALE (four nodes): + D's mark 20, its reads before the cut 60, its
#   walk 30, its own files 60, the three survivors' reads of each other's own
#   files 60 each, D's reads of C's files 60, the writer's start 20 and its
#   appends 60, the routing log on and off 20 each, C's reads of D's files 60
#   and its window 60, D's window 60, D's window before the return 60 and after
#   it 60, the writer's end 30, D's read-back 60, D's unmount 90 and its end
#   window 60, an arm switch read back on D 30 => + 1100 s.  The fence's poll
#   reads three survivors each round, inside FENCE_BOUND.
set -u
LABEL=${1:?label}
cd "$(dirname "$0")/.." || exit 2
REPO=$(pwd)
export MXFS_RIG_TAG=${MXFS_RIG_TAG:-liovm}
SSH=tools/mxfs_sshpass.sh
MNT=/mnt/shared
NFILES=${NFILES:-32}
FENCE_BOUND=${FENCE_BOUND:-80}
OP_BOUND=${OP_BOUND:-10}
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_lfr_$LABEL
mkdir -p "$OUT"
fails=0
rfails=0
. "$(dirname "$0")/lib/rig.sh"
VIRSH="timeout 30 virsh -c qemu:///system"
MARK="LFR-$LABEL-$(date +%s%N)"
s0=$(date +%s)
el() { echo $(( $(date +%s) - s0 )); }
field(){ grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $1"; echo "RESULT: ABORT label=$LABEL stage=$2 evidence=$OUT"; exit 2; }
# the return phase's checks count apart, so a failed return cannot hide or
# stand in for the refusal's verdict
rck() { local before=$fails; ck "$@"; [ "$fails" -gt "$before" ] && { fails=$before; rfails=$((rfails + 1)); }; return 0; }

echo "=== lio_fence_refusal label=$LABEL rig=$MXFS_RIG_TAG pool=${MXFS_NODE_LIST:-} fence=${LFR_FENCE:-class} return=${LFR_RETURN:-mount} a_umount=${LFR_A_UMOUNT:-0} a_destroy=${LFR_A_DESTROY:-0} delay=${LFR_RETURN_DELAY_S:-0} c_depart=${LFR_C_DEPART:-0}/${LFR_C_DEPART_EXPECT:-} $(date -u +%FT%TZ) ==="
case "${LFR_FENCE:-class}" in class|ambiguous) ;; *) abort "LFR_FENCE=${LFR_FENCE}: expected class or ambiguous" args ;; esac
case "${LFR_RETURN:-mount}" in mount|refused|bound) ;; *) abort "LFR_RETURN=${LFR_RETURN}: expected mount, refused or bound" args ;; esac
case "${LFR_RETURN_DELAY_S:-0}" in ''|*[!0-9]*) abort "LFR_RETURN_DELAY_S=${LFR_RETURN_DELAY_S}: expected whole seconds" args ;; esac
[ "${LFR_A_UMOUNT:-0}" = 1 ] && [ "${LFR_RETURN:-mount}" = mount ] \
    && abort "LFR_A_UMOUNT=1 grades a return its blocked slice refuses: use LFR_RETURN=refused or bound" args
[ "${LFR_A_DESTROY:-0}" = 1 ] && [ "${LFR_RETURN:-mount}" = mount ] \
    && abort "LFR_A_DESTROY=1 grades a return its blocked slice refuses: use LFR_RETURN=refused or bound" args
[ "${LFR_A_DESTROY:-0}" = 1 ] && [ "${LFR_A_UMOUNT:-0}" = 1 ] \
    && abort "LFR_A_DESTROY=1 and LFR_A_UMOUNT=1 are two ways for the prover to go: choose one" args

# ---- 0. the rig, the device, the module
[ "$MXFS_RIG_TAG" = liovm ] || abort "MXFS_RIG_TAG=$MXFS_RIG_TAG: this lap measures the LIO target (liovm) only" rig
TARGET_VM=$(python3 -c 'import json,sys
d=json.load(open(sys.argv[1])); print((d.get(sys.argv[2]) or {}).get("target_vm") or "")' data/rigs.json "$MXFS_RIG_TAG" 2>/dev/null)
[ -n "$TARGET_VM" ] || abort "data/rigs.json declares no target_vm for rig $MXFS_RIG_TAG" rig
NODES=()
for n in ${MXFS_NODE_LIST//,/ }; do [ "$n" = "$TARGET_VM" ] || NODES+=("$n"); done
case ",${MXFS_NODE_LIST:-}," in *",$TARGET_VM,"*) ;; *) abort "the pool [${MXFS_NODE_LIST:-}] does not hold the target VM $TARGET_VM; take it with the nodes (#@pool 3 from=...,$TARGET_VM)" pool ;; esac
case "${#NODES[@]}" in 2|3|4) ;; *) abort "the pool [${MXFS_NODE_LIST:-}] holds ${#NODES[@]} node(s) besides $TARGET_VM; this lap needs two, three or four" pool ;; esac
NN=${#NODES[@]}
# A and C survive (C on three or four nodes, DN on four), B dies; the survivor
# that ran the fence and A swap names after it, so that A is the prover.  DN is
# the node of the role called D (LFR_D_STALE's writer): $D is the lap's
# directory.
A=${NODES[0]}; B=${NODES[1]}; C=${NODES[2]:-}; DN=${NODES[3]:-}
ALLN="$A $B${C:+ $C}${DN:+ $DN}"; ALLCSV="$A,$B${C:+,$C}${DN:+,$DN}"
# each survivor's own directory under the lap's directory, renamed with it
ADIR=a; CDIR=c; DDIR=d
# a survivor role's node and directory, by its current name (A, C or D)
role_node() { case $1 in A) echo "$A" ;; C) echo "$C" ;; D) echo "$DN" ;; esac; }
role_dir() { case $1 in A) echo "$ADIR" ;; C) echo "$CDIR" ;; D) echo "$DDIR" ;; esac; }
SROLES="A${C:+ C}${DN:+ D}"
# where a survivor's NFILES own files are (LFR_C_DEPART): in its directory on
# three nodes; on four, in a directory of their own beside it, so the other
# survivors' reads of them take no grant on the directory it writes in
own_dir() { if [ "$NN" = 4 ]; then echo "$D/${1}own"; else echo "$D/$1"; fi; }
# the view's size once A has departed, B kept in it while blocked
AC_AFTER=$((NN - 1))
case "${LFR_C_EXPECT:-}" in ''|all|refused) ;; *) abort "LFR_C_EXPECT=${LFR_C_EXPECT}: expected all, refused or unset" args ;; esac
[ -n "${LFR_C_EXPECT:-}" ] && [ "$NN" -lt 3 ] && abort "LFR_C_EXPECT grades the third node's reads: the pool holds $NN nodes" args
case "${LFR_C_DEPART_EXPECT:-}" in ''|pin|view) ;; *) abort "LFR_C_DEPART_EXPECT=${LFR_C_DEPART_EXPECT}: expected pin, view or unset" args ;; esac
case "${LFR_D_STALE_EXPECT:-}" in ''|pin|view) ;; *) abort "LFR_D_STALE_EXPECT=${LFR_D_STALE_EXPECT}: expected pin, view or unset" args ;; esac
if [ "${LFR_D_STALE:-0}" = 1 ]; then
    [ "$NN" = 4 ] || abort "LFR_D_STALE needs a writer and a reader besides the prover and the victim: the pool holds $NN nodes" args
    [ "${LFR_C_DEPART:-0}" = 1 ] || abort "LFR_D_STALE grades what the prover's clean departure does: set LFR_C_DEPART=1" args
else
    [ "$NN" = 4 ] && abort "four nodes run the writer/reader stage only: set LFR_D_STALE=1" args
    [ -n "${LFR_D_STALE_EXPECT:-}" ] && abort "LFR_D_STALE_EXPECT grades LFR_D_STALE=1's stage: set it" args
fi
if [ "${LFR_C_DEPART:-0}" = 1 ]; then
    [ "$NN" -ge 3 ] || abort "LFR_C_DEPART grades the third node after the prover's departure: the pool holds $NN nodes" args
    [ "${LFR_A_UMOUNT:-0}" = 1 ] || abort "LFR_C_DEPART grades what the prover's clean departure does: set LFR_A_UMOUNT=1" args
else
    [ -n "${LFR_C_DEPART_EXPECT:-}" ] && abort "LFR_C_DEPART_EXPECT grades LFR_C_DEPART=1's stage: set it" args
fi
# a lap that measured nothing it was meant to: set where that is read, reported
# as RESULT: VACUOUS at the end when nothing failed
VAC_REASON=""
IDENT=${LFR_IDENT:-}
if [ -n "$IDENT" ]; then
    export MXFS_BENCH_IDENT=$IDENT
    IV=${IDENT%%:*}; irest=${IDENT#*:}; IM=${irest%%:*}
    decl=""; DEVPATH=""   # bound after the logins, by the identifier both nodes read
else
    decl=$(mxfs_dev_declared) || { echo "$decl"; exit 2; }
    DEVPATH=/dev/disk/by-id/wwn-0x$decl
fi
KO=${MXFS_KO:-$REPO/mxfs.ko}
[ -f "$KO" ] || abort "no module at $KO" build
SV=$(modinfo -F srcversion "$KO" 2>/dev/null)
[ "$(strings -a "$KO" | grep -c 'P238-FENCE-RETIRE-CLASS-UNPROVEN')" -ge 1 ] \
    || abort "$KO ($SV) carries no retirement-class gate (P238-FENCE-RETIRE-CLASS-UNPROVEN): nothing here to measure" build
PRCAP_GRADED=0
[ "$(strings -a "$KO" | grep -c 'liopr=')" -ge 1 ] && PRCAP_GRADED=1
[ -n "$IDENT" ] && [ "$PRCAP_GRADED" = 0 ] \
    && abort "$KO ($SV) does not read the PR emulation's answer (no liopr= in its P-RETIRE-CLASS line): a renamed unit measures nothing on it" build
echo "STAGE target=$TARGET_VM A(survivor)=$A B(victim)=$B${C:+ C(survivor)=$C}${DN:+ D(survivor)=$DN} nodes=$NN device=${DEVPATH:-by identity ${IDENT}} module=$SV prcap_graded=$PRCAP_GRADED at +$(el)s"

CLEANED=0
ADESTROYED=0
# LFR_C_SEAL_READER: the node its hold reader runs on, once started, and the
# file that tells the reader to stop
RDNODE=""
RDSTOP=/tmp/lfr_hold_$LABEL.stop
# LFR_D_STALE: the node D's hold writer runs on, once started, its stop file and
# output, and its own limit: the bounds from its start to its stop (its appends
# 60, A's unmount 90 and window 30, the view 30, the routing log on 20, C's reads
# of D's files 60, C's and D's windows 120, C's reads of B's files and window
# 120, C's writes 90, read-back 60, inode list 30, window 60, the routing log off
# 20, B's inode list 30) and its stop 30
HWNODE=""
HWSTOP=/tmp/lfr_holdw_$LABEL.stop
HWOUT=/tmp/lfr_holdw_$LABEL.out
HW_LIMIT=850
d_id=""
cleanup() {
    [ "$CLEANED" = 1 ] && return 0
    CLEANED=1
    # a hold reader still running would keep B's file open on its node into
    # the next lap's unmount
    [ -n "$RDNODE" ] && timeout 15 "$SSH" "$RDNODE" "touch $RDSTOP" < /dev/null > /dev/null 2>&1
    # and a hold writer D's files
    [ -n "$HWNODE" ] && timeout 15 "$SSH" "$HWNODE" "touch $HWSTOP" < /dev/null > /dev/null 2>&1
    $VIRSH start "$B" >/dev/null 2>&1
    # LFR_A_DESTROY=1 killed the survivor too: the next lap's pool needs it
    [ "$ADESTROYED" = 1 ] && $VIRSH start "$A" >/dev/null 2>&1
    # shellcheck disable=SC2086
    MXFS_NODE_LIST=$ALLCSV timeout 150 tools/lio_bench_target.sh logout $ALLN > "$OUT/logout.txt" 2>&1
    echo "STAGE cleanup: $B started$([ "$ADESTROYED" = 1 ] && echo " and $A started"), $ALLN logged out of the LIO target ($(tr '\n' ' ' < "$OUT/logout.txt" | cut -c1-160)) at +$(el)s"
    if [ -n "$IDENT" ]; then
        MXFS_NODE_LIST=$ALLCSV timeout 150 tools/lio_bench_target.sh teardown > "$OUT/teardown_end.txt" 2>&1
        echo "STAGE cleanup: the renamed unit torn down, so the next setup makes it as LIO ships it ($(tr '\n' ' ' < "$OUT/teardown_end.txt" | cut -c1-160)) at +$(el)s"
    fi
}
trap cleanup EXIT

# ---- 1. VMs, target, logins, prep
# shellcheck disable=SC2086
timeout 120 tools/vm_pool.sh up "$TARGET_VM" $ALLN > "$OUT/vm_up.txt" 2>&1 || abort "the VMs did not come up in 120 s: $(tail -2 "$OUT/vm_up.txt" | tr '\n' ' ')" vms
echo "STAGE VMs up at +$(el)s"
if [ -n "$IDENT" ]; then
    # LIO takes a new identity only on a unit no LUN maps: start from none
    MXFS_NODE_LIST=$ALLCSV timeout 150 tools/lio_bench_target.sh teardown > "$OUT/teardown_start.txt" 2>&1
    grep -aq '^LIO_BENCH_TEARDOWN_OK' "$OUT/teardown_start.txt" || abort "the LIO target teardown before the rename did not finish: $(tail -3 "$OUT/teardown_start.txt" | tr '\n' ' ' | cut -c1-300)" target
fi
MXFS_NODE_LIST=$ALLCSV timeout 120 tools/lio_bench_target.sh setup > "$OUT/target_setup.txt" 2>&1
grep -aq '^LIO_BENCH_OK' "$OUT/target_setup.txt" || abort "the LIO target setup did not finish: $(tail -3 "$OUT/target_setup.txt" | tr '\n' ' ' | cut -c1-300)" target
# shellcheck disable=SC2086
MXFS_NODE_LIST=$ALLCSV timeout 150 tools/lio_bench_target.sh login $ALLN > "$OUT/login.txt" 2>&1
[ "$(grep -ac 'LOGIN_DONE sessions=1' "$OUT/login.txt")" = "$NN" ] || abort "every node must hold one session to the LIO target: $(tr '\n' ' ' < "$OUT/login.txt" | cut -c1-300)" login
wwid_of() { grep -a "vendor=$1 " "$2" | grep -aoE 'wwid=[^ ]+' | head -1 | sed 's/^wwid=//' | tr 'A-Z' 'a-z' | sed 's/^naa\.//'; }
if [ -n "$IDENT" ]; then
    for n in $ALLN; do timeout 40 tools/lio_bench_target.sh wwid "$n" > "$OUT/${n}_wwid.txt" 2>&1; done
    decl=$(wwid_of "$IV" "$OUT/${A}_wwid.txt")
    ck "$A reads the renamed LUN (vendor $IV, product $IM)" "$([ -n "$decl" ] && echo read || echo absent)" read
    ck "$B reads it under the same identifier" "$(wwid_of "$IV" "$OUT/${B}_wwid.txt")" "$decl"
    [ -n "$C" ] && ck "$C reads it under the same identifier" "$(wwid_of "$IV" "$OUT/${C}_wwid.txt")" "$decl"
    ck "and the identifier no longer carries LIO's OUI (NAA 6 001405)" "$(case "$decl" in 6001405*) echo lio;; '') echo none;; *) echo renamed;; esac)" renamed
    DEVPATH=/dev/disk/by-id/wwn-0x$decl
    export MXFS_LUN_WWID=naa.$decl
else
    for n in $ALLN; do
        timeout 40 tools/lio_bench_target.sh wwid "$n" > "$OUT/${n}_wwid.txt" 2>&1
        ck "$n reads the LIO LUN (vendor LIO-ORG) under the declared identifier" "$(wwid_of LIO-ORG "$OUT/${n}_wwid.txt")" "$decl"
    done
fi
[ $fails = 0 ] || abort "the LIO LUN is not the declared one on every node" device
echo "STAGE target $(grep -a '^LIO_BENCH_OK' "$OUT/target_setup.txt" | cut -c1-200) at +$(el)s"
# run.sh records every row on a board, keyed by configuration with no rig
# dimension, so a prep on this LUN would overwrite the release board's
# 2/net/mesh/direct cell.  It records on a copy kept with this lap's evidence.
cp "$REPO/data/criteria.json" "$OUT/criteria.json" || abort "could not copy the board for this lap's own records" prep
MXFS_POOL_NODES=$ALLCSV MXFS_NODE_LIST=$ALLCSV MXFS_DEV=$DEVPATH MXFS_CRIT=$OUT/criteria.json \
    MXFS_FORCE_PREP=1 timeout 300 ./run.sh "$NN/net/mesh/direct" prep_cluster > "$OUT/prep.log" 2>&1
prc=$?
echo "STAGE prep rc=$prc wall=$(el)s  $(grep -am1 'prep_cluster OK\|FAIL\|ERROR' "$OUT/prep.log" | cut -c1-160)"
[ $prc = 0 ] || abort "prep_cluster on the LIO LUN failed (rc=$prc, $OUT/prep.log)" prep
for n in $ALLN; do
    value_now_into sv "$n" 30 "$OUT/${n}_srcversion.txt" '^[0-9A-F]{16,}$' "the loaded module's srcversion on $n" "cat /sys/module/mxfs/srcversion"
    ck "prep deployed $SV on $n" "$sv" "$SV"
    value_now_into mdev "$n" 30 "$OUT/${n}_mountdev.txt" '^MDEV=' "the device under $MNT on $n" \
        "echo MDEV=\$(readlink -f \$(awk '\$2==\"$MNT\" && \$3==\"mxfs\" {print \$1; exit}' /proc/mounts) 2>/dev/null)"
    value_now_into ldev "$n" 30 "$OUT/${n}_liodev.txt" '^LDEV=' "the LIO LUN's device on $n" "echo LDEV=\$(readlink -f $DEVPATH)"
    ck "$n mounted the LIO LUN" "${mdev#MDEV=}" "${ldev#LDEV=}"
done
[ $fails = 0 ] || abort "the cluster is not the declared build on the LIO LUN" build
for n in $ALLN; do
    value_now_into cl "$n" 30 "$OUT/${n}_claim.txt" '^claimed heartbeat slot [0-9]+' "the slot claim line on $n" "dmesg | grep -ao 'claimed heartbeat slot [0-9]*' | tail -1"
    printf -v "slot_${n//[^A-Za-z0-9_]/_}" '%s' "${cl##* }"
done
eval "ASLOT=\$slot_${A//[^A-Za-z0-9_]/_}; BSLOT=\$slot_${B//[^A-Za-z0-9_]/_}"
CSLOT=""; [ -n "$C" ] && eval "CSLOT=\$slot_${C//[^A-Za-z0-9_]/_}"
DSLOT=""; [ -n "$DN" ] && eval "DSLOT=\$slot_${DN//[^A-Za-z0-9_]/_}"
echo "STAGE identities: $A slot $ASLOT (survivor), $B slot $BSLOT (victim)${C:+, $C slot $CSLOT (survivor)}${DN:+, $DN slot $DSLOT (survivor)} at +$(el)s"
# LFR_B_SUMMARY_MASTER=1: the victim is the node that masters the superblock-
# summary lock's ledger page, so its death leaves that lock behind a blocked
# master (D-BLOCKED-SB-SUMMARY-MASTER-MAKES-UNMOUNTS-DIRTY).  Which node masters
# the page is decided by the node ids drawn at mount and cannot be arranged, so
# it is read: each node's freeze runs the clustered quiesce, which takes the
# summary lock and logs 'P-SB-SUMMARY-LOCK slot=<s> rc=0 ... master_self=<0|1>
# at=quiesce'; the thaw puts the mount back (tests/nonfallible_transition_stall.sh
# reads the same line).  Exactly one node must read 1; it becomes B and the
# other nodes keep their order as A and C.  A thaw that did not return 0 is an
# ABORT (every later I/O would park on the freeze); no node reading 1 leaves the
# lap nothing to measure (VACUOUS).
if [ "${LFR_B_SUMMARY_MASTER:-0}" = 1 ]; then
    SM=""
    for n in $ALLN; do
        eval "nslot=\$slot_${n//[^A-Za-z0-9_]/_}"
        value_now_into smv "$n" 60 "$OUT/${n}_sm_freeze.txt" '^SM=[^ ]+ FR=[0-9]+ TR=[0-9]+$' \
            "$n's summary-page master_self from a freeze/thaw" \
            "fsfreeze -f $MNT; fr=\$?; fsfreeze -u $MNT; tr=\$?; m=\$(dmesg | grep -a 'P-SB-SUMMARY-LOCK slot=$nslot rc=0 ' | grep -a 'at=quiesce' | tail -1 | grep -ao 'master_self=-\\?[0-9]*' | cut -d= -f2); echo SM=\${m:-none} FR=\$fr TR=\$tr"
        smm=$(echo "$smv" | grep -aoE '^SM=[^ ]+' | cut -d= -f2)
        smt=$(echo "$smv" | grep -aoE 'TR=[0-9]+' | cut -d= -f2)
        echo "STAGE $n freeze/thaw: $smv at +$(el)s"
        [ "$smt" = 0 ] || abort "the thaw on $n did not return 0 ($smv): the filesystem may still be frozen" thaw
        case $smm in
            1) [ -z "$SM" ] || abort "two nodes read master_self=1 ($SM and $n): not one view" master
               SM=$n ;;
            0) ;;
            *) echo "  $n's quiesce logged no summary-lock line with rc=0 and a master_self ($smv)" ;;
        esac
    done
    if [ -z "$SM" ]; then
        echo "VACUOUS: no node's quiesce read master_self=1, so the summary page's master is unknown"
        echo "RESULT: VACUOUS label=$LABEL reason=no-summary-master evidence=$OUT"; exit 3
    fi
    if [ "$SM" != "$B" ]; then
        rest=()
        for n in $ALLN; do [ "$n" = "$SM" ] || rest+=("$n"); done
        B=$SM; A=${rest[0]}; C=${rest[1]:-}; DN=${rest[2]:-}
        eval "ASLOT=\$slot_${A//[^A-Za-z0-9_]/_}; BSLOT=\$slot_${B//[^A-Za-z0-9_]/_}"
        CSLOT=""; [ -n "$C" ] && eval "CSLOT=\$slot_${C//[^A-Za-z0-9_]/_}"
        DSLOT=""; [ -n "$DN" ] && eval "DSLOT=\$slot_${DN//[^A-Za-z0-9_]/_}"
    fi
    echo "STAGE identities (B masters the summary page): $A slot $ASLOT (survivor), $B slot $BSLOT (victim)${C:+, $C slot $CSLOT (survivor)}${DN:+, $DN slot $DSLOT (survivor)} at +$(el)s"
fi
# the arm's switches on the survivor (on three nodes on both survivors, since
# either may run the fence), set before anything they act on happens
for sn in $SROLES; do
    snode=$(role_node "$sn")
    for kv in ${LFR_A_PARAMS:-}; do
        k=${kv%%=*}; v=${kv#*=}
        value_now_into pv "$snode" 30 "$OUT/${sn}_param_$k.txt" '^PARAM=' "$sn's $k" \
            "echo $v > /sys/module/mxfs/parameters/$k; echo PARAM=\$(cat /sys/module/mxfs/parameters/$k 2>/dev/null)"
        ck "$sn's $k is $v for this arm" "${pv#PARAM=}" "$v"
    done
done
[ $fails = 0 ] || abort "the arm's switches did not take on the survivors" params
# LFR_FENCE_LOWEST_DELAY_MS=<ms>: every survivor but the one in the lowest slot
# holds B's handed-over death that long before its fence runs (TEST ONLY
# dbg_death_fence_delay_ms, dlm/v5_mount.c, slept before the attempt lease is
# taken), so the lowest surviving slot proves.  The prover is A, so A is also
# B's elected replayer (the lowest live slot), which is the shape a clean
# unmount of A must hand to a re-elected survivor (clean_depart_reelect).
# Which survivor proves is otherwise the race's choice (lapq_rel1: 1 lap of 7).
if [ -n "${LFR_FENCE_LOWEST_DELAY_MS:-}" ]; then
    FLOWN=""; FLOWS=""
    for sn in $SROLES; do
        snode=$(role_node "$sn")
        eval "s=\$slot_${snode//[^A-Za-z0-9_]/_}"
        if [ -z "$FLOWS" ] || [ "$s" -lt "$FLOWS" ]; then FLOWS=$s; FLOWN=$snode; fi
    done
    for sn in $SROLES; do
        snode=$(role_node "$sn")
        [ "$snode" = "$FLOWN" ] && continue
        value_now_into pv "$snode" 30 "$OUT/${sn}_param_dbg_death_fence_delay_ms.txt" '^PARAM=' "$sn's dbg_death_fence_delay_ms" \
            "echo $LFR_FENCE_LOWEST_DELAY_MS > /sys/module/mxfs/parameters/dbg_death_fence_delay_ms; echo PARAM=\$(cat /sys/module/mxfs/parameters/dbg_death_fence_delay_ms 2>/dev/null)"
        ck "$snode's fence waits $LFR_FENCE_LOWEST_DELAY_MS ms (dbg_death_fence_delay_ms), so $FLOWN (slot $FLOWS) proves" "${pv#PARAM=}" "$LFR_FENCE_LOWEST_DELAY_MS"
    done
    echo "STAGE the lowest surviving slot is $FLOWS ($FLOWN); the other survivors' fences wait $LFR_FENCE_LOWEST_DELAY_MS ms at +$(el)s"
    [ $fails = 0 ] || abort "the fence delay did not take on the survivors" params
fi

# ---- 2. B's fsynced files, A's reads and A's own directory
D=$MNT/lfr_$LABEL
measure "$B" 90 "$OUT/B_files.txt" '^FILES_END$' "B's fsynced files" \
    "mkdir -p $D/b && for i in \$(seq $NFILES); do printf 'lfr %s file %s\n' $LABEL \$i > $D/b/f\$i; done; printf 'lfr %s held\n' $LABEL > $D/b/held; sync -f $MNT; cd $D/b && sha256sum f* | sort; echo FILES_END"
grep -a '^[0-9a-f]\{64\}  f' "$OUT/B_files.txt" > "$OUT/B_sums.txt"
ck "B fsynced $NFILES files before the cut" "$(wc -l < "$OUT/B_sums.txt")" "$NFILES"
measure "$A" 60 "$OUT/A_reads.txt" '^READS_END$' "A's reads of B's files and its own directory" \
    "cd $D/b && sha256sum f* | sort > /tmp/lfr_a_sums.txt; cat /tmp/lfr_a_sums.txt; mkdir -p $D/$ADIR && echo before > $D/$ADIR/pre && sync -f $MNT && echo APRE_RC=\$?; echo READS_END"
grep -a '^[0-9a-f]\{64\}  f' "$OUT/A_reads.txt" > "$OUT/A_sums_pre.txt"
ck "A reads B's files with B's sums" "$(cmp -s "$OUT/B_sums.txt" "$OUT/A_sums_pre.txt" && echo same || echo differ)" same
ck "A wrote a file in its own directory before the cut" "$(field "$OUT/A_reads.txt" APRE_RC)" 0
if [ -n "$C" ]; then
    # the third node takes the same shared grants on B's files as A
    measure "$C" 60 "$OUT/C_reads.txt" '^READS_END$' "C's reads of B's files and its own directory" \
        "cd $D/b && sha256sum f* | sort > /tmp/lfr_c_sums.txt; cat /tmp/lfr_c_sums.txt; mkdir -p $D/$CDIR && echo before > $D/$CDIR/pre && sync -f $MNT && echo APRE_RC=\$?; echo READS_END"
    grep -a '^[0-9a-f]\{64\}  f' "$OUT/C_reads.txt" > "$OUT/C_sums_pre.txt"
    ck "C reads B's files with B's sums" "$(cmp -s "$OUT/B_sums.txt" "$OUT/C_sums_pre.txt" && echo same || echo differ)" same
    ck "C wrote a file in its own directory before the cut" "$(field "$OUT/C_reads.txt" APRE_RC)" 0
fi
if [ -n "$DN" ]; then
    # and the fourth node, so that any survivor can be the prover
    measure "$DN" 60 "$OUT/D_reads.txt" '^READS_END$' "D's reads of B's files and its own directory" \
        "cd $D/b && sha256sum f* | sort > /tmp/lfr_d_sums.txt; cat /tmp/lfr_d_sums.txt; mkdir -p $D/$DDIR && echo before > $D/$DDIR/pre && sync -f $MNT && echo APRE_RC=\$?; echo READS_END"
    grep -a '^[0-9a-f]\{64\}  f' "$OUT/D_reads.txt" > "$OUT/D_sums_pre.txt"
    ck "D reads B's files with B's sums" "$(cmp -s "$OUT/B_sums.txt" "$OUT/D_sums_pre.txt" && echo same || echo differ)" same
    ck "D wrote a file in its own directory before the cut" "$(field "$OUT/D_reads.txt" APRE_RC)" 0
fi
# LFR_C_DEPART=1: each survivor's own NFILES files, fsynced before the cut, in
# its own directory (own_dir): which survivor is C is known only after the fence
# With LFR_D_DIRTY_HOLD_S the files are made from the root cgroup (CGROOT): an
# inode's dirty data is written back through the writeback of the cgroup that
# first dirtied it, and an ssh session's cgroup is gone by the time D's writer
# appends, so its writeback is always over its background threshold and writes
# every append ~70 ms after it is made, whatever the dirty expiry (lapq_rel3
# lap 1, D_wbtrace.txt: reason=background on cgroup_ino=6332, age=70-72 ms).
CGROOT=""
[ -n "${LFR_D_DIRTY_HOLD_S:-}" ] && CGROOT="echo \$\$ > /sys/fs/cgroup/cgroup.procs; "
if [ "${LFR_C_DEPART:-0}" = 1 ]; then
    for sn in $SROLES; do
        snode=$(role_node "$sn"); sod=$(own_dir "$(role_dir "$sn")")
        measure "$snode" 60 "$OUT/${sn}_own_files.txt" '^OWNF_END$' "$sn's own files" \
            "${CGROOT}mkdir -p $sod && cd $sod && for i in \$(seq $NFILES); do printf 'lfr %s own %s\n' $LABEL \$i > g\$i; done; sync -f $MNT; echo OWNF_N=\$(ls | grep -c '^g[0-9]*\$'); echo OWNF_END"
        ck "$sn made its $NFILES own files before the cut" "$(field "$OUT/${sn}_own_files.txt" OWNF_N)" "$NFILES"
    done
fi
# LFR_D_STALE=1: every survivor reads the other two's own files, so whichever
# becomes D holds no exclusive grant on its own files when the block's writer
# set is read: the grants its appends after the death take are in no writer set
if [ "${LFR_D_STALE:-0}" = 1 ]; then
    for sn in $SROLES; do
        snode=$(role_node "$sn"); odirs=""
        for on in $SROLES; do [ "$on" = "$sn" ] || odirs="$odirs $(own_dir "$(role_dir "$on")")"; done
        measure "$snode" 60 "$OUT/${sn}_xreads.txt" '^XR_END$' "$sn's reads of the other survivors' own files" \
            "n=0; for od in $odirs; do k=\$(cd \$od && sha256sum g* 2>/dev/null | grep -c .); n=\$((n + k)); done; echo XR_N=\$n; echo XR_END"
        ck "$sn read the other two survivors' own files before the cut" "$(field "$OUT/${sn}_xreads.txt" XR_N)" "$((2 * NFILES))"
    done
fi
# READ KEYS prints 'PR generation=0x<n>' above the keys: that line is not a key
measure "$A" 40 "$OUT/A_pr_before.txt" '^PR_END$' "the PR keys before the cut" \
    "dev=\$(readlink -f $DEVPATH); sg_persist -i -k \$dev > /dev/null 2>&1; sg_persist -i -k \$dev 2>&1 | grep -av 'generation' | grep -aoE '0x[0-9a-fA-F]+' | sort -u; echo PR_END"
KEYS_BEFORE=$(grep -ac '^0x' "$OUT/A_pr_before.txt")
ck "$([ "$NN" = 2 ] && echo both nodes are || echo all $NN nodes are) registered before the cut" "$KEYS_BEFORE" "$NN"
[ $fails = 0 ] || abort "the cluster's state before the cut is not the one this lap needs" files
# B's grant at the cut, the last thing before it: 'held' was never opened on A
# (A's reads glob f*), and B writes it again now, so B holds its grant when it
# dies whichever node masters its page.  The directory's inode is kept too: a
# refusal may come at the lookup when B masters the directory's page.
value_now_into held "$B" 30 "$OUT/B_held.txt" '^HELD_INO=[0-9]+ DIR_INO=[0-9]+$' "B's append to its held file" \
    "echo more >> $D/b/held && sync -f $MNT && echo HELD_INO=\$(stat -c %i $D/b/held) DIR_INO=\$(stat -c %i $D/b)"
HELD_INO=$(field "$OUT/B_held.txt" HELD_INO); DIR_INO=$(field "$OUT/B_held.txt" DIR_INO)
# A walks its own path and B's directory after B's last operation, so at the cut
# it holds a shared grant on every directory it uses.  A grant given up under
# contention before the death is no longer this node's, and on a page the dead
# node mastered it cannot be had again while the recovery is blocked: lapq_rbg1
# laps 3-4 refused A's own create at its parent directory, which A had released
# to B's lookup (P-RBLK-COVERS-DEAD-MASTER ... own=NL).  'held' is listed, never
# opened, so B keeps its grant on it.  LFR_A_WALK=0 leaves the grants to the
# order of the last operations.
if [ "${LFR_A_WALK:-1}" = 1 ]; then
    value_now_into awalk "$A" 30 "$OUT/A_walk.txt" '^AWALK_RC=[0-9]+$' "A's walk of its own path and B's directory" \
        "stat $MNT $D $D/$ADIR $D/$ADIR/pre $D/b > /dev/null && ls $D/b > /dev/null; echo AWALK_RC=\$?"
    ck "A walked its own path and B's directory just before the cut" "$(field "$OUT/A_walk.txt" AWALK_RC)" 0
    if [ -n "$C" ]; then
        value_now_into cwalk "$C" 30 "$OUT/C_walk.txt" '^AWALK_RC=[0-9]+$' "C's walk of its own path and B's directory" \
            "stat $MNT $D $D/$CDIR $D/$CDIR/pre $D/b > /dev/null && ls $D/b > /dev/null; echo AWALK_RC=\$?"
        ck "C walked its own path and B's directory just before the cut" "$(field "$OUT/C_walk.txt" AWALK_RC)" 0
    fi
    if [ -n "$DN" ]; then
        value_now_into dwalk "$DN" 30 "$OUT/D_walk.txt" '^AWALK_RC=[0-9]+$' "D's walk of its own path and B's directory" \
            "stat $MNT $D $D/$DDIR $D/$DDIR/pre $D/b > /dev/null && ls $D/b > /dev/null; echo AWALK_RC=\$?"
        ck "D walked its own path and B's directory just before the cut" "$(field "$OUT/D_walk.txt" AWALK_RC)" 0
    fi
fi

# ---- 3. the silent death
measure "$A" 20 "$OUT/A_mark.txt" '^MARKED$' "the kernel-log mark on $A" "echo $MARK > /dev/kmsg && echo MARKED"
[ -n "$C" ] && measure "$C" 20 "$OUT/C_mark.txt" '^MARKED$' "the kernel-log mark on $C" "echo $MARK > /dev/kmsg && echo MARKED"
[ -n "$DN" ] && measure "$DN" 20 "$OUT/D_mark.txt" '^MARKED$' "the kernel-log mark on $DN" "echo $MARK > /dev/kmsg && echo MARKED"
$VIRSH destroy "$B" > "$OUT/destroy.txt" 2>&1
T_CUT=$(date +%s)
echo "STAGE $B destroyed at +$(el)s"

# ---- 4. the fence's verdict on A
VERDICT_PAT='P238-FENCE-RETIRE-CLASS-UNPROVEN\|P236-FENCE-SEALED\|EXCLUSION PROVED\|P238-FENCE-UNPROVEN'
if [ -z "$C" ]; then
    wait_for_into fenced "$A" "$FENCE_BOUND" "$MARK" "$VERDICT_PAT"
else
    # three nodes: the cluster chooses which survivor fences B, so both are
    # polled; a poll that fails reads as no line, and only the final windows,
    # captured across the boundary, can say that neither logged a verdict
    fenced=timeout; PROVER=""; wi=0
    while [ "$wi" -lt "$FENCE_BOUND" ] && [ -z "$PROVER" ]; do
        for n in "$A" "$C" ${DN:+"$DN"}; do
            vc=$(rs 20 "$n" "dmesg | sed -n \"/$MARK/,\\\$p\" | grep -ac -- '$VERDICT_PAT'" | tr -dc '0-9')
            if [ "${vc:-0}" -ge 1 ] 2>/dev/null; then PROVER=$n; fenced=$wi; break; fi
        done
        [ -n "$PROVER" ] || { sleep 2; wi=$((wi + 2)); }
    done
    if [ -z "$PROVER" ]; then
        window_into "$OUT/A_fence_final.txt" "$A" 20 "$MARK"
        window_into "$OUT/C_fence_final.txt" "$C" 20 "$MARK"
        [ -n "$DN" ] && window_into "$OUT/D_fence_final.txt" "$DN" 20 "$MARK"
        if grep -qa -- "$VERDICT_PAT" "$OUT/A_fence_final.txt"; then PROVER=$A; fenced=$FENCE_BOUND
        elif grep -qa -- "$VERDICT_PAT" "$OUT/C_fence_final.txt"; then PROVER=$C; fenced=$FENCE_BOUND
        elif [ -n "$DN" ] && grep -qa -- "$VERDICT_PAT" "$OUT/D_fence_final.txt"; then PROVER=$DN; fenced=$FENCE_BOUND
        fi
    fi
    # rename: from here on A is the survivor that ran the fence; each role's
    # files before the fence go with its name
    swap_role_files() {
        local f
        for f in reads sums_pre walk mark own_files xreads $(for kv in ${LFR_A_PARAMS:-}; do echo "param_${kv%%=*}"; done); do
            [ -f "$OUT/${1}_$f.txt" ] && mv "$OUT/${1}_$f.txt" "$OUT/swap_$f.txt"
            [ -f "$OUT/${2}_$f.txt" ] && mv "$OUT/${2}_$f.txt" "$OUT/${1}_$f.txt"
            [ -f "$OUT/swap_$f.txt" ] && mv "$OUT/swap_$f.txt" "$OUT/${2}_$f.txt"
        done
    }
    if [ "$PROVER" = "$C" ]; then
        t=$A; A=$C; C=$t
        t=$ASLOT; ASLOT=$CSLOT; CSLOT=$t
        t=$ADIR; ADIR=$CDIR; CDIR=$t
        swap_role_files A C
    elif [ -n "$DN" ] && [ "$PROVER" = "$DN" ]; then
        t=$A; A=$DN; DN=$t
        t=$ASLOT; ASLOT=$DSLOT; DSLOT=$t
        t=$ADIR; ADIR=$DDIR; DDIR=$t
        swap_role_files A D
    fi
    [ -n "$PROVER" ] && echo "STAGE the fence ran on $A (prover, slot $ASLOT); $C (slot $CSLOT)$([ -n "$DN" ] && echo " and $DN (slot $DSLOT) are the survivors" || echo " is the survivor") that did not run it at +$(el)s"
fi
echo "STAGE a fence verdict on $A after ${fenced}s (bound ${FENCE_BOUND}s) at +$(el)s"
[ "$fenced" != timeout ] || { window_into "$OUT/A_fence.txt" "$A" 60 "$MARK"; abort "no fence verdict on $A${C:+ or $C} within ${FENCE_BOUND}s of the death (window kept: $OUT/A_fence.txt)" fence; }
sleep 3   # the verdict's own trailing lines (the retire-class block, the slice state)
window_into "$OUT/A_fence.txt" "$A" 60 "$MARK"
cls() { grep -a 'P-RETIRE-CLASS' "$OUT/A_fence.txt" | grep -a "phase=$1 "; }
FENCEMODE=${LFR_FENCE:-class}
ckge "the class was read before the PREEMPT AND ABORT (pa-pre)"   "$(cls pa-pre | grep -ac .)" 1
ck   "and every pa-pre read said UNPROVEN"                         "$(cls pa-pre | grep -avc 'verdict=UNPROVEN ')" 0
ckge "and named the LIO evidence (lio=1)"                          "$(cls pa-pre | grep -ac ' lio=1 ')" 1
case "$FENCEMODE" in
class)
    # the operation's outcome is established (B's registration gone, verified)
    # and the target states no retirement class: kind 34
    ckge "the class was read again after it (pa-post)"                "$(cls pa-post | grep -ac .)" 1
    ck   "and every pa-post read said UNPROVEN"                        "$(cls pa-post | grep -avc 'verdict=UNPROVEN ')" 0
    if [ "$PRCAP_GRADED" = 1 ]; then
        # LIO's PR emulation by its compiled-in REPORT CAPABILITIES answer, on every
        # path of both reads: the evidence a renamed unit still carries
        ckge "every path answered REPORT CAPABILITIES as LIO's PR emulation (liopr=1)" "$( (cls pa-pre; cls pa-post) | grep -aoE ':liopr=1' | grep -ac .)" 2
        ck   "and no path answered otherwise (liopr=0)"                    "$( (cls pa-pre; cls pa-post) | grep -aoE ':liopr=0' | grep -ac .)" 0
    fi
    if [ -n "$IDENT" ]; then
        ckge "the class lines name the renamed unit ($IV/$IM) on its paths" "$( (cls pa-pre; cls pa-post) | grep -aoF ":$IV/$IM:" | grep -ac .)" 2
        ck   "and none names LIO's shipped vendor (LIO-ORG)"            "$( (cls pa-pre; cls pa-post) | grep -aoF ':LIO-ORG/' | grep -ac .)" 0
    fi
    ckge "the fence logged its non-certifying verdict (P-PR-FENCE-CLASS-UNPROVEN)" "$(cnt "$OUT/A_fence.txt" 'P-PR-FENCE-CLASS-UNPROVEN')" 1
    ckge "recovery was blocked as RETIRE_CLASS_UNPROVEN for B's slot" \
         "$(grep -a 'P238-FENCE-RETIRE-CLASS-UNPROVEN' "$OUT/A_fence.txt" | grep -ac "slot=$BSLOT ")" 1
    ;;
ambiguous)
    # pr_fence_submit_inject=5 (LFR_A_PARAMS): the PREEMPT AND ABORT completes at
    # the target and B's key is really consumed, but its response is replaced
    # with a transport timeout, so the outcome is never established and there
    # is no read after it: the ambiguous verdict, not kind 34
    if [ "$PRCAP_GRADED" = 1 ]; then
        ckge "the path answered REPORT CAPABILITIES as LIO's PR emulation (liopr=1)" "$(cls pa-pre | grep -aoE ':liopr=1' | grep -ac .)" 1
        ck   "and no path answered otherwise (liopr=0)"                    "$(cls pa-pre | grep -aoE ':liopr=0' | grep -ac .)" 0
    fi
    ckge "the injection acted on a PREEMPT AND ABORT that completed (P-PR-FENCE-INJECT mode=5)" "$(cnt "$OUT/A_fence.txt" 'P-PR-FENCE-INJECT mode=5 lostresp')" 1
    ckge "recovery was blocked as an unestablished outcome for B's slot (P238-FENCE-UNPROVEN command_may_have_run=YES)" \
         "$(grep -a 'P238-FENCE-UNPROVEN ' "$OUT/A_fence.txt" | grep -a "slot=$BSLOT " | grep -ac 'command_may_have_run=YES')" 1
    ck   "and not as kind 34 (no P238-FENCE-RETIRE-CLASS-UNPROVEN)" "$(cnt "$OUT/A_fence.txt" 'P238-FENCE-RETIRE-CLASS-UNPROVEN')" 0
    ;;
*)
    abort "LFR_FENCE=$FENCEMODE: expected class or ambiguous" fence
    ;;
esac
ck   "no certificate: no 'EXCLUSION PROVED'"                       "$(cnt "$OUT/A_fence.txt" 'EXCLUSION PROVED')" 0
ck   "no certificate sealed (P236-FENCE-SEALED)"                   "$(cnt "$OUT/A_fence.txt" 'P236-FENCE-SEALED')" 0
ck   "B's slice was not recovered (P163-RECOVERY-COMPLETE)"        "$(cnt "$OUT/A_fence.txt" 'P163-RECOVERY-COMPLETE')" 0
# A's own withdrawal or shutdown, by the module's tags for it (P163-WITHDRAW-SEEN,
# a node seeing a peer's withdraw, is not one)
ck   "A did not shut down or withdraw" \
     "$(grep -ac 'Shutting down filesystem\|xfs_do_force_shutdown\|P290-AUTH-CLOSED\|P290-AUTH-WITHDRAW\|P277-FENCED-SELF-WITHDRAW\|P-TCP-MINORITY-WITHDRAW\|mxfs: P-WITHDRAW ' "$OUT/A_fence.txt")" 0
echo "FINDING fence pa-pre=[$(cls pa-pre | head -1 | grep -ao 'need=[^ ]* caps=[^ ]* npaths=[^ ]* lio=[^ ]* unread=[^ ]* mismatch=[^ ]*\|paths=\[[^]]*\]' | tr '\n' ' ')] verdict_line=[$(grep -a 'P238-FENCE-RETIRE-CLASS-UNPROVEN\|P238-FENCE-UNPROVEN ' "$OUT/A_fence.txt" | head -1 | grep -aoE 'P238-FENCE-(RETIRE-CLASS-)?UNPROVEN slot=[^ ]* node=[^ ]* epoch=[^ ]*( kind=[^ ]*)? phase=[^ ]*( command_may_have_run=[^ ]*)? rc=[^ ]*')] waited=${fenced}s"

# ---- 5. the PR table: B excluded, A still registered
measure "$A" 40 "$OUT/A_pr_after.txt" '^PR_END$' "the PR keys after the fence" \
    "dev=\$(readlink -f $DEVPATH); sg_persist -i -k \$dev > /dev/null 2>&1; sg_persist -i -k \$dev 2>&1 | grep -av 'generation' | grep -aoE '0x[0-9a-fA-F]+' | sort -u; echo PR_END"
if [ "$NN" = 2 ]; then
    ck "one registration is left after the fence" "$(grep -ac '^0x' "$OUT/A_pr_after.txt")" 1
    ck "and it is one of the two registered before (A's)" \
       "$(grep -a '^0x' "$OUT/A_pr_after.txt" | while read -r k; do grep -qxF "$k" "$OUT/A_pr_before.txt" && echo kept; done | head -1)" kept
else
    ck "$((NN - 1)) registrations are left after the fence (the survivors')" "$(grep -ac '^0x' "$OUT/A_pr_after.txt")" "$((NN - 1))"
    ck "and each was registered before the cut" \
       "$(grep -a '^0x' "$OUT/A_pr_after.txt" | while read -r k; do grep -qxF "$k" "$OUT/A_pr_before.txt" && echo kept; done | grep -ac kept)" "$((NN - 1))"
fi

# ---- 6. A on B's grant (must fail fast, with EIO) and on its own (must work)
measure "$A" $((OP_BOUND + 10)) "$OUT/A_op_b.txt" '^OPB_END$' "A's write to the file B held at the cut" \
    "s=\$(date +%s%N); timeout $OP_BOUND sh -c 'echo after >> $D/b/held' 2>/tmp/lfr_opb.err; rc=\$?; e=\$(date +%s%N); echo OPB_RC=\$rc OPB_MS=\$(( (e-s)/1000000 )); echo OPB_ERR=\$(tr ' ' '_' < /tmp/lfr_opb.err | head -c 160); echo OPB_END"
OPB_RC=$(field "$OUT/A_op_b.txt" OPB_RC); OPB_MS=$(field "$OUT/A_op_b.txt" OPB_MS); OPB_ERR=$(field "$OUT/A_op_b.txt" OPB_ERR)
# the timeout's kill (124) is not a refusal: before lapq_rfb2 it passed this
# check, and lapq_rfb1 lines 1-2 graded a write that had been granted as refused
ck "A's write to the file B held at the cut was refused (B's grant is blocked)" "$(case "$OPB_RC" in 0) echo accepted;; 124) echo stalled;; *) echo refused;; esac)" refused
ck "and it failed fast rather than stalling (rc is not the ${OP_BOUND}s timeout's 124)" "$([ "$OPB_RC" != 124 ] && echo fast || echo stalled)" fast
ck "and with EIO (Input/output error)" "$(case "$OPB_ERR" in *Input/output_error*) echo EIO;; *) echo other;; esac)" EIO
measure "$A" 60 "$OUT/A_op_own.txt" '^OPA_END$' "A's new file in its own directory" \
    "s=\$(date +%s%N); printf 'lfr %s own\n' $LABEL > $D/$ADIR/post && sync -f $MNT && cat $D/$ADIR/post > /dev/null; rc=\$?; e=\$(date +%s%N); echo OPA_RC=\$rc OPA_MS=\$(( (e-s)/1000000 )); echo OPA_END"
ck "A wrote, fsynced and read a new file in its own directory after the fence" "$(field "$OUT/A_op_own.txt" OPA_RC)" 0
# A's reads of B's files after the death and before B returns: its shared grants
# on them, from its reads before the cut, still serve.  Every error is kept, the
# directory's lookup and listing included: a name the listing lost reads as a
# missing sum, not as an error (lapq_rbg1 lap 1 read 24 of 32 after the return
# and kept no error at all).
measure "$A" 60 "$OUT/A_reads_dead.txt" '^RDEAD_END$' "A's reads of B's files after the death" \
    "cd $D/b 2>/tmp/lfr_rdead.err && { ls | grep -c '^f' | sed 's/^/RDEAD_LISTED=/'; sha256sum f* 2>>/tmp/lfr_rdead.err | sort; }; echo RDEAD_ERR=\$(tr ' \n' '_;' < /tmp/lfr_rdead.err | head -c 400); echo RDEAD_END"
grep -a '^[0-9a-f]\{64\}  f' "$OUT/A_reads_dead.txt" > "$OUT/A_sums_dead.txt"
ck "A reads B's $NFILES files after the death, before B returns, with B's sums" \
   "$(cmp -s "$OUT/B_sums.txt" "$OUT/A_sums_dead.txt" && echo same || echo differ)" same
echo "FINDING reads after the death: listed=$(field "$OUT/A_reads_dead.txt" RDEAD_LISTED) sums=$(wc -l < "$OUT/A_sums_dead.txt") err=$(field "$OUT/A_reads_dead.txt" RDEAD_ERR)"
# A create in B's directory needs that directory's EXCLUSIVE grant.  A holds it
# shared at most (its reads of B's files), and B held it at the cut, so the
# grant cannot be had while B's recovery is blocked: the create must be
# refused, fast and with EIO, and A must log no transaction that went ahead
# without the exclusive grant (P234-LOG-NOEX).  An entry gate that lets A's
# shared grant through must leave the refusal to the acquire and the
# transaction's backstop (rblk_backstop_needs_write).
measure "$A" $((OP_BOUND + 10)) "$OUT/A_op_bdir.txt" '^OPD_END$' "A's create in B's directory" \
    "s=\$(date +%s%N); timeout $OP_BOUND sh -c 'echo fromA > $D/b/newA' 2>/tmp/lfr_opd.err; rc=\$?; e=\$(date +%s%N); echo OPD_RC=\$rc OPD_MS=\$(( (e-s)/1000000 )); echo OPD_ERR=\$(tr ' ' '_' < /tmp/lfr_opd.err | head -c 160); echo OPD_END"
OPD_RC=$(field "$OUT/A_op_bdir.txt" OPD_RC); OPD_ERR=$(field "$OUT/A_op_bdir.txt" OPD_ERR)
ck "A's create in B's directory was refused (its exclusive grant is blocked)" "$(case "$OPD_RC" in 0) echo accepted;; 124) echo stalled;; *) echo refused;; esac)" refused
ck "and with EIO (Input/output error)" "$(case "$OPD_ERR" in *Input/output_error*) echo EIO;; *) echo other;; esac)" EIO
echo "FINDING ops: held rc=$OPB_RC ms=$OPB_MS err=$OPB_ERR; own file rc=$(field "$OUT/A_op_own.txt" OPA_RC) ms=$(field "$OUT/A_op_own.txt" OPA_MS); create in B's dir rc=$OPD_RC ms=$(field "$OUT/A_op_bdir.txt" OPD_MS) err=$OPD_ERR at +$(el)s"
# which gate refused, and on which inode, by the kernel's own lines: every
# refused inode is listed, because a refusal can come above the file (lapq_rfb2:
# all three lines refused at the root directory, ino 128, whose ledger page the
# dead node mastered, which held's and its directory's inodes never showed)
window_into "$OUT/A_op_win.txt" "$A" 30 "$MARK"
ck "A logged no transaction without the exclusive grant (P234-LOG-NOEX)" "$(cnt "$OUT/A_op_win.txt" 'P234-LOG-NOEX')" 0
echo "FINDING refusals on A: held ino=$HELD_INO dir ino=$DIR_INO lines=[$(grep -aoE "(P-RBLK-COVERS-DEAD-(HOLDER|MASTER) type=1|P-RBLK-DEAD-MASTER-OWN-GRANT type=1|P-RBLK-DEAD-HOLDER-READ-ONLY type=1|P240-RBLK-REFUSE|P240-RBLK-NSOP-REFUSE op=[a-z]+|P240-QUAR-NSOP-REFUSE op=[a-z]+) ino=[0-9]+ " "$OUT/A_op_win.txt" | sed 's/ type=1//' | sort | uniq -c | tr -s ' ' | tr '\n' ';')]"

# c_expect <tag>: the sums C's reads must match.  After the return A appends
# 'after' to f1 (the return phase, before C's reads), and that write goes
# through whenever A can have the exclusive grant: f1's page mastered by a live
# node and B holding no grant on f1 at the death.  lapq_tnp1 lap 1 graded C's
# read of f1 after the return as a wrong sum while it was f1 with A's append
# (ARET_WRITE_RC=0).  So: rc 0, f1 must carry the append; 1 or 2 (refused) or no
# write taken (A gone), f1 must be B's; anything else (the write timed out), it
# may be either.
c_expect() {
    local tag=$1 rc app
    cp "$OUT/B_sums.txt" "$OUT/C_expect_$tag.txt"
    [ "$tag" = ret ] && [ -f "$OUT/A_after_return.txt" ] || return 0
    rc=$(field "$OUT/A_after_return.txt" ARET_WRITE_RC)
    app="$(printf 'lfr %s file 1\nafter\n' "$LABEL" | sha256sum | cut -d' ' -f1)  f1"
    case "$rc" in
    0) { grep -av '  f1$' "$OUT/B_sums.txt"; echo "$app"; } > "$OUT/C_expect_$tag.txt" ;;
    ''|1|2) ;;
    *) echo "$app" >> "$OUT/C_expect_$tag.txt" ;;
    esac
    sort -o "$OUT/C_expect_$tag.txt" "$OUT/C_expect_$tag.txt"
    echo "FINDING C's expected sums $tag: A's append to f1 after the return rc=${rc:-none}"
}

# c_reads <tag> <what>: on three nodes, the survivor that did not run the fence
# reads B's files, every error kept (the same command as A's reads after the
# death), and its kernel log from the mark is taken; graded by LFR_C_EXPECT
c_reads() {
    local tag=$1 what=$2 got listed nerr wrong
    measure "$C" 60 "$OUT/C_reads_$tag.txt" '^RDEAD_END$' "C's reads of B's files $what" \
        "cd $D/b 2>/tmp/lfr_c_$tag.err && { ls | grep -c '^f' | sed 's/^/RDEAD_LISTED=/'; sha256sum f* 2>>/tmp/lfr_c_$tag.err | sort; }; echo RDEAD_EIO=\$(grep -c 'Input/output error' /tmp/lfr_c_$tag.err); echo RDEAD_ERRS=\$(grep -c . /tmp/lfr_c_$tag.err); echo RDEAD_ERR=\$(tr ' \n' '_;' < /tmp/lfr_c_$tag.err | head -c 400); echo RDEAD_END"
    grep -a '^[0-9a-f]\{64\}  f' "$OUT/C_reads_$tag.txt" > "$OUT/C_sums_$tag.txt"
    window_into "$OUT/C_win_$tag.txt" "$C" 60 "$MARK"
    got=$(wc -l < "$OUT/C_sums_$tag.txt"); listed=$(field "$OUT/C_reads_$tag.txt" RDEAD_LISTED)
    nerr=$(field "$OUT/C_reads_$tag.txt" RDEAD_EIO)
    c_expect "$tag"
    # every sum C did read must be B's (f1 with A's append once it went
    # through): a missing file is the refusal, a wrong byte is corruption
    # whatever LFR_C_EXPECT says
    wrong=$(grep -avxFf "$OUT/C_expect_$tag.txt" "$OUT/C_sums_$tag.txt" | grep -ac .)
    ck "every file C read $what has B's sum" "$wrong" 0
    case "${LFR_C_EXPECT:-}" in
    all)
        ck "C reads B's $NFILES files $what, with B's sums" "$([ "$got" -eq "$NFILES" ] && [ "$wrong" -eq 0 ] && echo same || echo differ)" same ;;
    refused)
        ck "C reads fewer than B's $NFILES files $what (its reads of B's mastered pages are refused)" "$([ "$got" -lt "$NFILES" ] && echo fewer || echo all)" fewer
        ck "and every file it did not read failed with EIO" "${nerr:-0}" "$((NFILES - got))" ;;
    esac
    echo "FINDING C $what: listed=$listed sums=$got eio=$nerr errors=$(field "$OUT/C_reads_$tag.txt" RDEAD_ERRS) refusals=[$(grep -aoE "(P-RBLK-COVERS-DEAD-(HOLDER|MASTER) type=1|P-RBLK-DEAD-MASTER-OWN-GRANT type=1|P-RBLK-SHADOW-(MADE|GATE) type=1) ino=[0-9]+" "$OUT/C_win_$tag.txt" | sed 's/ type=1//' | awk '{print $1}' | sort | uniq -c | tr -s ' ' | tr '\n' ';')] adopted=$(cnt "$OUT/C_win_$tag.txt" 'P238-FENCE-BLOCKED-ADOPTED') verdict_lines=$(cnt "$OUT/C_win_$tag.txt" "$VERDICT_PAT")"
}
[ -n "$C" ] && c_reads dead "after the death, before B returns"

# LFR_C_SEAL_PROBE=<hold_ms> (three nodes;
# D-READ-ONLY-SHADOW-GRANTS-UNKNOWN-TO-THE-NEW-MASTER-AFTER-A-LIFT-AT-3-NODES): C
# seals the blocked victim on its own (TEST ONLY dbg_rblk_seal_probe_ms) with the
# call a prover's OWNER_SEAL makes on every member before the collect and the
# takeover a lifted block leads to, holds the seal, reads B's files inside the
# hold, and again once the probe has undone the seal.  On LIO no recovery reaches
# that barrier, so this is the lap's only way to it.  LFR_C_SEAL_EXPECT grades:
#   giveback: the seal answered 0 after giving back every read-only grant C held
#     for B (P-RBLK-SEAL-GIVEBACK), C's reads inside the hold are refused on the
#     files B masters (fewer than NFILES, every one missing an EIO, and a
#     shadow=sealed refusal logged), and after the unseal C reads all NFILES;
#   kept: the control (rblk_seal_giveback=0): no give-back, and C reads all
#     NFILES inside the hold (its read-only grants outlived the seal).
# With LFR_C_SEAL_READER=1 C's hold reader is reading one of B's files that B
# masters when the seal comes, so the give-back has a grant to act on: giveback
# also grades that grant released as revoked before P-RBLK-SEAL-GIVEBACK (had >=
# 1) and the reader's next read refused with EIO; kept, that the reader read on
# through the hold.
# Every seal line is read from this lap's mark on: C is not rebooted between
# laps and its log keeps an earlier lap's seal lines (lapq_ssg1 lap 4 counted two
# earlier unseal lines as its own and took its reads 'after the unseal' inside
# the seal).
if [ -n "$C" ] && [ "${LFR_C_SEAL_PROBE:-0}" -gt 0 ]; then
    RDF=""; RDINO=""; RDPID=""; RDOUT=/tmp/lfr_hold_$LABEL.out
    if [ "${LFR_C_SEAL_READER:-0}" = 1 ]; then
        # a file B masters: one C made a read-only grant for in its reads after
        # the death, named from the directory's own entries (ls -i reads no file)
        measure "$C" 30 "$OUT/C_b_inodes.txt" '^LSI_END$' "the inode numbers of B's files on $C" \
            "cd $D/b && ls -i | awk '{print \"LSI\", \$1, \$2}'; echo LSI_END"
        for ino in $(grep -aoE 'P-RBLK-SHADOW-MADE type=1 ino=[0-9]+' "$OUT/C_win_dead.txt" | grep -aoE '[0-9]+$' | awk '!seen[$0]++'); do
            RDF=$(awk -v i="$ino" '$1 == "LSI" && $2 == i && $3 ~ /^f[0-9]+$/ {print $3; exit}' "$OUT/C_b_inodes.txt")
            [ -n "$RDF" ] && { RDINO=$ino; break; }
        done
        [ -n "$RDF" ] || abort "none of B's files carries one of C's read-only grants after the death (P-RBLK-SHADOW-MADE in C_win_dead.txt), so the reader has no file B masters to hold" reader
        RD_B64=$(base64 -w0 "$REPO/tests/lib/lfr_hold_reader.py")
        RDNODE=$C
        # a read every 200 ms: the file held open keeps its grant (only a last
        # close drives the release), and every read of it logs a line at the
        # entry gate, so reads back to back would bury the mark; its own limit
        # (the hold + 120 s) ends it if nothing else does
        measure "$C" 20 "$OUT/C_reader_start.txt" '^READER_STARTED pid=[0-9]+$' "the hold reader on $C" \
            "rm -f $RDSTOP $RDOUT; nohup python3 -c \"\$(echo $RD_B64 | base64 -d)\" $D/b/$RDF $RDSTOP $(( LFR_C_SEAL_PROBE / 1000 + 120 )) 200 > $RDOUT 2>&1 < /dev/null & echo READER_STARTED pid=\$!"
        RDPID=$(grep -aoE '^READER_STARTED pid=[0-9]+$' "$OUT/C_reader_start.txt" | cut -d= -f2)
        # it must hold the grant when the seal is armed: its START line, 1 s
        # of reads, and since its BEGIN line either a read answered at the
        # entry gate from this node's own PR grant on its file
        # (P-RBLK-DEAD-MASTER-OWN-GRANT own=PR, one per read) or more of its
        # file's read-only grants made than released.  The grant may predate
        # the reader: the ls -i above stats every file, and a stat's grant has
        # no close to release it (lapq_ssg2 laps 1-2: made before BEGIN, 55
        # and 59 own=PR reads before the seal)
        value_now_into rds "$C" 20 "$OUT/C_reader_up.txt" '^RDUP=' "the hold reader's START line on $C" \
            "for i in \$(seq 40); do n=\$(grep -ac '^LFR-HOLD-READER START ino=$RDINO ' $RDOUT 2>/dev/null); [ \"\${n:-0}\" -gt 0 ] && break; sleep 0.25; done; sleep 1; w=\$(dmesg | awk -v b='LFR-HOLD-READER BEGIN file=$D/b/$RDF' 'index(\$0, b) {f = 1} f'); echo RDUP=\${n:-0} END=\$(grep -ac '^LFR-HOLD-READER END' $RDOUT 2>/dev/null) MADE=\$(echo \"\$w\" | grep -ac 'P-RBLK-SHADOW-MADE type=1 ino=$RDINO ') REL=\$(echo \"\$w\" | grep -ac 'P-RBLK-SHADOW-RELEASE type=1 ino=$RDINO ') OWNPR=\$(echo \"\$w\" | grep -ac 'P-RBLK-DEAD-MASTER-OWN-GRANT type=1 ino=$RDINO .*own=PR')"
        echo "STAGE C's hold reader on B's $RDF (ino $RDINO, a file B masters), pid $RDPID: $rds at +$(el)s"
        ck "C's hold reader started on B's $RDF" "$(echo "$rds" | grep -aoE 'RDUP=[0-9]+' | cut -d= -f2)" 1
        ck "and is still reading before the seal" "$(echo "$rds" | grep -aoE 'END=[0-9]+' | cut -d= -f2)" 0
        rd_made=$(echo "$rds" | grep -aoE 'MADE=[0-9]+' | cut -d= -f2); rd_rel=$(echo "$rds" | grep -aoE 'REL=[0-9]+' | cut -d= -f2)
        rd_own=$(echo "$rds" | grep -aoE 'OWNPR=[0-9]+' | cut -d= -f2)
        ck "and holds a read-only grant for its file as the seal is armed (own=PR reads $rd_own, made $rd_made, released $rd_rel)" "$({ [ "${rd_own:-0}" -gt 0 ] || [ "${rd_made:-0}" -gt "${rd_rel:-0}" ]; } && echo held || echo none)" held
    fi
    measure "$C" 20 "$OUT/C_seal_arm.txt" '^ARMED$' "C's seal probe armed" \
        "echo $LFR_C_SEAL_PROBE > /sys/module/mxfs/parameters/dbg_rblk_seal_probe_ms && echo ARMED"
    # the PR worker takes it within a second; the seal's own wait is 3 s at most
    value_now_into spl "$C" 20 "$OUT/C_seal_seen.txt" '^SEAL=' "C's P-RBLK-SEAL-PROBE line for B's slot" \
        "for i in \$(seq 40); do w=\$(dmesg | sed -n '/$MARK/,\$p'); l=\$(echo \"\$w\" | grep -a 'P-RBLK-SEAL-PROBE slot=$BSLOT ' | tail -1); [ -n \"\$l\" ] && break; sleep 0.25; done; echo SEAL=\$(echo \"\$l\" | grep -ao ' rc=-\\?[0-9]*' | tr -d ' ') GB=\$(echo \"\$w\" | grep -ac 'P-RBLK-SEAL-GIVEBACK ') BUSY=\$(echo \"\$w\" | grep -ac 'P-RBLK-SEAL-GIVEBACK-BUSY ') HAD=\$(echo \"\$w\" | grep -a 'P-RBLK-SEAL-GIVEBACK ' | grep -ao ' had=[0-9]*' | tail -1 | cut -d= -f2)"
    echo "STAGE C sealed B (TEST ONLY): $spl at +$(el)s"
    case ${LFR_C_SEAL_EXPECT:-} in
        giveback)
            ck "C's seal of B answered 0" "$(echo "$spl" | grep -aoE 'SEAL=rc=-?[0-9]+' | cut -d= -f3)" 0
            ckge "C gave back its read-only grants for B before the seal answered (P-RBLK-SEAL-GIVEBACK)" "$(echo "$spl" | grep -aoE 'GB=[0-9]+' | cut -d= -f2)" 1
            LFR_C_EXPECT=refused c_reads seal "inside C's seal of B"
            ckge "a read inside the seal was refused as shadow=sealed" "$(cnt "$OUT/C_win_seal.txt" 'shadow=sealed')" 1 ;;
        kept)
            ck "C's seal of B answered 0" "$(echo "$spl" | grep -aoE 'SEAL=rc=-?[0-9]+' | cut -d= -f3)" 0
            ck "and gave nothing back (the control)" "$(echo "$spl" | grep -aoE 'GB=[0-9]+' | cut -d= -f2)" 0
            LFR_C_EXPECT=all c_reads seal "inside C's seal of B" ;;
        *)
            c_reads seal "inside C's seal of B" ;;
    esac
    if [ -n "$RDF" ]; then
        # the reader's lines and the seal's, by their order in C's log
        lno() { grep -anE -- "$1" "$OUT/C_win_seal.txt" | head -1 | cut -d: -f1; }
        l_start=$(lno "LFR-HOLD-READER START ino=$RDINO "); l_probe=$(lno "P-RBLK-SEAL-PROBE slot=$BSLOT ")
        l_rel=$(lno "P-RBLK-SHADOW-RELEASE type=1 ino=$RDINO .*revoked=1"); l_gb=$(lno 'P-RBLK-SEAL-GIVEBACK ')
        l_err=$(lno "LFR-HOLD-READER ERR ino=$RDINO ")
        rd_errno=$(grep -aoE "LFR-HOLD-READER ERR ino=$RDINO errno=[0-9]+" "$OUT/C_win_seal.txt" | head -1 | grep -aoE '[0-9]+$')
        echo "FINDING C's hold reader around the seal (lines in C_win_seal.txt): start=${l_start:-none} released_revoked=${l_rel:-none} giveback=${l_gb:-none} had=$(echo "$spl" | grep -aoE 'HAD=[0-9]*' | cut -d= -f2) reader_err=${l_err:-none} errno=${rd_errno:-none} probe_line=${l_probe:-none}"
        case ${LFR_C_SEAL_EXPECT:-} in
            giveback)
                ckge "C's seal found the reader's read-only grant to give back (P-RBLK-SEAL-GIVEBACK had)" "$(echo "$spl" | grep -aoE 'HAD=[0-9]*' | cut -d= -f2)" 1
                ck "the reader's grant was released as revoked before the give-back line" "$([ -n "$l_rel" ] && [ -n "$l_gb" ] && [ "$l_rel" -lt "$l_gb" ] && echo before || echo "rel=${l_rel:-none} gb=${l_gb:-none}")" before
                ck "the reader was reading before that release" "$([ -n "$l_start" ] && [ -n "$l_rel" ] && [ "$l_start" -lt "$l_rel" ] && echo before || echo "start=${l_start:-none} rel=${l_rel:-none}")" before
                ck "and its next read after the release was refused" "$([ -n "$l_err" ] && [ -n "$l_rel" ] && [ "$l_err" -gt "$l_rel" ] && echo after || echo "err=${l_err:-none} rel=${l_rel:-none}")" after
                ck "with EIO" "${rd_errno:-none}" 5 ;;
            kept)
                ck "the reader's grant was not released as revoked (the control)" "$(cnt "$OUT/C_win_seal.txt" "P-RBLK-SHADOW-RELEASE type=1 ino=$RDINO .*revoked=1")" 0
                ck "and no read of the reader's was refused inside the hold" "${l_err:-none}" none ;;
        esac
    fi
    value_now_into upl "$C" $(( LFR_C_SEAL_PROBE / 1000 + 15 )) "$OUT/C_seal_undone.txt" '^UNSEAL=' "C's P-RBLK-SEAL-PROBE-UNSEAL line" \
        "for i in \$(seq $(( (LFR_C_SEAL_PROBE / 1000 + 12) * 4 ))); do n=\$(dmesg | sed -n '/$MARK/,\$p' | grep -ac 'P-RBLK-SEAL-PROBE-UNSEAL slot=$BSLOT '); [ \"\$n\" -gt 0 ] && break; sleep 0.25; done; echo UNSEAL=\$n"
    ckge "the probe undid C's seal of B" "$(echo "$upl" | grep -aoE 'UNSEAL=[0-9]+' | cut -d= -f2)" 1
    if [ -n "$RDF" ]; then
        # stopped now in either arm (on giveback it ended at the refused read);
        # one that does not end is killed, so C can unmount, and fails
        value_now_into rde "$C" 20 "$OUT/C_reader_end.txt" '^RDEND ' "the hold reader's END line on $C" \
            "touch $RDSTOP; for i in \$(seq 40); do grep -aq '^LFR-HOLD-READER END' $RDOUT 2>/dev/null && break; sleep 0.25; done; k=0; grep -aq '^LFR-HOLD-READER END' $RDOUT 2>/dev/null || { kill $RDPID 2>/dev/null; k=1; }; cat $RDOUT; echo RDEND why=\$(grep -a '^LFR-HOLD-READER END' $RDOUT | grep -ao 'why=[a-z]*' | cut -d= -f2) err=\$(grep -ac '^LFR-HOLD-READER ERR' $RDOUT) killed=\$k"
        RDNODE=""
        echo "FINDING C's hold reader at the end: $rde $(grep -a '^LFR-HOLD-READER END' "$OUT/C_reader_end.txt" | cut -c1-120)"
        ck "C's hold reader ended on its own" "$(echo "$rde" | grep -aoE 'killed=[0-9]+' | cut -d= -f2)" 0
        case ${LFR_C_SEAL_EXPECT:-} in
            giveback) ck "it ended at its refused read" "$(echo "$rde" | grep -aoE 'why=[a-z]*' | cut -d= -f2)" error ;;
            kept) ck "it read until it was stopped, never refused" "$(echo "$rde" | grep -aoE 'why=[a-z]*' | cut -d= -f2) err=$(echo "$rde" | grep -aoE 'err=[0-9]+' | cut -d= -f2)" "stop err=0" ;;
        esac
    fi
    LFR_C_EXPECT=all c_reads unseal "after C's seal of B was undone"
fi

# LFR_C_DEPART=1: C appends a line to each of its own files and fsyncs it
# (tests/lib/lfr_own_writer.py), once after the death and once after A's
# departure.  c_own <tag> <what>: the files it wrote land, sorted, in
# C_own_<tag>_ok.txt.  own_status <tag> <name>: ok, none (it stopped before the
# line could be in the file: at the open or the write) or maybe (at the fsync or
# the close, after the write).
OWN_B64=""
c_own() {
    local tag=$1 what=$2
    [ -n "$OWN_B64" ] || OWN_B64=$(base64 -w0 "$REPO/tests/lib/lfr_own_writer.py")
    measure "$C" 90 "$OUT/C_own_$tag.txt" '^OWN-END ' "C's writes to its own files $what" \
        "python3 -c \"\$(echo $OWN_B64 | base64 -d)\" append $(own_dir "$CDIR") g $NFILES lfr-$LABEL-$tag $OP_BOUND"
    grep -aoE '^OWN g[0-9]+ rc=0 ' "$OUT/C_own_$tag.txt" | awk '{print $2}' | sort > "$OUT/C_own_${tag}_ok.txt"
    echo "FINDING C's writes to its own files $what: $(grep -a '^OWN-END ' "$OUT/C_own_$tag.txt" | cut -c1-120) refused=[$(grep -aE '^OWN g[0-9]+ rc=[1-9]' "$OUT/C_own_$tag.txt" | awk '{print $3, $4}' | sort | uniq -c | tr -s ' ' | tr '\n' ';')] slowest_ms=$(grep -aoE '^OWN g[0-9]+ .* ms=[0-9]+' "$OUT/C_own_$tag.txt" | grep -aoE '[0-9]+$' | sort -n | tail -1)"
}
own_status() {
    local l
    l=$(grep -a "^OWN $2 " "$OUT/C_own_$1.txt" | head -1)
    case "$l" in
        *" rc=0 "*) echo ok ;;
        *" stage=open "*|*" stage=write "*) echo none ;;
        *) echo maybe ;;
    esac
}
if [ "${LFR_C_DEPART:-0}" = 1 ]; then
    c_own dead "after the death, before A departs"
    ckge "C wrote some of its own files after the death (the ones whose page a live node masters)" "$(grep -ac . "$OUT/C_own_dead_ok.txt")" 1
fi
# LFR_D_STALE=1: D reads C's own files, so C keeps no exclusive grant on the
# ones it just wrote (its next write to one needs a grant again); then D's hold
# writer appends a second line to each of D's own files and holds them open,
# unflushed: exclusive grants made after the block's writer set was read
if [ "${LFR_D_STALE:-0}" = 1 ]; then
    COWN=$(own_dir "$CDIR"); DOWN=$(own_dir "$DDIR")
    measure "$DN" 60 "$OUT/D_reads_cown.txt" '^DRC_END$' "D's reads of C's own files" \
        "cd $COWN 2>/tmp/lfr_drc.err && echo DRC_N=\$(sha256sum g* 2>>/tmp/lfr_drc.err | grep -c .); echo DRC_ERRS=\$(grep -c . /tmp/lfr_drc.err); echo DRC_ERR=\$(tr ' \n' '_;' < /tmp/lfr_drc.err | head -c 300); echo DRC_END"
    ck "D read C's $NFILES own files after C's writes following the death" "$(field "$OUT/D_reads_cown.txt" DRC_N)" "$NFILES"
    # LFR_D_DIRTY_HOLD_S=<s>: D's dirty data stays in its page cache that long
    # (vm.dirty_expire_centisecs; writeback wakes every 5 s as by default) while
    # the hold writer holds its files, so C's reads meet D's second lines only
    # through D's grants, never through D's own writeback.  Without it D's
    # periodic writeback can land before C reads and hide the control's stale
    # read: lapq_rel1 lap 4 (rblk_route_pin=0) read 18 files routed to B, all
    # written back by D first, stale=0; lapq_dst1 lap 2's 8 stale files were
    # exactly those D had not yet written back.  Restored to the kernel defaults
    # (3000 and 500) after D's writer stops.
    if [ -n "${LFR_D_DIRTY_HOLD_S:-}" ]; then
        # and the LUN's bdi gets a guaranteed share of the background threshold
        # (min_ratio 50): its own share follows its recent writeout, which is
        # small next to the guest's other dirty data, so every flusher wake-up
        # found it over its share and ran a background pass that writes data of
        # any age (lapq_rel4 lap 1: all 32 held files the view routes to B
        # written 0.6 s after the appends, reason=background cgroup_ino=1)
        value_now_into dx "$DN" 20 "$OUT/D_dirty_hold.txt" '^DIRTY=' "D's dirty-expire hold" \
            "sysctl -qw vm.dirty_expire_centisecs=$((LFR_D_DIRTY_HOLD_S * 100)); bd=\$(mountpoint -d $MNT); echo 50 > /sys/class/bdi/\$bd/min_ratio; echo BDI=\$bd MINR=\$(cat /sys/class/bdi/\$bd/min_ratio); echo DIRTY=\$(sysctl -n vm.dirty_expire_centisecs)"
        ck "D holds its dirty data ${LFR_D_DIRTY_HOLD_S}s (vm.dirty_expire_centisecs)" "${dx#DIRTY=}" "$((LFR_D_DIRTY_HOLD_S * 100))"
        ck "and its LUN's bdi keeps half the background threshold (min_ratio)" "$(field "$OUT/D_dirty_hold.txt" MINR)" 50
    fi
    # LFR_D_WBTRACE=1: D's writeback tracepoints from here until its writer
    # stops (D_wbtrace.txt): who queues writeback (writeback_queue, with a
    # stack), why each pass runs (writeback_start/exec reason=), and each inode
    # it writes with its dirtied_when (writeback_single_inode,
    # writeback_dirty_inode_enqueue).  lapq_rel2's control laps saw D write its
    # held files back ~5 s after the writer began with vm.dirty_expire_centisecs
    # at 12000, so something other than the expiry wrote them.
    WBT=/sys/kernel/tracing
    if [ "${LFR_D_WBTRACE:-0}" = 1 ]; then
        measure "$DN" 20 "$OUT/D_wbtrace_on.txt" '^WBT_ON_END$' "D's writeback trace on" \
            "echo 0 > $WBT/tracing_on; echo > $WBT/trace; for e in writeback_queue writeback_start writeback_exec writeback_written writeback_single_inode writeback_dirty_inode_enqueue writeback_wake_background; do echo 1 > $WBT/events/writeback/\$e/enable; done; echo stacktrace > $WBT/events/writeback/writeback_queue/trigger; echo 1 > $WBT/tracing_on; echo WBT_ON=\$(cat $WBT/tracing_on); echo WBT_ON_END"
        ck "D's writeback trace is on" "$(field "$OUT/D_wbtrace_on.txt" WBT_ON)" 1
    fi
    HW_B64=$(base64 -w0 "$REPO/tests/lib/lfr_hold_writer.py")
    HWNODE=$DN
    measure "$DN" 20 "$OUT/D_holdw_start.txt" '^HOLDW_STARTED pid=[0-9]+$' "D's hold writer" \
        "${CGROOT}echo HW_CGROUP=\$(cat /proc/self/cgroup | tr ' ' '_'); rm -f $HWSTOP $HWOUT; nohup python3 -c \"\$(echo $HW_B64 | base64 -d)\" $DOWN g $NFILES $LABEL $HWSTOP $HW_LIMIT > $HWOUT 2>&1 < /dev/null & echo HOLDW_STARTED pid=\$!"
    HWPID=$(grep -aoE '^HOLDW_STARTED pid=[0-9]+$' "$OUT/D_holdw_start.txt" | cut -d= -f2)
    measure "$DN" 60 "$OUT/D_holdw_wrote.txt" '^HWW_END$' "D's hold writer's appends" \
        "for i in \$(seq 200); do grep -aq '^HOLDW-WROTE ' $HWOUT 2>/dev/null && break; sleep 0.25; done; cat $HWOUT; echo HWW_END"
    T_HWW=$(date +%s)
    hw_line=$(grep -a '^HOLDW-WROTE ' "$OUT/D_holdw_wrote.txt" | head -1)
    hw_eio=$(echo "$hw_line" | grep -aoE 'eio=[0-9]+' | cut -d= -f2)
    hw_other=$(echo "$hw_line" | grep -aoE 'other=[0-9]+' | cut -d= -f2)
    echo "FINDING D's hold writer (pid ${HWPID:-none}): ${hw_line:-no HOLDW-WROTE line} at +$(el)s"
    ck "D's hold writer made its appends (HOLDW-WROTE)" "$([ -n "$hw_line" ] && echo wrote || echo absent)" wrote
    ck "and each append it could not make was refused with EIO (other=0)" "${hw_other:-none}" 0
    ck "and it still holds its files open (no HOLDW-END)" "$(grep -ac '^HOLDW-END' "$OUT/D_holdw_wrote.txt")" 0
fi

# LFR_A_UMOUNT=1: A unmounts before B returns, so the slice's blocked verdict
# stands on the platter with its prover gone and B comes back alone
# (D-BLOCKED-SLICE-RETURN-WAITS-TO-BOUND-ON-AMBIGUOUS-FENCE-OR-GONE-PROVER, the
# gone-prover shape).  A's reads after the return are then not taken.
AUMOUNTED=0
if [ "${LFR_A_UMOUNT:-0}" = 1 ]; then
    measure "$A" 90 "$OUT/A_umount_early.txt" '^AUM_END$' "A's unmount before B returns" \
        "s=\$(date +%s%N); timeout 60 umount $MNT; rc=\$?; e=\$(date +%s%N); echo AUM_RC=\$rc AUM_MS=\$(( (e-s)/1000000 )); echo AUM_MOUNTED=\$(grep -c ' $MNT mxfs ' /proc/mounts); echo AUM_END"
    ck "A unmounted before B's return" "$(field "$OUT/A_umount_early.txt" AUM_RC)" 0
    ck "and holds no mount of the volume" "$(field "$OUT/A_umount_early.txt" AUM_MOUNTED)" 0
    AUMOUNTED=1
    echo "STAGE $A unmounted before the return (ms=$(field "$OUT/A_umount_early.txt" AUM_MS)) at +$(el)s"
    # how A departed: a departure that kept its slot and key (no unmount
    # record) has the remaining survivor fence A as dead, and on LIO that
    # fence blocks A's slice too (D-BLOCKED-SB-SUMMARY-MASTER-MAKES-UNMOUNTS-DIRTY)
    window_into "$OUT/A_umount_win.txt" "$A" 30 "$MARK"
    adep_dirty=$(cnt "$OUT/A_umount_win.txt" 'P-SB-SEAL-DIRTY-DEPARTURE')
    adep_kept=$(cnt "$OUT/A_umount_win.txt" 'P277-SLOT-RETAINED-UNMOUNT-DIRTY')
    adep_key=$(cnt "$OUT/A_umount_win.txt" 'P302-PR-KEY-RETAINED-FENCE-TARGET')
    adep_failed=$(cnt "$OUT/A_umount_win.txt" 'P-SB-SUMMARY-FINAL-FAIL')
    adep_nocover=$(grep -a 'P-SB-FINAL-NOCOVER-BLOCKED ' "$OUT/A_umount_win.txt" | grep -ac ' rc=0 ')
    adep_sealok=$(cnt "$OUT/A_umount_win.txt" 'P-SB-SEAL-OK')
    echo "FINDING A's departure: dirty=$adep_dirty slot_kept=$adep_kept key_kept=$adep_key final_fail=$adep_failed nocover_rc0=$adep_nocover seal_ok=$adep_sealok summary_lock=[$(grep -a 'P-SB-SUMMARY-LOCK ' "$OUT/A_umount_win.txt" | grep -a 'at=put_super' | grep -aoE 'rc=-?[0-9]+ .*master_self=-?[0-9]+' | tail -1)]"
    # LFR_A_DEPART: unset reports only; clean: A departed clean (no dirty
    # departure, slot and key released, the clean seal logged); dirty: the
    # departure was dirty (the control of sb_final_nocover_blocked)
    case ${LFR_A_DEPART:-} in
        clean)
            ck "A's unmount departed clean (no P-SB-SEAL-DIRTY-DEPARTURE)" "$adep_dirty" 0
            ck "A released its slot (no P277-SLOT-RETAINED-UNMOUNT-DIRTY)" "$adep_kept" 0
            ck "A released its key (no P302-PR-KEY-RETAINED-FENCE-TARGET)" "$adep_key" 0
            ckge "A's sealed quiesce passed (P-SB-SEAL-OK)" "$adep_sealok" 1 ;;
        dirty)
            ckge "A's unmount departed dirty (P-SB-SEAL-DIRTY-DEPARTURE)" "$adep_dirty" 1 ;;
    esac
fi
# LFR_C_DEPART=1: what A's departure did on C.  Its GOODBYE takes C's view from
# {A, B, C} to {B, C}, B kept in it while its recovery is blocked, and page
# mastership is mapped again over that view.  First that view change on C (its
# MXFS-MEMBERSHIP line for two members after the mark), with the routing pin's
# line for it where a pin stands; then C's reads of B's files, its writes to its
# own and its read-back of them.
# LFR_D_STALE=1, as soon as A's departure is in C's view: C reads D's files
# before anything else (D's appends stay unflushed only while nothing takes D's
# grants back and D's writeback has not run: a dirty page is written back 30 s
# after it was dirtied by default), each file's sum and error kept, with the
# routing log on; then C's and D's windows.  D's files' inode numbers come from
# the directory's own entries, with no stat.
d_stale_reads() {
    measure "$C" 20 "$OUT/C_route_on.txt" '^ROUTE=' "the routing log on $C" \
        "echo 1 > /sys/module/mxfs/parameters/dbg_route_log; echo ROUTE=\$(cat /sys/module/mxfs/parameters/dbg_route_log)"
    ck "C's routing log is on (dbg_route_log=1)" "$(field "$OUT/C_route_on.txt" ROUTE)" 1
    T_CDR=$(date +%s)
    measure "$C" 60 "$OUT/C_reads_d.txt" '^CDR_END$' "C's reads of D's files" \
        "cd $DOWN 2>/tmp/lfr_cdr.err || echo CDR_CD_ERR=\$(tr ' \n' '_;' < /tmp/lfr_cdr.err | head -c 200); for i in \$(seq $NFILES); do s=\$(sha256sum g\$i 2>/tmp/lfr_cdr1.err | cut -d' ' -f1); echo CDR g\$i sha=\${s:-none} err=\$(tr ' \n' '_;' < /tmp/lfr_cdr1.err | head -c 100); done; python3 -c 'import os; [print(\"LSI\", e.inode(), e.name) for e in os.scandir(\".\")]'; echo CDR_END"
    echo "FINDING C's reads of D's files began $((T_CDR - T_HWW)) s after D's appends ended"
    window_into "$OUT/C_win_dstale.txt" "$C" 60 "$MARK"
    window_into "$OUT/D_win_depart.txt" "$DN" 60 "$MARK"
    d_id=$(grep -aoE 'MXFS-MEMBERSHIP local=[0-9]+' "$OUT/D_win_depart.txt" | tail -1 | cut -d= -f2)
}
if [ "${LFR_C_DEPART:-0}" = 1 ]; then
    value_now_into dvw "$C" 30 "$OUT/C_depart_view.txt" '^DVIEW=[0-9]+ ' "A's departure in C's view" \
        "for i in \$(seq 80); do w=\$(dmesg | sed -n '/$MARK/,\$p'); n=\$(echo \"\$w\" | grep -ac 'MXFS-MEMBERSHIP .*active_count=$AC_AFTER '); [ \"\$n\" -gt 0 ] && break; sleep 0.25; done; echo DVIEW=\$n PINVIEW=\$(echo \"\$w\" | grep -ac 'P-RBLK-PIN-VIEW ') PININST=\$(echo \"\$w\" | grep -ac 'P-RBLK-PIN-INSTALL ')"
    echo "STAGE A's departure in C's view: $dvw at +$(el)s"
    ckge "C's view lost A (MXFS-MEMBERSHIP active_count=$AC_AFTER after the mark)" "$(echo "$dvw" | grep -aoE 'DVIEW=[0-9]+' | cut -d= -f2)" 1
    [ "${LFR_D_STALE:-0}" = 1 ] && d_stale_reads
    case ${LFR_C_DEPART_EXPECT:-} in
        pin)  LFR_C_EXPECT=all c_reads depart "after A's departure" ;;
        *)    LFR_C_EXPECT= c_reads depart "after A's departure" ;;
    esac
    c_own depart "after A's departure"
    measure "$C" 60 "$OUT/C_own_read.txt" '^OWNR-END ' "C's read-back of its own files" \
        "python3 -c \"\$(echo $OWN_B64 | base64 -d)\" read $(own_dir "$CDIR") g $NFILES"
    # each file holds its first line, then each pass's line if that pass wrote it
    # (either way when the pass stopped after its write), in that order; a file
    # C cannot read is counted apart
    own_bad=0; own_unread=0; own_unread_w2=0
    for i in $(seq "$NFILES"); do
        sd=$(own_status dead "g$i"); sp=$(own_status depart "g$i")
        rl=$(grep -a "^OWNR g$i " "$OUT/C_own_read.txt" | head -1)
        case "$rl" in
            *" rc=0 "*) ;;
            *) own_unread=$((own_unread + 1)); [ "$sp" = ok ] && own_unread_w2=$((own_unread_w2 + 1))
               echo "  own file g$i unread: dead=$sd depart=$sp [$rl]"; continue ;;
        esac
        got=$(echo "$rl" | grep -aoE 'sha256=[0-9a-f]+' | cut -d= -f2)
        match=0
        for incd in 0 1; do
            { [ "$sd" = ok ] && [ $incd = 0 ]; } && continue
            { [ "$sd" = none ] && [ $incd = 1 ]; } && continue
            for incp in 0 1; do
                { [ "$sp" = ok ] && [ $incp = 0 ]; } && continue
                { [ "$sp" = none ] && [ $incp = 1 ]; } && continue
                want=$( { printf 'lfr %s own %s\n' "$LABEL" "$i"; [ $incd = 1 ] && printf 'lfr-%s-dead\n' "$LABEL"; [ $incp = 1 ] && printf 'lfr-%s-depart\n' "$LABEL"; } | sha256sum | cut -d' ' -f1)
                [ "$got" = "$want" ] && match=1
            done
        done
        [ $match = 1 ] || { own_bad=$((own_bad + 1)); echo "  own file g$i holds what was not written: dead=$sd depart=$sp [$rl]"; }
    done
    ck "each of C's own files it read back holds exactly what was written to it" "$own_bad" 0
    ck "C read back every own file it wrote after A's departure" "$own_unread_w2" 0
    # an own file C wrote after the death sits on a page a live member owns (one
    # whose page B owns is refused).  A read-only grant for B on one of them after
    # the departure is the record's shape: a page a live member owns routed to
    # the dead one and read under a grant no writer hears of.  Counted from the
    # departure's membership line on, after the read-back.
    # from the directory's own entries, with no stat ('ls -i' prints '?' for a
    # name it cannot stat)
    measure "$C" 30 "$OUT/C_own_inodes.txt" '^LSI_END$' "the inode numbers of C's own files" \
        "cd $(own_dir "$CDIR") && python3 -c 'import os; [print(\"LSI\", e.inode(), e.name) for e in os.scandir(\".\")]'; echo LSI_END"
    window_into "$OUT/C_win_own.txt" "$C" 60 "$MARK"
    own_sh_live=$(awk -v acpat="MXFS-MEMBERSHIP .*active_count=$AC_AFTER " 'FILENAME == ARGV[1] { w[$1] = 1; next }
        FILENAME == ARGV[2] { if ($1 == "LSI" && ($3 in w)) f[$2] = 1; next }
        $0 ~ acpat { on = 1 }
        on && /P-RBLK-SHADOW-MADE type=1 / {
            # the fields end at "--"; the prose after it is not key=value
            for (i = 1; i <= NF && $i != "--"; i++) {
                split($i, kv, "=")
                if (kv[1] == "ino" && (kv[2] in f) && !(kv[2] in s)) { s[kv[2]] = 1; n++ }
            }
        }
        END { print n + 0 }' "$OUT/C_own_dead_ok.txt" "$OUT/C_own_inodes.txt" "$OUT/C_win_own.txt")
    echo "FINDING C's own files written after the death that it then held under a read-only grant for B after A's departure (distinct inodes): $own_sh_live"
    lost_w=$(comm -23 "$OUT/C_own_dead_ok.txt" "$OUT/C_own_depart_ok.txt" | grep -ac .)
    gained_w=$(comm -13 "$OUT/C_own_dead_ok.txt" "$OUT/C_own_depart_ok.txt" | grep -ac .)
    lost_w_eio=$(comm -23 "$OUT/C_own_dead_ok.txt" "$OUT/C_own_depart_ok.txt" | while read -r g; do grep -a "^OWN $g rc=5 " "$OUT/C_own_depart.txt"; done | grep -ac .)
    got_r=$(grep -ac . "$OUT/C_sums_depart.txt")
    # the files C read after the death and not after the departure
    lost_r=$(comm -23 <(awk '{print $2}' "$OUT/C_sums_dead.txt" | sort) <(awk '{print $2}' "$OUT/C_sums_depart.txt" | sort) | grep -ac .)
    eio_r=$(field "$OUT/C_reads_depart.txt" RDEAD_EIO); errs_r=$(field "$OUT/C_reads_depart.txt" RDEAD_ERRS)
    # a file whose page B owns stays refused: its takeover is refused while the
    # block stands, so a departure can never make one writable
    ck "no own file refused after the death was written after A's departure" "$gained_w" 0
    pv=$(grep -a 'P-RBLK-PIN-VIEW ' "$OUT/C_win_depart.txt" | tail -1)
    pv_hm=$(echo "$pv" | grep -aoE 'held_me=[0-9]+' | cut -d= -f2); pv_km=$(echo "$pv" | grep -aoE 'kept_mine=[0-9]+' | cut -d= -f2)
    # which of B's files the view alone gives C at the departure: each file C
    # read after the death under a read-only grant of its own for B, made then
    # (P-RBLK-SHADOW-MADE ... master=<B> page=<p>) or already held
    # (P-RBLK-DEAD-MASTER-OWN-GRANT ... master=<B> page=<p>), sits on a page B
    # owns, and the default mapping (dl_page_master_hrw=0) puts page p on
    # members[p % n] of the view after the departure sorted by node id ({B, C}
    # on three nodes, {B, C, D} on four).  Under the view alone every such file
    # the view gives a live member is refused with EIO after the departure (its
    # takeover is refused while the block stands), and every other one is read
    # as before.
    # Each line's fields end at "--": the prose after it says "the resource's
    # master is ...", and a loop over every field read that bare word as an
    # empty master= (lapq_rpin2: the exposure read 0 on every lap).
    c_id=$(grep -aoE 'MXFS-MEMBERSHIP local=[0-9]+' "$OUT/C_win_depart.txt" | tail -1 | cut -d= -f2)
    b_id=$(grep -aoE 'P-RBLK-SHADOW-MADE type=1 ino=[0-9]+ ag=[0-9]+ master=[0-9]+ page=' "$OUT/C_win_dead.txt" | grep -aoE 'master=[0-9]+' | cut -d= -f2 | sort -u | head -1)
    [ -n "$c_id" ] && [ -n "$b_id" ] \
        || abort "the departure's exposure needs C's node id (MXFS-MEMBERSHIP local=, got '${c_id}') and B's (a read-only grant's master= with page=, got '${b_id}')" depart
    [ -z "$DN" ] || [ -n "$d_id" ] \
        || abort "the departure's exposure on four nodes needs D's node id too (MXFS-MEMBERSHIP local= in D_win_depart.txt)" depart
    # B's inode numbers from the directory's own entries (d_ino), with no stat:
    # 'ls -i' stats each name and prints '?' for one it cannot stat, so after the
    # departure it dropped exactly the files the departure made unreadable
    # (lapq_rpin2 laps 2 and 4: 104 and 102 of 128 listed)
    measure "$C" 30 "$OUT/C_b_inodes_depart.txt" '^LSI_END$' "the inode numbers of B's files on $C" \
        "cd $D/b && python3 -c 'import os; [print(\"LSI\", e.inode(), e.name) for e in os.scandir(\".\")]'; echo LSI_END"
    exp_r=$(awk -v b="$b_id" -v ids="$b_id $c_id${d_id:+ $d_id}" '
        BEGIN {
            # the view after the departure, sorted by node id
            nm = split(ids, mem, " ")
            for (i = 1; i <= nm; i++)
                for (j = i + 1; j <= nm; j++)
                    if (mem[j] + 0 < mem[i] + 0) { t = mem[i]; mem[i] = mem[j]; mem[j] = t }
        }
        FNR == NR { if ($1 == "LSI" && $3 ~ /^f[0-9]+$/) f[$2] = 1; next }
        /P-RBLK-SHADOW-MADE type=1 |P-RBLK-DEAD-MASTER-OWN-GRANT type=1 / {
            ino = ""; pg = ""; m = ""
            for (i = 1; i <= NF && $i != "--"; i++) {
                split($i, kv, "=")
                if (kv[1] == "ino") ino = kv[2]
                if (kv[1] == "page") pg = kv[2]
                if (kv[1] == "master") m = kv[2]
            }
            if ((ino in f) && m == b && pg != "" && !(ino in seen)) {
                seen[ino] = 1
                if (mem[pg % nm + 1] + 0 != b + 0) n++
            }
        }
        END { print n + 0 }' "$OUT/C_b_inodes_depart.txt" "$OUT/C_win_dead.txt")
    echo "FINDING exposure at A's departure: C=$c_id B=$b_id${d_id:+ D=$d_id}; B's files on a page the view alone gives $([ -n "$DN" ] && echo "a live member" || echo C)=$exp_r (of $(grep -ac '^LSI [0-9]* f' "$OUT/C_b_inodes_depart.txt") listed)"
    # four nodes: which of C's own files written after the death the view alone
    # routes to B at the departure, and where each write the departure cost was
    # routed, by the routing log (P-DBG-ROUTE, the last line for each inode;
    # its fields end at "--").  D read every one of them after C wrote it, so C
    # holds no exclusive grant on any and each write after the departure asks
    # for one again.
    own_real=0; own_real_lost=0; own_lost_not_b=0
    if [ -n "$DN" ]; then
        awk '/P-DBG-ROUTE type=1 / {
                ino = ""; r = ""; v = ""
                for (i = 1; i <= NF && $i != "--"; i++) {
                    split($i, kv, "=")
                    if (kv[1] == "ino") ino = kv[2]
                    if (kv[1] == "routed") r = kv[2]
                    if (kv[1] == "view") v = kv[2]
                }
                if (ino != "") rt[ino] = r " " v
            }
            END { for (k in rt) print k, rt[k] }' "$OUT/C_win_own.txt" > "$OUT/C_route_own.txt"
        comm -23 "$OUT/C_own_dead_ok.txt" "$OUT/C_own_depart_ok.txt" > "$OUT/C_own_lost.txt"
        while read -r g; do
            ino=$(awk -v n="$g" '$1 == "LSI" && $3 == n {print $2; exit}' "$OUT/C_own_inodes.txt")
            ro=$(awk -v n="$ino" '$1 == n {print $2, $3; exit}' "$OUT/C_route_own.txt")
            rtd=${ro%% *}; vw=${ro#* }
            lost=0; grep -qx "$g" "$OUT/C_own_lost.txt" && lost=1
            if [ -n "$ro" ] && [ "$vw" = "$b_id" ]; then
                own_real=$((own_real + 1)); [ $lost = 1 ] && own_real_lost=$((own_real_lost + 1))
            fi
            [ $lost = 1 ] && [ "$rtd" != "$b_id" ] && own_lost_not_b=$((own_lost_not_b + 1))
        done < "$OUT/C_own_dead_ok.txt"
        echo "FINDING C's own files written after the death that the view alone routes to B at A's departure: $own_real (lost after it: $own_real_lost); lost writes not routed to B: $own_lost_not_b"
    fi
    echo "FINDING A's departure on C: B's files read=$got_r/$NFILES eio=$eio_r; own files written after the death=$(grep -ac . "$OUT/C_own_dead_ok.txt") after the departure=$(grep -ac . "$OUT/C_own_depart_ok.txt") lost=$lost_w (eio $lost_w_eio) gained=$gained_w unread=$own_unread; pin lines: install=$(cnt "$OUT/C_win_depart.txt" 'P-RBLK-PIN-INSTALL ') view=[$(echo "$pv" | grep -aoE 'held=[0-9]+ held_me=[0-9]+ pages=\[[^]]*\] repicked=[0-9]+ kept_mine=[0-9]+ pages=\[[^]]*\]')] deny_dead_auth=$(cnt "$OUT/C_win_depart.txt" 'P-RBLK-DENY-DEAD-AUTHORITY') unpinned=$(cnt "$OUT/C_win_depart.txt" 'shadow=unpinned') prepared_by_blocked=$(cnt "$OUT/C_win_depart.txt" 'P-RBLK-PREPARED-BY-BLOCKED')"
    case ${LFR_C_DEPART_EXPECT:-} in
        pin)
            ckge "C pinned B's pages (P-RBLK-PIN-INSTALL)" "$(cnt "$OUT/C_win_depart.txt" 'P-RBLK-PIN-INSTALL ')" 1
            ckge "C logged the pin at A's departure (P-RBLK-PIN-VIEW)" "$(cnt "$OUT/C_win_depart.txt" 'P-RBLK-PIN-VIEW ')" 1
            ck "C writes every own file after A's departure that it wrote after the death" "$lost_w" 0
            ck "C made no read-only grant for B on an own file it wrote after the death" "$own_sh_live" 0
            # the reads are exposed when one of B's files sits on a page the view
            # alone gives C; the writes when the pin kept here a page C holds
            # that the view alone gives B
            if [ "$exp_r" -lt 1 ] && [ "${pv_km:-0}" -lt 1 ]; then
                VAC_REASON="the view alone would have moved nothing C uses at A's departure (B's files on a page it gives C: $exp_r; P-RBLK-PIN-VIEW kept_mine=${pv_km:-none} held_me=${pv_hm:-none})"
            fi ;;
        view)
            ck "no routing pin stands on C (P-RBLK-PIN-INSTALL)" "$(cnt "$OUT/C_win_depart.txt" 'P-RBLK-PIN-INSTALL ')" 0
            # under the view alone, exactly the files the exposure names are lost
            ck "C lost the reads of exactly B's files on a page the view alone gives $([ -n "$DN" ] && echo "a live member" || echo it) (exposure $exp_r)" "$lost_r" "$exp_r"
            if [ "$lost_r" -lt 1 ] && [ "$lost_w" -lt 1 ]; then
                VAC_REASON="the view alone moved nothing C uses at A's departure (B's files read $got_r/$NFILES, exposure $exp_r, no own write lost)"
            else
                ckge "every read of B's files the departure cost C failed with EIO (lost $lost_r)" "${eio_r:-0}" "$lost_r"
                ck "and every read error after the departure was EIO" "${errs_r:-0}" "${eio_r:-0}"
                ck "every own write the departure cost C failed with EIO" "$lost_w_eio" "$lost_w"
                if [ -n "$DN" ]; then
                    # C holds a read grant on each (D read them), so its read-back
                    # is served under that grant, not a new read-only one
                    ck "C lost the writes of exactly its own files the view alone routes to B (exposure $own_real)" "$lost_w" "$own_real"
                    ck "and each of those writes was routed to B (P-DBG-ROUTE routed=$b_id)" "$own_lost_not_b" 0
                else
                    ck "and C read each of those files back under a read-only grant for B (a page a live member owns, routed to the dead one)" "$own_sh_live" "$lost_w"
                fi
            fi ;;
    esac
fi
# LFR_D_STALE=1: what C read of the files D holds.  Each of D's files: D's
# append (HOLDW rc), C's read (its sum against D's first version and both), its
# page, the master C's requests were routed to and the one the view alone gives
# it (P-DBG-ROUTE, the last line for its inode).  A file D holds read on C as
# the first version alone is a stale read: C was served beside D's exclusive
# grant without D's write.  Then D's writer is stopped and D reads its files
# back.
if [ "${LFR_D_STALE:-0}" = 1 ]; then
    measure "$C" 20 "$OUT/C_route_off.txt" '^ROUTE=' "the routing log off on $C" \
        "echo 0 > /sys/module/mxfs/parameters/dbg_route_log; echo ROUTE=\$(cat /sys/module/mxfs/parameters/dbg_route_log)"
    awk '/P-DBG-ROUTE type=1 / {
            ino = ""; r = ""; v = ""; pg = ""
            for (i = 1; i <= NF && $i != "--"; i++) {
                split($i, kv, "=")
                if (kv[1] == "ino") ino = kv[2]
                if (kv[1] == "page") pg = kv[2]
                if (kv[1] == "routed") r = kv[2]
                if (kv[1] == "view") v = kv[2]
            }
            if (ino != "") rt[ino] = pg " " r " " v
        }
        END { for (k in rt) print k, rt[k] }' "$OUT/C_win_dstale.txt" > "$OUT/C_route_dstale.txt"
    ds_held=0; ds_fresh=0; ds_stale=0; ds_refused=0; ds_bad=0; ds_noroute=0
    ds_real=0; ds_real_held=0; ds_real_routed_b=0; ds_stale_not_real=0; ds_stale_not_routed_b=0; ds_unheld_bad=0
    : > "$OUT/D_stale_files.txt"
    for i in $(seq "$NFILES"); do
        hrc=$(grep -aoE "^HOLDW g$i ino=[0-9]+ rc=[0-9]+" "$OUT/D_holdw_wrote.txt" | head -1 | grep -aoE 'rc=[0-9]+$' | cut -d= -f2)
        cl=$(grep -a "^CDR g$i " "$OUT/C_reads_d.txt" | head -1)
        got=$(echo "$cl" | grep -aoE 'sha=[0-9a-f]+' | cut -d= -f2)
        cerr=$(echo "$cl" | grep -aoE 'err=[^ ]*' | cut -d= -f2-)
        ino=$(awk -v n="g$i" '$1 == "LSI" && $3 == n {print $2; exit}' "$OUT/C_reads_d.txt")
        ro=$(awk -v n="$ino" '$1 == n {print $2, $3, $4; exit}' "$OUT/C_route_dstale.txt")
        pg=${ro%% *}; rest=${ro#* }; rtd=${rest%% *}; vw=${rest#* }
        v1=$(printf 'lfr %s own %s\n' "$LABEL" "$i" | sha256sum | cut -d' ' -f1)
        v12=$(printf 'lfr %s own %s\nlfr-%s-v2 %s\n' "$LABEL" "$i" "$LABEL" "$i" | sha256sum | cut -d' ' -f1)
        [ -n "$ro" ] || ds_noroute=$((ds_noroute + 1))
        real=0; [ -n "$ro" ] && [ "$vw" = "$b_id" ] && real=1
        [ $real = 1 ] && ds_real=$((ds_real + 1))
        if [ "$hrc" = 0 ]; then
            ds_held=$((ds_held + 1))
            if [ $real = 1 ]; then
                ds_real_held=$((ds_real_held + 1))
                [ "$rtd" = "$b_id" ] && ds_real_routed_b=$((ds_real_routed_b + 1))
            fi
            if [ "$got" = "$v12" ]; then
                ds_fresh=$((ds_fresh + 1)); r=fresh
            elif [ "$got" = "$v1" ]; then
                ds_stale=$((ds_stale + 1)); r=STALE
                [ $real = 1 ] || ds_stale_not_real=$((ds_stale_not_real + 1))
                [ "$rtd" = "$b_id" ] || ds_stale_not_routed_b=$((ds_stale_not_routed_b + 1))
            elif [ -z "$got" ]; then
                case "$cerr" in
                    *Input/output_error*) ds_refused=$((ds_refused + 1)); r=refused ;;
                    *) ds_bad=$((ds_bad + 1)); r=error ;;
                esac
            else
                ds_bad=$((ds_bad + 1)); r=wrong
            fi
        else
            # an append D could not make: C reads the first version, or is refused
            if [ "$got" = "$v1" ]; then
                r=v1
            elif [ -z "$got" ]; then
                case "$cerr" in
                    *Input/output_error*) r=refused ;;
                    *) ds_unheld_bad=$((ds_unheld_bad + 1)); r=error ;;
                esac
            else
                ds_unheld_bad=$((ds_unheld_bad + 1)); r=wrong
            fi
        fi
        echo "DSF g$i ino=${ino:-none} hold_rc=${hrc:-none} page=${pg:-none} routed=${rtd:-none} view=${vw:-none} realigned=$real read=$r err=${cerr:-}" >> "$OUT/D_stale_files.txt"
    done
    # D's writer stopped; one that does not end is killed, so D can unmount, and fails
    measure "$DN" 30 "$OUT/D_holdw_end.txt" '^HWE_END$' "D's hold writer's end" \
        "touch $HWSTOP; for i in \$(seq 60); do grep -aq '^HOLDW-END' $HWOUT 2>/dev/null && break; sleep 0.25; done; k=0; grep -aq '^HOLDW-END' $HWOUT 2>/dev/null || { kill ${HWPID:-0} 2>/dev/null; k=1; }; grep -a '^HOLDW-END' $HWOUT; echo HWE_KILLED=\$k; echo HWE_END"
    HWNODE=""
    if [ "${LFR_D_WBTRACE:-0}" = 1 ]; then
        measure "$DN" 60 "$OUT/D_wbtrace.txt" '^WBT_END$' "D's writeback trace" \
            "echo 0 > $WBT/tracing_on; cat $WBT/trace; echo '!stacktrace' > $WBT/events/writeback/writeback_queue/trigger; for e in writeback_queue writeback_start writeback_exec writeback_written writeback_single_inode writeback_dirty_inode_enqueue writeback_wake_background; do echo 0 > $WBT/events/writeback/\$e/enable; done; echo > $WBT/trace; echo 1 > $WBT/tracing_on; echo WBT_END"
        echo "FINDING D's writeback trace: lines=$(grep -ac . "$OUT/D_wbtrace.txt") reasons=[$(grep -aoE 'writeback_start: .*reason=[a-z_]+' "$OUT/D_wbtrace.txt" | grep -aoE 'reason=[a-z_]+' | sort | uniq -c | tr -s ' ' | tr '\n' ';')] queued=[$(grep -aoE 'writeback_queue: .*reason=[a-z_]+' "$OUT/D_wbtrace.txt" | grep -aoE 'reason=[a-z_]+' | sort | uniq -c | tr -s ' ' | tr '\n' ';')]"
    fi
    if [ -n "${LFR_D_DIRTY_HOLD_S:-}" ]; then
        value_now_into dx "$DN" 20 "$OUT/D_dirty_restore.txt" '^DIRTY=' "D's dirty-expire restore" \
            "sysctl -qw vm.dirty_expire_centisecs=3000 vm.dirty_writeback_centisecs=500; bd=\$(mountpoint -d $MNT); echo 0 > /sys/class/bdi/\$bd/min_ratio; echo DIRTY=\$(sysctl -n vm.dirty_expire_centisecs)"
        ck "D's dirty-expire is back to the kernel default" "${dx#DIRTY=}" 3000
    fi
    measure "$DN" 60 "$OUT/D_own_read.txt" '^DOWNR_END$' "D's read-back of its own files" \
        "cd $DOWN && sha256sum g* 2>&1 | sort; echo DOWNR_END"
    d_bad=0
    for i in $(seq "$NFILES"); do
        hrc=$(grep -aoE "^HOLDW g$i ino=[0-9]+ rc=[0-9]+" "$OUT/D_holdw_wrote.txt" | head -1 | grep -aoE 'rc=[0-9]+$' | cut -d= -f2)
        if [ "$hrc" = 0 ]; then
            want=$(printf 'lfr %s own %s\nlfr-%s-v2 %s\n' "$LABEL" "$i" "$LABEL" "$i" | sha256sum | cut -d' ' -f1)
        else
            want=$(printf 'lfr %s own %s\n' "$LABEL" "$i" | sha256sum | cut -d' ' -f1)
        fi
        got=$(awk -v n="g$i" '$2 == n {print $1; exit}' "$OUT/D_own_read.txt")
        [ "$got" = "$want" ] || { d_bad=$((d_bad + 1)); echo "  D's file g$i holds what D did not write: hold_rc=${hrc:-none} got=${got:-none}"; }
    done
    echo "FINDING D's files at A's departure, read by C (C=$c_id B=$b_id D=$d_id): held=$ds_held (append refused: ${hw_eio:-none}); C read fresh=$ds_fresh stale=$ds_stale refused=$ds_refused bad=$ds_bad; the view alone routes $ds_real of D's files to B, $ds_real_held of them held, $ds_real_routed_b of those routed to B; no routing line=$ds_noroute; stale and not realigned=$ds_stale_not_real, stale and not routed to B=$ds_stale_not_routed_b; unheld read wrong=$ds_unheld_bad; D's read-back wrong=$d_bad"
    ck "D's hold writer ended when told to stop (not killed)" "$(field "$OUT/D_holdw_end.txt" HWE_KILLED)" 0
    ck "and on the stop, not its own limit" "$(grep -aoE '^HOLDW-END why=[a-z]+' "$OUT/D_holdw_end.txt" | cut -d= -f2)" stop
    ck "every file D holds that C read holds D's first version or both (no other bytes)" "$ds_bad" 0
    ck "every file D could not append to reads on C as D's first version, or is refused with EIO" "$ds_unheld_bad" 0
    ck "D reads back exactly what it wrote to each of its own files" "$d_bad" 0
    ck "every one of D's files has a routing line on C (P-DBG-ROUTE)" "$ds_noroute" 0
    # the lap exists for this half: its exposure alone decides VACUOUS
    VAC_REASON=""
    if [ "$ds_real_held" -lt 1 ]; then
        VAC_REASON="the view alone routes none of the files D holds to B at A's departure (held $ds_held, routed to B by the view $ds_real)"
    fi
    case ${LFR_D_STALE_EXPECT:-} in
        pin)
            ck "C read no file D holds without D's second line (no stale read)" "$ds_stale" 0
            ck "each file D holds that the view alone routes to B was routed to a live member" "$ds_real_routed_b" 0 ;;
        view)
            if [ "$ds_real_held" -ge 1 ]; then
                ckge "C read a file D holds without D's second line (the control's stale read)" "$ds_stale" 1
                ck "and each such file is one the view alone routes to B" "$ds_stale_not_real" 0
                ck "and C's requests for it were routed to B" "$ds_stale_not_routed_b" 0
            fi ;;
    esac
fi
# LFR_A_DESTROY=1: A dies before B returns, so the slice's blocked verdict
# stands on the platter with its prover dead, its slot retained and its key
# still registered, and B comes back alone (the same record's dead-prover
# shape).  A's kernel log is taken whole first: A_all.txt and A_end.txt are this
# capture, and nothing after reads A.
if [ "${LFR_A_DESTROY:-0}" = 1 ]; then
    window_into "$OUT/A_all.txt" "$A" 60 "$MARK"
    cp "$OUT/A_all.txt" "$OUT/A_end.txt"
    ckge "A's verdict on B's slice was on the platter before A died (P304-FENCE-BLOCKED-DURABLE for slot $BSLOT)" \
         "$(grep -a 'P304-FENCE-BLOCKED-DURABLE ' "$OUT/A_all.txt" | grep -ac "slot=$BSLOT ")" 1
    measure "$A" 20 "$OUT/A_mark_death.txt" '^MARKED$' "the kernel-log mark on $A before its death" "echo $MARK-adeath > /dev/kmsg && echo MARKED"
    $VIRSH destroy "$A" > "$OUT/destroy_A.txt" 2>&1
    ADESTROYED=1
    AUMOUNTED=1     # no reads of A after the return
    echo "STAGE $A destroyed before the return at +$(el)s"
fi
# LFR_RETURN_DELAY_S: B stays down this much longer, so its return comes after
# whatever the survivor does to the blocked attempt in the meantime (a re-drive
# of the kind-34 attempt was seen about 60 s after the fence, lapq_rbg1 lap 1:
# P304-FENCE-RETRY-ARMLANDED)
if [ "${LFR_RETURN_DELAY_S:-0}" -gt 0 ]; then
    echo "STAGE $B stays down ${LFR_RETURN_DELAY_S}s more at +$(el)s"
    sleep "$LFR_RETURN_DELAY_S"
fi

# ---- 7. THE RETURN: B back, its fsynced files intact, the blocked grants released
if [ -n "$C" ]; then
    # what the survivor that did not run the fence holds of the attempt as B
    # comes back (adopted it, or not), and that it has not taken B's slice
    window_into "$OUT/C_before_return.txt" "$C" 60 "$MARK"
    ck "C did not recover B's slice before the return (P163-RECOVERY-COMPLETE)" "$(cnt "$OUT/C_before_return.txt" 'P163-RECOVERY-COMPLETE')" 0
    ck "and sealed no certificate (P236-FENCE-SEALED, EXCLUSION PROVED)" "$(( $(cnt "$OUT/C_before_return.txt" 'P236-FENCE-SEALED') + $(cnt "$OUT/C_before_return.txt" 'EXCLUSION PROVED') ))" 0
    echo "FINDING C before the return: adopted=$(grep -a 'P238-FENCE-BLOCKED-ADOPTED' "$OUT/C_before_return.txt" | grep -ac "slot=$BSLOT ") blocked_lines=$(grep -a 'P304-FENCE-BLOCKED-DURABLE\|P238-FENCE-BLOCKED' "$OUT/C_before_return.txt" | grep -ac "slot=$BSLOT ") a_dead_fence=$(grep -a "$VERDICT_PAT" "$OUT/C_before_return.txt" | grep -ac "slot=$ASLOT ") shutdown=$(grep -ac 'Shutting down filesystem\|xfs_do_force_shutdown\|P290-AUTH-CLOSED\|P290-AUTH-WITHDRAW\|P277-FENCED-SELF-WITHDRAW\|P-TCP-MINORITY-WITHDRAW\|mxfs: P-WITHDRAW ' "$OUT/C_before_return.txt")"
fi
if [ -n "$DN" ]; then
    # and the fourth survivor, which B may join through as well
    window_into "$OUT/D_before_return.txt" "$DN" 60 "$MARK"
    ck "D did not recover B's slice before the return (P163-RECOVERY-COMPLETE)" "$(cnt "$OUT/D_before_return.txt" 'P163-RECOVERY-COMPLETE')" 0
    ck "and sealed no certificate (P236-FENCE-SEALED, EXCLUSION PROVED)" "$(( $(cnt "$OUT/D_before_return.txt" 'P236-FENCE-SEALED') + $(cnt "$OUT/D_before_return.txt" 'EXCLUSION PROVED') ))" 0
    echo "FINDING D before the return: adopted=$(grep -a 'P238-FENCE-BLOCKED-ADOPTED' "$OUT/D_before_return.txt" | grep -ac "slot=$BSLOT ") blocked_lines=$(grep -a 'P304-FENCE-BLOCKED-DURABLE\|P238-FENCE-BLOCKED' "$OUT/D_before_return.txt" | grep -ac "slot=$BSLOT ") shutdown=$(grep -ac 'Shutting down filesystem\|xfs_do_force_shutdown\|P290-AUTH-CLOSED\|P290-AUTH-WITHDRAW\|P277-FENCED-SELF-WITHDRAW\|P-TCP-MINORITY-WITHDRAW\|mxfs: P-WITHDRAW ' "$OUT/D_before_return.txt")"
fi
# The replayer election at A's clean departure (clean_depart_reelect).  B's slice
# is driven only by the lowest live slot's worker, and that worker is the one
# that takes B's blocked attempt over once its holder is gone.  When A, the
# prover, held the lowest slot it was also B's replayer: after its clean
# unmount the lowest surviving slot must be re-elected and take the attempt
# over before B returns, or B takes it over itself and waits its admission bound
# (lapq_dst1 laps 2 and 3).  A lap where A was not the lowest slot does not
# expose this: the replayer is already a survivor, and nobody is re-elected.
if [ -n "$C" ] && [ "$AUMOUNTED" = 1 ] && [ "$ADESTROYED" != 1 ]; then
    LOWS=$CSLOT; LOWN=$C; LOWF=$OUT/C_before_return.txt
    if [ -n "$DN" ] && [ "$DSLOT" -lt "$CSLOT" ]; then LOWS=$DSLOT; LOWN=$DN; LOWF=$OUT/D_before_return.txt; fi
    REEL_EXPOSED=0; [ "$ASLOT" -lt "$LOWS" ] && REEL_EXPOSED=1
    reel_c=$(grep -a 'P-CLEAN-DEPART-REELECT' "$OUT/C_before_return.txt" | grep -ac "slot=$BSLOT ")
    tk_c=$(grep -a 'P238-FENCE-TAKEOVER' "$OUT/C_before_return.txt" | grep -ac "slot=$BSLOT ")
    reel_d=0; tk_d=0
    if [ -n "$DN" ]; then
        reel_d=$(grep -a 'P-CLEAN-DEPART-REELECT' "$OUT/D_before_return.txt" | grep -ac "slot=$BSLOT ")
        tk_d=$(grep -a 'P238-FENCE-TAKEOVER' "$OUT/D_before_return.txt" | grep -ac "slot=$BSLOT ")
    fi
    reel_low=$(grep -a 'P-CLEAN-DEPART-REELECT' "$LOWF" | grep -ac "slot=$BSLOT ")
    tk_low=$(grep -a 'P238-FENCE-TAKEOVER' "$LOWF" | grep -ac "slot=$BSLOT ")
    echo "FINDING replayer election at A's departure: A (prover) slot $ASLOT, lowest surviving slot $LOWS ($LOWN); exposed=$REEL_EXPOSED; re-elected for B's slot: C=$reel_c D=$reel_d; took B's attempt over before the return: C=$tk_c D=$tk_d"
    if [ "$REEL_EXPOSED" = 1 ]; then
        rck "the lowest surviving slot ($LOWN) was re-elected for B's slice at A's clean departure (P-CLEAN-DEPART-REELECT)" "$([ "$reel_low" -ge 1 ] && echo seen || echo absent)" seen
        rck "and took B's blocked attempt over before B's return (P238-FENCE-TAKEOVER)" "$([ "$tk_low" -ge 1 ] && echo seen || echo absent)" seen
    else
        rck "no survivor was re-elected for B's slice (A was not its replayer)" "$((reel_c + reel_d))" 0
    fi
fi
$VIRSH start "$B" > "$OUT/start.txt" 2>&1
w=0; until [ "$(timeout 15 $SSH "$B" 'test -e /run/nologin && echo booting || echo ready' 2>/dev/null | grep -a 'booting\|ready' | tail -1)" = ready ] || [ $w -ge 24 ]; do w=$((w+1)); sleep 5; done
echo "STAGE $B booted (polls=$w) at +$(el)s"
MXFS_NODE_LIST=$ALLCSV timeout 60 tools/lio_bench_target.sh login "$B" > "$OUT/relogin.txt" 2>&1
# the module prep left on the node (/root/mxfs.ko.prep), loaded with the rig's
# arguments, as tests/tcp_death_replay.sh's rejoin arm does
MODARGS=$(MXFS_CONFIG=$NN/net/mesh/direct mxfs_rig_modargs) || abort "no module arguments for $NN/net/mesh/direct (tools/configuration.py)" return
RETMODE=${LFR_RETURN:-mount}
RBCMD=""
for kv in ${LFR_B_RET_MODARGS:-}; do k=${kv%%=*}; RBCMD="$RBCMD echo RP_$k=\$(cat /sys/module/mxfs/parameters/$k 2>/dev/null);"; done
measure "$B" 170 "$OUT/B_remount.txt" '^REMOUNT_END$' "B's mount after its return" \
    "echo $MARK-ret > /dev/kmsg; modprobe libcrc32c 2>/dev/null; if grep -q '^mxfs ' /proc/modules; then echo PRELOADED_SV=\$(cat /sys/module/mxfs/srcversion 2>/dev/null); rmmod mxfs; echo RMMOD_RC=\$?; fi; insmod /root/mxfs.ko.prep $MODARGS ${LFR_B_RET_MODARGS:-}; echo INSMOD_RC=\$?; echo LOADED_SV=\$(cat /sys/module/mxfs/srcversion 2>/dev/null); $RBCMD s=\$(date +%s%N); mkdir -p $MNT; timeout 150 mount -t mxfs \$(readlink -f $DEVPATH) $MNT; rc=\$?; e=\$(date +%s%N); echo MOUNT_RC=\$rc MOUNT_MS=\$(( (e-s)/1000000 )); echo REMOUNT_END"
rck "B loaded the lap's module again at its return" "$(field "$OUT/B_remount.txt" LOADED_SV)" "$SV"
for kv in ${LFR_B_RET_MODARGS:-}; do
    k=${kv%%=*}; v=${kv#*=}
    rck "B's $k is $v for this arm" "$(field "$OUT/B_remount.txt" "RP_$k")" "$v"
done
MRC=$(field "$OUT/B_remount.txt" MOUNT_RC); MMS=$(field "$OUT/B_remount.txt" MOUNT_MS)
case "$RETMODE" in
mount)
    rck "B mounted again after its return" "$MRC" 0
    measure "$B" 60 "$OUT/B_sums_after.txt" '^SUMS_END$' "B's files on B after its return" "cd $D/b 2>/dev/null && sha256sum f* 2>/dev/null | sort; echo SUMS_END"
    grep -a '^[0-9a-f]\{64\}  f' "$OUT/B_sums_after.txt" > "$OUT/B_sums_post.txt"
    rck "B's fsynced files read back on B with the sums taken before the cut" \
        "$(cmp -s "$OUT/B_sums.txt" "$OUT/B_sums_post.txt" && echo same || echo differ)" same
    measure "$A" 60 "$OUT/A_after_return.txt" '^ARET_END$' "A on B's files after B's return" \
        "cd $D/b 2>/dev/null && sha256sum f* 2>/dev/null | sort; timeout $OP_BOUND sh -c 'echo after >> $D/b/f1'; echo ARET_WRITE_RC=\$?; echo ARET_END"
    grep -a '^[0-9a-f]\{64\}  f' "$OUT/A_after_return.txt" > "$OUT/A_sums_post.txt"
    rck "A reads B's files with the sums taken before the cut" "$(cmp -s "$OUT/B_sums.txt" "$OUT/A_sums_post.txt" && echo same || echo differ)" same
    rck "A's write to B's file succeeds once B has returned" "$(field "$OUT/A_after_return.txt" ARET_WRITE_RC)" 0
    window_into "$OUT/B_return.txt" "$B" 60 "$MARK-ret"
    window_into "$OUT/A_all.txt" "$A" 60 "$MARK"
    ;;
refused|bound)
    # B's old slice stays blocked by design; what is graded is how its
    # mount ends: refused, and how fast
    window_into "$OUT/B_return.txt" "$B" 60 "$MARK-ret"
    # a destroyed A was read whole before its death (LFR_A_DESTROY)
    [ "$ADESTROYED" = 1 ] || window_into "$OUT/A_all.txt" "$A" 60 "$MARK"
    rck "B's mount was refused (its predecessor's slice is blocked)" "$([ "${MRC:-0}" != 0 ] && echo refused || echo admitted)" refused
    seen=$(grep -a 'P-ADMIT-FINAL-BLOCK-SEEN' "$OUT/B_return.txt" | grep -ac "slot=$BSLOT ")
    refusal=$(cnt "$OUT/B_return.txt" 'mount ABORTED: P-ADMIT-FINAL-BLOCK')
    if [ "$RETMODE" = refused ]; then
        rck "and inside the stall limit (under 30000 ms)" "$([ "${MMS:-999999}" -lt 30000 ] && echo inside || echo over)" inside
        rck "B's barrier read the final block for slot $BSLOT (P-ADMIT-FINAL-BLOCK-SEEN)" "$([ "$seen" -ge 1 ] && echo seen || echo absent)" seen
        rck "and refused on it (mount ABORTED: P-ADMIT-FINAL-BLOCK)" "$([ "$refusal" -ge 1 ] && echo refused || echo absent)" refused
        if [ -n "${LFR_RETURN_VIA:-}" ]; then
            # which of the barrier's two final-block readings refused B
            seen_via=$(grep -a 'P-ADMIT-FINAL-BLOCK-SEEN' "$OUT/B_return.txt" | grep -a "slot=$BSLOT " | grep -ac "via=$LFR_RETURN_VIA ")
            refusal_via=$(grep -a 'mount ABORTED: P-ADMIT-FINAL-BLOCK' "$OUT/B_return.txt" | grep -ac "via=$LFR_RETURN_VIA ")
            rck "B's barrier read it via=$LFR_RETURN_VIA for slot $BSLOT" "$([ "$seen_via" -ge 1 ] && echo seen || echo absent)" seen
            rck "and the refusal names via=$LFR_RETURN_VIA" "$([ "$refusal_via" -ge 1 ] && echo named || echo absent)" named
        fi
    else
        rck "and at the admission bound (60000 ms or more)" "$([ "${MMS:-0}" -ge 60000 ] && echo bound || echo early)" bound
        rck "with no early refusal (no P-ADMIT-FINAL-BLOCK)" "$refusal" 0
    fi
    durable=$(grep -a 'P304-FENCE-BLOCKED-DURABLE ' "$OUT/A_all.txt" | grep -a "slot=$BSLOT " | grep -ac 'cmd_may_have_run=1')
    if [ "${LFR_EXPECT_DURABLE:-1}" = 1 ]; then
        rck "A made the slice's block durable for slot $BSLOT (P304-FENCE-BLOCKED-DURABLE cmd_may_have_run=1)" "$([ "$durable" -ge 1 ] && echo durable || echo absent)" durable
    else
        rck "A kept the slice's block in memory only (no P304-FENCE-BLOCKED-DURABLE for slot $BSLOT)" "$durable" 0
    fi
    rck "B's slice was still neither recovered nor certified on A after the return" \
        "$(( $(cnt "$OUT/A_all.txt" 'P163-RECOVERY-COMPLETE') + $(cnt "$OUT/A_all.txt" 'P236-FENCE-SEALED') + $(cnt "$OUT/A_all.txt" 'EXCLUSION PROVED') ))" 0
    if [ -n "$C" ]; then
        # the survivor that did not run the fence, now perhaps the only member
        # B could join through: it must not have taken B's slice either
        window_into "$OUT/C_all.txt" "$C" 60 "$MARK"
        rck "B's slice was neither recovered nor certified on C after the return" \
            "$(( $(cnt "$OUT/C_all.txt" 'P163-RECOVERY-COMPLETE') + $(cnt "$OUT/C_all.txt" 'P236-FENCE-SEALED') + $(cnt "$OUT/C_all.txt" 'EXCLUSION PROVED') ))" 0
    fi
    if [ -n "$DN" ]; then
        window_into "$OUT/D_all.txt" "$DN" 60 "$MARK"
        rck "B's slice was neither recovered nor certified on D after the return" \
            "$(( $(cnt "$OUT/D_all.txt" 'P163-RECOVERY-COMPLETE') + $(cnt "$OUT/D_all.txt" 'P236-FENCE-SEALED') + $(cnt "$OUT/D_all.txt" 'EXCLUSION PROVED') ))" 0
    fi
    if [ "$AUMOUNTED" = 0 ]; then
        measure "$A" 60 "$OUT/A_after_return.txt" '^ARET_END$' "A on B's files after B's refused return" \
            "cd $D/b 2>/tmp/lfr_aret.err && { ls | grep -c '^f' | sed 's/^/ARET_LISTED=/'; sha256sum f* 2>>/tmp/lfr_aret.err | sort; }; timeout $OP_BOUND sh -c 'echo after >> $D/b/f1' 2>>/tmp/lfr_aret.err; echo ARET_WRITE_RC=\$?; echo ARET_ERR=\$(tr ' \n' '_;' < /tmp/lfr_aret.err | head -c 400); echo ARET_END"
        grep -a '^[0-9a-f]\{64\}  f' "$OUT/A_after_return.txt" > "$OUT/A_sums_post.txt"
        # A's kernel log after these reads too: A_all.txt was taken before them
        window_into "$OUT/A_after_reads.txt" "$A" 60 "$MARK"
        # A took shared grants on B's files with its reads before the cut, and a
        # shared grant excludes every grant that writes, so B can have left nothing
        # in flight under them: A keeps reading them while B's recovery is blocked,
        # whichever node mastered their pages (lapq_rfb1: 16, 22 and 0 of 32 before
        # the entry gate honoured this node's own grant).  A write to one needs
        # the exclusive grant (write_rc): refused while B's page masters it or B
        # held a grant on it at the death, and granted when a live node masters
        # it and B held nothing (lapq_tnp1 lap 1: f1's append went through, and
        # C's reads after the return are graded with it, c_expect).
        ck "A still reads B's $NFILES files after B's refused return, with the sums taken before the cut" \
           "$(cmp -s "$OUT/B_sums.txt" "$OUT/A_sums_post.txt" && echo same || echo differ)" same
        echo "FINDING refused return: seen=$seen refusal=$refusal durable=$durable; A on B's files after: listed=$(field "$OUT/A_after_return.txt" ARET_LISTED) sums=$(wc -l < "$OUT/A_sums_post.txt") write_rc=$(field "$OUT/A_after_return.txt" ARET_WRITE_RC) err=$(field "$OUT/A_after_return.txt" ARET_ERR)"
    else
        echo "FINDING refused return: seen=$seen refusal=$refusal durable=$durable via_command=$(grep -a 'P-ADMIT-FINAL-BLOCK-SEEN' "$OUT/B_return.txt" | grep -a "slot=$BSLOT " | grep -ac 'via=command ') via_taken_over=$(grep -a 'P-ADMIT-FINAL-BLOCK-SEEN' "$OUT/B_return.txt" | grep -a "slot=$BSLOT " | grep -ac 'via=taken-over ') key_not_counted=$(cnt "$OUT/B_return.txt" 'P-ADMIT-FINAL-BLOCK-KEY ') basis=$(cnt "$OUT/B_return.txt" 'P-ADMIT-FINAL-BLOCK-BASIS '); A $([ "$ADESTROYED" = 1 ] && echo "was destroyed" || echo "unmounted") before the return, so no reads after it"
    fi
    ;;
*)
    abort "LFR_RETURN=$RETMODE: expected mount, refused or bound" return
    ;;
esac
echo "FINDING return: mount rc=$MRC ms=$MMS; B's lines: P238=$(cnt "$OUT/B_return.txt" 'P238-') succession=$(cnt "$OUT/B_return.txt" 'SUCCESSION\|own-earlier-boot\|OWN-BOOT') recovered=$(cnt "$OUT/B_return.txt" 'P163-RECOVERY-COMPLETE') barrier_wait=[$(grep -aoE 'P-ADMIT-[A-Z-]+|mount ABORTED: [A-Z0-9-]+' "$OUT/B_return.txt" | sort | uniq -c | tr -s ' ' | tr '\n' ';')]; A after the return: recovered=$(cnt "$OUT/A_all.txt" 'P163-RECOVERY-COMPLETE') sealed=$(cnt "$OUT/A_all.txt" 'P236-FENCE-SEALED') at +$(el)s"
[ -n "$C" ] && c_reads ret "after B's return"
for n in $ALLN; do
    if [ "$ADESTROYED" = 1 ] && [ "$n" = "$A" ]; then
        echo "STAGE $A was destroyed before the return: no unmount to take"
        continue
    fi
    measure "$n" 90 "$OUT/${n}_umount.txt" '^UMOUNT_END$' "the unmount of $n" \
        "timeout 60 umount $MNT; echo UMOUNT_RC=\$?; echo MOUNTED=\$(grep -c ' $MNT mxfs ' /proc/mounts); echo UMOUNT_END"
    if [ "$RETMODE" != mount ] && [ "$n" = "$B" ]; then
        rck "$B holds no mount at the end (its mount was refused)" "$(field "$OUT/${n}_umount.txt" MOUNTED)" 0
    elif [ "$AUMOUNTED" = 1 ] && [ "$n" = "$A" ]; then
        rck "$A holds no mount at the end (it unmounted before the return)" "$(field "$OUT/${n}_umount.txt" MOUNTED)" 0
    else
        rck "$n unmounted cleanly at the end" "$(field "$OUT/${n}_umount.txt" UMOUNT_RC)" 0
    fi
done
# A's whole lap, the end of it included (A_all.txt stops at B's return); a
# destroyed A's was taken just before its death
[ "$ADESTROYED" = 1 ] || window_into "$OUT/A_end.txt" "$A" 60 "$MARK"
[ -n "$C" ] && window_into "$OUT/C_end.txt" "$C" 60 "$MARK"
[ -n "$DN" ] && window_into "$OUT/D_end.txt" "$DN" 60 "$MARK"

# ---- 8. the whole lap's health on every node
for n in $ALLN; do
    f=$OUT/A_end.txt; [ "$n" = "$B" ] && f=$OUT/B_return.txt; [ "$n" = "$C" ] && f=$OUT/C_end.txt
    [ -n "$DN" ] && [ "$n" = "$DN" ] && f=$OUT/D_end.txt
    ck "no BUG/Oops/GPF on $n" "$(grep -ac 'BUG:\|Oops\|general protection' "$f")" 0
    ck "no corruption reported on $n" "$(grep -ac 'Corruption of in-memory\|Corruption detected\|Structure needs cleaning\|CRC error\|bad CRC' "$f")" 0
done

echo "=== lio_fence_refusal label=$LABEL fails=$fails return_fails=$rfails wall=$(el)s evidence=$OUT ==="
if [ $fails = 0 ] && [ $rfails = 0 ] && [ -n "$VAC_REASON" ]; then
    echo "VACUOUS: $VAC_REASON"
    echo "RESULT: VACUOUS label=$LABEL reason=$(echo "$VAC_REASON" | tr ' ' '_' | cut -c1-120) evidence=$OUT"; exit 3
fi
[ $fails = 0 ] && [ $rfails = 0 ] && { echo "RESULT: PASS label=$LABEL evidence=$OUT"; exit 0; }
echo "RESULT: FAIL label=$LABEL fails=$fails return_fails=$rfails evidence=$OUT"; exit 1
