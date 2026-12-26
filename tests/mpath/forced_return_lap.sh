#!/bin/bash
# tests/mpath/forced_return_lap.sh — the forced order of
# D-RECOVERY-EXCLUSION-RECHECK-LOOKS-FOR-THE-VICTIMS-NODE-ID-NOT-ITS-KEY: a
# fenced node's own same-boot remount registers its key INSIDE the survivor's
# recovery of its earlier mount.  Design: /mxfs/evidence/rxk_forced_order_design.txt.
#
# WHY A LAP OF ITS OWN.  In the path_fenced_return board rows the returning
# node's REGISTER follows the survivor's P163-RECOVERY-COMPLETE by 40-50 s
# (lapq_rxk3, lapq_rxk4), so the recheck never meets it; lapq_rxk1 put the
# victim's key back from a THIRD node's nexus.  Neither shows what the real
# remount does to a recovery still running, nor what a refused recovery then
# does to that mount.  A key is per boot (dlm/prledger.c
# mxfs_prledger_derive_key), so the same host mounting again in the same boot
# registers the key the fence certificate names.
#
# THE SHAPE (2 pool nodes on a multipath configuration run.sh has prepped;
# W = the first node, the survivor; V = the last, the victim):
#   1. start gate, kernel logs followed, excl_recheck_victim_key=<arm> written
#      on both nodes and dbg_replay_hold_ms=<HOLD_MS> on W, all read back;
#      the load on both nodes
#   2. V is frozen (virsh suspend: same boot, so the same key)
#   3. W fences V and parks its foreign replay AFTER the claim-site recheck
#      (P-FREPLAY-HOLD, xfs/xfs_mxfs_recovery.c; one-shot)
#   4. V is thawed, closes itself (P131-SELF-FENCE / P290-AUTH-CLOSED), its load
#      is stopped and it unmounts
#   5. LEAD_MS before the hold's nominal end V's mount is started, detached and
#      bounded (tests/mpath/forced_return_mount.sh); from then on W reads the
#      registered keys about once a second, every read bracketed by two marks
#      in W's own kernel log (FRK-<i>-b / FRK-<i>-a), so each sample is placed
#      against P-FREPLAY-HOLD-END, P239-EXCL-* and P163-RECOVERY-COMPLETE on ONE
#      clock, W's
#   6. DECIDE_MS after the hold's end is seen the verdict is read; then what the
#      mount did (rc, wall), the keys, W's recovery_blocked, a second mount
#      attempt when the first failed, both whole kernel logs kept
#
# CONTROL (arm 0) MUST SHOW the defect with the real remount: K (the
# certificate's key) registered in a sample that ended before
# P-FREPLAY-HOLD-END and in the first sample that began after
# P163-RECOVERY-COMPLETE for V's slot, absent in none between, and no
# P239-EXCL-RETURNED.  RESULT PASS control EXPOSED=1.  FALSIFIED BY
# P239-EXCL-RETURNED with the switch read back 0, or no completion with K
# shown registered (RESULT FAIL).
# FIX (arm 1) MUST SHOW on W after the hold's end: P239-EXCL-RETURNED naming K
# and P239-EXCL-LAPSED for V's slot, no P163-RECOVERY-COMPLETE for it inside
# the decide window, W mounted and not shut down.  FALSIFIED BY a completion
# with K shown registered across it.  What the refused recovery then does to
# V's mount and to the slice is MEASURED and printed, not predicted: it decides
# the mount-order rule and whether 1 can be the default.
#
# OWN-KEY WAIT (arm 2: excl_recheck_victim_key=1 and own_key_recovery_wait=1;
# arms 0 and 1 set own_key_recovery_wait=0, so they measure what they did before
# the wait existed).  The wait (dlm/v5_mount.c v5_own_key_recovery) keeps V's
# mount from registering while a recovery whose fence names its key is in
# progress.  PASS: V logs P-OWNKEY-RECOV-WAIT and then P-OWNKEY-RECOV-CLEAR; K is
# in no key sample that ended before P-FREPLAY-HOLD-END; W logs no
# P239-EXCL-RETURNED and P163-RECOVERY-COMPLETE for V's slot inside the decide
# window; V's first mount returns rc 0; W mounted, not shut down, no oops; V's
# acknowledged files read back on W.  FALSIFIED BY a V mount inside the hold with
# no P-OWNKEY-RECOV-WAIT, K registered before the hold's end, or a refused
# recovery.  W's longest stall is printed beside the other arms' (the fix arm's
# was 34 s longer than the control's in lapq_rxk5).
#
# VACUOUS (exit 3, nothing graded): no P-FREPLAY-HOLD (V1); a certificate that
# is not PREEMPT_ABORT_PROVEN_V1 (V2: the gate kind's recheck never looks for a
# victim key); the certificate's key is not the key V held at the start, or is
# W's own (V3); K in no sample that ended before the hold's end (V4: the mount
# registered late or gave the key back); the switch does not read the arm's
# value on W at the start and at the end, or dbg_replay_hold_ms does not read 0
# at the end (V5, V1); V registered by itself before the lap's mount (V6); V
# did not close itself or did not unmount in time for the mount to start
# before the hold's end.
#
# BUDGET (derived; the queue line adds the prep, 134 s the slowest of
# lapq_rxk3's eight).  gate and knobs 12 (the rows' start gate, 8-10 s) +
# warm-up 20 + clocks 3 + freeze to hold HOLD_WAIT_S 30 (detection 12-15 s,
# lib.sh; the rows measured the fence 11 s after the freeze: x 2) + the hold
# 60, which contains the thaw, V's self-fence (2.0-10.8 s measured, bound 22),
# the stop of its load (bound 20) and its unmount (bound 40, 5 s measured) +
# decide 10 (lapq_rxk3's lease-to-complete 4.63-4.97 s x 2) + what is left of
# V's first mount 30 (VMOUNT_S 38 from its start, 8 s before the hold's end:
# 2 x (8 s of hold + 5 s to complete + 5.6 s the rows' remount)) + a second
# mount 38 + captures and readbacks 30 + the read-back of V's files 60 (lib.sh
# pf_verify's floor) + keeping both logs 20 = 313 s.  Queue line: 134 + 313 =
# 447 s.  Unmeasured as a whole: record the first healthy lap's wall and
# tighten toward it.
#
# Usage, as a lap-queue line after a prep of the same configuration:
#   MXFS_CONFIG=2/net/mesh/mpath tests/mpath/forced_return_lap.sh <0|1> <label>
# Env: MXFS_NODE_LIST (the queue's pool exports it), FR_HOLD_MS (60000),
#      FR_AFTER (mount: a second mount at once when the first failed; wait: the
#      survivor is watched RETRY_WAIT_S for the refused recovery to complete by
#      itself first, which adds up to 70 s to the budget above: 383 s, 517 s a
#      queue line).  First walls, lapq_rxk5p: control 220 s, fix 380 s (91 s of
#      it waited on the host lock), prep included.
# Exit 0 PASS, 1 FAIL, 2 ABORT, 3 VACUOUS.
set -u
ARM=${1:?usage: forced_return_lap.sh <0|1|2> <label>}
LBL=${2:?label}
case $ARM in 0|1|2) ;; *) echo "RESULT: ABORT label=$LBL stage=args (the arm is 0, the control, 1, the recheck, or 2, the recheck and the own-key wait)"; exit 2 ;; esac
EXCL=1; [ "$ARM" = 0 ] && EXCL=0
OWNK=0; [ "$ARM" = 2 ] && OWNK=1
cd /src/mxfs || { echo "RESULT: ABORT label=$LBL stage=setup reason=not-on-clyde"; exit 2; }
[ -n "${MXFS_NODE_LIST:-}" ] || { echo "RESULT: ABORT label=$LBL stage=args (MXFS_NODE_LIST is not set: the lap takes its nodes from the queue's pool)"; exit 2; }
[ -n "${MXFS_CONFIG:-}" ] || { echo "RESULT: ABORT label=$LBL stage=args (MXFS_CONFIG is not set)"; exit 2; }
MXFS_NODES=$(tr ',' '\n' <<<"$MXFS_NODE_LIST" | grep -c .)
[ "$MXFS_NODES" = 2 ] || { echo "RESULT: ABORT label=$LBL stage=args (needs exactly 2 nodes, got $MXFS_NODES: $MXFS_NODE_LIST)"; exit 2; }
fr_first=${MXFS_NODE_LIST%%,*}
fr_dev=$(timeout 20 tools/mxfs_sshpass.sh "$fr_first" "awk '\$2 == \"/mnt/shared\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" 2>/dev/null < /dev/null | grep -a '^/dev/' | tail -1)
[ -n "$fr_dev" ] || { echo "RESULT: ABORT label=$LBL stage=device (no mxfs mount on $fr_first: the configuration is not prepped)"; exit 2; }
export MXFS_NODES MXFS_NODE_LIST MXFS_CONFIG MXFS_DEV=$fr_dev MXFS_RUN_ID=$LBL
ROW=forced_return
. tests/mpath/lib.sh

