#!/bin/bash
# tests/sole_survivor_reload_lap.sh <label>
#
# D-SOLE-SURVIVOR-SHUTS-DOWN-ON-PEER-RESIDUE-THE-MULTI-PATH-HEALS, site 56 (MXFS_SS_RELOAD_UNLINKED_ZOMBIE,
# xfs/xfs_inode.c xfs_inode_reload_unlinked_bucket): the survivor reaches, by file handle, an open-unlinked inode a
# dead peer left on the peer's own slot bucket.  The handle open is an untrusted iget of an inode the survivor never
# had in core: nlink 0 from the platter and no in-core unlinked list, so pal/linux/xfs_export.c reloads the list.
# The multi-node step treats a zombie with no recorded bucket and no local-unlink intent as a peer's (it is not on
# any list of this node's) and returns with no walk (P85-UNL-FOREIGN-RELOAD-SKIP).  The single-node step walks
# bucket agino % 64, but every clustered insert goes to the inserter's SLOT bucket (D-0525), so for an inode whose
# agino % 64 is not the dead peer's slot bucket the walk does not find it: -EFSCORRUPTED, and xfs_export.c shuts
# the filesystem down.
#
# WHY THE SWEEP IS PARKED.  After the peer's death the survivor replays its slice and then sweeps its slot bucket
#   (xfs/xfs_mxfs_join.c mxfs_survivor_sweep_slot): every zombie on it is re-driven through inactivation and freed,
#   after which a handle names a free inode and the open is ESTALE without reaching the reload.  dbg_sweep_hold_ms
#   (TEST ONLY, existing) parks that sweep right after P97-SWEEP-START; it re-reads the switch while parked, so
#   writing 0 releases it.  The handle opens run inside that window.
# WHY THE PEER OPENS THE FILES ITSELF.  An open on the survivor would put the inodes in the survivor's cache (no
#   reload at the handle open) and defer the peer's free to the survivor; the peer's own open defers its free to
#   itself, so the zombies sit on its bucket when it dies.  The handles are taken on the peer (tests/
#   handle_reopen.py make) and carried to the survivor: a handle names an inode number and a generation only.
#
# STEPS.  Power up the two pool nodes; prep (format, module, mount).  On A: sole_survivor_count=1,
#   sole_survivor_sites all (fix) or all but bit 56 (control), dbg_sweep_hold_ms=HOLD_MS; a mark in A's log.
#     1. B makes N files in a directory of its own, takes each one's handle, unlinks each while holding it open
#        (handle_reopen.py make), and syncs (the unlinks durable in B's slice);
#     2. B is destroyed (tools/node_power.sh destroy: no unmount, no word to A);
#     3. A waits for P97-SWEEP-START (its replay of B's slice done, the sweep of B's bucket parked);
#     4. A opens every handle (handle_reopen.py open): the untrusted igets and the reloads;
#     5. A's counters for site 56; dbg_sweep_hold_ms=0 releases the sweep; A waits for P97-SWEEP-DONE and up to
#        REAP_S for the N zombies to be freed (P89-REAP-DONE);
#     6. a write and sync on A, A's kernel log from the mark;
#     7. A unmounts; chk_mxfs -n (its orphan audit line kept: bucket zombies the sweep left); B started again and
#        both mount and unmount.
# READ.
#   EXPOSED: ran_n[56] + skipped_n[56] >= 1 on A.  Otherwise RESULT: VACUOUS with the handle-open line.
#   The walk bucket and B's bucket are both printed (the P83-UNL-BUCKET-RELOAD bucket= of the control's walk; the
#     P97-SWEEP-START bucket= of B's slot), so a control lap whose files all hashed to B's bucket says so.
#   control PASS (exposed): skipped_n[56] >= 1 and the single-node step's harm: a shutdown line on A, a handle open
#     failing other than ESTALE, the write on A failing, or chk_mxfs -n not clean.
#   fix PASS: ran_n[56] >= 1, skipped_n[56] = 0, no shutdown line on A, every handle open ok or ESTALE (none
#     other), the write on A succeeds, chk_mxfs -n clean with no bucket zombie left, both nodes mount after.
# Env: ARM=control|fix (default fix), N (default 8 files), HOLD_MS (default 60000), REAP_S (default 70),
#      MXFS_CONFIG (default 2/net/mesh/direct), MXFS_NODE_LIST/MXFS_POOL_NODES.
# Bound (derived): power-up, prep_cluster and probe steps 234 (lapq_cgo1, 101 and 117 s doubled, as the difree lap);
#   steps: switches 20, B's make and sync 40, the destroy 60, the sweep wait 120 (dp8's survivors recovered 16.5-18.3
#   s after a kill; the wait's cap), the handle opens 30, counters 20, the released sweep 60, the reap REAP_S 70, the
#   write 30, kernel log 40 = 490; the closing unmount 30, chk_mxfs -n 22, B's restart and ssh 240 (its cap; ~30
#   typical), /src on B 30, two mounts 2 x 71, two unmounts 2 x 30 = 524.  Sum 234 + 490 + 524 = 1248 s.  Line
#   bound 1250 s.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
A=${MXFS_NODE_LIST%%,*}
B=$(echo "$MXFS_NODE_LIST" | cut -d, -f2)
[ -n "$A" ] && [ -n "$B" ] && [ "$A" != "$B" ] || { echo "RESULT: ABORT label=$LABEL stage=nodes two pool nodes needed (got '$MXFS_NODE_LIST')"; exit 2; }
export MXFS_CONFIG=${MXFS_CONFIG:-2/net/mesh/direct}
case "$MXFS_CONFIG" in */disk/*) TRANSPORT=caw ;; *) TRANSPORT=tcp ;; esac
ARM=${ARM:-fix}
N=${N:-8}
HOLD_MS=${HOLD_MS:-60000}
REAP_S=${REAP_S:-70}
ALL=18446744073709551615
CTL=$(python3 -c 'print((2**64 - 1) & ~(1 << 56))')
case "$ARM" in control) SITES=$CTL ;; fix) SITES=$ALL ;; *) echo "RESULT: ABORT label=$LABEL stage=args ARM must be control or fix (got '$ARM')"; exit 2 ;; esac
MNT=/mnt/shared
D=$MNT/ssrl_$LABEL
HF=/var/tmp/ssrl_h_$LABEL
PF=/var/tmp/ssrl_p_$LABEL
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_ssreload_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
KO=/src/$TREE/mxfs.ko; KO_MD5=$(md5sum mxfs.ko | awk '{print $1}')
if [ -n "${MXFS_KO:-}" ] && [ -r "$MXFS_KO" ]; then KO=$MXFS_KO; KO_MD5=$(md5sum "$MXFS_KO" | awk '{print $1}'); fi
PARAMS=/sys/module/mxfs/parameters
echo "=== sole_survivor_reload_lap label=$LABEL arm=$ARM sites=$SITES n=$N hold_ms=$HOLD_MS config=$MXFS_CONFIG A=$A B=$B ko_md5=$KO_MD5 $(date -u +%FT%TZ) ==="

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" "$B" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A,$B"
ensure_src_or_abort "$A"
ensure_src_or_abort "$B"
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
lun_of() { rs 15 "$1" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n'; }
LA=$(lun_of "$A"); LB=$(lun_of "$B")
[ -n "$LA" ] && [ -n "$LB" ] || abort device "no mxfs mount after the prep (A '$LA', B '$LB')"
# the switches back to their defaults whatever happens; a destroyed B is started again so the next lap finds it
B_DOWN=0
trap 'rs 20 "$A" "echo 0 > $PARAMS/dbg_sweep_hold_ms; echo $ALL > $PARAMS/sole_survivor_sites; echo 0 > $PARAMS/sole_survivor_count" > /dev/null; [ "$B_DOWN" = 1 ] && tools/node_power.sh start "$B" > /dev/null 2>&1; true' EXIT

mk="SSRL-$LABEL-$$"
measure "$A" 20 "$OUT/knobs.txt" '^HOLD_NOW=' "the switches on A" \
    "echo $SITES > $PARAMS/sole_survivor_sites; echo 1 > $PARAMS/sole_survivor_count; echo $HOLD_MS > $PARAMS/dbg_sweep_hold_ms; echo MULTI=\$(cat $PARAMS/sole_survivor_multi); echo SITES_NOW=\$(cat $PARAMS/sole_survivor_sites); echo HOLD_NOW=\$(cat $PARAMS/dbg_sweep_hold_ms); echo '$mk' > /dev/kmsg"
[ "$(field "$OUT/knobs.txt" SITES_NOW)" = "$SITES" ] || abort knobs "sole_survivor_sites on A reads '$(field "$OUT/knobs.txt" SITES_NOW)', not $SITES"
[ "$(field "$OUT/knobs.txt" MULTI)" = 1 ] || abort knobs "sole_survivor_multi on A reads '$(field "$OUT/knobs.txt" MULTI)', not 1 (the default this lap's arms assume)"
[ "$(field "$OUT/knobs.txt" HOLD_NOW)" = "$HOLD_MS" ] || abort knobs "dbg_sweep_hold_ms on A reads '$(field "$OUT/knobs.txt" HOLD_NOW)', not $HOLD_MS"
site56() {  # <tag>: A's two counters for site 56 (array index 56 of the comma lists)
    measure "$A" 20 "$OUT/ctr_$1.txt" '^RAN56=' "A's site-56 counters ($1)" \
        "echo RAN56=\$(cut -d, -f57 $PARAMS/sole_survivor_ran_n) SKIP56=\$(cut -d, -f57 $PARAMS/sole_survivor_skipped_n)"
}
site56 start

# 1. B's open-unlinked files, their handles, and the unlinks durable
measure "$B" 40 "$OUT/b_make.txt" '^STEP_RC=[0-9]+$' "B's make of $N open-unlinked files" \
    "mkdir -p $D && rm -f $HF $PF && (setsid nohup python3 /src/$TREE/tests/handle_reopen.py make $D $N $HF $PF 900 > /var/tmp/ssrl_make_$LABEL.out 2>&1 < /dev/null &); for i in \$(seq 1 40); do grep -q '^HANDLES' /var/tmp/ssrl_make_$LABEL.out 2>/dev/null && break; sleep 0.5; done; cat /var/tmp/ssrl_make_$LABEL.out; sync; echo B64=\$(base64 -w0 $HF); echo STEP_RC=\$?"
grep -qa "^HANDLES made=$N held=$N" "$OUT/b_make.txt" || abort make "B's make did not report $N held files: $(tr '\n' ' ' < "$OUT/b_make.txt" | cut -c1-240)"
# the whole value after 'B64=': base64 padding is '=', which field's cut would drop (lapq_ssrl1 f1: 'base64:
# invalid input' on A)
B64=$(grep -a '^B64=' "$OUT/b_make.txt" | head -1 | cut -d= -f2-)
[ -n "$B64" ] || abort make "no handle file read back from B"

# 2. B destroyed
tk=$(date +%s)
tools/node_power.sh destroy "$B" > "$OUT/kill.txt" 2>&1; krc=$?
echo "KILL $B rc=$krc" >> "$OUT/kill.txt"
[ "$krc" = 0 ] || abort kill "the destroy of $B failed: $(tr '\n' ' ' < "$OUT/kill.txt" | cut -c1-200)"
B_DOWN=1

# 3. the sweep of B's bucket started and parked
wait_for_into ws "$A" 120 "$mk" 'P97-SWEEP-START'
[ "$ws" = timeout ] && abort sweep "no P97-SWEEP-START on A within 120 s of the destroy (the survivor never swept B's slot)"
echo "STAGE sweep: started ${ws}s after the poll began ($(( $(date +%s) - tk ))s after the destroy)"

# 4. the handle opens, last-made file first.  Inode chunks are 64-aligned, so B's directory is chunk index 0 and its
# first file index 1: agino % 64 = 1, which is also B's slot bucket when B holds slot 1.  Opened first, that file's
# reload walks B's own bucket, finds it, and loads every zombie of the bucket in core, so no later open reloads
# (lapq_ssrl1 c2: walk_buckets=1 b_bucket=1 site56_skipped=1, no harm: unexposed).  The last file hashes elsewhere.
measure "$A" 30 "$OUT/a_open.txt" '^HANDLE-OPEN ' "A's handle opens" \
    "echo $B64 | base64 -d | tac > $HF && timeout 25 python3 /src/$TREE/tests/handle_reopen.py open $MNT $HF"
HO=$(grep -a '^HANDLE-OPEN ' "$OUT/a_open.txt" | head -1)
HOK=$(field "$OUT/a_open.txt" ok); HST=$(field "$OUT/a_open.txt" estale); HOT=$(field "$OUT/a_open.txt" other)

# 5. counters; the sweep released; the reap
site56 after
measure "$A" 20 "$OUT/release.txt" '^HOLD_NOW=' "the sweep released on A" "echo 0 > $PARAMS/dbg_sweep_hold_ms; echo HOLD_NOW=\$(cat $PARAMS/dbg_sweep_hold_ms)"
wait_for_into wd "$A" 60 "$mk" 'P97-SWEEP-DONE'
reaped=0; i=0
while [ "$i" -lt "$REAP_S" ]; do
    reaped=$(rs 20 "$A" "dmesg | sed -n \"/$mk/,\\\$p\" | grep -ac 'P89-REAP-DONE'" | tr -dc '0-9')
    [ "${reaped:-0}" -ge "$N" ] && break
    sleep 5; i=$((i + 5))
done

# 6. a write on A, A's log
measure "$A" 30 "$OUT/a_write.txt" '^AWRITE_RC=[0-9]+$' "a write on A" "timeout 20 sh -c 'echo x > $MNT/ssrl_after_$LABEL && sync'; echo AWRITE_RC=\$?"
AWR=$(field "$OUT/a_write.txt" AWRITE_RC)
window_into "$OUT/kmsg_a.txt" "$A" 40 "$mk"
for v in ctr_after:RAN56 ctr_start:RAN56 ctr_after:SKIP56 ctr_start:SKIP56; do
    case "$(field "$OUT/${v%%:*}.txt" "${v#*:}")" in ''|*[!0-9]*) abort counters "A's site-56 counter ${v#*:} in ${v%%:*} is not a number: $(tr '\n' ' ' < "$OUT/${v%%:*}.txt" | cut -c1-120)" ;; esac
done
RAN=$(( $(field "$OUT/ctr_after.txt" RAN56) - $(field "$OUT/ctr_start.txt" RAN56) ))
SKIP=$(( $(field "$OUT/ctr_after.txt" SKIP56) - $(field "$OUT/ctr_start.txt" SKIP56) ))
fskip=$(grep -ac 'P85-UNL-FOREIGN-RELOAD-SKIP' "$OUT/kmsg_a.txt")
walks=$(grep -ac 'P83-UNL-BUCKET-RELOAD' "$OUT/kmsg_a.txt")
WB=$(grep -aoE 'P83-UNL-BUCKET-RELOAD .* bucket=[0-9]+' "$OUT/kmsg_a.txt" | grep -oE 'bucket=[0-9]+$' | cut -d= -f2 | sort -un | tr '\n' ',' | sed 's/,$//')
BB=$(grep -aoE 'P97-SWEEP-START slot=[0-9]+ bucket=[0-9]+' "$OUT/kmsg_a.txt" | head -1 | grep -oE 'bucket=[0-9]+' | cut -d= -f2)
shut=$(grep -acE 'hutting down filesystem|SHUTDOWN_CORRUPT|Internal error' "$OUT/kmsg_a.txt")
grep -aE 'P85-UNL|P83-UNL|P97-SWEEP|hutting down|Internal error|EFSCORRUPTED' "$OUT/kmsg_a.txt" | head -12 | sed 's/^/  A: /' | cut -c1-260
echo "STAGE opens: $HO site56 ran=$RAN skipped=$SKIP foreign_skip_lines=$fskip walk_lines=$walks walk_buckets=${WB:-none} b_bucket=${BB:-?} sweep_done=$wd reaped=$reaped/$N shutdown_lines=$shut a_write_rc=$AWR"

# 7. the volume
rs 100 "$A" "timeout 90 umount $MNT" > /dev/null
value_now_into r "$A" 60 "$OUT/chk_n.txt" '^CHK_RC=[0-9]+$' "the cold chk_mxfs -n on A" "timeout 50 /src/$TREE/tools/chk_mxfs -n $LA > /var/tmp/ssrl_chk_$LABEL.txt 2>&1; echo CHK_RC=\$?; grep -a 'Orphan inode audit' /var/tmp/ssrl_chk_$LABEL.txt; tail -5 /var/tmp/ssrl_chk_$LABEL.txt"
CN=${r#CHK_RC=}
ZOMB=$(grep -aoE '[0-9]+ (on unlinked buckets|bucketed zombies)' "$OUT/chk_n.txt" | head -1 | grep -oE '^[0-9]+')
b0=$(date +%s); up=no
if tools/node_power.sh start "$B" >> "$OUT/kill.txt" 2>&1; then
    while [ $(( $(date +%s) - b0 )) -lt 240 ]; do
        rs 10 "$B" "echo NODE_UP" | grep -q NODE_UP && { up=yes; break; }
        sleep 5
    done
fi
echo "RESTART $B up=$up wall=$(( $(date +%s) - b0 ))s" >> "$OUT/kill.txt"
[ "$up" = yes ] && B_DOWN=0
nm=0
if [ "$up" = yes ]; then
    ensure_src_or_abort "$B"
    for n in "$A" "$B"; do
        l=$LA; [ "$n" = "$B" ] && l=$LB
        rsx 200 "$n" "MXFS_DEV='$l' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_RETIRE_CONTRACT='' timeout 180 bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1 | tail -3; echo PREP_RC=\${PIPESTATUS[0]}" > "$OUT/mount_end_$n.txt" 2>&1
        grep -qa '^NODE_PREP_OK' "$OUT/mount_end_$n.txt" && nm=$((nm + 1))
    done
    for n in "$A" "$B"; do rs 100 "$n" "timeout 90 umount $MNT" > /dev/null; done
fi

common="arm=$ARM n=$N handle_ok=${HOK:-?} handle_estale=${HST:-?} handle_other=${HOT:-?} site56_ran=$RAN site56_skipped=$SKIP foreign_skip_lines=$fskip walk_lines=$walks walk_buckets=${WB:-none} b_bucket=${BB:-?} sweep_done=$wd reaped=$reaped shutdown_lines=$shut a_write_rc=$AWR chk_n=$CN bucket_zombies=${ZOMB:-?} b_restart=$up mounted_end=$nm/2 wall=$(el)s evidence=$OUT"
if [ $((RAN + SKIP)) -lt 1 ]; then echo "RESULT: VACUOUS label=$LABEL why=site-56-never-reached $common"; exit 3; fi
if [ "$ARM" = control ]; then
    ck "control: the sole survivor skipped site 56" "$( [ "$SKIP" -ge 1 ] && echo 1 || echo 0)" 1
    ck "control: the single-node step did harm (a shutdown, a handle open failing other than ESTALE, a failed write, or chk_mxfs -n not clean)" "$( { [ "$shut" -ge 1 ] || [ "${HOT:-1}" != 0 ] || [ "$AWR" != 0 ] || [ "$CN" != 0 ]; } && echo 1 || echo 0)" 1
    echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL control exposed=$( [ $fails = 0 ] && echo 1 || echo 0 ) $common"
    exit $( [ $fails = 0 ] && echo 0 || echo 1 )
fi
ck "fix: the sole survivor ran site 56" "$( [ "$RAN" -ge 1 ] && echo 1 || echo 0)" 1
ck "fix: and never skipped it" "$SKIP" 0
ck "fix: no shutdown on A" "$shut" 0
ck "fix: no handle open failed other than ESTALE" "${HOT:-1}" 0
ck "fix: a write on A" "$AWR" 0
ck "fix: cold chk_mxfs -n" "$CN" 0
ck "fix: no bucket zombie left after the sweep" "${ZOMB:-1}" 0
ck "fix: both nodes mount after" "$nm" 2
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL fix fails=$fails $common"
[ $fails = 0 ]
