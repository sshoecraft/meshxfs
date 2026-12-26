#!/bin/bash
# pve_san_relogin.sh — log the Proxmox SAN cluster (pve9-5/6/7) in to its SAN
# LUN again under one multipath timescale, MXFS_MPATH_TMO (seconds; default 2,
# the verified settings of tools/mpath_settings.sh), and prove that every live
# session took it.
#
# WHY IT EXISTS.  An iSCSI connection takes its NOP-Out interval and timeout,
# and its session its recovery timeout, when it logs in.  scripts/pve_caw_lun.sh
# writes them into the node records but leaves a session that is already
# logged in alone, and a host's boot logs in from whatever its records held, so
# exporting MXFS_MPATH_TMO for a setup changes nothing until the next login.
# D-BEAT-WAITS-ON-CTX-LOCK-ACROSS-DEAD-PATH-LIVE-NODE-SHUTS-DOWN's original row
# (v134k617) ran with 5 s NOP-Outs and lapq_pvb3 with 2 s: a dead path's I/O
# then lasted ~12 s and ~5 s, and the record's shutdown needs the longer one.
#
#   1. scripts/pve_mxfs_san_disk.sh off  storage removed, every host unmounted
#   2. scripts/pve_caw_lun.sh logout     sessions and node records gone
#   3. scripts/pve_caw_lun.sh login      records written at MXFS_MPATH_TMO, the
#                                        multipath settings with them, logged in
#   4. on every host, each session of the target: recovery_tmo, and its
#      connection's ping_tmo and recv_tmo, must read MXFS_MPATH_TMO, and each
#      host holds one session per portal (multipathd sets recovery_tmo from
#      fast_io_fail_tmo after the path appears, so this is read until it
#      holds or its bound runs out)
#   5. scripts/pve_mxfs_san_disk.sh join mounted again, never formatted
#
# Prints RELOGIN_OK tmo=<T> or RELOGIN_FAIL <step>: <why>, and each host's
# sessions, to stdout and /mxfs/evidence/pve_san_relogin_<UTC stamp>.log.
#
# Usage: [MXFS_MPATH_TMO=5] tests/pve_san_relogin.sh
# Bounds, each the called script's own: off 60 s for the storage then 150 s
# per host in turn (510); logout 60 s per host in turn (180); login 240 s per
# host in turn (720); the check 30 s per host, all at once, read again for at
# most 20 s (50); join 400 s.  1860 s in all.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO" || exit 2
TMO=${MXFS_MPATH_TMO:-2}
case "$TMO" in [1-9]|[1-9][0-9]) ;; *) echo "RELOGIN_FAIL args: MXFS_MPATH_TMO is whole seconds"; exit 2 ;; esac
export MXFS_MPATH_TMO=$TMO
# the three hosts' addresses: the pool's VMs, from the lap queue's '#@pool 3 pvesan'
# (tests/lib/pvesan_hosts.sh)
. tests/lib/pvesan_hosts.sh
why=$(pvesan_hosts pve_san_relogin) || { echo "RELOGIN_FAIL pool: $why"; exit 2; }
pvesan_hosts pve_san_relogin > /dev/null
SAN_DEV=/dev/disk/by-id/dm-uuid-mpath-23335366365663866
TGT=iqn.2026-05.local.mxfs:pve-caw-02
PORTALS="192.168.121.1 192.168.123.1"
NPORT=$(echo $PORTALS | wc -w)
SSH=tools/mxfs_sshpass.sh
L=/mxfs/evidence/pve_san_relogin_$(date -u +%Y%m%dT%H%M%SZ).log
say() { echo "$(date -u +%FT%TZ) $*" | tee -a "$L"; }
fail() { say "RELOGIN_FAIL $*"; exit 1; }
lun() {	# the suite's LUN, as scripts/pve_suite_on_kernel.sh names it
    IMG=/home/steve/disks/pve/pvecaw02.img SIZE=30G DEV=pvecaw02 TGT=$TGT \
        PORTALS="$PORTALS" PVE_PAIR="$HOSTS" "$@"
}

say "=== pve_san_relogin tmo=$TMO hosts=[$HOSTS] ==="
PVE_PAIR="$HOSTS" SAN_DEV=$SAN_DEV timeout 510 scripts/pve_mxfs_san_disk.sh off >> "$L" 2>&1 \
    || fail "off: rc=$? (the lines above in $L)"
grep -a 'umount rc=' "$L" | grep -av 'rc=0' | grep -q . && fail "off: an unmount failed: $(grep -a 'umount rc=' "$L" | tr '\n' ' ')"
lun timeout 180 scripts/pve_caw_lun.sh logout >> "$L" 2>&1 || fail "logout: rc=$?"
lun timeout 720 scripts/pve_caw_lun.sh login >> "$L" 2>&1 || fail "login: rc=$?"
grep -aq 'LOGIN_FAIL' "$L" && fail "login: $(grep -a 'LOGIN_FAIL' "$L" | tail -1)"

# step 4: what the live sessions hold, read from the kernel
CHECK="for s in /sys/class/iscsi_session/session*; do [ \"\$(cat \$s/targetname 2>/dev/null)\" = $TGT ] || continue; n=\${s##*session}; echo SESS id=\$n rec=\$(cat \$s/recovery_tmo) ping=\$(cat /sys/class/iscsi_connection/connection\$n:0/ping_tmo) recv=\$(cat /sys/class/iscsi_connection/connection\$n:0/recv_tmo); done"
ok=0
D=$(mktemp -d)
for try in 1 2 3 4 5; do
    for h in $HOSTS; do
        ( timeout 30 "$SSH" "$h" "$CHECK" < /dev/null 2>/dev/null | grep -a '^SESS ' > "$D/$h" ) &
    done
    wait
    bad=""
    for h in $HOSTS; do
        n=$(grep -c . "$D/$h")
        [ "$n" = "$NPORT" ] || bad="$bad $h:sessions=$n"
        grep -av " rec=$TMO ping=$TMO recv=$TMO\$" "$D/$h" | grep -q . && bad="$bad $h:$(grep -av " rec=$TMO ping=$TMO recv=$TMO\$" "$D/$h" | tr '\n' ' ')"
    done
    if [ -z "$bad" ]; then ok=1; break; fi
    sleep 4
done
for h in $HOSTS; do say "$h $(tr '\n' ' ' < "$D/$h")"; done
[ "$ok" = 1 ] || fail "check: the live sessions do not hold tmo=$TMO:$bad"

PVE_PAIR="$HOSTS" SAN_DEV=$SAN_DEV timeout 400 scripts/pve_mxfs_san_disk.sh join >> "$L" 2>&1 \
    || fail "join: rc=$?"
say "RELOGIN_OK tmo=$TMO"