HOLD_MS=${FR_HOLD_MS:-60000}
LEAD_MS=8000        # V's mount starts this long before the hold's nominal end
HOLD_WAIT_S=30      # freeze to P-FREPLAY-HOLD
SELF_FENCE_S=22     # thaw to V's own closure
DECIDE_MS=10000     # the hold's end to the verdict
VMOUNT_S=38         # V's mount, from its start
RETRY_WAIT_S=70     # FR_AFTER=wait: 2 x (30.3 s between the survivor's refusals in lapq_rxk5p's fix line + 4.7 s lease-to-complete)
TAG="label=$LBL arm=$ARM config=$MXFS_CONFIG"

hexkeys() { grep -aoE '^ +0x[0-9a-f]+' "$1" | tr -d ' ' | sort -u | tr '\n' ' ' | sed 's/ $//'; }
haskey() { grep -aoE '^ +0x[0-9a-f]+' "$1" | tr -d ' ' | grep -qxF -- "$2" && echo 1 || echo 0; }
kread() {  # <tag>: the registered keys as W's nexus reads them, validated
    measure "$W" 30 "$OUT/kr_$1.txt" '^KEYS_END rc=0$' "the registered keys read on $W ($1)" "sg_persist -n -k $DEV 2>&1; echo KEYS_END rc=\$?"
}
nlog() {  # <node> <first line> <grep -E pattern> -> count in that node's followed log from that line on
    rs 10 "$1" "tail -n +$2 $KFILE | grep -acE -- '$3'" | tr -dc '0-9'
}
vacuous() { echo "  VACUOUS $2"; echo "RESULT: VACUOUS $TAG reason=$1 evidence=$OUT"; exit 3; }

