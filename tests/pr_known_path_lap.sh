#!/bin/bash
# tests/pr_known_path_lap.sh <configuration> <label> -- this node's key is gone from a path it registered at mount but
# still registered on another of its nexuses: does the node find out it is fenced?
# (D-REGISTER-OF-UNKNOWN-OUTCOME-CAN-LAND-AFTER-THE-NODES-FENCE-AND-IS-TRUSTED, part (b): pr_known_path_check.)
#
# WHY.  A REGISTER whose outcome the node never learned can execute at the target after a peer's PREEMPT AND ABORT
# of the node's key (lapq_prlate3, 3 of 3), leaving the key on that one nexus.  The node's check for "am I fenced"
# (dlm/scsipr.c mxfs_scsipr_fenced_check, run when its writes hit RESERVATION CONFLICT) reads READ FULL STATUS and
# matches the key's VALUE on any nexus, so it reads "registered" (P277-RESV-ANOMALY) and the node stays mounted, writing
# down the nexus that holds the late registration, until 150 conflicts (MXFS_RESV_CONFLICT_AMBIGUOUS_CAP).
# pr_known_path_check=1 asks each path registered at mount whether its own nexus still holds the key.  Before that
# check can run, the abandoned-write fence's round must not settle it: prkp1 line 5 measured the first conflicting write
# start a round that collapsed the map onto nexus a (P-MPF-ROUND proving=1 verdict=COLLAPSED), after which nothing
# conflicted and V ran on the late registration.  mp_fence_known_conflict=1 ends such a round FENCED instead; MPF=0 is
# its control (mpf_fenced= / mpf_collapsed= count the verdicts).
#
# SHAPE (V = the first pool node, mounted alone; W = the second, unmounted, used only to read the target's state):
#   1. both nodes unmount MXFS; path devices resolved by portal; V sets pr_known_path_check=CHECK and mounts.
#   2. V's key read from P-PR-PATHS-REGISTERED (registered=2: both paths known).  A write load starts on V (64 KiB
#      direct writes every 0.2 s for LOAD_S).
#   3. THE STATE: V's own userspace sends PREEMPT AND ABORT naming V's key down path a (sg_persist, bypassing MXFS).
#      PREEMPT naming the issuer's own key removes it from every other nexus and keeps the issuing one, so the key
#      ends on nexus a only and path b's registration is gone: exactly what a peer's fence followed by a late REGISTER
#      landing on nexus a leaves, in one command and with nothing of MXFS's map told.
#   4. W reads FULL STATUS: V's key must be on exactly one nexus (else INVALID).
#   5. Up to WITHDRAW_S: V's kernel log for P277-PR-KNOWN-PATH-PREEMPTED, P277-RESV-ANOMALY, P277-FENCED-SELF-WITHDRAW,
#      'hutting down filesystem'.
#   6. Cleanup: V unmounts (bounded); every registration of V's key goes (V unregisters on both paths); READ KEYS
#      shows none.
#
# RESULT: PASS|EXPOSED|INVALID|ABORT check=<CHECK> mpf= mpa= mount_rc= registered= key= preempt_rc= kv_v= kv_after=
#   undone_line= known_line= anomaly_lines= mpf_fenced= mpf_collapsed= withdraw_ms= withdraw_line= shutdown_line=
#   bug_lines= keys_left= out=<dir>
#   PASS: V withdrew (P277-FENCED-SELF-WITHDRAW) within WITHDRAW_S of the preempt, through either mechanism: the
#     abandoned-write fence's round undid the late registration (P-MPF-LATE-REGISTRATION-UNDONE, mp_fence_known_conflict)
#     and the inspection found the key gone, or the inspection asked the known paths (P277-PR-KNOWN-PATH-PREEMPTED,
#     pr_known_path_check).  undone_line= and known_line= say which.
#   EXPOSED: no withdrawal and no filesystem shutdown within WITHDRAW_S (the node keeps its mount with a nexus whose
#     registration it cannot tell from a late one).  Expected of MPF=0 (the round collapses onto the late nexus) and
#     of MPA=0 CHECK=0 (no round; the key reads present).
#   INVALID: the mount failed or did not register on both paths, the preempt failed, the key was seen on one nexus by
#     neither V's read right after the preempt nor W's and V did not undo it, or V withdrew or shut down with neither
#     mechanism's line.
#   MPA=0 (mp_abandoned_fence off) isolates part (b): the conflicts reach the inspection with no round in between.
#   Raw outputs under /mxfs/evidence/<ts>_prkp_<label>/.
#
# BOUNDS (per lap, after the queue's prep): unmount 2 x 60 s worst; setup ~15 s; mount ~15 s; preempt + read ~5 s;
#   the watch WITHDRAW_S 30 s (a withdrawal after the first inspection takes ~1-3 s: 3 conflicts, then the check);
#   cleanup ~40 s: 230 s whole.
#
# Env: CHECK (0|1, required), MPF (mp_fence_known_conflict to set on V; unset = the module's), MPA (mp_abandoned_fence, likewise), WITHDRAW_S (30), LOAD_S (40), MXFS_NODE_LIST (from the lap queue's #@pool line),
#      MXFS_DEV (/dev/mapper/mpatha), MXFS_MNT (/mnt/shared), MXFS_MOUNT_OPTS.
set -u
cd "$(dirname "$0")/.." || exit 2
CONFIG=${1:?usage: pr_known_path_lap.sh <configuration> <label>}
LABEL=${2:?usage: pr_known_path_lap.sh <configuration> <label>}
CHECK=${CHECK:-}
case "$CHECK" in 0|1) ;; *) echo "RESULT: ABORT label=$LABEL stage=args (CHECK is 0 or 1)"; exit 2 ;; esac
case "$CONFIG" in */mpath*) ;; *) echo "RESULT: ABORT label=$LABEL stage=args ($CONFIG is not a multipath configuration)"; exit 2 ;; esac
WITHDRAW_S=${WITHDRAW_S:-30}
MPF=${MPF:-}
MPA=${MPA:-}
LOAD_S=${LOAD_S:-40}
DEV=${MXFS_DEV:-/dev/mapper/mpatha}
MNT=${MXFS_MNT:-/mnt/shared}
MOPT=${MXFS_MOUNT_OPTS:+-o $MXFS_MOUNT_OPTS}
NODES_CSV=${MXFS_NODE_LIST:-}
[ -n "$NODES_CSV" ] || { echo "RESULT: ABORT label=$LABEL stage=pool (no MXFS_NODE_LIST: run it from a lap queue with a '#@pool' line)"; exit 2; }
read -r V W rest <<< "${NODES_CSV//,/ }"
[ -n "${W:-}" ] || { echo "RESULT: ABORT label=$LABEL stage=pool (two nodes needed, got [$NODES_CSV])"; exit 2; }
. tools/mxfs_lab.sh
PORTAL_A="$(lab_need san a | cut -d, -f2).1"; PORTAL_B="$(lab_need san b | cut -d, -f2).1"
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_prkp_$LABEL
mkdir -p "$OUT" || exit 2
TAG="label=$LABEL check=$CHECK config=$CONFIG V=$V W=$W"
MARK="PRKP-MARK-$LABEL-$(date +%s%N)"
say() { echo "$(date -u +%FT%T.%3NZ) $*" | tee -a "$OUT/log"; }
on() {  # <node> <timeout s> <command>: the command on the node, its output only
    timeout "$2" tools/mxfs_sshpass.sh "$1" "$3" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you'
}
vklog() {  # V's kernel lines since this lap's mark, matching <ERE>
    on "$V" 20 "dmesg | awk -v m='$MARK' 'index(\$0, m) { f = 1 } f' | grep -aE '$1'"
}
KV=""
cleanup() {
    on "$V" 110 "for m in \$(awk '\$3 == \"mxfs\" { print \$2 }' /proc/mounts); do timeout 60 umount \$m; echo UMOUNT \$m rc=\$?; done; echo 1 > /sys/module/mxfs/parameters/pr_known_path_check; [ -w /sys/module/mxfs/parameters/mp_fence_known_conflict ] && echo 1 > /sys/module/mxfs/parameters/mp_fence_known_conflict; echo 1 > /sys/module/mxfs/parameters/mp_abandoned_fence; echo MXFS_LEFT=\$(awk '\$3 == \"mxfs\"' /proc/mounts | wc -l); sh /src/mxfs/tests/mpath/path_heal.sh $DEV 20; echo HEAL_RC=\$?" > "$OUT/cleanup_V_umount.txt"
    [ -n "$KV" ] && on "$V" 30 "for d in $VSD_A $VSD_B; do sg_turs \$d; sg_turs \$d; done > /dev/null 2>&1; for d in $VSD_A $VSD_B; do sg_persist -n --out --register --param-rk=$KV --param-sark=0 \$d; echo U=\$?; done" > "$OUT/cleanup_V.txt"
    on "$W" 30 "sg_persist -n --in --read-keys $WSD_B; sg_persist -n --in --read-reservation $WSD_B" > "$OUT/keys_end.txt"
}
abort() { say "RESULT: ABORT $TAG stage=$1 ($2) out=$OUT"; [ "${MOUNT_STARTED:-0}" = 1 ] && cleanup; exit 2; }
say "START $TAG dev=$DEV withdraw_s=$WITHDRAW_S load_s=$LOAD_S portals a=$PORTAL_A b=$PORTAL_B"

