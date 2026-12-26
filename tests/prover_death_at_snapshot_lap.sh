#!/bin/bash
# tests/prover_death_at_snapshot_lap.sh <configuration> pool
#
# Run from a lap queue with '#@pool 4' (or more): the VMs come from tools/vm_pool.sh in
# MXFS_POOL_NODES; the first four are used.  ARM=ctl|fix sets dl_holder_cert_revoked (0|1) on every
# node at run time.
#
# THE DEFECT: D-4TCP-TWO-DEATHS-BACK-TO-BACK-MANIFEST-NEVER-SEALS-SURVIVORS-STALL-OVER-120S.  Node A
# proves node B's fence, so B's recovery descriptor stands at SNAPSHOTTING with A as its attempt-lease
# holder, and A dies before it seals B's fence-time manifest.  A survivor certifies A, and A's seal
# barrier waits for B, which no survivor has sealed.  B's elected replayer judges A UNKNOWN ('holder's
# own record still stands in its slot': a fence descriptor keeps its victim's identity in the sector)
# and never takes B's attempt over, so neither manifest seals and the survivors stall for good
# (lapq_pfzd5 lines 10 and 18: 121 s and still pending).  dl_holder_cert_revoked=1 lets the takeover
# judge read the durable certificate in A's own slot as proof that A's incarnation is revoked.
#
# THE SCHEDULE.  Roles by claimed slot: B is the highest slot, the other three survive its death.
#   1. fresh prep (run.sh prep_cluster), each node's build, slot, node id and switches recorded; the
#      arm's dl_holder_cert_revoked written on all four and read back;
#   2. a kernel-log follower on every node; tests/mpath/pathload.py on every node (acknowledged files
#      in a manifest off the filesystem), each node's clock offset measured;
#   3. rman_inject=4 on the three survivors: whichever proves B's fence holds 12 s at SNAPSHOTTING,
#      after the certificate and before the manifest (dlm/v5_mount.c v5_rman_snapshot; one-shot).
#      It widens the window a slow drive opens naturally (one prover's collect -> seal took 11.3 s in
#      lapq_rrc4w1 lap 7) so the second death lands inside it every lap;
#   4. B destroyed (virsh destroy);
#   5. A = the survivor whose followed log shows 'P-RMAN-INJECT slot=<B's slot> ... mode=4'; the two
#      others' rman_inject cleared at once; R, the lower slot of the two left and so B's elected
#      replayer, gets dbg_death_fence_delay_ms=4000 so the other one certifies A (lapq_pfzd5's shape:
#      when R certified A itself, its own dead set held A revoked and it took B over, pds1b4 lap 3);
#      A's window read, then A destroyed inside its hold;
#   6. the two left watched for up to RECOVER_S (default 150) for both slots' recovery
#      (P163-RECOVERY-COMPLETE on the replayer, P163-RECOVERED on the other), then their windows read;
#   7. the loads stopped; every manifest read back on a survivor with its caches dropped; both
#      survivors unmounted and chk_mxfs -n run cold; A and B started again.
#
# Grading (written before any lap runs):
#   EXPOSED   A's last window holds 'P-RMAN-INJECT slot=<B>' and no 'P236-FENCE-SEALED slot=<B>', and
#             a survivor names A as B's attempt holder (ATTEMPT-BUSY owner=<A> or HOLDER-STATE
#             holder=<A>), and A was certified by the survivor that is NOT R while R was elected to
#             replay B.  Without it the lap is INCONCLUSIVE (exit 2): the second death missed the
#             window and nothing about either arm was shown.
#   ctl       REPRODUCED (exit 0) when exposed and either slot is not recovered on both survivors
#             within 30 s of A's destroy, with 'P238-FENCE-HOLDER-STATE slot=<B> ... record still
#             stands', no P-RMAN-SNAPSHOT-TAKEOVER for B, and the cycle itself: P-RMAN-SNAPSHOT-PENDING
#             for A's slot and P-TAUTH-SEAL-BARRIER-FAIL on a survivor; NOT-REPRODUCED (exit 1)
#             otherwise.
#   fix       PASS (exit 0) when exposed, a survivor took B's attempt over (P-RMAN-SNAPSHOT-TAKEOVER
#             slot=<B>), both slots are recovered on both survivors, every survivor's stall AFTER
#             THE SECOND DEATH is under 30 000 ms and not OPEN (the longest part of any completion
#             gap after A's destroy, up to the loads' stop: tests/pds_regrade.py --ops; the
#             director's ruling, because the window from B's destroy holds B's detection and the
#             deliberate 12 s inject hold), every read-back is bad=0 missing=0, chk_mxfs -n is
#             clean, and no survivor lost its filesystem; FAIL (exit 1) otherwise.  The whole-window
#             stall (stall_max, pathload.py stall from B's destroy) is printed for every lap.
#   Both arms set dl_holder_cert_revoked and dl_tko_proven_nowait together (ctl 0, fix 1): with the
#   first at 0 no takeover happens, so the second is inert there; the fix arm is the build's
#   defaults for both.  In the ctl arm a read-back that times out on a stuck survivor is
#   UNVERIFIED, not an ABORT.
#   Any read-back bad or missing is CORRUPTION (exit 5) in either arm; any survivor shutdown,
#   withdrawal or self-fence is printed as survivor_lost=<n> and is a defect in either arm.
#
# Bound for a lap queue line (derived): prep 300 s (run.sh prep_cluster at 4 nodes) + builds, slots
# and switches 40 s + the arm 20 s + followers 25 s + the loads and their warm-up 35 s + the inject
# 15 s + B's death to A's hold <= 90 s (heartbeat expiry ~15-20 s, fence and certificate) + A's
# window 25 s + destroy 20 s + RECOVER_S 150 s + the windows 50 s + stopping the loads 20 s + the
# read-backs in parallel 150 s + the unmounts 100 s + chk_mxfs 200 s + scripts/lab_power.sh up 250 s
# (its BOOT_S 240) = 1490 s; 1500 s.  A timeout IS a failure.
#
# Exit: 0 PASS / REPRODUCED; 1 FAIL / NOT-REPRODUCED; 2 ABORT or INCONCLUSIVE; 3 prep failed;
# 5 CORRUPTION.
set -u
CONFIG=${1:-}
GROUP=${2:-}
ARM=${ARM:-}
RECOVER_S=${RECOVER_S:-150}
# R's hold on A's death: the two left declared A dead within 0.05 s of each other in every lapq_pds2b4
# lap, so 2.5 s lets the other certify first; 4 s (pds2b4) stood in R's critical path as test time
RDELAY=${RDELAY:-2500}
case "$ARM" in ctl) REV=0 ;; fix) REV=1 ;; *) echo "PDS_FAIL ARM must be ctl or fix (got '$ARM')"; exit 2 ;; esac
[ -n "$CONFIG" ] && [ "$GROUP" = pool ] || { echo "PDS_FAIL usage: ARM=ctl|fix $0 <configuration> pool, from a lap queue with '#@pool 4'"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "PDS_FAIL MXFS_POOL_NODES is empty: run this from a lap queue with '#@pool 4'"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
set -- ${MXFS_POOL_NODES//,/ }
[ $# -ge 4 ] || { echo "PDS_FAIL the pool handed $# nodes [$MXFS_POOL_NODES]; the lap needs 4"; exit 2; }
ALL="$1 $2 $3 $4"
MNT=${MXFS_MNT:-/mnt/shared}
P=/sys/module/mxfs/parameters
stamp=$(date -u +%Y%m%dT%H%M%SZ)
LABEL="pds-$stamp-$ARM"
OUT="/mxfs/evidence/prover_death/${stamp}_${CONFIG//\//-}_$ARM"
mkdir -p "$OUT" || { echo "PDS_FAIL cannot make $OUT"; exit 2; }
. tests/lib/rig.sh
fails=0
KFILE=/root/pds_kmsg.txt
STOP=/run/pds_pathload.stop
LOSS='Shutting down filesystem\|P131-SELF-FENCE\|P-PR-SELFFENCE\|P-WITHDRAW-RELALL\|P290-AUTH-CLOSED'
MARK="PDS-MARK-$stamp"
say() { echo "[$(date -u +%T)] $*" | tee -a "$OUT/summary.txt"; }
result() {  # <verdict> <exit> [fields]
    say "PDS config=$CONFIG arm=$ARM verdict=$1 ${3:-} evidence=$OUT"
    echo "RESULT: $1 label=$LABEL ${3:-} evidence=$OUT"
    exit "$2"
}
say "PDS_LAP_START config=$CONFIG arm=$ARM nodes=[$ALL] recover_s=$RECOVER_S evidence=$OUT"
say "$(timeout 20 tools/rig_sda_io.sh status 2>&1 | tr '\n' ' ')"

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1
prep_rc=$?
[ "$prep_rc" = 0 ] || result PREP-FAILED 3 "prep_rc=$prep_rc"

# ── 1. build, slot, node id and switches; the arm
declare -A SLOT NID
SV=""
for n in $ALL; do
    value_now_into info "$n" 20 "$OUT/info_$n.txt" '^INFO ' "the build, slot and switches on $n" \
        "echo INFO sv=\$(cat /sys/module/mxfs/srcversion) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) inject_w=\$(test -w $P/rman_inject && echo 1 || echo 0) rev_w=\$(test -w $P/dl_holder_cert_revoked && echo 1 || echo 0) \$(dmesg | grep -ao 'claimed heartbeat slot [0-9]* for node [0-9]*' | tail -1 | awk '{print \"slot=\" \$4 \" nid=\" \$7}')"
    say "INFO $n $info"
    [[ "$info" == *" m=1 inject_w=1 rev_w=1 "* ]] || result ABORT 2 "stage=info($n: not mounted, or rman_inject/dl_holder_cert_revoked not writable)"
    s=$(grep -ao 'slot=[0-9]*' <<<"$info" | cut -d= -f2); id=$(grep -ao 'nid=[0-9]*' <<<"$info" | cut -d= -f2)
    v=$(grep -ao 'sv=[0-9A-F]*' <<<"$info" | cut -d= -f2)
    [ -n "$s" ] && [ -n "$id" ] && [ -n "$v" ] || result ABORT 2 "stage=info($n logged no slot claim or build)"
    [ -z "$SV" ] && SV=$v
    [ "$v" = "$SV" ] || result ABORT 2 "stage=build($n runs $v, not $SV)"
    SLOT[$n]=$s; NID[$n]=$id
done
read -r B <<< "$(for n in $ALL; do echo "${SLOT[$n]} $n"; done | sort -n | tail -1 | awk '{print $2}')"
SURV=$(for n in $ALL; do [ "$n" != "$B" ] && printf '%s ' "$n"; done)
SB=${SLOT[$B]}
say "ROLES B=$B (slot $SB node ${NID[$B]}) survivors of B=[$SURV] build=$SV"
for n in $ALL; do
    value_now_into armv "$n" 15 "$OUT/arm_$n.txt" '^ARMED ' "the arm's switches on $n" \
        "echo $REV > $P/dl_holder_cert_revoked && echo $REV > $P/dl_tko_proven_nowait && echo 0 > $P/rman_inject && echo 0 > $P/dbg_death_fence_delay_ms && echo ARMED rev=\$(cat $P/dl_holder_cert_revoked) nowait=\$(cat $P/dl_tko_proven_nowait) inject=\$(cat $P/rman_inject) delay=\$(cat $P/dbg_death_fence_delay_ms)"
    ck "$n: dl_holder_cert_revoked and dl_tko_proven_nowait are the arm's ($ARM), rman_inject and the delay clear" "$armv" "ARMED rev=$REV nowait=$REV inject=0 delay=0"
done
[ "$fails" = 0 ] || result ABORT 2 "stage=arm"

A=""; a_dead=0; b_dead=0
cleanup() {
    trap - EXIT
    local n
    for n in $ALL; do
        { [ "$n" = "$B" ] && [ "$b_dead" = 1 ]; } && continue
        { [ "$n" = "$A" ] && [ "$a_dead" = 1 ]; } && continue
        rs 15 "$n" "echo 0 > $P/rman_inject; echo 0 > $P/dbg_death_fence_delay_ms; echo 1 > $P/dl_holder_cert_revoked; touch $STOP; kill \$(cat $KFILE.pid 2>/dev/null) 2>/dev/null; rm -f $KFILE.pid" > /dev/null &
    done
    wait
    local up=""
    [ "$b_dead" = 1 ] && up="$up $B"
    [ "$a_dead" = 1 ] && up="$up $A"
    if [ -n "$up" ]; then
        timeout 250 scripts/lab_power.sh up $up < /dev/null > "$OUT/power_up.out" 2>&1
        say "CLEANUP power_up[$up ] rc=$?"
    fi
}
trap cleanup EXIT

# ── 2. followers, loads, clocks
for n in $ALL; do kmsg_follow_start "$n" "$MARK" "$KFILE"; done
for n in $ALL; do
    mkdir -p "$OUT/load_$n"
    rs 20 "$n" "rm -f $STOP; PATHLOAD_VERIFY=1 nohup setsid python3 /src/mxfs/tests/mpath/pathload.py run $n $MNT $OUT/load_$n $STOP > $OUT/load_$n/run.out 2>&1 < /dev/null &" > /dev/null
done
for n in $ALL; do clock_measure "$n" > /dev/null || result ABORT 2 "stage=clock_$n"; done
sleep 15
for n in $ALL; do
    c=$(grep -ac ' ok$' "$OUT/load_$n/ops.log" 2>/dev/null)
    [ "${c:-0}" -gt 0 ] || result ABORT 2 "stage=load_not_running_on_$n"
done
say "LOADS running on $ALL"

# ── 3. the inject on B's survivors
for n in $SURV; do
    value_now_into iv "$n" 15 "$OUT/inject_$n.txt" '^INJECT ' "rman_inject on $n" "echo 4 > $P/rman_inject && echo INJECT \$(cat $P/rman_inject)"
    ck "$n: rman_inject armed" "$iv" "INJECT 4"
done
[ "$fails" = 0 ] || result ABORT 2 "stage=inject"

# ── 4. B destroyed
tkill1=$(date +%s%3N)
timeout 20 virsh -c qemu:///system destroy "$B" > "$OUT/destroy_B.out" 2>&1; r=$?
b_dead=1
say "DESTROY B=$B rc=$r"

# ── 5. A: the survivor holding B's snapshot
i=0
while [ "$i" -lt 90 ] && [ -z "$A" ]; do
    for n in $SURV; do
        c=$(rs 10 "$n" "sed -n \"/$MARK/,\\\$p\" $KFILE | grep -ac 'P-RMAN-INJECT slot=$SB victim=.*mode=4'" | tr -dc '0-9')
        [ "${c:-0}" -ge 1 ] 2>/dev/null && { A=$n; break; }
    done
    [ -n "$A" ] || { sleep 1; i=$((i + 1)); }
done
[ -n "$A" ] || { for n in $SURV; do window_into "$OUT/win_noinject_$n.txt" "$n" 25 "$MARK" "$KFILE"; done; result INCONCLUSIVE 2 "stage=no_survivor_held_B's_snapshot_within_90s"; }
LEFT=$(for n in $SURV; do [ "$n" != "$A" ] && printf '%s ' "$n"; done)
for n in $LEFT; do rs 15 "$n" "echo 0 > $P/rman_inject" > /dev/null & done
wait
SA=${SLOT[$A]}
# R, the lowest slot of the two left, is B's elected replayer.  Its PR worker holds A's death 4 s
# (dbg_death_fence_delay_ms, TEST ONLY) so the OTHER survivor certifies A: the failing shape of
# lapq_pfzd5, where A's certifier and B's replayer were different nodes.  When R certified A itself
# its own dead set held A revoked and it took B over at once (pds1b4 lap 3).  The same in both arms.
R=$(for n in $LEFT; do echo "${SLOT[$n]} $n"; done | sort -n | head -1 | awk '{print $2}')
value_now_into dv "$R" 15 "$OUT/delay_$R.txt" '^DELAY ' "dbg_death_fence_delay_ms on $R" \
    "echo $RDELAY > $P/dbg_death_fence_delay_ms && echo DELAY \$(cat $P/dbg_death_fence_delay_ms)"
ck "$R (B's replayer): A's death held $RDELAY ms before its fence" "$dv" "DELAY $RDELAY"
window_into "$OUT/win_A_$A.txt" "$A" 25 "$MARK" "$KFILE"
tkill2=$(date +%s%3N)
timeout 20 virsh -c qemu:///system destroy "$A" > "$OUT/destroy_A.out" 2>&1; r=$?
a_dead=1
say "DESTROY A=$A (slot $SA node ${NID[$A]}) rc=$r $(( (tkill2 - tkill1) / 1000 ))s after B, left=[$LEFT]"
for n in $LEFT; do
    value_now_into iv "$n" 15 "$OUT/inject_after_$n.txt" '^INJECT ' "rman_inject cleared on $n" "echo INJECT \$(cat $P/rman_inject)"
    ck "$n: rman_inject cleared after A was found" "$iv" "INJECT 0"
done

# ── 6. the two left: both slots recovered?
recovered() {  # <window> <slot>: 1 when that window shows the slot's recovery done
    grep -aq "P163-RECOVERY-COMPLETE slot=$2 \|P163-RECOVERED slot=$2 " "$1" && echo 1 || echo 0
}
declare -A RDONE
i=0
while [ "$i" -lt "$RECOVER_S" ]; do
    alldone=1
    for n in $LEFT; do
        rs 15 "$n" "sed -n \"/$MARK/,\\\$p\" $KFILE | grep -a 'P163-RECOVERY-COMPLETE slot=\|P163-RECOVERED slot='" > "$OUT/.rec_$n.txt"
        for s in $SB $SA; do
            if [ -z "${RDONE[$n.$s]:-}" ] && [ "$(recovered "$OUT/.rec_$n.txt" "$s")" = 1 ]; then RDONE[$n.$s]=$(( ($(date +%s%3N) - tkill2) )); fi
            [ -n "${RDONE[$n.$s]:-}" ] || alldone=0
        done
    done
    [ "$alldone" = 1 ] && break
    sleep 2; i=$((i + 2))
done
tend=$(date +%s%3N)
rs 15 "$R" "echo 0 > $P/dbg_death_fence_delay_ms" > /dev/null
for n in $LEFT; do window_into "$OUT/win_end_$n.txt" "$n" 30 "$MARK" "$KFILE"; done

# ── 7. loads stopped, read-backs, cold check
tstop=$(date +%s%3N)
for n in $LEFT; do rs 15 "$n" "touch $STOP" > /dev/null & done
wait
sleep 5
for n in $ALL; do
    awk 'NF == 2 && $1 ~ /^[0-9a-f]+$/ && length($1) == 64' "$OUT/load_$n/manifest" > "$OUT/load_$n/manifest.complete" 2>/dev/null
done
vbound() { echo $(( 60 + $(grep -c . "$OUT/load_$1/manifest.complete" 2>/dev/null || echo 0) / 200 )); }
set -- $LEFT
R1=$1; R2=$2
vpids=()
verify_on() {  # <writer> <reader>
    ( measure "$2" "$(vbound "$1")" "$OUT/verify_${1}_on_$2.txt" '^VERIFY files=' "the read-back of $1's manifest on $2" \
        "sync; echo 3 > /proc/sys/vm/drop_caches; python3 /src/mxfs/tests/mpath/pathload.py verify $OUT/load_$1/manifest.complete" \
        > "$OUT/verify_${1}.status" 2>&1 ) & vpids+=($!)
}
verify_on "$R1" "$R2"; verify_on "$R2" "$R1"; verify_on "$A" "$R1"; verify_on "$B" "$R2"
wait "${vpids[@]}"
# In the control the survivors stay stuck behind the unrecovered slices, so a read-back of a file
# whose lock a victim held cannot finish (pds2b4 laps 1 and 4: rc=124 on the reader).  There a
# read-back that timed out is UNVERIFIED, never a verdict and never an ABORT of the lap; in the fix
# arm, and for any other failure, it still ABORTs.
vunv=""
for n in $ALL; do
    if grep -q '^RESULT: ABORT' "$OUT/verify_$n.status"; then
        if [ "$ARM" = ctl ] && grep -q 'rc=124 ' "$OUT/verify_$n.status"; then
            vunv="$vunv $n"
        else
            cat "$OUT/verify_$n.status"; result ABORT 2 "stage=verify-$n"
        fi
    fi
done
vbad=0; vsum=""
for n in $vunv; do vsum="$vsum ${n}:UNVERIFIED"; done
for f in "$OUT"/verify_*_on_*.txt; do
    [ -e "$f" ] || continue
    fw=$(basename "$f" .txt | sed 's/^verify_\(.*\)_on_.*/\1/')
    case " $vunv " in *" $fw "*) continue ;; esac
    l=$(grep -a '^VERIFY files=' "$f" | tail -1)
    b=$(sed -n 's/.* bad=\([0-9]*\).*/\1/p' <<<"$l"); m=$(sed -n 's/.* missing=\([0-9]*\).*/\1/p' <<<"$l")
    [ "${b:-1}" = 0 ] && [ "${m:-1}" = 0 ] || vbad=$((vbad + 1))
    vsum="$vsum $(basename "$f" .txt | sed 's/^verify_//'):$(sed -n 's/.*files=\([0-9]*\) ok=\([0-9]*\) bad=\([0-9]*\) missing=\([0-9]*\).*/\1\/\2\/\3\/\4/p' <<<"$l")"
done
mxfs_dev_resolve "$R1"; DEV=$MXFS_DEV_RESOLVED
for n in $LEFT; do
    measure "$n" 60 "$OUT/umount_$n.txt" '^umount_rc=' "the unmount of $n" "timeout 45 umount $MNT; echo umount_rc=\$? mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
done
um=0
for n in $LEFT; do [ "$(grep -ao 'mounted=[0-9]*' "$OUT/umount_$n.txt" | cut -d= -f2)" = 0 ] || um=$((um + 1)); done
chk_rc=unmount-failed
if [ "$um" = 0 ]; then
    measure "$R1" 200 "$OUT/chk_cold.txt" '^chk_rc=' "the cold chk_mxfs -n on $R1" "timeout 170 /src/mxfs/tools/chk_mxfs -n $DEV > /tmp/pds_chk_$stamp.txt 2>&1; echo chk_rc=\$?; grep -a 'ERROR' /tmp/pds_chk_$stamp.txt | head -24; tail -3 /tmp/pds_chk_$stamp.txt"
    chk_rc=$(grep -ao '^chk_rc=[0-9]*' "$OUT/chk_cold.txt" | cut -d= -f2)
fi

# ── grading, from captures that crossed
WA="$OUT/win_A_$A.txt"
count_file_into a_inject "$WA" "P-RMAN-INJECT slot=$SB victim="
count_file_into a_sealed "$WA" "P236-FENCE-SEALED slot=$SB "
held=0; unknown=0; takeover=0; certrev=0; barfail=0; lost=0; sealb=0; seala=0; spend=0; nowait=0
for n in $LEFT; do
    w="$OUT/win_end_$n.txt"
    count_file_into c "$w" "P236-FENCE-ATTEMPT-BUSY slot=$SB victim=${NID[$B]} \(owner\|prover\)=${NID[$A]} "; held=$((held + c))
    count_file_into c "$w" "P238-FENCE-HOLDER-STATE slot=$SB .*holder=${NID[$A]}/"; held=$((held + c))
    count_file_into c "$w" "P238-FENCE-HOLDER-STATE slot=$SB .*record still stands"; unknown=$((unknown + c))
    count_file_into c "$w" "P-RMAN-SNAPSHOT-TAKEOVER slot=$SB "; takeover=$((takeover + c))
    count_file_into c "$w" "durable certificate fencing exactly its incarnation"; certrev=$((certrev + c))
    count_file_into c "$w" "P-TAUTH-SEAL-BARRIER-FAIL"; barfail=$((barfail + c))
    count_file_into c "$w" "P-RMAN-SNAPSHOT-PENDING slot=$SA "; spend=$((spend + c))
    count_file_into c "$w" "P-TKO-PROVEN-NOWAIT slot=$SB "; nowait=$((nowait + c))
    count_file_into c "$w" "$LOSS"; lost=$((lost + c))
    count_file_into c "$w" "P236-FENCE-SEALED slot=$SB "; sealb=$((sealb + c))
    count_file_into c "$w" "P236-FENCE-SEALED slot=$SA "; seala=$((seala + c))
done
rec=""; nrec=0; rec30=0
for n in $LEFT; do
    for s in $SB $SA; do
        r=${RDONE[$n.$s]:-none}
        rec="$rec $n/slot$s:$r"
        [ "$r" != none ] && { nrec=$((nrec + 1)); [ "$r" -le 30000 ] && rec30=$((rec30 + 1)); }
    done
done
stalls=""; smax=0
for n in $LEFT; do
    off=$(clock_off "$n")
    l=$(python3 tests/mpath/pathload.py stall "$OUT/load_$n/ops.log" $(( tkill1 + off )) $(( tend + off )))
    m=$(sed -n 's/.*max_ms=\([0-9]*\).*/\1/p' <<<"$l")
    stalls="$stalls $n:${m:-none}ms"
    [ -n "$m" ] && [ "$m" -gt "$smax" ] && smax=$m
done
# the survivors' stall AFTER THE SECOND DEATH (the record's bar; director's ruling 2026-11-09): the
# longest part of any completion gap that lies after A's destroy, up to when the loads were stopped;
# OPEN when a survivor completed nothing after A's destroy, or nothing in the last 20 s before the
# stop (tests/pds_regrade.py)
astalls=""; amax=0; aopen=0
for n in $LEFT; do
    off=$(clock_off "$n")
    l=$(python3 tests/pds_regrade.py --ops "$OUT/load_$n/ops.log" $(( tkill2 + off )) $(( tstop + off )))
    m=$(sed -n 's/.*max_ms=\([0-9]*\).*/\1/p' <<<"$l"); o=$(sed -n 's/.*open=\([01]\).*/\1/p' <<<"$l")
    [ -n "$m" ] && [ -n "$o" ] || result ABORT 2 "stage=after_stall_$n raw=[$l]"
    astalls="$astalls $n:$([ "$o" = 1 ] && echo 'OPEN>=')${m}ms"
    [ "$m" -gt "$amax" ] && amax=$m
    [ "$o" = 1 ] && aopen=1
done
certA=""
for n in $LEFT; do grep -aq "P236-FENCE-CERTIFIED slot=$SA " "$OUT/win_end_$n.txt" && certA="$certA$n"; done
count_file_into r_repl "$OUT/win_end_$R.txt" "replay dead node [0-9]*'s log slice $SB\$\|replay pending slice $SB "
exposed=0
[ "$a_inject" -ge 1 ] && [ "$a_sealed" = 0 ] && [ "$held" -ge 1 ] && [ -n "$certA" ] && [ "$certA" != "$R" ] && [ "$r_repl" -ge 1 ] && exposed=1
fields="srcversion=$SV B=$B/slot$SB A=$A/slot$SA certifier_A=${certA:-none} replayer_B=$R r_elected_B=$r_repl a_inject=$a_inject a_sealed_B=$a_sealed exposed=$exposed held_by_A=$held"
fields="$fields holder_record_stands=$unknown holder_cert_revoked=$certrev takeover_B=$takeover sealed_B=$sealb sealed_A=$seala"
fields="$fields seal_barrier_fails=$barfail snapshot_pending_A=$spend recovered_ms_after_A=[${rec# }] stalls=[${stalls# }] stall_max=$smax"
fields="$fields stall_after_second_death=[${astalls# }] after_max=$amax after_open=$aopen takeover_nowait=$nowait"
fields="$fields survivor_lost=$lost verify=[${vsum# }] chk_rc=$chk_rc"
[ "$vbad" = 0 ] || result CORRUPTION 5 "$fields"
[ "$exposed" = 1 ] || result INCONCLUSIVE 2 "$fields"
if [ "$ARM" = ctl ]; then
    if [ "$rec30" -lt 4 ] && [ "$unknown" -ge 1 ] && [ "$takeover" = 0 ] && [ "$spend" -ge 1 ] && [ "$barfail" -ge 1 ]; then
        result REPRODUCED 0 "$fields"
    fi
    result NOT-REPRODUCED 1 "$fields"
fi
[ "$takeover" -ge 1 ] && [ "$nrec" = 4 ] && [ "$aopen" = 0 ] && [ "$amax" -lt 30000 ] && [ "$amax" -gt 0 ] && [ "$lost" = 0 ] && [ "$chk_rc" = 0 ] \
    && result PASS 0 "$fields"
result FAIL 1 "$fields"
