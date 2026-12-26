#!/bin/bash
# tests/agfl_churn_lap.sh <label> [SECS=180] -- both pool nodes churn one directory's AG free list at once
# (tests/agfl_churn.py work: fragmented files written, fsynced, read back, half unlinked, repeated), then, both
# stopped and synced, each node reads back every file left (verify).
#
# WHY.  D-AGFL-READ-HAS-NO-TENURE-CHECK-SIBLING-ON-FRESH-GRANT-USES-STALE-FREELIST needs a peer that changes the AGFL
# during its tenure, so that the copy this node cached in its own earlier tenure is stale at its next fresh grant.
# d0941's small files rarely touched the free list (lapq_agt1: every window AGFL compared equal to the platter).
# Fragmented extents allocated and freed in one AG by both nodes split and join the free-space btrees, and the
# btrees take blocks from and return them to the AGFL on both nodes in alternating tenures.
#
# Runs on a pool already prepped and mounted (a lap queue's run.sh prep_cluster line before it).  Prints each node's
# 'AGFLCHURN WORK' and 'AGFLCHURN VERIFY' lines, its PROBLEM lines (first 6), and
# 'RESULT: PASS|FAIL|INFRA label=<l> files=<a+b> bad=<n> errors=<n> stalls=<n> verify_bad=<n> verify_errors=<n>
#  verify_disagree=<0|1> verify_missing=<0|1> kernel_fault=<node,...|none> timed_out=<node:step,...|none>
#  step_failed=<node:step:why,...|none> no_answer=<node:step:why,...|none>'
# FAIL (exit 1) on any bad record, error, operation over 30 s (the workers' and verify's), a fault or ledger-anomaly
# line in a node's kernel log of the lap, a kernel-log window that could not be read, a step (reset, work, sync,
# verify) that overran its
# bound or answered with a non-zero status or no tally, nodes whose verify of the one shared directory disagrees in
# files, records, bad or errors (counted once), or a directory holding other than the files the workers kept
# (written, read back, not unlinked).  INFRA (exit 2) when a node is not on the lap's module or not mounted, or -- with
# nothing failed -- a node never answered (ssh itself failed).  FAIL outranks INFRA.
#
# Env: MXFS_NODE_LIST (from the lap queue), MNT (default /mnt/shared), FILES (16), SPAN_KIB (2048).
# KERNEL LOG.  Each node's kernel log is followed into a file on the node from a mark written at the lap's start
# (tests/lib/rig.sh kmsg_follow_start) and read back after verify: the 1 MiB ring wraps in ~150 s under this
# workload's probes, so a dmesg after the lap holds none of the churn (lapq_agt15/16: rings began 150 s before the
# read).  Any BUG:/Oops/WARNING:/hung task/blocked task/shutdown/Corruption line, or a ledger anomaly (MX-DOUBLEGRANT,
# P-TAUTH-RELEASE-STUCK/LOCAL-RELEASE-FAIL/FAILSTOP) fails the lap with the line; a window without its mark fails it
# too (nothing could be checked).  kmsg_<node>.txt keeps the window, kmsg_agfl_<node>.txt its P-AGFL- lines.
#
# Bound (derived from the steps' own bounds, so the lap always prints its RESULT before a queue bound ends it):
# precondition probes 25 + followers started 30 (20 s ssh + 10 s mark check) + directory reset 30 + work SECS + 50 +
# syncs 30 + verify 60 + end marks 20 + kernel-log windows 30 + followers stopped 20 (every per-node step on all
# nodes at once) = SECS + 295, plus 15 s for the script's own time (lock wrapper, modinfo, tally) -> a queue line of
# SECS + 310 (490 s at SECS=180).  Every step that hits its own bound is reported in timed_out= and fails the lap.  A healthy lap takes
# about SECS + 40 (lapq_agt15-17: 209-221 s at SECS=180, before the follower).
#
# MODE=shared strides record ownership by two slots, so it runs on two nodes only (three would make slots 0 and 2
# own the same records and report bad records with no filesystem fault).
#
# DEPART_AT=<s> (two nodes, MODE=own; 0 = off): the second node churns only DEPART_AT seconds, syncs and unmounts
# cleanly while the first churns on to SECS, so the first is left a SOLE SURVIVOR holding AG-metadata copies it cached
# before the departed node's last tenures (D-SOLE-SURVIVOR-AG-META-READS-SKIP-THE-READ-TIME-CHECK-IN-THE-FRESH-GRANT-
# WINDOW).  The survivor's window counters (DEPART_PARAMS, read from /sys/module/mxfs/parameters) are read just
# before the departure (depart_before.txt) and after its own work (depart_after.txt); their difference is what the
# survivor's fresh grants saw alone.  The departure's sync and unmount are timed (depart.txt: a step over 30 s is a
# stall and fails the lap, a failed or stuck unmount fails it).  Only the survivor verifies (the departed node holds
# no mount); after the kernel-log windows the departed node mounts the volume again with the device and options its
# own /proc/mounts line showed before it left, so a following tests/pool_volume_check.sh finds every node mounted.
# Extra bound in this mode: the departure's sync 30 + unmount 60 + two counter reads 2 x 20 + the remount 60 = 190 s,
# run inside the survivor's work except the remount: a queue line of SECS + 310 + 70.
# DEPART_CYCLES=<k> (default 1) repeats the departure: after each, the survivor churns ALONE_S (20) alone, its
# counters are read again, and the departed node mounts back and churns the next DEPART_AT.  A single departure gives
# the survivor one fresh grant alone (lapq_sol1: dbg_agfl_window_read_n alone = 1 in every lap), so a lap that must
# expose the sole-survivor window more than once departs more than once.  The 'alone' counters are then the sum over
# the k alone windows (after_c - before_c), each departure and each remount is graded, and the departed node ends
# the lap mounted.  The survivor's SECS must cover the cycles: k x (DEPART_AT + ALONE_S + ~20 s of sync, unmount,
# reads and mount) ahead of its end; the script refuses less.
set -u
LABEL=${1:?label}
SECS=${2:-180}
FILES=${FILES:-16}
SPAN_KIB=${SPAN_KIB:-2048}
MODE=${MODE:-own}       # own: each node its own files; shared: both nodes interleave records in one set of files
DEPART_AT=${DEPART_AT:-0}
DEPART_CYCLES=${DEPART_CYCLES:-1}
ALONE_S=${ALONE_S:-20}
DEPART_PARAMS=${DEPART_PARAMS:-"dbg_agfl_window_read_n agfl_window_cmp_n agfl_window_stale_before_n agfl_window_stale_after_n agfl_window_read_n agfl_window_read_stale_n agfl_window_read_own_n agf_window_read_n agf_window_read_stale_n agf_window_read_own_n agi_window_read_n agi_window_read_stale_n agi_window_read_own_n agf_window_summary_bad_n agi_window_summary_bad_n ag_window_drop_n agfl_prewalk_reread_n ag_meta_sole_checked_n agf_window_stale_before_n agi_window_stale_before_n freeob_resolved_alone_n"}
cd "$(dirname "$0")/.." || exit 2
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-test1,test2}
IFS=, read -r -a NODES <<<"$MXFS_NODE_LIST"   # every pool node works (3 nodes on 2 AGs share one: see below)
A=${NODES[0]}
SSH=tools/mxfs_sshpass.sh
MNT=${MNT:-/mnt/shared}
D=$MNT/agflchurn_$LABEL
PY="python3 /src/mxfs/tests/agfl_churn.py"
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_agflchurn_$LABEL
# REGRADE=<an earlier lap's evidence directory>: grade its files again with this script's verdict, touching no node
# and writing nothing
# (MXFS_NODE_LIST must name the nodes whose work_<node>.txt it holds; a lap from before reset.txt/sync_<node>.txt
# existed is graded as if those steps had passed, and says so)
REGRADE=${REGRADE:-}
if [ -n "$REGRADE" ]; then
    OUT=$REGRADE
    [ -f "$OUT/reset.txt" ] || { echo "  REGRADE: no reset.txt (older lap), treated as RC=0"; RESET_ASSUMED=1; }
