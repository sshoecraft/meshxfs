#!/bin/bash
# tests/netconsole_reach_check.sh <node>[,<node>...] -- prove, before a lap whose evidence is a panic's
# own text, that every named node's kernel log reaches clyde's netconsole listener.
#
# WHY.  A node that panics reboots and its kernel log starts again: the panic text survives only as
# what the node sent out while dying (tools/netconsole_listen.sh says how).  From 2026-10-17 to
# 2026-11-06 the listener's status read "running" while every datagram went to other sockets on the
# port, writing into deleted files, and a lap that lost a node kept only its registers.  The
# listener's own status now catches that; this checks the rest of the path: each node writes a
# marker at KERN_EMERG and the marker must appear in the log.  Level 0 because the guests run with
# console_loglevel 1 (/proc/sys/kernel/printk's first field, printed below): netconsole is a
# console, so it carries only records below that level -- and an oops, which raises the level
# itself (console_verbose) before it prints.  A marker at any other level never travels (lapq_uch2
# line 4, 2026-11-06: a level-4 marker from both nodes, printk=1, missing after 10 s).
#
#   RESULT: PASS nodes=<n> waited_ms=<ms>      every node's marker arrived
#   RESULT: FAIL listener ...                  tools/netconsole_listen.sh status was not 0
#   RESULT: FAIL missing=<nodes> ...           a marker did not arrive within 10 s (each node's
#                                               console level and netconsole target are printed)
# Bound, derived: one ssh per node (~1 s, capped at 25 s, in parallel) + a 10 s wait: ~12 s typical;
# a queue line bounds it at 60 s.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSH="$REPO/tools/mxfs_sshpass.sh"
LOG="/mxfs/evidence/netconsole.log"
NODES=$(tr ',' ' ' <<<"${1:?usage: $0 <node>[,<node>...]}")

st=$("$REPO/tools/netconsole_listen.sh" status 2>&1)
src=$?
echo "$st" | sed 's/^/  | /'
[ "$src" = 0 ] || { echo "RESULT: FAIL listener status rc=$src"; exit 1; }

tag="NCREACH-$(date -u +%Y%m%dT%H%M%SZ)-$RANDOM"
off=$(stat -c %s "$LOG")
t0=$(date +%s%3N)
for h in $NODES; do
    ( timeout 25 "$SSH" "$h" "echo '<0>mxfs-netconsole-reach $tag $h' > /dev/kmsg; echo printk=\$(cut -f1 /proc/sys/kernel/printk) target=\$(dmesg | grep -o 'netconsole: remote IPv4 address [0-9.]*' | tail -1 | awk '{print \$NF}')" \
        </dev/null 2>/dev/null | grep -a '^printk=' | sed "s/^/  $h /" ) &
done
wait
missing=""
for i in $(seq 1 20); do
    missing=""
    for h in $NODES; do
        # the node name ends the marker: unanchored, test1's pattern also matched test10..test19's lines (test2
        # test20-29's, test3 test30-32's), so a missing test1-3 could read as arrived
        tail -c +$((off + 1)) "$LOG" | tr -d '\r' | grep -aqE "mxfs-netconsole-reach $tag $h[[:space:]]*\$" || missing="$missing $h"
    done
    [ -z "$missing" ] && break
    sleep 0.5
done
ms=$(( $(date +%s%3N) - t0 ))
if [ -n "$missing" ]; then
    echo "RESULT: FAIL missing=${missing# } tag=$tag waited_ms=$ms log=$LOG"
    exit 1
fi
echo "RESULT: PASS nodes=$(wc -w <<<"$NODES") tag=$tag waited_ms=$ms log=$LOG"
