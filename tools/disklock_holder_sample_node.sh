#!/bin/bash
# disklock_holder_sample_node.sh — the node half of tools/disklock_holder_sampler.sh,
# fed to `bash -s -- <duration s> <interval s>` over ssh.  Every <interval> it reads
# the kernel stack of every task and prints each one whose stack runs through the
# disk lock manager's context mutex users: an mxfs_disklock_* entry point, the
# heartbeat thread (disklock_hb_fn) or the claim wait (hb_claim_wait).  Every
# critical section of ctx->lock in dlm/disklock.c sits under one of those frames,
# so a task blocked in I/O under that mutex shows here with the frame that took it,
# and a heartbeat at stage LOCKWAIT shows beside it in __mutex_lock.
#
# Lines, stamped with the node's /proc/uptime so they line up with its dmesg:
#   <uptime> START pid=<sampler pid> duration=<s> interval=<s>
#   <uptime> <pid> <comm> <frame<frame<...>    the stack changed (innermost first)
#   <uptime> <pid> =                          the same stack as its last sample
#   <uptime> <pid> gone                       no longer under a disklock frame
#   <uptime> END samples=<n>
# Reads only /proc/<pid>/stack and /proc/<pid>/comm, never cmdline or maps: a task
# wedged holding its own mmap_lock blocks a cmdline read forever.
set -u
D=${1:?duration s}
I=${2:?interval s}
end=$(( SECONDS + D ))
declare -A last=()
read -r up _ < /proc/uptime
echo "$up START pid=$$ duration=$D interval=$I"
n=0
while [ "$SECONDS" -lt "$end" ]; do
    read -r up _ < /proc/uptime
    declare -A seen=()
    for d in /proc/[0-9]*; do
        p=${d#/proc/}
        mapfile -t st < "$d/stack" 2>/dev/null || continue
        case "${st[*]}" in
            *mxfs_disklock_*|*disklock_hb_fn*|*hb_claim_wait*) ;;
            *) continue ;;
        esac
        s=""
        for f in "${st[@]}"; do
            f=${f#*] }
            f=${f%%+*}
            s="${s:+$s<}$f"
        done
        seen[$p]=1
        if [ "${last[$p]:-}" = "$s" ]; then
            echo "$up $p ="
        else
            read -r comm < "$d/comm" 2>/dev/null || comm=?
            echo "$up $p $comm $s"
            last[$p]=$s
        fi
    done
    for p in "${!last[@]}"; do
        [ -n "${seen[$p]:-}" ] && continue
        echo "$up $p gone"
        unset "last[$p]"
    done
    unset seen
    n=$((n + 1))
    sleep "$I"
done
read -r up _ < /proc/uptime
echo "$up END samples=$n"
