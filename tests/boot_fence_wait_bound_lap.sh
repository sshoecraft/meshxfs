#!/bin/bash
# tests/boot_fence_wait_bound_lap.sh <arm control|blocked|deadline|off> <label> [config]
#
# For D-BOOTSTRAP-FENCE-WAIT-UNBOUNDED-WHEN-PROVE-RETURNS-PENDING-NONPROVING: the whole-cluster
# bootstrap's phase-3 wait for a victim's fence certificate (dlm/v5_mount.c, after
# P-BOOT-FENCE-WAIT) ended only on the victim's series going BLOCKED or the record's heartbeat
# being lost, and a prove that returned pending having proved nothing (no frozen victim key, an
# intent not made durable, the node's own authority closed) re-armed the retry without advancing
# that series, so mount(2) could wait for ever.  The fix has two switches: boot_fence_np_count
# (1: such a return advances the series) and boot_fence_wait_max_ms (the wait's own bound, -1
# derived from fence_blocked_after_ms, 0 none).  BOTH DEFAULT OFF (0 / 0, the behaviour before the
# fix) until this lap's queue has graded them: the control loads them at that default, every
# other arm needs 'boot_fence_np_count=1 boot_fence_wait_max_ms=-1' in MXFS_EXTRA_MODARGS on its
# queue line (refused otherwise) and reads both back.  The injector dbg_boot_fence_np=1 makes
# each bootstrap victim's first prove lay its intent and return as a pre-command attempt that
# proved nothing (no command issued), so phase 3 waits on it, and every re-driven prove after that
# report its intent not durable (P238-FENCE-NOINTENT), the shape an intent write error has.  Every
# wait end prints P-BOOT-FENCE-WAIT-END reason=proved|hb_lost|deadline|blocked|busy|disarmed.
#
# Run from a lap queue with '#@pool 2' (A = MXFS_POOL_NODES[0], B = [1]).  Steps:
#   prep <config> (default 2/net/mesh/direct) on the pool; A and B each write 8 x 1 MiB files,
#   each fsynced (the ACKED set, md5s kept on the lab host); both VMs are destroyed (a total
#   outage); A alone is started, loads the module it ran (/root/mxfs.ko.prep, srcversion checked)
#   with the arm's parameters, and mounts alone: a whole-cluster bootstrap with A's earlier boot
#   and B as its victims.
#   control   boot_fence_np_count=0 boot_fence_wait_max_ms=0 dbg_boot_fence_np=1
#             fence_blocked_after_ms=30000.  The mount runs in the background.  REPRODUCED: one
#             SLOW (45.6 s, the bound the fix derives for this threshold) plus two of the slowest
#             retry intervals (15.6 s) after P-BOOT-FENCE-WAIT, the mount has not returned, no
#             P-BOOT-FENCE-WAIT-END is logged and the re-driven proves keep taking the injected
#             return.  Then dbg_boot_fence_np=0 releases it: the next re-drive proves, and the
#             mount must complete (reason=proved) and mount.
#   blocked   boot_fence_np_count=1 boot_fence_wait_max_ms=-1 dbg_boot_fence_np=1
#             fence_blocked_after_ms=30000.  mount(2) returns a refusal inside its bound, with
#             P-BOOT-FENCE-WAIT-END reason=blocked elapsed_ms <= bound_ms=45600, P-BOOT-FENCE-BLOCKED,
#             at least one P-BOOT-FENCE-NP-COUNTED, and no P-BOOT-FENCE-UNPROVEN / P-BOOT-REFUSING
#             (the term is left RECOVERING for a resume, not REFUSED).
#   deadline  boot_fence_np_count=1 boot_fence_wait_max_ms=-1 dbg_boot_fence_np=1
#             fence_blocked_after_ms=0 (BLOCKED disabled, the pre-0.74 retry-for-ever setting).
#             mount(2) returns a refusal inside its bound with reason=deadline bound_ms=135600
#             (the compiled 120 s threshold + 15.6 s) and elapsed_ms inside one round past it,
#             P-BOOT-FENCE-DEADLINE, and no P-BOOT-FENCE-UNPROVEN / P-BOOT-REFUSING.
#   off       the injector off, every switch at its default: the bootstrap certifies every victim
#             and mounts (P-BOOT-PHASE3-COMPLETE, no WAIT-END other than reason=proved).
#   blocked and deadline then clear the injector and mount again: the resume must re-drive its own
#   standing attempts (P-BOOT-FENCE-RESUME-OWN), never refuse the volume, and mount.
#   Every arm that ends mounted reads back every ACKED file of both nodes.  BUG/Oops/hung task/
#   filesystem shutdown on A fails a fix arm and is recorded in the control.
#   VALID (else VACUOUS, ABORT): the injector arms show P-BOOT-CLAIMED, P-BOOT-FENCE-NP-INJECT
#   stage=arm, P-BOOT-FENCE-WAIT and at least one re-driven P-BOOT-FENCE-NP-INJECT stage=nointent;
#   off shows P-BOOT-CLAIMED.
#
# Bound (derived): the lone bootstrap mount after a total outage measured 65.3 s and 65.6 s on
# 2/net/mesh/direct (lapq_smob1c/smob2c MOUNT1).  Its first P-BOOT-FENCE-WAIT is therefore
# awaited 2 x 66 = 132 s.  Mount bounds: blocked 2 x 65.3 + 45.6 = 177 s; deadline
# 2 x 65.3 + 135.6 = 267 s; off 2 x (65.3 + one more victim's fence ~3 s) = 137 s; control: 132 to
# the wait, 62 held past it, then 50 for the release (one retry interval 7.8 s + two fences ~3 s
# each + the adopted slice's replay ~7 s, x 2).  The resume after a refusal: 2 x (21 s, the resume
# smob's header derives, + one more fence 3 s + one more replay 7 s) = 62 s.  Lap: prep 300 + the
# acked writes 60 + two destroys 120 + start 60 + ssh 240 + device 60 + insmod 30 + the arm's
# mount phase (control 244 + a forced restart of A 60 if it never returned; blocked 177 + 62;
# deadline 267 + 62; off 137) + read-back 60 + unmount 60 + logs 30 + B's start 60 + ssh 240 =
# control 1684 s, blocked 1619 s, deadline 1709 s, off 1557 s.
# Exit: 0 PASS (the arm did what it says above), 1 FAIL, 2 ABORT (usage, setup, VACUOUS).
set -u
ARM=${1:-}; LABEL=${2:-}; CONFIG=${3:-2/net/mesh/direct}
case "$ARM" in control|blocked|deadline|off) ;; *) echo "RESULT: ABORT usage: $0 <arm control|blocked|deadline|off> <label> [config]"; exit 2 ;; esac
[ -n "$LABEL" ] || { echo "RESULT: ABORT usage: no label"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: ABORT label=$LABEL no pool nodes: run it from a lap queue with '#@pool 2'"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
. tests/lib/rig.sh
IFS=, read -r -a NODES <<<"$MXFS_POOL_NODES"
[ "${#NODES[@]}" -eq 2 ] || { echo "RESULT: ABORT label=$LABEL needs exactly two pool nodes ($MXFS_POOL_NODES)"; exit 2; }
A=${NODES[0]}; B=${NODES[1]}
AIP=$(tools/mxfs_lab.sh addr "$A"); BIP=$(tools/mxfs_lab.sh addr "$B")
MNT=${MXFS_MNT:-/mnt/shared}
EV=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_bfw_$LABEL
mkdir -p "$EV" || exit 2
MARK="BFW-$LABEL-$$"
RCF=/root/bfw.$LABEL.$$.rc
P=/sys/module/mxfs/parameters
on() { timeout "$1" tools/mxfs_sshpass.sh "$2" "$3" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'; return "${PIPESTATUS[0]}"; }
say() { echo "[$(date -u +%T)] $*" | tee -a "$EV/summary.txt"; }
failed=""
B_DOWN=0
restart_b() {
    [ "$B_DOWN" = 1 ] || return 0
    timeout 60 tools/node_power.sh start "$B" > "$EV/start_b.txt" 2>&1 || { failed="$failed $B did not start again;"; return; }
    local t0; t0=$(date +%s)
    while [ $(( $(date +%s) - t0 )) -lt 240 ]; do
        on 10 "$BIP" "echo NODE_UP" | grep -q NODE_UP && { say "$B answers ssh after $(( $(date +%s) - t0 )) s"; B_DOWN=0; return; }
        sleep 5
    done
    failed="$failed $B did not answer ssh within 240 s of its start;"
}
abort() { say "RESULT: ABORT label=$LABEL arm=$ARM $* evidence=$EV"; restart_b; exit 2; }

# Each arm's switches (SW) come from the module's defaults or from the queue line's
# MXFS_EXTRA_MODARGS (which the prep's insmod also carries); either way they are read back
# after the insmod below and the arm ABORTs unless they read as SW says.  The fix's
# switches defaulted off until lapq_bfw5 graded them and default on since: a control then
# sets them to 0 through MXFS_EXTRA_MODARGS.
case "$ARM" in
    control)  ARGS="dbg_boot_fence_np=1 fence_blocked_after_ms=30000"; SW="boot_fence_np_count=0 boot_fence_wait_max_ms=0"; WB=0 ;;
    blocked)  ARGS="dbg_boot_fence_np=1 fence_blocked_after_ms=30000"; SW="boot_fence_np_count=1 boot_fence_wait_max_ms=-1"; WB=45600 ;;
    deadline) ARGS="dbg_boot_fence_np=1 fence_blocked_after_ms=0"; SW="boot_fence_np_count=1 boot_fence_wait_max_ms=-1"; WB=135600 ;;
    off)      ARGS=""; SW="boot_fence_np_count=1 boot_fence_wait_max_ms=-1"; WB=135600 ;;
