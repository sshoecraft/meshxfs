#!/bin/bash
# disklock_holder_sampler.sh — run a command while every given host has its
# disk-lock-manager stacks sampled (tools/disklock_holder_sample_node.sh), to name
# the task that holds the disklock context mutex when the heartbeat waits on it
# (P278-HB-STALL stage=LOCKWAIT).  The heartbeat's watchdog dumps only the
# heartbeat's own stack, and nothing in the module records the mutex's holder, so
# a stall at LOCKWAIT names the waiter and never the holder.  Nothing on the
# hosts is changed: the samplers only read /proc.
#
# Usage: tools/disklock_holder_sampler.sh <new out-dir> <host,host,...> <command...>
#   INTERVAL_S (default 0.5)  seconds between a host's samples
#   CHUNK_S    (default 60)   each ssh session samples this long, then reconnects:
#                             the command may reboot the hosts (scripts/
#                             pve_suite_on_kernel.sh boots the kernel under test),
#                             and a session lost to a reboot is retried every 5 s
# The command runs in the foreground and its exit status is this script's.  When
# it ends the samplers finish their current session (at most CHUNK_S + 30 s).
# Per host: <out-dir>/<host>.txt (the node script's lines) and <host>.err (each
# session's end, its rc, and ssh's stderr).
set -u
OUT=${1:?usage: disklock_holder_sampler.sh <new out-dir> <host,host,...> <command...>}
HOSTS=${2:?usage: disklock_holder_sampler.sh <new out-dir> <host,host,...> <command...>}
shift 2
[ "$#" -gt 0 ] || { echo "usage: disklock_holder_sampler.sh <new out-dir> <host,host,...> <command...>" >&2; exit 2; }
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
INTERVAL_S=${INTERVAL_S:-0.5}
CHUNK_S=${CHUNK_S:-60}
[ -e "$OUT" ] && { echo "disklock_holder_sampler: $OUT exists; name a new directory" >&2; exit 2; }
mkdir -p "$OUT" || exit 2
DONE=$OUT/command_done

sample_host() {
    local h=$1 rc
    while [ ! -e "$DONE" ]; do
        timeout -k 5 $(( CHUNK_S + 30 )) "$REPO/tools/mxfs_sshpass.sh" "$h" "bash -s -- $CHUNK_S $INTERVAL_S" \
            < "$REPO/tools/disklock_holder_sample_node.sh" >> "$OUT/$h.txt" 2>> "$OUT/$h.err"
        rc=$?
        echo "$(date -u +%FT%TZ) session end rc=$rc" >> "$OUT/$h.err"
        [ "$rc" = 0 ] || [ -e "$DONE" ] || sleep 5
    done
}

pids=()
for h in ${HOSTS//,/ }; do
    sample_host "$h" &
    pids+=($!)
done
echo "$(date -u +%FT%TZ) command start: $*" > "$OUT/command.txt"
"$@"
crc=$?
echo "$(date -u +%FT%TZ) command end rc=$crc" >> "$OUT/command.txt"
: > "$DONE"
for p in "${pids[@]}"; do wait "$p"; done
exit "$crc"
