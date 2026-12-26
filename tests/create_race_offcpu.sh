#!/bin/bash
# create_race_offcpu.sh -- where a create of tests/create_race_last_free_inode_2node.sh's
# racer loop spends its time on node A, as time inside the create path's parts
# and as off-CPU time by kernel stack.
#
# For D-CONCURRENT-LOCAL-CREATES-IN-ONE-AG-LOSE-VALIDATED-PICKS-AND-CRAWL.
# lapq_dlc1 measured the racer loop (32 bash loops on A, 250 empty files each in
# its own directory) at 6.0 s with dialloc_local_claim=1 against native XFS's
# 0.45 s on the same LUN: 13x, with no lost pick left.  A wall says nothing about
# what a create waited on.  This runs bpftrace on A for one lap of that harness
# (whatever arm the caller names) and sums, for every bash task inside
# xfs_create:
#   @create_us/@creates          the create's own wall, and its histogram
#   @part_us[<fn>], @part_n[<fn>] the wall inside each named part of the create
#                                path (nested parts overlap their callers: a
#                                part's time is part of xfs_create's, and the
#                                inode allocation's parts are part of
#                                xfs_dialloc's), one probe pair per function
#   @off_us[<kstack>]            time switched out, keyed by the kernel stack it
#                                left the CPU on (run-queue time after the
#                                wake-up included); @off_total_us their sum
#   @oncpu_total_us              time on a CPU inside the create (the
#                                complement: create wall minus off-CPU)
# The parts: xfs_dialloc (the whole inode allocation), mxfs_dialloc_two_phase
# (phase 1, the platter read, phase 2), xfs_dialloc_ag (each phase's walk),
# mxfs_dbg_disk_di_read_coherent (the candidate's platter read),
# mxfs_v5_dlm_inode_reserve_try (the number's no-queue EX reserve),
# xfs_ialloc_read_agi (the AGI, its buffer lock included), xfs_ialloc_ag_alloc
# (a chunk carve), xfs_trans_alloc_icreate (the log reservation),
# xfs_dir_createname, __xfs_trans_commit, mxfs_dlm_ilock_begin (an inode's
# cluster lock); and xfs_lookup for every bash task, OUTSIDE xfs_create (the
# open's lookup of the new name comes before the create).  A measurement, not a
# verdict: it grades nothing.
#
# MXFS's forked functions keep XFS's names, so with xfs.ko loaded beside it (a
# native-XFS run on A loads it) the kretprobes cannot attach; an unused xfs.ko
# is unloaded first and one in use stops the run (tests/tcp_rsync_offcpu.sh,
# 2026-10-19).
#
# Usage: tests/create_race_offcpu.sh <label> <racers> <files> <arm>
#   The race harness's own environment (RACE_KNOB, RACE_KNOB_DEFAULT,
#   MXFS_NODE_LIST) is passed through unchanged; A is MXFS_NODE_LIST's first
#   node (test1).  The group must be prepared (2/net/mesh/direct) and mounted.
# Output: /mxfs/evidence/create_race_offcpu/<stamp>-<label>/: offcpu.txt (the
#   maps as bpftrace printed them at exit, the stack map cut to its 40 largest),
#   race.txt (the harness's output), attach.txt, xfs_module.txt.
#
# derived bound: the xfs.ko check 15 s + bpftrace attach wait 30 s + the race
# lap's own bound 450 s (lapq_dlc1's, for 32 x 250) + stop and read-back 30 s
# = 525 s.
set -u
LABEL=${1:?label}; RACERS=${2:?racers}; FILES=${3:?files}; ARM=${4:?arm}
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd); cd "$REPO" || exit 2
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-test1,test2}
A=${MXFS_NODE_LIST%%,*}
SSH=tools/mxfs_sshpass.sh
EVID=/mxfs/evidence/create_race_offcpu/$(date -u +%Y%m%dT%H%M%SZ)-$LABEL
mkdir -p "$EVID"
RACE_BOUND=450
read -r -d '' BT <<'EOF'
kprobe:xfs_create /comm == "bash"/ { @c[tid] = 1; @creates = count(); @cr0[tid] = nsecs; @on0[tid] = nsecs; }
kretprobe:xfs_create /@c[tid]/ {
	$d = (nsecs - @cr0[tid]) / 1000;
	@create_us = sum($d);
	@create_hist = hist($d);
	if (@on0[tid]) { @oncpu_total_us = sum((nsecs - @on0[tid]) / 1000); }
	delete(@c[tid]); delete(@cr0[tid]); delete(@on0[tid]);
}
kprobe:xfs_dialloc /@c[tid]/ { @p_da[tid] = nsecs; }
kretprobe:xfs_dialloc /@p_da[tid]/ { $d = (nsecs - @p_da[tid]) / 1000; @part_us["xfs_dialloc"] = sum($d); @part_n["xfs_dialloc"] = count(); delete(@p_da[tid]); }
kprobe:mxfs_dialloc_two_phase /@c[tid]/ { @p_tp[tid] = nsecs; }
kretprobe:mxfs_dialloc_two_phase /@p_tp[tid]/ { $d = (nsecs - @p_tp[tid]) / 1000; @part_us["mxfs_dialloc_two_phase"] = sum($d); @part_n["mxfs_dialloc_two_phase"] = count(); delete(@p_tp[tid]); }
kprobe:xfs_dialloc_ag /@c[tid]/ { @p_ag[tid] = nsecs; }
kretprobe:xfs_dialloc_ag /@p_ag[tid]/ { $d = (nsecs - @p_ag[tid]) / 1000; @part_us["xfs_dialloc_ag"] = sum($d); @part_n["xfs_dialloc_ag"] = count(); delete(@p_ag[tid]); }
kprobe:mxfs_dbg_disk_di_read_coherent /@c[tid]/ { @p_rd[tid] = nsecs; }
kretprobe:mxfs_dbg_disk_di_read_coherent /@p_rd[tid]/ { $d = (nsecs - @p_rd[tid]) / 1000; @part_us["mxfs_dbg_disk_di_read_coherent"] = sum($d); @part_n["mxfs_dbg_disk_di_read_coherent"] = count(); @read_hist = hist($d); delete(@p_rd[tid]); }
kprobe:mxfs_v5_dlm_inode_reserve_try /@c[tid]/ { @p_rv[tid] = nsecs; }
kretprobe:mxfs_v5_dlm_inode_reserve_try /@p_rv[tid]/ { $d = (nsecs - @p_rv[tid]) / 1000; @part_us["mxfs_v5_dlm_inode_reserve_try"] = sum($d); @part_n["mxfs_v5_dlm_inode_reserve_try"] = count(); @resv_hist = hist($d); delete(@p_rv[tid]); }
kprobe:xfs_ialloc_read_agi /@c[tid]/ { @p_agi[tid] = nsecs; }
kretprobe:xfs_ialloc_read_agi /@p_agi[tid]/ { $d = (nsecs - @p_agi[tid]) / 1000; @part_us["xfs_ialloc_read_agi"] = sum($d); @part_n["xfs_ialloc_read_agi"] = count(); @agi_hist = hist($d); delete(@p_agi[tid]); }
kprobe:xfs_ialloc_ag_alloc /@c[tid]/ { @p_aa[tid] = nsecs; }
kretprobe:xfs_ialloc_ag_alloc /@p_aa[tid]/ { $d = (nsecs - @p_aa[tid]) / 1000; @part_us["xfs_ialloc_ag_alloc"] = sum($d); @part_n["xfs_ialloc_ag_alloc"] = count(); delete(@p_aa[tid]); }
kprobe:xfs_trans_alloc_icreate /@c[tid]/ { @p_ta[tid] = nsecs; }
kretprobe:xfs_trans_alloc_icreate /@p_ta[tid]/ { $d = (nsecs - @p_ta[tid]) / 1000; @part_us["xfs_trans_alloc_icreate"] = sum($d); @part_n["xfs_trans_alloc_icreate"] = count(); delete(@p_ta[tid]); }
kprobe:xfs_dir_createname /@c[tid]/ { @p_dc[tid] = nsecs; }
kretprobe:xfs_dir_createname /@p_dc[tid]/ { $d = (nsecs - @p_dc[tid]) / 1000; @part_us["xfs_dir_createname"] = sum($d); @part_n["xfs_dir_createname"] = count(); delete(@p_dc[tid]); }
kprobe:__xfs_trans_commit /@c[tid]/ { @p_cm[tid] = nsecs; }
kretprobe:__xfs_trans_commit /@p_cm[tid]/ { $d = (nsecs - @p_cm[tid]) / 1000; @part_us["__xfs_trans_commit"] = sum($d); @part_n["__xfs_trans_commit"] = count(); delete(@p_cm[tid]); }
kprobe:mxfs_dlm_ilock_begin /@c[tid]/ { @p_il[tid] = nsecs; }
kretprobe:mxfs_dlm_ilock_begin /@p_il[tid]/ { $d = (nsecs - @p_il[tid]) / 1000; @part_us["mxfs_dlm_ilock_begin"] = sum($d); @part_n["mxfs_dlm_ilock_begin"] = count(); delete(@p_il[tid]); }
kprobe:xfs_lookup /comm == "bash"/ { @p_lk[tid] = nsecs; }
kretprobe:xfs_lookup /@p_lk[tid]/ { $d = (nsecs - @p_lk[tid]) / 1000; @part_us["xfs_lookup"] = sum($d); @part_n["xfs_lookup"] = count(); delete(@p_lk[tid]); }
tracepoint:sched:sched_switch /@c[args->prev_pid]/ {
	@t0[args->prev_pid] = nsecs;
	@s[args->prev_pid] = kstack(40);
	if (@on0[args->prev_pid]) { @oncpu_total_us = sum((nsecs - @on0[args->prev_pid]) / 1000); delete(@on0[args->prev_pid]); }
}
tracepoint:sched:sched_switch /@t0[args->next_pid]/ {
	$off = (nsecs - @t0[args->next_pid]) / 1000;
	@off_us[@s[args->next_pid]] = sum($off);
	@off_total_us = sum($off);
	delete(@t0[args->next_pid]);
	delete(@s[args->next_pid]);
	if (@c[args->next_pid]) { @on0[args->next_pid] = nsecs; }
}
END {
	clear(@c); clear(@cr0); clear(@on0); clear(@t0); clear(@s);
	clear(@p_da); clear(@p_tp); clear(@p_ag); clear(@p_rd); clear(@p_rv); clear(@p_agi);
	clear(@p_aa); clear(@p_ta); clear(@p_dc); clear(@p_cm); clear(@p_il); clear(@p_lk);
	print(@off_us, 40); clear(@off_us);
}
EOF
x=$(timeout 15 "$SSH" "$A" "if grep -q '^xfs ' /proc/modules; then rmmod xfs 2>&1 && echo xfs_unloaded || echo xfs_in_use; else echo xfs_absent; fi" < /dev/null 2>/dev/null | grep -a '^xfs_')
echo "$x" > "$EVID/xfs_module.txt"
[ "$x" = xfs_unloaded ] || [ "$x" = xfs_absent ] || { echo "RESULT: ABORT label=$LABEL -- xfs.ko on $A could not be unloaded ($x): its symbols shadow mxfs's"; exit 2; }
printf '%s\n' "$BT" | timeout 15 "$SSH" "$A" "cat > /run/mxrace_off.bt" 2>/dev/null
timeout 15 "$SSH" "$A" "rm -f /run/mxrace_off.out; nohup setsid bpftrace /run/mxrace_off.bt > /run/mxrace_off.out 2>&1 < /dev/null & echo \$! > /run/mxrace_off.pid" > /dev/null 2>&1
# bpftrace prints 'Attaching N probes...' once its probes are in place
att=""
for i in $(seq 1 30); do
    att=$(timeout 10 "$SSH" "$A" "kill -0 \$(cat /run/mxrace_off.pid) 2>/dev/null && echo alive; head -5 /run/mxrace_off.out" 2>/dev/null | grep -av '^Warning\|^Unauthorized\|^If you\|^$')
    echo "$att" | grep -q '^Attaching' && break
    echo "$att" | grep -q '^alive' || break
    sleep 1
