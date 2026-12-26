#!/bin/bash
# Node side (node 1): run mdtest across the nodes under Open MPI, one rank per
# node, over the lock network.  The ssh key between nodes is the benchmark's
# own (/root/.ssh/id_cmpbench).  The public key travels base64-encoded on the
# command line, never through a file on /src (the export squashes root).
#
#   md_mpi.sh keys                          make node 1's key if missing; print PUBKEY <base64>
#   md_mpi.sh trust <base64-pubkey>         add that key to this node's root login
#   md_mpi.sh run <ips-csv> <mdtest args...>

set -u
KEY=/root/.ssh/id_cmpbench
case "${1:-}" in
keys)
    [ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N '' -C cmpbench -f "$KEY" || exit 1
    echo "PUBKEY $(base64 -w0 "$KEY.pub")" ;;
trust)
    pub=$(echo "$2" | base64 -d) || exit 1
    mkdir -p /root/.ssh && chmod 700 /root/.ssh
    touch /root/.ssh/authorized_keys
    grep -qF "$pub" /root/.ssh/authorized_keys || echo "$pub" >> /root/.ssh/authorized_keys
    chmod 600 /root/.ssh/authorized_keys && echo "TRUST_OK" ;;
run)
    ips="$2"; shift 2
    n=$(echo "$ips" | tr ',' '\n' | wc -l)
    net=$(echo "$ips" | cut -d, -f1 | cut -d. -f1-3).0/24
    # Open MPI 5 (the Proxmox pair's Debian) refuses a subnet for
    # oob_tcp_if_include ("invalid value") and, given bare addresses, counts
    # no slots on them; --oversubscribe only lifts that count, one rank per
    # node still.  Open MPI 4 (the test VMs) keeps the arguments it ran with.
    if [ "$(mpirun --version 2>/dev/null | sed -n 's/.*Open MPI) \([0-9]*\).*/\1/p' | head -1)" -ge 5 ] 2>/dev/null; then
        mpiargs=(--oversubscribe --mca btl_tcp_if_include "$net")
    else
        mpiargs=(--mca btl_tcp_if_include "$net" --mca oob_tcp_if_include "$net")
    fi
    echo "MDTEST_CMD mpirun -np $n --host $ips ${mpiargs[*]} /usr/local/bin/mdtest $*"
    mpirun --allow-run-as-root -np "$n" --host "$ips" --map-by node --report-bindings \
        --mca plm_rsh_args "-i $KEY -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR" \
        --mca btl tcp,self "${mpiargs[@]}" \
        /usr/local/bin/mdtest "$@" ;;
*) echo "usage: md_mpi.sh keys|trust|run ..."; exit 2 ;;
esac