esac
EXTRA=${MXFS_EXTRA_MODARGS:-}
say "BFW start label=$LABEL arm=$ARM config=$CONFIG A=$A($AIP) B=$B($BIP) args=[$ARGS] extra=[$EXTRA] switches=[$SW] evidence=$EV"

# 1. prep; the device and mount options as the prep mounted them
MXFS_FORCE_PREP=1 MXFS_CONFIG_LOCK_WAIT_S=${MXFS_CONFIG_LOCK_WAIT_S:-300} ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1 \
    || abort "the prep failed (rc=$?)"
for n in "$AIP" "$BIP"; do
    on 15 "$n" "awk '\$2==\"$MNT\" && \$3==\"mxfs\" {print \"DEV=\" \$1 \" OPTS=\" \$4}' /proc/mounts" > "$EV/dev_$n.txt"
done
OPTS=$(sed -n 's/^DEV=[^ ]* OPTS=\(.*\)$/\1/p' "$EV/dev_$AIP.txt" | head -1)
grep -q '^DEV=/dev/' "$EV/dev_$AIP.txt" && grep -q '^DEV=/dev/' "$EV/dev_$BIP.txt" || abort "no live mount on both nodes after the prep"
SV0=$(on 10 "$AIP" "cat /sys/module/mxfs/srcversion" | tail -1)
SVB=$(on 10 "$BIP" "cat /sys/module/mxfs/srcversion" | tail -1)
[ -n "$SV0" ] && [ "$SV0" = "$SVB" ] || abort "A and B run different modules ($SV0 / $SVB)"
say "PREPPED srcversion=$SV0 opts=$OPTS"

