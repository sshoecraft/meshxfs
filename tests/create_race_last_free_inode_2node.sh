#!/bin/bash
# create_race_last_free_inode_2node.sh — several concurrent create loops on
# ONE node, each in its own directory, on the two-node TCP rig.
#
# What it exists to catch.  On 0.75.44 (sess525/526 rig logs, test1, 2/net/mesh/direct)
# a plain create returned EUCLEAN twice with 'Internal error i != 1 && j != 1'
# from xfs_dialloc_ag_finobt_near and 'Corruption detected' — on a healthy
# filesystem: every later create in the same AG succeeded and the AG kept
# growing.  In both events the kernel log shows another local bash taking
# the AG's LAST free inode (P150-ALLOC-FIN post=0x0/0, P-AGIFC-MOD
# agi_freecount=0) in the same millisecond, and the failing create's
# P72-INSTR line reads holders=2: two local tasks inside the same AG.
#
# The two-phase allocator (mxfs_dialloc_two_phase, sess430 containment)
# releases the AGI buffer between picking a candidate and taking it, so a
# concurrent local create in the same AG can consume the last free inode in
# that window; phase 2 then re-reads an AGI with freecount 0, finds an EMPTY
# finobt and the near-search's corruption check fires.  The user sees
# 'Structure needs cleaning' on a create, the AG's finobt is marked sick and
# the log says to run xfs_repair, for a filesystem with nothing wrong.
#
# Shape: RACERS bash loops on node A, each creating FILES empty files in
# its own directory (different parents, so the VFS parent lock does not
# serialise them; same node, so they share the node's owned AG).  Every 64
# creates exhaust a chunk, which is one race opportunity.  VALIDATE=0
# switches the two-phase off (mxfs.dialloc_validate) for the A/B leg: the
# same workload with the window removed must show zero events.
#
# Pace: private-dir creates on this rig measure 22-40 ms each with the
# two-phase on (that pace is the open D-TCP-LEDGER-SMALLFILE-WORKLOAD-PACE
# record, not this harness's subject); the loops are serialised by the AGI
# lock, so the bound is RACERS*FILES*40 ms + 10 s.  A timeout is a FAIL.
#
# A second failure of the same shape, D-CONCURRENT-LOCAL-CREATES-IN-ONE-AG-
# FAIL-EUCLEAN-ON-A-HEALTHY-FILESYSTEM: phase 2 losing its validated inode to
# a local racer (P-DIALLOC-VALIDATED-LOST) more than 64 times in one
# allocation, which the restart guard reported as a live-image storm
# (P-DIALLOC-DISKLIVE-STORM, EUCLEAN) with no live image anywhere.
# RACE_KNOB=dialloc_storm_live_only names that guard's switch instead, the
# fourth argument its value; the RACE-MEASURE line then also reads the storm
# lines and the guard's exact counters (dialloc_live_storms,
# dialloc_race_storm_backoffs, dialloc_race_storm_eucleans, reset to 0 on A
# before the loops; n/a on a build without them).
#
# A third, D-CONCURRENT-LOCAL-CREATES-IN-ONE-AG-LOSE-VALIDATED-PICKS-AND-CRAWL:
# with nothing keeping this node's own creators apart, they pick the same
# number, validate it in parallel, and all but one lose it in phase 2, so
# the loops crawl.  RACE_KNOB=dialloc_local_claim (default 0) records each
# phase-1 pick so the other local creators skip it; the counters line also
# reads dialloc_validated_lost (every lost pick, not print-budgeted),
# dialloc_local_claim_skips and dialloc_local_claim_full.
#
# Usage: tests/create_race_last_free_inode_2node.sh <label> [RACERS=4] [FILES=800] [VALIDATE=1]
# Env:   MXFS_NODE_LIST (default test1,test2; A = the racing node, B = idle peer)
#        RACE_KNOB      the module parameter the fourth argument sets on A
#                       (default dialloc_validate)
#        RACE_KNOB_DEFAULT  the value the lap leaves RACE_KNOB at on A, the
#                       knob's compiled default (default 1, as dialloc_validate
#                       and dialloc_storm_live_only; 0 for dialloc_local_claim)
set -u
LABEL=${1:?label}
RACERS=${2:-4}
FILES=${3:-800}
VALIDATE=${4:-1}
RACE_KNOB=${RACE_KNOB:-dialloc_validate}
RACE_KNOB_DEFAULT=${RACE_KNOB_DEFAULT:-1}
case "$RACE_KNOB_DEFAULT" in ''|*[!0-9]*) echo "RACE_KNOB_DEFAULT must be a number, not '$RACE_KNOB_DEFAULT'" >&2; exit 2 ;; esac
cd "$(dirname "$0")/.." || exit 2
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-test1,test2}
A=${MXFS_NODE_LIST%%,*}
B=${MXFS_NODE_LIST##*,}
SSH=tools/mxfs_sshpass.sh
MNT=/mnt/shared
D=$MNT/race_$LABEL
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_race_$LABEL
mkdir -p "$OUT"
fails=0
ck() { if [ "$2" = "$3" ]; then echo "  PASS $1 ($2)"; else echo "  FAIL $1 got=$2 want=$3"; fails=$((fails+1)); fi; }
# rs/rsx/measure/capture_require (tests/lib/rig.sh): every capture a verdict
# is counted from crosses the boundary in the parent shell first; a failed
# acquisition is an ABORT, never a count of zero.  The racer loop that runs
# out its derived bound (124) is the pace FAIL below, not an ABORT.
. "$(dirname "$0")/lib/rig.sh"
HEALTH='shutting down\|shut down\|BUG:\|Oops\|P95-OPEN-PROTECT\|P-INODE-WEDGE\|P-WITHDRAW\|P277-\|unrecoverable\|lock request failed'
NOISE='P-TAUTH-PREPARED\|P-TAUTH-ACTIVATE\|PAGE-MINE\|HANDOFF\|TAKEOVER-RETIRE\|bdev_io\|P-AGIFC-MOD\|P150-\|P74-GRANT'
LOOP_BOUND_S=$(( RACERS * FILES * 40 / 1000 + 10 ))
PARAM=/sys/module/mxfs/parameters/$RACE_KNOB
SP=/sys/module/mxfs/parameters
STORM_CTRS="dialloc_live_storms dialloc_race_storm_backoffs dialloc_race_storm_eucleans dialloc_validated_lost dialloc_local_claim_skips dialloc_local_claim_full"

echo "=== create_race_last_free_inode_2node label=$LABEL A=$A B=$B racers=$RACERS files=$FILES $RACE_KNOB=$VALIDATE sv=$(modinfo mxfs.ko | sed -n 's/^srcversion: *//p') $(date -u +%FT%TZ) ==="
s=$(date +%s)
for n in $A $B; do
    echo "  INFO $n $(rs 20 "$n" "echo sv=\$(cat /sys/module/mxfs/srcversion) mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts) ft=\$(cat /sys/module/mxfs/parameters/force_transport) $RACE_KNOB=\$(cat $PARAM)" | tr -d '\n')"
