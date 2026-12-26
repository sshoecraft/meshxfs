#!/bin/bash
# peer_window.sh -- the taking side of a rig window another session hands over
# (tests/peer_window_gate.sh is the giving side, a line in that session's lap chain).
#
# The defect session drives clyde through one serial chain of lap queues; a row that needs clyde
# to itself (a v-sata integrity or benchmark row: no VM but its own nodes, the run lock exclusive)
# runs only inside a gap that chain hands over.  The gate counts its hold from the moment it sees
# <base>.taken and gives up at its bound, after which the next lap queue starts and meets whatever
# still holds clyde.  So nothing taken here may start a run it cannot finish inside that bound.
#
#   peer_window.sh wait <base> <gate-log> <prev-log> <open-by> <bound_s>
#       Waits until <prev-log> (the lap queue before the gate) shows QUEUE DONE and <gate-log>
#       shows GATE TAKEN, then writes <base>.deadline: the take's epoch + <bound_s> - 300 s of
#       margin for the last run's teardown.  Fails if the window has not opened by <open-by>
#       (a UTC time, date -d syntax) or <base>.taken does not exist.
#   peer_window.sh fits <base> <need_s>
#       Succeeds iff now + <need_s> is no later than <base>.deadline.  A queue line
#       "run peer_window.sh fits <base> <s>" before each invocation, <s> being that invocation's
#       workload bounds plus its setup, stops harness/queue.sh before a run that could outlast it.
#   peer_window.sh release <base> <node,node...|role:<name>>
#       Hands the window back: any of the named VMs still running is destroyed (the queue has
#       ended, so nothing of this side still uses them), each is confirmed off, then <base>.release
#       is written with what ran.  Always run it after the queue, however the queue ended.
#       role:<name> names every VM of that pool role (tests/lib/vmpool.sh), for rows that took
#       their nodes from the pool: a VM of it that another run holds is that run's and is left
#       as it is; only the unheld ones must be off.
# Exit: 0 ok, 1 refused (not open in time, does not fit, a VM would not go off), 2 usage.
set -u
now() { date -u +%FT%TZ; }
cmd=${1:-}; shift || true
case "$cmd" in
wait)
    [ $# = 5 ] || { echo "usage: peer_window.sh wait <base> <gate-log> <prev-log> <open-by> <bound_s>"; exit 2; }
    base=$1 glog=$2 plog=$3 by=$4 bound=$5
    [ -e "$base.taken" ] || { echo "PEER_WINDOW_FAIL: $base.taken does not exist: the window was never taken"; exit 1; }
    byt=$(date -u -d "$by" +%s) || { echo "usage: open-by '$by' is not a time"; exit 2; }
    echo "PEER_WINDOW waiting $(now) for QUEUE DONE in $plog and GATE TAKEN in $glog, until $by"
    while :; do
        if grep -q 'QUEUE DONE' "$plog" 2>/dev/null && line=$(grep -m1 'GATE TAKEN' "$glog" 2>/dev/null); then
            # the gate prints "GATE TAKEN <UTC time> after Ns: ..."
            tt=$(date -u -d "$(awk '{for (i = 1; i <= NF; i++) if ($i == "TAKEN") {print $(i + 1); exit}}' <<<"$line")" +%s) \
                || { echo "PEER_WINDOW_FAIL: cannot read the take time from: $line"; exit 1; }
            echo $(( tt + bound - 300 )) > "$base.deadline"
            echo "PEER_WINDOW open $(now): taken at $(date -u -d @"$tt" +%FT%TZ), deadline $(date -u -d @"$(cat "$base.deadline")" +%FT%TZ)"
            # A clyde row refuses beside any running VM (harness/row.sh clyde_quiet), so the giving
            # chain's last guests must be off first.  A pool queue's VMs go off only after
            # tools/vm_pool.sh release's grace (600 s by default), then ACPI's 90 s and destroy
            # (scripts/lab_power.sh): 800 s.  180 s, which counted the shutdown only, released
            # window intw4 (2026-11-06) unused while the last queue's two idle VMs sat out their grace.
            t0=$(date +%s)
            while vms=$(timeout 30 virsh -c qemu:///system list --name | grep -v '^$' | tr '\n' ' '); [ -n "$vms" ]; do
                [ $(( $(date +%s) - t0 )) -lt 800 ] || { echo "PEER_WINDOW_FAIL: VMs still running 800 s after the window opened: $vms"; exit 1; }
                sleep 10
            done
            echo "PEER_WINDOW clyde has no VM running $(now)"
            exit 0
        fi
        [ "$(date +%s)" -lt "$byt" ] || { echo "PEER_WINDOW_FAIL: the window had not opened by $by"; exit 1; }
        sleep 30
    done ;;
fits)
    [ $# = 2 ] || { echo "usage: peer_window.sh fits <base> <need_s>"; exit 2; }
    base=$1 need=$2
    dl=$(cat "$base.deadline" 2>/dev/null) || { echo "PEER_WINDOW_FAIL: no $base.deadline: the window was not waited for"; exit 1; }
    left=$(( dl - $(date +%s) ))
    if [ "$need" -le "$left" ]; then echo "PEER_WINDOW fits $(now): ${need}s needed, ${left}s left"; exit 0; fi
    echo "PEER_WINDOW_STOP $(now): the next invocation needs ${need}s and the window has ${left}s left"
    exit 1 ;;
release)
    [ $# = 2 ] || { echo "usage: peer_window.sh release <base> <node,node...>"; exit 2; }
    base=$1
    case "$2" in
        role:*) . "$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)/tests/lib/vmpool.sh"
                mapfile -t nodes < <(vmpool_role "${2#role:}") || exit 1 ;;
        *)      IFS=, read -r -a nodes <<<"$2" ;;
    esac
    [ "${#nodes[@]}" -gt 0 ] || { echo "PEER_WINDOW_FAIL: no VMs in '$2'"; exit 1; }
    bad=""
    for n in "${nodes[@]}"; do
        if declare -F vmpool_holder > /dev/null && h=$(vmpool_holder "$n") && [ -n "$h" ]; then
            echo "PEER_WINDOW $n held by another run ($h): left as it is"; continue
        fi
        st=$(timeout 20 virsh -c qemu:///system domstate "$n" 2>&1)
        if [ "$st" != "shut off" ]; then
            echo "PEER_WINDOW $n is '$st': destroying it"
            timeout 60 virsh -c qemu:///system destroy "$n" > /dev/null 2>&1
            st=$(timeout 20 virsh -c qemu:///system domstate "$n" 2>&1)
        fi
        echo "PEER_WINDOW $n $st"
        [ "$st" = "shut off" ] || bad="$bad $n"
    done
    [ -z "$bad" ] || { echo "PEER_WINDOW_FAIL: not off:$bad; $base.release NOT written"; exit 1; }
    printf 'Released %s by the benchmark/integrity session: its queue has ended and %s are off.\n' "$(now)" "$2" > "$base.release"
    echo "PEER_WINDOW released $(now)"
    exit 0 ;;
*) echo "usage: peer_window.sh wait|fits|release ..."; exit 2 ;;
esac