# 2. the acked set on both nodes, each file fsynced
for n in "$AIP" "$BIP"; do
    ( on 60 "$n" "d=$MNT/bfw_$LABEL/\$(hostname); mkdir -p \$d && for i in \$(seq 1 8); do head -c 1048576 /dev/urandom > \$d/acked_\$i.dat && sync -f \$d/acked_\$i.dat && md5sum \$d/acked_\$i.dat || echo WRITE_FAIL \$i; done" > "$EV/acked_$n.txt" ) &
done
wait
cat "$EV/acked_$AIP.txt" "$EV/acked_$BIP.txt" > "$EV/acked.txt"
grep -q WRITE_FAIL "$EV/acked.txt" && abort "an acked write failed"
nack=$(grep -cE '^[0-9a-f]{32} ' "$EV/acked.txt")
[ "$nack" = 16 ] || abort "only $nack acked files recorded"

# 3. the total outage; A alone comes back
say "OUTAGE destroying $A and $B"
B_DOWN=1
for n in "$A" "$B"; do
    ( timeout 60 tools/node_power.sh destroy "$n" > "$EV/destroy_$n.txt" 2>&1; echo "rc=$?" >> "$EV/destroy_$n.txt" ) &
done
wait
for n in "$A" "$B"; do grep -q '^rc=0$' "$EV/destroy_$n.txt" || abort "could not destroy $n: $(tr '\n' ' ' < "$EV/destroy_$n.txt")"; done
timeout 60 tools/node_power.sh start "$A" > "$EV/start_a.txt" 2>&1 || abort "could not start $A"
t0=$(date +%s); up=no
while [ $(( $(date +%s) - t0 )) -lt 240 ]; do
    on 10 "$AIP" "echo NODE_UP" | grep -q NODE_UP && { up=yes; break; }
    sleep 5
