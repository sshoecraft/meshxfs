#!/bin/bash
# scripts/rig_unpackage.sh [<node>...] — take the mxfs package off lab nodes, whatever state it was left in.
#
# A run that installs or removes the package (harness/row.sh rig_package, rig_unpackage) and is stopped on the way
# powers its nodes off in the middle of dpkg.  The package is then half configured (dpkg state pF, iF), and every
# later install on that node ends at once with apt's rc 100: a 16-node integrity row was refused that way on
# 2026-12-23 (test10), and all 16 nodes were left so on 2026-12-24.
#
# Nodes: the arguments, else the lap queue's own (MXFS_POOL_NODES).  They are brought up if they are off.
# Prints UNPACKAGED <node> before=<dpkg state> after=<none|state> for each; exit 0 when no node keeps the package.
#
# Bound: power-up 120 + removal 120 (measured 10 s on test10: dkms remove, depmod) = 240 s, all nodes at once.
set -u
cd "$(dirname "$0")/.." || exit 2
if [ $# -gt 0 ]; then NODES=("$@"); else IFS=, read -r -a NODES <<<"${MXFS_POOL_NODES:-}"; fi
[ "${#NODES[@]}" -ge 1 ] && [ -n "${NODES[0]}" ] || { echo "usage: rig_unpackage.sh <node>... (or MXFS_POOL_NODES)" >&2; exit 2; }
timeout 125 tools/vm_pool.sh up "${NODES[@]}" || { echo "RESULT: INVALID nodes did not come up"; exit 3; }
OUT=$(mktemp -d) || exit 2
trap 'rm -rf -- "$OUT"' EXIT
pids=()
for n in "${NODES[@]}"; do
    (
        a=$(tools/mxfs_lab.sh addr "$n") || { echo "UNPACKAGED $n no address"; exit 1; }
        timeout 120 tools/mxfs_sshpass.sh "$a" '
            st() { dpkg-query -W -f="\${db:Status-Abbrev}" mxfs 2>/dev/null | tr -d " " | grep . || echo none; }
            b=$(st); umount -a -t mxfs 2>/dev/null; modprobe -r mxfs 2>/dev/null
            [ "$b" = none ] || DEBIAN_FRONTEND=noninteractive dpkg --force-remove-reinstreq -P mxfs > /tmp/rig_unpackage.log 2>&1
            [ "$(st)" = none ] || tail -3 /tmp/rig_unpackage.log
            echo "STATE before=$b after=$(st)"' < /dev/null 2>&1 | grep -vE '^Warning|^Unauthorized|^If you|^$' > "$OUT/$n"
        s=$(sed -n 's/^STATE //p' "$OUT/$n")
        echo "UNPACKAGED $n ${s:-no answer}"
        case $s in *after=none) ;; *) grep -v '^STATE' "$OUT/$n" | sed "s/^/  $n /"; exit 1 ;; esac
    ) &
    pids+=($!)
done
bad=0
for p in "${pids[@]}"; do wait "$p" || bad=$((bad + 1)); done
[ "$bad" = 0 ] && { echo "RESULT: PASS ${#NODES[@]} node(s) without the package"; exit 0; }
echo "RESULT: FAIL $bad of ${#NODES[@]} node(s) keep the package or did not answer"; exit 1