main() {
PF_DEATH=1
PF_STOPS=$V
PF_KNOBS="excl_recheck_victim_key=$EXCL own_key_recovery_wait=$OWNK"
PF_NODE_KNOBS="$W:dbg_replay_hold_ms=$HOLD_MS"
PF_PARAM_READBACK="excl_recheck_victim_key own_key_recovery_wait dbg_replay_hold_ms"
echo "=== forced_return_lap $TAG W(survivor)=$W V(victim)=$V dev=$DEV hold_ms=$HOLD_MS lead_ms=$LEAD_MS $(date -u +%FT%TZ) ==="
pf_start_gate
pf_load_start
trap 'timeout 30 $VIRSH resume "$V" >/dev/null 2>&1; stop_loads "$NODES"; links_all_up; kmsg_keep; kmsg_stop' EXIT
LN_W=$(rs 15 "$W" "grep -an -- '$PFMARK' $KFILE | tail -1 | cut -d: -f1" | tr -dc '0-9')
LN_V=$(rs 15 "$V" "grep -an -- '$PFMARK' $KFILE | tail -1 | cut -d: -f1" | tr -dc '0-9')
case "$LN_W:$LN_V" in
    [1-9]*:[1-9]*) ;;
    *) echo "RESULT: ABORT $TAG stage=mark (the row's mark could not be placed in the followed logs: W=[$LN_W] V=[$LN_V]) evidence=$OUT"; exit 2 ;;
esac
echo "  INFO the row's mark is line $LN_W of $W's followed log and line $LN_V of $V's"

# 2. frozen
T0=$(now_ms)
tools/lun_pool.sh fault timeout 30 $VIRSH suspend "$V" >/dev/null 2>&1
ck "$V is frozen" "$($VIRSH domstate "$V" 2>/dev/null | head -1)" paused
[ "$fails" = 0 ] || { echo "RESULT: ABORT $TAG stage=freeze evidence=$OUT"; exit 2; }
echo "  INFO $V frozen at $(date -u +%T)"

# 3. the hold
s=$SECONDS; held=0
while [ $((SECONDS - s)) -lt "$HOLD_WAIT_S" ]; do
    c=$(nlog "$W" "$LN_W" 'P-FREPLAY-HOLD slot=')
    [ "${c:-0}" -ge 1 ] 2>/dev/null && { held=1; break; }
    sleep 1
done
TH=$(now_ms)
[ "$held" = 1 ] || vacuous nohold "$W logged no P-FREPLAY-HOLD within $HOLD_WAIT_S s of the freeze: there is no held recovery to register into"
echo "  INFO $W reached the replay hold $(( (TH - T0) / 1000 )) s after the freeze (seen at $(date -u +%T))"
kread hold
measure "$W" 30 "$OUT/W_cert.txt" '^CERT_END$' "the fence certificate lines on $W" "tail -n +$LN_W $KFILE | grep -aE 'P236-FENCE-CERTIFIED|P236-FENCEKIND|P-FREPLAY-HOLD slot=' | cut -c1-320; echo CERT_END"
SLOT=$(grep -ao 'P-FREPLAY-HOLD slot=[0-9]*' "$OUT/W_cert.txt" | tail -1 | sed 's/.*=//')
KIND=$(grep -a 'P236-FENCE-CERTIFIED' "$OUT/W_cert.txt" | tail -1 | sed -n 's/.* kind=\([A-Za-z0-9_]*\).*/\1/p')
KDEC=$(grep -a 'P236-FENCE-CERTIFIED' "$OUT/W_cert.txt" | tail -1 | sed -n 's/.* key=\([0-9]*\).*/\1/p')
case "$KDEC" in ''|*[!0-9]*) K=none ;; *) K=$(printf '0x%x' "$KDEC") ;; esac
WK=$(hexkeys "$OUT/kr_hold.txt")
VK=$(sort -u "$OUT/keys_start.txt" | grep -vxF -- "$WK" | tr '\n' ' ' | sed 's/ $//')
echo "  INFO certificate on $W: slot=${SLOT:-none} kind=${KIND:-none} key=$K; keys at the start [$(sort -u "$OUT/keys_start.txt" | tr '\n' ' ')], at the hold [$WK] (so $V held [$VK])"
[ "${KIND:-none}" = PREEMPT_ABORT_PROVEN_V1 ] || { timeout 30 $VIRSH resume "$V" >/dev/null 2>&1; vacuous "cert-kind-${KIND:-none}" "the certificate is kind ${KIND:-none}: only PREEMPT_ABORT_PROVEN_V1's recheck consults the switch"; }
if [ "$K" = none ] || [ "$K" != "$VK" ] || [ "$K" = "$WK" ]; then
    timeout 30 $VIRSH resume "$V" >/dev/null 2>&1
    vacuous cert-key "the certificate's key $K is not the one key $V held at the start [$VK], or is $W's own [$WK]"