done
[ "$up" = yes ] || abort "$A did not answer ssh within 240 s of its start"
say "$A answers ssh after $(( $(date +%s) - t0 )) s"
t0=$(date +%s); DEV=""
while [ $(( $(date +%s) - t0 )) -lt 60 ]; do
    DEV=$( (mxfs_dev_resolve "$A" >/dev/null 2>&1; echo "$MXFS_DEV_RESOLVED") 2>/dev/null | tail -1)
    [ -n "$DEV" ] && break
    sleep 5
done
[ -n "$DEV" ] || abort "the LUN never resolved on $A after its start"

# 4. the same module with the arm's parameters, a mark, the mount.  A node with the mxfs package installed loads
# its packaged module at boot (/etc/modules-load.d/mxfs.conf; seen on test3, 0.90.134 through DKMS): nothing is
# mounted yet after the restart, so that module is unloaded first and named, or the insmod below meets 'File exists'.
pre=$(on 30 "$AIP" "if [ -d /sys/module/mxfs ]; then sv=\$(cat /sys/module/mxfs/srcversion); rmmod mxfs && echo PRELOADED_UNLOADED srcversion=\$sv || echo PRELOADED_STUCK srcversion=\$sv; fi")
case "$pre" in
    *PRELOADED_STUCK*) abort "a module loaded at boot on $A would not unload: $pre" ;;
    *PRELOADED_UNLOADED*) say "unloaded the module $A loaded at boot: $(grep -o 'srcversion=[A-F0-9]*' <<<"$pre")" ;;
esac
r=$(on 30 "$AIP" "modprobe libcrc32c 2>/dev/null; insmod /root/mxfs.ko.prep force_transport=1 target_cache_protected=1 log_repeat_limit=0 $EXTRA $ARGS; echo insmod_rc=\$?; echo srcversion=\$(cat /sys/module/mxfs/srcversion); for k in boot_fence_np_count boot_fence_wait_max_ms dbg_boot_fence_np fence_blocked_after_ms boot_fence_drive_all; do echo param_\$k=\$(cat $P/\$k); done; echo '$MARK' > /dev/kmsg")
echo "$r" > "$EV/insmod.txt"
grep -q '^insmod_rc=0$' <<<"$r" || abort "insmod on $A after the restart: $(tr '\n' ' ' <<<"$r")"
grep -qx "srcversion=$SV0" <<<"$r" || abort "A loaded a different module after the restart (want srcversion $SV0)"
for kv in $ARGS $SW; do
    grep -qx "param_${kv%%=*}=${kv#*=}" <<<"$r" || abort "${kv%%=*} reads [$(sed -n "s/^param_${kv%%=*}=//p" <<<"$r")], not ${kv#*=}"
done
say "LOADED $DEV $(grep '^param_' <<<"$r" | tr '\n' ' ')"
kmsg() { on 20 "$AIP" "dmesg | sed -n '/$MARK/,\$p'" > "$1"; grep -q "$MARK" "$1" || abort "the kernel log window on $A has no mark"; }
# mnt_fg <bound s> <file>: one mount attempt in the foreground under that bound
mnt_fg() { on $(( $1 + 10 )) "$AIP" "s=\$(date +%s%N); timeout $1 mount -t mxfs -o $OPTS $DEV $MNT; echo mount_rc=\$? ms=\$(( (\$(date +%s%N) - s) / 1000000 )); findmnt -n $MNT > /dev/null && echo mounted=1 || echo mounted=0" > "$2"; }
mrc() { sed -n 's/^mount_rc=\([0-9]*\).*/\1/p' "$1" | tail -1; }
mms() { sed -n 's/^mount_rc=[0-9]* ms=\([0-9]*\).*/\1/p' "$1" | tail -1; }
wend() { grep -a 'P-BOOT-FENCE-WAIT-END' "$1" | head -1; }
wfield() { sed -n "s/.* $2=\([^ ]*\).*/\1/p" <<<"$1"; }
K="$EV/kmsg_$A.txt"
mounted=0