# 1. unmount MXFS on both nodes (bounded), resolve the path devices, V's switch, the mount
for n in $V $W; do
    on "$n" 60 "for m in \$(awk '\$3 == \"mxfs\" { print \$2 }' /proc/mounts); do timeout 50 umount \$m; echo UMOUNT \$m rc=\$?; done; echo MXFS_LEFT=\$(awk '\$3 == \"mxfs\"' /proc/mounts | wc -l)" > "$OUT/umount_$n.txt"
    grep -q '^MXFS_LEFT=0$' "$OUT/umount_$n.txt" || abort umount "$n still has an MXFS mount: $(tr '\n' ' ' < "$OUT/umount_$n.txt" | cut -c1-200)"
    on "$n" 20 "sh /src/mxfs/tests/mpath/pathstate.sh $DEV" > "$OUT/paths_$n.txt"
done
path_field() {  # <node> <portal> <field> [file]
    awk -v p="$2" -v f="$3" '/^PATH / { v = ""; q = ""; for (i = 2; i <= NF; i++) { split($i, kv, "="); if (kv[1] == f) v = kv[2]; if (kv[1] == "portal") q = kv[2] } if (q == p) print v }' "${4:-$OUT/paths_$1.txt}" | head -1
}
VSD_A=$(path_field "$V" "$PORTAL_A" sd); VSD_B=$(path_field "$V" "$PORTAL_B" sd)
WSD_B=$(path_field "$W" "$PORTAL_B" sd)
say "paths V a=$VSD_A b=$VSD_B; W b=$WSD_B"
[ -n "$VSD_A" ] && [ -n "$VSD_B" ] && [ -n "$WSD_B" ] || abort paths "a path device is missing (paths_*.txt)"
VSD_A=/dev/$VSD_A; VSD_B=/dev/$VSD_B; WSD_B=/dev/$WSD_B
mpf_cmd=""
[ -n "$MPF" ] && mpf_cmd="echo $MPF > /sys/module/mxfs/parameters/mp_fence_known_conflict && "
[ -n "$MPA" ] && mpf_cmd="${mpf_cmd}echo $MPA > /sys/module/mxfs/parameters/mp_abandoned_fence && "
on "$V" 20 "${mpf_cmd}echo $CHECK > /sys/module/mxfs/parameters/pr_known_path_check && echo $MARK > /dev/kmsg && echo CHECK=\$(cat /sys/module/mxfs/parameters/pr_known_path_check) MPF=\$(cat /sys/module/mxfs/parameters/mp_fence_known_conflict 2>/dev/null || echo absent) MPA=\$(cat /sys/module/mxfs/parameters/mp_abandoned_fence)" > "$OUT/switches.txt"
grep -q "^CHECK=$CHECK MPF=" "$OUT/switches.txt" || abort switches "$(tr '\n' ' ' < "$OUT/switches.txt" | cut -c1-200) (a module without pr_known_path_check?)"
MPF_NOW=$(sed -n 's/.* MPF=\([a-z0-9]*\).*/\1/p' "$OUT/switches.txt" | tail -1)
[ -z "$MPF" ] || [ "$MPF_NOW" = "$MPF" ] || abort switches "mp_fence_known_conflict reads $MPF_NOW, want $MPF"
MPA_NOW=$(sed -n 's/.* MPA=\([0-9]*\).*/\1/p' "$OUT/switches.txt" | tail -1)
[ -z "$MPA" ] || [ "$MPA_NOW" = "$MPA" ] || abort switches "mp_abandoned_fence reads $MPA_NOW, want $MPA"
TAG="$TAG mpf=$MPF_NOW mpa=$MPA_NOW"
MOUNT_STARTED=1
on "$V" 120 "t0=\$(date +%s%N); timeout 110 mount -t mxfs $MOPT $DEV $MNT; rc=\$?; echo MOUNT_RC=\$rc ms=\$(( (\$(date +%s%N) - t0) / 1000000 ))" > "$OUT/mount.txt"
MOUNT_RC=$(sed -n 's/^MOUNT_RC=\([0-9]*\).*/\1/p' "$OUT/mount.txt" | tail -1)
[ "$MOUNT_RC" = 0 ] || abort mount "$(tr '\n' ' ' < "$OUT/mount.txt" | cut -c1-200)"