fi

# 4. the victim returns, closes itself and unmounts
timeout 30 $VIRSH resume "$V" >/dev/null 2>&1
ck "$V is running again" "$($VIRSH domstate "$V" 2>/dev/null | head -1)" running
echo "  INFO $V thawed at $(date -u +%T), $(( ($(now_ms) - TH) / 1000 )) s into the hold"
s=$SECONDS; sf=0
while [ $((SECONDS - s)) -lt "$SELF_FENCE_S" ]; do
    c=$(nlog "$V" "$LN_V" 'P131-SELF-FENCE|P290-AUTH-CLOSED|hutting down filesystem')
    [ "${c:-0}" -ge 1 ] 2>/dev/null && { sf=1; break; }
    sleep 1
done
[ "$sf" = 1 ] || vacuous no-self-closure "$V logged no P131-SELF-FENCE, P290-AUTH-CLOSED or shutdown within $SELF_FENCE_S s of its thaw"
echo "  INFO $V closed itself $((SECONDS - s)) s after the thaw"
stop_loads "$V"
i=0; while [ $i -lt 20 ] && ! grep -aq '^PATHLOAD ' "$OUT/load_$V/run.out" 2>/dev/null; do sleep 1; i=$((i + 1)); done
echo "  INFO $V's load after the fence: $(grep -a '^PATHLOAD ' "$OUT/load_$V/run.out" 2>/dev/null | tail -1 | cut -c1-200) (waited $i s)"
mv "$OUT/load_$V/run.out" "$OUT/load_$V/run_fenced.out" 2>/dev/null
measure "$V" 50 "$OUT/vumount.txt" '^VUMOUNT rc=[0-9]+ ms=[0-9]+ mounted=[0-9]+$' "the unmount of $V" \
    "s=\$(date +%s%3N); timeout 40 umount $MNT; u=\$?; e=\$(date +%s%3N); echo VUMOUNT rc=\$u ms=\$((e-s)) mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
echo "  INFO $V $(grep -a '^VUMOUNT ' "$OUT/vumount.txt" | head -1), $(( ($(now_ms) - TH) / 1000 )) s into the hold"
[ "$(grep -a '^VUMOUNT ' "$OUT/vumount.txt" | head -1 | sed 's/ ms=[0-9]*//')" = "VUMOUNT rc=0 mounted=0" ] || vacuous umount "$V did not unmount (see $OUT/vumount.txt): it cannot mount again"
VREG_PRE=$(nlog "$V" "$LN_V" 'P-PR-PATHS-REGISTERED')
case "$VREG_PRE" in
    0) ;;
    *) vacuous "self-registered-${VREG_PRE:-unread}" "$V's kernel log shows ${VREG_PRE:-an unread number of} P-PR-PATHS-REGISTERED line(s) since the row's mark before the lap's mount: something else registered it first" ;;
esac

# 5. the same-boot mount, placed LEAD_MS before the hold's nominal end
TGT=$(( TH + HOLD_MS - LEAD_MS ))
[ "$(now_ms)" -le $(( TH + HOLD_MS - 3000 )) ] || vacuous late "$V was ready to mount only $(( ($(now_ms) - TH) / 1000 )) s into a $(( HOLD_MS / 1000 )) s hold: its REGISTER could not be shown before the hold's end"
while [ "$(now_ms)" -lt "$TGT" ]; do sleep 0.2; done
rs 15 "$V" "nohup setsid sh /src/mxfs/tests/mpath/forced_return_mount.sh $DEV $MNT $VMOUNT_S $OUT/vmount1.txt '${MXFS_MOUNT_OPTS:-}' > /dev/null 2>&1 < /dev/null &" > /dev/null
TM=$(now_ms)
echo "  INFO $V's mount started at $(date -u +%T), $(( (TM - TH) / 1000 )) s into the hold (bound $VMOUNT_S s)"
i=0; hend_ms=""; LIMIT=$(( TH + HOLD_MS + 10000 + DECIDE_MS ))
: > "$OUT/keys_timeline.txt"
while :; do
    f=$OUT/ks_$i.txt
    rsx 30 "$W" "echo FRK-$i-b > /dev/kmsg; sg_persist -n -k $DEV 2>&1; echo KEYS_END rc=\$?; echo FRK-$i-a > /dev/kmsg; echo STAT holdend=\$(tail -n +$LN_W $KFILE | grep -ac 'P-FREPLAY-HOLD-END') complete=\$(tail -n +$LN_W $KFILE | grep -ac 'P163-RECOVERY-COMPLETE') returned=\$(tail -n +$LN_W $KFILE | grep -ac 'P239-EXCL-RETURNED')" > "$f"
    capture_require "$f" '^KEYS_END rc=0$' "key sample $i on $W"
    capture_require "$f" '^STAT holdend=[0-9]+ complete=[0-9]+ returned=[0-9]+$' "the recovery state beside key sample $i on $W"
    now=$(now_ms)
    echo "$i $(haskey "$f" "$K") host_ms=$now into_hold_ms=$((now - TH)) keys=[$(hexkeys "$f")] $(grep -a '^STAT ' "$f" | tail -1)" >> "$OUT/keys_timeline.txt"
    he=$(sed -n 's/^STAT holdend=\([0-9]*\).*/\1/p' "$f" | tail -1)
    [ -n "$hend_ms" ] || { [ "${he:-0}" -ge 1 ] && hend_ms=$now; }
    [ -n "$hend_ms" ] && [ $((now - hend_ms)) -ge "$DECIDE_MS" ] && break
    [ "$now" -ge "$LIMIT" ] && break
    i=$((i + 1)); sleep 0.5
