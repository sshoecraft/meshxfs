#!/bin/bash
# pve_san_rejoin.sh — put a Proxmox SAN cluster (pve9-5/6/7 by default) back
# to whole between path rows: both storage networks up on every host, a mount
# that no longer answers a readdir within 10 s unmounted (a shut-down
# filesystem answers EIO, a suspended one does not answer), every host back on
# both of its paths, then scripts/pve_mxfs_san_disk.sh join mounts the volume
# again on every host that lacks it, and the target must hold every host's key
# on both paths.  A path row that shut one host down leaves the next row's start
# gate short of registrations (v134k617: 4 of 6 after path_fabric), so a batch
# of rows on the same hosts needs this between them.  It never formats.
#
# Paths.  A path whose SCSI device the midlayer set offline stays offline after
# its link comes back: no session login clears that state, so putting the cable
# back is not enough.  Until this read them, rejoins passed hosts left on one
# path, and the rows after them failed their start gates having measured
# nothing.  Each host's paths are read the way a row's start gate reads them
# (tests/mpath/pathstate.sh, sent to the host on stdin, so the host needs no
# /src): a host with fewer than 2 usable paths (dm=active chk=ready) after
# PATH_WAIT_S, or a target holding fewer than 2 keys per host after the join,
# gets tests/pve_san_relogin.sh (every host unmounted, logged out, logged in
# again and joined).  The paths and keys are then read again, and a cluster
# still short is REJOIN_FAIL.  The relogin serves pve9-5/6/7 only (its own
# host list); on any other set of hosts a shortfall is REJOIN_FAIL at once.
#
# Usage: tests/pve_san_rejoin.sh [<node>...]   (default pve9-5 pve9-6 pve9-7)
# Env:   MNT          mount point (default /mnt/mxfssan)
#        SAN_DEV      the volume's device on every host (default the suite's
#                     multipath map, as scripts/pve_full_suite.sh)
#        PATH_WAIT_S  how long a host may take to show 2 usable paths after
#                     its links are up (default 60, a row's wait_usable bound)
#        MXFS_MPATH_TMO  handed to tests/pve_san_relogin.sh when that runs
#        PATH_CHECK   1 (default) as above; 0 is the program before the paths
#                     and keys were read (links up, unmount, join, 'REJOIN
#                     rc=<n>'), kept as the control for a lap that measures it
# Prints REJOIN lines (each host's PATH and PATHS lines among them) and ends
# with REJOIN_OK or REJOIN_FAIL <why>.  Exit 0 / 1; 2 for a lab-file error.
# Bounds: each link write is scripts/san_net.sh's own; each host's check and
# unmount 150 s (a 10 s readdir, then a 120 s umount), hosts one after
# another; each host's path read 30 s, repeated for up to PATH_WAIT_S; join's
# own 400 s; the key read 30 s; at most one relogin (its own 1860 s), then the
# path and key reads again.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO" || exit 2
. tools/mxfs_lab.sh
# the hosts named on the command line, else the pool's from the lap queue's '#@pool 3 pvesan'
# (MXFS_NODE_LIST); never a list of its own
NODES=${*:-${MXFS_NODE_LIST//,/ }}
[ -n "${NODES// /}" ] || { echo "REJOIN_FAIL no hosts: name them, or run it from a lap queue with '#@pool 3 pvesan'"; exit 2; }
MNT=${MNT:-/mnt/mxfssan}
SAN_DEV=${SAN_DEV:-/dev/disk/by-id/dm-uuid-mpath-23335366365663866}
PATH_WAIT_S=${PATH_WAIT_S:-60}
PATH_CHECK=${PATH_CHECK:-1}
case "$PATH_CHECK" in 0|1) ;; *) echo "REJOIN_FAIL args: PATH_CHECK is 0 or 1"; exit 2 ;; esac
SSH=tools/mxfs_sshpass.sh
rc=0
addrs=""
names=""
for n in $NODES; do
    for k in a b; do
        scripts/san_net.sh link "$n" "$k" up > /dev/null \
            || { echo "REJOIN $n: could not put network $k up"; rc=1; }
    done
    a=$(lab_addr "$n") || { echo "REJOIN $n: no address in the lab file"; exit 2; }
    addrs="$addrs $a"
    names="$names $n=$a"
    out=$(timeout 150 "$SSH" "$a" "if grep -q ' $MNT mxfs ' /proc/mounts && ! timeout 10 ls $MNT > /dev/null 2>&1; then echo \"REJOIN \$(hostname): the mount does not answer a readdir within 10 s; unmounting\"; timeout 120 umount $MNT; echo \"REJOIN \$(hostname): umount rc=\$?\"; else echo \"REJOIN \$(hostname): the mount answers, or there is none\"; fi" < /dev/null 2>&1 | grep -a '^REJOIN')
    echo "${out:-REJOIN $n: no answer}"
