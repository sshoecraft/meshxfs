#!/bin/bash
# tests/offline_early_take_lap.sh <label>
#
# D-OFFLINE-RUN-PRE-RESERVATION-WINDOWS-UNSEEN-OUTSIDE-SB-AND-ENVELOPE, window 2: chk_mxfs -y took its claim (and with it
# the LUN's reservation) only at its first write, so every repair it wrote was decided from reads no reservation
# covered.  A writer that registers no key and checks no mark (a released binary on another node) could write anywhere
# between those reads and the take, outside the primary superblock and the envelope that the take's second look
# re-reads, and the repair went ahead over it unseen.  tools/chk_mxfs.c THE EARLY TAKE takes the claim right after the
# snapshot for an explicit repair, before any read a repair is decided from (MXFS_OFF_EARLY_TAKE=0 is the control: the
# take at the first write, as before).  The loop harness (tests/offline_writers_check.sh CHKRACE/ADMRACE early arms)
# proved the decision against a claim-taking resize; the window itself needs a SCSI-PR LUN and a writer that checks no
# mark, which is this lap.
#
# STEPS.  Power up the two pool nodes; prep with the frozen tool set (format, module, mount); unmount both.  The tool
#   set is copied to A's and B's own disks and md5-checked.  A settling chk_mxfs -y on A.  Then for each arm (ctl with
#   MXFS_OFF_EARLY_TAKE=0, then fix with the default):
#     A patches the primary superblock's sb_fdblocks by -1000 (CRC refreshed: tools/xfs_block_patch.py), so chk_mxfs -y
#     has a repair to write.  A runs chk_mxfs -y held just before its first write (CHK_MXFS_TEST_HOLD=prewrite:20):
#     every read its repair is decided from is done.  Inside the hold B, which holds no key, reads one 4 KiB block from
#     the middle of the LUN and writes the same bytes back (O_DIRECT): an unregistered writer's write inside window 2,
#     harmless whichever way it goes.  A's run is let finish; the keys and reservation are read from B; a cold
#     chk_mxfs -n on A.
#   Last, the keys and reservation from B.
# READ (each a check line; RESULT PASS needs every one).
#   ctl DEMONSTRATED: B's write-back rc 0 (the unregistered write landed after the reads, before any reservation); no
#     'claimed ... before reading it' line in A's run (the take came at the first write).
#   fix PASS: B's write-back failed (nonzero); A's run printed 'claimed ... before reading it' and that it held the
#     LUN's reservation, both BEFORE its 'TEST HOLD at prewrite' line and before its first check line ('MXFS super').
#   Both arms: A's run ends 1 (the sb_fdblocks repair written) and the cold chk_mxfs -n after it ends 0.
#   At the end no key and no reservation.
#   ABORT: an instrument failed (a capture, the tool copy, the prep, the patch, a hold never reached).
# Env: TOOLSET (required: /mxfs/evidence/tools/<label>), MXFS_CONFIG (default 2/disk/caw/direct), MXFS_NODE_LIST /
#   MXFS_POOL_NODES (two nodes).  The module is the prep's (the queue's #@module).
# Bound (derived, as tests/offline_reserve_first_lap.sh's): power-up, prep and a few probes 234 s; tool copies 2 x 22;
#   the settle 22; each arm: the patch 10 + the 20 s hold + the run 22 + B's read and write 5 + polls 10 + a key read
#   5 + the cold check 22 = 94, x2 = 188; the last key read 5.  Sum 234 + 44 + 22 + 188 + 5 = 493 s; line bound 520.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
A=${MXFS_NODE_LIST%%,*}
B=$(echo "$MXFS_NODE_LIST" | cut -d, -f2)
[ -n "$A" ] && [ -n "$B" ] && [ "$A" != "$B" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes two pool nodes needed (got '$MXFS_NODE_LIST')"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-2/disk/caw/direct}
TOOLSET=${TOOLSET:?TOOLSET: the frozen tool set (/mxfs/evidence/tools/<label>)}
BINS="chk_mxfs resize_mxfs mkfs_mxfs mxfs_admin"
MNT=/mnt/shared
NT=/var/tmp/etake_tools_$LABEL
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_etake_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
PATCH="python3 /src/$TREE/tools/xfs_block_patch.py"
echo "=== offline_early_take_lap label=$LABEL config=$MXFS_CONFIG A=$A B=$B toolset=$TOOLSET module=$(modinfo -F srcversion "${MXFS_KO:-./mxfs.ko}" 2>/dev/null) $(date -u +%FT%TZ) ==="
( cd "$TOOLSET" && md5sum $BINS ) > "$OUT/tools.md5" 2>&1 || abort tools "no frozen tool set at $TOOLSET"

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" "$B" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A,$B"
ensure_src_or_abort "$A"
ensure_src_or_abort "$B"
MXFS_TOOLS_DIR="$TOOLSET" MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
lun_of() { rs 15 "$1" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n'; }
LA=$(lun_of "$A"); LB=$(lun_of "$B")
[ -n "$LA" ] && [ -n "$LB" ] || abort device "no mxfs mount after the prep (A '$LA', B '$LB')"
for n in "$A" "$B"; do
    value_now_into urc "$n" 110 "$OUT/umount_$n.txt" '^UMOUNT_RC=[0-9]+$' "the unmount on $n" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
    [ "${urc#UMOUNT_RC=}" = 0 ] || abort umount "the unmount on $n failed"
    measure "$n" 40 "$OUT/tools_$n.txt" '^PUSHED=' "the tool set's copy onto $n" \
        "mkdir -p $NT && cd $TOOLSET && cp -f $BINS $NT/ && cd $NT && md5sum $BINS | sed 's/^/  /'; echo PUSHED=\$?"
    diff <(awk '{print $1, $2}' "$OUT/tools.md5") <(grep -a '^  ' "$OUT/tools_$n.txt" | awk '{print $1, $2}') > /dev/null || abort tools "$n does not hold the frozen tool set ($NT)"
done

# resize_mxfs -n exits 1 by design on a volume with nothing to grow: its exit code is printed, not returned
measure "$A" 40 "$OUT/geom.txt" 'xfs_data_offset=' "the dry run's geometry on A" "timeout 30 $NT/resize_mxfs -n -v $LA 2>&1; echo GEOM_RC=\$?"
OFF=$(sed -n 's/.*xfs_data_offset=\([0-9]*\).*/\1/p' "$OUT/geom.txt" | head -1)
LBSN=$(rs 15 "$A" "blockdev --getss $LA" | tr -dc '0-9')
SZ=$(rs 15 "$B" "blockdev --getsize64 $LB" | tr -dc '0-9')
[ -n "$OFF" ] && [ -n "$LBSN" ] && [ -n "$SZ" ] || abort geom "no xfs_data_offset, sector size or LUN size"
SK=$(( SZ / 4096 / 2 ))      # a 4 KiB block in the middle of the LUN, read and written back unchanged
value_now_into src "$A" 130 "$OUT/settle.txt" '^SETTLE_RC=[0-9]+$' "the settling chk_mxfs -y on A" "timeout 120 $NT/chk_mxfs -y $LA > /dev/null 2>&1; echo SETTLE_RC=\$?"
case "${src#SETTLE_RC=}" in 0|1) ;; *) abort settle "the settling chk_mxfs -y on $A ended ${src#SETTLE_RC=}" ;; esac