done
ck "both nodes mounted" "$(for n in $A $B; do rs 20 "$n" "grep -c ' $MNT mxfs ' /proc/mounts"; done | tr -d '\n')" "11"
# arm the knob on the racing node and PROVE the arm took (a leg whose knob
# did not land measures the wrong build state)
value_now_into rv1 "$A" 20 "$OUT/rv_rv1_1.txt" '^-?[0-9]+$' "rv1 on $A" "echo $VALIDATE > $PARAM; cat $PARAM"
ck "$RACE_KNOB=$VALIDATE armed on $A" "$rv1" "$VALIDATE"
# the storm guard's exact counters, zeroed on A for this lap (a build without
# them prints NOCTR and the lap reports them as n/a)
measure "$A" 20 "$OUT/ctr0.txt" '^CTR0 ' "the storm counters reset on $A" "echo CTR0 \$(for c in $STORM_CTRS; do if [ -e $SP/\$c ]; then echo 0 > $SP/\$c; echo \$c=\$(cat $SP/\$c); else echo \$c=NOCTR; fi; done)"
echo "  INFO $(cat "$OUT/ctr0.txt")"
MK="RACE-$LABEL"
for n in $A $B; do rs 15 "$n" "echo '$MK' > /dev/kmsg" >/dev/null; done

measure "$A" 60 "$OUT/dirs.txt" '^r[0-9]+ ino=[0-9]+$' "the racer directories on $A" "mkdir -p $D && for r in \$(seq 1 $RACERS); do mkdir $D/r\$r; done && for r in \$(seq 1 $RACERS); do echo r\$r ino=\$(stat -c %i $D/r\$r); done"
echo "  INFO racer dirs: $(tr '\n' ' ' < "$OUT/dirs.txt")"
ck "$RACERS racer directories created" "$(grep -c 'ino=' "$OUT/dirs.txt")" "$RACERS"

