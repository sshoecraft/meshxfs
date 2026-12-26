#!/bin/bash
# netconsole_listen.sh — capture the test nodes' kernel log on clyde.
#
# WHY.  A node that panics reboots, and a rebooted node's dmesg starts at the
# new boot: the panic text is gone before anything can read it.  systemd-pstore
# recovers it only when the guest actually has a pstore backend, and a libvirt
# guest with the default machine type does not always.  So the only reliable
# record of a guest panic on this rig is the one the guest sends OUT while it
# is dying.
#
# Every test node is already configured to netconsole to clyde:
#
#     netpoll: netconsole: remote IPv4 address 192.168.120.1
#     netpoll: netconsole: remote port 6666
#
# Nothing has ever listened on that port, so every one of those datagrams has
# been discarded.  A panic that arrived while nobody was listening reads
# exactly like a node that "just rebooted" -- which is how the 2026-09-10
# mount-time reboot of test1 was first written down.
#
# This listener is deliberately dumb: it appends whatever arrives, with a
# receive timestamp, and never parses.  Kernel messages arriving mid-panic are
# the last thing that should be filtered by anything clever.
#
# Usage:
#   tools/netconsole_listen.sh start [logfile]   background, writes a pidfile
#   tools/netconsole_listen.sh stop
#   tools/netconsole_listen.sh status
#   tools/netconsole_listen.sh tail [n]
#
# The log lands in /mxfs/evidence/netconsole.log by default and is APPENDED to,
# never truncated: an old capture is evidence too.
#
# MXFS_NETCONSOLE_PORT picks another port, so hosts outside the rig (the
# physical Proxmox pair, tools/pve_netconsole.sh) each get a listener and a log
# of their own beside the rig's; each port keeps its own pidfile.
#
# ONE socket per port, and status proves it.  From 2026-10-17 to 2026-11-06
# every guest panic sent here was lost while status said "running": eight
# listeners started from other clones of the tree (since deleted) held UDP 6666
# beside this one, all bound with reuseaddr, and the kernel hands a unicast
# datagram to ONE of the sockets sharing a port, so whichever bound last got
# everything and wrote it into its own clone's netconsole.log -- a deleted file.
# This tree's own listener wrote to a deleted inode too: the evidence directory
# had moved under it, and a running process keeps the file it opened.  So the
# listener binds WITHOUT reuseaddr (a second one fails to bind instead of
# silently splitting the stream), start checks its pid is the port's only
# socket, and status reports LOST, exit 3, when the port has any other socket
# or the listener's output is not the log file at this path.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
PORT=${MXFS_NETCONSOLE_PORT:-6666}
LOG=${2:-/mxfs/evidence/netconsole.log}
if [ "$PORT" = 6666 ]; then
    PIDFILE=/mxfs/evidence/.netconsole.pid
else
    PIDFILE=/mxfs/evidence/.netconsole.$PORT.pid
fi

have() { command -v "$1" >/dev/null 2>&1; }

port_pids() {  # every pid holding a UDP socket on $PORT, one per line
    ss -Hulpn "sport = :$PORT" 2>/dev/null | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u
}

# Is <pid> the only socket on $PORT, writing to the log at $LOG?  Prints the
# reasons it is not; returns 0 when it is.  Reads /proc/<pid>/fd/1 (a symlink),
# never /proc/<pid>/cmdline.
listener_sound() {
    local pid=$1 bad=0 out want others
    out=$(readlink "/proc/$pid/fd/1" 2>/dev/null)
    want=$(readlink -f "$LOG" 2>/dev/null)
    if [ -z "$out" ] || [ "$out" != "$want" ]; then
        echo "LOST: pid=$pid writes to '${out:-?}', not the log '$want' (a deleted or moved file keeps nothing readable here)"
        bad=1
    fi
    others=$(port_pids | grep -v -x "$pid" | tr '\n' ' ')
    if [ -n "$others" ]; then
        echo "LOST: other sockets hold UDP $PORT (pids ${others% }); a datagram reaches only one socket on a port"
        bad=1
    fi
    if ! port_pids | grep -q -x "$pid"; then
        echo "LOST: pid=$pid holds no UDP $PORT socket"
        bad=1
    fi
    return $bad
}