done
NS=$((i + 1))
echo "  INFO $NS key samples on $W from the mount's start; the first with K=$K registered: $(awk '$2 == 1 {print "sample " $1 " " $4; exit}' "$OUT/keys_timeline.txt")"
[ -n "$hend_ms" ] || { echo "RESULT: ABORT $TAG stage=hold-never-ended ($W logged no P-FREPLAY-HOLD-END within 10 s of the hold's nominal end) evidence=$OUT"; exit 2; }

# 6. the verdict's material: W's lines in its own order, the samples placed among them
WPAT='FRK-[0-9]+-[ab]|P239-|P236-FENCEKIND|P236-FENCE-CERTIFIED|P236-FENCE-SEALED|P238-RECOV-LEASE|P163-RECOVERY-COMPLETE|P-FREPLAY-HOLD|P277-|hutting down filesystem|BUG:|Oops|blocked for more than'
measure "$W" 60 "$OUT/W_lines.txt" '^WGREP_END$' "the kernel log of $W" "tail -n +$LN_W $KFILE | grep -aE '$WPAT' | cut -c1-400; echo WGREP_END"
awk '{print $1, $2}' "$OUT/keys_timeline.txt" > "$OUT/ks_present.txt"
awk -v slot="$SLOT" '
    FNR == NR { present[$1] = $2; next }
    { n++ }
    /P-FREPLAY-HOLD-END/ && !he { he = n }
    he && !pc && $0 ~ ("P163-RECOVERY-COMPLETE slot=" slot " ") { pc = n }
    he && !pr && /P239-EXCL-RETURNED/ { pr = n }
    match($0, /FRK-[0-9]+-[ab]/) {
        t = substr($0, RSTART + 4, RLENGTH - 4); split(t, q, "-")
        if (q[2] == "b") ib[q[1]] = n; else ia[q[1]] = n
        if (q[1] + 0 > maxi) maxi = q[1] + 0
    }
    END {
        vd = pc; if (pr && (!vd || pr < vd)) vd = pr
        pre = 0; firstpre = -1; post = -1; absent = 0
        for (i = 0; i <= maxi; i++) if ((i in ia) && he && ia[i] < he && present[i] == 1) { pre++; if (firstpre < 0) firstpre = i }
        if (vd) for (i = 0; i <= maxi; i++) if ((i in ib) && ib[i] > vd) { post = i; break }
        if (firstpre >= 0 && post >= 0) for (i = firstpre; i <= post; i++) if (present[i] != 1) absent++
        printf "ORDER hold_end_line=%d complete_line=%d returned_line=%d pre_present=%d first_pre_sample=%d post_sample=%d post_present=%s absent_between=%d samples=%d\n", he, pc, pr, pre, firstpre, post, (post >= 0 ? present[post] : "none"), absent, maxi + 1
    }' "$OUT/ks_present.txt" "$OUT/W_lines.txt" > "$OUT/order.txt"
ORD=$(cat "$OUT/order.txt")
echo "  INFO $ORD"
ofield() { sed -n "s/.* $1=\([^ ]*\).*/\1/p" <<<" $ORD"; }
PRE=$(ofield pre_present); POSTP=$(ofield post_present); ABSENT=$(ofield absent_between)
sed -n '/P-FREPLAY-HOLD-END/,$p' "$OUT/W_lines.txt" > "$OUT/W_after_hold.txt"
count_file_into returned    "$OUT/W_after_hold.txt" "P239-EXCL-RETURNED .*victim key $K is"
count_file_into returnedany "$OUT/W_after_hold.txt" 'P239-EXCL-RETURNED'
count_file_into lapsed      "$OUT/W_after_hold.txt" "P239-EXCL-LAPSED site=[^ ]* slot=$SLOT "
count_file_into novkey      "$OUT/W_after_hold.txt" 'P239-EXCL-NOVKEY'
count_file_into selfgone    "$OUT/W_after_hold.txt" 'P239-EXCL-SELFGONE'
count_file_into complete    "$OUT/W_after_hold.txt" "P163-RECOVERY-COMPLETE slot=$SLOT "
count_file_into wshut       "$OUT/W_lines.txt" 'hutting down filesystem\|P277-FENCED-SELF-WITHDRAW'
count_file_into woops       "$OUT/W_lines.txt" 'BUG:\|Oops\|blocked for more than'
echo "  INFO on $W after the hold's end (decide window $DECIDE_MS ms): excl-returned=$returnedany (naming $K: $returned) excl-lapsed=$lapsed novkey=$novkey selfgone=$selfgone recovery-complete=$complete; shutdown/withdraw lines=$wshut oops/hung=$woops"
grep -av 'FRK-' "$OUT/W_after_hold.txt" | grep -av '^WGREP_END$' | head -n 8 | cut -c1-300 | sed 's/^/    W: /'

