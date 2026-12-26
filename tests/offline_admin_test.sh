#!/bin/bash
# offline_admin_test.sh — an admin's maintenance of one node with mxfs_admin,
# while another node keeps the volume mounted and serving.
#
# The node OFF runs `mxfs_admin offline DEV`, reloads the module and runs
# `mxfs_admin online DEV`; the node STAY keeps the same volume mounted with
# two VM-like loads running throughout.  This is a module upgrade done one
# node at a time on a shared LUN with no DRBD (scripts/drbd_rig.sh
# offline-test is the DRBD form).  Nothing may be fenced or recovered:
#   - neither node restarts (boot_id);
#   - neither node logs a fence, recovery, withdrawal or shutdown line;
#   - STAY's loads see no I/O error and no stall of OFFLINE_STALL_MAX_S or more;
#   - every fsynced file of both nodes reads back the same on both;
#   - the offline marker exists while OFF is offline and is gone after online;
#   - the cycle (offline, reload, online) stays within its budget.
# The departure must be real or the test measured nothing: OFF's heartbeat
# slot is ACTIVE before, not ACTIVE while OFF is offline (read from the
# platter on STAY), and ACTIVE again after.
#
# Usage: tests/offline_admin_test.sh <off node> <stay node> [rig|modprobe]
#   nodes are lab names (tools/mxfs_lab.sh) or addresses, both with the
#   volume mounted (run.sh prep_cluster, or a Proxmox MXFS storage).
#   rig       the module is this tree's, loaded the way run.sh's prep loads
#             it, and mxfs_admin is this tree's (/src/<tree>/tools); the
#             rig's nodes
#   modprobe  the module and mxfs_admin are the installed package's; a
#             packaged host (the nested Proxmox VMs)
# Env: EVID, OFFLINE_LOAD_S
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
. "$REPO/tools/mxfs_lab.sh"
SSH="$REPO/tools/mxfs_sshpass.sh"
OFF=${1:?off node}; STAY=${2:?stay node}; RELOAD=${3:-rig}
NODE_REPO=/src/$(basename "$REPO")
case "$RELOAD" in
    rig) ADMIN=$NODE_REPO/tools/mxfs_admin; HBDUMP="python3 $NODE_REPO/tools/disklock_hb_dump.py" ;;
    modprobe) ADMIN=mxfs_admin; HBDUMP="python3 -" ;;
    *) echo "usage: $0 <off node> <stay node> [rig|modprobe]"; exit 2 ;;
esac
EVID=${EVID:-/mxfs/evidence/offline_admin/$(date -u +%Y%m%dT%H%M%SZ)}
mkdir -p "$EVID" || exit 1
SUM="$EVID/summary.txt"
say() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$SUM"; }
die() { say "FAIL: $*"; exit 1; }
addr() { case "$1" in [0-9]*) echo "$1" ;; *) lab_addr "$1" ;; esac; }
OA=$(addr "$OFF"); SA=$(addr "$STAY")
[ -n "$OA" ] && [ -n "$SA" ] || die "no address for $OFF or $STAY"
on() {  # <addr> <cmd> [timeout]
    timeout "${3:-60}" "$SSH" "$1" "$2" </dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'
    return "${PIPESTATUS[0]}"
}

OFFLINE_LOAD_S=${OFFLINE_LOAD_S:-150}   # 10 s before the cycle, its budget, the rest after
# unmount ~5 s, rmmod ~2 s, load ~3 s, mount and rejoin ~15 s: ~25 s, twice that
OFFLINE_CYCLE_BUDGET=50
OFFLINE_STALL_MAX_S=30   # a file operation stalled longer is a stability defect (data/release_policy.json)
# the ssh bounds of the two commands, from their own: offline's unmount (170 s);
# online's modprobe (60 s) and mount (300 s)
ADMIN_OFF_S=180
ADMIN_ON_S=370
FENCE_TAGS='P236-FENCE|P163-RECOVERY|P131-SELF-FENCE|P290-AUTH-CLOSED|P-WITHDRAW|P-SESSION-POISON|xfs_do_force_shutdown|Filesystem has been shut down'