else
    mkdir -p "$OUT"
fi
filt() { grep -av '^Unauthorized\|^Warning:\|^If you\|^$'; }
rs() { timeout "$1" $SSH "$2" "$3" 2>/dev/null | filt; }
[ "$MODE" != shared ] || [ "${#NODES[@]}" -le 2 ] || {
    echo "RESULT: INFRA label=$LABEL MODE=shared runs on two nodes only (got ${#NODES[@]}): its record stride is two slots"; exit 2; }
if [ "$DEPART_AT" != 0 ]; then
    [ "${#NODES[@]}" = 2 ] && [ "$MODE" = own ] && [ "$DEPART_AT" -lt "$SECS" ] || {
        echo "RESULT: INFRA label=$LABEL DEPART_AT needs two nodes, MODE=own and DEPART_AT < SECS (got ${#NODES[@]} nodes, $MODE, $DEPART_AT/$SECS)"; exit 2; }
    [ "$DEPART_CYCLES" = 1 ] || [ $(( DEPART_CYCLES * (DEPART_AT + ALONE_S + 20) )) -lt "$SECS" ] || {
        echo "RESULT: INFRA label=$LABEL DEPART_CYCLES=$DEPART_CYCLES x (DEPART_AT $DEPART_AT + ALONE_S $ALONE_S + 20) does not fit inside SECS $SECS"; exit 2; }
    B=${NODES[1]}
