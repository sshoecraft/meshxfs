#!/bin/bash
# tests/dir_owed_nested_lap.sh — a directory's owed reload, and the operations
# admitted beside a pending release that do not wait for it
# (D-2NETMESH-MPATH-PATH-FENCE-DEGRADED-READBACK-OF-ACKED-FILES-FAILED-73C1E8),
# on two nodes of the network lock manager.
#
# THE HAZARD.  A directory whose reload bailed (its i_lock contended) carries the
# reload as owed, and mxfs_dlm_ilock_begin's owed-reload gate holds an operation
# until the reload lands, failing a lookup EIO after dir_owed_reload_wait_ms.  The
# gate sits at the cached-grant fast path and at the slow path's end.  Beside a
# pending release (state BAST: an acquire that ended stale released the
# directory itself, and the release waits for the counted holders) a
# directory's fast path is closed, and the nested-hold guard (P79-NESTADMIT) and
# the transition wait's re-checks admit each new operation and return without
# the gate.  Those operations run on the fork whose reload is owed, and their
# shared i_lock holds keep the gate's own reload (i_lock taken exclusively by
# trylock) from landing.  Seen on 2/net/mesh/mpath path_fence_degraded: a
# rejoined node read a peer's 9056 files with 16 threads; two lookups waited the
# full 10 s and failed EIO while 10-14 nested-admitted lookups held i_lock.
#
# THE SCHEDULE.  Node A (the group's first) makes directory D with NFILES files
# of SIZE bytes each (contents derived from the label and the file's number) and
# syncs.  B arms dbg_dir_reload_bail_pct (TEST ONLY: that share of B's directory
# reloads bail as if i_lock were contended, so owed reloads and stale acquires
# are frequent) and, on both nodes, the arm's dir_owed_gate_nested.  Then ROUNDS
# times: B unmounts and mounts (a cold cache, as the rejoined node had) and reads
# every file of D with WORKERS threads, checking each one's bytes, while A
# creates and removes a name of its own in D every CHURN_GAP_MS.  A's changes
# make B release D and take it again, reloading it, with B's readers counted on
# it: the pending release beside an owed reload that the defect needs.  Without
# A (lap donc1, CHURN_GAP_MS=0) B kept its cached grant all three rounds, logged
# no P79-NESTADMIT and never reached the condition.
#   ARM=ctl  dir_owed_gate_nested=0: operations admitted beside the pending
#            release are served from the bailed fork (P-DIR-OWED-BYPASS); the
#            defect's signature is a lookup refused EIO at the gate's bound
#            (dir_owed_refused_n, P958-LOOKUP-REFUSED).
#   ARM=fix  dir_owed_gate_nested=1 (the default): those operations wait in the
#            gate too; no refusal, no reload left unlanded, every file read back
#            with its bytes in every round, no shutdown, cold chk_mxfs -n clean.
# EXPOSED only when operations admitted beside a pending release found a reload
# owed (dir_owed_nested_n, counted in both arms); otherwise ABORT.
#
# WAIT_MS=<ms> writes dir_owed_reload_wait_ms (the gate's bound before it
# refuses a lookup EIO; 10000 by default) on B for the lap and puts B's own
# value back on exit.  Both arms take the same bound.  At the default bound the
# control's gated waits reached 823 ms behind the bypassing readers and landed,
# so the refusal itself is reached only with a bound below those waits; the
# fix's worst wait was 22.5 ms.  STALE_LOG=1 sets dbg_stale_dir_op_log on B, so
# every lookup or listing served from a base B knows is stale is named
# (P-STALE-DIR-OP: op, state, stale_src, owed, comm), and the lap tallies them.
# STALE_LOG=2 also has B read the directory's platter inode at each of the first
# 4000 and compare its changecount with the in-core one (plat=CURRENT, STALE: a
# peer change B had not loaded, AHEAD, DIFFERS, UNREAD): the stale mark says only
# that B may be behind, and a mark left on a current base counts the same
# (D-RELEASE-THAT-ABORTS-LEAVES-THE-DIR-STALE-MARK-ON-THE-GRANT-IT-KEPT).  Every
# arm but the owed-gate control is then graded on no plat=STALE.
#
# HOLD_US=<us> has every lookup of D on B hold D's i_lock shared that long
# after its search (dbg_dir_lookup_hold_ino/_us, TEST ONLY), the way the
# degraded row's slow directory reads held it: there 10-14 lookups held it at
# once while the owed reload, which takes it exclusively by trylock, never got
# it.  On this pair's fast LUN the control's gated waits stayed under 0.9 s
# without it.  With HOLD_US the lap also requires the holds to have happened
# (dbg_dir_lookup_hold_n moved).
#
# RESTORE=0|1 writes rel_abort_restores_stale on both nodes for the lap
# (D-RELEASE-THAT-ABORTS-LEAVES-THE-DIR-STALE-MARK-ON-THE-GRANT-IT-KEPT): 0 leaves
# the stale mark an aborted release set on the grant it kept (stale_src 5), as
# before; 1 puts back the mark the release found.  AB=relstale grades it, with
# STALE_LOG >= 1 so each lookup on a marked base is named: EXPOSED when B's
# releases aborted (P15-REL-ABORT); 0 must show lookups on the release's own
# mark (stale_src=5); 1 must show restores (rel_abort_stale_restored_n), no
# stale_src=5 lookup, and with STALE_LOG=2 no plat=STALE.
#
# BAST_WAIT=0|1 writes dir_bast_arrival_wait on both nodes for the lap
# (D-DIR-PEER-ACQUIRE-WAITS-OUT-A-LOOKUP-STREAM-ADMITTED-BESIDE-ITS-PENDING-RELEASE):
# 0 admits a directory request from a task holding none of its i_lock beside a
# peer's pending release, as before (the control: A's create/remove waits out
# B's whole read-back, 44.2 s with NFILES=27000 ROUNDS=1); 1 holds it until the
# release has run (bounded by dir_bast_arrival_wait_ms).  With BAST_WAIT set
# the exposure is a request meeting a pending release (dir_bast_beside_n +
# dir_bast_arrival_held_n on B), the owed-reload checks are reported as
# before, and the arm is graded on A's worst pair against the 30 s stall limit,
# B's read-back, and the counters: 0 must show requests admitted beside the
# release; 1 must show requests held, none admitted beside it, none at the bound.
#
# SDGEN=0|1 writes selfdemote_gen_check on both nodes for the lap
# (D-ACQUIRE-IN-FLIGHT-COMPLETES-ON-THE-EX-ITS-OWN-NODE-RELEASED): 0 keeps a
# self-demote's acquire-in-flight exemption when it enters on another grant than
# the one its EDEADLK recovery named, as before; 1 lets the abort keep that
# grant.  AB=sdgen grades it on both nodes' kernel logs, with STALE_LOG=2 so B's
# lookups on a base the platter shows was behind are counted (ARM=fix keeps the
# owed-reload gate on in both arms).  Each stale self-demote is graded by what it
# decided (tests/sdgen_regrade.py --kv): it is on the acquirer's EX when it
# entered with an acquire in flight and the EX either held (held_mode=5) or in
# core at its decision (mode=5; the release reads its held mode at its top, so
# an entry whose acquirer was granted during its drain prints held_mode=3
# mode=5), and DECISIVE when its decision met no holder (ex=pr=pin=0), since a
# held grant aborts the release in both arms before the acquire-in-flight rule
# matters.  EXPOSED when at least one entry is decisive.  0 must show the
# record's failure: a decisive entry released the EX under the acquire
# (P-REL-COMMIT-UNDER-ACQ self_demote=1 on the EX) and the acquire installed its
# mode over it (P-ACQ-MODE-LOWERED); and every such commit followed a stale
# self-demote of the same inode (the record's hypothesis H-ACQ1).  B's lookups at
# EX on a base behind the platter (plat=STALE dlm_mode=5) are the failure's
# symptom and are reported, not required: in the control lap that reproduced it
# (sdb1c1) none landed in the window.  1 must show a decisive entry kept for the
# acquire in flight (P15-REL-ACQ-INFLIGHT, ex=pr=pin=0), no EX released that way
# and no mode lowered.
#
# SDLATE=<ms> writes dbg_selfdemote_late_ms on both nodes for the lap, the same
# in both arms (test only; 0 off).  On builds after 0A0F325E0EEE268C93E17B3 a
# self-demote late enough to enter on the acquirer's new grant came in about one
# lap in thirty (it ran 368 ms late in the lap that first showed the failure):
# armed, a directory's EDEADLK self-demote waits, with its demoter claim held,
# until its grant generation moves past the one it was asked to drop or SDLATE
# ms pass, so the stale entry the A/B grades comes in most laps.  B's counters
# dbg_selfdemote_late_n (held) and dbg_selfdemote_late_moved_n (the generation
# moved before it ran) are reported; it changes when the self-demote runs, not
# what it decides.
#
# SDLATE_ON=both|B (both by default) names the nodes SDLATE is written on; on
# the other node the knob is written 0.  Armed on both, the lever held A's
# self-demotes far more than B's (255-277 holds a lap, all but 4-6 of them on A,
# 2026-11-04), and A's grant cannot move while B holds the directory PR, so no
# hold saw its generation move and the race it was meant to widen slowed down
# instead.  The failure graded here is B's (its acquire in flight), so B alone
# is the lever's node; A's self-demotes then drain at their natural pace and
# B's convert can be granted while B's own self-demote is held.
#
# SDQUIESCE=<ms> writes dbg_selfdemote_quiesce_ms on the nodes SDLATE_ON names
# (0 on the other), the same in both arms (test only; 0 off).  With SDLATE=400 on
# B a stale self-demote on the acquirer's EX came in every lap of lapq_sdb1-2,
# but 13 of its 14 decisions met B's readers still holding the directory
# (pr=1-10), so neither arm decided anything.  Armed, a stale directory
# self-demote waits after its drain, before its decision, until the inode's EX,
# PR and pin counts read zero or SDQUIESCE ms pass, with no lock held.  B's
# counters dbg_selfdemote_quiesce_n (held) and dbg_selfdemote_quiesce_zero_n (saw
# zero holders) are reported; it changes when the decision runs, not what it
# decides.
#
# P74CAP=<lines> writes dbg_p74_grant_cap on both nodes for the lap (8000 by
# default per module load), so every grant of the lap reaches the kernel log and
# tests/stale_op_timeline.py can place each stale-marked lookup against the
# lock's grant generations; 8000 ran out inside a lap reading 27000 files back.
#
# VERIFY_S=<s> is the bound on each round's read-back (110 by default, the
# budget below).  A read-back killed at it is a failure of that round: nothing
# it read counts as read back, verify_overran counts it, and the lap goes on to
# grade everything else.  Two shipped-configuration laps (dpkb2, dpkb3) passed
# 110 s and were recorded ABORT stage=capture instead, the overrun lost
# (D-DIR-OWED-NESTED-LAP-RECORDS-A-READBACK-OVERRUN-AS-A-CAPTURE-ABORT).
#
# Derived time budget: prep (run.sh's own prep_cluster budget, 30 s measured
# for this pair) + the tree (9000 creates and 4 KiB writes on the node holding
# the directory: 10.4 s measured, donc1) + ROUNDS=3 x (a remount ~10 s, the
# read-back: 9056 files took 15 s on the rejoined node, 10.8-13.3 s here
# without A's churn, ~20 s allowed with it, counters and the churn's stop
# ~5 s) ~105 s + the windows ~20 s + two unmounts <=90 s + the cold check
# (170 s) => ~430 s worst case; caller bound 540 s.  A timeout IS a failure.
#
# Usage: ARM=ctl|fix [NFILES=9000] [ROUNDS=3] [WORKERS=16] [BAILPCT=50]
#            [SIZE=4096] [CHURN_GAP_MS=50] [PREP=1] [WAIT_MS=<ms>] [STALE_LOG=0|1|2]
#            [BAST_WAIT=0|1] [HOLD_US=<us>] [RESTORE=0|1] [SDGEN=0|1] [VERIFY_S=110]
#            [P74CAP=<lines>] [SDLATE=<ms>] [SDLATE_ON=both|B] [SDQUIESCE=<ms>]
#            [AB=owed|starve|relstale|sdgen] [MXFS_CONFIG=2/net/mesh/direct]
#            tests/dir_owed_nested_lap.sh <label> [group=g2d]
# MXFS_CONFIG names the 2-node configuration the prep forms (2/net/mesh/direct by
# default, as before).  2/disk/caw/direct is the CAW lock manager's: it reports no
# grant generation, so there the self-demote levers wait on the in-core mode and a
# stale self-demote is named P-SELFDEMOTE-STALE by=mode, which
# tests/sdgen_regrade.py grades like any other
# (D-ACQUIRE-IN-FLIGHT-COMPLETES-ON-THE-EX-ITS-OWN-NODE-RELEASED's CAW reach).
# Exit 0 = the arm's expectation met, 1 = not met, 2 = ABORT.
set -u
LABEL=${1:?label}; GROUP=${2:-g2d}
ARM=${ARM:-}
case "$ARM" in ctl|fix) ;; *) echo "ABORT: ARM must be ctl or fix (got '$ARM')"; exit 2 ;; esac
NFILES=${NFILES:-9000}; ROUNDS=${ROUNDS:-3}; WORKERS=${WORKERS:-16}
BAILPCT=${BAILPCT:-50}; SIZE=${SIZE:-4096}; PREP=${PREP:-1}
CHURN_GAP_MS=${CHURN_GAP_MS:-50}
WAIT_MS=${WAIT_MS:-}; STALE_LOG=${STALE_LOG:-0}
case "$WAIT_MS" in ''|[1-9]*) ;; *) echo "ABORT: WAIT_MS must be a positive number of ms (got '$WAIT_MS')"; exit 2 ;; esac
case "$WAIT_MS" in *[!0-9]*) echo "ABORT: WAIT_MS must be a positive number of ms (got '$WAIT_MS')"; exit 2 ;; esac
case "$STALE_LOG" in 0|1|2) ;; *) echo "ABORT: STALE_LOG must be 0, 1 or 2 (got '$STALE_LOG')"; exit 2 ;; esac
VERIFY_S=${VERIFY_S:-110}
case "$VERIFY_S" in ''|*[!0-9]*|0) echo "ABORT: VERIFY_S must be a positive number of seconds (got '$VERIFY_S')"; exit 2 ;; esac
P74CAP=${P74CAP:-}
case "$P74CAP" in ''|[1-9]|[1-9][0-9]*) ;; *) echo "ABORT: P74CAP must be a positive number of lines (got '$P74CAP')"; exit 2 ;; esac
case "$P74CAP" in *[!0-9]*) echo "ABORT: P74CAP must be a positive number of lines (got '$P74CAP')"; exit 2 ;; esac
HOLD_US=${HOLD_US:-0}
case "$HOLD_US" in ''|*[!0-9]*) echo "ABORT: HOLD_US must be a number of microseconds (got '$HOLD_US')"; exit 2 ;; esac
[ "$HOLD_US" -le 100000 ] || { echo "ABORT: HOLD_US is at most 100000 (got '$HOLD_US')"; exit 2; }
BAST_WAIT=${BAST_WAIT:-}
case "$BAST_WAIT" in ''|0|1) ;; *) echo "ABORT: BAST_WAIT must be 0 or 1 (got '$BAST_WAIT')"; exit 2 ;; esac
RESTORE=${RESTORE:-}
case "$RESTORE" in ''|0|1) ;; *) echo "ABORT: RESTORE must be 0 or 1 (got '$RESTORE')"; exit 2 ;; esac
SDGEN=${SDGEN:-}
case "$SDGEN" in ''|0|1) ;; *) echo "ABORT: SDGEN must be 0 or 1 (got '$SDGEN')"; exit 2 ;; esac
SDLATE=${SDLATE:-}
case "$SDLATE" in ''|[0-9]|[1-9][0-9]|[1-9][0-9][0-9]|[1-9][0-9][0-9][0-9]) ;; *) echo "ABORT: SDLATE must be 0-9999 ms (got '$SDLATE')"; exit 2 ;; esac
SDLATE_ON=${SDLATE_ON:-both}
case "$SDLATE_ON" in both|B) ;; *) echo "ABORT: SDLATE_ON must be both or B (got '$SDLATE_ON')"; exit 2 ;; esac
SDQUIESCE=${SDQUIESCE:-}
case "$SDQUIESCE" in ''|[0-9]|[1-9][0-9]|[1-9][0-9][0-9]|[1-9][0-9][0-9][0-9]) ;; *) echo "ABORT: SDQUIESCE must be 0-9999 ms (got '$SDQUIESCE')"; exit 2 ;; esac
# which A/B the lap grades: owed (the owed-reload gate, ARM's switch; the
# default), starve (dir_bast_arrival_wait, BAST_WAIT's switch), relstale
# (rel_abort_restores_stale, RESTORE's) or sdgen (selfdemote_gen_check, SDGEN's)
AB=${AB:-owed}
case "$AB" in
    owed) ;;
    starve) [ -n "$BAST_WAIT" ] || { echo "ABORT: AB=starve needs BAST_WAIT=0 or 1"; exit 2; } ;;
    relstale) [ -n "$RESTORE" ] || { echo "ABORT: AB=relstale needs RESTORE=0 or 1"; exit 2; }
              [ "$STALE_LOG" != 0 ] || { echo "ABORT: AB=relstale needs STALE_LOG=1 or 2 (the lookups on a marked base are what it counts)"; exit 2; } ;;
    sdgen) [ -n "$SDGEN" ] || { echo "ABORT: AB=sdgen needs SDGEN=0 or 1"; exit 2; }
           [ "$STALE_LOG" = 2 ] || { echo "ABORT: AB=sdgen needs STALE_LOG=2 (the lookups on a base behind the platter are its symptom)"; exit 2; } ;;
    *) echo "ABORT: AB must be owed, starve, relstale or sdgen (got '$AB')"; exit 2 ;;