done
addrs=${addrs# }
if [ "$PATH_CHECK" = 0 ]; then
    PVE_PAIR="$addrs" SAN_DEV=$SAN_DEV MNT=$MNT timeout 400 scripts/pve_mxfs_san_disk.sh join < /dev/null || rc=1
    echo "REJOIN rc=$rc"
    exit "$rc"
fi
[ "$rc" = 0 ] || { echo "REJOIN_FAIL links: a storage network could not be put up"; exit 1; }

# paths_short: each host's paths, read until it shows 2 usable or PATH_WAIT_S
# runs out; prints the hosts still short (empty when every host has 2)
paths_short() {
    local h a s out u short=""
    for h in $names; do
        a=${h#*=}
        s=$SECONDS
        while :; do
            out=$(timeout 30 "$SSH" "$a" "sh -s $SAN_DEV" < tests/mpath/pathstate.sh 2>/dev/null | grep -aE '^PATHS? ')
            u=$(sed -n 's/^PATHS .* usable=\([0-9]*\).*/\1/p' <<<"$out" | tail -1)
            [ "${u:-0}" -ge 2 ] 2>/dev/null && break
            [ $((SECONDS - s)) -ge "$PATH_WAIT_S" ] && break
            sleep 2
        done
        sed "s/^/REJOIN ${h%%=*}: /" <<<"${out:-no path state read}" >&2
        [ "${u:-0}" -ge 2 ] 2>/dev/null || short="$short ${h%%=*}:usable=${u:-unread}"
    done
    echo "${short# }"
}
# keys_short: the registrations the target holds, read from the first host;
# prints 'keys=<n> of <2N>' when short, nothing when every host has 2
keys_short() {
    local want got
    want=$(( 2 * $(wc -w <<<"$addrs") ))
    got=$(timeout 30 "$SSH" "${addrs%% *}" "sg_persist -n -k $SAN_DEV 2>&1" < /dev/null 2>/dev/null | grep -acE '^ +0x[0-9a-f]+')
    echo "REJOIN keys: the target holds ${got:-0} registrations, $want wanted" >&2
    [ "${got:-0}" -ge "$want" ] 2>/dev/null || echo "keys=${got:-0} of $want"
}
join() {
    PVE_PAIR="$addrs" SAN_DEV=$SAN_DEV MNT=$MNT timeout 400 scripts/pve_mxfs_san_disk.sh join < /dev/null
}
relogin() {  # <why>: the relogin, only on the hosts it serves
    local mine
    mine=$(sed -n 's/^HOSTS="\(.*\)"$/\1/p' tests/pve_san_relogin.sh)
    if [ "$(tr ' ' '\n' <<<"$addrs" | sort | tr '\n' ' ')" != "$(tr ' ' '\n' <<<"$mine" | sort | tr '\n' ' ')" ]; then
        echo "REJOIN_FAIL $1, and tests/pve_san_relogin.sh serves only [$mine], not [$addrs]"
        exit 1
    fi
    echo "REJOIN relogin: $1"
    tests/pve_san_relogin.sh < /dev/null | sed 's/^/REJOIN relogin: /'
    [ "${PIPESTATUS[0]}" = 0 ] || { echo "REJOIN_FAIL relogin: tests/pve_san_relogin.sh failed (its lines above)"; exit 1; }
}

short=$(paths_short)
if [ -n "$short" ]; then
    relogin "hosts short of 2 usable paths after ${PATH_WAIT_S} s: $short"
    relogged=1
else
    join || { echo "REJOIN_FAIL join: scripts/pve_mxfs_san_disk.sh join failed"; exit 1; }
    relogged=0
    k=$(keys_short)
    if [ -n "$k" ]; then
        relogin "the target is short of registrations after the join: $k"
        relogged=1
    fi
fi
if [ "$relogged" = 1 ]; then
    short=$(paths_short)
    [ -z "$short" ] || { echo "REJOIN_FAIL paths: still short after the relogin: $short"; exit 1; }
    k=$(keys_short)
    [ -z "$k" ] || { echo "REJOIN_FAIL keys: still short after the relogin: $k"; exit 1; }
fi
echo "REJOIN_OK relogin=$relogged"
exit 0
