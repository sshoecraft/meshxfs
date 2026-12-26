#!/bin/bash
# drbd_silence_probe.sh <label> <duration_s> -- runs ON a test node.  For
# D-2NETMESH-DRBD-NODE-SYNC-WEDGED-AFTER-FIO-PERF-OVERRAN-RECORDED-AS-INFRA: a guest that
# goes silent to its DLM peer and to DRBD is powered off by the pair's fence within
# seconds, and everything it kept on its own disk or in its ring is gone with it
# (the 2026-10-13 run kept no line of test2).  So this writes to /dev/kmsg, which the
# rig's netconsole carries to clyde as it is written:
#   every second   'DFS-TICK <label> <host> up=<uptime>'  -- the guest is running and
#                  can schedule a user task (its absence across a window is a guest-wide
#                  stall: the host's, not the filesystem's)
#   every second   'DFS-D <label> <host> <pid> <comm> <stack>' for each task in
#                  uninterruptible sleep
#   every 5th tick 'DFS-THR <label> <host> <pid> <state> <comm> <stack>' for each mxfs
#                  kernel thread, whatever its state (a receive or lock thread parked in
#                  an interruptible wait is S, not D)
#   every 5th tick 'DFS-SK <label> <host> <ss -tin line>' for each established TCP socket
#                  but ssh's (the DLM's and DRBD's): Send-Q/Recv-Q, rtt, unacked,
#                  retrans and lastsnd/lastrcv/lastack, so a silence with every thread idle
#                  names whether the peer stopped reading, the network dropped, or this
#                  node stopped sending (lapq_dsil2's queue READ, case (c))
#   every second   'DFS-DR <label> <host> <pid> <state> <comm> rd=<ns> <stack>' for each
#                  DRBD kernel thread (receiver drbd_r_*, worker drbd_w_*, asender
#                  drbd_a_* / drbd_as_*), whatever its state; rd is the thread's
#                  cumulative run-delay (/proc/<pid>/schedstat field 2), so a thread that
#                  was runnable but not scheduled shows apart from one that was blocked
#                  (lapq_dsil3: the receiver sat in D across 30-60 s of samples; the
#                  asender, which answers PingAck, was never sampled)
#   every second   'DFS-DS <label> <host> drbd=[<the /proc/drbd counters line>]
#                  steal=<jiffies> tcp=[<the /proc/net/sockstat TCP line>]
#                  wbt=<backing disk>:lat=<wbt_lat_usec>:inflight=[<debugfs rqos/wbt/inflight>]
#                  bst=[<the backing disk's /sys/block/<dev>/stat fields>]'
#                  -- which side of the replication link backs up (pe/ua/ap/lo), whether
#                  the vCPU lost time to the host (steal), node-wide TCP memory pressure,
#                  whether wbt has throttled the device DRBD writes to, and (bst: completed
#                  I/Os and their ticks) the read and write latency that disk really gave,
#                  so a storage-latency arm can show the latency it held
# Stacks are one line each ('<'-joined, offsets stripped) and cut to 800 characters so a
# record fits /dev/kmsg's line limit.  Every record is written at KERN_EMERG ('<0>'): the
# guests run console_loglevel 1 and netconsole is a console, so a record at /dev/kmsg's
# default level 4 never leaves the node (lapq_dsil1 lap 4: 76-88 ticks in each node's ring,
# 0 in netconsole.log; tests/netconsole_reach_check.sh says why its marker is level 0 too).  Reads only /proc/<pid>/{comm,stat,stack}, never
# cmdline or maps (they take the target's mmap_lock and hang on a wedged task).
# Stops at <duration_s> or when /run/dfs_<label>.stop exists.
set -u
LABEL=${1:?label}
DUR=${2:?duration_s}
STOP=/run/dfs_${LABEL}.stop
H=$(hostname -s)
rm -f "$STOP"
end=$(( $(date +%s) + DUR ))
tick=0
stk() { sed 's/^\[<[0-9a-f]*>\] //; s/+0x[0-9a-f]*\/0x[0-9a-f]*//' "$1/stack" 2>/dev/null \
        | grep -v -E '^(ret_from_fork|ret_from_fork_asm|kthread)$' | tr '\n' '<' | cut -c1-800; }
