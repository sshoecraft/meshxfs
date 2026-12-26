#!/bin/bash
# Node side: once a second for <seconds>, each CPU's /proc/stat line and, for every fio process,
# the CPU it last ran on and its user+system ticks.  Shows how the guest's scheduler placed a
# workload across its vCPUs during a run.
#
#   node/cpusample.sh <seconds> <outfile>
#
# Lines:  T <epoch>
#         cpuN <user> <nice> <system> <idle> <iowait> <irq> <softirq> <steal>
#         fio <pid> psr=<cpu> ticks=<utime+stime>

set -u
SECS="$1"; OUT="$2"
: > "$OUT"
for ((i = 0; i < SECS; i++)); do
    {
        echo "T $(date +%s.%N)"
        grep '^cpu[0-9]' /proc/stat | awk '{print $1, $2, $3, $4, $5, $6, $7, $8, $9}'
        for p in $(pidof fio); do
            # fields after the ")" of comm: utime 12th, stime 13th, processor 37th
            read -r -a f <<<"$(sed 's/.*) //' "/proc/$p/stat" 2>/dev/null)"
            [ "${#f[@]}" -gt 36 ] && echo "fio $p psr=${f[36]} ticks=$(( f[11] + f[12] ))"
        done
    } >> "$OUT"
    sleep 1
done
