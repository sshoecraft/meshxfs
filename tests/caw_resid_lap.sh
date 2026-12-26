#!/bin/bash
# tests/caw_resid_lap.sh <label> [SECS=120] -- D-SCSI-CAW-GOOD-WITH-A-RESIDUAL-IS-TAKEN-AS-A-COMPLETE-SWAP
#
# A COMPARE AND WRITE that the target answers GOOD with a non-zero residual was taken as a landed swap.  With
# caw_resid_check=1 (the fix, the default) both swap paths (pal/linux/kern.c caw_good_resid: the sector swap and the
# whole-page span swap) return -EIO, the outcome-unknown answer every caller must reconcile; 0 is the control (taken
# as success, as before).  No target on the rig answers a residual, so the lap makes them up: dbg_caw_resid_inject=N
# (TEST ONLY) reports the next N swaps the target answered GOOD with no residual as if a residual of one block had
# come back.  Those swaps did land, so the fix arm shows every caller it reaches handling an outcome unknown for a
# swap that in fact landed (re-read, reconcile) with nothing lost, nothing stalled and no node shut down; the control
# shows the same injections taken as success.
#
# Runs on a 2-node pool already prepped and mounted (a lap queue's run.sh prep_cluster line before it), on either
# transport: on disk/caw the injections reach the CAW lock words and the disklock heartbeat (sector swaps); on
# net/mesh the TCP authority ledger's commits (span swaps, and the ticket protocol's sector swaps) and the heartbeat.
#   1. every node: on the lap's module, mounted, probes on, the switches present; caw_resid_seen read; its kernel log
#      followed into a node file from the lap's mark (tests/lib/rig.sh kmsg_follow_start); caw_resid_check=CHECK.
#   2. IDLE window, IDLE_S seconds with no workload: every INJ_EVERY s each node arms dbg_caw_resid_inject=INJ_N, so
#      the injected swaps are the ones an idle mount makes (heartbeat beats, lease and ledger upkeep).
#   3. CHURN window: tests/agfl_churn_lap.sh <label>w SECS (both nodes churn one directory, sync, verify every file
#      left), with the same injector re-arming on every node throughout.
#   4. the injector stopped and disarmed (0), caw_resid_seen read, caw_resid_check back to 1 (the default) for what
#      follows; each node's kernel-log window read from the follower's file (start and end marks required).
#
# GRADING.  The churn lap's own RESULT is read for its workload fields (bad, errors, stalls, verify_*, timed_out,
# step_failed, no_answer) but not for kernel_fault: its fault scan counts any 'I/O error' text, and in the fix arm
# every injected CAW lock-word swap prints, by design, 'dlm_caw: caw_slot N I/O error -5, retry ...' before the copy
# sent again resolves it (dlm/dlm_caw.c, the answer-lost path).  This lap scans the whole lap's window itself with the
# same fault pattern, minus exactly that retry line in the fix arm, whose count must not exceed the node's injected
# swaps (caw_resid_seen's rise); the control arm excludes nothing (no injected -EIO exists there).
#   EXPOSED = on every node caw_resid_seen rose in the idle window and in the churn window, and the node's window
#     holds P-CAW-RESID injected=1 check=CHECK lines; across the nodes, on disk/caw at least one injected line's site
#     is a heartbeat caller (hb_ / beat / disklock) and one a CAW lock-word caller (caw_slot / dlm_caw); on net/mesh at
#     least one path=span line and one heartbeat site.  Not exposed: VACUOUS (exit 3).
#   CHECK=1 (fix) PASS = exposed, the churn clean, no fault line in any node's window outside the excluded retry
#     lines, the retry lines within the injected count, the injector disarmed and every node still mounted.  Else
#     FAIL (exit 1).
#   CHECK=0 (control) PASS control=DEMONSTRATED = exposed with the lines saying check=0, the churn clean, no fault
#     line and no retry line at all (the injected swaps had landed and were taken as success).  Else FAIL.
#   real=<n> counts P-CAW-RESID injected=0 lines: a residual the target really answered.  It fails neither arm by
#     itself (the fix exists for it) but is printed on the RESULT line and needs a record of its own.
#   A tests/pool_volume_check.sh line after the lap gives chk_mxfs's verdict on the volume.
# Usage: CHECK=0|1 [INJ_N=1] [INJ_EVERY=4] [IDLE_S=24] tests/caw_resid_lap.sh <label> [SECS]
# Bound (derived, every step at its own bound): preconditions 25 + followers 30 + switch set 20 + idle IDLE_S + its
#   injector's last arm 15 + drain 15 + churn lap SECS + 310 (its header) + injector stop 15 + disarm/read/restore 40
#   + end marks 20 + windows 30 + followers stopped 20 = SECS + IDLE_S + 555; at SECS=120 IDLE_S=24: 699 s, a queue
#   line of 700.  Expected about SECS + IDLE_S + 120.
set -u
LABEL=${1:?label}
SECS=${2:-120}
CHECK=${CHECK:-}
case "$CHECK" in 0|1) ;; *) echo "RESULT: ABORT label=$LABEL stage=args CHECK must be 0 or 1"; exit 2 ;; esac
INJ_N=${INJ_N:-1}
INJ_EVERY=${INJ_EVERY:-4}
IDLE_S=${IDLE_S:-24}
cd "$(dirname "$0")/.." || exit 2
HERE=$(pwd)
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
IFS=, read -r -a NODES <<<"$MXFS_NODE_LIST"
[ "${#NODES[@]}" = 2 ] || { echo "RESULT: ABORT label=$LABEL stage=nodes need exactly two pool nodes (got '${MXFS_NODE_LIST}')"; exit 2; }
SSH=tools/mxfs_sshpass.sh
MNT=${MNT:-/mnt/shared}
P=/sys/module/mxfs/parameters
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_cawresid_c${CHECK}_$LABEL
mkdir -p "$OUT"
. "$HERE/tests/lib/rig.sh"
MARK="CAWRESID-$LABEL-$$"
KF=/root/cawresid.$LABEL.$$.kmsg
STOP=$OUT/injector.stop
FAULTRX='BUG:\|Oops\|WARNING:\|hung_task\|blocked for more than\|Shutting down filesystem\|Corruption\|Metadata corruption detected\|Metadata CRC error\|I/O error\|Internal error\|xfs_do_force_shutdown\|Filesystem has been shut down\|general protection fault\|list_add corruption\|list_del corruption\|KASAN\|KFENCE\|UBSAN\|MX-DOUBLEGRANT\|P-TAUTH-RELEASE-STUCK\|P-TAUTH-LOCAL-RELEASE-FAIL\|P-TAUTH-FAILSTOP'
RETRYRX='dlm_caw: caw_slot [0-9]* I/O error -5, retry'
SV=$(modinfo "${MXFS_KO:-mxfs.ko}" 2>/dev/null | sed -n 's/^srcversion: *//p')
s0=$(date +%s)
echo "=== caw_resid_lap label=$LABEL CHECK=$CHECK nodes=$MXFS_NODE_LIST secs=$SECS idle_s=$IDLE_S inj_n=$INJ_N inj_every=${INJ_EVERY}s sv=$SV $(date -u +%FT%TZ) ==="