# the disk DRBD writes to (its lower-level device), for the wbt state; '' when it cannot be named
LL=$(drbdadm sh-ll-dev mxfs 2>/dev/null | head -1)   # scripts/drbd_rig.sh's resource (RES=mxfs)
LLDEV=$( [ -n "$LL" ] && basename "$(readlink -f "$LL")" )
WBTDBG=/sys/kernel/debug/block/$LLDEV/rqos/wbt/inflight
while [ "$(date +%s)" -lt "$end" ] && [ ! -e "$STOP" ]; do
    read -r up _ < /proc/uptime
    echo "<0>DFS-TICK $LABEL $H up=$up" > /dev/kmsg
    dc=$(awk '/ cs:| ns:/ { $1 = $1; printf "%s%s", s, $0; s = " " }' /proc/drbd 2>/dev/null)
    stl=$(awk '/^cpu / { print $9; exit }' /proc/stat)
    tcp=$(awk '/^TCP:/ { $1 = ""; sub(/^ /, ""); print; exit }' /proc/net/sockstat)
    wl=$( [ -n "$LLDEV" ] && cat "/sys/block/$LLDEV/queue/wbt_lat_usec" 2>/dev/null )
    wi=$( [ -n "$LLDEV" ] && tr -s ' \n' ' ' < "$WBTDBG" 2>/dev/null )
    bs=$( [ -n "$LLDEV" ] && tr -s ' ' ' ' < "/sys/block/$LLDEV/stat" 2>/dev/null | sed 's/^ //' )
    echo "<0>DFS-DS $LABEL $H drbd=[$dc] steal=$stl tcp=[$tcp] wbt=${LLDEV:-?}:lat=${wl:-?}:inflight=[${wi:-?}] bst=[${bs:-?}]" > /dev/kmsg
    for p in /proc/[0-9]*; do
        read -r comm < "$p/comm" 2>/dev/null || continue
        stat=$(cat "$p/stat" 2>/dev/null) || continue
        st=${stat##*) }; st=${st%% *}
        case "$comm" in
            drbd_r_*|drbd_w_*|drbd_a_*|drbd_as_*)
                read -r _ rd _ < "$p/schedstat" 2>/dev/null
                echo "<0>DFS-DR $LABEL $H ${p#/proc/} $st $comm rd=${rd:-?} $(stk "$p")" > /dev/kmsg ;;
        esac
        if [ "$st" = D ]; then
            echo "<0>DFS-D $LABEL $H ${p#/proc/} $comm $(stk "$p")" > /dev/kmsg
        elif [ $((tick % 5)) = 0 ]; then
            case "$comm" in
                mxfs*|*mxfs*) echo "<0>DFS-THR $LABEL $H ${p#/proc/} $st $comm $(stk "$p")" > /dev/kmsg ;;
            esac
        fi
    done
    if [ $((tick % 5)) = 0 ]; then
        # ss -i prints each socket's info on indented continuation lines: join them to the socket's line
        ss -tinH state established 2>/dev/null \
            | awk '/^[^ \t]/ { if (l != "") print l; l = $0; next } { l = l " " $0 } END { if (l != "") print l }' \
            | grep -v -E ':22[[:space:]]' | tr -s ' \t' ' ' | cut -c1-800 \
            | while read -r l; do echo "<0>DFS-SK $LABEL $H $l" > /dev/kmsg; done
    fi
    tick=$((tick + 1))
    sleep 1
done
echo "<0>DFS-END $LABEL $H ticks=$tick" > /dev/kmsg
