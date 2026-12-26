#!/bin/bash
# oops_count.sh — count kernel oopses in a captured kernel log (serial console, netconsole
# window, dmesg or journal), one per event, from any of the lines an oops prints.
#
# A grader that counted oopses by 'BUG:' lines alone printed oops=0 for a node that crashed:
# lapq_dsl1 lap 1 (dslc1) graded test2 oops=0 while test2 had oopsed in lvm (pid 7192), because
# its serial console, busy printing a shutdown beside the oops, never carried the 'BUG:' line;
# 'Oops: 0000 [#1]', 'PID: 7192 Comm: lvm', 'RIP: 0010:__drbd_change_sync' and 'Kernel panic'
# did reach it.  A console or netconsole capture can lose any single line of a splat, so no one
# line may be required.
#
# Marker lines, grouped into events:
#   oops      'BUG:', 'kernel BUG at', 'Oops:', 'invalid opcode:', 'general protection fault',
#             'Kernel panic', and a kernel-mode 'RIP: 0010:' (the faulting instruction)
#   context   'PID: <n> Comm:', 'Call Trace', any 'RIP:'
#   not-oops  headers of splats that are not oopses and print the same context lines:
#             'WARNING:' (WARN_ON), 'blocked for more than' / 'task:<name> state:' (hung task,
#             sysrq-w), 'sysrq: ', 'NMI backtrace for cpu', RCU stall reports
# Marker lines belong to the same event while their printk timestamps are within 3 s of the
# previous marker's (or, on lines without a timestamp, within 150 lines of it); a timestamp
# that goes backwards (a reboot) or an 'Oops: ... [#N]' with a different N starts a new event.
#
# An event is an oops when it holds an oops marker, unless the only oops marker is the kernel
# RIP and the event carries a not-oops header (a WARN_ON or an NMI backtrace prints RIP: 0010).
# An event of context lines alone, with no header, is a stack dump: MXFS itself calls
# dump_stack() at several diagnostic sites, which prints 'PID: <n> Comm:' and 'Call Trace'
# exactly as an oops does, but no oops marker; it is counted apart, never as an oops.
#
# /mxfs/evidence/netconsole.log interleaves every node's lines with no host tag: two nodes'
# splats printed together can split into more events than oopses (timestamps jump between
# the nodes' uptimes), or merge into one when the uptimes agree within 3 s.  The count of
# such a window is exact only at zero: zero means no oops line of any node reached it.
#
# Use:
#   . tests/lib/oops_count.sh
#   n=$(oops_events FILE...)       oopses, summed over the files (each file graded on its own)
#   oops_census FILE...            prints 'oops=<n> warn=<n> stack=<n>'
#   tests/lib/oops_count.sh FILE...   same as oops_census
# A missing or unreadable file counts nothing and is reported on stderr.

oops_census() {
    local f o=0 w=0 s=0 line
    for f in "$@"; do
        if [ ! -r "$f" ]; then
            echo "oops_count: cannot read $f" >&2
            continue
        fi
        line=$(tr -d '\r' < "$f" | LC_ALL=C awk '
            function flush() {
                if (!open) return
                if (hard || (krip && !hdr)) o++
                else if (hdr) w++
                else s++
                open = 0; hard = 0; krip = 0; hdr = 0; onum = ""
            }
            BEGIN { o = 0; w = 0; s = 0; open = 0; lastts = ""; lastnr = 0 }
            {
                ish = ($0 ~ /BUG:|kernel BUG at|Oops:|invalid opcode:|general protection fault|Kernel panic/)
                isk = ($0 ~ /RIP: 0010:/)
                isc = ($0 ~ /PID: [0-9]+ Comm:|Call Trace|RIP: /)
                isn = ($0 ~ /WARNING:|blocked for more than|task:[^ ]+ +state:|sysrq: |NMI backtrace for cpu|rcu: INFO: rcu_|self-detected stall/)
                if (!(ish || isk || isc || isn)) next
                ts = ""
                if (match($0, /\[ *[0-9]+\.[0-9]+\]/)) {
                    ts = substr($0, RSTART + 1, RLENGTH - 2); gsub(/ /, "", ts); ts += 0
                }
                num = ""
                if (match($0, /Oops:.*\[#[0-9]+\]/)) {
                    num = substr($0, RSTART, RLENGTH); sub(/.*\[#/, "", num); sub(/\]/, "", num)
                }
                same = 0
                if (open) {
                    if (ts != "" && lastts != "") same = (ts >= lastts && ts - lastts <= 3)
                    else same = (NR - lastnr <= 150)
                    if (same && num != "" && onum != "" && num != onum) same = 0
                }
                if (!same) { flush(); open = 1 }
                if (num != "") onum = num
                if (ish) hard = 1
                if (isk) krip = 1
                if (isn) hdr = 1
                if (ts != "") lastts = ts
                lastnr = NR
            }
            END { flush(); printf "%d %d %d\n", o, w, s }')
        o=$((o + ${line%% *})); line=${line#* }
        w=$((w + ${line%% *})); s=$((s + ${line#* }))
    done
    echo "oops=$o warn=$w stack=$s"
}

oops_events() {
    local c
    c=$(oops_census "$@")
    c=${c#oops=}
    echo "${c%% *}"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    [ $# -ge 1 ] || { echo "usage: $0 FILE..." >&2; exit 2; }
    oops_census "$@"
fi