# what the mount did, and what the refusal or the completion left behind
while ! grep -aq '^VMOUNT ' "$OUT/vmount1.txt" 2>/dev/null && [ "$(now_ms)" -lt $(( TM + (VMOUNT_S + 8) * 1000 )) ]; do sleep 1; done
VM1=$(grep -a '^VMOUNT ' "$OUT/vmount1.txt" 2>/dev/null | head -1 | cut -c1-240)
echo "  INFO $V's first mount: ${VM1:-no VMOUNT line $(( ($(now_ms) - TM) / 1000 )) s after its start (it has not returned)}"
kread post1
measure "$W" 30 "$OUT/W_blocked1.txt" '^RBLK_RC=[0-9]+ MOUNTED=[0-9]+$' "recovery_blocked and the mount on $W" \
    "cat /sys/kernel/debug/mxfs/*/recovery_blocked; rc=\$?; echo; echo RBLK_RC=\$rc MOUNTED=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
WMNT=$(sed -n 's/^RBLK_RC=[0-9]* MOUNTED=\([0-9]*\)$/\1/p' "$OUT/W_blocked1.txt" | tail -1)
count_file_into blocked1 "$OUT/W_blocked1.txt" "^slot=$SLOT reason="
echo "  INFO after the first mount: keys=[$(hexkeys "$OUT/kr_post1.txt")] K registered=$(haskey "$OUT/kr_post1.txt" "$K"); $W mounted=$WMNT recovery_blocked entries for slot $SLOT=$blocked1 $(grep -a "^slot=$SLOT " "$OUT/W_blocked1.txt" | head -1 | cut -c1-160)"
VM2="not-tried"; complete2=$complete; blocked2=$blocked1; WAITED=none
case "$VM1" in
    "VMOUNT rc=0 "*) ;;
    "") echo "  INFO no second mount: the first has not returned" ;;
    *)
        if [ "${FR_AFTER:-mount}" = wait ]; then
            # FR_AFTER=wait: no second mount at once.  lapq_rxk5p's fix line mounted again 1.8 s after the
            # first mount gave its key back, and the survivor, which had taken the lease again 0.4 s after
            # that (P238-RECOV-LEASE), met the key a second time.  Left alone, does the refused recovery
            # complete by itself once the key is gone?  Watched RETRY_WAIT_S; a mount follows only then.
            s=$SECONDS; cw=0
            while [ $((SECONDS - s)) -lt "$RETRY_WAIT_S" ]; do
                c=$(nlog "$W" "$LN_W" "P163-RECOVERY-COMPLETE slot=$SLOT ")
                [ "${c:-0}" -ge 1 ] 2>/dev/null && { cw=1; break; }
                sleep 2
            done
            WAITED="completed=$cw:$((SECONDS - s))s"
            echo "  INFO with no second mount, $W logged P163-RECOVERY-COMPLETE for slot $SLOT: $cw, $((SECONDS - s)) s after the first mount returned (watched $RETRY_WAIT_S s)"
        fi
        measure "$V" $((VMOUNT_S + 12)) "$OUT/vmount2.txt" '^VMOUNT rc=[0-9]+ ' "the second mount of $V" "sh /src/mxfs/tests/mpath/forced_return_mount.sh $DEV $MNT $VMOUNT_S - '${MXFS_MOUNT_OPTS:-}'"
        VM2=$(grep -a '^VMOUNT ' "$OUT/vmount2.txt" | head -1 | cut -c1-240)
        echo "  INFO $V's second mount: $VM2"
        kread post2
        measure "$W" 30 "$OUT/W_blocked2.txt" '^RBLK_RC=[0-9]+ MOUNTED=[0-9]+$' "recovery_blocked and the mount on $W, after the second mount" \
            "cat /sys/kernel/debug/mxfs/*/recovery_blocked; rc=\$?; echo; echo RBLK_RC=\$rc MOUNTED=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
        count_file_into blocked2 "$OUT/W_blocked2.txt" "^slot=$SLOT reason="
        measure "$W" 60 "$OUT/W_lines2.txt" '^WGREP_END$' "the kernel log of $W, after the second mount" "tail -n +$LN_W $KFILE | grep -aE '$WPAT' | cut -c1-400; echo WGREP_END"
        sed -n '/P-FREPLAY-HOLD-END/,$p' "$OUT/W_lines2.txt" > "$OUT/W_after_hold2.txt"
        count_file_into complete2 "$OUT/W_after_hold2.txt" "P163-RECOVERY-COMPLETE slot=$SLOT "
        echo "  INFO after the second mount: keys=[$(hexkeys "$OUT/kr_post2.txt")] K registered=$(haskey "$OUT/kr_post2.txt" "$K"); recovery-complete for slot $SLOT=$complete2 recovery_blocked entries=$blocked2; P239 lines on $W since the hold's end: $(grep -ac 'P239-' "$OUT/W_after_hold2.txt")"
        ;;