case "$ARM" in
control)
    on 15 "$AIP" "rm -f $RCF; nohup setsid sh -c 's=\$(date +%s%N); mount -t mxfs -o $OPTS $DEV $MNT; echo \"mount_rc=\$? ms=\$(( (\$(date +%s%N) - s) / 1000000 ))\" > $RCF' > /dev/null 2>&1 < /dev/null & echo STARTED" > "$EV/mount_bg.txt"
    grep -q STARTED "$EV/mount_bg.txt" || abort "the background mount did not start"
    TM=$(date +%s); tw=0
    while [ $(( $(date +%s) - TM )) -lt 132 ]; do
        c=$(on 15 "$AIP" "dmesg | sed -n '/$MARK/,\$p' | grep -ac 'P-BOOT-FENCE-WAIT slot'" | tr -dc '0-9')
        [ "${c:-0}" -ge 1 ] && { tw=$(date +%s); break; }
        on 10 "$AIP" "cat $RCF 2>/dev/null" | grep -q mount_rc && break
        sleep 3
    done
    kmsg "$K.towait"
    if [ "$tw" = 0 ]; then
        say "the mount reached no P-BOOT-FENCE-WAIT within 132 s: $(on 10 "$AIP" "cat $RCF 2>/dev/null" | tr '\n' ' ')"
        grep -aq 'P-BOOT-FENCE-NP-INJECT.*stage=arm' "$K.towait" || abort "VACUOUS: the injector never armed a victim's retry"
        abort "VACUOUS: no P-BOOT-FENCE-WAIT within 132 s of the mount"
    fi
    say "WAIT entered $(( tw - TM )) s after the mount started; holding 62 s past it"
    sleep 62
    rcnow=$(on 10 "$AIP" "cat $RCF 2>/dev/null" | tr '\n' ' ')
    kmsg "$K.held"
    nwe=$(grep -ac 'P-BOOT-FENCE-WAIT-END' "$K.held")
    nni=$(grep -ac 'P-BOOT-FENCE-NP-INJECT.*stage=nointent' "$K.held")
    say "HELD $(( $(date +%s) - tw )) s past the wait: mount_returned=[${rcnow}] wait_end_lines=$nwe nointent_redrives=$nni"
    [ "$nni" -ge 1 ] || abort "VACUOUS: no re-driven prove took the injected return (no P-BOOT-FENCE-NP-INJECT stage=nointent)"
    if [ -z "$rcnow" ] && [ "$nwe" = 0 ] && [ "$nni" -ge 2 ]; then
        say "REPRODUCED: mount(2) still waiting $(( $(date +%s) - tw )) s past P-BOOT-FENCE-WAIT (the fix's bound for this threshold is 45.6 s), $nni re-driven proves took the non-proving return and none advanced the series"
    else
        failed="$failed CONTROL did not reproduce (mount_returned=[$rcnow] wait_end=$nwe nointent=$nni);"
    fi
    on 15 "$AIP" "echo 0 > $P/dbg_boot_fence_np; cat $P/dbg_boot_fence_np" > "$EV/release.txt"
    say "RELEASE dbg_boot_fence_np=$(tail -1 "$EV/release.txt")"
    tr=$(date +%s); rcf=""
    while [ $(( $(date +%s) - tr )) -lt 50 ]; do
        rcf=$(on 10 "$AIP" "cat $RCF 2>/dev/null" | grep mount_rc)
        [ -n "$rcf" ] && break
        sleep 3
    done
    echo "$rcf" > "$EV/mount1.out"
    say "MOUNT after the release: [${rcf:-not returned}] $(( $(date +%s) - tr )) s after it"
    if [ -z "$rcf" ]; then
        failed="$failed CONTROL: the mount did not return within 50 s of the release;"
        kmsg "$K"
        timeout 60 tools/node_power.sh destroy "$A" > "$EV/destroy_a_end.txt" 2>&1
        timeout 60 tools/node_power.sh start "$A" >> "$EV/destroy_a_end.txt" 2>&1
        say "forced a restart of $A (its mount never returned)"
    else
        [ "$(mrc "$EV/mount1.out")" = 0 ] && mounted=1 || failed="$failed CONTROL: the mount after the release failed ($rcf);"
        kmsg "$K"
        e=$(wend "$K")
        [ "$(wfield "$e" reason)" = proved ] || failed="$failed CONTROL: the first wait ended reason=$(wfield "$e" reason), not proved, after the release;"
    fi
    ;;
