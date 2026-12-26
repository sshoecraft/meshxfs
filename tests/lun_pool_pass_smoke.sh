#!/bin/bash
# tests/lun_pool_pass_smoke.sh -- tools/lun_pool.sh's pass attachment (alloc --paths pass) bound and released on the
# pool nodes a '#@pool' lap queue holds (MXFS_NODE_LIST), checking each step's end state.  No filesystem, no I/O
# beyond the SCSI identity reads.
#
#   bind     alloc --paths pass --owner <this script>: the POOL_LUN line, dev=/dev/sda, a wwid
#   host     one SCST target <pool target>-<node> per node, enabled, LUN 0 in its 'pass' group naming this host's
#            initiator; a loopback session to each; the host disk's WWID = the line's
#   vm       each node's VM carries the disk live and in its definition (source dev = that host disk)
#   guest    each guest's /dev/sda has the line's WWID, and the guest has no iSCSI session of its own
#   release  free --owner: every target gone, no loopback session left, no VM (live or defined) names the disk,
#            the LUN free
# RESULT: PASS | FAIL <what>.  Bound: bind ~30 s + release ~20 s + checks ~20 s = ~70 s; the caller bounds it at 2x.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSHP="$REPO/tools/mxfs_sshpass.sh"
NL=${MXFS_NODE_LIST:?MXFS_NODE_LIST: the pool nodes, from a lap queue with #@pool N (tests/lap_queue.sh)}
read -r -a NODES <<<"$(tr ',' ' ' <<<"$NL")"
VIRSH="virsh -c qemu:///system"
T=/sys/kernel/scst_tgt/targets/iscsi
bad=""
say() { echo "[$(date -u +%H:%M:%S)] $*"; }
on() { timeout "${3:-30}" "$SSHP" "$1" "$2" </dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'; }

say "nodes=[${NODES[*]}]"
line=$("$REPO/tools/lun_pool.sh" alloc --owner $$ --paths pass --what "tests/lun_pool_pass_smoke.sh" "${NODES[@]}" 2>&1)
say "alloc: $(tail -1 <<<"$line")"
pl=$(grep -a '^POOL_LUN' <<<"$line" | tail -1)
[ -n "$pl" ] || { say "RESULT: FAIL bind: $(tail -3 <<<"$line" | tr '\n' ' ')"; exit 1; }
field() { sed -n "s/.* $1=\([^ ]*\).*/\1/p" <<<"$pl"; }
id=$(field id); dev=$(field dev); wwid=$(field wwid); tgt=$(field target)
[ "$dev" = /dev/sda ] || bad="$bad dev=$dev"
[ -n "$wwid" ] || bad="$bad no-wwid"
hini=$(sudo cat /etc/iscsi/initiatorname.iscsi | sed -n 's/^InitiatorName=//p')
for n in "${NODES[@]}"; do
    pt="$tgt-$n"
    hd="/dev/disk/by-path/ip-127.0.0.1:3260-iscsi-$pt-lun-0"
    [ "$(cat "$T/$pt/enabled" 2>/dev/null)" = 1 ] || bad="$bad $n(target $pt not enabled)"
    [ -d "$T/$pt/ini_groups/pass/luns/0" ] || bad="$bad $n(no LUN 0 in $pt's pass group)"
    [ -e "$T/$pt/ini_groups/pass/initiators/$hini" ] || bad="$bad $n($pt's group lacks $hini)"
    [ -d "$T/$pt/luns/0" ] && bad="$bad $n($pt has a default LUN)"
    [ -e "$hd" ] || bad="$bad $n(no host disk)"
    hw=$(tr -d ' ' < "/sys/block/$(basename "$(readlink -f "$hd")")/device/wwid" 2>/dev/null)
    [ "$hw" = "$wwid" ] || bad="$bad $n(host wwid $hw)"
    $VIRSH dumpxml "$n" 2>/dev/null | grep -q "source dev='$hd'" || bad="$bad $n(not live in VM)"
    $VIRSH dumpxml "$n" --inactive 2>/dev/null | grep -q "source dev='$hd'" || bad="$bad $n(not in definition)"
    g=$(on "$n" "echo GW=\$(tr -d ' ' < /sys/block/sda/device/wwid 2>/dev/null) SESS=\$(iscsiadm -m session 2>/dev/null | grep -c iqn) HOLD=\$(ls /sys/block/sda/holders 2>/dev/null | wc -l)")
    gw=$(sed -n 's/.*GW=\([^ ]*\).*/\1/p' <<<"$g"); gs=$(sed -n 's/.*SESS=\([0-9]*\).*/\1/p' <<<"$g")
    gh=$(sed -n 's/.*HOLD=\([0-9]*\).*/\1/p' <<<"$g")
    [ "$gw" = "$wwid" ] || bad="$bad $n(guest sda wwid '$gw')"
    [ "${gs:-x}" = 0 ] || bad="$bad $n(guest iSCSI sessions ${gs:-?})"
    # nothing (a multipath map, say) may hold the passed disk: the prep formats sda itself
    [ "${gh:-x}" = 0 ] || bad="$bad $n(guest sda held by ${gh:-?} device(s))"
    say "BOUND $n target=$pt host_disk=$(readlink -f "$hd") guest_sda_wwid=$gw guest_sessions=${gs:-?} guest_sda_holders=${gh:-?}"
done
rel=$("$REPO/tools/lun_pool.sh" free --owner $$ 2>&1); rrc=$?
say "free rc=$rrc: $(tail -1 <<<"$rel")"
[ "$rrc" = 0 ] || bad="$bad free-rc=$rrc"
for n in "${NODES[@]}"; do
    pt="$tgt-$n"; hd="/dev/disk/by-path/ip-127.0.0.1:3260-iscsi-$pt-lun-0"
    [ -d "$T/$pt" ] && bad="$bad $n(target $pt left)"
    sudo iscsiadm -m session 2>/dev/null | grep -q "$pt" && bad="$bad $n(host session left)"
    $VIRSH dumpxml "$n" 2>/dev/null | grep -q "source dev='$hd'" && bad="$bad $n(still live in VM)"
    $VIRSH dumpxml "$n" --inactive 2>/dev/null | grep -q "source dev='$hd'" && bad="$bad $n(still in definition)"
done
"$REPO/tools/lun_pool.sh" status 2>/dev/null | awk -v l="lun$id" '$1 == l {print "STATUS " $0}'
"$REPO/tools/lun_pool.sh" status 2>/dev/null | awk -v l="lun$id" '$1 == l && $5 != "free" {exit 1}' || bad="$bad lun$id-not-free"
if [ -z "$bad" ]; then say "RESULT: PASS lun$id wwid=$wwid nodes=[${NODES[*]}]"; exit 0; fi
say "RESULT: FAIL$bad"
exit 1