# 2. V's key and its registered paths; the load
REGL=$(vklog 'P-PR-PATHS-REGISTERED' | tail -1)
echo "$REGL" > "$OUT/register_line.txt"
KV=$(sed -n 's/.* key=\(0x[0-9a-f]*\) .*/\1/p' <<< "$REGL")
REGISTERED=$(sed -n 's/.* registered=\([0-9]*\).*/\1/p' <<< "$REGL")
say "V's register line: $(cut -c1-220 <<< "$REGL")"
[ -n "$KV" ] && [ "${REGISTERED:-0}" = 2 ] || abort register "V did not register its key on both paths (registered=${REGISTERED:-none})"
on "$W" 15 "sg_persist -n --in --read-reservation $WSD_B" > "$OUT/resv_before.txt"
RTYPE=5
case "$(grep -ai 'type:' "$OUT/resv_before.txt" | head -1)" in
    *"Write Exclusive, registrants only"*) RTYPE=5 ;;
    *"Exclusive Access, registrants only"*) RTYPE=6 ;;
    *"Write Exclusive, all registrants"*) RTYPE=7 ;;
    *"Exclusive Access, all registrants"*) RTYPE=8 ;;
    *"Exclusive Access"*) RTYPE=3 ;;
    *"Write Exclusive"*) RTYPE=1 ;;
