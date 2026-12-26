#!/bin/bash
# drive_wake_probe.sh — does a stream of one-at-a-time reads from clyde start slow after an idle,
# and do clyde's CPU power settings decide how long it stays slow?
#
# In a cold tree walk (tree-walk's find, XFS on the v-sata LUN), clyde's block-layer read latency
# for the 870 EVO began each walk at ~115-165 us and stepped down to ~82-88 us somewhere between 50
# and 550 ms in, at another point in every run, and the guest saw the same shape: four walks from
# the same saved guest took 0.846-0.962 s (bench/cmpbench/results-dev/treewalk-hostdisk/S, split by
# bench/cmpbench/phasedisk.py).  This repeats the shape from clyde alone, with no guest and no
# iSCSI in the path: an idle of <idle_s>, then <probe_s> of QD1 random 4 KiB O_DIRECT reads of the
# LUN's backing image (bench/cmpbench/drivesettle.py probe, which only reads), reported per 50 ms
# window, <reps> times.
#
#   tests/drive_wake_probe.sh <idle_s> <probe_s> <reps>
#
# Env, each put back as it was found when the probe exits:
#   PROBE_GOVERNOR=<gov>   this cpufreq governor on every CPU while the probe runs
#   PROBE_C1E=off          cpuidle's C1E state disabled on every CPU while the probe runs
#   DRIVESETTLE_CPU=<cpu>  the CPU the reader runs on (drivesettle.py; default 1)
#
# Lines: SETTINGS ..., then per rep `REP <k> t=<s since the reads began> n=<reads> mean_us= p50_us=
# p99_us=`.  Takes the bench lock and refuses while a VM runs or any initiator is logged in to the
# sata LUN: the reads would share the drive with them.
set -u
REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
CB="$REPO/bench/cmpbench"
IDLE_S="${1:?idle_s}"; PROBE_S="${2:?probe_s}"; REPS="${3:?reps}"
IMG=$(head -1 /sys/kernel/scst_tgt/devices/cmpsata/filename) || { echo "PROBE_FAIL no cmpsata device"; exit 1; }
TGT=iqn.2026-10.local.mxfs:cmpbench-sata
vms=$(timeout 30 virsh -c qemu:///system list --name | grep -v '^$')
[ -z "$vms" ] || { echo "PROBE_FAIL VMs are running: $(echo $vms)"; exit 1; }
# A guest switched off with a destroy never logs out, and the target keeps its session until the
# connection times out; with no VM running such a session can send nothing.  Any other session is
# a live initiator.
live=""
for s in $(ls "/sys/kernel/scst_tgt/targets/iscsi/$TGT/sessions/" 2>/dev/null); do
    g=$(echo "$s" | sed -n 's/.*:\(test[0-9]*\)-.*/\1/p')
    [ -n "$g" ] && [ "$(timeout 30 virsh -c qemu:///system domstate "$g" 2>/dev/null | head -1)" = "shut off" ] && continue
    live="$live $s"
done
[ -z "$live" ] || { echo "PROBE_FAIL initiators are logged in on $TGT:$live"; exit 1; }
. "$REPO/tests/lib/runlock.sh"
runlock_take /tmp/mxfs_res.clyde.lock exclusive "drive_wake_probe" 0 \
    || { echo "PROBE_FAIL a bench is running: $(runlock_holder /tmp/mxfs_res.clyde.lock)"; exit 1; }

CPUS=$(ls -d /sys/devices/system/cpu/cpu[0-9]* | sed 's#.*/cpu##' | sort -n)
c1e=""
for f in /sys/devices/system/cpu/cpu0/cpuidle/state*/name; do
    [ "$(cat "$f")" = C1E ] && c1e=$(basename "$(dirname "$f")")
done
declare -A GOV0 C1E0
for c in $CPUS; do
    GOV0[$c]=$(cat /sys/devices/system/cpu/cpu$c/cpufreq/scaling_governor)
    [ -n "$c1e" ] && C1E0[$c]=$(cat /sys/devices/system/cpu/cpu$c/cpuidle/$c1e/disable)
done
restore() {
    local c
    for c in $CPUS; do
        echo "${GOV0[$c]}" | sudo -n tee /sys/devices/system/cpu/cpu$c/cpufreq/scaling_governor > /dev/null
        [ -n "$c1e" ] && echo "${C1E0[$c]}" | sudo -n tee /sys/devices/system/cpu/cpu$c/cpuidle/$c1e/disable > /dev/null
    done
    echo "RESTORED governor=[$(cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor | sort | uniq -c | tr -s ' ' | tr '\n' ';')]" \
         "c1e_disable=[$([ -n "$c1e" ] && cat /sys/devices/system/cpu/cpu*/cpuidle/$c1e/disable | sort | uniq -c | tr -s ' ' | tr '\n' ';')]"
}
trap restore EXIT
if [ -n "${PROBE_GOVERNOR:-}" ]; then
    for c in $CPUS; do
        echo "$PROBE_GOVERNOR" | sudo -n tee /sys/devices/system/cpu/cpu$c/cpufreq/scaling_governor > /dev/null \
            || { echo "PROBE_FAIL cannot set governor $PROBE_GOVERNOR on cpu$c"; exit 1; }
    done
fi
if [ "${PROBE_C1E:-}" = off ]; then
    [ -n "$c1e" ] || { echo "PROBE_FAIL no C1E state in cpuidle"; exit 1; }
    for c in $CPUS; do
        echo 1 | sudo -n tee /sys/devices/system/cpu/cpu$c/cpuidle/$c1e/disable > /dev/null \
            || { echo "PROBE_FAIL cannot disable C1E on cpu$c"; exit 1; }
    done
fi
echo "SETTINGS governor=[$(cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor | sort | uniq -c | tr -s ' ' | tr '\n' ';')]" \
     "idle_disable=[$(for f in /sys/devices/system/cpu/cpu0/cpuidle/state*; do echo -n "$(cat $f/name)=$(cat /sys/devices/system/cpu/cpu*/cpuidle/$(basename $f)/disable | sort -u | tr '\n' '/') "; done)]" \
     "reader_cpu=${DRIVESETTLE_CPU:-1} image=$IMG idle_s=$IDLE_S probe_s=$PROBE_S"
for ((k = 1; k <= REPS; k++)); do
    sleep "$IDLE_S"
    t0=$(date +%s.%N)
    python3 "$CB/drivesettle.py" probe "$IMG" 0.05 "$PROBE_S" \
        | awk -v k="$k" -v t0="$t0" '{$1 = sprintf("t=%.2f", $1 - t0); print "REP " k " " $0}'
done