blocked|deadline)
    [ "$ARM" = blocked ] && M1B=177 || M1B=267
    mnt_fg $M1B "$EV/mount1.out"
    say "MOUNT1 $(tr '\n' ' ' < "$EV/mount1.out")"
    kmsg "$K.m1"
    grep -aq 'P-BOOT-CLAIMED' "$K.m1" || abort "VACUOUS: no whole-cluster bootstrap (no P-BOOT-CLAIMED)"
    grep -aq 'P-BOOT-FENCE-NP-INJECT.*stage=arm' "$K.m1" || abort "VACUOUS: the injector never armed a victim's retry"
    grep -aq 'P-BOOT-FENCE-WAIT slot' "$K.m1" || abort "VACUOUS: phase 3 never waited (no P-BOOT-FENCE-WAIT)"
    grep -aq 'P-BOOT-FENCE-NP-INJECT.*stage=nointent' "$K.m1" || abort "VACUOUS: no re-driven prove took the injected return"
    m1rc=$(mrc "$EV/mount1.out"); m1ms=$(mms "$EV/mount1.out")
    e=$(wend "$K.m1"); rsn=$(wfield "$e" reason); ems=$(wfield "$e" elapsed_ms); bms=$(wfield "$e" bound_ms)
    say "WAIT-END [$e]"
    case "${m1rc:-x}" in
        0) failed="$failed the mount SUCCEEDED with every re-driven prove non-proving;" ;;
        124|x) failed="$failed mount(2) did not return within its ${M1B} s bound (rc=${m1rc:-none});" ;;
    esac
    [ "$bms" = "$WB" ] || failed="$failed the wait's bound_ms=$bms, not the derived $WB;"
    if [ "$ARM" = blocked ]; then
        [ "$rsn" = blocked ] || failed="$failed the wait ended reason=${rsn:-none}, not blocked;"
        [ -n "$ems" ] && [ "$ems" -le "$WB" ] || failed="$failed the wait ran ${ems:-?} ms, past its bound $WB;"
        grep -aq 'P-BOOT-FENCE-BLOCKED' "$K.m1" || failed="$failed no P-BOOT-FENCE-BLOCKED;"
        grep -aq 'P-BOOT-FENCE-NP-COUNTED' "$K.m1" || failed="$failed no P-BOOT-FENCE-NP-COUNTED (the non-proving returns were not counted);"
    else
        [ "$rsn" = deadline ] || failed="$failed the wait ended reason=${rsn:-none}, not deadline;"
        [ -n "$ems" ] && [ "$ems" -ge "$WB" ] && [ "$ems" -le $(( WB + 10000 )) ] || failed="$failed the wait ran ${ems:-?} ms, not within one round past its bound $WB;"
        grep -aq 'P-BOOT-FENCE-DEADLINE' "$K.m1" || failed="$failed no P-BOOT-FENCE-DEADLINE;"
    fi
    for pat in 'P-BOOT-FENCE-UNPROVEN' 'P-BOOT-REFUSING' 'P-BOOT-PHASE3-COMPLETE'; do
        c=$(grep -ac "$pat" "$K.m1"); [ "$c" = 0 ] || failed="$failed $pat x$c on the refused mount;"
    done
    # the resume: the injector cleared, the term taken back, every victim certified, mounted
    on 15 "$AIP" "echo 0 > $P/dbg_boot_fence_np; cat $P/dbg_boot_fence_np" > "$EV/release.txt"
    mnt_fg 62 "$EV/mount2.out"
    say "MOUNT2 (resume) $(tr '\n' ' ' < "$EV/mount2.out")"
    kmsg "$K"
    grep -q '^mounted=1$' "$EV/mount2.out" && mounted=1 || failed="$failed the resume mount did not mount;"
    ro=$(( $(grep -ac 'P-BOOT-FENCE-RESUME-OWN' "$K") - $(grep -ac 'P-BOOT-FENCE-RESUME-OWN' "$K.m1") ))
    rf=$(( $(grep -ac 'P-BOOT-REFUSING' "$K") - $(grep -ac 'P-BOOT-REFUSING' "$K.m1") ))
    say "RESUME resume_own=$ro boot_refusing=$rf"
    [ "$ro" -ge 1 ] || failed="$failed the resume did not re-drive its own standing attempt (no P-BOOT-FENCE-RESUME-OWN);"
    [ "$rf" = 0 ] || failed="$failed the resume refused the volume (P-BOOT-REFUSING);"
    ;;