LOOP_TO=$(( LOOP_BOUND_S + 30 ))
# each create is timed (EPOCHREALTIME, no fork per create; microseconds with
# the point removed) and every racer reports its longest: a create that waits
# out a storm's back-off and re-sweeps must still finish inside stall_limit_s
rsx $LOOP_TO "$A" "cd $D || exit 3; s=\$(date +%s%N); \
for r in \$(seq 1 $RACERS); do ( i=0; f=0; mx=0; while [ \$i -lt $FILES ]; do i=\$((i+1)); t0=\${EPOCHREALTIME/./}; : 2>>r\$r.err > r\$r/f\$i || { f=\$((f+1)); echo \"RACER_FAIL r=\$r i=\$i\"; }; t1=\${EPOCHREALTIME/./}; [ \$((t1 - t0)) -gt \$mx ] && mx=\$((t1 - t0)); done; e=\$(date +%s%N); echo \"RACER_DONE r=\$r iters=\$i fails=\$f wall_ms=\$(( (e - s) / 1000000 )) max_us=\$mx\" ) & done; wait; \
echo ALL_DONE wall_ms=\$(( (\$(date +%s%N) - s) / 1000000 )); \
for r in \$(seq 1 $RACERS); do echo \"ERRS r=\$r \$(sort r\$r.err | uniq -c | tr '\n' ';')\"; done" > "$OUT/loop_$A.txt"
lrc=$?
[ "$lrc" = 124 ] || capture_require "$OUT/loop_$A.txt" '^ALL_DONE wall_ms=' "the racer loop on $A"
echo "  INFO $(grep -a 'RACER_DONE\|ALL_DONE' "$OUT/loop_$A.txt" | tr '\n' ' ')"
echo "  INFO $(grep -a 'ERRS' "$OUT/loop_$A.txt" | grep -av 'ERRS r=[0-9]* $' | tr '\n' ' ')"
wall_ms=$(grep -ao 'ALL_DONE wall_ms=[0-9]*' "$OUT/loop_$A.txt" | cut -d= -f2)
done_n=$(grep -ac "RACER_DONE r=[0-9]* iters=$FILES " "$OUT/loop_$A.txt")
rfail=$(grep -ac 'RACER_FAIL' "$OUT/loop_$A.txt")
eucl=$(grep -ac 'Structure needs cleaning' "$OUT/loop_$A.txt")
cmax_us=$(grep -ao 'RACER_DONE .* max_us=[0-9]*' "$OUT/loop_$A.txt" | grep -ao 'max_us=[0-9]*' | cut -d= -f2 | sort -n | tail -1)
STALL_S=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["stall_limit_s"])' data/release_policy.json)

for n in $A $B; do
    measure "$n" 60 "$OUT/dmesg_$n.txt" '^DMESG_END$' "the kernel log on $n from the lap marker" "dmesg | sed -n '/$MK/,\$p' | grep -a 'mxfs\|XFS\|Internal error\|Corruption' | grep -av '$NOISE'; echo DMESG_END"
    measure "$n" 60 "$OUT/exhaust_$n.txt" '^[0-9]+$' "the AGI exhaustion count on $n" "dmesg | sed -n '/$MK/,\$p' | grep -ac 'P-AGIFC-MOD site=dialloc_ag.*agi_freecount=0 '; true"
