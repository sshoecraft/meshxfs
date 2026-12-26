#!/bin/bash
# Node side of the kernel-tree workloads.  Each timed action waits for a
# shared start time so all nodes begin together, then prints one line:
#   TREE op=<op> host=<h> s=<seconds> [files=<n>]
#
# untar and rm are timed until their work is durable (a syncfs of the filesystem ends the
# span): without it the time is partly how much the node's page cache absorbed, which depends
# on its memory and its writeback timing, not on the filesystem.
#
#   tree.sh untar <tar> <dir> <start-epoch>
#   tree.sh rm    <dir> <start-epoch>
#   tree.sh count <dir>
#   tree.sh find  <dir> <start-epoch>
#   tree.sh ls    <dir> <start-epoch>          ls -lR

set -u
H=$(hostname -s)
now() { date +%s.%N; }
# snap <dir>: what the node's filesystem device has done (reads, writes completed) and, on
# GFS2, the DLM requests it has made per lock type (sbstats, summed over CPUs).  An op's line
# carries the difference across it, so two runs of one step can be compared by what they did.
snap() {
    local d f
    d=$(basename "$(readlink -f "$(findmnt -no SOURCE -T "$1")")")
    awk -v d="$d" '$3 == d {printf "%s %s %s ", $4, $8, $7}' /proc/diskstats
    f=$(ls /sys/kernel/debug/gfs2/*/sbstats 2>/dev/null | head -1)
    if [ -n "$f" ]; then
        awk '$2 == "dlm:" && ($1 == "inode" || $1 == "rgrp" || $1 == "iopen") {s = 0; for (i = 3; i <= NF; i++) s += $i; printf "%s ", s}' "$f"
    fi
    echo
}
# delta <before> <after>: "reads=.. writes=.. read_us=.. [dlm_inode=.. dlm_rgrp=.. dlm_iopen=..]"
# read_us is the node's mean device read latency across the op (its kernel's read_ms over reads).
delta() {
    awk -v a="$1" -v b="$2" 'BEGIN { n = split(a, x, " "); split(b, y, " ")
        split("reads writes read_ms dlm_inode dlm_rgrp dlm_iopen", k, " ")
        for (i = 1; i <= n; i++) {
            if (k[i] == "read_ms") { r = y[1] - x[1]; printf "read_us=%.1f ", r ? (y[i] - x[i]) * 1000 / r : 0 }
            else printf "%s=%d ", k[i], y[i] - x[i] } }'
}
wait_for() { local d; d=$(awk -v a="$1" -v b="$(now)" 'BEGIN{printf "%.3f", a - b}'); [ "${d:0:1}" = - ] || sleep "$d"; }
el() { awk -v a="$(now)" -v b="$1" 'BEGIN{printf "%.3f", a - b}'; }

case "${1:-}" in
untar)
    tar="$2"; dir="$3"; mkdir -p "$dir" || exit 1
    s0=$(snap "$dir"); wait_for "$4"; t=$(now)
    tar --zstd -xf "$tar" -C "$dir" || { echo "TREE_FAIL untar rc=$?"; exit 1; }
    sync -f "$dir" || { echo "TREE_FAIL untar syncfs rc=$?"; exit 1; }
    e=$(el "$t"); t1=$(now)
    echo "TREE op=untar host=$H s=$e t0=$t t1=$t1 $(delta "$s0" "$(snap "$dir")")" ;;
rm)
    dir="$2"; parent=$(dirname "$dir"); s0=$(snap "$parent"); wait_for "$3"
    # the shell's own /proc stat, read without forking: fields 16/17 are its waited-for
    # children's user/system ticks, so the difference is the rm and sync processes' own CPU
    c0=$(grep '^cpu[0-9]' /proc/stat); read -r -a k0 < /proc/$$/stat; t=$(now)
    rm -rf "$dir" || { echo "TREE_FAIL rm rc=$?"; exit 1; }
    [ -e "$dir" ] && { echo "TREE_FAIL rm left $dir"; exit 1; }
    sync -f "$parent" || { echo "TREE_FAIL rm syncfs rc=$?"; exit 1; }
    e=$(el "$t"); t1=$(now); read -r -a k1 < /proc/$$/stat; c1=$(grep '^cpu[0-9]' /proc/stat)
    hz=$(getconf CLK_TCK)
    own="user=$(( (k1[15] - k0[15]) * 100 / hz ))cs sys=$(( (k1[16] - k0[16]) * 100 / hz ))cs"
    # each vCPU's busy share while it ran (all but idle and iowait), split into user, system and
    # softirq: /proc/stat cpuN user nice system idle iowait irq softirq steal ...
    cpus=$(paste -d' ' <(echo "$c0") <(echo "$c1") | awk '{
        n = 9; tot = 0; for (i = 2; i <= n; i++) tot += $(i + 11) - $i
        idle = ($16 - $5) + ($17 - $6)
        if (tot > 0) printf "%s=%.0f%%(u%.0f,s%.0f,si%.0f) ", $1, 100 * (tot - idle) / tot, 100 * ($13 - $2) / tot, 100 * ($15 - $4) / tot, 100 * ($19 - $8) / tot }')
    echo "TREE op=rm host=$H s=$e t0=$t t1=$t1 $(delta "$s0" "$(snap "$parent")") $own $cpus" ;;
# count is read from a node other than the tree's writer (wl/tree.sh), so it is a cross-node read
# of the whole tree: its time and every error find printed (a stale handle, an I/O error) are kept
# with the count, since a short count, a failed one and a slow one must be told apart.
# find runs in the background so the caller's timeout reaches the TERM trap at once: a count
# killed at its bound then still prints the files found so far, its time and find's errors, with
# killed=1.  Run in the foreground it printed nothing when killed, so whether a killed count had
# also met errors could not be read (lapq_trc1, 2026-11-05: both counts killed at 90 s, empty).
count)
    t=$(now); ef=$(mktemp); of=$(mktemp)
    find "$2" -type f > "$of" 2> "$ef" &
    fp=$!
    trap 'kill $fp 2>/dev/null; wait $fp 2>/dev/null
          echo "TREE op=count host=$H s=$(el "$t") files=$(wc -l < "$of") errors=$(wc -l < "$ef") killed=1"
          head -3 "$ef" | sed "s/^/COUNT_ERROR /"; rm -f "$ef" "$of"; exit 124' TERM
    wait $fp
    trap - TERM
    e=$(el "$t")
    echo "TREE op=count host=$H s=$e files=$(wc -l < "$of") errors=$(wc -l < "$ef")"
    head -3 "$ef" | sed 's/^/COUNT_ERROR /'; rm -f "$ef" "$of" ;;
# find and ls are separate phases, each started on every node together: run back to back, one
# node's ls overlapped another's find by however far ahead it got.  t0/t1 are the node's wall
# clock at the phase's start and end, so any overlap can be read from the output.  Each line
# carries the device reads and their mean latency across the walk, taken outside its timing: a
# cold walk is a chain of reads, so two runs that differ either read a different amount or waited
# longer for each read.
find)
    dir="$2"; s0=$(snap "$dir"); wait_for "$3"; t=$(now)
    f=$(find "$dir" -type f | wc -l)
    e=$(el "$t"); t1=$(now)
    echo "TREE op=find host=$H s=$e files=$f t0=$t t1=$t1 $(delta "$s0" "$(snap "$dir")")" ;;
ls)
    dir="$2"; s0=$(snap "$dir"); wait_for "$3"; t=$(now)
    l=$(ls -lR "$dir" | grep -c '^-')
    e=$(el "$t"); t1=$(now)
    echo "TREE op=ls host=$H s=$e files=$l t0=$t t1=$t1 $(delta "$s0" "$(snap "$dir")")" ;;
*) echo "usage: tree.sh untar|rm|count|find|ls ..."; exit 2 ;;
esac