esac
cd "$(dirname "$0")/.." || exit 2
SSH=tools/mxfs_sshpass.sh
MNT=${MXFS_MNT:-/mnt/shared}
P=/sys/module/mxfs/parameters
read -r N1 N2 rest <<< "$(tools/mxfs_lab.sh group "$GROUP")"
[ -n "${N1:-}" ] && [ -n "${N2:-}" ] || { echo "ABORT: group $GROUP has no two nodes"; exit 2; }
export MXFS_NODE_LIST="$(tools/mxfs_lab.sh group "$GROUP" | tr -s ' ' ',')"
. "$(dirname "$0")/lib/runlock.sh"
vmhold_take "dir_owed_nested $LABEL" "$N1" "$N2" || { echo "ABORT: could not hold the VMs $N1 $N2"; exit 2; }
( setsid tools/vm_pool.sh release --after $$ "$N1" "$N2" </dev/null >/dev/null 2>&1 & )
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_downest_$LABEL
mkdir -p "$OUT"
t0=$(date +%s); el() { echo $(( $(date +%s) - t0 )); }
SV=$(modinfo -F srcversion mxfs.ko 2>/dev/null)
GATE=$([ "$ARM" = ctl ] && echo 0 || echo 1)
A=$N1; B=$N2
echo "=== dir_owed_nested label=$LABEL arm=$ARM dir_owed_gate_nested=$GATE nfiles=$NFILES rounds=$ROUNDS workers=$WORKERS bailpct=$BAILPCT size=$SIZE churn_gap_ms=$CHURN_GAP_MS wait_ms=${WAIT_MS:-default} stale_log=$STALE_LOG bast_wait=${BAST_WAIT:-unset} hold_us=$HOLD_US restore=${RESTORE:-unset} sdgen=${SDGEN:-unset} config=${MXFS_CONFIG:-2/net/mesh/direct} group=$GROUP A=$A B=$B sv=$SV out=$OUT $(date -u +%FT%TZ) ==="
if [ "$PREP" = 1 ]; then
    # No outer timeout: run.sh grades prep_cluster against its own budget.
    MXFS_FORCE_PREP=1 ./run.sh "${MXFS_CONFIG:-2/net/mesh/direct}" --group "$GROUP" prep_cluster > "$OUT/prep.log" 2>&1; prc=$?
    echo "  MEASURED prep: rc=$prc $(grep -a 'prep_cluster OK' "$OUT/prep.log" | tail -1 | cut -c1-160)"
    [ "$prc" = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=prep rc=$prc evidence=$OUT"; exit 2; }
fi
. "$(dirname "$0")/lib/rig.sh"
fails=0
MARK="DON-$LABEL-$$"
KF=/root/downest.$LABEL.kmsg
VF=/root/downest.$LABEL.verify.py
CF=/root/downest.$LABEL.churn.py
STOPF=/root/downest.$LABEL.stop

# every node: this tree's build, the switches and counters this lap reads, mounted
for n in $A $B; do
    value_now_into info "$n" 20 "$OUT/info_$n.txt" '^INFO ' "the build and switches on $n" \
        "echo INFO sv=\$(cat /sys/module/mxfs/srcversion) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) gate=\$(test -w $P/dir_owed_gate_nested && echo 1 || echo 0) bail=\$(test -w $P/dbg_dir_reload_bail_pct && echo 1 || echo 0) cnt=\$(test -r $P/dir_owed_nested_n && test -r $P/stale_dir_op_n && test -r $P/dir_owed_refused_n && echo 1 || echo 0) wait=\$(test -w $P/dir_owed_reload_wait_ms && echo 1 || echo 0) slog=\$(test -w $P/dbg_stale_dir_op_log && echo 1 || echo 0) end"
    echo "  $info ($n)"
    [[ "$info" == *"sv=$SV "* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=build ($n srcversion is not the tree's $SV) evidence=$OUT"; exit 2; }
    [[ "$info" == *" m=1 gate=1 bail=1 cnt=1 wait=1 slog=1 end"* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: not mounted, or a switch or counter is missing) evidence=$OUT"; exit 2; }
    if [ -n "$BAST_WAIT" ]; then
        value_now_into dbinfo "$n" 15 "$OUT/dbinfo_$n.txt" '^DBINFO ' "dir_bast_arrival_wait on $n" \
            "echo DBINFO sw=\$(test -w $P/dir_bast_arrival_wait && echo 1 || echo 0) cnt=\$(test -r $P/dir_bast_beside_n && test -r $P/dir_bast_arrival_held_n && test -r $P/dir_bast_arrival_expired_n && test -r $P/dir_bast_nested_n && echo 1 || echo 0) end"
        [[ "$dbinfo" == *" sw=1 cnt=1 end"* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: dir_bast_arrival_wait or its counters are missing: $dbinfo) evidence=$OUT"; exit 2; }
    fi
    if [ -n "$RESTORE" ]; then
        value_now_into rinfo "$n" 15 "$OUT/rinfo_$n.txt" '^RINFO ' "rel_abort_restores_stale on $n" \
            "echo RINFO sw=\$(test -w $P/rel_abort_restores_stale && test -r $P/rel_abort_stale_restored_n && echo 1 || echo 0) end"
        [[ "$rinfo" == *" sw=1 end"* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: rel_abort_restores_stale or its counter is missing: $rinfo) evidence=$OUT"; exit 2; }
    fi
    if [ -n "$SDGEN" ]; then
        value_now_into sinfo "$n" 15 "$OUT/sinfo_$n.txt" '^SDINFO ' "selfdemote_gen_check on $n" \
            "echo SDINFO sw=\$(test -w $P/selfdemote_gen_check && test -r $P/selfdemote_stale_n && test -r $P/acq_mode_lowered_n && echo 1 || echo 0) end"
        [[ "$sinfo" == *" sw=1 end"* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: selfdemote_gen_check or its counters are missing: $sinfo) evidence=$OUT"; exit 2; }
    fi
    if [ -n "$SDLATE" ]; then
        value_now_into slinfo "$n" 15 "$OUT/slinfo_$n.txt" '^SLINFO ' "dbg_selfdemote_late_ms on $n" \
            "echo SLINFO sw=\$(test -w $P/dbg_selfdemote_late_ms && test -r $P/dbg_selfdemote_late_n && test -r $P/dbg_selfdemote_late_moved_n && echo 1 || echo 0) end"
        [[ "$slinfo" == *" sw=1 end"* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: dbg_selfdemote_late_ms or its counters are missing: $slinfo) evidence=$OUT"; exit 2; }
    fi
    if [ -n "$SDQUIESCE" ]; then
        value_now_into sqinfo "$n" 15 "$OUT/sqinfo_$n.txt" '^SQINFO ' "dbg_selfdemote_quiesce_ms on $n" \
            "echo SQINFO sw=\$(test -w $P/dbg_selfdemote_quiesce_ms && test -r $P/dbg_selfdemote_quiesce_n && test -r $P/dbg_selfdemote_quiesce_zero_n && echo 1 || echo 0) end"
        [[ "$sqinfo" == *" sw=1 end"* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: dbg_selfdemote_quiesce_ms or its counters are missing: $sqinfo) evidence=$OUT"; exit 2; }
    fi
    if [ -n "$P74CAP" ]; then
        value_now_into pinfo "$n" 15 "$OUT/pinfo_$n.txt" '^P74INFO ' "dbg_p74_grant_cap on $n" \
            "echo P74INFO sw=\$(test -w $P/dbg_p74_grant_cap && echo 1 || echo 0) end"
        [[ "$pinfo" == *" sw=1 end"* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: dbg_p74_grant_cap is missing: $pinfo) evidence=$OUT"; exit 2; }
    fi
    if [ "$HOLD_US" -gt 0 ] && [ "$n" = "$B" ]; then
        value_now_into hinfo "$n" 15 "$OUT/hinfo_$n.txt" '^HINFO ' "the lookup hold on $n" \
            "echo HINFO sw=\$(test -w $P/dbg_dir_lookup_hold_ino && test -w $P/dbg_dir_lookup_hold_us && test -r $P/dbg_dir_lookup_hold_n && echo 1 || echo 0) end"
        [[ "$hinfo" == *" sw=1 end"* ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=switches ($n: dbg_dir_lookup_hold_ino/_us/_n are missing: $hinfo) evidence=$OUT"; exit 2; }
    fi
done
mxfs_dev_resolve "$A"; MXFS_DEV=$MXFS_DEV_RESOLVED
mxfs_dev_resolve "$B"; BDEV=$MXFS_DEV_RESOLVED

for n in $A $B; do
    rs 15 "$n" "for p in /root/downest.*.kmsg.pid; do [ -f \"\$p\" ] && kill \$(cat \"\$p\") 2>/dev/null; done; rm -f /root/downest.*.kmsg /root/downest.*.kmsg.pid /root/downest.*.verify.py /root/downest.*.churn.py /root/downest.*.churn.out.* /root/downest.*.stop" > /dev/null 2>&1
    kmsg_follow_start "$n" "$MARK" "$KF"
done
win() { window_into "$1" "$2" 30 "$MARK" "$KF"; }
WAIT_ORIG=
restore() {
    # the switches back to their defaults, B's gate bound back to its own
    # value, the followers stopped and deleted
    for n in $A $B; do
        rs 15 "$n" "touch $STOPF; echo 1 > $P/dir_owed_gate_nested; echo 0 > $P/dbg_dir_reload_bail_pct; echo 0 > $P/dbg_stale_dir_op_log; kill \$(cat $KF.pid 2>/dev/null) 2>/dev/null; rm -f $KF $KF.pid $VF $CF" > /dev/null 2>&1
    done
    [ -n "$WAIT_ORIG" ] && rs 15 "$B" "echo $WAIT_ORIG > $P/dir_owed_reload_wait_ms" > /dev/null 2>&1
    [ "$HOLD_US" -gt 0 ] && rs 15 "$B" "echo 0 > $P/dbg_dir_lookup_hold_us; echo 0 > $P/dbg_dir_lookup_hold_ino" > /dev/null 2>&1
    if [ -n "$BAST_WAIT" ]; then
        for n in $A $B; do rs 15 "$n" "echo 1 > $P/dir_bast_arrival_wait" > /dev/null 2>&1; done
    fi
    if [ -n "$RESTORE" ]; then
        for n in $A $B; do rs 15 "$n" "echo 1 > $P/rel_abort_restores_stale" > /dev/null 2>&1; done
    fi
    if [ -n "$SDGEN" ]; then
        for n in $A $B; do rs 15 "$n" "echo 1 > $P/selfdemote_gen_check" > /dev/null 2>&1; done
    fi
    if [ -n "$SDLATE" ]; then
        for n in $A $B; do rs 15 "$n" "echo 0 > $P/dbg_selfdemote_late_ms" > /dev/null 2>&1; done
    fi
    if [ -n "$SDQUIESCE" ]; then
        for n in $A $B; do rs 15 "$n" "echo 0 > $P/dbg_selfdemote_quiesce_ms" > /dev/null 2>&1; done
    fi
    if [ -n "$P74CAP" ]; then
        for n in $A $B; do rs 15 "$n" "echo 8000 > $P/dbg_p74_grant_cap" > /dev/null 2>&1; done
    fi
}
trap restore EXIT

# ── 1. D with NFILES files on A, synced
R=$MNT/.downest_$LABEL; D=$R/d
measure "$A" 240 "$OUT/tree.txt" '^TREE ' "the directory on $A" "python3 - <<'EOF'
import hashlib, os, time
r, d, n, size, label = '$R', '$D', $NFILES, $SIZE, '$LABEL'
t = time.time()
os.mkdir(r)
os.mkdir(d)
for i in range(n):
    seed = hashlib.sha256(('%s:%d' % (label, i)).encode()).digest()
    data = (seed * (size // len(seed) + 1))[:size]
    fd = os.open(os.path.join(d, 'f%07d' % i), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644)
    try:
        os.write(fd, data)
    finally:
        os.close(fd)
os.sync()
print('TREE d_ino=%d entries=%d d_size=%d ms=%d' % (os.stat(d).st_ino, len(os.listdir(d)), os.stat(d).st_size, int((time.time() - t) * 1000)))
EOF"
tree=$(grep -a '^TREE ' "$OUT/tree.txt")
echo "  A $tree (+$(el)s)"
ck "A made D's files" "$(echo "$tree" | grep -ao 'entries=[0-9]*')" "entries=$NFILES"
DINO=$(echo "$tree" | grep -ao 'd_ino=[0-9]*' | cut -d= -f2)

# ── 2. the arm's switches; the bail on B only (B's reloads are the ones read)
for n in $A $B; do
    bp=$([ "$n" = "$B" ] && echo "$BAILPCT" || echo 0)
    sl=$([ "$n" = "$B" ] && echo "$STALE_LOG" || echo 0)
    value_now_into armed "$n" 15 "$OUT/arm_$n.txt" '^ARMED ' "the switches on $n" \
        "echo $GATE > $P/dir_owed_gate_nested && echo $bp > $P/dbg_dir_reload_bail_pct && echo $sl > $P/dbg_stale_dir_op_log && echo ARMED gate=\$(cat $P/dir_owed_gate_nested) bail=\$(cat $P/dbg_dir_reload_bail_pct) slog=\$(cat $P/dbg_stale_dir_op_log) wait_ms=\$(cat $P/dir_owed_reload_wait_ms)"
    echo "  $n $armed"
    ck "$n: dir_owed_gate_nested is the arm's ($ARM)" "$(echo "$armed" | grep -ao 'gate=[0-9]*')" "gate=$GATE"
    ck "$n: dbg_dir_reload_bail_pct is set" "$(echo "$armed" | grep -ao 'bail=[0-9]*')" "bail=$bp"
    ck "$n: dbg_stale_dir_op_log is the lap's" "$(echo "$armed" | grep -ao 'slog=[0-9]*')" "slog=$sl"
    if [ -n "$BAST_WAIT" ]; then
        value_now_into dbarm "$n" 15 "$OUT/dbarm_$n.txt" '^DBARMED ' "dir_bast_arrival_wait on $n" \
            "echo $BAST_WAIT > $P/dir_bast_arrival_wait && echo DBARMED dba=\$(cat $P/dir_bast_arrival_wait) dba_ms=\$(cat $P/dir_bast_arrival_wait_ms)"
        echo "  $n $dbarm"
        ck "$n: dir_bast_arrival_wait is the lap's" "$(echo "$dbarm" | grep -ao 'dba=[0-9]*')" "dba=$BAST_WAIT"
    fi
    if [ -n "$RESTORE" ]; then
        value_now_into rarm "$n" 15 "$OUT/rarm_$n.txt" '^RARMED ' "rel_abort_restores_stale on $n" \
            "echo $RESTORE > $P/rel_abort_restores_stale && echo RARMED restore=\$(cat $P/rel_abort_restores_stale)"
        echo "  $n $rarm"
        ck "$n: rel_abort_restores_stale is the lap's" "$(echo "$rarm" | grep -ao 'restore=[0-9]*')" "restore=$RESTORE"
    fi
    if [ -n "$SDGEN" ]; then
        value_now_into sarm "$n" 15 "$OUT/sarm_$n.txt" '^SDARMED ' "selfdemote_gen_check on $n" \
            "echo $SDGEN > $P/selfdemote_gen_check && echo SDARMED sdgen=\$(cat $P/selfdemote_gen_check) sdstale=\$(cat $P/selfdemote_stale_n) lowered=\$(cat $P/acq_mode_lowered_n)"
        echo "  $n $sarm"
        ck "$n: selfdemote_gen_check is the lap's" "$(echo "$sarm" | grep -ao 'sdgen=[0-9]*')" "sdgen=$SDGEN"
    fi
    if [ -n "$SDLATE" ]; then
        # SDLATE_ON=B: the lever on B only, 0 on A (see the header)
        sdv=$SDLATE
        [ "$SDLATE_ON" = B ] && [ "$n" != "$B" ] && sdv=0
        value_now_into slarm "$n" 15 "$OUT/slarm_$n.txt" '^SLARMED ' "dbg_selfdemote_late_ms on $n" \
            "echo $sdv > $P/dbg_selfdemote_late_ms && echo SLARMED sdlate=\$(cat $P/dbg_selfdemote_late_ms) held=\$(cat $P/dbg_selfdemote_late_n) moved=\$(cat $P/dbg_selfdemote_late_moved_n)"
        echo "  $n $slarm (sdlate_on=$SDLATE_ON)"
        ck "$n: dbg_selfdemote_late_ms is the lap's" "$(echo "$slarm" | grep -ao 'sdlate=[0-9]*')" "sdlate=$sdv"
    fi
    if [ -n "$SDQUIESCE" ]; then
        # written where SDLATE is (SDLATE_ON), 0 on the other node
        sqv=$SDQUIESCE
        [ "$SDLATE_ON" = B ] && [ "$n" != "$B" ] && sqv=0
        value_now_into sqarm "$n" 15 "$OUT/sqarm_$n.txt" '^SQARMED ' "dbg_selfdemote_quiesce_ms on $n" \
            "echo $sqv > $P/dbg_selfdemote_quiesce_ms && echo SQARMED sdq=\$(cat $P/dbg_selfdemote_quiesce_ms) held=\$(cat $P/dbg_selfdemote_quiesce_n) zero=\$(cat $P/dbg_selfdemote_quiesce_zero_n)"
        echo "  $n $sqarm (sdlate_on=$SDLATE_ON)"
        ck "$n: dbg_selfdemote_quiesce_ms is the lap's" "$(echo "$sqarm" | grep -ao 'sdq=[0-9]*')" "sdq=$sqv"
    fi
    if [ -n "$P74CAP" ]; then
        value_now_into parm "$n" 15 "$OUT/parm_$n.txt" '^P74ARMED ' "dbg_p74_grant_cap on $n" \
            "echo $P74CAP > $P/dbg_p74_grant_cap && echo P74ARMED cap=\$(cat $P/dbg_p74_grant_cap)"
        echo "  $n $parm"
        ck "$n: dbg_p74_grant_cap is the lap's" "$(echo "$parm" | grep -ao 'cap=[0-9]*')" "cap=$P74CAP"
    fi
done
# B's gate bound for the lap (WAIT_MS), B's own value kept for the restore
if [ -n "$WAIT_MS" ]; then
    WAIT_ORIG=$(echo "$armed" | grep -ao 'wait_ms=[0-9]*' | cut -d= -f2)
    [ -n "$WAIT_ORIG" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=wait (B's dir_owed_reload_wait_ms could not be read) evidence=$OUT"; exit 2; }
    value_now_into waitset "$B" 15 "$OUT/wait_$B.txt" '^WAITSET ' "B's gate bound for the lap" \
        "echo $WAIT_MS > $P/dir_owed_reload_wait_ms && echo WAITSET wait_ms=\$(cat $P/dir_owed_reload_wait_ms) was=$WAIT_ORIG"
    echo "  $B $waitset"
    ck "$B: dir_owed_reload_wait_ms is the lap's" "$(echo "$waitset" | grep -ao 'wait_ms=[0-9]*')" "wait_ms=$WAIT_MS"
fi
# B's lookups of D hold D's i_lock for HOLD_US (D's number is known now)
if [ "$HOLD_US" -gt 0 ]; then
    [ -n "$DINO" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=hold (D's inode number was not read) evidence=$OUT"; exit 2; }
    value_now_into holdset "$B" 15 "$OUT/hold_$B.txt" '^HOLDSET ' "B's lookup hold for the lap" \
        "echo $DINO > $P/dbg_dir_lookup_hold_ino && echo $HOLD_US > $P/dbg_dir_lookup_hold_us && echo HOLDSET ino=\$(cat $P/dbg_dir_lookup_hold_ino) us=\$(cat $P/dbg_dir_lookup_hold_us) n=\$(cat $P/dbg_dir_lookup_hold_n)"
    echo "  $B $holdset"
    ck "$B: dbg_dir_lookup_hold_ino is D" "$(echo "$holdset" | grep -ao 'ino=[0-9]*')" "ino=$DINO"
    ck "$B: dbg_dir_lookup_hold_us is the lap's" "$(echo "$holdset" | grep -ao 'us=[0-9]*')" "us=$HOLD_US"
fi

# the read-back B runs each round: every file opened, read whole and compared
measure "$B" 20 "$OUT/vf.txt" '^VF_WRITTEN$' "the read-back script on $B" "cat > $VF <<'EOF'
import errno, hashlib, os, sys, time
from concurrent.futures import ThreadPoolExecutor
d, n, size, label, workers = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4], int(sys.argv[5])
detail = []
def one(i):
    p = os.path.join(d, 'f%07d' % i)
    seed = hashlib.sha256(('%s:%d' % (label, i)).encode()).digest()
    want = (seed * (size // len(seed) + 1))[:size]
    try:
        with open(p, 'rb') as g:
            data = g.read()
    except FileNotFoundError:
        detail.append('MISSING %s' % p)
        return 'missing'
    except OSError as e:
        detail.append('BAD %s read_error=%s' % (p, errno.errorcode.get(e.errno, e.errno)))
        return 'bad'
    if data == want:
        return 'ok'
    detail.append('BAD %s content size=%d head=%s' % (p, len(data), data[:8].hex()))
    return 'bad'
t = time.time()
with ThreadPoolExecutor(max_workers=workers) as ex:
    res = list(ex.map(one, range(n)))
ms = int((time.time() - t) * 1000)
for line in sorted(detail)[:60]:
    print(line)
print('VERIFY files=%d ok=%d bad=%d missing=%d ms=%d workers=%d' % (len(res), res.count('ok'), res.count('bad'), res.count('missing'), ms, workers))
EOF
echo VF_WRITTEN"

# A's churn each round: a name of its own created and removed in D every
# CHURN_GAP_MS until the stop file appears (on A's own disk), each pair timed
measure "$A" 20 "$OUT/cf.txt" '^CF_WRITTEN$' "the churn script on $A" "cat > $CF <<'EOF'
import errno, os, sys, time
d, stop, out, gap_ms = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
ops = errs = i = 0
worst = 0.0
first_err = '-'
while not os.path.exists(stop):
    p = os.path.join(d, 'churn_%07d' % i)
    t = time.time()
    try:
        os.close(os.open(p, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644))
        os.unlink(p)
        ops += 1
    except OSError as e:
        errs += 1
        if first_err == '-':
            first_err = errno.errorcode.get(e.errno, str(e.errno))
    worst = max(worst, time.time() - t)
    i += 1
    time.sleep(gap_ms / 1000.0)
with open(out, 'w') as f:
    f.write('CHURN ops=%d errs=%d first_err=%s worst_ms=%d\n' % (ops, errs, first_err, int(worst * 1000)))
EOF
echo CF_WRITTEN"
T_cops=0; T_cerrs=0; cworst=0

# counters on B, one line: the gate's, the nested sites', stale operations, bails
CNTCMD="echo CNT owed=\$(cat $P/dir_owed_n) landed=\$(cat $P/dir_owed_landed_n) refused=\$(cat $P/dir_owed_refused_n) unlanded=\$(cat $P/dir_owed_unlanded_n) nested=\$(cat $P/dir_owed_nested_n) stale=\$(cat $P/stale_dir_op_n) bails=\$(cat $P/dbg_dir_reload_bail_n)"
# the pending-release admissions (BAST_WAIT): beside it holding nothing, held
# for it, held to the bound, and admitted as a task holding the i_lock
[ -n "$BAST_WAIT" ] && CNTCMD="$CNTCMD beside=\$(cat $P/dir_bast_beside_n) held=\$(cat $P/dir_bast_arrival_held_n) expired=\$(cat $P/dir_bast_arrival_expired_n) dbnested=\$(cat $P/dir_bast_nested_n)"
# the lookup holds (HOLD_US)
[ "$HOLD_US" -gt 0 ] && CNTCMD="$CNTCMD holds=\$(cat $P/dbg_dir_lookup_hold_n)"
# the aborted releases' restored marks (RESTORE)
[ -n "$RESTORE" ] && CNTCMD="$CNTCMD relrest=\$(cat $P/rel_abort_stale_restored_n)"
# the stale self-demotes and the acquires installed over a release (SDGEN)
[ -n "$SDGEN" ] && CNTCMD="$CNTCMD sdstale=\$(cat $P/selfdemote_stale_n) lowered=\$(cat $P/acq_mode_lowered_n)"
# the self-demotes the exposure lever held, and those whose grant moved (SDLATE)
[ -n "$SDLATE" ] && CNTCMD="$CNTCMD sdlate=\$(cat $P/dbg_selfdemote_late_n) sdlatemoved=\$(cat $P/dbg_selfdemote_late_moved_n)"
# the stale self-demotes the second lever held, and those that saw zero holders (SDQUIESCE)
[ -n "$SDQUIESCE" ] && CNTCMD="$CNTCMD sdq=\$(cat $P/dbg_selfdemote_quiesce_n) sdqzero=\$(cat $P/dbg_selfdemote_quiesce_zero_n)"
CNTCMD="$CNTCMD end"
T_holds=0; T_relrest=0; T_sdstale=0; T_lowered=0; T_sdlate=0; T_sdlatemoved=0; T_sdq=0; T_sdqzero=0
cf() { echo "$1" | grep -ao " $2=[0-9]*" | cut -d= -f2; }
T_owed=0; T_landed=0; T_refused=0; T_unlanded=0; T_nested=0; T_stale=0; T_bails=0
T_beside=0; T_held=0; T_expired=0; T_dbnested=0
vbad=0; vmiss=0; vok=0; vms=; vover=0
# ── 3. the rounds: B cold, then every file read back
for r in $(seq 1 "$ROUNDS"); do
    measure "$B" 100 "$OUT/remount_$r.txt" '^REMOUNT ' "B's remount (round $r)" \
        "timeout 45 umount $MNT; u=\$?; timeout 45 mount -t mxfs ${MXFS_MOUNT_OPTS:-} $BDEV $MNT; m=\$?; echo REMOUNT umount_rc=\$u mount_rc=\$m mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
    rm_line=$(grep -a '^REMOUNT ' "$OUT/remount_$r.txt")
    [[ "$rm_line" == *"umount_rc=0 mount_rc=0 mounted=1"* ]] || { echo "  $rm_line"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=remount (round $r: $rm_line) evidence=$OUT"; exit 2; }
    value_now_into c0 "$B" 15 "$OUT/cnt_${r}_before.txt" '^CNT ' "B's counters before round $r" "$CNTCMD"
    COUT=/root/downest.$LABEL.churn.out.$r
    if [ "$CHURN_GAP_MS" -gt 0 ]; then
        measure "$A" 20 "$OUT/churn_start_$r.txt" '^CHURN_STARTED$' "A's churn start (round $r)" \
            "rm -f $STOPF $COUT; nohup setsid python3 $CF $D $STOPF $COUT $CHURN_GAP_MS > /dev/null 2>&1 < /dev/null & echo CHURN_STARTED"
    fi
    # the read-back's own status is printed and the command exits 0, so a
    # read-back killed at its bound reaches the overrun handling below instead
    # of aborting the lap as a failed capture
    measure "$B" $((VERIFY_S + 10)) "$OUT/verify_$r.txt" '^VERIFY_RC=[0-9]' "B's read-back (round $r)" \
        "timeout $VERIFY_S python3 $VF $D $NFILES $SIZE $LABEL $WORKERS; echo VERIFY_RC=\$?"
    if [ "$CHURN_GAP_MS" -gt 0 ]; then
        # the stop is seen within one gap plus A's operation in flight: the
        # worst one measured so far bounds the wait the lap allows it (60 s)
        measure "$A" 75 "$OUT/churn_$r.txt" '^CHURN ' "A's churn result (round $r)" \
            "touch $STOPF; i=0; while [ ! -s $COUT ] && [ \$i -lt 600 ]; do sleep 0.1; i=\$((i+1)); done; cat $COUT 2>/dev/null || echo 'CHURN none'"
        ch=$(grep -a '^CHURN ' "$OUT/churn_$r.txt" | head -1)
        [[ "$ch" == "CHURN ops="* ]] || { echo "  A $ch"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=churn (round $r: A's churn did not report: $ch) evidence=$OUT"; exit 2; }
        T_cops=$((T_cops + $(cf " $ch" ops))); T_cerrs=$((T_cerrs + $(cf " $ch" errs)))
        w=$(cf " $ch" worst_ms); [ "$w" -gt "$cworst" ] && cworst=$w
        echo "  A round $r: $ch"
    fi
    value_now_into c1 "$B" 15 "$OUT/cnt_${r}_after.txt" '^CNT ' "B's counters after round $r" "$CNTCMD"
    v=$(grep -a '^VERIFY ' "$OUT/verify_$r.txt")
    vrc=$(grep -ao '^VERIFY_RC=[0-9]*' "$OUT/verify_$r.txt" | head -1 | cut -d= -f2)
    if [ -z "$v" ]; then
        # killed at its bound (timeout's 124): a timed-out read-back is a
        # failure of the round, never a missing measurement; any other exit
        # with no VERIFY line is the read-back tool failing, a harness fault
        [ "$vrc" = 124 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=readback (round $r: the read-back exited rc=$vrc with no VERIFY line) evidence=$OUT"; exit 2; }
        # nothing it read is counted as read back, and the round says so
        v="VERIFY files=$NFILES ok=0 bad=0 missing=0 ms=${VERIFY_S}000 workers=$WORKERS overran=1"
        echo "  MEASURED round $r: B's read-back did not finish inside its ${VERIFY_S} s bound (rc=124, no VERIFY line)"
        vover=$((vover + 1))
    fi
    d_owed=$(( $(cf "$c1" owed) - $(cf "$c0" owed) )); d_landed=$(( $(cf "$c1" landed) - $(cf "$c0" landed) ))
    d_refused=$(( $(cf "$c1" refused) - $(cf "$c0" refused) )); d_unlanded=$(( $(cf "$c1" unlanded) - $(cf "$c0" unlanded) ))
    d_nested=$(( $(cf "$c1" nested) - $(cf "$c0" nested) )); d_stale=$(( $(cf "$c1" stale) - $(cf "$c0" stale) ))
    d_bails=$(( $(cf "$c1" bails) - $(cf "$c0" bails) ))
    T_owed=$((T_owed + d_owed)); T_landed=$((T_landed + d_landed)); T_refused=$((T_refused + d_refused))
    T_unlanded=$((T_unlanded + d_unlanded)); T_nested=$((T_nested + d_nested)); T_stale=$((T_stale + d_stale)); T_bails=$((T_bails + d_bails))
    if [ -n "$BAST_WAIT" ]; then
        T_beside=$((T_beside + $(cf "$c1" beside) - $(cf "$c0" beside))); T_held=$((T_held + $(cf "$c1" held) - $(cf "$c0" held)))
        T_expired=$((T_expired + $(cf "$c1" expired) - $(cf "$c0" expired))); T_dbnested=$((T_dbnested + $(cf "$c1" dbnested) - $(cf "$c0" dbnested)))
    fi
    [ "$HOLD_US" -gt 0 ] && T_holds=$((T_holds + $(cf "$c1" holds) - $(cf "$c0" holds)))
    [ -n "$RESTORE" ] && T_relrest=$((T_relrest + $(cf "$c1" relrest) - $(cf "$c0" relrest)))
    if [ -n "$SDGEN" ]; then
        T_sdstale=$((T_sdstale + $(cf "$c1" sdstale) - $(cf "$c0" sdstale)))
        T_lowered=$((T_lowered + $(cf "$c1" lowered) - $(cf "$c0" lowered)))
    fi
    if [ -n "$SDLATE" ]; then
        T_sdlate=$((T_sdlate + $(cf "$c1" sdlate) - $(cf "$c0" sdlate)))
        T_sdlatemoved=$((T_sdlatemoved + $(cf "$c1" sdlatemoved) - $(cf "$c0" sdlatemoved)))
    fi
    if [ -n "$SDQUIESCE" ]; then
        T_sdq=$((T_sdq + $(cf "$c1" sdq) - $(cf "$c0" sdq)))
        T_sdqzero=$((T_sdqzero + $(cf "$c1" sdqzero) - $(cf "$c0" sdqzero)))
    fi
    vok=$((vok + $(cf " $v" ok))); vbad=$((vbad + $(cf " $v" bad))); vmiss=$((vmiss + $(cf " $v" missing))); vms="$vms$(cf " $v" ms),"
    echo "  MEASURED round $r: $v | owed=$d_owed landed=$d_landed refused=$d_refused unlanded=$d_unlanded nested=$d_nested stale_ops=$d_stale bails=$d_bails (+$(el)s)"
    grep -a '^BAD \|^MISSING ' "$OUT/verify_$r.txt" | head -6 | sed 's/^/    B /'
done

# ── 4. the kernel's account on B
win "$OUT/kmsg_B.txt" "$B"
F=$OUT/kmsg_B.txt
grep -a 'P958-LOOKUP-REFUSED\|P-DIR-OWED-UNLANDED\|P-DIR-OWED-BYPASS\|P-DIR-OWED-SLOW\|Internal error\|Shutting down\|Corruption' "$F" | cut -c1-240 | head -12 | sed 's/^/    B /'
count_file_into k_refused "$F" 'P958-LOOKUP-REFUSED '
count_file_into k_unlanded "$F" 'P-DIR-OWED-UNLANDED '
count_file_into k_bypass "$F" 'P-DIR-OWED-BYPASS '
count_file_into k_nestadmit "$F" 'P79-NESTADMIT'
count_file_into k_shut "$F" 'Shutting down filesystem'
count_file_into k_bug "$F" '\bBUG: \|Oops\|WARNING: '
count_file_into k_stale "$F" 'P-STALE-DIR-OP '
# lookups on an aborted release's own mark, and B's aborted releases (AB=relstale)
count_file_into k_src5 "$F" 'P-STALE-DIR-OP .* stale_src=5 '
count_file_into k_relabort "$F" 'P15-REL-ABORT ino='
count_file_into k_relkept "$F" 'P15-REL-ABORT-STALE-KEPT '
k_pstale=0; k_pcur=0; k_pahead=0; k_pdiff=0; k_punread=0
if [ "$STALE_LOG" != 0 ]; then
    # each stale-base operation by kind: what ran, in which lock state, why the
    # base was stale, what was owed, which admission let it in, what the
    # platter said (STALE_LOG=2).  Keyed per line, first occurrence of each
    # key: the admission's own admit_state=/admit_owed= must not be read as
    # state=/owed=, as a token grep grouped six at a time did.
    grep -a 'P-STALE-DIR-OP ' "$F" | awk '{
            split("", v)
            for (i = 1; i <= NF; i++) {
                e = index($i, "="); if (!e) continue
                k = substr($i, 1, e - 1); if (!(k in v)) v[k] = $i
            }
            print v["op"], v["dlm_mode"], v["state"], v["stale_src"], v["owed"], v["admit"], v["plat"], v["comm"]
        }' | sort | uniq -c | sort -rn > "$OUT/stale_kinds.txt"
    echo "  B stale-base operations by kind (P-STALE-DIR-OP=$k_stale):"
    head -12 "$OUT/stale_kinds.txt" | sed 's/^/    /'
    if [ "$STALE_LOG" = 2 ]; then
        count_file_into k_pstale "$F" 'P-STALE-DIR-OP .* plat=STALE '
        count_file_into k_pcur "$F" 'P-STALE-DIR-OP .* plat=CURRENT '
        count_file_into k_pahead "$F" 'P-STALE-DIR-OP .* plat=AHEAD '
        count_file_into k_pdiff "$F" 'P-STALE-DIR-OP .* plat=DIFFERS '
        count_file_into k_punread "$F" 'P-STALE-DIR-OP .* plat=UNREAD'
        echo "  MEASURED B stale-marked operations against the platter: CURRENT=$k_pcur STALE=$k_pstale AHEAD=$k_pahead DIFFERS=$k_pdiff UNREAD=$k_punread (of $k_stale lines; the first 4000 are compared)"
        grep -a 'P-STALE-DIR-OP .* plat=STALE ' "$F" | head -8 | cut -c1-400 | sed 's/^/    B /'
    fi
fi
echo "  MEASURED B totals: owed=$T_owed landed=$T_landed refused=$T_refused unlanded=$T_unlanded nested=$T_nested stale_ops=$T_stale bails=$T_bails | read back ok=$vok bad=$vbad missing=$vmiss ms=${vms%,} | log: P958-LOOKUP-REFUSED=$k_refused P-DIR-OWED-UNLANDED=$k_unlanded P-DIR-OWED-BYPASS=$k_bypass P79-NESTADMIT=$k_nestadmit P-STALE-DIR-OP=$k_stale shutdown=$k_shut bug=$k_bug | A's churn: ops=$T_cops errs=$T_cerrs worst_ms=$cworst"
if [ -n "$BAST_WAIT" ]; then
    count_file_into k_own1 "$F" 'P79-NESTADMIT[-A-Z]* .* own=1 '
    count_file_into k_own0 "$F" 'P79-NESTADMIT[-A-Z]* .* own=0 '
    echo "  MEASURED B pending-release admissions (dir_bast_arrival_wait=$BAST_WAIT): beside=$T_beside held=$T_held expired=$T_expired nested_holders=$T_dbnested | P79 lines own=1 (holding nothing): $k_own1, own=0 (holding the i_lock): $k_own0"
fi
if [ "$HOLD_US" -gt 0 ]; then
    # the holds are the lap's condition: none means nothing was reproduced
    [ "$T_holds" -ge 1 ] 2>/dev/null || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=exposure (HOLD_US=$HOLD_US but no lookup of D held its i_lock: dbg_dir_lookup_hold_n moved $T_holds) evidence=$OUT"; exit 2; }
    echo "  MEASURED B lookups of D that held its i_lock ${HOLD_US} us: $T_holds"
fi
if [ "$AB" = relstale ]; then
    # the aborted-release A/B: B's releases of D aborted and kept the grant
    echo "  MEASURED B aborted releases (P15-REL-ABORT)=$k_relabort, marks put back=$T_relrest (P15-REL-ABORT-STALE-KEPT lines $k_relkept), lookups on a release's own mark (stale_src=5)=$k_src5 of $k_stale"
    [ "$k_relabort" -ge 1 ] 2>/dev/null || { echo "RESULT: ABORT label=$LABEL arm=$ARM restore=$RESTORE stage=exposure (no release on B aborted: P15-REL-ABORT=$k_relabort) evidence=$OUT"; exit 2; }
    if [ "$RESTORE" = 0 ]; then
        ckge "(control) lookups ran on an aborted release's own stale mark (stale_src=5)" "$k_src5" 1
        ck "(control) no mark put back (rel_abort_stale_restored_n)" "$T_relrest" "0"
    else
        ckge "aborted releases put back the mark they found (rel_abort_stale_restored_n)" "$T_relrest" 1
        ck "no lookup ran on an aborted release's own stale mark (stale_src=5)" "$k_src5" "0"
    fi
    ck "no lookup refused at the gate's bound (dir_owed_refused_n)" "$T_refused" "0"
    ck "every file read back with its bytes, every round (bad)" "$vbad" "0"
    ck "every file read back with its bytes, every round (missing)" "$vmiss" "0"
    ck "every file read back with its bytes, every round (ok)" "$vok" "$((NFILES * ROUNDS))"
    ck "no shutdown" "$k_shut" "0"
elif [ "$AB" = starve ]; then
    # the starvation A/B: a request met A's pending release on B
    [ $((T_beside + T_held)) -ge 1 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM bast_wait=$BAST_WAIT stage=exposure (no request on B met a pending release: beside=$T_beside held=$T_held) evidence=$OUT"; exit 2; }
    if [ "$BAST_WAIT" = 0 ]; then
        ckge "(control) requests were admitted beside a pending release by tasks holding none of the i_lock (dir_bast_beside_n)" "$T_beside" 1
    else
        ckge "requests from tasks holding none of the i_lock were held for the pending release (dir_bast_arrival_held_n)" "$T_held" 1
        ck "no such request admitted beside the pending release (dir_bast_beside_n)" "$T_beside" "0"
        ck "no held request reached dir_bast_arrival_wait_ms (dir_bast_arrival_expired_n)" "$T_expired" "0"
    fi
elif [ "$AB" = sdgen ]; then
    # exposed and graded on both nodes' kernel logs, once A's is read (step 5)
    echo "  MEASURED B self-demotes on another grant (selfdemote_stale_n)=$T_sdstale, acquires installed over a release (acq_mode_lowered_n)=$T_lowered"
    [ -n "$SDLATE" ] && echo "  MEASURED B directory self-demotes held by dbg_selfdemote_late_ms=$SDLATE: $T_sdlate, of them with the grant moved before they ran: $T_sdlatemoved"
    [ -n "$SDQUIESCE" ] && echo "  MEASURED B stale directory self-demotes held by dbg_selfdemote_quiesce_ms=$SDQUIESCE: $T_sdq, of them with zero holders before the bound: $T_sdqzero"
else
    [ "$T_nested" -ge 1 ] 2>/dev/null || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=exposure (no operation admitted beside a pending release found a reload owed: dir_owed_nested_n moved $T_nested) evidence=$OUT"; exit 2; }
    ckge "operations admitted beside a pending release found a reload owed (dir_owed_nested_n)" "$T_nested" 1
fi
if [ "$AB" = sdgen ]; then
    # the switch is not the owed-reload gate's: the read-back, refusal and
    # churn checks apply to both arms
    ck "no lookup refused at the gate's bound (dir_owed_refused_n)" "$T_refused" "0"
    ck "every file read back with its bytes, every round (bad)" "$vbad" "0"
    ck "every file read back with its bytes, every round (missing)" "$vmiss" "0"
    ck "every file read back with its bytes, every round (ok)" "$vok" "$((NFILES * ROUNDS))"
    ck "no shutdown" "$k_shut" "0"
    if [ "$CHURN_GAP_MS" -gt 0 ]; then
        ckge "A's churn ran beside the read-backs (create/remove pairs)" "$T_cops" 1
        ck "A's churn: no create or remove failed" "$T_cerrs" "0"
        ck "A's churn: no pair over the 30 s stall limit (worst_ms=$cworst)" "$([ "$cworst" -lt 30000 ] && echo under || echo over)" "under"
    fi
elif [ "$AB" = relstale ]; then
    # graded above; A's churn is what makes B's releases start
    if [ "$CHURN_GAP_MS" -gt 0 ]; then
        ckge "A's churn ran beside the read-backs (create/remove pairs)" "$T_cops" 1
        ck "A's churn: no create or remove failed" "$T_cerrs" "0"
    fi
elif [ "$AB" = starve ]; then
    # the owed-reload gate is not this A/B's switch: its counters are reported
    # above and the read-back, refusal and churn checks below still apply
    if [ "$ARM" = ctl ]; then echo "  NOTE ARM=ctl in an AB=starve lap: the owed-reload control checks are not graded"; fi
    ck "no lookup refused at the gate's bound (dir_owed_refused_n)" "$T_refused" "0"
    ck "every file read back with its bytes, every round (bad)" "$vbad" "0"
    ck "every file read back with its bytes, every round (missing)" "$vmiss" "0"
    ck "every file read back with its bytes, every round (ok)" "$vok" "$((NFILES * ROUNDS))"
    ck "no shutdown" "$k_shut" "0"
    if [ "$CHURN_GAP_MS" -gt 0 ]; then
        ckge "A's churn ran beside the read-backs (create/remove pairs)" "$T_cops" 1
        ck "A's churn: no create or remove failed" "$T_cerrs" "0"
        if [ "$BAST_WAIT" = 0 ]; then
            ck "(control) A's worst pair waited out B's read-back, over the 30 s stall limit (worst_ms=$cworst)" "$([ "$cworst" -lt 30000 ] && echo under || echo over)" "over"
        else
            ck "A's churn: no pair over the 30 s stall limit (worst_ms=$cworst)" "$([ "$cworst" -lt 30000 ] && echo under || echo over)" "under"
        fi
    fi
elif [ "$ARM" = ctl ]; then
    ckge "(control) operations were served from the bailed fork (P-DIR-OWED-BYPASS)" "$k_bypass" 1
    ckge "(control) a lookup was refused EIO at the gate's bound (dir_owed_refused_n)" "$T_refused" 1
    ckge "(control) the read-back of acknowledged files met the refusal (bad)" "$vbad" 1
else
    ck "no operation served from the bailed fork (P-DIR-OWED-BYPASS)" "$k_bypass" "0"
    ck "no lookup refused at the gate's bound (dir_owed_refused_n)" "$T_refused" "0"
    ck "no reload left unlanded (dir_owed_unlanded_n)" "$T_unlanded" "0"
    ck "every file read back with its bytes, every round (bad)" "$vbad" "0"
    ck "every file read back with its bytes, every round (missing)" "$vmiss" "0"
    ck "every file read back with its bytes, every round (ok)" "$vok" "$((NFILES * ROUNDS))"
    ck "no shutdown" "$k_shut" "0"
    if [ "$CHURN_GAP_MS" -gt 0 ]; then
        ckge "A's churn ran beside the read-backs (create/remove pairs)" "$T_cops" 1
        ck "A's churn: no create or remove failed" "$T_cerrs" "0"
        ck "A's churn: no pair over the 30 s stall limit (worst_ms=$cworst)" "$([ "$cworst" -lt 30000 ] && echo under || echo over)" "under"
    fi
fi
# a stale-marked operation the platter shows really read an out-of-date base;
# only the owed-gate control (from the bailed fork) and the self-demote control
# (at an EX the master had given away) are expected to serve them
if [ "$STALE_LOG" = 2 ] && ! { [ "$AB" = owed ] && [ "$ARM" = ctl ]; } &&
   ! { [ "$AB" = sdgen ] && [ "$SDGEN" = 0 ]; }; then
    ckge "the platter was read for the stale-marked operations (plat=)" "$((k_pcur + k_pstale + k_pahead + k_pdiff))" "$([ "$k_stale" -gt 0 ] && echo 1 || echo 0)"
    ck "no stale-marked operation read a base the platter shows was behind (plat=STALE)" "$k_pstale" "0"
fi

# ── 5. the platter, cold
for n in $B $A; do
    measure "$n" 60 "$OUT/umount_$n.txt" '^umount_rc=' "the unmount of $n" "timeout 45 umount $MNT; echo umount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
done
ck "A unmounted for the cold check" "$(grep -ao 'mounted=[0-9]*' "$OUT/umount_$A.txt" | cut -d= -f2)" "0"
ck "B unmounted for the cold check" "$(grep -ao 'mounted=[0-9]*' "$OUT/umount_$B.txt" | cut -d= -f2)" "0"
measure "$A" 200 "$OUT/chk_cold.txt" '^chk_rc=' "the cold chk_mxfs -n on $A" "timeout 170 /src/mxfs/tools/chk_mxfs -n $MXFS_DEV > /tmp/chk_cold_$LABEL.txt 2>&1; echo chk_rc=\$?; grep -a 'ERROR' /tmp/chk_cold_$LABEL.txt | head -16; tail -3 /tmp/chk_cold_$LABEL.txt"
sed 's/^/    /' "$OUT/chk_cold.txt" | head -24
chkrc=$(grep -ao '^chk_rc=[0-9]*' "$OUT/chk_cold.txt" | cut -d= -f2)
ck "chk_mxfs -n is clean (rc=0)" "$chkrc" "0"
win "$OUT/kmsg_A.txt" "$A"
count_file_into a_bug "$OUT/kmsg_A.txt" '\bBUG: \|Oops\|WARNING: '
count_file_into a_shut "$OUT/kmsg_A.txt" 'Shutting down filesystem'
ck "A: no BUG/Oops/WARNING" "$a_bug" "0"
ck "B: no BUG/Oops/WARNING" "$k_bug" "0"
ck "A: no shutdown" "$a_shut" "0"
k_sd=0; k_sdex=0; k_cua=0; k_cua_sd=0; k_low=0; k_unpaired=0; k_sdcheck=0; k_pstale_ex=0
k_dcommit=0; k_dacqab=0; k_sdheld=0; sdverdict=unset
if [ "$AB" = sdgen ]; then
    # Both nodes: A's churn upgrades to create, B's tasks upgrade too.  A
    # self-demote that commits under an acquire releasing the shared or null
    # grant it was asked to drop is the EDEADLK recovery working (3-12 a lap in
    # both arms, held_mode=3 or 0); the record's failure is one that releases
    # an EX (held_mode=5 or, entered before the acquirer's grant, mode=5), the
    # grant the acquirer's retry was given.
    for kf in "$OUT/kmsg_A.txt" "$F"; do
        count_file_into c_sd "$kf" 'P-SELFDEMOTE-STALE '
        count_file_into c_sdck "$kf" "P-SELFDEMOTE-STALE .* check=$SDGEN "
        count_file_into c_cua "$kf" 'P-REL-COMMIT-UNDER-ACQ '
        # H-ACQ1: each self-demote that released an EX under an acquire was
        # preceded, since that inode's previous such commit, by a stale
        # self-demote of it that entered on the EX
        c_unp=$(grep -a 'P-SELFDEMOTE-STALE \|P-REL-COMMIT-UNDER-ACQ ' "$kf" | awk '
            function ex() { return / held_mode=5 / || / mode=5 / }
            /P-SELFDEMOTE-STALE / && ex() { for (i = 1; i <= NF; i++) if ($i ~ /^ino=/) s[$i] = 1; next }
            /P-REL-COMMIT-UNDER-ACQ / && ex() && / self_demote=1 / { for (i = 1; i <= NF; i++) if ($i ~ /^ino=/) { if (!s[$i]) u++; s[$i] = 0 } }
            END { print u + 0 }')
        k_sd=$((k_sd + c_sd)); k_sdcheck=$((k_sdcheck + c_sdck)); k_cua=$((k_cua + c_cua)); k_unpaired=$((k_unpaired + c_unp))
        echo "  MEASURED $(basename "$kf"): P-SELFDEMOTE-STALE=$c_sd (check=$SDGEN: $c_sdck) P-REL-COMMIT-UNDER-ACQ=$c_cua (an EX released by a self-demote with none after a stale self-demote of the inode: $c_unp)"
        grep -a 'P-SELFDEMOTE-STALE \|P-SELFDEMOTE-QUIESCE \|P-REL-COMMIT-UNDER-ACQ .* self_demote=1 \|P-ACQ-MODE-LOWERED ' "$kf" | head -8 | cut -c1-330 | sed 's/^/    /'
    done
    # each stale self-demote paired with its decision (tests/sdgen_regrade.py)
    sdg=$(python3 tests/sdgen_regrade.py --arm "$([ "$SDGEN" = 0 ] && echo control || echo fix)" --kv "$OUT" 2>&1 | grep -a '^SDGRADE ' | head -1)
    [[ "$sdg" == *" end" ]] || { echo "RESULT: ABORT label=$LABEL arm=$ARM sdgen=$SDGEN stage=grade (tests/sdgen_regrade.py printed no SDGRADE line: $sdg) evidence=$OUT"; exit 2; }
    echo "  MEASURED $sdg"
    k_sdex=$(cf " $sdg" stale_ex); k_dcommit=$(cf " $sdg" decisive_commit); k_dacqab=$(cf " $sdg" decisive_acqabort)
    k_sdheld=$(cf " $sdg" holder_or_other); k_cua_sd=$(cf " $sdg" cua_ex); k_low=$(cf " $sdg" lowered)
    k_pstale_ex=$(cf " $sdg" pstale_ex); sdverdict=$(echo "$sdg" | grep -ao 'verdict=[A-Z-]*' | cut -d= -f2)
    echo "  MEASURED B lookups at EX on a base behind the platter (plat=STALE dlm_mode=5)=$k_pstale_ex of plat=STALE $k_pstale (reported, not required)"
    [ $((k_dcommit + k_dacqab)) -ge 1 ] 2>/dev/null || { echo "RESULT: ABORT label=$LABEL arm=$ARM sdgen=$SDGEN stage=exposure (no stale self-demote on the acquirer's EX met zero holders at its decision: on an EX=$k_sdex, met a holder or aborted otherwise=$k_sdheld, any=$k_sd on both nodes; sdq_held=$T_sdq sdq_zero=$T_sdqzero) evidence=$OUT"; exit 2; }
    ck "every stale self-demote line carries the lap's setting (check=$SDGEN)" "$k_sdcheck" "$k_sd"
    if [ "$SDGEN" = 0 ]; then
        ckge "(control) a decisive stale self-demote released the acquirer's EX under the acquire (P-REL-COMMIT-UNDER-ACQ self_demote=1, ex=pr=pin=0)" "$k_dcommit" 1
        ckge "(control) an acquire installed its mode over its own node's release (P-ACQ-MODE-LOWERED)" "$k_low" 1
        ck "(control, H-ACQ1) every self-demote that released an EX under an acquire entered on another grant" "$k_unpaired" "0"
    else
        ckge "a decisive stale self-demote kept the grant for the acquire in flight (P15-REL-ACQ-INFLIGHT, ex=pr=pin=0)" "$k_dacqab" 1
        ck "no self-demote released an EX under an acquire (P-REL-COMMIT-UNDER-ACQ self_demote=1 on the EX)" "$k_cua_sd" "0"
        ck "no acquire installed its mode over its own node's release (P-ACQ-MODE-LOWERED)" "$k_low" "0"
    fi
fi
echo "=== dir_owed_nested $LABEL arm=$ARM: fails=$fails wall=$(el)s out=$OUT -- the LUN must be re-prepared before any other test ==="
echo "RESULT: $([ "$fails" = 0 ] && echo PASS || echo FAIL) label=$LABEL ab=$AB arm=$ARM gate=$GATE sdgen=${SDGEN:-unset} sdlate=${SDLATE:-unset} sdlate_held=$T_sdlate sdlate_moved=$T_sdlatemoved sdq=${SDQUIESCE:-unset} sdq_held=$T_sdq sdq_zero=$T_sdqzero sd_stale=$k_sd sd_stale_ex=$k_sdex decisive_commit=$k_dcommit decisive_acqabort=$k_dacqab sd_held=$k_sdheld sd_verdict=$sdverdict cua=$k_cua cua_sd=$k_cua_sd lowered=$k_low unpaired=$k_unpaired pstale_ex=$k_pstale_ex wait_ms=${WAIT_MS:-default} hold_us=$HOLD_US holds=$T_holds restore=${RESTORE:-unset} relabort=$k_relabort relrestored=$T_relrest src5=$k_src5 stale_log=$STALE_LOG stale_lines=$k_stale plat_current=$k_pcur plat_stale=$k_pstale plat_ahead=$k_pahead plat_differs=$k_pdiff plat_unread=$k_punread bast_wait=${BAST_WAIT:-unset} beside=$T_beside held=$T_held expired=$T_expired d_ino=$DINO nfiles=$NFILES rounds=$ROUNDS nested=$T_nested refused=$T_refused unlanded=$T_unlanded landed=$T_landed owed=$T_owed stale_ops=$T_stale bypass_lines=$k_bypass ok=$vok bad=$vbad missing=$vmiss verify_ms=${vms%,} verify_overran=$vover churn_ops=$T_cops churn_errs=$T_cerrs churn_worst_ms=$cworst shutdown=$k_shut chk_rc=$chkrc fails=$fails wall=$(el)s evidence=$OUT"
[ "$fails" = 0 ]
