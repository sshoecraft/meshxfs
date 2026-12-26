#!/bin/bash
# drbd_runfence_probe.sh -- what THE DRBD RUN FENCE (tools/mxfs_offline.h) reads from the rig's DRBD pair,
# printed from both nodes before a verification lap relies on it: whether nft is installed (the fence's
# block), 'drbdadm dump <res>' (the endpoints the block names, parsed by mxfs_off_drbd_endpoints), 'drbdadm
# get-gi <res>' (the generation identifiers the final check compares, parsed by mxfs_off_drbd_gi), the
# /proc/drbd minor and statistics lines (the nr: counter mxfs_off_drbd_fence_ours compares), and whether a
# run-fence record or table is left on either node.
#
# Env: MXFS_GROUP (default g2), RES (default mxfs).  Read-only: nothing on the nodes is changed.
# RESULT: PASS when every node answered each probe (the values are printed for the reader: what they must
# be is the lap's to grade), FAIL naming the node and probe that gave nothing.
# Bound: 6 remote reads a node at ~1.5 s, two nodes: ~20 s; 60 s.
# Exit: 0 PASS, 1 FAIL, 2 ABORT.
set -u
cd "$(dirname "$0")/.." || exit 2
. tests/lib/rig.sh
read -r -a PAIR <<<"$(tools/mxfs_lab.sh group "${MXFS_GROUP:-g2}")"
[ "${#PAIR[@]}" = 2 ] || { echo "RESULT: ABORT group ${MXFS_GROUP:-g2} is not a pair"; exit 2; }
RES=${RES:-mxfs}
bad=""
for n in "${PAIR[@]}"; do
    echo "=== $n ==="
    v=$(rs 10 "$n" "command -v nft && nft --version"); echo "  NFT: ${v:-<none>}" | tr '\n' ' '; echo
    [ -n "$v" ] || bad="$bad $n:nft"
    v=$(rs 10 "$n" "hostname; uname -n"); echo "  HOSTNAME/NODENAME: $(echo "$v" | tr '\n' ' ')"
    v=$(rs 10 "$n" "drbdadm dump $RES 2>&1")
    echo "  DUMP:"; echo "$v" | sed 's/^/    | /'
    echo "$v" | grep -q 'address' || bad="$bad $n:dump"
    v=$(rs 10 "$n" "drbdadm get-gi $RES 2>&1"); echo "  GET-GI: ${v:-<none>}"
    [ -n "$v" ] || bad="$bad $n:get-gi"
    v=$(rs 10 "$n" "cat /proc/drbd"); echo "  PROC-DRBD:"; echo "$v" | sed 's/^/    | /'
    echo "$v" | grep -q 'nr:' || bad="$bad $n:proc-drbd"
    v=$(rs 10 "$n" "ls -la /var/lib/mxfs/drbd-runfence.* 2>&1; nft list tables 2>&1 | grep -c mxfs_runfence")
    echo "  LEFTOVERS: $(echo "$v" | tr '\n' ' ')"
done
if [ -z "$bad" ]; then echo "RESULT: PASS nodes=${PAIR[*]}"; exit 0; fi
echo "RESULT: FAIL gave-nothing=[${bad# }]"
exit 1
