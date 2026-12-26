#!/bin/bash
# Node side: log THIS node into exactly one iSCSI target, single path, and
# print the device it got.  Every other session and node record is removed
# first, so the node sees one LUN and nothing else.
#
#   attach.sh <portal-ip> <target-iqn> [recvq]
#
# recvq: receive iSCSI data in the initiator's workqueue (iscsi_tcp recv_from_iscsi_q=Y)
# instead of in the network softirq.  On a bench guest, softirq receive let the socket's
# receive window close: the guest advertised a zero window ~18 times a minute, the target sat
# out its ~200 ms persist timer each time with the drive idle, and 1 MiB reads through the LUN
# ran ~490 MiB/s with p99 ~255 ms.  With recvq: 540 MiB/s, p99 60 ms, no zero windows
# (platform_qual.sh lun + tests/iscsi_path_cpu_probe.sh, 2026-10-30).  It takes effect for
# connections made after it is set, so it is set between the logout and the login.
#
# Prints ATTACH_OK dev=<by-path> real=<sdX> wwid=<id>, or
# CMPBENCH_ATTACH_FAIL: <reason>.  Every step is stamped and bounded, so a
# stall names the step it happened in instead of eating the caller's timeout.

set -u
PORTAL="$1"; TGT="$2"; RECVQ="${3:-}"
DEV="/dev/disk/by-path/ip-$PORTAL:3260-iscsi-$TGT-lun-0"
fail() { echo "CMPBENCH_ATTACH_FAIL: $*"; exit 1; }
mark() { echo "ATTACH_STEP $(date -u +%H:%M:%S.%N | cut -c1-12) $*"; }
# bounded <seconds> <what> <cmd...>: a step that must finish in its bound.
# An iSCSI login or logout on a reachable portal takes well under a second;
# iscsiadm's own login retry is 15 s, so 20 s covers one full retry.
bounded() {
    local t="$1" what="$2" rc; shift 2
    mark "begin $what"
    timeout "$t" "$@" > /tmp/cmpbench_attach.out 2>&1
    rc=$?
    mark "end $what rc=$rc $(tail -2 /tmp/cmpbench_attach.out | tr '\n' ' ')"
    [ "$rc" = 124 ] && { mark "sessions: $(iscsiadm -m session 2>&1 | tr '\n' ' ')"; fail "$what did not finish in $t s"; }
    return "$rc"
}

mark "sessions at entry: $(timeout 10 iscsiadm -m session 2>&1 | tr '\n' ' ')"
mark "node records at entry: $(timeout 10 iscsiadm -m node 2>&1 | tr '\n' ' ')"
bounded 20 "logout all" iscsiadm -m node -u
bounded 20 "delete node records" iscsiadm -m node -o delete
# multipathd must not claim the single session (a claimed path refuses mkfs
# and mount with EBUSY).
if command -v multipath >/dev/null; then
    mkdir -p /etc/multipath/conf.d
    printf 'defaults {\n    find_multipaths strict\n}\n' > /etc/multipath/conf.d/mxfs.conf
    bounded 20 "multipath flush" multipath -F
fi
if [ "$RECVQ" = recvq ]; then
    modprobe iscsi_tcp || fail "modprobe iscsi_tcp"
    echo Y > /sys/module/iscsi_tcp/parameters/recv_from_iscsi_q || fail "cannot set recv_from_iscsi_q"
fi
bounded 20 "node record" iscsiadm -m node -o new -T "$TGT" -p "$PORTAL:3260" || fail "node record for $TGT"
bounded 20 "login" iscsiadm -m node -T "$TGT" -p "$PORTAL:3260" --login || fail "login to $TGT at $PORTAL"
for i in $(seq 30); do [ -b "$DEV" ] && break; sleep 1; done
[ -b "$DEV" ] || fail "$DEV did not appear"
mark "device appeared"
real=$(basename "$(readlink -f "$DEV")")
[ -z "$(ls "/sys/block/$real/holders" 2>/dev/null)" ] || fail "$real is held by $(ls /sys/block/$real/holders)"
echo 180 > "/sys/block/$real/device/timeout" 2>/dev/null
echo "ATTACH_OK dev=$DEV real=$real wwid=$(cat /sys/block/$real/device/wwid 2>/dev/null | tr -d ' ') recv_from_iscsi_q=$(cat /sys/module/iscsi_tcp/parameters/recv_from_iscsi_q 2>/dev/null)"
