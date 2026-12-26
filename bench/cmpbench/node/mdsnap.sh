#!/bin/bash
# Node side: one line of what this node's filesystem has done so far, appended to
# /tmp/cmpbench_mdsnap.txt.  mdtest runs it on every rank before each phase
# (--run-cmd-before-phase, outside the phase's time) and wl/md.sh once more after mdtest
# (tag end), so the difference between consecutive lines is what the node did in one phase
# (bench/cmpbench/mdphase.py):
#
#   <tag> <host> <epoch> reads=<n> read_ms=<n> writes=<n> write_ms=<n> cpu_user=<n> cpu_sys=<n> cpu_steal=<n> [rank_cpus=<l> rank_cpu=<n>] [<gfs2 lock type>=<DLM requests>...]
#
# reads/read_ms/writes/write_ms are the filesystem device's /proc/diskstats counters: on a shared
# directory nearly every create re-reads a directory block the other node changed, so the
# node's own read latency (the whole iSCSI path, not just the drive) is part of every create.
# cpu_* are the node's CPU time over all its vCPUs in USER_HZ ticks (/proc/stat; sys includes
# irq and softirq; steal is time the host ran something else on a vCPU's core).  Run from mdtest's
# hook, rank_cpus/rank_cpu are the mdtest rank's allowed CPUs and the CPU it was on (whether a
# rank shares a vCPU with the lock network's interrupts changes every lock reply's path).  On
# GFS2 each lock type's DLM request count (sbstats "dlm", summed over CPUs) follows.
#
#   mdsnap.sh <tag> <dir-on-the-filesystem>
#   mdsnap.sh show            print the lines and remove the file
set -u
F=/tmp/cmpbench_mdsnap.txt
if [ "${1:-}" = show ]; then
    cat "$F" 2>/dev/null; rm -f "$F"; exit 0
fi
tag="$1"; dir="$2"
d=$(basename "$(readlink -f "$(findmnt -no SOURCE -T "$dir")")")
line="$tag $(hostname -s) $(date +%s.%N) $(awk -v d="$d" '$3 == d {printf "reads=%s read_ms=%s writes=%s write_ms=%s", $4, $7, $8, $11}' /proc/diskstats)"
line="$line $(awk '$1 == "cpu" {printf "cpu_user=%d cpu_sys=%d cpu_steal=%d", $2 + $3, $4 + $7 + $8, $9; exit}' /proc/stat)"
# mdtest runs this through system(): our parent is sh, its parent the rank
rp=$(awk '/^PPid:/ {print $2}' /proc/$PPID/status 2>/dev/null)
if [ -n "$rp" ] && [ "$(cat /proc/$rp/comm 2>/dev/null)" = mdtest ]; then
    line="$line rank_cpus=$(awk '/^Cpus_allowed_list:/ {print $2}' /proc/$rp/status) rank_cpu=$(awk '{print $39}' /proc/$rp/stat)"
fi
s=$(ls /sys/kernel/debug/gfs2/*/sbstats 2>/dev/null | head -1)
if [ -n "$s" ]; then
    line="$line $(awk '$2 == "dlm:" && $1 != "type" {t = 0; for (i = 3; i <= NF; i++) t += $i; printf "%s=%d ", $1, t}' "$s")"
fi
echo "$line" >> "$F"