fi
# a node that verifies: every node, except the departed one in DEPART_AT mode
verifies() { [ "$DEPART_AT" = 0 ] || [ "$1" != "${B:-}" ]; }
# the survivor's counters, one 'name=value' per line, into <file>
read_params() {  # <file>
    rs 20 "$A" "cd /sys/module/mxfs/parameters && for p in $DEPART_PARAMS; do echo \$p=\$(cat \$p 2>/dev/null || echo NA); done" > "$1"
}
MARK="AGFLCHURN-$LABEL-$$"
KF=/root/agflchurn.$LABEL.$$.kmsg

SV=$(modinfo "${MXFS_KO:-mxfs.ko}" 2>/dev/null | sed -n 's/^srcversion: *//p')
echo "=== agfl_churn_lap label=$LABEL nodes=$MXFS_NODE_LIST mode=$MODE secs=$SECS files=$FILES span_kib=$SPAN_KIB sv=$SV $(date -u +%FT%TZ) ==="
if [ -z "$REGRADE" ]; then
bad=0
for n in "${NODES[@]}"; do
    ( rs 25 "$n" "echo sv=\$(cat /sys/module/mxfs/srcversion 2>/dev/null) mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)" > "$OUT/info_$n.txt" ) &
done
wait
for n in "${NODES[@]}"; do
    info=$(cat "$OUT/info_$n.txt")
    echo "  INFO $n $info"
    echo "$info" | grep -q "sv=$SV" || { echo "  PRECOND $n srcversion != ${MXFS_KO:-tree mxfs.ko} ($SV)"; bad=1; }
    echo "$info" | grep -q "mounted=1" || { echo "  PRECOND $n not mounted"; bad=1; }
done
[ "$bad" = 0 ] || { echo "RESULT: INFRA label=$LABEL precondition not met"; exit 2; }
# every node's kernel log followed into a file from the lap's mark (all nodes at once; a follower that cannot show
# its mark is a rig fault found before anything ran)
. tests/lib/rig.sh
for n in "${NODES[@]}"; do
    ( kmsg_follow_start "$n" "$MARK" "$KF" ) > "$OUT/follow_$n.log" 2>&1 &
done
wait
for n in "${NODES[@]}"; do
    if grep -aq 'RESULT: ABORT' "$OUT/follow_$n.log"; then
        grep -a 'ABORT' "$OUT/follow_$n.log" | head -2
        for m in "${NODES[@]}"; do rs 20 "$m" "kill \$(cat $KF.pid) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null; done
        echo "RESULT: INFRA label=$LABEL the kernel-log follower on $n did not start evidence=$OUT"; exit 2
    fi
done
# the directory reset is a file operation like any other: its rc and wall are kept and an overrun fails the lap
t0=$(date +%s%N)
{ timeout 30 $SSH "$A" "rm -rf $D && mkdir -p $D && sync; echo RC=\$?" < /dev/null; echo "LOCALRC=$?"; } 2>&1 | filt > "$OUT/reset.txt"
echo "ms=$(( ($(date +%s%N) - t0) / 1000000 ))" >> "$OUT/reset.txt"
echo "  RESET $A $(tr '\n' ' ' < "$OUT/reset.txt")"

# under tests/with_host_load.sh LOAD=1 the host storm starts here, as the workers do: never during the prep (the prep's
# preflight refuses a saturated host) and not during this lap's own probes, followers and reset
[ -n "${HOSTLOAD_START_MARK:-}" ] && { touch "$HOSTLOAD_START_MARK" && echo "  HOSTLOAD start mark touched $(date -u +%FT%TZ)"; }