esac
on "$V" 10 "setsid sh -c 'end=\$(( \$(date +%s) + $LOAD_S )); i=0; while [ \$(date +%s) -lt \$end ]; do i=\$((i+1)); timeout 10 dd if=/dev/zero of=$MNT/prkp_load bs=64k count=1 oflag=direct conv=notrunc status=none 2>/dev/null || echo LOADERR \$i; sleep 0.2; done; echo LOAD_DONE \$i' > /root/prkp_load.txt 2>&1 < /dev/null & echo LOAD_STARTED" > "$OUT/load_start.txt"
sleep 3

# 3. THE STATE: V's key on nexus a alone
T0=$(date +%s%N)
on "$V" 20 "sg_turs $VSD_A > /dev/null 2>&1; sg_persist -n --out --preempt-abort --prout-type=$RTYPE --param-rk=$KV --param-sark=$KV $VSD_A; echo PA=\$?; sg_persist -n --in --read-full-status $VSD_A" > "$OUT/preempt_V.txt"
PA=$(sed -n 's/^PA=//p' "$OUT/preempt_V.txt" | tail -1)
on "$W" 15 "sg_persist -n --in --read-full-status $WSD_B" > "$OUT/after_preempt.txt"
KV_AFTER=$(grep -c "Key=$KV" "$OUT/after_preempt.txt")
KV_V=$(grep -c "Key=$KV" "$OUT/preempt_V.txt")  # V's own read right after its preempt
say "V's own-key preempt down path a: PA=${PA:-none} type=$RTYPE; V's key on $KV_AFTER nexus(es) after it, +$(( ($(date +%s%N) - T0) / 1000000 )) ms"

