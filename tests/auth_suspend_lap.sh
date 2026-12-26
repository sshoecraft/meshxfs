#!/bin/bash
# auth_suspend_lap.sh — does a LIVE node whose beats land later than its lease,
# but inside its peers' death window, suspend and carry on, rather than shut
# down?
#
# WHY THIS EXISTS.  On a SCSI attachment the authority lease is the death window
# less MXFS_DISKLOCK_SCSI_LEASE_RESERVE_MS, and its deadline SUSPENDS the node
# instead of closing its authority (dlm/disklock.h, at that constant; ruled in
# docs/rulings/silent-peer-death-under-the-stall-limit.md, "Keeping the window
# longer than the lease").  A beat completing before revalidate_by_ms readmits
# the same incarnation.  That is what lets the death window shrink below the
# 30 s stall limit
# (D-SILENT-PEER-DEATH-TAKES-35S-TO-DETECT-SO-SURVIVORS-STALL-OVER-30S): a live
# node's landed beats were measured 15-17 s apart across a single-path failover,
# so a lease short enough for survivors to take over inside 30 s would close on
# that gap and shut a live node down.  Nothing had run the suspension yet.
#
# SHAPE:
#   1. prep the pair with dead_timeout_ms=DEAD_MS (a window of DEAD_MS, a lease
#      of DEAD_MS less 4 s) and dl_auth_suspend=SUSPEND on both nodes; the
#      mount's own "authority lease" line must say so, or the lap ABORTs.
#   2. B runs a writer: each operation writes 256 KiB with fsync and stats the
#      file, its start and end in milliseconds, 200 ms apart.
#   3. B's heartbeat thread is parked once for PARK_MS (dl_inject_hb_pause_ms).
#      The park sits at the top of the beat loop, one interval (2 s) after the
#      last beat, so the next beat is issued about PARK_MS + 2 s after it: past
#      the lease, inside the window.
#   4. EXPOSURE: B's lease ran out while it was live and writing, which B logs
#      as P290-AUTH-SUSPENDED (suspension on) or P290-AUTH-CLOSED (off).
#   5. With suspension on, B must log P290-AUTH-RESUMED and never close, every
#      operation must succeed, none may stall past the 30 s stall limit
#      (data/release_policy.json stall_limit_s), A must not declare B dead,
#      and both must still be mounted.  SUSPEND=0 is the same-build control:
#      the deadline closes B's authority and the lap fails.
#
# THE GATE-GAP ARM (GAP_MS > 0; D-AUTH-GATE-REFUSES-A-WRITE-WHEN-THE-LEASE-
# RESUMES-BETWEEN-ITS-TWO-STATE-READS).  The write gate used to read the lease
# twice: once to find it not admitted, again to ask whether it was suspended.
# A beat readmitting the incarnation between the reads made the second answer
# no, so the gate skipped the wait and refused a write the authority admitted
# (measured once: fio's direct write got -EIO 5 us after P290-AUTH-RESUMED).
# dbg_auth_gate_gap_ms=GAP_MS, armed on B with the park, is taken by the next
# DIRECT write at the write gate's dio arm, which it holds BEFORE the gate reads
# the lease until the lease's deadline has passed (P290-AUTH-GATE-PREHOLD /
# -PREHOLD-DONE), so that write's own first reading finds the lease run out;
# then, on a SUSPENDED reading, holds it again before the gate decides, until
# the lease leaves SUSPENDED (P290-AUTH-GATE-GAP / -GAP-END): the readmission
# lands inside the gap every time.  P290-AUTH-GATE-GAP-DECIDED ok= is that held
# write's own decision.  The pre-hold exists because, without it, the race was
# never met (lapq_agr1, five VACUOUS laps): the dio arm is the entry of
# xfs_file_dio_write, every gate a write crosses after it is the inode-lock
# gate, which waits out a suspension, so the writers in flight were all
# readmitted at site=ilock and none reached the dio arm while suspended.  Each
# hold is bounded by GAP_MS; the deadline can be one lease plus one beat
# interval (18 s) after the arming, so GAP_MS must be at least 20000.
# auth_gate_one_read=ONEREAD is loaded on both nodes.  ONEREAD=0 is the pre-fix
# two-read decision, the same-build control: the held write is refused
# (GAP-DECIDED ok=0, P290-AUTH-REFUSED-DIO) and its operation fails.  ONEREAD=1
# decides from the first verdict: the held write waits, is admitted
# (GAP-DECIDED ok=1), and the lap must PASS with zero refusals on B.  The
# writer writes O_DIRECT, 1 MiB x 8 per operation, 50 ms apart, four at once.
# No P290-AUTH-GATE-GAP on B is VACUOUS (a P290-AUTH-GATE-GAP-MISS line says
# why); the hold must end with state=ADMITTED (the beat readmitted B inside the
# gap) or the lap FAILs.  GAP_MS and SGAP_MS together is refused: the
# suspend-gap hold would answer the gate-gap write's first reading ADMITTED.
#
# THE SUSPEND-GAP ARM (SGAP_MS > 0; D-AUTH-GATE-SUSPENDS-A-LEASE-A-RACING-BEAT-
# JUST-RENEWED-UNTIL-THE-NEXT-BEAT).  The gate reads the deadline without
# wait_lock and then suspends by compare-and-swap; a renewal landing between
# the two extends the deadline and readmits nothing (it read ADMITTED), so the
# gate suspends a lease that is not over and it stays suspended until the next
# beat.  dbg_auth_suspend_gap_ms=SGAP_MS, armed on B with the park, holds the
# first gate caller (write gate or read-side gate) that finds the deadline past,
# between that read and its swap, until the deadline moves: the renewal lands
# inside the gap every time.  auth_suspend_recheck=RECHECK is loaded on both
# nodes.  EXPOSURE: P290-AUTH-SUSPEND-GAP-END renewed=1 on B, else VACUOUS.
# RECHECK=0 is the same-build control: P290-AUTH-SUSPENDED-STALE reverted=0 and
# the suspension stands until the next beat (CONTROL_SIGNATURE reproduced=1).
# RECHECK=1: every STALE line says the lease is admitted again, none keeps the
# suspension, and every base check holds.  Same four direct writers.
#
# THE CLOSE-RACE ARM (CLOSE_MS > 0; D-AUTHORITY-CLOSE-LOST-WHEN-A-SUSPENSION-IS-
# READMITTED-BETWEEN-ITS-THREE-SWAPS).  mxfs_authority_close closed with three
# fixed compare-and-swaps and no lock; a readmission between the second and the
# third made every one miss, and the close was silently lost, so a node that
# had decided to fence itself kept admitting writes.  dbg_auth_close_race_ms=
# CLOSE_MS, armed on B with the park, makes the next gate evaluation that
# answers SUSPENDED request a close of B's authority itself (P290-AUTH-CLOSE-
# RACE), holding that close between its SUSPENDED read and its swap until the
# beat readmits the lease (P290-AUTH-CLOSE-GAP / -GAP-END state=ADMITTED).
# auth_close_loop=LOOP is loaded on both nodes.  LOOP=0 is the three-swap
# close, the same-build control: the close is lost (P290-AUTH-CLOSE-LOST, no
# P290-AUTH-CLOSED) and B keeps writing.  LOOP=1 re-reads and swaps until
# CLOSED: the close lands (P290-AUTH-CLOSED with the TEST reason) and B admits
# no further write.  One acceptance for both arms: the requested close landed,
# no close was lost, B's write after the lap is refused promptly (an error,
# not the 20 s timeout), and, after A's dead window plus 15 s for its recovery
# of B, no BUG/Oops/hung task in either node's log and A still mounted and
# writable.  The arm's bound is the base 358 s + that wait (DEAD_MS + 15 s) +
# two log reads (60 s): 453 s, caller bound 460 s.  B shutting down and A
# recovering it are what a landed close is FOR, so the base checks on B's
# writes, mount and closure, and A's declaration, do not apply in this arm.  No
# P290-AUTH-CLOSE-RACE, or a hold that did not end ADMITTED, is VACUOUS.  CLOSE_MS
# with GAP_MS or SGAP_MS is refused (each holds the same gate evaluation).
#
# the budget rule (derived): prep, measured 40-44 s on g2 and g2b, bound 120 +
# premise reads 2 x 30 + the writer's span, 3 s before the park + one interval
# 2 s + PARK_MS 15 s + 8 s after = 28 s, bound 60 for its collection + journal
# reads 2 x 30 + mount checks 30 = 330 s.  Caller bound 360 s.
#
# Usage: tests/auth_suspend_lap.sh <label>
# Env:   MXFS_NODE_LIST (test1,test2), MXFS_CONFIG (2/net/mesh/direct),
#        DEAD_MS (20000), PARK_MS (15000), SUSPEND (1; 0 = the control),
#        GAP_MS (0 = off; the gate-gap arm's hold bound), ONEREAD (1; 0 = the
#        gate-gap arm's control), SGAP_MS (0 = off; the suspend-gap arm's hold
#        bound), RECHECK (1; 0 = the suspend-gap arm's control), CLOSE_MS (0 =
#        off; the close-race arm's hold bound), LOOP (1; 0 = the close-race
#        arm's control)
# Exit 0 PASS, 1 FAIL, 2 ABORT, 3 VACUOUS.
set -u
LABEL=${1:?label}
cd "$(dirname "$0")/.." || exit 2
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-test1,test2}
export MXFS_CONFIG=${MXFS_CONFIG:-2/net/mesh/direct}
A=${MXFS_NODE_LIST%%,*}
B=${MXFS_NODE_LIST##*,}          # the node whose beat is parked
SSH=tools/mxfs_sshpass.sh
MNT=/mnt/shared
PARM=/sys/module/mxfs/parameters
DEAD_MS=${DEAD_MS:-20000}
PARK_MS=${PARK_MS:-15000}
SUSPEND=${SUSPEND:-1}
GAP_MS=${GAP_MS:-0}
ONEREAD=${ONEREAD:-1}
SGAP_MS=${SGAP_MS:-0}
RECHECK=${RECHECK:-1}
CLOSE_MS=${CLOSE_MS:-0}
LOOP=${LOOP:-1}
KO=${MXFS_KO:-mxfs.ko}
LEASE_MS=$(( DEAD_MS - 4000 ))
STALL_LIMIT_MS=$(( $(python3 -c "import json; print(json.load(open('data/release_policy.json'))['stall_limit_s'])") * 1000 ))
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_authsusp_$LABEL
mkdir -p "$OUT"
fails=0
. "$(dirname "$0")/lib/rig.sh"
MARK="AUTHSUSP-MARK-$LABEL"
echo "=== auth_suspend_lap label=$LABEL config=$MXFS_CONFIG A=$A B(parked)=$B dead_ms=$DEAD_MS lease_ms=$LEASE_MS park_ms=$PARK_MS suspend=$SUSPEND gap_ms=$GAP_MS oneread=$ONEREAD sgap_ms=$SGAP_MS recheck=$RECHECK close_ms=$CLOSE_MS loop=$LOOP ko=$KO $(date -u +%FT%TZ) ==="
s0=$(date +%s)
el() { echo $(( $(date +%s) - s0 )); }
field(){ grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }

if [ "$(strings -a "$KO" | grep -c 'P290-AUTH-RESUMED')" = 0 ]; then
    echo "ABORT: $KO carries no lease suspension, so there is nothing here to measure"
    echo "RESULT: ABORT label=$LABEL stage=build evidence=$OUT"; exit 2
fi
MODARGS="dead_timeout_ms=$DEAD_MS dl_auth_suspend=$SUSPEND"
if [ "$GAP_MS" -gt 0 ] && [ "$SGAP_MS" -gt 0 ]; then
    echo "ABORT: GAP_MS and SGAP_MS together: the suspend-gap hold would answer the gate-gap write's first reading ADMITTED, so neither arm would measure its race"
    echo "RESULT: ABORT label=$LABEL stage=args evidence=$OUT"; exit 2
fi
if [ "$GAP_MS" -gt 0 ]; then
    if [ "$(strings -a "$KO" | grep -c 'P290-AUTH-GATE-PREHOLD-DONE\|P290-AUTH-GATE-GAP-DECIDED')" -lt 2 ]; then
        echo "ABORT: $KO carries no pre-holding gate-gap injector (P290-AUTH-GATE-PREHOLD-DONE, -GAP-DECIDED), so the gate-gap arm would not meet the race"
        echo "RESULT: ABORT label=$LABEL stage=build evidence=$OUT"; exit 2
    fi
    MODARGS="$MODARGS auth_gate_one_read=$ONEREAD"
fi
if [ "$SGAP_MS" -gt 0 ]; then
    if [ "$(strings -a "$KO" | grep -c 'P290-AUTH-SUSPEND-GAP-END')" = 0 ]; then
        echo "ABORT: $KO carries no suspend-gap injector, so the suspend-gap arm has nothing to measure"
        echo "RESULT: ABORT label=$LABEL stage=build evidence=$OUT"; exit 2
    fi
    MODARGS="$MODARGS auth_suspend_recheck=$RECHECK"
fi
if [ "$CLOSE_MS" -gt 0 ]; then
    if [ "$GAP_MS" -gt 0 ] || [ "$SGAP_MS" -gt 0 ]; then
        echo "ABORT: CLOSE_MS with GAP_MS or SGAP_MS: each holds the same gate evaluation, so neither race would be measured"
        echo "RESULT: ABORT label=$LABEL stage=args evidence=$OUT"; exit 2
    fi
    if [ "$(strings -a "$KO" | grep -c 'P290-AUTH-CLOSE-RACE node\|P290-AUTH-CLOSE-LOST node')" -lt 2 ]; then
        echo "ABORT: $KO carries no close-race injector (P290-AUTH-CLOSE-RACE, -CLOSE-LOST), so the close-race arm has nothing to measure"
        echo "RESULT: ABORT label=$LABEL stage=build evidence=$OUT"; exit 2
    fi
    MODARGS="$MODARGS auth_close_loop=$LOOP"
fi

GROUPARG=()
[ -n "${MXFS_GROUP:-}" ] && GROUPARG=(--group "$MXFS_GROUP")
MXFS_FORCE_PREP=1 MXFS_EXTRA_MODARGS="$MODARGS" \
    timeout 120 ./run.sh "$MXFS_CONFIG" "${GROUPARG[@]}" prep_cluster > "$OUT/prep.log" 2>&1
prc=$?
echo "STAGE prep rc=$prc wall=$(el)s  $(grep -am1 'prep OK\|FAIL' "$OUT/prep.log" | cut -c1-140)"
[ $prc = 0 ] || { echo "RESULT: ABORT label=$LABEL stage=prep evidence=$OUT"; exit 2; }

# ---- 1. the premise: both nodes run this window, and B's mount derived the
#         lease and the deadline from it
want_line="authority lease $LEASE_MS ms, death window $DEAD_MS ms, deadline $([ "$SUSPEND" = 1 ] && echo suspends || echo closes)"
for n in "$A" "$B"; do
    measure "$n" 30 "$OUT/${n}_premise.txt" '^PREMISE_END$' "the window and lease $n's mount runs" \
        "echo $MARK > /dev/kmsg; echo DEAD=\$(cat $PARM/dead_timeout_ms) SUSP=\$(cat $PARM/dl_auth_suspend) ONEREAD=\$(cat $PARM/auth_gate_one_read 2>/dev/null || echo none) RECHECK=\$(cat $PARM/auth_suspend_recheck 2>/dev/null || echo none) CLOSELOOP=\$(cat $PARM/auth_close_loop 2>/dev/null || echo none); dmesg | grep -a 'disklock: authority lease' | tail -1 | sed 's/^/LEASE_LINE /'; grep -c ' $MNT ' /proc/mounts | sed 's/^/MOUNTED=/'; echo PREMISE_END"
    ck "$n loaded dead_timeout_ms" "$(field "$OUT/${n}_premise.txt" DEAD)" "$DEAD_MS"
    ck "$n loaded dl_auth_suspend" "$(field "$OUT/${n}_premise.txt" SUSP)" "$SUSPEND"
    [ "$GAP_MS" -gt 0 ] && ck "$n loaded auth_gate_one_read" "$(field "$OUT/${n}_premise.txt" ONEREAD)" "$ONEREAD"
    [ "$SGAP_MS" -gt 0 ] && ck "$n loaded auth_suspend_recheck" "$(field "$OUT/${n}_premise.txt" RECHECK)" "$RECHECK"
    [ "$CLOSE_MS" -gt 0 ] && ck "$n loaded auth_close_loop" "$(field "$OUT/${n}_premise.txt" CLOSELOOP)" "$LOOP"
    ck "$n is mounted" "$(field "$OUT/${n}_premise.txt" MOUNTED)" 1
done
ck "B's mount derived the lease and deadline from the window" \
    "$(grep -ac "$want_line" "$OUT/${B}_premise.txt")" 1
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL stage=premise evidence=$OUT"; exit 2; }

# ---- 2. B's writer, detached on B so a stalled operation cannot stall the lap
SPAN=$(( 3 + 2 + PARK_MS / 1000 + 8 ))
DD="bs=64k count=4 conv=fsync"; NAP=0.2; LOOPS=1
# the gate-gap arm: four direct writers, so that while one waits at the
# inode-lock gate another starts its next write, whose first gate is the
# direct-write arm of the write gate (pal/linux/xfs_file.c, xfs_file_dio_write)
{ [ "$GAP_MS" -gt 0 ] || [ "$SGAP_MS" -gt 0 ] || [ "$CLOSE_MS" -gt 0 ]; } && { DD="bs=1M count=8 oflag=direct conv=fsync"; NAP=0.05; LOOPS=4; }
measure "$B" 30 "$OUT/B_writer_start.txt" '^WRITER_STARTED$' "B's writer started" \
    "d=$MNT/authsusp_$LABEL; mkdir -p \$d || exit 1; rm -f /run/authsusp_$LABEL.ops; nohup setsid bash -c 'end=\$(( \$(date +%s) + $SPAN )); w() { k=\$1; i=0; while [ \$(date +%s) -lt \$end ]; do i=\$((i+1)); f=$MNT/authsusp_$LABEL/f\$k.\$((i % 8)); t0=\$(date +%s%3N); dd if=/dev/zero of=\$f $DD status=none; rc=\$?; stat -c %s \$f > /dev/null; rc2=\$?; t1=\$(date +%s%3N); echo OP \$k.\$i \$t0 \$t1 \$rc \$rc2; sleep $NAP; done; }; for k in \$(seq 1 $LOOPS); do w \$k & done; wait; echo OPS_END' > /run/authsusp_$LABEL.ops 2>&1 < /dev/null & echo WRITER_STARTED"
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL stage=writer evidence=$OUT"; exit 2; }
sleep 3

# ---- 3. park B's heartbeat once
measure "$B" 30 "$OUT/B_park.txt" '^PARKED=[0-9]+$' "the heartbeat park on $B" \
    "[ $GAP_MS -gt 0 ] && echo $GAP_MS > $PARM/dbg_auth_gate_gap_ms; [ $SGAP_MS -gt 0 ] && echo $SGAP_MS > $PARM/dbg_auth_suspend_gap_ms; [ $CLOSE_MS -gt 0 ] && echo $CLOSE_MS > $PARM/dbg_auth_close_race_ms; echo $PARK_MS > $PARM/dl_inject_hb_pause_ms; sleep 3; echo PARKED=\$(dmesg | sed -n '/$MARK/,\$p' | grep -ac 'P-HB-INJECT-PAUSE.*pausing')"
ck "B's heartbeat is parked" "$(field "$OUT/B_park.txt" PARKED)" 1
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL stage=park evidence=$OUT"; exit 2; }
echo "STAGE parked at +$(el)s; the writer runs ${SPAN}s"

# ---- 4. the writer's span, then its record.  OPS_END is its last line; an
#         operation still stuck when the bound runs out leaves none.
sleep $(( SPAN - 3 ))
w=0
while :; do
    measure "$B" 30 "$OUT/B_ops.txt" '^OPSFILE_END$' "B's writer record" \
        "cat /run/authsusp_$LABEL.ops; echo OPSFILE_END"
    [ "$(cnt "$OUT/B_ops.txt" '^OPS_END$')" = 1 ] && break
    [ $w -ge 60 ] && break
    sleep 5; w=$((w+5))
done
OPS=$(cnt "$OUT/B_ops.txt" '^OP ')
OPS_BAD=$(awk '$1=="OP" && ($5!=0 || $6!=0)' "$OUT/B_ops.txt" | wc -l)
MAX_MS=$(awk '$1=="OP" { d=$4-$3; if (d>m) m=d } END { print m+0 }' "$OUT/B_ops.txt")
echo "STAGE B's writer: ops=$OPS failed=$OPS_BAD max_op_ms=$MAX_MS ended=$(cnt "$OUT/B_ops.txt" '^OPS_END$') at +$(el)s"
echo "max_stall_ms=$MAX_MS"

# ---- 5. both journals since the mark
for n in "$A" "$B"; do
    measure "$n" 30 "$OUT/${n}_kmsg.txt" '^KMSG_END$' "$n's kernel log since the mark" \
        "dmesg | sed -n '/$MARK/,\$p' | cut -c1-700; echo KMSG_END"
done
SUSP_N=$(cnt "$OUT/${B}_kmsg.txt" 'P290-AUTH-SUSPENDED node')
RES_N=$(cnt "$OUT/${B}_kmsg.txt" 'P290-AUTH-RESUMED')
CLOSED_N=$(cnt "$OUT/${B}_kmsg.txt" 'P290-AUTH-CLOSED')
grep -a 'P-HB-INJECT-PAUSE\|P290-AUTH-SUSPENDED\|P290-AUTH-RESUMED\|P290-AUTH-CLOSED\|P290-AUTH-HB-STOP\|P-HB-SLOW' "$OUT/${B}_kmsg.txt" \
    | sed 's/.*mxfs: /    /' | cut -c1-230 | head -12
# a suspension the fix undid at once (P290-AUTH-SUSPENDED-STALE, admitted again)
# logs no P290-AUTH-SUSPENDED line, yet the lease did run out
STALE_ANY=$(cnt "$OUT/${B}_kmsg.txt" 'P290-AUTH-SUSPENDED-STALE')
if [ "$SUSP_N" = 0 ] && [ "$CLOSED_N" = 0 ] && [ "$STALE_ANY" = 0 ]; then
    echo "  B's lease never ran out under the park, so nothing here is a measurement of the deadline"
    echo "RESULT: VACUOUS label=$LABEL stage=no-deadline wall=$(el)s evidence=$OUT"; exit 3
fi
echo "EXPOSED: B's lease ran out while B was live and writing (suspended=$SUSP_N closed=$CLOSED_N)"
REFUSED_N=$(cnt "$OUT/${B}_kmsg.txt" 'P290-AUTH-REFUSED')
if [ "$GAP_MS" -gt 0 ]; then
    GAP_N=$(cnt "$OUT/${B}_kmsg.txt" 'P290-AUTH-GATE-GAP site=')
    GAPEND_ADM=$(cnt "$OUT/${B}_kmsg.txt" 'P290-AUTH-GATE-GAP-END .*state=ADMITTED')
    # the held write's own decision, and its own refusal line
    HELD_REFUSED=$(cnt "$OUT/${B}_kmsg.txt" 'P290-AUTH-GATE-GAP-DECIDED .*ok=0')
    HELD_ADMITTED=$(cnt "$OUT/${B}_kmsg.txt" 'P290-AUTH-GATE-GAP-DECIDED .*ok=1')
    REFUSED_DIO=$(cnt "$OUT/${B}_kmsg.txt" 'P290-AUTH-REFUSED-DIO')
    grep -a 'P290-AUTH-GATE-PREHOLD\|P290-AUTH-GATE-GAP\|P290-AUTH-REFUSED\|P290-AUTH-GATE-RESUMED' "$OUT/${B}_kmsg.txt" \
        | sed 's/ -- .*//' | cut -c1-200 | head -14
    echo "GATEGAP held=$GAP_N ended_admitted=$GAPEND_ADM held_refused=$HELD_REFUSED held_admitted=$HELD_ADMITTED refused=$REFUSED_N refused_dio=$REFUSED_DIO oneread=$ONEREAD"
    # the control's signature: the hold ended with B readmitted AND the held
    # write itself was refused (its GAP-DECIDED ok=0, and a REFUSED-DIO line).
    # Any other refusal in the suspension is not the race under test.
    if [ "$ONEREAD" = 0 ]; then
        if [ "$GAPEND_ADM" -ge 1 ] && [ "$HELD_REFUSED" -ge 1 ] && [ "$REFUSED_DIO" -ge 1 ]; then
            echo "CONTROL_SIGNATURE reproduced=1 (readmitted inside the gap, then the held write refused)"
        else
            echo "CONTROL_SIGNATURE reproduced=0 (ended_admitted=$GAPEND_ADM held_refused=$HELD_REFUSED refused_dio=$REFUSED_DIO)"
        fi
    fi
    if [ "$GAP_N" = 0 ]; then
        echo "  no submission's first reading of the lease said SUSPENDED at the write gate, so the gap never opened"
        echo "RESULT: VACUOUS label=$LABEL stage=no-gate-gap wall=$(el)s evidence=$OUT"; exit 3
    fi
fi

if [ "$SGAP_MS" -gt 0 ]; then
    SGAP_N=$(cnt "$OUT/${B}_kmsg.txt" 'P290-AUTH-SUSPEND-GAP node')
    SGAP_REN=$(cnt "$OUT/${B}_kmsg.txt" 'P290-AUTH-SUSPEND-GAP-END .*renewed=1')
    STALE_N=$(cnt "$OUT/${B}_kmsg.txt" 'P290-AUTH-SUSPENDED-STALE')
    STALE_KEPT=$(cnt "$OUT/${B}_kmsg.txt" 'P290-AUTH-SUSPENDED-STALE .*keeps the suspension')
    STALE_ADM=$(cnt "$OUT/${B}_kmsg.txt" 'P290-AUTH-SUSPENDED-STALE .*it is admitted again')
    grep -a 'P290-AUTH-SUSPEND-GAP\|P290-AUTH-SUSPENDED-STALE\|P290-AUTH-SUSPENDED node\|P290-AUTH-RESUMED' "$OUT/${B}_kmsg.txt" \
        | sed 's/ -- .*//' | cut -c1-230 | head -12
    echo "SUSPENDGAP held=$SGAP_N renewed_in_gap=$SGAP_REN stale=$STALE_N stale_kept=$STALE_KEPT stale_admitted=$STALE_ADM recheck=$RECHECK"
    if [ "$SGAP_REN" = 0 ]; then
        echo "  no gate was held across a renewal (held=$SGAP_N), so the race never ran"
        echo "RESULT: VACUOUS label=$LABEL stage=no-suspend-gap wall=$(el)s evidence=$OUT"; exit 3
    fi
    if [ "$RECHECK" = 0 ]; then
        if [ "$STALE_KEPT" -ge 1 ]; then
            echo "CONTROL_SIGNATURE reproduced=1 (a renewed lease was suspended and the suspension kept)"
        else
            echo "CONTROL_SIGNATURE reproduced=0 (stale=$STALE_N stale_kept=$STALE_KEPT)"
        fi
    fi
fi

if [ "$CLOSE_MS" -gt 0 ]; then
    CRACE_N=$(cnt "$OUT/${B}_kmsg.txt" 'P290-AUTH-CLOSE-RACE node')
    CGAP_N=$(cnt "$OUT/${B}_kmsg.txt" 'P290-AUTH-CLOSE-GAP node')
    CGAP_ADM=$(cnt "$OUT/${B}_kmsg.txt" 'P290-AUTH-CLOSE-GAP-END .*state=ADMITTED')
    CLOST_N=$(cnt "$OUT/${B}_kmsg.txt" 'P290-AUTH-CLOSE-LOST node')
    CLOSED_TEST=$(cnt "$OUT/${B}_kmsg.txt" 'P290-AUTH-CLOSED .*TEST injection (dbg_auth_close_race_ms)')
    grep -a 'P290-AUTH-CLOSE-RACE\|P290-AUTH-CLOSE-GAP\|P290-AUTH-CLOSE-LOST\|P290-AUTH-CLOSED\|P290-AUTH-SUSPENDED node\|P290-AUTH-RESUMED' "$OUT/${B}_kmsg.txt" \
        | sed 's/ -- .*//' | cut -c1-230 | head -12
    echo "CLOSERACE raced=$CRACE_N held=$CGAP_N readmitted_in_hold=$CGAP_ADM lost=$CLOST_N closed=$CLOSED_TEST loop=$LOOP"
    if [ "$CRACE_N" = 0 ] || [ "$CGAP_ADM" = 0 ]; then
        echo "  no requested close was held across a readmission (raced=$CRACE_N held=$CGAP_N readmitted_in_hold=$CGAP_ADM), so the race never ran"
        echo "RESULT: VACUOUS label=$LABEL stage=no-close-race wall=$(el)s evidence=$OUT"; exit 3
    fi
    if [ "$LOOP" = 0 ]; then
        if [ "$CLOST_N" -ge 1 ] && [ "$CLOSED_TEST" = 0 ] && [ "$CLOSED_N" = 0 ]; then
            echo "CONTROL_SIGNATURE reproduced=1 (the requested close was lost: the authority never closed)"
        else
            echo "CONTROL_SIGNATURE reproduced=0 (lost=$CLOST_N closed_test=$CLOSED_TEST closed=$CLOSED_N)"
        fi
    fi
fi

# ---- 6. the verdict
if [ "$CLOSE_MS" -gt 0 ]; then
    # one acceptance for both arms; a landed close shuts B down and lets A
    # recover it, so B's writes, mount and closure are not base checks here
    ck "the requested close landed" "$CLOSED_TEST" 1
    ck "no close was lost" "$CLOST_N" 0
    ck "B's writer ended inside its bound" "$(cnt "$OUT/B_ops.txt" '^OPS_END$')" 1
    ckge "B's writer ran" "$OPS" 10
    ck "no operation of B's stalled past the stall limit" "$([ "$MAX_MS" -lt "$STALL_LIMIT_MS" ] && echo under || echo over)" under
    # B's write after the lap must be REFUSED, promptly: rc 124 is the timeout
    # (a hang), and a hang is not a refusal
    measure "$B" 30 "$OUT/${B}_after.txt" '^AFTER_END$' "$B's write after its close" \
        "grep -c ' $MNT ' /proc/mounts | sed 's/^/MOUNTED=/'; timeout 20 sh -c 'printf after > $MNT/authsusp_$LABEL/after_$B && sync -f $MNT' && echo WROTE; echo RC=\$?; echo AFTER_END"
    BRC=$(field "$OUT/${B}_after.txt" RC)
    ck "$B admits no write after its close" "$(cnt "$OUT/${B}_after.txt" '^WROTE$')" 0
    ck "$B's write after its close failed promptly (not a hang)" \
        "$([ -n "$BRC" ] && [ "$BRC" != 0 ] && [ "$BRC" != 124 ] && echo refused || echo "rc=${BRC:-none}")" refused
    # A's dead window, then its recovery of a B that closed: read both logs
    # again only after that, and only then ask A to write
    sleep $(( DEAD_MS / 1000 + 15 ))
    for n in "$A" "$B"; do
        measure "$n" 30 "$OUT/${n}_kmsg_late.txt" '^KMSG_END$' "$n's kernel log through A's recovery" \
            "dmesg | sed -n '/$MARK/,\$p' | cut -c1-700; echo KMSG_END"
        ck "$n: zero BUG / Oops / hung task (through A's recovery)" "$(cnt "$OUT/${n}_kmsg_late.txt" 'BUG:\|Oops\|blocked for more than')" 0
    done
    measure "$A" 30 "$OUT/${A}_after.txt" '^AFTER_END$' "$A still mounted and writable" \
        "grep -c ' $MNT ' /proc/mounts | sed 's/^/MOUNTED=/'; timeout 20 sh -c 'printf after > $MNT/authsusp_$LABEL/after_$A && sync -f $MNT' && echo WROTE; echo AFTER_END"
    ck "$A is still mounted" "$(field "$OUT/${A}_after.txt" MOUNTED)" 1
    ck "$A still writes" "$(cnt "$OUT/${A}_after.txt" '^WROTE$')" 1
    echo "  B after-write rc=${BRC:-none}; B refusals/shutdown lines through recovery: $(cnt "$OUT/${B}_kmsg_late.txt" 'P290-AUTH-REFUSED\|shut down\|P290-AUTH-HB-STOP')"
    if [ $fails = 0 ]; then
        echo "LAP auth_suspend PASS: B's requested close landed across the readmission and B admitted nothing after it"
    else
        echo "LAP auth_suspend FAIL: $fails check(s) failed (raced=$CRACE_N lost=$CLOST_N closed_test=$CLOSED_TEST loop=$LOOP max_op_ms=$MAX_MS)"
    fi
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fails=$fails wall=$(el)s evidence=$OUT"
    [ $fails = 0 ]
    exit
fi

if [ "$SGAP_MS" -gt 0 ] && [ "$RECHECK" = 1 ]; then
    ckge "the stale suspension was undone" "$STALE_ADM" 1
    ck "no stale suspension was kept" "$STALE_KEPT" 0
fi
if [ "$GAP_MS" -gt 0 ]; then
    ck "the held submission's gap ended with B readmitted" "$GAPEND_ADM" 1
    ck "the held submission was admitted" "$HELD_ADMITTED" 1
    ck "B refused no write" "$REFUSED_N" 0
fi
ck "B never closed its authority" "$CLOSED_N" 0
# every suspension that stood must be resumed; in the suspend-gap fix arm the
# only suspension may be the one undone at once, which leaves none to resume
if [ "$SUSP_N" -gt 0 ] || [ "$SGAP_MS" = 0 ] || [ "$RECHECK" = 0 ]; then
    ckge "B resumed the same incarnation" "$RES_N" 1
fi
ck "B shut nothing down" "$(cnt "$OUT/${B}_kmsg.txt" 'shut down\|P290-AUTH-HB-STOP\|P277')" 0
ck "B's writer ended inside its bound" "$(cnt "$OUT/B_ops.txt" '^OPS_END$')" 1
ckge "B's writer ran" "$OPS" 10
ck "every one of B's operations succeeded" "$OPS_BAD" 0
ck "no operation of B's stalled past the stall limit" "$([ "$MAX_MS" -lt "$STALL_LIMIT_MS" ] && echo under || echo over)" under
ck "A never declared B dead" "$(cnt "$OUT/${A}_kmsg.txt" 'no longer responding\|initiating recovery')" 0
for n in "$A" "$B"; do
    measure "$n" 30 "$OUT/${n}_after.txt" '^AFTER_END$' "$n still mounted and writable" \
        "grep -c ' $MNT ' /proc/mounts | sed 's/^/MOUNTED=/'; timeout 20 sh -c 'printf after > $MNT/authsusp_$LABEL/after_$n && sync -f $MNT' && echo WROTE; echo AFTER_END"
    ck "$n is still mounted" "$(field "$OUT/${n}_after.txt" MOUNTED)" 1
    ck "$n still writes" "$(cnt "$OUT/${n}_after.txt" '^WROTE$')" 1
    ck "$n: zero BUG / Oops" "$(cnt "$OUT/${n}_kmsg.txt" 'BUG:\|Oops')" 0
done

if [ $fails = 0 ]; then
    echo "LAP auth_suspend PASS: B suspended $SUSP_N time(s) and resumed $RES_N, longest operation ${MAX_MS} ms, A declared nothing"
else
    echo "LAP auth_suspend FAIL: $fails check(s) failed (suspended=$SUSP_N resumed=$RES_N closed=$CLOSED_N refused=$REFUSED_N max_op_ms=$MAX_MS)"
fi
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fails=$fails wall=$(el)s evidence=$OUT"
[ $fails = 0 ]
