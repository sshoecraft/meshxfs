#!/bin/bash
# tests/inline_drain_soak_lap.sh <configuration>
#
# The soak shape for D-INLINE-DRAIN-ABBA-UNDER-HELD-LOCKS: a fresh prep at <configuration> on the pool's two nodes
# with the arm's MXFS_EXTRA_MODARGS (inline_drain_held_punt, dbg_inline_drain_pause_ms, ilock_owner_writer_only ...),
# both kernel logs followed from a mark, then the board's soak row (./run.sh <configuration> --pool soak, its own
# budget from tests/suite/manifest), then both nodes' inline-drain counters and the logs.
#
# What it measures.  mxfs_trans_drain_inode_unlocks drains a deferred inode release inline at xfs_trans_free; the
# record says the task may still hold a rolled transaction (log reservation, migrated AG grants, rejoined inodes'
# ILOCKs, held buffers) or, at a final free, the ILOCKs of inodes it joined with lock_flags 0, while the drain blocks
# on the inode's cluster buffer, ILOCK, writeback, the log and the AIL.  Every arrival is counted by context
# (inline_drain_final_n / _rolled_n / _prewait_n) and by whether anything was held (inline_drain_held_n);
# dbg_inline_drain_pause_ms > 0 (TEST ONLY) makes each held arrival sleep that long holding all of it before the drain
# starts, so a task that needs one of those locks queues on it first and an ABBA becomes a hang, not a race.
#
# Prints IDL_ lines and one verdict:
#   RESULT: PASS     the soak row printed PASS, no fault line (BUG, Oops, hung/blocked task, shutdown, corruption) in
#                    either kernel log, and the lap was EXPOSED: inline_drain_held_n > 0 summed over both nodes (and,
#                    with a pause armed, dbg_inline_drain_paused_n > 0).
#   RESULT: FAIL     the soak row failed or timed out, or a fault line.
#   RESULT: INVALID  not exposed, or a setup step failed.
#
# Bound for a lap queue line (derived): prep 300 s + followers/counters 60 s + the soak row 300 s (its 40 s budget plus
# run.sh's own row setup and teardown, as lapq_bli4 bounds it) + logs 60 s = 720 s.
set -u
CONFIG=${1:-}
[ -n "$CONFIG" ] || { echo "RESULT: INVALID usage: $0 <configuration>"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: INVALID no pool nodes: run it from a lap queue with '#@pool 2' (tests/lap_queue.sh)"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
IFS=, read -r A B extra <<<"$MXFS_POOL_NODES"
[ -n "$A" ] && [ -n "$B" ] && [ -z "${extra:-}" ] || { echo "RESULT: INVALID the pool handed [$MXFS_POOL_NODES], not two nodes"; exit 2; }
AA=$(tools/mxfs_lab.sh addr "$A") && BA=$(tools/mxfs_lab.sh addr "$B") || { echo "RESULT: INVALID no address for $A or $B"; exit 2; }
SSH=tools/mxfs_sshpass.sh
P=/sys/module/mxfs/parameters
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/inline_drain/${stamp}_${CONFIG//\//-}_${A}-${B}"
mkdir -p "$EV" || { echo "RESULT: INVALID cannot make $EV"; exit 2; }
MARK="IDL-$stamp-$$"
KL=/root/idl_$stamp.kmsg
echo "IDL_LAP_START config=$CONFIG A=$A B=$B modargs='${MXFS_EXTRA_MODARGS:-}' evidence=$EV $(date -u +%FT%TZ)"

rcmd() {  # <addr> <seconds> <outfile> <command>
    timeout "$2" "$SSH" "$1" "$4" < /dev/null > "$3" 2>&1
}

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1
prep_rc=$?
tail -2 "$EV/prep.log"
[ "$prep_rc" = 0 ] || { echo "RESULT: INVALID prep failed (rc=$prep_rc)"; exit 3; }

CTRS="inline_drain_held_punt dbg_inline_drain_pause_ms dbg_inline_drain_pause_max ilock_owner_writer_only inline_drain_final_n inline_drain_rolled_n inline_drain_prewait_n inline_drain_held_n inline_drain_held_punt_n dbg_inline_drain_paused_n"
for n in A B; do
    if [ $n = A ]; then addr=$AA; else addr=$BA; fi
    rcmd "$addr" 20 "$EV/follow_$n.txt" "rm -f $KL $KL.pid; nohup setsid sh -c 'echo \$\$ > $KL.pid; exec cat /dev/kmsg > $KL' > /dev/null 2>&1 < /dev/null & sleep 1; echo IDL_FOLLOW pid=\$(cat $KL.pid 2>/dev/null)"
    grep -aq '^IDL_FOLLOW pid=[0-9]' "$EV/follow_$n.txt" || { echo "RESULT: INVALID no kernel-log follower on $n"; exit 4; }
    rcmd "$addr" 20 "$EV/pre_$n.txt" "echo '$MARK' > /dev/kmsg; echo IDL_SRC srcversion=\$(cat /sys/module/mxfs/srcversion); for k in $CTRS; do echo IDL_PRE \$k=\$(cat $P/\$k 2>/dev/null || echo absent); done"
    grep -aq 'IDL_PRE inline_drain_held_n=absent' "$EV/pre_$n.txt" && { echo "RESULT: INVALID $n's module has no inline_drain_held_n (wrong build)"; exit 4; }
    grep -a '^IDL_' "$EV/pre_$n.txt" | tr '\n' ' ' | sed "s/^/IDL_PRE_$n /"; echo
done

./run.sh "$CONFIG" --pool soak < /dev/null > "$EV/soak.log" 2>&1
soak_rc=$?
row=$(grep -a -E '^\s*(\[?PASS|\[?FAIL|PASS|FAIL).*soak|soak.*(PASS|FAIL)' "$EV/soak.log" | tail -1)
echo "IDL_SOAK rc=$soak_rc row=[${row:-none}]"

held=0; paused=0; fault=0; dstate=0
for n in A B; do
    if [ $n = A ]; then addr=$AA; else addr=$BA; fi
    # tasks left in uninterruptible sleep inside the filesystem after the row: a wedge the row's own kill could not
    # end.  Read from /proc/<pid>/stat and /proc/<pid>/stack only (safe on a wedged task; cmdline is not).
    rcmd "$addr" 30 "$EV/dstate_$n.txt" "for s in /proc/[0-9]*/stat; do d=\${s%/stat}; read -r st < \$s 2>/dev/null || continue; case \"\$st\" in *') D '*) grep -q 'mxfs\\|xfs_' \$d/stack 2>/dev/null && { echo IDL_DTASK pid=\${d#/proc/} comm=\$(cat \$d/comm 2>/dev/null); head -12 \$d/stack 2>/dev/null; } ;; esac; done; echo IDL_DSTATE_DONE"
    grep -aq IDL_DSTATE_DONE "$EV/dstate_$n.txt" || { echo "RESULT: INVALID the D-state census on $n did not complete"; exit 4; }
    dn=$(grep -a -c '^IDL_DTASK' "$EV/dstate_$n.txt"); dstate=$((dstate + dn))
    [ "$dn" -gt 0 ] && grep -a '^IDL_DTASK' "$EV/dstate_$n.txt" | sed "s/^/IDL_DTASK_$n /"
    rcmd "$addr" 20 "$EV/post_$n.txt" "for k in $CTRS; do echo IDL_POST \$k=\$(cat $P/\$k 2>/dev/null || echo absent); done"
    rcmd "$addr" 60 "$EV/kmsg_$n.txt" "awk -v m='$MARK' 'f || index(\$0, m) { f = 1; print }' $KL; kill \$(cat $KL.pid) 2>/dev/null; rm -f $KL $KL.pid"
    h=$(grep -a '^IDL_POST inline_drain_held_n=' "$EV/post_$n.txt" | cut -d= -f2); h0=$(grep -a '^IDL_PRE inline_drain_held_n=' "$EV/pre_$n.txt" | cut -d= -f2)
    p=$(grep -a '^IDL_POST dbg_inline_drain_paused_n=' "$EV/post_$n.txt" | cut -d= -f2); p0=$(grep -a '^IDL_PRE dbg_inline_drain_paused_n=' "$EV/pre_$n.txt" | cut -d= -f2)
    case "$h$h0$p$p0" in *[!0-9]*|'') echo "RESULT: INVALID $n's counters unreadable"; exit 4 ;; esac
    held=$(( held + h - h0 )); paused=$(( paused + p - p0 ))
    k="$EV/kmsg_$n.txt"
    c() { grep -a -c -E "$1" "$k"; }
    f=$(c 'BUG:|Oops|blocked for more than|hung_task|Shutting down filesystem|Corruption|possible circular|possible recursive locking')
    fault=$((fault + f))
    echo "IDL_KMSG $n: inline_lines=$(c 'P-INLINE-DRAIN ') final=$(c 'P-INLINE-DRAIN .* ctx=final') rolled=$(c 'P-INLINE-DRAIN .* ctx=rolled') prewait=$(c 'P-INLINE-DRAIN .* ctx=prewait') held_ilocks=$(c 'P-INLINE-DRAIN .* held_ilocks=[1-9]') held_bufs=$(c 'P-INLINE-DRAIN .* held_bufs=[1-9]') punt=$(c 'P-INLINE-DRAIN .*verdict=punt') p113=$(c 'P113-DRAIN-WEDGE') fault=$f | $(grep -a '^IDL_POST' "$EV/post_$n.txt" | tr '\n' ' ')"
done
pms=$(grep -a '^IDL_PRE dbg_inline_drain_pause_ms=' "$EV/pre_A.txt" | cut -d= -f2)
summary="held=$held paused=$paused pause_ms=${pms:-?} soak_rc=$soak_rc fault_lines=$fault dstate_tasks=$dstate evidence=$EV"
# With a pause armed the row's own 40 s budget also carries the test-only pauses (up to dbg_inline_drain_pause_max of
# them), so there the row's verdict is recorded, not graded: the lap fails on a fault line or a task still in D sleep
# inside the filesystem after the row.  Without a pause the row's verdict is graded as the board grades it.
if [ "$fault" -gt 0 ] || [ "$dstate" -gt 0 ]; then echo "RESULT: FAIL $summary"; exit 1; fi
if [ "${pms:-0}" = 0 ] && [ "$soak_rc" != 0 ]; then echo "RESULT: FAIL $summary"; exit 1; fi
if [ "$held" -le 0 ] || { [ "${pms:-0}" != 0 ] && [ "$paused" -le 0 ]; }; then echo "RESULT: INVALID not exposed: $summary"; exit 5; fi
echo "RESULT: PASS $summary"
exit 0
