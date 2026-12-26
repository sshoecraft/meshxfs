#!/bin/bash
# tests/lib/contention_guard.sh <owner_pid> <scratch_file|-> <log> <label> <fio command...>
#
# Runs a host-side contention load (fio on a scratch file in /mxfs/contention) as the leader of a session of its own and
# ties the load's life to its owner's: when the owner process is gone, the guard stops fio and removes the scratch file.
# '-' for the file: stop fio only and remove nothing (a load on a file that is not its own scratch: a pool LUN image read
# with --readonly, the kept /mxfs/hostload_scratch/write.img).
#
# WHY.  The loads are started with 'nohup setsid' so the queue's own signals and the watchdog can end them as one group.
# That also lets them outlive whoever started them.  On 2026-11-23 the ccdirector run carrying lapq_cq1 was stopped
# mid-lap (the director session ended at 14:35:25Z): the lap's whole process tree was signalled and killed within
# seconds, before tests/with_host_load.sh's EXIT trap reached its rm, and the setsid'd fio wrote on to its 7200 s runtime
# cap and left a 140 GiB file in /mxfs/contention.  The disk went to 17 GiB free and the storm laps aborted
# (D-RIG-EVIDENCE-DISK-MXFS-AT-17G-FREE-NO-RETENTION-BOUND-STORM-LAPS-ABORT).  A trap in the owner cannot survive a SIGKILL
# of the owner; this guard is not in the owner's process group, so a kill of that group does not reach it.
#
# The owner is identified by its pid AND its start time (/proc/<pid>/stat field 22), read once at the start, so a pid
# the kernel hands to another process later does not keep the load alive.  The guard checks once a second.
#
# On the owner's death it logs '<utc> OWNER-GONE label=<label> owner=<pid> fio=<pid> file_removed=yes|NO' to <log>.
# A TERM, INT or HUP to the guard (the caller's normal stop, 'kill -TERM -- -<guard pid>', or the blocked-task
# watchdog) stops fio and exits 143 without removing the file: the caller's own stop removes it and logs its STOP line.
# Exit: fio's status when fio ends by itself; 143 on a signal; 0 after an owner-gone cleanup.
# Bounds: one /proc read and one kill -0 a second; fio is given 5 s after its TERM before a KILL.
set -u
OWNER=${1:?usage: contention_guard.sh <owner_pid> <scratch_file> <log> <label> <fio command...>}
CFILE=${2:?scratch file}
CLOG=${3:?log}
GLABEL=${4:?label}
shift 4
[ "$#" -gt 0 ] || { echo "contention_guard.sh: no command" >&2; exit 2; }

# the owner's start time, or nothing once it is gone; a zombie (state Z) has exited and counts as gone
starttime() {
    local s
    s=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
    s=${s##*) }
    set -- $s
    [ "$1" = Z ] && return 1
    echo "${20}"
}
OWNER_START=$(starttime "$OWNER") || exit 2      # the owner is already gone: start nothing

# no inherited descriptor beyond stdio: the caller's queue holds its VM pool and host-load locks on open descriptors
# (flock), and a guard or fio still holding one after the caller died would keep those locked
SELF=$(readlink -f -- "$0")
for fdp in /proc/$$/fd/*; do
    fd=${fdp##*/}
    case $fd in ''|*[!0-9]*) continue ;; esac
    [ "$fd" -gt 2 ] || continue
    # bash reads this script through a descriptor of its own (usually 255): never close that one
    [ "$(readlink -- "$fdp" 2>/dev/null)" = "$SELF" ] && continue
    eval "exec $fd>&-" 2>/dev/null
done

"$@" &
FPID=$!

stop_fio() {
    local i
    kill -TERM "$FPID" 2>/dev/null
    for i in 1 2 3 4 5; do kill -0 "$FPID" 2>/dev/null || break; sleep 1; done
    kill -KILL "$FPID" 2>/dev/null
    wait "$FPID" 2>/dev/null
}
owner_gone() { [ "$(starttime "$OWNER")" != "$OWNER_START" ]; }
cleanup_for_dead_owner() {  # <why>: remove the scratch (unless '-') and log it
    local removed=none
    if [ "$CFILE" != - ]; then
        rm -f -- "$CFILE"
        removed=$([ -e "$CFILE" ] && echo NO || echo yes)
    fi
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) OWNER-GONE label=$GLABEL owner=$OWNER fio=$FPID file=$CFILE file_removed=$removed ($1)" >> "$CLOG"
}
# a signal is the caller's stop (its own cleanup removes the file) unless the caller is already gone (a kill that walked
# the process tree and reached the guard as well) and the file is still there: then the guard removes it.  A normal stop
# whose owner removed the file and exited first logs nothing.
trap 'stop_fio; owner_gone && [ "$CFILE" != - ] && [ -e "$CFILE" ] && cleanup_for_dead_owner "guard signalled after its owner died"; exit 143' TERM INT HUP

while kill -0 "$FPID" 2>/dev/null; do
    if owner_gone; then
        stop_fio
        cleanup_for_dead_owner "owner died while the load ran"
        exit 0
    fi
    sleep 1
done
wait "$FPID"
rc=$?
# fio ended by itself (its runtime cap): the file is the owner's to remove, unless the owner is gone
owner_gone && [ "$CFILE" != - ] && [ -e "$CFILE" ] && cleanup_for_dead_owner "fio ended by itself after its owner died"
exit $rc