slot=0
for n in "${NODES[@]}"; do
    secs=$SECS
    [ "$DEPART_AT" != 0 ] && [ "$n" = "$B" ] && secs=$DEPART_AT
    if [ "$MODE" = shared ]; then
        wcmd="$PY shared $D $n $slot $secs --files $FILES --span-kib $SPAN_KIB"
    else
        # --nodes: the workers share --fill (0.5) of the volume, so a fast lap churns at a steady footprint
        # instead of filling it (lapq_ggs2 lap 15: a real ENOSPC on the 2 GiB volume)
        wcmd="$PY work $D $n $secs --files $FILES --span-kib $SPAN_KIB --nodes ${#NODES[@]}"
    fi
    if [ "$DEPART_AT" != 0 ] && [ "$n" = "$B" ]; then
        # the departing node, DEPART_CYCLES times: its churn (a tag of its own per cycle, so no cycle rewrites
        # another's files), then (the survivor still churning) its sync, the survivor's counters, and its clean
        # unmount, each timed.  With one cycle it stays away to the lap's end; with more, the survivor churns
        # ALONE_S alone, its counters are read again, and the node mounts back and churns the next cycle.  Every
        # cycle's files carry the suffix _c<k> (one cycle: the plain names); work_<node>.txt and sync_<node>.txt
        # gather them for the grading below.
        ( for c in $(seq 1 "$DEPART_CYCLES"); do
              sfx=""; tag=$n
              [ "$DEPART_CYCLES" = 1 ] || { sfx="_c$c"; tag="${n}c$c"; }
              cwcmd="$PY work $D $tag $secs --files $FILES --span-kib $SPAN_KIB --nodes ${#NODES[@]}"
              { timeout $(( secs + 50 )) $SSH "$n" "timeout -k 5 $(( secs + 30 )) $cwcmd; echo RC=\$?" < /dev/null; echo "LOCALRC=$?"; } 2>&1 | filt > "$OUT/work_$n$sfx.txt"
              rs 20 "$n" "grep ' $MNT mxfs ' /proc/mounts | head -1" > "$OUT/depart_mountline.txt"
              # syncfs of the MXFS mount only, as the lap's own sync step below (lapq_agt21)
              t0=$(date +%s%N); timeout 30 $SSH "$n" "sync -f $MNT" < /dev/null > /dev/null 2>&1; src=$?
              echo "SYNC rc=$src ms=$(( ($(date +%s%N) - t0) / 1000000 ))" > "$OUT/sync_$n$sfx.txt"
              read_params "$OUT/depart_before$sfx.txt"
              t0=$(date +%s%N)
              rs 70 "$n" "timeout -k 5 60 umount $MNT; echo UMOUNT_RC=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)" > "$OUT/depart$sfx.txt"
              echo "ms=$(( ($(date +%s%N) - t0) / 1000000 )) at=$(date -u +%FT%TZ)" >> "$OUT/depart$sfx.txt"
              [ "$DEPART_CYCLES" = 1 ] && break
              sleep "$ALONE_S"
              read_params "$OUT/depart_after$sfx.txt"
              dev=$(awk '{print $1}' "$OUT/depart_mountline.txt" | head -1)
              rs 70 "$n" "timeout -k 5 60 mount -t mxfs '$dev' $MNT; echo MOUNT_RC=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)" > "$OUT/remount$sfx.txt"
              grep -q '^MOUNT_RC=0 mounted=1' "$OUT/remount$sfx.txt" || break
          done
          if [ "$DEPART_CYCLES" != 1 ]; then
              cat "$OUT"/work_${n}_c*.txt > "$OUT/work_$n.txt"
              # the worst cycle's sync: the first that failed, else the slowest
              { grep -hv '^SYNC rc=0 ' "$OUT"/sync_${n}_c*.txt; sort -t= -k3 -n "$OUT"/sync_${n}_c*.txt | tail -1; } | head -1 > "$OUT/sync_$n.txt"
          fi ) &
        slot=$(( slot + 1 ))
        continue
    fi
    # the remote timeout bounds the workload itself: the local one only ends the ssh client, and a remote
    # process left running holds the mount (lapq_agt14: a verify past its bound made the next unmount rc=32).
    # The worker stops starting operations at SECS; one in flight may run to the 30 s stall threshold, hence
    # SECS + 30 on the node (-k 5: a task in uninterruptible sleep ignores TERM), and 20 s more here for the ssh
    # connect.  LOCALRC records the local timeout's verdict: a node stuck past both leaves no RC= line
    # (lapq_agt15 lap 7: test27's work file empty).
    # 3 s before the node's own bound a watcher writes every thread of a worker still running, its wchan and its
    # kernel stack (STACK lines; /proc/PID/stack only, never cmdline or maps): lapq_agt21's storm laps killed every
    # worker at its bound and kept nothing of where it was.  The watcher's sleep holds no descriptor of the ssh
    # channel (a sleep left behind by the kill must not hold the session open); the kill ends it when the worker
    # finishes first.
    ( { timeout $(( SECS + 50 )) $SSH "$n" "timeout -k 5 $(( SECS + 30 )) $wcmd & p=\$!; ( sleep $(( SECS + 27 )) > /dev/null 2>&1 < /dev/null; kill -0 \$p 2>/dev/null && for c in \$(cat /proc/\$p/task/*/children 2>/dev/null); do for t in /proc/\$c/task/*; do echo STACK pid=\$c tid=\${t##*/} wchan=\$(cat \$t/wchan 2>/dev/null); sed 's/^/STACK  /' \$t/stack 2>/dev/null; done; done ) & w=\$!; wait \$p; r=\$?; kill \$w 2>/dev/null; echo RC=\$r" < /dev/null; echo "LOCALRC=$?"; } 2>&1 | filt > "$OUT/work_$n.txt" ) &
    slot=$(( slot + 1 ))