done
echo "$att" > "$EVID/attach.txt"
cat "$EVID/attach.txt"
echo "$att" | grep -q '^alive' && echo "$att" | grep -q '^Attaching' \
    || { timeout 15 "$SSH" "$A" "kill -INT \$(cat /run/mxrace_off.pid) 2>/dev/null; cat /run/mxrace_off.out" > "$EVID/offcpu.txt" 2>/dev/null; echo "RESULT: ABORT label=$LABEL -- bpftrace did not attach on $A ($EVID/attach.txt, $EVID/offcpu.txt)"; exit 2; }
timeout "$RACE_BOUND" tests/create_race_last_free_inode_2node.sh "$LABEL" "$RACERS" "$FILES" "$ARM" > "$EVID/race.txt" 2>&1
echo "race_rc=$?" >> "$EVID/race.txt"
timeout 30 "$SSH" "$A" "kill -INT \$(cat /run/mxrace_off.pid); for i in \$(seq 1 20); do kill -0 \$(cat /run/mxrace_off.pid) 2>/dev/null || break; sleep 1; done; cat /run/mxrace_off.out" 2>/dev/null \
    | grep -av '^Warning\|^Unauthorized\|^If you' > "$EVID/offcpu.txt"
grep -a 'RACE-MEASURE\|^RESULT\|^race_rc' "$EVID/race.txt" | cut -c1-400
grep -a '^@creates\|^@create_us\|^@off_total_us\|^@oncpu_total_us\|^@part_us\|^@part_n' "$EVID/offcpu.txt"
echo "evidence $EVID"
grep -aq '^@creates' "$EVID/offcpu.txt" || { echo "RESULT: ABORT label=$LABEL -- bpftrace printed no @creates ($EVID/offcpu.txt)"; exit 2; }
echo "RESULT: DONE label=$LABEL evidence=$EVID"
