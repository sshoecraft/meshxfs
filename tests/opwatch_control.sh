#!/bin/bash
# opwatch_control.sh — does integrity/node/opwatch.py see a file operation that waits, and only that?
#
# One VM from the pool.  A small XFS on a dm-linear map over a file; then, under the watch:
#   fast   10 s of the same stat() and small read again and again: no OP line may appear
#   wait   the map suspended for 35 s under one uncached read: one operation past the 30 s stall limit
# Prints OPWATCH_CONTROL PASS|FAIL.  Wall: VM start (~30 s) and 60 s.
set -u
cd "$(dirname "$(readlink -f "$0")")/.." || exit 2
. tools/mxfs_lab.sh
. tests/lib/vmpool.sh
vmpool_take opwatch_control 1 --role bench --wait 120 || exit 2
n=${VMPOOL_NODES[0]}
tools/vm_pool.sh up "$n" || exit 2
( setsid tools/vm_pool.sh release --after $$ --grace 0 "$n" < /dev/null > /dev/null 2>&1 & )
out=$(timeout 150 tools/mxfs_sshpass.sh "$(lab_addr "$n")" "bash -c 'cat > /root/opwatch.py' && echo COPIED" < integrity/node/opwatch.py 2>&1)
grep -q '^COPIED' <<<"$out" || { echo "$out"; echo "OPWATCH_CONTROL FAIL the watcher did not reach $n"; exit 1; }
out=$(timeout 150 tools/mxfs_sshpass.sh "$(lab_addr "$n")" 'bash -s' 2>&1 <<'N'
W=/root/opwatch.py
D=$(mktemp -d); truncate -s 400M $D/img; L=$(losetup -f --show $D/img)
dmsetup create opwctl --table "0 $(blockdev --getsz $L) linear $L 0" && mkfs.xfs -q /dev/mapper/opwctl && mkdir -p $D/m && mount /dev/mapper/opwctl $D/m || { echo SETUP_FAIL; exit 1; }
dd if=/dev/urandom of=$D/m/f bs=1M count=8 status=none; sync
python3 $W > $D/fast & w=$!
sleep 1; timeout 10 python3 -c "
import os
while True:
    os.stat('$D/m/f'); fd = os.open('$D/m/f', os.O_RDONLY); os.read(fd, 4096); os.close(fd)"
kill $w; wait $w; sed 's/^/FAST /' $D/fast
python3 $W > $D/wait & w=$!
sleep 1; echo 3 > /proc/sys/vm/drop_caches; timeout 20 dmsetup suspend --nolockfs opwctl
cat $D/m/f > /dev/null & c=$!
sleep 35; timeout 20 dmsetup resume opwctl; wait $c; echo CAT rc=$?
sleep 2; kill $w; wait $w; sed 's/^/WAIT /' $D/wait
timeout 20 umount $D/m; timeout 20 dmsetup remove opwctl; losetup -d $L; rm -f $D/img
ls /sys/kernel/tracing/instances
N
)
grep -E '^(FAST|WAIT|CAT|SETUP)' <<<"$out" | cut -c1-300
if grep -qE '^FAST OPWATCH samples=[0-9]+ slow=0 stalls=0 ' <<<"$out" && grep -qE '^WAIT OPWATCH .* stalls=1 longest_s=3[3-7]\.' <<<"$out"; then
    echo "OPWATCH_CONTROL PASS"
else
    echo "$out"; echo "OPWATCH_CONTROL FAIL"; exit 1
fi