done
capture_require "$OUT/dmesg_$A.txt" '^DMESG_END$' "the kernel log on $A"
capture_require "$OUT/dmesg_$B.txt" '^DMESG_END$' "the kernel log on $B"
ierr=$(grep -ac 'Internal error' "$OUT/dmesg_$A.txt")
corr=$(grep -ac 'Corruption detected' "$OUT/dmesg_$A.txt")
p72=$(grep -ac 'P72-INSTR finobt-near-fail' "$OUT/dmesg_$A.txt")
e117=$(grep -ac 'P-DIALLOC .*err=-117' "$OUT/dmesg_$A.txt")
lost=$(grep -ac 'P-DIALLOC-VALIDATED-LOST' "$OUT/dmesg_$A.txt")
grow=$(grep -ac 'P-DIALLOC-RESV-GROW' "$OUT/dmesg_$A.txt")
p2e=$(grep -ac 'P-DIALLOC-P2-EMPTY' "$OUT/dmesg_$A.txt")
exh=$(tr -d '[:space:]' < "$OUT/exhaust_$A.txt")
lkto=$(cat "$OUT/dmesg_$A.txt" "$OUT/dmesg_$B.txt" | grep -ac 'P-LKTIMEOUT')
# the restart guard's verdicts: a storm reported as live images, a storm
# backed off, and the live-image verdicts themselves (the verdict line is
# 'P-DIALLOC-DISKLIVE ino=', which the -STORM and -QFULL lines do not match)
dstorm=$(grep -ac 'P-DIALLOC-DISKLIVE-STORM' "$OUT/dmesg_$A.txt")
rstorm=$(grep -ac 'P-DIALLOC-RACE-STORM' "$OUT/dmesg_$A.txt")
liveverd=$(grep -ac 'P-DIALLOC-DISKLIVE ino=' "$OUT/dmesg_$A.txt")
measure "$A" 20 "$OUT/ctr1.txt" '^CTR1 ' "the storm counters on $A" "echo CTR1 \$(for c in $STORM_CTRS; do if [ -e $SP/\$c ]; then echo \$c=\$(cat $SP/\$c); else echo \$c=n/a; fi; done)"
ctr=$(sed 's/^CTR1 //' "$OUT/ctr1.txt" | tr '\n' ' ')
echo "  RACE-MEASURE $LABEL $RACE_KNOB=$VALIDATE racers=$RACERS files=$FILES wall_ms=${wall_ms:-?} create_max_ms=$(( ${cmax_us:-0} / 1000 )) loop_rc=$lrc racer_fails=$rfail eucl=$eucl chunk_exhaustions=${exh:-?} internal_error=$ierr corruption=$corr p72=$p72 err117=$e117 validated_lost=$lost grow=$grow p2_empty=$p2e disklive_storm_lines=$dstorm race_storm_lines=$rstorm live_verdict_lines=$liveverd ${ctr}"
grep -a 'P72-INSTR\|P-DIALLOC .*err=\|P-DIALLOC-P2-EMPTY\|P-DIALLOC-DISKLIVE-STORM\|P-DIALLOC-RACE-STORM' "$OUT/dmesg_$A.txt" | cut -c1-300 | head -8 | sed 's/^/  EVIDENCE /'
ck "every racer created all $FILES files" "$done_n" "$RACERS"
ck "no create returned an error" "$rfail" "0"
ck "no 'Structure needs cleaning' (EUCLEAN) from a create" "$eucl" "0"
ck "no XFS internal error on $A" "$ierr" "0"
ck "no 'Corruption detected' on $A" "$corr" "0"
ck "no finobt-near failure (P72-INSTR) on $A" "$p72" "0"
ck "pace: the racers finished inside $LOOP_BOUND_S s" "$( [ -n "${wall_ms:-}" ] && [ "$wall_ms" -le $(( LOOP_BOUND_S * 1000 )) ] && echo 1 || echo 0)" "1"
ck "every racer reported its longest create" "$(grep -ac 'RACER_DONE .* max_us=[0-9]' "$OUT/loop_$A.txt")" "$RACERS"
ck "no create took ${STALL_S} s or longer (stall_limit_s, data/release_policy.json)" "$( [ -n "${cmax_us:-}" ] && [ "$cmax_us" -lt $(( STALL_S * 1000000 )) ] && echo 1 || echo 0)" "1"
ck "no DLM request deadline expired on either node" "$lkto" "0"
health=$(cat "$OUT/dmesg_$A.txt" "$OUT/dmesg_$B.txt" | grep -aic "$HEALTH")
ck "kernel health A+B (window)" "$health" "0"
ck "both nodes still mounted" "$(for n in $A $B; do rs 20 "$n" "grep -c ' $MNT mxfs ' /proc/mounts"; done | tr -d '\n')" "11"
# leave the rig on the default: the knob is rig state, not session state
value_now_into rv2 "$A" 20 "$OUT/rv_rv2_2.txt" '^-?[0-9]+$' "rv2 on $A" "echo $RACE_KNOB_DEFAULT > $PARAM; cat $PARAM"
ck "$RACE_KNOB restored to $RACE_KNOB_DEFAULT on $A" "$rv2" "$RACE_KNOB_DEFAULT"
wall=$(( $(date +%s) - s ))
if [ $fails = 0 ]; then echo "RESULT: PASS label=$LABEL wall=${wall}s evidence=$OUT"; else echo "RESULT: FAIL label=$LABEL fails=$fails wall=${wall}s evidence=$OUT"; fi
exit $fails
