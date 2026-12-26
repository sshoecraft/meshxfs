# tests/lib/pvepair.sh -- the two hosts a Proxmox pair run works on.  Sourced, after tools/mxfs_lab.sh
# (it uses lab_addr and MXFS_LAB), by tests/pve_pair_failover.sh and scripts/pve_pair_update.sh.
#
# A nested pair is two lab VMs, and lab VMs come from the VM pool: a lap queue with '#@pool 2 <role>'
# (tests/lap_queue.sh; the nested DRBD pairs are the lab file's roles pvedrbda and pvedrbdb) takes them
# for its life and hands them over in MXFS_POOL_NODES, and the pair is those two VMs' addresses.  A pair
# typed by address could name VMs another run holds, so without the pool PVE_PAIR may name only hosts the
# lab file names on an `addr` line and no `role` line lists -- the physical pair pve1/pve2, which are
# hosts, not pool VMs, and the default.  Anything else is refused.
#
# pvepair_resolve <who>: sets PVE_PAIR to "A B", or prints why not and returns 2.
pvepair_resolve() {
    local who=$1 n1 n2 extra a1 a2 a n
    if [ -n "${MXFS_POOL_NODES:-}" ]; then
        IFS=, read -r n1 n2 extra <<<"$MXFS_POOL_NODES"
        [ -n "$n1" ] && [ -n "$n2" ] && [ -z "${extra:-}" ] \
            || { echo "$who: the pool handed [$MXFS_POOL_NODES], not two VMs"; return 2; }
        a1=$(lab_addr "$n1") && a2=$(lab_addr "$n2") \
            || { echo "$who: no address for $n1 or $n2"; return 2; }
        case $a1$a2 in *[!0-9.]*) echo "$who: $n1 or $n2 did not resolve to an IPv4 address ([$a1] [$a2])"; return 2 ;; esac
        if [ -n "${PVE_PAIR:-}" ] && [ "$(echo ${PVE_PAIR//,/ })" != "$a1 $a2" ]; then
            echo "$who: PVE_PAIR=[$PVE_PAIR] is not the pool's pair $n1,$n2 [$a1 $a2]"
            return 2
        fi
        PVE_PAIR="$a1 $a2"
        return 0
    fi
    PVE_PAIR=${PVE_PAIR:-192.168.1.80 192.168.1.81}
    [ -r "$MXFS_LAB" ] || { echo "$who: $MXFS_LAB is missing (see lab/README.md)"; return 2; }
    for a in ${PVE_PAIR//,/ }; do
        n=$(awk -v a="$a" '$1 == "addr" { for (i = 2; i <= NF; i++) { k = index($i, "=");
                if (k && substr($i, k + 1) == a) { print substr($i, 1, k - 1); exit } } }' "$MXFS_LAB")
        [ -n "$n" ] || { echo "$who: PVE_PAIR names $a, which no addr line of $MXFS_LAB names: a host is named there; a lab VM is taken through the VM pool"; return 2; }
        if awk -v n="$n" '$1 == "role" { for (i = 2; i <= NF; i++) { k = index($i, "=");
                if (k && index("," substr($i, k + 1) ",", "," n ",")) f = 1 } } END { exit !f }' "$MXFS_LAB"; then
            echo "$who: PVE_PAIR names $a ($n), a pool VM: take it through the VM pool (a lap queue with '#@pool 2 <role>'), never by address"
            return 2
        fi
    done
    return 0
}
