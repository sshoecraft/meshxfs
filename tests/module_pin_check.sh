#!/bin/bash
# tests/module_pin_check.sh <node>[,<node>...] -- prove that every named node runs the module this
# queue pinned (MXFS_KO), and say whether that differs from the tree's own mxfs.ko.
#
# WHY.  run.sh and every prep deploy MXFS_KO, by default the tree's mxfs.ko, and with four workers on
# one tree any worker's build replaces that file under every other worker's running queue: lapq_ssv2
# lap 8 loaded the build lapq_sgd3's build step made at 17:12:25Z (2026-11-08), not its own.  A queue
# now pins one file (tests/lap_queue.sh: '#@module <path>', MXFS_KO, or its build step's saved copy).
# This reads what each node actually loaded (/sys/module/mxfs/srcversion) against that file.
#
#   RESULT: PASS nodes=<n> pinned=<srcv> tree=<srcv> distinct=<yes|no>   every node runs the pin
#   RESULT: FAIL unpinned                  MXFS_KO is not set (nothing to check against)
#   RESULT: FAIL nodes=<node:srcv,...> ... a node runs another build, or none
# distinct=yes means the pin and the tree's file are different builds, so a PASS also shows the
# nodes did NOT load the tree's file; distinct=no proves only that the nodes run the pin.
# Bound, derived: one ssh per node in parallel (~1 s, capped at 25 s); a queue line bounds it at 60 s.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSH="$REPO/tools/mxfs_sshpass.sh"
NODES=$(tr ',' ' ' <<<"${1:?usage: $0 <node>[,<node>...]}")

[ -n "${MXFS_KO:-}" ] || { echo "RESULT: FAIL unpinned: MXFS_KO is not set"; exit 1; }
pin=$(modinfo -F srcversion "$MXFS_KO" 2>/dev/null)
tree=$(modinfo -F srcversion "$REPO/mxfs.ko" 2>/dev/null)
[ -n "$pin" ] || { echo "RESULT: FAIL MXFS_KO=$MXFS_KO has no srcversion"; exit 1; }
distinct=no; [ "$pin" != "$tree" ] && distinct=yes
echo "  pinned $MXFS_KO srcversion=$pin; tree $REPO/mxfs.ko srcversion=${tree:-none}"

d=$(mktemp -d)
for h in $NODES; do
    ( timeout 25 "$SSH" "$h" "echo loaded=\$(cat /sys/module/mxfs/srcversion 2>/dev/null || echo none)" \
        </dev/null 2>/dev/null | grep -a '^loaded=' | tail -1 | tr -d '\r' > "$d/$h" ) &
done
wait
bad="" all=""
for h in $NODES; do
    sv=$(sed -n 's/^loaded=//p' "$d/$h" 2>/dev/null)
    echo "  $h loaded=${sv:-unread}"
    all="$all,$h:${sv:-unread}"
    [ "$sv" = "$pin" ] || bad="$bad,$h:${sv:-unread}"
done
rm -rf "$d"
if [ -n "$bad" ]; then
    echo "RESULT: FAIL nodes=${bad#,} pinned=$pin tree=${tree:-none}"
    exit 1
fi
echo "RESULT: PASS nodes=$(wc -w <<<"$NODES") pinned=$pin tree=${tree:-none} distinct=$distinct loaded=${all#,}"