# The volume as each node has it mounted: the first MXFS mount
mounted() { on "$1" "awk '\$3 == \"mxfs\" { print \$1, \$2; exit }' /proc/mounts" 20; }
read -r SDEV MNT <<<"$(mounted "$SA")"
read -r ODEV OMNT <<<"$(mounted "$OA")"
[ -n "${SDEV:-}" ] && [ -n "${ODEV:-}" ] || die "MXFS is not mounted on both nodes ($STAY: ${SDEV:-none}, $OFF: ${ODEV:-none})"
[ "$MNT" = "$OMNT" ] || say "  note: mounted at $MNT on $STAY and $OMNT on $OFF"
say "offline test: $OFF ($ODEV on $OMNT) goes offline with mxfs_admin, reloads mxfs ($RELOAD) and comes back; $STAY ($SDEV on $MNT) serves VM loads throughout"

# OFF's heartbeat slot as STAY reads it from the platter: ACTIVE or not.  The
# packaged hosts carry no tree, so the dump program is sent over stdin there.
hb_active() {  # -> the number of ACTIVE heartbeat records
    if [ "$RELOAD" = modprobe ]; then
        timeout 30 "$SSH" "$SA" "python3 - $SDEV" < "$REPO/tools/disklock_hb_dump.py" 2>/dev/null
    else
        on "$SA" "$HBDUMP $SDEV" 30
    fi | grep -c 'flags=ACTIVE '
}