# 5. the watch
WITHDRAW_MS=none
for i in $(seq 1 "$WITHDRAW_S"); do
    vklog 'P277-FENCED-SELF-WITHDRAW|hutting down filesystem' > "$OUT/withdraw_lines.txt"
    # the ssh wrapper can leave blank lines: match the line itself, never test for a non-empty file
    if grep -aqE 'P277-FENCED-SELF-WITHDRAW|hutting down filesystem' "$OUT/withdraw_lines.txt"; then WITHDRAW_MS=$(( ($(date +%s%N) - T0) / 1000000 )); break; fi
    sleep 1
done
vklog 'P277|P-PR-KNOWN-PATH|P-MPF|hutting down filesystem|P-PR-PATH|BUG:|Oops' > "$OUT/v_lines.txt"
KNOWN=$(grep -ac 'P277-PR-KNOWN-PATH-PREEMPTED' "$OUT/v_lines.txt")
ANOM=$(grep -ac 'P277-RESV-ANOMALY' "$OUT/v_lines.txt")
WDL=$(grep -ac 'P277-FENCED-SELF-WITHDRAW' "$OUT/v_lines.txt")
SHUT=$(grep -ac 'hutting down filesystem' "$OUT/v_lines.txt")
BUGS=$(grep -acE 'BUG:|Oops' "$OUT/v_lines.txt")
MPFF=$(grep -ac 'verdict=FENCED' "$OUT/v_lines.txt"); MPFC=$(grep -ac 'verdict=COLLAPSED' "$OUT/v_lines.txt")
UNDONE=$(grep -ac 'P-MPF-LATE-REGISTRATION-UNDONE' "$OUT/v_lines.txt")
on "$V" 10 "cat /root/prkp_load.txt | tail -3; grep -c LOADERR /root/prkp_load.txt" > "$OUT/load_V.txt"
say "watch: withdraw_ms=$WITHDRAW_MS mpf_fenced=$MPFF mpf_collapsed=$MPFC known_line=$KNOWN anomaly_lines=$ANOM withdraw_lines=$WDL shutdown_lines=$SHUT bug_lines=$BUGS"

# 6. cleanup
cleanup
LEFT=$(grep -ci " ${KV}\$" "$OUT/keys_end.txt")

# the state was reached: the preempt answered GOOD and the key was seen on one nexus, by V's own read right after it
# or by W's, or V undid that registration itself before W read (prkp3 line 2: the round undid it within 0.8 s)
if [ "${PA:-x}" != 0 ] || { [ "$KV_V" != 1 ] && [ "$KV_AFTER" != 1 ] && [ "$UNDONE" -lt 1 ]; }; then
    V_=INVALID
elif [ "$WITHDRAW_MS" = none ]; then
    V_=EXPOSED
elif [ "$WDL" -ge 1 ] && { [ "$KNOWN" -ge 1 ] || [ "$UNDONE" -ge 1 ]; } && [ "$BUGS" = 0 ]; then
    V_=PASS
else
    V_=INVALID
fi
say "RESULT: $V_ $TAG mount_rc=$MOUNT_RC registered=$REGISTERED key=$KV preempt_rc=${PA:-none} kv_v=$KV_V kv_after=$KV_AFTER undone_line=$UNDONE known_line=$KNOWN anomaly_lines=$ANOM mpf_fenced=$MPFF mpf_collapsed=$MPFC withdraw_ms=$WITHDRAW_MS withdraw_line=$WDL shutdown_line=$SHUT bug_lines=$BUGS keys_left=$LEFT out=$OUT"
case "$V_" in PASS) exit 0 ;; EXPOSED) exit 1 ;; *) exit 3 ;; esac
