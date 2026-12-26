#!/bin/bash
# tests/caw_kill_purge_lap.sh <label>
#
# D-FOURKN-MERGE-CONTROL-LAPS-OVERRAN-130S-SLOW-MOUNTS-AND-BUSY-UNMOUNTS: the proof that caw_settle_skip_init_clean
# (dlm/v5_mount.c) does not cost the guarantee the own-slot settle gives -- no untracked bit of a slot index survives
# a mount.  Two pool nodes, MXFS_CONFIG (default 2/disk/caw/direct4k), the arm's MXFS_EXTRA_MODARGS on every load:
#   1  prep, both mounted; B creates and writes a 40-file witness directory, synced, and holds its locks (its cached
#      EX tenures); B is destroyed holding them.
#   2  A recovers B: A's kernel window must carry a dead-node CAW purge of B's slot index that purged > 0
#      (P-CAW-PURGE-WALL mask=<B's bit> ... purged=N, N > 0) and A must read all 40 witness files with their content.
#   3  B powered up and mounted again (the same arm): its window names what its own-slot settle did --
#      P226-SETTLE-SKIPPED-INIT-CLEAN (the cut) or the settle's scan (P226-SETTLE-DEFERRED / its 0xa purge wall).
#   4  B rewrites every witness file and A reads each back: every lock B held before its death is taken again with
#      no stall (a bit of B's index left behind would block it), inside the bound.
#   5  both unmount; a cold chk_mxfs -n to a real verdict (rc 8 'not a verdict' -> one clean mount/unmount, again).
# RESULT: PASS (every clause), FAIL (the clauses it names), ABORT (an instrument).  The line carries arm= and
#   skipped= (whether B's remount skipped the settle).
# Env: ARM (a label for the line: control or cut), MXFS_EXTRA_MODARGS (passed to the prep and B's remount).
# Bound (derived): power-ups 2 x 102 s (+ host lock, recorded) + prep 300 + witness 60 + recovery wait 180 + B's mount
#   180 + rewrite/readback 120 + unmounts 2 x 110 + chk 2 x 130 + mounts for chk 2 x 180 + captures 80 = 1964 s; bound 2000.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
ARM=${ARM:-unnamed}
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
A=${MXFS_NODE_LIST%%,*}; B=${MXFS_NODE_LIST#*,}; B=${B%%,*}
[ -n "$A" ] && [ -n "$B" ] && [ "$A" != "$B" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes need two pool nodes"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-2/disk/caw/direct4k}
case "$MXFS_CONFIG" in */disk/*) TRANSPORT=caw ;; *) TRANSPORT=tcp ;; esac
MNT=/mnt/shared
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_cawkillpurge_${ARM}_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL arm=$ARM stage=$1 evidence=$OUT"; exit 2; }
KO=/src/$TREE/mxfs.ko; KO_MD5=$(md5sum mxfs.ko | awk '{print $1}')
if [ -n "${MXFS_KO:-}" ] && [ -r "$MXFS_KO" ]; then KO=$MXFS_KO; KO_MD5=$(md5sum "$MXFS_KO" | awk '{print $1}'); fi
MA=${MXFS_EXTRA_MODARGS:-}
echo "=== caw_kill_purge_lap label=$LABEL arm=$ARM modargs='$MA' config=$MXFS_CONFIG A=$A B=$B $(date -u +%FT%TZ) ==="

prep_mount() {  # <node> <dev> <tag>
    local mk="CKP-$3-$LABEL-$$"
    rsx 200 "$1" "echo '$mk' > /dev/kmsg; MXFS_DEV='$2' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_RETIRE_CONTRACT='' MXFS_EXTRA_MODARGS='$MA' timeout 180 bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1; echo PREP_RC=\$?" > "$OUT/mount_$3.txt"
    capture_require "$OUT/mount_$3.txt" '^NODE_PREP_(OK|FAIL)' "the mount ($3) on $1"
    window_into "$OUT/win_$3.txt" "$1" 40 "$mk"
}
umount_node() {  # <node> <tag>
    value_now_into urc "$1" 110 "$OUT/umount_$2.txt" '^UMOUNT_RC=[0-9]+$' "the unmount on $1" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
    ck "$2: $1 unmounted" "${urc#UMOUNT_RC=}" 0
}

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" "$B" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A $B"
ensure_src_or_abort "$A" "$B"
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
DEV=$(rs 15 "$A" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
BDEV=$(rs 15 "$B" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
[ -n "$DEV" ] && [ -n "$BDEV" ] || abort device "no mxfs mount on $A or $B after the prep"
BSLOT=$(rs 15 "$B" "dmesg | grep -o 'claimed heartbeat slot [0-9]*' | tail -1 | grep -o '[0-9]*\$'" | tr -d '\r\n')
case "$BSLOT" in ''|*[!0-9]*) abort slot "no heartbeat slot claim in $B's log" ;; esac
BMASK=$(printf '0x%x' $((1 << BSLOT)))
echo "STAGE B=$B slot=$BSLOT mask=$BMASK sole=${SOLE:-0}"
# SOLE=1: A unmounts first, so B dies as the only member and no survivor purges its index: the next mount of B's
# slot (B's own, an own-stamp reclaim of an ACTIVE record) is what must find B's bits and drop or retain them.
if [ "${SOLE:-0}" = 1 ]; then
    umount_node "$A" sole
fi

# 1. B's witness, synced, then B dies holding its locks
rsx 60 "$B" "mkdir -p $MNT/w_b && cd $MNT/w_b && for i in \$(seq 1 40); do echo wb\$i > f\$i; done; sync -f $MNT/w_b; cat f1 f40 > /dev/null; echo WB_DONE" > "$OUT/witness_b.txt" 2>&1
capture_require "$OUT/witness_b.txt" '^WB_DONE' "the witness on $B"
MKA="CKP-recover-$LABEL-$$"
rs 10 "$A" "echo '$MKA' > /dev/kmsg" > /dev/null
# KILL_IN_UMOUNT_MS=N: B starts its unmount and is destroyed N ms later, inside the teardown (its release-all,
# drain or slot release), so the record it leaves is whatever the teardown had reached.
if [ -n "${KILL_IN_UMOUNT_MS:-}" ]; then
    rs 10 "$B" "echo CKP-umount-start > /dev/kmsg; (setsid nohup timeout 60 umount $MNT > /dev/null 2>&1 &); echo UMOUNT_STARTED" > "$OUT/umount_kill_b.txt" 2>&1
    sleep "$(awk -v ms="$KILL_IN_UMOUNT_MS" 'BEGIN { printf "%.3f", ms / 1000 }')"
fi
timeout 20 virsh -c qemu:///system destroy "$B" > "$OUT/destroy_b.txt" 2>&1
[ "$(timeout 15 virsh -c qemu:///system domstate "$B" 2>/dev/null | head -1)" = "shut off" ] || abort destroy "$B did not shut off"
echo "STAGE $B destroyed holding its locks (+$(el)s)"

# 2. A recovers B: the purge of B's index, and B's files (not in SOLE mode: nobody is left to recover B)
if [ "${SOLE:-0}" != 1 ]; then
rsx 200 "$A" "n=0; for t in \$(seq 1 90); do n=\$(timeout 30 ls $MNT/w_b 2>/dev/null | wc -l); [ \"\$n\" = 40 ] && break; sleep 2; done; ok=0; for i in \$(seq 1 40); do [ \"\$(timeout 20 cat $MNT/w_b/f\$i 2>/dev/null)\" = wb\$i ] && ok=\$((ok+1)); done; echo PEER_N=\$n PEER_OK=\$ok" > "$OUT/peer.txt" 2>&1
capture_require "$OUT/peer.txt" '^PEER_N=' "the recovery read on $A"
window_into "$OUT/win_recover.txt" "$A" 40 "$MKA"
pur=$(grep -aoE "P-CAW-PURGE-WALL mask=$BMASK [^-]*purged=[0-9]+" "$OUT/win_recover.txt" | grep -oE 'purged=[0-9]+' | cut -d= -f2 | sort -n | tail -1)
echo "STAGE A recovered B: max purged on B's index=${pur:-none} $(grep -a '^PEER_N' "$OUT/peer.txt")"
# killed inside its unmount, B may have released some or all of its bits first: the purge is reported, not required
[ -z "${KILL_IN_UMOUNT_MS:-}" ] && ckge "A's dead-node purge of B's index removed B's lock bits" "${pur:-0}" 1
ck "A reads all 40 of B's witness files" "$(field "$OUT/peer.txt" PEER_N)" 40
ck "every witness file has its content" "$(field "$OUT/peer.txt" PEER_OK)" 40
fi

# 3. B back, the same arm
lap_wait_bounded 102 $((102 + 240)) "$OUT/power_b.waits" scripts/lab_power.sh up "$B" < /dev/null > "$OUT/power_b.log" 2>&1 || abort power-b "power-up of $B"
ensure_src_or_abort "$B"
prep_mount "$B" "$BDEV" b2
ck "$B mounted again" "$(grep -ac '^NODE_PREP_OK' "$OUT/mount_b2.txt")" 1
skipped=$(grep -ac 'P226-SETTLE-SKIPPED-INIT-CLEAN' "$OUT/win_b2.txt")
echo "STAGE $B remount: settle skipped=$skipped deferred=$(grep -ac 'P226-SETTLE-DEFERRED' "$OUT/win_b2.txt") | $(grep -aE 'own-slot reclaim|P226|P225|P-CAW-OWN-RECLAIM-CERT' "$OUT/win_b2.txt" | sed 's/.*mxfs: //' | cut -c1-110 | tr '\n' '|')"
# The clean-table certificate (caw_own_reclaim_cert): the record of the slot B died in was ACTIVE (SOLE) or zeroed
# by A's recovery, so a remount that takes that slot again carries no certificate and runs the own-slot reclaim.
# A remount that takes another slot may skip it on that slot's mkfs certificate (its index never held a bit).
# an own-stamp reclaim does not print 'claimed heartbeat slot'; P-HB-AT-CLAIM names the slot on every claim path
B2SLOT=$(grep -ao 'claimed heartbeat slot [0-9]*' "$OUT/win_b2.txt" | tail -1 | grep -o '[0-9]*$')
[ -n "$B2SLOT" ] || B2SLOT=$(grep -ao 'P-HB-AT-CLAIM slot=[0-9]*' "$OUT/win_b2.txt" | tail -1 | grep -o '[0-9]*$')
cert=$(grep -ac 'P-CAW-OWN-RECLAIM-CERT' "$OUT/win_b2.txt")
own=$(grep -aoE 'own-slot reclaim: dropped [0-9]+ stale PR/CR entries, RETAINED [0-9]+' "$OUT/win_b2.txt" | tail -1)
own_n=$(( $(echo "$own" | grep -oE 'dropped [0-9]+' | grep -oE '[0-9]+' || echo 0) + $(echo "$own" | grep -oE 'RETAINED [0-9]+' | grep -oE '[0-9]+' || echo 0) ))
echo "STAGE $B remount slot=${B2SLOT:-unread} (died in $BSLOT) cert=$cert own_reclaim='${own:-none}'"
if [ "${B2SLOT:-}" = "$BSLOT" ]; then
    ck "B's remount of the slot it died in has no clean-table certificate" "$cert" 0
fi
if [ "${SOLE:-0}" = 1 ]; then
    ck "B's remount took the slot it died in (an own-stamp reclaim)" "${B2SLOT:-unread}" "$BSLOT"
    ckge "B's own-slot reclaim found its dead tenancy's bits (dropped + retained)" "$own_n" 1
    prep_mount "$A" "$DEV" a2
    ck "$A mounted again" "$(grep -ac '^NODE_PREP_OK' "$OUT/mount_a2.txt")" 1
fi

# 4. B takes every lock it held again: rewrite, and A reads back
rsx 130 "$B" "cd $MNT/w_b && t0=\$(date +%s); ok=0; for i in \$(seq 1 40); do timeout 20 sh -c \"echo b2_\$i > f\$i\" && ok=\$((ok+1)); done; sync -f $MNT/w_b; echo REWRITE_OK=\$ok REWRITE_S=\$((\$(date +%s) - t0))" > "$OUT/rewrite.txt" 2>&1
capture_require "$OUT/rewrite.txt" '^REWRITE_OK=' "the rewrite on $B"
rsx 130 "$A" "ok=0; for i in \$(seq 1 40); do [ \"\$(timeout 20 cat $MNT/w_b/f\$i 2>/dev/null)\" = b2_\$i ] && ok=\$((ok+1)); done; echo READBACK_OK=\$ok" > "$OUT/readback.txt" 2>&1
capture_require "$OUT/readback.txt" '^READBACK_OK=' "the read-back on $A"
ck "$B rewrote every file it held before its death" "$(field "$OUT/rewrite.txt" REWRITE_OK)" 40
ck "A reads every rewritten file back" "$(field "$OUT/readback.txt" READBACK_OK)" 40
ck "no fault line in B's remount window" "$(grep -acE 'Shutting down|BUG:|Oops|[Cc]orruption|P226-SETTLE-FRESH-LEFTOVER|P226-SETTLE-DEGRADED' "$OUT/win_b2.txt")" 0

# 5. unmount both, cold check to a real verdict
umount_node "$B" final; umount_node "$A" final
rsx 130 "$A" "timeout 120 /src/$TREE/tools/chk_mxfs -n $DEV > /tmp/ckp_chk.txt 2>&1; echo CHK_RC=\$?; tail -3 /tmp/ckp_chk.txt; rm -f /tmp/ckp_chk.txt" > "$OUT/chk.txt" 2>&1
capture_require "$OUT/chk.txt" '^CHK_RC=' "the cold chk_mxfs on $A"
if [ "$(field "$OUT/chk.txt" CHK_RC)" = 8 ]; then
    prep_mount "$A" "$DEV" a3; prep_mount "$B" "$BDEV" b3
    umount_node "$B" chkpass; umount_node "$A" chkpass
    rsx 130 "$A" "timeout 120 /src/$TREE/tools/chk_mxfs -n $DEV > /tmp/ckp_chk.txt 2>&1; echo CHK_RC=\$?; tail -3 /tmp/ckp_chk.txt; rm -f /tmp/ckp_chk.txt" > "$OUT/chk.txt" 2>&1
    capture_require "$OUT/chk.txt" '^CHK_RC=' "the second cold chk_mxfs on $A"
fi
ck "cold chk_mxfs -n" "$(field "$OUT/chk.txt" CHK_RC)" 0
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) arm=$ARM sole=${SOLE:-0} kill_in_umount_ms=${KILL_IN_UMOUNT_MS:-none} skipped=$skipped cert=$cert b2slot=${B2SLOT:-unread} own_reclaim=${own_n} purged=${pur:-none} peer_ok=$(field "$OUT/peer.txt" PEER_OK) rewrite_ok=$(field "$OUT/rewrite.txt" REWRITE_OK) readback_ok=$(field "$OUT/readback.txt" READBACK_OK) chk_rc=$(field "$OUT/chk.txt" CHK_RC) fails=$fails wall=$(el)s label=$LABEL evidence=$OUT"
[ $fails = 0 ]