done
wait
# the survivor's counters after its work alone (DEPART_AT): read before the verify, whose reads are not the lap's
[ "$DEPART_AT" = 0 ] || [ "$DEPART_CYCLES" != 1 ] || read_params "$OUT/depart_after.txt"
# every node's sync at once, each with its rc and wall: a sync over 30 s is a stall like any other operation (the
# departed node synced before it left).  syncfs of the MXFS mount only (sync -f): a plain sync also waits on the
# guest's own root filesystem, and under a host storm that is what stalled (lapq_agt21 s1: test27's sync in
# ext4_sync_fs -> jbd2_log_wait_commit at 30 s, the root ext4's jbd2 blocked 30-60 s on every node).
for n in "${NODES[@]}"; do
    verifies "$n" || continue
    ( t0=$(date +%s%N); timeout 30 $SSH "$n" "sync -f $MNT" < /dev/null > /dev/null 2>&1; rc=$?
      echo "SYNC rc=$rc ms=$(( ($(date +%s%N) - t0) / 1000000 ))" > "$OUT/sync_$n.txt" ) &
done
wait
for n in "${NODES[@]}"; do
    verifies "$n" || continue
    if [ "$MODE" = shared ]; then
        # shared files hold both nodes' records: each node's pass read its own back
        echo "AGFLCHURN VERIFY files=0 records=0 bad=0 errors=0 (shared mode: checked per pass)" > "$OUT/verify_$n.txt"
        continue
    fi
    ( { timeout 60 $SSH "$n" "timeout -k 5 50 $PY verify $D --span-kib $SPAN_KIB; echo RC=\$?" < /dev/null; echo "LOCALRC=$?"; } 2>&1 | filt > "$OUT/verify_$n.txt" ) &
done
wait
# each node's followed kernel log from the mark (all nodes at once), then the followers stopped.  An end mark is
# written first and must reach the follower's file: the start mark and WINDOW_END prove only where the window
# begins and that its read finished, so a follower that died mid-lap would leave a truncated window that still
# passed.  The end mark in the window proves the follower ran to the end of verify.
for n in "${NODES[@]}"; do
    ( rs 20 "$n" "echo $MARK-END > /dev/kmsg; i=0; while [ \$i -lt 10 ]; do grep -qaF -- '$MARK-END' $KF && break; sleep 1; i=\$((i + 1)); done"
      window_into "$OUT/kmsg_$n.txt" "$n" 30 "$MARK" "$KF" ) > "$OUT/window_$n.log" 2>&1 &
done
wait
for n in "${NODES[@]}"; do
    ( rs 20 "$n" "kill \$(cat $KF.pid) 2>/dev/null; rm -f $KF $KF.pid" > /dev/null ) &
done
wait
# the departed node mounts the volume again on the device its own mount line showed, as tests/pool_volume_check.sh
# remounts (no options), so the step after the lap finds every node mounted; a remount that fails fails the lap
if [ "$DEPART_AT" != 0 ] && [ "$DEPART_CYCLES" = 1 ]; then
    ml=$(head -1 "$OUT/depart_mountline.txt" 2>/dev/null)
    dev=$(printf '%s' "$ml" | awk '{print $1}')
    if [ -n "$dev" ]; then
        rs 70 "$B" "timeout -k 5 60 mount -t mxfs '$dev' $MNT; echo MOUNT_RC=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)" > "$OUT/remount.txt"
    else
        echo "MOUNT_RC=none mounted=0 (no mount line kept before the departure)" > "$OUT/remount.txt"
    fi