esac
VTOT=$(nlog "$V" "$LN_V" 'FR-VMOUNT|P131-SELF-FENCE|P290-AUTH-CLOSED|P-PR-PATHS-REGISTERED|P-PRKEY-|P305-|P239-|CAW mount|REFUSED|claimed heartbeat slot|hutting down filesystem|BUG:|Oops')
measure "$V" 60 "$OUT/V_lines.txt" '^VGREP_END$' "the kernel log of $V" "tail -n +$LN_V $KFILE | grep -aE 'FR-VMOUNT|P131-SELF-FENCE|P290-AUTH-CLOSED|P-PR-PATHS-REGISTERED|P-PRKEY-|P305-|P239-|CAW mount|REFUSED|claimed heartbeat slot|hutting down filesystem|BUG:|Oops' | cut -c1-300 | tail -n 80; echo VGREP_END"
echo "  INFO $V's lines (the last 80 of ${VTOT:-unread} matching are in $OUT/V_lines.txt); from its mount's start:"
sed -n '/FR-VMOUNT-START/,$p' "$OUT/V_lines.txt" | grep -av '^VGREP_END$' | head -n 12 | cut -c1-260 | sed 's/^/    V: /'
pf_param_readback end
PS_W=$(grep -a "^PARAM tag=start node=$W " "$OUT/params_start.txt" | sed -n 's/.* excl_recheck_victim_key=\([^ ]*\).*/\1/p')
PE_W=$(grep -a "^PARAM tag=end node=$W " "$OUT/params_end.txt" | sed -n 's/.* excl_recheck_victim_key=\([^ ]*\).*/\1/p')
HE_W=$(grep -a "^PARAM tag=end node=$W " "$OUT/params_end.txt" | sed -n 's/.* dbg_replay_hold_ms=\([^ ]*\).*/\1/p')
SV_W=$(grep -a "^PARAM tag=end node=$W " "$OUT/params_end.txt" | sed -n 's/.* srcversion=\([^ ]*\).*/\1/p')
OKS_V=$(grep -a "^PARAM tag=start node=$V " "$OUT/params_start.txt" | sed -n 's/.* own_key_recovery_wait=\([^ ]*\).*/\1/p')
OKE_V=$(grep -a "^PARAM tag=end node=$V " "$OUT/params_end.txt" | sed -n 's/.* own_key_recovery_wait=\([^ ]*\).*/\1/p')

# W's load, and V's acknowledged files where the state allows reading them
stop_loads "$NODES"
i=0; while [ $i -lt 45 ] && ! grep -aq '^PATHLOAD ' "$OUT/load_$W/run.out" 2>/dev/null; do sleep 1; i=$((i + 1)); done
echo "  INFO $W's load: $(grep -a '^PATHLOAD ' "$OUT/load_$W/run.out" 2>/dev/null | tail -1 | cut -c1-200) (waited $i s)"
WSTALL=$(python3 tests/mpath/pathload.py stall "$OUT/load_$W/ops.log" "$((T0 + $(clock_off "$W")))" "$(( $(now_ms) + $(clock_off "$W") ))" | cut -c1-200)
echo "  INFO $W's longest stall from the freeze to now: $WSTALL"
WSTALL_MS=$(grep -aoE 'max_ms=[0-9]+' <<<"$WSTALL" | head -1 | cut -d= -f2)
VWAIT=$(nlog "$V" "$LN_V" 'P-OWNKEY-RECOV-WAIT')
VCLEAR=$(nlog "$V" "$LN_V" 'P-OWNKEY-RECOV-CLEAR')
VOKBOUND=$(nlog "$V" "$LN_V" 'P-OWNKEY-RECOV-BOUND|P-OWNKEY-RECOV-AFTER-REGISTER')
VERIFIED=skipped
if [ "$complete2" -ge 1 ] && [ "${WMNT:-0}" = 1 ]; then
    PF_VERIFY_ON=$W pf_verify "$V"
    VERIFIED="files=$acked fails=$fails"
else
    echo "  INFO $V's acknowledged files are not read back: its slice is not recovered on $W (complete=$complete2), so a read of them waits on the frozen grants"