disarm_all() {
    for n in "${NODES[@]}"; do
        ( rs 15 "$n" "echo 0 > $P/dbg_caw_resid_inject; echo inj=\$(cat $P/dbg_caw_resid_inject)" > "$OUT/disarm_$n.txt" ) &
    done
    wait
}
# whatever ends the lap, no injection is left armed on a node and no follower left running
cleanup() {
    touch "$STOP"
    [ -n "${IPID:-}" ] && wait "$IPID" 2>/dev/null
    disarm_all
    for n in "${NODES[@]}"; do
        ( rs 15 "$n" "echo 1 > $P/caw_resid_check; kill \$(cat $KF.pid) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null ) &
    done
    wait
}
trap cleanup EXIT

# 1. preconditions: the lap's module, mounted, probes on (the injected lines are dynamic debug), switches present
for n in "${NODES[@]}"; do
    ( rs 25 "$n" "echo sv=\$(cat /sys/module/mxfs/srcversion 2>/dev/null) mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts) ft=\$(cat $P/force_transport 2>/dev/null) chk=\$(cat $P/caw_resid_check 2>/dev/null) inj=\$(cat $P/dbg_caw_resid_inject 2>/dev/null) seen=\$(cat $P/caw_resid_seen 2>/dev/null) dyn=\$(grep -a 'P-CAW-RESID' /proc/dynamic_debug/control 2>/dev/null | grep -c ' =[a-z]*p')" > "$OUT/info_$n.txt" ) &
done
wait
bad=0; FT=""
declare -A SEEN0=()
for n in "${NODES[@]}"; do
    info=$(grep -a '^sv=' "$OUT/info_$n.txt" | head -1)
    echo "  INFO $n $info"
    printf '%s' "$info" | grep -q "sv=$SV " || { echo "  PRECOND $n srcversion != ${MXFS_KO:-tree mxfs.ko} ($SV)"; bad=1; }
    printf '%s' "$info" | grep -q ' mounted=1 ' || { echo "  PRECOND $n not mounted"; bad=1; }
    printf '%s' "$info" | grep -qE ' chk=[01] inj=[0-9]+ seen=[0-9]+ ' || { echo "  PRECOND $n lacks caw_resid_check / dbg_caw_resid_inject / caw_resid_seen"; bad=1; }
    printf '%s' "$info" | grep -qE ' dyn=[1-9]' || { echo "  PRECOND $n: the P-CAW-RESID probe is not enabled (dynamic debug), so no injected line could print"; bad=1; }
    ft=$(printf '%s' "$info" | sed -n 's/.* ft=\([01]\) .*/\1/p')
    [ -n "$ft" ] || { echo "  PRECOND $n: force_transport unreadable"; bad=1; }
    [ -z "$FT" ] || [ "$FT" = "$ft" ] || { echo "  PRECOND nodes disagree on force_transport"; bad=1; }
    FT=$ft
    SEEN0[$n]=$(printf '%s' "$info" | sed -n 's/.* seen=\([0-9]*\) .*/\1/p')
done
[ "$bad" = 0 ] || { echo "RESULT: INFRA label=$LABEL precondition not met evidence=$OUT"; exit 2; }
TRANSPORT=$([ "$FT" = 1 ] && echo net || echo caw)
echo "--- transport=$TRANSPORT (force_transport=$FT) (+$(( $(date +%s) - s0 ))s)"

for n in "${NODES[@]}"; do
    ( kmsg_follow_start "$n" "$MARK" "$KF" ) > "$OUT/follow_$n.log" 2>&1 &
done
wait
for n in "${NODES[@]}"; do
    if grep -aq 'RESULT: ABORT' "$OUT/follow_$n.log"; then
        grep -a 'ABORT' "$OUT/follow_$n.log" | head -2
        echo "RESULT: INFRA label=$LABEL the kernel-log follower on $n did not start evidence=$OUT"; exit 2
    fi
done
for n in "${NODES[@]}"; do
    ( rs 20 "$n" "echo $CHECK > $P/caw_resid_check; echo chk=\$(cat $P/caw_resid_check)" > "$OUT/set_$n.txt" ) &
done
wait
for n in "${NODES[@]}"; do
    grep -q "^chk=$CHECK\$" "$OUT/set_$n.txt" || { echo "RESULT: INFRA label=$LABEL caw_resid_check=$CHECK did not take on $n ($(tr '\n' ' ' < "$OUT/set_$n.txt")) evidence=$OUT"; exit 2; }
done

# the injector: every INJ_EVERY s, every node armed with INJ_N at once; one line per arm and node in arms.txt
injector() {
    local k=0
    while [ ! -e "$STOP" ]; do
        k=$((k + 1))
        for n in "${NODES[@]}"; do
            ( r=$(rs 10 "$n" "echo $INJ_N > $P/dbg_caw_resid_inject && echo ok"); echo "$k $n ${r:-fail} $(date -u +%T)" >> "$OUT/arms.txt" ) &
        done
        wait
        sleep "$INJ_EVERY"
    done
}
seen_into() {  # <tag>: every node's caw_resid_seen into seen_<tag>_<node>.txt
    for n in "${NODES[@]}"; do
        ( rs 15 "$n" "echo seen=\$(cat $P/caw_resid_seen) inj=\$(cat $P/dbg_caw_resid_inject)" > "$OUT/seen_$1_$n.txt" ) &
    done
    wait
}
seen_of() { sed -n 's/^seen=\([0-9]*\) .*/\1/p' "$OUT/seen_$1_$2.txt" 2>/dev/null | head -1; }

# 2. the idle window
echo "--- idle window ${IDLE_S}s with the injector (+$(( $(date +%s) - s0 ))s)"
rm -f "$STOP"; injector & IPID=$!
sleep "$IDLE_S"
touch "$STOP"; wait "$IPID"; IPID=""
drained=0
for i in $(seq 1 15); do
    seen_into idle
    left=$(cat "$OUT"/seen_idle_*.txt 2>/dev/null | sed -n 's/.* inj=\([0-9]*\).*/\1/p' | awk '{s += $1} END {print s + 0}')
    [ "$(grep -c '^seen=' "$OUT"/seen_idle_*.txt 2>/dev/null | awk -F: '{s += $2} END {print s + 0}')" = 2 ] && [ "$left" = 0 ] && { drained=1; break; }
    sleep 1
done
echo "--- idle window done: drained=$drained arms=$(grep -c ' ok ' "$OUT/arms.txt" 2>/dev/null || echo 0) $(for n in "${NODES[@]}"; do echo -n "$n:seen=$(seen_of idle "$n") "; done)(+$(( $(date +%s) - s0 ))s)"
cp "$OUT/arms.txt" "$OUT/arms_idle.txt" 2>/dev/null; : > "$OUT/arms.txt"

# 3. the churn window, the injector re-arming throughout
echo "--- churn window: tests/agfl_churn_lap.sh ${LABEL}w $SECS (+$(( $(date +%s) - s0 ))s)"
rm -f "$STOP"; injector & IPID=$!
tests/agfl_churn_lap.sh "${LABEL}w" "$SECS" > "$OUT/churn.txt" 2>&1 < /dev/null
crc=$?
touch "$STOP"; wait "$IPID"; IPID=""
grep -a '^  \|^RESULT' "$OUT/churn.txt" | cut -c1-300 | sed 's/^/  churn: /' | head -30
CHURN=$(grep -a '^RESULT:' "$OUT/churn.txt" | tail -1)

# 4. disarm, counters, restore the default, windows
disarm_all
seen_into end
for n in "${NODES[@]}"; do
    ( rs 15 "$n" "echo 1 > $P/caw_resid_check; echo chk=\$(cat $P/caw_resid_check) mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)" > "$OUT/restore_$n.txt" ) &
done
wait
for n in "${NODES[@]}"; do
    ( rs 20 "$n" "echo $MARK-END > /dev/kmsg; i=0; while [ \$i -lt 10 ]; do grep -qaF -- '$MARK-END' $KF && break; sleep 1; i=\$((i + 1)); done"
      window_into "$OUT/kmsg_$n.txt" "$n" 30 "$MARK" "$KF" ) > "$OUT/window_$n.log" 2>&1 &
done
wait
for n in "${NODES[@]}"; do
    ( rs 20 "$n" "kill \$(cat $KF.pid) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null ) &
done
wait

# GRADING
fld() { printf '%s' "$CHURN" | grep -o " $1=[^ ]*" | head -1 | cut -d= -f2; }
churn_clean=1
for k in bad errors stalls verify_bad verify_errors verify_disagree verify_missing; do
    [ "$(fld $k)" = 0 ] || churn_clean=0
done
for k in timed_out step_failed no_answer; do
    [ "$(fld $k)" = none ] || churn_clean=0
done
[ -n "$CHURN" ] || churn_clean=0
tot_hb=0; tot_lock=0; tot_span=0; tot_real=0; faults=""; kmiss=""; exposed_nodes=0; mounted_all=1; disarmed_all=1; retry_over=""
summary_nodes=""
for n in "${NODES[@]}"; do
    kf="$OUT/kmsg_$n.txt"
    s0n=${SEEN0[$n]:-x}; si=$(seen_of idle "$n"); se=$(seen_of end "$n")
    d_idle=$(( ${si:-0} - ${s0n:-0} )); d_churn=$(( ${se:-0} - ${si:-0} ))
    [ -n "$si" ] && [ -n "$se" ] || { d_idle=-1; d_churn=-1; }
    grep -q ' mounted=1$' "$OUT/restore_$n.txt" 2>/dev/null || mounted_all=0
    grep -q '^inj=0$' "$OUT/disarm_$n.txt" 2>/dev/null || disarmed_all=0
    if [ ! -s "$kf" ] || ! grep -qaF -- "$MARK" "$kf" || ! grep -qaF -- "$MARK-END" "$kf"; then
        kmiss="$kmiss${kmiss:+,}$n"
        echo "  $n kernel log: NO COMPLETE WINDOW ($(grep -a 'ABORT' "$OUT/window_$n.log" 2>/dev/null | head -1 | cut -c1-160))"
        summary_nodes="$summary_nodes $n:window=missing"
        continue
    fi
    grep -a 'P-CAW-RESID ' "$kf" > "$OUT/resid_$n.txt"
    count_file_into inj "$OUT/resid_$n.txt" "injected=1 check=$CHECK "
    count_file_into injx "$OUT/resid_$n.txt" 'injected=1 '
    count_file_into real "$OUT/resid_$n.txt" 'injected=0 '
    count_file_into span "$OUT/resid_$n.txt" 'path=span .*injected=1 '
    count_file_into sector "$OUT/resid_$n.txt" 'path=sector .*injected=1 '
    grep -a 'injected=1 ' "$OUT/resid_$n.txt" | grep -o 'site=[A-Za-z0-9_.]*' | sort | uniq -c | sort -rn > "$OUT/sites_$n.txt"
    # heartbeat: hb_io_exec (dlm/disklock.c) or the worker it is inlined into; lock words: caw_slot_amb
    # (dlm/dlm_caw.c) and its kin -- %pS names the function, so the match is on the name's parts
    hb=$(grep -a 'injected=1 ' "$OUT/resid_$n.txt" | grep -ac 'site=[A-Za-z0-9_]*\(hb_\|beat\|disklock\)')
    lock=$(grep -a 'injected=1 ' "$OUT/resid_$n.txt" | grep -ac 'site=[A-Za-z0-9_]*\(caw_slot\|dlm_caw\)')
    count_file_into retry "$kf" "$RETRYRX"
    count_file_into lost_landed "$kf" 'P-CAW-ANSWER-LOST-LANDED'
    count_file_into lost_unres "$kf" 'P-CAW-ANSWER-LOST-UNRESOLVED'
    if [ "$CHECK" = 1 ]; then
        hit=$(grep -a "$FAULTRX" "$kf" | grep -av "$RETRYRX" | head -3)
        [ "$d_churn" -ge 0 ] && [ "$retry" -le $(( d_idle + d_churn )) ] || retry_over="$retry_over${retry_over:+,}$n"
    else
        hit=$(grep -a "$FAULTRX" "$kf" | head -3)
    fi
    nhit=$(printf '%s' "$hit" | grep -c .)
    [ "$nhit" = 0 ] || { faults="$faults${faults:+,}$n"; printf '%s\n' "$hit" | cut -c1-300 | sed "s/^/    $n FAULT: /"; }
    tot_hb=$(( tot_hb + hb )); tot_lock=$(( tot_lock + lock )); tot_span=$(( tot_span + span )); tot_real=$(( tot_real + real ))
    [ "$d_idle" -ge 1 ] && [ "$d_churn" -ge 1 ] && [ "$inj" -ge 1 ] && exposed_nodes=$(( exposed_nodes + 1 ))
    echo "  $n seen: start=$s0n idle=$si end=$se (+$d_idle idle, +$d_churn churn) lines: injected=$injx (check=$CHECK: $inj) sector=$sector span=$span real=$real sites hb=$hb lock=$lock retry_lines=$retry answer_lost landed=$lost_landed unresolved=$lost_unres faults=$nhit"
    head -6 "$OUT/sites_$n.txt" | sed "s/^/    $n /"
    summary_nodes="$summary_nodes $n:idle+$d_idle,churn+$d_churn,inj=$inj,retry=$retry,landed=$lost_landed,unres=$lost_unres"
done
exposed=0
if [ "$exposed_nodes" = 2 ]; then
    if [ "$TRANSPORT" = caw ]; then
        [ "$tot_hb" -ge 1 ] && [ "$tot_lock" -ge 1 ] && exposed=1
    else
        [ "$tot_span" -ge 1 ] && [ "$tot_hb" -ge 1 ] && exposed=1
    fi
fi
summary="arm=$([ "$CHECK" = 1 ] && echo fix || echo control) transport=$TRANSPORT exposed=$exposed sites_hb=$tot_hb sites_lock=$tot_lock span=$tot_span real=$tot_real churn_clean=$churn_clean churn_rc=$crc faults=${faults:-none} kmsg_missing=${kmiss:-none} retry_over=${retry_over:-none} mounted_all=$mounted_all disarmed_all=$disarmed_all nodes=[${summary_nodes# }] wall=$(( $(date +%s) - s0 ))s evidence=$OUT churn=[$(printf '%s' "$CHURN" | sed 's/ evidence=.*//' | cut -c1-260)]"
if [ -n "$kmiss" ]; then
    echo "RESULT: INFRA label=$LABEL $summary"; exit 2
fi
if [ "$exposed" != 1 ]; then
    echo "RESULT: VACUOUS label=$LABEL $summary"; exit 3
fi
ok=0
if [ "$churn_clean" = 1 ] && [ -z "$faults" ] && [ "$mounted_all" = 1 ] && [ "$disarmed_all" = 1 ]; then
    if [ "$CHECK" = 1 ]; then
        [ -z "$retry_over" ] && ok=1
    else
        retries=$(cat "$OUT"/kmsg_*.txt | grep -ac "$RETRYRX")
        [ "$retries" = 0 ] && ok=1
    fi
fi
if [ "$ok" = 1 ]; then
    echo "RESULT: PASS label=$LABEL$([ "$CHECK" = 0 ] && echo ' control=DEMONSTRATED') $summary"; exit 0
fi
echo "RESULT: FAIL label=$LABEL $summary"; exit 1