keys() { measure "$B" 30 "$OUT/keys_$1.txt" '^RESV ' "the LUN's keys and reservation ($1) from B" "echo KEYS \$(sg_persist --in -k $LB 2>&1 | tail -n +3 | tr '\n' ' '); echo RESV \$(sg_persist --in -r $LB 2>&1 | tail -n +3 | tr '\n' ' ')"; }
noresv_n() { grep -ac 'NO reservation held' "$OUT/keys_$1.txt"; }
# wait_text <node> <file> <text> <bound s>: 1 once the node's file carries the text inside the bound, else 0
wait_text() {
    local t0=$(date +%s)
    while [ $(( $(date +%s) - t0 )) -lt "$4" ]; do
        [ "$(rs 15 "$1" "grep -qF -- '$3' $2 && echo Y" | tr -d '\r\n')" = Y ] && { echo 1; return; }
        sleep 1
    done
    echo 0
}
# finish_run <node> <tag>: wait for the background run's own end (60 s) and keep its output; prints its rc or 'none'
finish_run() {
    local t0=$(date +%s) rc=""
    while [ $(( $(date +%s) - t0 )) -lt 60 ]; do
        rc=$(rs 15 "$1" "cat /proc/\$(cat $NT/$2.pid)/stat >/dev/null 2>&1 && echo RUN || echo DONE" | tr -d '\r\n')
        [ "$rc" = DONE ] && break
        sleep 1
    done
    measure "$1" 20 "$OUT/run_$2.txt" '^RUN_END$' "chk_mxfs ($2)'s output" "cat $NT/$2.out; echo RUN_END"
    [ "$rc" = DONE ] || echo none
}
# start_run <node> <dev> <tag> <env>: chk_mxfs -y in the background on the node, its shell's pid in $NT/<tag>.pid, its
# output in $NT/<tag>.out ending CHK_RC=<rc> when it returns by itself
start_run() {
    local st
    st=$(rs 15 "$1" "rm -f $NT/$3.pid $NT/$3.out; nohup sh -c 'echo \$\$ > $NT/$3.pid; env $4 $NT/chk_mxfs -y $2; echo CHK_RC=\$?' > $NT/$3.out 2>&1 < /dev/null & echo STARTED" | tr -d '\r' | tail -1)
    [ "$st" = STARTED ] || abort start "chk_mxfs ($3) could not be started on $1"
}
# lineno <file> <fixed text>: the first line carrying the text, 0 when none
lineno() { local n; n=$(grep -anF -- "$2" "$1" | head -1 | cut -d: -f1); echo "${n:-0}"; }

