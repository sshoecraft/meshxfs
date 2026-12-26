#!/bin/bash
# tests/lun_pool_adopt_logged_out_lap.sh — one lap of the control or the fix of
# D-LUN-POOL-ADOPTS-A-LUN-ITS-NODES-WERE-LOGGED-OUT-OF-SO-MKFS-FINDS-NO-DEVICE.
#
#   ARM=ctl|fix tests/lun_pool_adopt_logged_out_lap.sh <label>
#     [MXFS_GROUP=g2 MXFS_NODE_LIST=test1,test2 MXFS_CONFIG=2/disk/caw/direct]
#
# The case: a group's finished pool allocation is still bound on the target
# (its initiator group lists the nodes), and one node has been logged out of
# that target with its node record deleted, as the comparison benchmark's
# attach did (iscsiadm -m node -u; -o delete).  The lap makes that case itself:
# it powers the group up, finds the LUN still bound to exactly these nodes
# (tools/lun_pool.sh lookup --nodes), and logs the first node out of its target
# and deletes the record, then checks the device is gone from that node
# (EXPOSED).  Then one prep_cluster through run.sh, as a board would run it:
#   ARM=ctl  LUN_POOL_ADOPT_VERIFY=0: the pool adopts the LUN on the target's
#            word, as before the fix.  Expected: the prep fails its mkfs,
#            'FS_PREP_FAIL: <dev> is not a block device' (the 2026-10-28 and -29
#            failures).
#   ARM=fix  the default: the pool asks each node, finds the first one without
#            the device, releases the allocation and binds it afresh, which logs
#            every node in.  Expected: 'still bound on the target ... releasing
#            it to bind afresh' and 'prep_cluster OK'.
# A lap in which the device did not disappear from the node, or in which no LUN
# was found bound to these nodes, is UNEXPOSED and grades neither arm.
#
# budget: the power-up under scripts/lab_power.sh's own bound (<= 120 s for two
# domains) + the logout (30 s) + run.sh's prep under its own 300 s budget = 450 s
# for the whole lap; every step below carries its own timeout.
set -u
LABEL=${1:?usage: ARM=ctl|fix tests/lun_pool_adopt_logged_out_lap.sh <label>}
ARM=${ARM:?ARM=ctl or ARM=fix}
case "$ARM" in ctl|fix) ;; *) echo "ARM is ctl or fix, not $ARM" >&2; exit 2 ;; esac
GROUP=${MXFS_GROUP:-g2}
NODES=${MXFS_NODE_LIST:-test1,test2}
CONFIG=${MXFS_CONFIG:-2/disk/caw/direct}
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_pooladopt_$LABEL
mkdir -p "$OUT"
N1=${NODES%%,*}
say() { echo "$*" | tee -a "$OUT/lap.log"; }
say "=== lun_pool_adopt_logged_out_lap label=$LABEL arm=$ARM group=$GROUP nodes=$NODES config=$CONFIG $(date -u +%FT%TZ) ==="

# the host power lock another lane's power-up holds is waited out by lab_power.sh
# (at most its BOOT_S, 240 s) and recorded; lap_wait_bounded takes that wait out
# of the 150 s (D-LAB-POWER-HOST-LOCK-WAIT-COUNTED-AGAINST-LAP-POWER-UP-BOUNDS)
. tests/lib/lap_wait_bound.sh
lap_wait_bounded 150 $((150 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "group:$GROUP" > "$OUT/power.log" 2>&1 < /dev/null
pwrc=$?
say "STAGE power rc=$pwrc waited=$(lap_wait_total "$OUT/power.waits")s ($(tail -1 "$OUT/power.log" | cut -c1-120))"

line=$(timeout 30 tools/lun_pool.sh lookup --nodes "$NODES" 2>&1)
id=$(sed -n 's/.* id=\([^ ]*\).*/\1/p' <<<"$line")
tgt=$(sed -n 's/.* target=\([^ ]*\).*/\1/p' <<<"$line")
dev=$(sed -n 's/.* dev=\([^ ]*\).*/\1/p' <<<"$line")
say "STAGE lookup id=${id:-none} target=${tgt:-none} dev=${dev:-none}"
if [ -z "$id" ] || [ -z "$tgt" ] || [ -z "$dev" ]; then
    say "RESULT: UNEXPOSED label=$LABEL arm=$ARM reason=no-LUN-bound-to-$NODES"
    exit 0
fi

timeout 30 tools/mxfs_sshpass.sh "$N1" "iscsiadm -m node -T $tgt -u >/dev/null 2>&1; iscsiadm -m node -T $tgt -o delete >/dev/null 2>&1; sleep 2; d=\$(readlink -f $dev 2>/dev/null); [ -b \"\$d\" ] && echo DEV_STILL_THERE || echo DEV_GONE; iscsiadm -m session 2>&1 | grep -c $tgt" \
    > "$OUT/logout.log" 2>&1 < /dev/null
if grep -aq '^DEV_GONE' "$OUT/logout.log"; then
    say "EXPOSED $N1 logged out of $tgt and its record deleted; $dev is gone from it"
else
    say "RESULT: UNEXPOSED label=$LABEL arm=$ARM reason=device-still-on-$N1 ($(grep -a -E '^DEV_' "$OUT/logout.log" | tail -1))"
    exit 0
fi

verify=1; [ "$ARM" = ctl ] && verify=0
t0=$(date +%s)
LUN_POOL_ADOPT_VERIFY=$verify MXFS_GROUP= MXFS_NODE_LIST= ./run.sh "$CONFIG" --group "$GROUP" prep_cluster > "$OUT/prep.log" 2>&1 < /dev/null
prc=$?
wall=$(( $(date +%s) - t0 ))
say "STAGE prep rc=$prc wall=${wall}s LUN_POOL_ADOPT_VERIFY=$verify"
grep -a -E 'lun_pool: |FS_PREP_FAIL|not a block device|prep_cluster OK|ABORT|PREP FAIL' "$OUT/prep.log" | head -8 | sed 's/^/    /' | tee -a "$OUT/lap.log"

rebind=0; grep -aq 'still bound on the target .* releasing it to bind afresh' "$OUT/prep.log" && rebind=1
nodev=0; grep -aq 'is not a block device' "$OUT/prep.log" && nodev=1
ok=0; grep -aq 'prep_cluster OK' "$OUT/prep.log" && [ "$prc" = 0 ] && ok=1
if [ "$ARM" = ctl ]; then
    if [ "$nodev" = 1 ] && [ "$ok" = 0 ]; then v=REPRODUCED; else v=NOT-REPRODUCED; fi
else
    if [ "$rebind" = 1 ] && [ "$ok" = 1 ] && [ "$nodev" = 0 ]; then v=PASS; else v=FAIL; fi
fi
say "RESULT: $v label=$LABEL arm=$ARM prep_rc=$prc rebind=$rebind nodev=$nodev prep_ok=$ok wall=${wall}s evidence=$OUT"