out=$(on "$SA" "mkdir -p $MNT/offline_admin/s && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $MNT/offline_admin/s/f\$i; done && sync -f $MNT && cd $MNT/offline_admin/s && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
ssum=$(tail -1 <<<"$out")
out=$(on "$OA" "mkdir -p $OMNT/offline_admin/o && for i in \$(seq 1 64); do head -c 65536 /dev/urandom > $OMNT/offline_admin/o/f\$i; done && sync -f $OMNT && cd $OMNT/offline_admin/o && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
osum=$(tail -1 <<<"$out")
[ ${#ssum} = 32 ] && [ ${#osum} = 32 ] || die "could not record checksums ($ssum / $osum)"
out=$(on "$SA" "for i in 1 2; do fio --name=fill --filename=$MNT/offline_admin/img-\$i.raw --size=256M --bs=1M --rw=write --direct=1 --ioengine=psync --output=/dev/null >/dev/null 2>&1 || { echo FILL_FAIL \$i; exit 1; }; done; echo FILL_OK" 120)
grep -q FILL_OK <<<"$out" || die "images on $STAY: $out"

for n in "$SA" "$OA"; do
    on "$n" "echo boot_id=\$(cat /proc/sys/kernel/random/boot_id); echo '<5>mxfs-test: offline-admin start $OFF' > /dev/kmsg" 20 > "$EVID/before.$n"
    grep -qE '^boot_id=[0-9a-f-]{36}$' "$EVID/before.$n" || die "cannot read $n's state: $(cat "$EVID/before.$n")"
done
hb0=$(hb_active)
[ "${hb0:-0}" -ge 2 ] || die "only ${hb0:-0} ACTIVE heartbeat record(s) on $SDEV before the cycle: both nodes should be"

# VM-like loads: O_DIRECT, io_uring, 4 KiB random 60/40, QD16, an IOPS log at
# one-second resolution so a stall can be read back
load_cmd() {  # <image> <tag>
    echo "fio --name=vm --filename=$1 --direct=1 --ioengine=io_uring --rw=randrw --rwmixread=60 --bs=4k --iodepth=16 --size=256M --time_based --runtime=$OFFLINE_LOAD_S --log_avg_msec=1000 --write_iops_log=/root/offadm-$2 --output-format=json --output=/root/offadm-$2.json >/dev/null 2>/root/offadm-$2.err; echo FIO_RC=\$?"
}
pids=()
for i in 1 2; do
    ( on "$SA" "rm -f /root/offadm-o$i*; $(load_cmd "$MNT/offline_admin/img-$i.raw" "o$i")" $((OFFLINE_LOAD_S + 60)) > "$EVID/load.o$i" ) &
    pids+=($!)
done
say "  VM loads on img-1 img-2 on $STAY (${OFFLINE_LOAD_S}s); $OFF goes offline at +10 s"
sleep 10

t0=$(date +%s)
on "$OA" "$ADMIN offline $ODEV 2>&1; echo ADMIN_RC=\$?; echo MARKERS \$(ls /var/lib/mxfs/offline 2>/dev/null)" $ADMIN_OFF_S > "$EVID/admin_off"
sed 's/^/    /' "$EVID/admin_off" | tee -a "$SUM"
grep -q '^ADMIN_RC=0$' "$EVID/admin_off" || die "mxfs_admin offline failed on $OFF"
grep -qE '^MARKERS [0-9a-f-]{36}$' "$EVID/admin_off" || die "no offline marker on $OFF"
hb1=$(hb_active)
say "  ACTIVE heartbeat records on the platter: $hb0 before, $hb1 with $OFF offline"
if grep -q '^mxfs can be reloaded on this node now' "$EVID/admin_off"; then
    if [ "$RELOAD" = rig ]; then
        out=$(on "$OA" "rmmod mxfs && echo RMMOD_OK; mountpoint -q /src || { mkdir -p /src; timeout 20 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }
            MXFS_NO_MOUNT=1 MXFS_DEV=$ODEV MXFS_KO_MD5=$(md5sum "$REPO/mxfs.ko" | awk '{print $1}') MXFS_REPO=$NODE_REPO bash $NODE_REPO/tests/setup/prep_node.sh tcp 2>&1 | grep -aE 'NODE_PREP_(OK|FAIL)'" 180)
        grep -q RMMOD_OK <<<"$out" && grep -q NODE_PREP_OK <<<"$out" || die "reload on $OFF: $out"
    else
        out=$(on "$OA" "rmmod mxfs && modprobe mxfs && echo RELOAD_OK \$(cat /sys/module/mxfs/version)" 90)
        grep -q RELOAD_OK <<<"$out" || die "reload on $OFF: $out"
    fi
    say "  $OFF reloaded mxfs: $(tail -1 <<<"$out")"
else
    die "mxfs_admin offline did not clear $OFF for a reload (see above): the reload would not be safe"
fi
on "$OA" "$ADMIN online $ODEV 2>&1; echo ADMIN_RC=\$?; echo MARKERS \$(ls /var/lib/mxfs/offline 2>/dev/null)" $ADMIN_ON_S > "$EVID/admin_on"
sed 's/^/    /' "$EVID/admin_on" | tee -a "$SUM"
grep -q '^ADMIN_RC=0$' "$EVID/admin_on" || die "mxfs_admin online failed on $OFF"
tc=$(( $(date +%s) - t0 ))
say "  $OFF back: mxfs reloaded and the volume mounted again (${tc}s, budget ${OFFLINE_CYCLE_BUDGET}s)"

wait "${pids[@]}"
hb2=$(hb_active)
for n in "$SA" "$OA"; do
    on "$n" "echo boot_id=\$(cat /proc/sys/kernel/random/boot_id)" 20 > "$EVID/after.$n"
    # a ring that rolled past the start mark reads as no lines at all: say so
    on "$n" "dmesg | grep -q 'mxfs-test: offline-admin start' || echo 'MARK_LOST: the kernel ring no longer holds the start mark'; dmesg | sed -n '/mxfs-test: offline-admin start/,\$p' | grep -aE '$FENCE_TAGS' | cut -c1-240" 30 > "$EVID/kmsg.$n"
done
on "$SA" 'python3 -I - o1 o2 <<'"'"'PY'"'"'
import glob, json, sys
for tag in sys.argv[1:]:
    try:
        j = json.load(open("/root/offadm-%s.json" % tag))["jobs"][0]
    except Exception as e:
        print("LOAD %s NO_RESULT %s" % (tag, e))
        continue
    t = []
    for f in glob.glob("/root/offadm-%s_iops.*.log" % tag):
        for line in open(f):
            p = [x.strip() for x in line.split(",")]
            if len(p) >= 2 and p[1].isdigit() and int(p[1]) > 0:
                t.append(int(p[0]))
    t = sorted(set(t))
    gap = max([b - a for a, b in zip(t, t[1:]) if b - a >= 2000] or [0])
    r, w = j["read"], j["write"]
    print("LOAD %s error=%d read_ios=%d write_ios=%d lat_max_ms=%.0f stall_s=%.1f busy_s=%d" % (
        tag, j.get("error", 0), r["total_ios"], w["total_ios"],
        max(r["lat_ns"]["max"], w["lat_ns"]["max"]) / 1e6, gap / 1000.0, len(t)))
PY' 60 > "$EVID/loads"

# Verdicts, every one reported before the run is judged
bad=0
fail() { say "  FAIL: $*"; bad=$((bad + 1)); }
for n in "$SA" "$OA"; do
    [ "$(cat "$EVID/before.$n" | head -1)" = "$(cat "$EVID/after.$n")" ] || fail "$n restarted (boot_id changed)"
    [ -s "$EVID/kmsg.$n" ] && fail "$n logged fence/recovery/shutdown lines: $(head -3 "$EVID/kmsg.$n" | tr '\n' ' ' | cut -c1-300)"
done
[ "$hb1" -lt "$hb0" ] || fail "$OFF's heartbeat stayed ACTIVE while it was offline ($hb0 -> $hb1): the departure did not happen"
[ "$hb2" = "$hb0" ] || fail "ACTIVE heartbeat records after the cycle: $hb2, before: $hb0"
grep -qx 'MARKERS' "$EVID/admin_on" || fail "the offline marker is still on $OFF after online"
i=0
while read -r line; do
    say "    $STAY ${line#LOAD }"
    case "$line" in "LOAD "*" error=0 "*) i=$((i + 1)) ;; esac
    stall=$(sed -n 's/.* stall_s=\([0-9.]*\) .*/\1/p' <<<"$line")
    awk -v s="${stall:-0}" -v m="$OFFLINE_STALL_MAX_S" 'BEGIN { exit !(s >= m) }' && fail "a load on $STAY stalled ${stall}s (>= ${OFFLINE_STALL_MAX_S}s)"
done < <(grep -a '^LOAD ' "$EVID/loads")
[ "$i" = 2 ] || fail "$((2 - i)) of $STAY's 2 VM loads saw an I/O error or gave no result"
[ "$tc" -le "$OFFLINE_CYCLE_BUDGET" ] || fail "the offline/online cycle took ${tc}s, over its ${OFFLINE_CYCLE_BUDGET}s budget"
for n in "$SA" "$OA"; do
    m=$MNT; [ "$n" = "$OA" ] && m=$OMNT
    out=$(on "$n" "cd $m/offline_admin/s && md5sum f* | sort -k2 | md5sum | cut -c1-32; cd $m/offline_admin/o && md5sum f* | sort -k2 | md5sum | cut -c1-32" 60)
    [ "$(sed -n 1p <<<"$out")" = "$ssum" ] && [ "$(sed -n 2p <<<"$out")" = "$osum" ] || fail "$n reads different data after the cycle: $out"
done
[ -n "$(mounted "$OA")" ] && [ -n "$(mounted "$SA")" ] || fail "MXFS is not mounted on both nodes after the cycle"
[ "$bad" = 0 ] || die "$bad check(s) failed (evidence $EVID)"
say "offline test: passed: $OFF went offline with mxfs_admin, reloaded mxfs and came back in ${tc}s with nothing fenced or recovered; $STAY served throughout (evidence $EVID)"