fi
kmsg_keep
kmsg_stop
MEAS="vkey=$K cert=$KIND slot=$SLOT switch_start=$PS_W switch_end=$PE_W hold_param_end=$HE_W srcversion=$SV_W pre_present=$PRE post_present=$POSTP absent_between=$ABSENT returned=$returned returned_any=$returnedany lapsed=$lapsed novkey=$novkey complete=$complete complete_later=$complete2 blocked=$blocked1 blocked_later=$blocked2 w_mounted=${WMNT:-unread} w_shut=$wshut w_oops=$woops vmount1=[$(cut -d' ' -f2-4 <<<"${VM1:-VMOUNT none}")] vmount2=[$(cut -d' ' -f2-4 <<<"$VM2")] after=${FR_AFTER:-mount} waited=[$WAITED] k_after=$(haskey "$OUT/kr_post1.txt" "$K") verify=[$VERIFIED] samples=$NS ownkey_switch=$OKS_V/$OKE_V v_ownkey_wait=${VWAIT:-unread} v_ownkey_clear=${VCLEAR:-unread} v_ownkey_bound_or_refused=${VOKBOUND:-unread} w_max_stall_ms=${WSTALL_MS:-unread} elapsed=$(( $(date +%s) - T_START ))s"
echo "=== forced_return_lap $TAG $MEAS out=$OUT $(date -u +%FT%TZ) ==="
if [ "$PS_W" != "$EXCL" ] || [ "$PE_W" != "$EXCL" ]; then vacuous switch "excl_recheck_victim_key on $W read $PS_W at the start and $PE_W at the end, not $EXCL"; fi
if [ "$OKS_V" != "$OWNK" ] || [ "$OKE_V" != "$OWNK" ]; then vacuous ownkey-switch "own_key_recovery_wait on $V read $OKS_V at the start and $OKE_V at the end, not $OWNK"; fi
[ "$HE_W" = 0 ] || vacuous hold-param "dbg_replay_hold_ms on $W reads $HE_W at the end, not 0: the hold this lap saw was not its own one-shot"
if [ "$ARM" = 2 ]; then
    ok=1
    for c in "V waited before registering (P-OWNKEY-RECOV-WAIT):${VWAIT:-0}:ge1" "V registered once the recovery ended (P-OWNKEY-RECOV-CLEAR):${VCLEAR:-0}:ge1" \
             "no bound reached and no refusal after REGISTER on V:${VOKBOUND:-x}:eq0" "K in no sample that ended before the hold's end:${PRE:-x}:eq0" \
             "no P239-EXCL-RETURNED on W:$returnedany:eq0" "the recovery completed in the decide window:$complete:ge1" \
             "W mounted:${WMNT:-0}:eq1" "W not shut down:$wshut:eq0" "no oops or hung task on W:$woops:eq0"; do
        what=${c%%:*}; rest=${c#*:}; got=${rest%%:*}; want=${rest#*:}
        case $want in
            ge1) [ "$got" -ge 1 ] 2>/dev/null && echo "  PASS $what ($got)" || { echo "  FAIL $what got=$got"; ok=0; } ;;
            eq*) [ "$got" = "${want#eq}" ] && echo "  PASS $what ($got)" || { echo "  FAIL $what got=$got want=${want#eq}"; ok=0; } ;;
        esac
    done
    case "$VM1" in "VMOUNT rc=0 "*) echo "  PASS V's first mount returned rc 0" ;; *) echo "  FAIL V's first mount: ${VM1:-none}"; ok=0 ;; esac
    case "$VERIFIED" in "files="*" fails=0") echo "  PASS V's acknowledged files read back on W ($VERIFIED)" ;; *) echo "  FAIL V's files: $VERIFIED"; ok=0 ;; esac
    echo "RESULT: $([ $ok = 1 ] && echo PASS || echo FAIL) $TAG ownkey WAITED=$ok $MEAS evidence=$OUT"
    [ $ok = 1 ]; exit $?
fi
[ "${PRE:-0}" -ge 1 ] 2>/dev/null || vacuous key-not-before-hold-end "K=$K is in no key sample that ended before P-FREPLAY-HOLD-END: $V's REGISTER was not shown inside the held recovery ($MEAS)"
if [ "$ARM" = 0 ]; then
    if [ "$complete" -ge 1 ] && { [ "$POSTP" != 1 ] || [ "$ABSENT" != 0 ]; }; then
        vacuous key-not-across "the recovery completed but K=$K is not shown registered from before the hold's end to after the completion (post_present=$POSTP absent_between=$ABSENT) ($MEAS)"
    fi
    EXPOSED=0
    [ "$returnedany" = 0 ] && [ "$complete" -ge 1 ] && [ "$POSTP" = 1 ] && [ "$ABSENT" = 0 ] && EXPOSED=1
    echo "RESULT: $([ $EXPOSED = 1 ] && [ "$woops" = 0 ] && echo PASS || echo FAIL) $TAG control EXPOSED=$EXPOSED $MEAS evidence=$OUT"
    [ $EXPOSED = 1 ] && [ "$woops" = 0 ]; exit $?
fi
ok=1
[ "$returned" -ge 1 ] && [ "$lapsed" -ge 1 ] && [ "$complete" = 0 ] && [ "${WMNT:-0}" = 1 ] && [ "$wshut" = 0 ] && [ "$woops" = 0 ] || ok=0
echo "RESULT: $([ $ok = 1 ] && echo PASS || echo FAIL) $TAG fix REFUSED=$ok $MEAS evidence=$OUT"
[ $ok = 1 ]; exit $?
}
main 2>&1 | tee "$OUT/row.log"
exit "${PIPESTATUS[0]}"
