#!/bin/bash
# admin_online_reformat.sh — what `mxfs_admin online` reports when the device
# it brings back holds another volume than the one taken offline.
#
# An admin who formats the device while it is offline (the comparison
# benchmark does, between `offline` and `online` on the Proxmox pair) gets the
# new volume mounted under the old marker.  `online` must name the volume the
# device holds now, and say that it is not the one taken offline.
#
#   same   offline, online: no NOTE, and the UUID printed is `mxfs_admin -u`'s
#   format offline, mkfs_mxfs -f, online: the NOTE, and the UUID printed is
#          the new volume's (`mxfs_admin -u` after), not the old one's
#
# Usage: tests/admin_online_reformat.sh <node> [<other node>...]
#   <node> has the volume mounted with this tree's module (run.sh prep_cluster);
#   every other node that has it mounted is named, and is unmounted first,
#   since the format needs the volume unmounted everywhere.
# Env: EVID

set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
. "$REPO/tools/mxfs_lab.sh"
SSH="$REPO/tools/mxfs_sshpass.sh"
NODE=${1:?node}; shift
NODE_REPO=/src/$(basename "$REPO")
ADMIN="$NODE_REPO/tools/mxfs_admin"
MKFS="$NODE_REPO/tools/mkfs_mxfs"
EVID=${EVID:-/mxfs/evidence/admin_online_reformat/$(date -u +%Y%m%dT%H%M%SZ)}
mkdir -p "$EVID" || exit 1
SUM="$EVID/summary.txt"
say() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$SUM"; }
die() { say "FAIL: $*"; exit 1; }
addr() { case "$1" in [0-9]*) echo "$1" ;; *) lab_addr "$1" ;; esac; }
on() {  # <addr> <cmd> [timeout]
    timeout "${3:-60}" "$SSH" "$1" "$2" </dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'
    return "${PIPESTATUS[0]}"
}
# the bounds of the two commands, from their own (tests/offline_admin_test.sh):
# offline's unmount 170 s; online's modprobe 60 s and mount 300 s.  mkfs of a
# pool LUN takes seconds.
ADMIN_OFF_S=180
ADMIN_ON_S=370
MKFS_S=60

A=$(addr "$NODE"); [ -n "$A" ] || die "no address for $NODE"
read -r DEV MNT <<<"$(on "$A" "awk '\$3 == \"mxfs\" { print \$1, \$2; exit }' /proc/mounts" 20)"
[ -n "${DEV:-}" ] || die "MXFS is not mounted on $NODE"
for o in "$@"; do
    oa=$(addr "$o"); [ -n "$oa" ] || die "no address for $o"
    on "$oa" "for m in \$(awk '\$3 == \"mxfs\" { print \$2 }' /proc/mounts); do timeout 170 umount \$m || echo UMOUNT_FAIL \$m; done; grep -c ' mxfs ' /proc/mounts" 180 > "$EVID/umount.$o"
    [ "$(tail -1 "$EVID/umount.$o")" = 0 ] || die "$o still has MXFS mounted: $(cat "$EVID/umount.$o")"
done
say "online after reformat: $NODE ($DEV on $MNT); others unmounted: ${*:-none}"

uuid() { on "$A" "$ADMIN -u $DEV" 30 | sed -n 's/^UUID = //p'; }
cycle() {  # <arm> <command run while offline, or empty>
    local arm=$1 mid=$2
    on "$A" "$ADMIN offline $DEV 2>&1; echo ADMIN_RC=\$?" $ADMIN_OFF_S > "$EVID/$arm.offline"
    grep -q '^ADMIN_RC=0$' "$EVID/$arm.offline" || die "$arm: offline failed: $(tail -3 "$EVID/$arm.offline")"
    if [ -n "$mid" ]; then
        on "$A" "$mid 2>&1; echo MID_RC=\$?" $MKFS_S > "$EVID/$arm.mid"
        grep -q '^MID_RC=0$' "$EVID/$arm.mid" || die "$arm: '$mid' failed: $(tail -3 "$EVID/$arm.mid")"
    fi
    on "$A" "$ADMIN online $DEV 2>&1; echo ADMIN_RC=\$?" $ADMIN_ON_S > "$EVID/$arm.online"
    sed 's/^/    /' "$EVID/$arm.online" | tee -a "$SUM"
    grep -q '^ADMIN_RC=0$' "$EVID/$arm.online" || die "$arm: online failed"
}
printed() { sed -n 's/.*(UUID \([0-9a-f-]*\)) is online on this node.*/\1/p' "$EVID/$1.online"; }

u0=$(uuid); [ ${#u0} = 36 ] || die "cannot read the volume's UUID: [$u0]"
cycle same ""
u1=$(uuid); p=$(printed same)
say "  same:   before=$u0 after=$u1 printed=$p note=$(grep -c '^NOTE: .*now holds another volume' "$EVID/same.online")"
[ "$u1" = "$u0" ] || die "same: the volume's UUID changed without a format"
[ "$p" = "$u1" ] || die "same: online printed $p, the volume is $u1"
grep -q 'now holds another volume' "$EVID/same.online" && die "same: online claimed another volume"

cycle format "$MKFS -f $DEV"
u2=$(uuid); p=$(printed format)
say "  format: before=$u1 after=$u2 printed=$p note=$(grep -c '^NOTE: .*now holds another volume' "$EVID/format.online")"
[ ${#u2} = 36 ] && [ "$u2" != "$u1" ] || die "format: the format did not give a new UUID ($u1 -> $u2)"
[ "$p" = "$u2" ] || die "format: online printed $p, the volume is $u2"
grep -q "^NOTE: .*UUID $u1 .*now holds another volume" "$EVID/format.online" || die "format: no NOTE naming the old volume $u1"
say "PASS"