off)
    mnt_fg 137 "$EV/mount1.out"
    say "MOUNT1 $(tr '\n' ' ' < "$EV/mount1.out")"
    kmsg "$K"
    grep -aq 'P-BOOT-CLAIMED' "$K" || abort "VACUOUS: no whole-cluster bootstrap (no P-BOOT-CLAIMED)"
    grep -q '^mounted=1$' "$EV/mount1.out" && mounted=1 || failed="$failed the mount did not mount ($(tr '\n' ' ' < "$EV/mount1.out"));"
    grep -aq 'P-BOOT-PHASE3-COMPLETE' "$K" || failed="$failed no P-BOOT-PHASE3-COMPLETE;"
    c=$(grep -ac 'P-BOOT-FENCE-NP-INJECT' "$K"); [ "$c" = 0 ] || failed="$failed $c injector line(s) with the injector off;"
    c=$(grep -a 'P-BOOT-FENCE-WAIT-END' "$K" | grep -avc 'reason=proved'); [ "$c" = 0 ] || failed="$failed $c wait(s) ended other than proved;"
    ;;
esac

# 5. both nodes' acked files read back on A, then A leaves
if [ "$mounted" = 1 ]; then
    on 60 "$AIP" "sync; echo 3 > /proc/sys/vm/drop_caches; md5sum $MNT/bfw_$LABEL/*/acked_*.dat" > "$EV/readback.txt"
    bad=0
    while read -r sum f; do
        g=$(grep -aF " $f" "$EV/readback.txt" | awk '{print $1}' | head -1)
        [ "$g" = "$sum" ] || { bad=$((bad + 1)); echo "MISMATCH $f want=$sum got=${g:-missing}" >> "$EV/readback_bad.txt"; }
    done < <(grep -E '^[0-9a-f]{32} ' "$EV/acked.txt")
    say "READBACK acked=$nack bad=$bad"
    [ "$bad" = 0 ] || failed="$failed $bad of $nack acked files did not read back;"
    on 60 "$AIP" "rm -rf $MNT/bfw_$LABEL; timeout 55 umount $MNT; echo umount_rc=\$?" > "$EV/umount_end.out"
    grep -q '^umount_rc=0$' "$EV/umount_end.out" || failed="$failed A's unmount at the end: $(tr '\n' ' ' < "$EV/umount_end.out");"
    on 10 "$AIP" "dmesg | sed -n '/$MARK/,\$p'" > "$K"
elif [ "$ARM" != control ] || [ -n "${rcf:-}" ]; then
    failed="$failed A was not mounted for the read-back (acked files unverified);"
fi
on 10 "$AIP" "rm -f $RCF; echo 0 > $P/dbg_boot_fence_np 2>/dev/null" > /dev/null

# 6. faults, then B back for whatever runs next
fault=$(grep -acE 'BUG:|Oops|blocked for more than|hutting down filesystem|Corruption' "$K" 2>/dev/null)
if [ "${fault:-0}" != 0 ]; then
    if [ "$ARM" = control ]; then say "CONTROL: $fault fault line(s) on $A (recorded)"
    else failed="$failed $fault fault line(s) on $A;"; fi
fi
restart_b
if [ -n "$failed" ]; then say "RESULT: FAIL label=$LABEL arm=$ARM:$failed evidence=$EV"; exit 1; fi
say "RESULT: PASS label=$LABEL arm=$ARM evidence=$EV"
exit 0