fi
fi   # REGRADE skips everything above that touches a node

# a field of the AGFLCHURN tally line only: a PROBLEM line carries bad= too (lapq_agt14 lap 11 read a PROBLEM
# line's bad=172 per node instead of the tally's bad=687)
# (DEPART_CYCLES: the departed node's file holds one tally per cycle, so a field is the sum over the tally lines; a
# file with one tally reads as before)
f() { awk -v k="$2" '/^AGFLCHURN /{for (i = 1; i <= NF; i++) if (index($i, k "=") == 1) {s += substr($i, length(k) + 2); seen = 1}} END {if (seen) print s}' "$1"; }
tf=0; tb=0; te=0; ts=0; vb=-1; ve=-1; vf=-1; vr=-1; vdis=0; tmo=""; sfail=""; infra=""
exp_files=0; work_all=1
# one step's outcome from its file: a step killed by its own bound overran it, a test failure, not a rig fault -- on
# the node RC=124 (TERM) or RC=137 (the -k KILL), here LOCALRC=124 (the node never answered within the local bound).
# A step that answered with any other non-zero RC, or RC=0 and no tally, failed (a traceback on EIO is a filesystem
# fault, not a rig one).  Only a node that never answered at all (no RC= line, ssh itself failed) is a rig fault.
# Prints timeout|fail:<why>|infra:<why>|ok.
step_state() {  # <file> <has-tally 0|1>
    local rc lrc
    # a file of several cycles (DEPART_CYCLES) answers with its first non-zero status, else its last
    rc=$(sed -n 's/^RC=\([0-9]*\)$/\1/p' "$1" | grep -vx 0 | head -1); [ -n "$rc" ] || rc=$(sed -n 's/^RC=\([0-9]*\)$/\1/p' "$1" | tail -1)
    lrc=$(sed -n 's/^LOCALRC=\([0-9]*\)$/\1/p' "$1" | grep -vx 0 | head -1); [ -n "$lrc" ] || lrc=$(sed -n 's/^LOCALRC=\([0-9]*\)$/\1/p' "$1" | tail -1)
    if [ "$rc" = 124 ] || [ "$rc" = 137 ] || [ "$lrc" = 124 ]; then echo timeout
    elif [ -n "$rc" ] && [ "$rc" != 0 ]; then echo "fail:rc$rc"
    elif [ -n "$rc" ] && [ "$2" = 0 ]; then echo "fail:notally"
    elif [ -z "$rc" ]; then echo "infra:local${lrc:-none}"
    else echo ok; fi
}
if [ -z "${RESET_ASSUMED:-}" ]; then
    case $(step_state "$OUT/reset.txt" 1) in
        timeout) tmo="$A:reset" ;;
        fail:*|infra:*) sfail="$A:reset" ;;
    esac
