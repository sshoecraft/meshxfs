#!/bin/bash
# cmpbench_run_monitor.sh — record what clyde and a bench guest are doing during a cmpbench row,
# to explain a run that moved outside its band.  Diagnostic only; cmpbench.sh never calls it.
#
#   tests/cmpbench_run_monitor.sh <outdir> <guest> <seconds>
#
# Host, every second for <seconds>: vmstat, iostat -x (every disk), pidstat -u -d (per task CPU
# and I/O; reads /proc/<pid>/stat and io only, never cmdline, which can hang on clyde), and
# turbostat over the bench's pinned CPUs (clock, C1/C1E residency).
# Guest: waits for <guest> to answer ssh, then streams its journal (units and timers starting)
# and vmstat until the guest goes away; reconnects after each revert or reboot, until <seconds>.
# Every line carries a timestamp so it lines up with the row's driver.log and gate.txt.
set -u
OUT="$1"; G="$2"; DUR="$3"
SSH="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)/tools/mxfs_sshpass.sh"
mkdir -p "$OUT"
END=$(( $(date +%s) + DUR ))

timeout "$DUR" vmstat -t -w 1 > "$OUT/host.vmstat" 2>&1 &
S_TIME_FORMAT=ISO timeout "$DUR" iostat -x -t 1 > "$OUT/host.iostat" 2>&1 &
timeout "$DUR" pidstat -u -d -h 1 > "$OUT/host.pidstat" 2>&1 &
# Per-CPU clock and idle-state residency of the CPUs the bench pins the guest, its storage path,
# SCST and iSCSI to (PIN_APPLIED in the row's config.txt; MON_CPUS overrides).
sudo -n timeout "$DUR" turbostat --quiet --cpu "${MON_CPUS:-2-13}" --interval 1 \
    --show Time_Of_Day_Seconds,CPU,Busy%,Bzy_MHz,Avg_MHz,POLL%,C1%,C1E% > "$OUT/host.turbostat" 2>&1 &

# The bench drive's temperature and lifetime write counter at the start and the end
# (MON_DRIVE, default /dev/sda: clyde's 870 EVO under the v-sata LUN).
smart() { echo "$1 $(date -u +%FT%TZ) $(sudo -n smartctl -A "${MON_DRIVE:-/dev/sda}" 2>&1 \
    | awk '$1==190||$1==241||$1==177{printf "%s=%s ", $2, $10}')" >> "$OUT/host.smart"; }
smart START

n=0
while [ "$(date +%s)" -lt "$END" ]; do
    if timeout 5 "$SSH" "$G" true > /dev/null 2>&1; then
        n=$((n + 1)); left=$(( END - $(date +%s) ))
        echo "$(date -u +%FT%TZ) guest $G up, session $n" >> "$OUT/guest.sessions"
        timeout "$left" "$SSH" "$G" "journalctl -f -n 50 -o short-iso-precise --no-pager" \
            > "$OUT/guest.journal.$n" 2>&1 &
        jp=$!
        timeout "$left" "$SSH" "$G" "vmstat -t -w 1" > "$OUT/guest.vmstat.$n" 2>&1
        kill "$jp" 2> /dev/null
        echo "$(date -u +%FT%TZ) guest $G session $n ended" >> "$OUT/guest.sessions"
    else
        sleep 1
    fi
done
wait
smart END
echo "MONITOR_DONE $(date -u +%FT%TZ)" >> "$OUT/guest.sessions"