# ---- an unregistered writer inside window 2 (after the reads, before a take at the first write) ----
arm() {
    local arm=$1 env=$2 h r
    measure "$A" 60 "$OUT/patch_$arm.txt" '^PATCHED' "the superblock patch on A ($arm)" "timeout 50 $PATCH $LA $OFF $LBSN 224 144 8 -1000 2>&1"
    start_run "$A" "$LA" "w_$arm" "CHK_MXFS_TEST_HOLD=prewrite:20 $env"
    h=$(wait_text "$A" "$NT/w_$arm.out" 'TEST HOLD at prewrite for' 40)
    [ "$h" = 1 ] || abort hold "$arm: A's run never reached the prewrite hold"
    measure "$B" 30 "$OUT/wb_$arm.txt" '^WB_RC=' "B's write-back ($arm)" \
        "echo 'etake-wb-$arm-$LABEL' > /dev/kmsg; dd if=$LB of=/tmp/etake_blk bs=4096 skip=$SK count=1 iflag=direct 2>/dev/null; echo RD_RC=\$?; dd if=/tmp/etake_blk of=$LB bs=4096 seek=$SK count=1 oflag=direct conv=notrunc 2>/tmp/etake_wb.err; echo WB_RC=\$?; tail -1 /tmp/etake_wb.err; echo CONFLICT_LINES=\$(dmesg | sed -n '/etake-wb-$arm-$LABEL/,\$p' | grep -ci 'reservation conflict')"
    [ "$(field "$OUT/wb_$arm.txt" RD_RC)" = 0 ] || abort read "$arm: B could not read the block it writes back"
    finish_run "$A" "w_$arm" > /dev/null
    eval "WB_$arm=\$(field \"\$OUT/wb_\$arm.txt\" WB_RC)"
    eval "WRC_$arm=\$(grep -ao 'CHK_RC=[0-9]*' \"\$OUT/run_w_\$arm.txt\" | tail -1 | cut -d= -f2)"
    eval "LN_EARLY_$arm=\$(lineno \"\$OUT/run_w_\$arm.txt\" 'for the repair before reading it')"
    eval "LN_RESV_$arm=\$(lineno \"\$OUT/run_w_\$arm.txt\" \"holding the LUN's reservation\")"
    eval "LN_HOLD_$arm=\$(lineno \"\$OUT/run_w_\$arm.txt\" 'TEST HOLD at prewrite for')"
    eval "LN_SUPER_$arm=\$(lineno \"\$OUT/run_w_\$arm.txt\" 'MXFS super')"
    keys "w_$arm"
    value_now_into r "$A" 60 "$OUT/chk_n_$arm.txt" '^CHK_RC=[0-9]+$' "the cold chk_mxfs -n on A ($arm)" "timeout 50 $NT/chk_mxfs -n $LA > /dev/null 2>&1; echo CHK_RC=\$?"
    eval "CN_$arm=\${r#CHK_RC=}"
}
arm ctl "MXFS_OFF_EARLY_TAKE=0"
arm fix ""
keys end; end_nores=$(noresv_n end); end_keys=$(grep -a '^KEYS ' "$OUT/keys_end.txt" | grep -aoic '0x[0-9a-f]\{16\}')

# before <a> <b>: 1 when line a exists and comes before line b (which must exist too)
before() { [ "$1" -gt 0 ] && [ "$2" -gt 0 ] && [ "$1" -lt "$2" ] && echo 1 || echo 0; }
ck "ctl: B's unregistered write-back landed after the reads (control demonstrates window 2)" "$WB_ctl" 0
ck "ctl: no claim taken before the reads" "$LN_EARLY_ctl" 0
ck "ctl: A's run wrote its repair (rc 1)" "$WRC_ctl" 1
ck "ctl: cold chk_mxfs -n after it" "$CN_ctl" 0
ck "fix: B's unregistered write-back was refused" "$( [ -n "$WB_fix" ] && [ "$WB_fix" != 0 ] && echo 1 || echo 0)" 1
ck "fix: claimed before reading, ahead of the prewrite hold" "$(before "$LN_EARLY_fix" "$LN_HOLD_fix")" 1
ck "fix: the reservation held ahead of the prewrite hold" "$(before "$LN_RESV_fix" "$LN_HOLD_fix")" 1
ck "fix: claimed before the first check line" "$(before "$LN_EARLY_fix" "$LN_SUPER_fix")" 1
ck "fix: A's run wrote its repair (rc 1)" "$WRC_fix" 1
ck "fix: cold chk_mxfs -n after it" "$CN_fix" 0
ck "at the end: no key and no reservation" "$end_keys$( [ "$end_nores" -ge 1 ] && echo 1 || echo 0)" 01
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fails=$fails wb=$WB_ctl/$WB_fix wrc=$WRC_ctl/$WRC_fix early=$LN_EARLY_ctl/$LN_EARLY_fix resv_fix=$LN_RESV_fix hold_fix=$LN_HOLD_fix super_fix=$LN_SUPER_fix chk_n=$CN_ctl/$CN_fix wall=$(el)s evidence=$OUT"
[ $fails = 0 ]