fi
for n in "${NODES[@]}"; do
    w=$(grep -a '^AGFLCHURN WORK\|^AGFLCHURN SHARED' "$OUT/work_$n.txt"); v=$(grep -a '^AGFLCHURN VERIFY' "$OUT/verify_$n.txt" 2>/dev/null)
    echo "  $n $w"
    echo "  $n $v"
    grep -a '^PROBLEM' "$OUT/work_$n.txt" "$OUT/verify_$n.txt" | head -6 | sed 's/^/    /'
    for k in work verify; do
        if [ "$MODE" = shared ] && [ $k = verify ]; then continue; fi
        if [ $k = verify ] && ! verifies "$n"; then continue; fi
        if [ $k = work ]; then ht=$([ -n "$w" ] && echo 1 || echo 0); else ht=$([ -n "$v" ] && echo 1 || echo 0); fi
        st=$(step_state "$OUT/${k}_$n.txt" "$ht")
        case $st in
            timeout) tmo="$tmo${tmo:+,}$n:$k" ;;
            fail:*) sfail="$sfail${sfail:+,}$n:$k:${st#fail:}" ;;
            infra:*) infra="$infra${infra:+,}$n:$k:${st#infra:}" ;;
        esac
    done
    # a sync that did not finish within 30 s (or failed) fails the lap like any other stalled operation
    echo "  $n $(cat "$OUT/sync_$n.txt" 2>/dev/null)"
    if [ -n "${RESET_ASSUMED:-}" ] && [ ! -f "$OUT/sync_$n.txt" ]; then :   # older lap: no sync record kept
    else grep -q '^SYNC rc=0 ' "$OUT/sync_$n.txt" 2>/dev/null || tmo="$tmo${tmo:+,}$n:sync"; fi
    if [ -n "$w" ]; then
        tf=$(( tf + $(f "$OUT/work_$n.txt" files) + 0 )); tb=$(( tb + $(f "$OUT/work_$n.txt" bad) ))
        te=$(( te + $(f "$OUT/work_$n.txt" errors) )); ts=$(( ts + $(f "$OUT/work_$n.txt" stalls) ))
        [ "$MODE" = shared ] || exp_files=$(( exp_files + $(f "$OUT/work_$n.txt" files) - $(f "$OUT/work_$n.txt" unlinked) ))
    else
        work_all=0
    fi
    [ -n "$v" ] || continue
    # every node verifies the same directory after all have stopped and synced: count it once, and nodes that
    # read it differently (files, records, bad or errors) are a fault of their own
    nf=$(f "$OUT/verify_$n.txt" files); nr=$(f "$OUT/verify_$n.txt" records)
    nb=$(f "$OUT/verify_$n.txt" bad); ne=$(f "$OUT/verify_$n.txt" errors)
    # each node's verify reads on that node: its operations over 30 s are stalls like the workers'
    vs=$(f "$OUT/verify_$n.txt" stalls); ts=$(( ts + ${vs:-0} ))
    if [ "$vb" -lt 0 ]; then vb=$nb; ve=$ne; vf=$nf; vr=$nr
    elif [ "$nb" != "$vb" ] || [ "$ne" != "$ve" ] || [ "$nf" != "$vf" ] || [ "$nr" != "$vr" ]; then
        vdis=1; [ "$nb" -gt "$vb" ] && vb=$nb; [ "$ne" -gt "$ve" ] && ve=$ne
    fi
done
[ "$vb" -lt 0 ] && vb=0; [ "$ve" -lt 0 ] && ve=0
# whole files lost: every file a worker wrote, read back and did not unlink must be in the directory verify read
vmiss=0
if [ "$MODE" != shared ] && [ "$work_all" = 1 ] && [ "$vf" -ge 0 ] && [ "$vf" != "$exp_files" ]; then vmiss=1; fi
echo "  verify files=$vf expected=$exp_files (work files - unlinked, all nodes)"
# the kernel log of the whole lap, per node, from the followed window: a fault or ledger-anomaly line fails the lap,
# and a window that is missing or lacks its mark fails it too (the lap's kernel side could not be checked).  An
# older lap (REGRADE) without kmsg_<node>.txt says so and is graded without it.
kfault=""; kmiss=""
for n in "${NODES[@]}"; do
    kf="$OUT/kmsg_$n.txt"
    if [ ! -s "$kf" ]; then
        if [ -n "$REGRADE" ]; then echo "  $n kernel log: none kept (older lap)"; continue; fi
        kmiss="$kmiss${kmiss:+,}$n"; echo "  $n kernel log: NO WINDOW ($(grep -a 'ABORT' "$OUT/window_$n.log" 2>/dev/null | head -1 | cut -c1-160))"; continue
    fi
    if [ -z "$REGRADE" ] && ! grep -qaF -- "$MARK" "$kf"; then
        kmiss="$kmiss${kmiss:+,}$n"; echo "  $n kernel log: window lacks its mark"; continue
    fi
    if [ -z "$REGRADE" ] && ! grep -qaF -- "$MARK-END" "$kf"; then
        kmiss="$kmiss${kmiss:+,}$n"; echo "  $n kernel log: window lacks its end mark (the follower stopped before the lap ended)"; continue
    fi
    # kmsg_agfl_<node>.txt is derived from the kept window; a REGRADE only counts, so an earlier lap's evidence
    # directory is never rewritten by a regrade
    [ -n "$REGRADE" ] || grep -a 'P-AGFL-' "$kf" > "$OUT/kmsg_agfl_$n.txt"
    nagfl=$(grep -ac 'P-AGFL-' "$kf")
    # case-sensitive on purpose: 'oops' case-insensitively matches probe text such as 'loops=2' (lapq_agt1).  The
    # XFS corruption, CRC, I/O-error and forced-shutdown reports, and list/memory-checker reports, count as faults too.
    hit=$(grep -a 'BUG:\|Oops\|WARNING:\|hung_task\|blocked for more than\|Shutting down filesystem\|Corruption\|Metadata corruption detected\|Metadata CRC error\|I/O error\|Internal error\|xfs_do_force_shutdown\|Filesystem has been shut down\|general protection fault\|list_add corruption\|list_del corruption\|KASAN\|KFENCE\|UBSAN\|MX-DOUBLEGRANT\|P-TAUTH-RELEASE-STUCK\|P-TAUTH-LOCAL-RELEASE-FAIL\|P-TAUTH-FAILSTOP' "$kf" | head -3)
    echo "  $n kernel log: lines=$(grep -ac . "$kf") P-AGFL=$nagfl faults=$(printf '%s' "$hit" | grep -c .)"
    [ -z "$hit" ] || { kfault="$kfault${kfault:+,}$n"; printf '%s\n' "$hit" | sed 's/^/    /' | cut -c1-320; }
