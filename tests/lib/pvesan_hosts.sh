# tests/lib/pvesan_hosts.sh — the nested Proxmox VE SAN cluster's hosts, taken from the VM pool.
#
# The SAN cluster is three nested Proxmox VE 9 VMs used whole (role pvesan in the lab file).  A
# lap queue takes them for its life with '#@pool 3 pvesan' (tests/lap_queue.sh) and hands them
# over in MXFS_NODE_LIST; the scripts that drive the cluster name no VM themselves, so they cannot
# disagree with the pool about which VMs another run holds.
#
# Sourced from the tree root (it runs tools/mxfs_lab.sh), then:
#   pvesan_hosts <what>   sets VMS (the VM names, space-separated, in the pool's order) and HOSTS
#                         (each one's address from the lab file, in the same order); prints why
#                         and returns 1 when there are no pool nodes, a node has no address, or
#                         the pool handed other than three
pvesan_hosts() {
    local what=$1 v a
    VMS="" HOSTS=""
    [ -n "${MXFS_NODE_LIST:-}" ] || {
        echo "$what: no pool nodes: run it from a lap queue with '#@pool 3 pvesan' (tests/lap_queue.sh)"
        return 1
    }
    for v in ${MXFS_NODE_LIST//,/ }; do
        a=$(tools/mxfs_lab.sh addr "$v" 2>/dev/null)
        [ -n "$a" ] || { echo "$what: the lab file has no address for $v"; return 1; }
        VMS="${VMS:+$VMS }$v"
        HOSTS="${HOSTS:+$HOSTS }$a"
    done
    [ "$(wc -w <<<"$VMS")" = 3 ] || {
        echo "$what: the pool handed [$MXFS_NODE_LIST], not the SAN cluster's three hosts"
        return 1
    }
}
