#!/bin/bash
# lun_pool_drbd_guard_lap.sh — D-LUN-POOL-FRESH-BIND-LOGS-OUT-A-NODE-WHOSE-DRBD-IS-STILL-UP:
# a pool allocation that would take the disk from under an attached DRBD must be
# refused (tools/lun_pool.sh drbd_guard), and without the guard it is not.
#
# The case the record names: DRBD left up on a pair by an ended DRBD step, then
# a pool request that names one of its nodes.  The lap brings DRBD up on the
# group (scripts/drbd_rig.sh up with DRBD_RIG_NO_BASELINE=1: Primary/Primary on
# one pool LUN per node, each allocation KEPT bound once the rig exits), reads
# N1's DRBD state and its session to its backing LUN's target, then asks the
# pool for N1 alone with --block-size 4096.  N1's kept 512-byte allocation
# cannot be adopted for that, and it holds N1, so the pool must release it
# before it binds a free 4K LUN: the release logs N1 out of its DRBD's target and
# empties that target's group, which takes the disk from the running DRBD.
#   LUN_POOL_DRBD_GUARD=1 (the default, the guard): the ask is REFUSED naming the
#     DRBD minor, and N1's DRBD is still attached with its session logged in.
#   LUN_POOL_DRBD_GUARD=0 (the control): the release goes ahead: N1's session to
#     its DRBD target is gone while /proc/drbd still lists the minor with a disk
#     attached (or failed), i.e. the disk was taken from under a running DRBD.
# The ask meets the guard's release site (tools/lun_pool.sh release): N1's kept
# DRBD allocation is a finished one, so the ask releases it before it binds,
# which is the record's run.sh-prep case, and the REFUSED line must name it
# ('release of lun').  The guard's other site, cmd_alloc's fresh bind (which
# logs a node out of every target), cannot be reached through the pool while
# any allocation names the node: a live one refuses the ask outright ('<node>
# is held by lun<id>'s allocation', tools/lun_pool.sh:803) and a finished one
# is released first, through the release site.  A variant that held N1's DRBD
# LUN under a live owner measured exactly that (lapq_dgl2 laps 2-5, both arms:
# the ask refused 'test1 is held by lun01's allocation', N1 still logged in and
# UpToDate), so the bind site guards only a DRBD on a disk no allocation names
# (a target outside the pool), which this lap does not build.
# Nothing here reads the DRBD device after a cut: a DRBD 8.4 node whose backing
# disk went while attached panics on its next read
# (D-DRBD-RIG-NODE-OOPS-IN-DRBD-CHANGE-SYNC-ON-AN-LVM-READ-WHOSE-BACKING-BIO-FAILED),
# which is that record's lap, not this one.  Every lap ends with
# scripts/drbd_rig.sh down; when it cannot stop a control's damaged DRBD, the
# pair is powered off (scripts/lab_power.sh down) and the kept LUNs freed, and
# the next prep powers it up.
#
# RESULT per arm:
#   guard  PASS = exposed (N1's DRBD attached on its pool LUN before the ask) and
#          the ask refused with 'REFUSED: DRBD is attached', minor named, and
#          after it N1 still logged in to that target with the minor attached;
#          FAIL = the ask went ahead, or N1 lost the session.
#   control REPRODUCED = the ask went ahead and N1's session to the DRBD target
#          is gone with the minor still listed with a disk; NOT-REPRODUCED
#          otherwise (the hazard did not form: the lap shows nothing).
#   ABORT  = a precondition failed (DRBD not up, nothing attached, no state read).
#
# Derived bounds: scripts/drbd_rig.sh up measured 341 s (power-up, both LUNs,
# create-md, 20 GiB sync; /mxfs/evidence/drbd_rig/20261028T173314Z-up), of
# which the sync took 139 s, so 202 s without it (DRBD_RIG_SKIP_SYNC=1, the
# lap's default): 404 s, and 700 s with the sync; the hold (bind site): an
# adoption ~10 s and a state read, 140 s; the ask: a release (logout + group)
# ~10 s and a bind ~30 s measured, each twice, but tools/lun_pool.sh bounds its
# own logout at 150 s and login at 180 s, so 360 s; the state reads 20 s each;
# the cleanup: a free ~20 s and drbd_rig.sh down ~60 s, 160 s, and the
# power-down fallback lab_power.sh's own 90 s.  A caller bound of 1194 s
# (1490 s with the sync).
#
# Usage: tests/lun_pool_drbd_guard_lap.sh <label>
# Env:   MXFS_GROUP (g2) LUN_POOL_DRBD_GUARD (1) DRBD_RIG_SKIP_SYNC (1)
# Exit 0 PASS or REPRODUCED, 1 FAIL or NOT-REPRODUCED, 2 ABORT.
set -u
LABEL=${1:?label}
GROUP=${MXFS_GROUP:-g2}
ARM=${LUN_POOL_DRBD_GUARD:-1}
SITE_TEXT='release of lun'
case "$ARM" in 0|1) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (LUN_POOL_DRBD_GUARD is 0 or 1)"; exit 2 ;; esac
cd "$(dirname "$0")/.." || exit 2
. tools/mxfs_lab.sh
SSH=tools/mxfs_sshpass.sh
POOL=tools/lun_pool.sh
RES=mxfs
read -r -a NODES <<<"$(tools/mxfs_lab.sh group "$GROUP")"
[ "${#NODES[@]}" = 2 ] || { echo "RESULT: ABORT label=$LABEL stage=args (group $GROUP has ${#NODES[@]} nodes, not 2)"; exit 2; }
N1=${NODES[0]}; N2=${NODES[1]}
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_drbdguard_$LABEL
mkdir -p "$OUT"
exec > >(tee -a "$OUT/run.log") 2>&1
T0=$(date +%s)
el() { echo $(( $(date +%s) - T0 )); }
say() { echo "$(date -u +%FT%TZ) +$(el)s $*"; }
on() { timeout "$3" "$SSH" "$(lab_addr "$1")" "$2" </dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'; }
STAGE=start
ASKED=0
cleanup() {
    local rc=$?
    STAGE=cleanup
    # the lap's own allocation (the control's 4K LUN), then the rig's
    if [ "$ASKED" = 1 ]; then
        timeout 200 "$POOL" free --owner $$ > "$OUT/cleanup_free.txt" 2>&1
        say "cleanup: free of the lap's allocation rc=$? $(tail -1 "$OUT/cleanup_free.txt")"
    fi
    MXFS_GROUP=$GROUP timeout 300 scripts/drbd_rig.sh down > "$OUT/cleanup_down.txt" 2>&1
    local drc=$?
    say "cleanup: drbd_rig.sh down rc=$drc $(tail -1 "$OUT/cleanup_down.txt" | cut -c1-200)"
    if [ "$drc" != 0 ]; then
        # a DRBD whose disk was taken may not stop: power the pair off, then
        # return its kept LUNs (a node that is off answers no DRBD check)
        scripts/lab_power.sh down "$N1" "$N2" > "$OUT/cleanup_power.txt" 2>&1 < /dev/null
        say "cleanup: the pair powered off rc=$? (drbd_rig.sh down could not stop it)"
        local n id
        for n in "$N1" "$N2"; do
            id=$("$POOL" lookup --nodes "$n" 2>/dev/null | sed -n 's/.* id=\([^ ]*\).*/\1/p')
            [ -n "$id" ] && timeout 200 "$POOL" free "$id" >> "$OUT/cleanup_free.txt" 2>&1
        done
    fi
    exit $rc
}
trap cleanup EXIT
abort() { say "ABORT $*"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=$STAGE wall=$(el)s evidence=$OUT"; exit 2; }

say "=== lun_pool_drbd_guard_lap label=$LABEL arm=LUN_POOL_DRBD_GUARD=$ARM group=$GROUP N1=$N1 N2=$N2 out=$OUT ==="
grep -q 'drbd_guard()' "$POOL" || abort "$POOL has no drbd_guard (a tree without the guard)"

# ---- 1. DRBD up on the pair, its allocations kept once the rig exits
STAGE=up
# No baseline and no initial sync: the lap needs DRBD attached, UpToDate and
# Primary/Primary, and reads none of its data (DRBD_RIG_SKIP_SYNC=0 restores
# the 20 GiB sync, which stalls the pool disk under every other lane)
SKIP_SYNC=${DRBD_RIG_SKIP_SYNC:-1}
UP_BOUND=404; [ "$SKIP_SYNC" = 1 ] || UP_BOUND=700
MXFS_GROUP=$GROUP DRBD_RIG_NO_BASELINE=1 DRBD_RIG_SKIP_SYNC=$SKIP_SYNC timeout $UP_BOUND scripts/drbd_rig.sh up > "$OUT/up.log" 2>&1 < /dev/null
urc=$?
say "drbd_rig.sh up rc=$urc: $(grep -a -E 'FAIL|up: ' "$OUT/up.log" | tail -1 | cut -c1-200)"
[ "$urc" = 0 ] || abort "scripts/drbd_rig.sh up rc=$urc ($OUT/up.log)"

# ---- 2. N1's DRBD and the LUN under it, before the ask
STAGE=before
line=$("$POOL" lookup --nodes "$N1" 2>/dev/null)
ID=$(sed -n 's/.* id=\([^ ]*\).*/\1/p' <<<"$line")
TGT=$(sed -n 's/.* target=\([^ ]*\).*/\1/p' <<<"$line")
[ -n "$ID" ] && [ -n "$TGT" ] || abort "no kept allocation of $N1 alone after the rig's up ($line)"
STATE_CMD="echo DSTATE=\$(drbdadm dstate $RES 2>/dev/null); echo SESS=\$(iscsiadm -m session 2>/dev/null | grep -c -F ' $TGT '); grep -E '^ *[0-9]+: cs:' /proc/drbd 2>/dev/null | sed 's/^/PROC /'"
on "$N1" "$STATE_CMD" 20 > "$OUT/state_before.txt"
say "before: lun$ID ($TGT) under $N1's DRBD: $(tr '\n' ' ' < "$OUT/state_before.txt")"
grep -q '^DSTATE=UpToDate/' "$OUT/state_before.txt" || abort "$N1's DRBD $RES is not attached UpToDate: $(tr '\n' ' ' < "$OUT/state_before.txt")"
grep -q '^SESS=1$' "$OUT/state_before.txt" || abort "$N1 is not logged in to its DRBD LUN's target $TGT: $(tr '\n' ' ' < "$OUT/state_before.txt")"
echo "EXPOSED: $N1's DRBD $RES attached (UpToDate) on lun$ID, logged in to $TGT, before the ask"

# ---- 3. the ask: N1 alone, 4K blocks (no adoption of its 512-byte LUN)
STAGE=ask
ASKED=1
LUN_POOL_DRBD_GUARD=$ARM timeout 360 "$POOL" alloc --owner $$ --what "drbdguard-$LABEL" --block-size 4096 "$N1" > "$OUT/ask.txt" 2>&1
arc=$?
say "ask rc=$arc: $(grep -a -E 'REFUSED|POOL_LUN|lun_pool:' "$OUT/ask.txt" | tail -3 | tr '\n' ' ' | cut -c1-400)"

# ---- 4. N1 after the ask
STAGE=after
on "$N1" "$STATE_CMD" 20 > "$OUT/state_after.txt"
say "after: $(tr '\n' ' ' < "$OUT/state_after.txt")"
grep -q '^SESS=' "$OUT/state_after.txt" || abort "no state read from $N1 after the ask"
sess_after=$(sed -n 's/^SESS=//p' "$OUT/state_after.txt")
ds_after=$(sed -n 's/^DSTATE=//p' "$OUT/state_after.txt")
minor_listed=$(grep -c '^PROC  *0: cs:' "$OUT/state_after.txt")
minor_disk=$(grep '^PROC  *0: cs:' "$OUT/state_after.txt" | grep -c -v 'ds:Diskless')
refused=$(grep -a -c 'REFUSED: DRBD is attached' "$OUT/ask.txt")
named=$(grep -a 'REFUSED: DRBD is attached' "$OUT/ask.txt" | grep -c 'minor=0 ')
site_named=$(grep -a 'REFUSED: DRBD is attached' "$OUT/ask.txt" | grep -c -F "$SITE_TEXT")
# the control's ask must have gone through the release site: a release of N1's
# DRBD LUN, then the bind of a 4K LUN
released=$(grep -a -c -F "lun$ID: its finished allocation" "$OUT/ask.txt")
bound=$(grep -a -c '^POOL_LUN id=' "$OUT/ask.txt")

# ---- verdict
STAGE=verdict
if [ "$ARM" = 1 ]; then
    if [ "$arc" != 0 ] && [ "$refused" -ge 1 ] && [ "$named" -ge 1 ] && [ "$site_named" -ge 1 ] && [ "$sess_after" = 1 ] && [[ "$ds_after" == UpToDate/* ]]; then
        echo "RESULT: PASS label=$LABEL arm=guard ask_rc=$arc refused=$refused minor_named=$named site_named=$site_named sess_after=$sess_after dstate_after=$ds_after wall=$(el)s evidence=$OUT"
        exit 0
    fi
    echo "RESULT: FAIL label=$LABEL arm=guard ask_rc=$arc refused=$refused minor_named=$named site_named=$site_named sess_after=${sess_after:-?} dstate_after=${ds_after:-?} wall=$(el)s evidence=$OUT"
    exit 1
fi
if [ "$arc" = 0 ] && [ "$released" -ge 1 ] && [ "$sess_after" = 0 ] && [ "$minor_listed" = 1 ] && [ "$minor_disk" = 1 ]; then
    echo "RESULT: REPRODUCED label=$LABEL arm=control ask_rc=$arc released=$released bound=$bound sess_after=0 dstate_after=${ds_after:-?} minor_listed_with_disk=1: the disk was taken from under a running DRBD wall=$(el)s evidence=$OUT"
    exit 0
fi
echo "RESULT: NOT-REPRODUCED label=$LABEL arm=control ask_rc=$arc released=$released bound=$bound sess_after=${sess_after:-?} dstate_after=${ds_after:-?} minor_listed=$minor_listed minor_disk=$minor_disk wall=$(el)s evidence=$OUT"
exit 1