done
[ -z "$kmiss" ] || sfail="$sfail${sfail:+,}${kmiss//,/:kmsg,}:kmsg"
# DEPART_AT: the departure (a clean unmount, under 30 s), the remount, and what the survivor's window counters did
# while it was alone (after - before, per counter; NA where a counter could not be read)
dsum=""
if [ "$DEPART_AT" != 0 ]; then
    # one departure: the plain names; DEPART_CYCLES: one _c<k> set per cycle, every one of which must be present
    if [ "$DEPART_CYCLES" = 1 ]; then sfxs=""; else sfxs=$(seq -f '_c%g' 1 "$DEPART_CYCLES"); fi
    declare -A dacc=()
    for sfx in ${sfxs:-NONE}; do
        [ "$sfx" = NONE ] && sfx=""
        dl=$(grep -a '^UMOUNT_RC=' "$OUT/depart$sfx.txt" 2>/dev/null | head -1)
        dms=$(sed -n 's/^ms=\([0-9]*\).*/\1/p' "$OUT/depart$sfx.txt" 2>/dev/null | head -1)
        echo "  DEPART$sfx $B ${dl:-<no unmount answer>} ms=${dms:-?} ($(sed -n 's/^ms=[0-9]* //p' "$OUT/depart$sfx.txt" 2>/dev/null))"
        if ! printf '%s' "$dl" | grep -q '^UMOUNT_RC=0 mounted=0'; then sfail="$sfail${sfail:+,}$B:depart$sfx"
        elif [ "${dms:-99999}" -ge 30000 ]; then tmo="$tmo${tmo:+,}$B:depart$sfx"; fi
        rl=$(grep -a '^MOUNT_RC=' "$OUT/remount$sfx.txt" 2>/dev/null | head -1)
        echo "  REMOUNT$sfx $B ${rl:-<no answer>}"
        printf '%s' "$rl" | grep -q '^MOUNT_RC=0 mounted=1' || sfail="$sfail${sfail:+,}$B:remount$sfx"
        for p in $DEPART_PARAMS; do
            bv=$(sed -n "s/^$p=//p" "$OUT/depart_before$sfx.txt" 2>/dev/null | head -1)
            av=$(sed -n "s/^$p=//p" "$OUT/depart_after$sfx.txt" 2>/dev/null | head -1)
            if [[ "$bv" =~ ^[0-9]+$ ]] && [[ "$av" =~ ^[0-9]+$ ]] && [ "${dacc[$p]:-0}" != NA ]; then
                dacc[$p]=$(( ${dacc[$p]:-0} + av - bv ))
            else
                dacc[$p]=NA
            fi
        done
    done
    for p in $DEPART_PARAMS; do dsum="$dsum $p=${dacc[$p]}"; done
    echo "  SURVIVOR $A alone over $DEPART_CYCLES departure(s) (after - before, summed):$dsum"
fi
# FAIL outranks INFRA: a node that never answered does not hide another node's fault
verdict=PASS
if [ $(( tb + te + ts + vb + ve + vdis + vmiss )) -ne 0 ] || [ -n "$tmo" ] || [ -n "$sfail" ] || [ -n "$kfault" ]; then verdict=FAIL
elif [ -n "$infra" ]; then verdict=INFRA; fi
echo "RESULT: $verdict label=$LABEL files=$tf bad=$tb errors=$te stalls=$ts verify_bad=$vb verify_errors=$ve verify_disagree=$vdis verify_missing=$vmiss kernel_fault=${kfault:-none} timed_out=${tmo:-none} step_failed=${sfail:-none} no_answer=${infra:-none}${dsum:+ depart_at=$DEPART_AT cycles=$DEPART_CYCLES alone:$(printf '%s' "$dsum" | sed 's/ /,/g;s/^,//')} evidence=$OUT"
case $verdict in PASS) exit 0 ;; INFRA) exit 2 ;; *) exit 1 ;; esac