start() {
    mkdir -p "$(dirname "$LOG")"
    if [ -f "$PIDFILE" ]; then
        pid=$(cat "$PIDFILE" 2>/dev/null)
        # /proc/<pid>/comm is safe to read on this host; /proc/<pid>/cmdline
        # is not (reading it takes that task's mmap_lock, and one task wedged
        # holding its own has hung every reader on this box before now).
        if [ -n "${pid:-}" ] && [ -r "/proc/$pid/comm" ]; then
            echo "already running pid=$pid log=$LOG"
            return 0
        fi
    fi
    # The listener outlives whoever starts it, so it must not keep anything
    # of theirs open.  Started by run.sh's prep it inherited run.sh's rig lock
    # (fd 9 on /tmp/mxfs_run.lock) and held it from PPID 1 after the run
    # ended: the next run's lock then found a holder that was not a run.
    local fd
    for fd in /proc/$$/fd/*; do
        fd=${fd##*/}
        [ "$fd" -gt 2 ] 2>/dev/null && eval "exec $fd>&-" 2>/dev/null
    done
    local held
    held=$(port_pids | tr '\n' ' ')
    if [ -n "$held" ]; then
        echo "FAIL UDP $PORT is already held by pids ${held% } -- stop them first (a second socket on the port takes datagrams away from the first)"
        return 2
    fi
    if have socat; then
        nohup socat -u UDP-RECV:"$PORT" - >> "$LOG" 2>&1 &
    elif have ncat; then
        nohup ncat -u -l -k -p "$PORT" >> "$LOG" 2>&1 &
    elif have nc; then
        nohup nc -u -l -k -p "$PORT" >> "$LOG" 2>&1 &
    else
        echo "FAIL no socat, ncat or nc on this host — cannot listen on UDP $PORT"
        return 2
    fi
    echo $! > "$PIDFILE"
    echo "-- listener started $(date -u +%FT%TZ) --" >> "$LOG"
    # the bind happens after the fork: give it a moment, then prove it
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        port_pids | grep -q -x "$(cat "$PIDFILE")" && break
        sleep 0.2
    done
    if ! listener_sound "$(cat "$PIDFILE")"; then
        echo "FAIL listener pid=$(cat "$PIDFILE") is not the sole socket on UDP $PORT writing $LOG"
        return 2
    fi
    echo "started pid=$(cat "$PIDFILE") port=$PORT log=$LOG"
}

stop() {
    [ -f "$PIDFILE" ] || { echo "not running (no pidfile)"; return 0; }
    pid=$(cat "$PIDFILE")
    [ -n "${pid:-}" ] && kill "$pid" 2>/dev/null
    rm -f "$PIDFILE"
    echo "stopped pid=$pid"
}

status() {
    if [ -f "$PIDFILE" ]; then
        pid=$(cat "$PIDFILE" 2>/dev/null)
        if [ -n "${pid:-}" ] && [ -r "/proc/$pid/comm" ]; then
            echo "running pid=$pid comm=$(cat "/proc/$pid/comm") port=$PORT log=$LOG"
            echo "log bytes: $(wc -c < "$LOG" 2>/dev/null || echo 0)"
            listener_sound "$pid" || return 3
            return 0
        fi
    fi
    echo "not running (port $PORT unlistened — guest panics are being discarded)"
    local held
    held=$(port_pids | tr '\n' ' ')
    [ -n "$held" ] && echo "LOST: UDP $PORT is held by pids ${held% }, none of them this listener"
    return 1
}

case "${1:-status}" in
    start)  start ;;
    stop)   stop ;;
    status) status ;;
    tail)   tail -n "${2:-60}" "$LOG" ;;
    *)      echo "usage: $0 start|stop|status|tail"; exit 2 ;;
esac
