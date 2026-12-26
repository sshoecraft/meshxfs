#!/bin/bash
# pve_san_offline_path_lap.sh -- one lap of
# D-PVE-SAN-REJOIN-PASSES-A-HOST-LEFT-ON-ONE-PATH-SO-THE-NEXT-ROWS-MEASURE-NOTHING on the Proxmox VE 9 SAN cluster
# (pve9-5/6/7, every host mounted at /mnt/mxfssan on both paths: tests/pve_san_fresh_cluster.sh first).
#
# The record: a path whose SCSI device the midlayer set offline stays offline after its link returns (no
# session login clears that state), and tests/pve_san_rejoin.sh, run between path rows, never looked, so
# the rows after it started on one path and failed their start gates having measured nothing.  This lap
# puts one host's path device in that state by hand, runs the rejoin with PATH_CHECK=<arm>, then reads
# what the next row's start gate reads (tests/mpath/lib.sh pf_start_gate): each host's usable paths
# (tests/mpath/pathstate.sh: dm=active chk=ready) and the registrations the target holds (2 per host).
#
#   1. precondition: every host mounted at $MNT, on 2 usable paths, the target holding 2N keys, the
#      module's srcversion read on each (else ABORT: the lap would not start whole)
#   2. on V: the first path device under the map set offline (echo offline > /sys/block/<sd>/device/state),
#      then V's paths read until usable=1, up to 40 s (multipathd's checker must see it go); a path that
#      stays usable is ABORT stage=unexposed: the lap would measure nothing
#   3. PATH_CHECK=<arm> tests/pve_san_rejoin.sh <hosts>: every line kept, its rc
#   4. every host's paths and the target's keys, as the start gate reads them
#   5. cleanup, always: when 4 found a host or the keys short, tests/pve_san_relogin.sh (the cluster
#      unmounted, logged out, logged in, joined), so the next line starts whole; cleanup= records it
#
#   RESULT: WHOLE   after the rejoin every host has 2 usable paths and the target 2N keys: the next row's
#                   start gate passes
#   RESULT: SHORT   after the rejoin a host has fewer than 2 usable paths or the keys are short: the next
#                   row would fail its start gate (the record's defect when the rejoin returned 0)
#   RESULT: ABORT   a precondition or a step failed (stage= says which)
# The line carries rejoin_rc=, rejoin_last= (the rejoin's last line), V's usable after the offline write,
# every host's usable after the rejoin, keys=, cleanup= and fault_lines= (BUG, Oops, hung task, corruption
# lines in any host's kernel log since the lap's mark).
#
# Usage: ARM=0|1 [VICTIM=<host>, default the second pool node] [MXFS_MPATH_TMO=5] tests/pve_san_offline_path_lap.sh <label>
# Bound, derived: reads of 3 hosts' paths and the keys (~2 s each, 30 s caps), the offline write and its
# wait (40 s at most), the rejoin (links ~6 s, three mount checks ~1 s each; the fix arm then waits out
# PATH_WAIT_S=60 on the short host and runs one relogin, ~30 s measured (/mxfs/evidence/
# pve_san_relogin_20261105T13*.log), then reads again; the control arm joins, ~5 s), the reads again,
# and a cleanup relogin (~30 s): ~3 min typical; a queue line bounds it at 420 s.
# Evidence: /mxfs/evidence/pve_san_offline_path/<UTC stamp>_<label>/
# Exit: 0 WHOLE, 1 SHORT, 2 ABORT.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO" || exit 2
. tools/mxfs_lab.sh
LABEL=${1:?label}
ARM=${ARM:?ARM=0 (control: the rejoin before it read paths) or 1 (the fix)}
case "$ARM" in 0|1) ;; *) echo "RESULT: ABORT label=$LABEL stage=args ARM must be 0 or 1"; exit 2 ;; esac
export MXFS_MPATH_TMO=${MXFS_MPATH_TMO:-5}
# the three hosts: the pool's, from the lap queue's '#@pool 3 pvesan' (tests/lib/pvesan_hosts.sh),
# by VM name; the victim defaults to the second, the key reads go to the first
. tests/lib/pvesan_hosts.sh
why=$(pvesan_hosts pve_san_offline_path_lap) || { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=pool $why"; exit 2; }
pvesan_hosts pve_san_offline_path_lap > /dev/null
HOSTS=$VMS
read -r FIRST SECOND rest <<<"$VMS"
V=${VICTIM:-$SECOND}
MNT=/mnt/mxfssan
SAN_DEV=/dev/disk/by-id/dm-uuid-mpath-23335366365663866
SSH=tools/mxfs_sshpass.sh
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
OUT=/mxfs/evidence/pve_san_offline_path/${STAMP}_$LABEL
MARK="PSOLAP-MARK-$STAMP-$LABEL"
mkdir -p "$OUT" || { echo "RESULT: ABORT label=$LABEL stage=evidence no directory"; exit 2; }
N=$(wc -w <<<"$HOSTS")

on() {  # <host> <timeout> <cmd>
    timeout "$2" "$SSH" "$1" "$3" < /dev/null 2>/dev/null | grep -avE '^Warning:|^Unauthorized|^If you'
    return "${PIPESTATUS[0]}"
}
usable_of() {  # <host> <tag>: the host's paths into $OUT/paths_<host>_<tag>.txt; prints usable=
    timeout 30 "$SSH" "$1" "sh -s $SAN_DEV" < tests/mpath/pathstate.sh 2>/dev/null | grep -aE '^PATHS? ' > "$OUT/paths_$1_$2.txt"
    sed -n 's/^PATHS .* usable=\([0-9]*\).*/\1/p' "$OUT/paths_$1_$2.txt" | tail -1
}
keys_of() {  # <tag>: the registrations the target holds, read from the first host
    on "$FIRST" 30 "sg_persist -n -k $SAN_DEV 2>&1" > "$OUT/keys_$1.txt"
    grep -acE '^ +0x[0-9a-f]+' "$OUT/keys_$1.txt"
}
abort() { echo "RESULT: ABORT label=$LABEL arm=$ARM stage=$1 $2 evidence=$OUT"; exit 2; }

# 1. precondition
vers=""
for h in $HOSTS; do
    m=$(on "$h" 20 "grep -c ' $MNT mxfs ' /proc/mounts")
    [ "$m" = 1 ] || abort precondition "$h does not have one mxfs mount on $MNT ($m)"
    u=$(usable_of "$h" start)
    [ "${u:-0}" = 2 ] || abort precondition "$h starts on ${u:-unread} usable paths, not 2"
    vers="$vers $h=$(on "$h" 20 "cat /sys/module/mxfs/srcversion")"
    on "$h" 20 "echo '$MARK' > /dev/kmsg" > /dev/null
done
k0=$(keys_of start)
[ "${k0:-0}" = $((2 * N)) ] || abort precondition "the target holds ${k0:-unread} registrations, not $((2 * N))"
echo "PSO_DEV label=$LABEL arm=$ARM victim=$V srcversions=[${vers# }] keys_start=$k0 tmo=$MXFS_MPATH_TMO" | tee "$OUT/dev.txt"

# 2. one of V's path devices offline
off=$(on "$V" 20 "m=\$(basename \$(readlink -f $SAN_DEV)); sd=\$(ls /sys/block/\$m/slaves | head -1); echo offline > /sys/block/\$sd/device/state && echo OFFLINED sd=\$sd state=\$(cat /sys/block/\$sd/device/state)")
echo "$off" > "$OUT/offline.txt"
grep -q '^OFFLINED sd=sd[a-z]* state=offline$' <<<"$off" || abort offline "the offline write on $V did not take: '$off'"
s=$SECONDS
uv=2
while [ $((SECONDS - s)) -lt 40 ]; do
    uv=$(usable_of "$V" offline)
    [ "${uv:-2}" -lt 2 ] 2>/dev/null && break
    sleep 2
done
[ "${uv:-2}" -lt 2 ] 2>/dev/null || abort unexposed "$V still had ${uv:-unread} usable paths 40 s after $off"
echo "PSO_OFFLINE $off victim_usable=$uv after_s=$((SECONDS - s))" | tee -a "$OUT/dev.txt"

# 3. the rejoin
PATH_CHECK=$ARM tests/pve_san_rejoin.sh $HOSTS > "$OUT/rejoin.txt" 2>&1
rrc=$?
rlast=$(grep -aE '^(REJOIN_OK|REJOIN_FAIL|REJOIN rc=)' "$OUT/rejoin.txt" | tail -1)

# 4. what the next row's start gate reads
after=""
short=0
for h in $HOSTS; do
    u=$(usable_of "$h" after)
    after="$after $h=${u:-unread}"
    [ "${u:-0}" -ge 2 ] 2>/dev/null || short=1
done
k1=$(keys_of after)
[ "${k1:-0}" -ge $((2 * N)) ] 2>/dev/null || short=1

# 5. cleanup
cleanup=none
if [ "$short" = 1 ]; then
    if tests/pve_san_relogin.sh > "$OUT/cleanup_relogin.txt" 2>&1; then cleanup=relogin-ok; else cleanup=relogin-fail; fi
fi
for h in $HOSTS; do
    on "$h" 40 "dmesg | sed -n \"/$MARK/,\\\$p\"" > "$OUT/dmesg_$h.txt"
done
faults=$(cat "$OUT"/dmesg_*.txt | grep -acE 'BUG:|Oops|hung_task|blocked for more than|Corruption of in-memory|stack guard page')

if [ "$short" = 0 ]; then verdict=WHOLE; rc=0; else verdict=SHORT; rc=1; fi
echo "RESULT: $verdict label=$LABEL arm=$ARM victim=$V rejoin_rc=$rrc rejoin_last=[${rlast:-none}] victim_usable_offline=$uv usable_after=[${after# }] keys=${k1:-unread}/$((2 * N)) cleanup=$cleanup fault_lines=$faults evidence=$OUT"
exit "$rc"
