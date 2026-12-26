#!/bin/bash
# mount_unwind_reap_lap.sh -- one lap of D-REFUSED-MOUNT-UNWIND-WALKS-UNINITIALIZED-REAP-LISTS-AND-PANICS-THE-NODE
# (H-MUR1), on a prepared rig of two or more nodes (both named nodes mounted at /mnt/shared:
# `./run.sh <config> --group <g> prep_cluster` first).
#
# A mount refused after its DLM context exists and before mxfs_defer_reap_init has run unwinds
# through out_filestream_unmount, whose mxfs_defer_reap_destroy walks a list head nothing
# initialized: a rig node panicked so (recovered netconsole: RIP mxfs_defer_reap_destroy+0x76,
# Comm: mount, the mount's error -EBADE).  This lap makes that refusal on demand.  A unmounts
# cleanly, arms dbg_slife_refuse (a successful slice-lifecycle claim is reported as RESERVATION
# CONFLICT, the P-SLIFE-REFUSED unwind a fenced node's remount takes) and sets
# mount_reap_init_early to MUR_EARLY: 0 initializes the deferred-reap state where it always was,
# after that refusal (the control), 1 right after the DLM context exists (the fix).  A then mounts.
#
#   RESULT: CLEAN-REFUSAL  the mount failed, A kept answering, A's kernel log after the mark has the
#                          injection line and P-SLIFE-REFUSED and no BUG, Oops, WARNING or Call
#                          Trace, B's has none of those, and the knob reads back 0 (spent)
#   RESULT: DIRTY-REFUSAL  refused and A alive, but one of those lines is there or the knob is unspent
#   RESULT: OTHER-REFUSAL  the mount failed without the injection line: something else refused it
#   RESULT: NOT-REFUSED    the mount succeeded although the knob was armed (the injection never ran)
#   RESULT: LOST           A stopped answering after the mount, or its log after the mark has a BUG,
#                          Oops or panic: the control's predicted outcome.  The netconsole log after
#                          the mark (/mxfs/evidence/netconsole.log) is searched for the panic's RIP.
#   RESULT: ABORT ...      a node not mounted, A's unmount failed, the module without the knobs, a
#                          knob that did not read back
# Recorded, not graded: A's next mount (remount= and remount_ms=), tried up to three times.  After
# a refusal the slot may stay to be fenced by the peer before A can claim it again; a queue that
# needs both nodes mounted after this lap preps the cluster again.
#
# Usage: MUR_EARLY=0|1 tests/mount_unwind_reap_lap.sh <node-A> <node-B>
# Bound, derived: about a dozen ssh calls at ~1 s; A's unmount (~1 s, capped at 30 s); the refused
# mount, which joins the cluster and departs again (~5-10 s; capped at 30 s, twice the bench's 15 s
# mount bound); on a loss the liveness check (20 s) and tools/vm_lost_capture.sh (~10 s); the
# remount (up to three tries of ~5 s, each capped at 30 s, 10 s apart).  ~40-70 s typical; a queue
# line bounds it at 150 s.
# Evidence: /mxfs/evidence/mount_unwind/<UTC stamp>_<A>/
# Exit: 0 CLEAN-REFUSAL, 4 DIRTY-REFUSAL, 6 OTHER-REFUSAL, 3 NOT-REFUSED, 5 LOST, 2 ABORT.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSH="$REPO/tools/mxfs_sshpass.sh"
A=${1:?node A}
B=${2:?node B}
EARLY=${MUR_EARLY:?MUR_EARLY=0 or 1}
MNT=/mnt/shared
P=/sys/module/mxfs/parameters
T=$(printf '%04x' $((RANDOM & 0xffff)))
MARK="MURLAP-MARK-$(date -u +%Y%m%dT%H%M%SZ)-$T"
OUT="/mxfs/evidence/mount_unwind/$(date -u +%Y%m%dT%H%M%SZ)_$A"
NCLOG="/mxfs/evidence/netconsole.log"
mkdir -p "$OUT" || { echo "RESULT: ABORT no evidence directory"; exit 2; }

on() {  # <host> <timeout> <cmd>
    timeout "$2" "$SSH" "$1" "$3" </dev/null 2>/dev/null | grep -avE '^Warning:|^Unauthorized|^If you'
    return "${PIPESTATUS[0]}"
}
alive() { [ "$(on "$1" 20 "echo up")" = up ]; }
disarm() { on "$A" 20 "echo 0 > $P/dbg_slife_refuse; echo 0 > $P/mount_reap_init_early" >/dev/null; }
abort() { disarm; echo "RESULT: ABORT $* evidence=$OUT"; exit 2; }

for h in "$A" "$B"; do
    [ "$(on "$h" 25 "grep -c ' $MNT mxfs ' /proc/mounts")" = 1 ] || abort "$h has no mxfs mount on $MNT"
done
dev=$(on "$A" 25 "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts" | head -1)
[ -n "$dev" ] || abort "could not read $A's mxfs device"
VA=$(on "$A" 25 "cat /sys/module/mxfs/srcversion")
VB=$(on "$B" 25 "cat /sys/module/mxfs/srcversion")
[ "$(on "$A" 25 "test -w $P/dbg_slife_refuse && test -w $P/mount_reap_init_early && echo ok")" = ok ] \
    || abort "the module on $A (srcversion $VA) has no dbg_slife_refuse or mount_reap_init_early"
"$REPO/tools/netconsole_listen.sh" status > "$OUT/netconsole_status.txt" 2>&1
ncst=$?
nc0=$(stat -c %s "$NCLOG" 2>/dev/null || echo 0)

u=$(on "$A" 40 "timeout 30 umount $MNT; echo urc=\$?")
echo "$u" > "$OUT/umount.txt"
grep -q '^urc=0$' <<<"$u" || abort "$A's unmount failed: $(tr '\n' ' ' <<<"$u")"
kn=$(on "$A" 25 "echo $EARLY > $P/mount_reap_init_early && echo 1 > $P/dbg_slife_refuse && echo \$(cat $P/mount_reap_init_early $P/dbg_slife_refuse)")
[ "$kn" = "$EARLY 1" ] || abort "$A's knobs read back '$kn'"
echo "MUR_DEV A=$A B=$B srcversion_a=$VA srcversion_b=$VB early=$EARLY dev=$dev knobs=[$kn] netconsole_status_rc=$ncst" | tee "$OUT/dev.txt"
# level 0 so the mark also travels by netconsole and opens this lap's region of that log: the guests
# run console_loglevel 1, and netconsole carries only what a console prints (an oops raises the
# level itself, so the panic's text travels whatever this mark does)
for h in "$A" "$B"; do
    on "$h" 25 "echo '<0>$MARK' > /dev/kmsg" >/dev/null || abort "could not write the kernel-log mark on $h"
done

t0=$(date +%s%3N)
m=$(on "$A" 45 "timeout 30 mount -t mxfs $dev $MNT 2>&1 | tail -3; echo mrc=\${PIPESTATUS[0]}")
mount_ms=$(( $(date +%s%3N) - t0 ))
echo "$m" > "$OUT/mount.txt"
mrc=$(grep -ao 'mrc=[0-9]*' <<<"$m" | tail -1 | cut -d= -f2)

lost=""
alive "$A" || lost="$A"
if [ -z "$lost" ]; then
    on "$A" 40 "dmesg | sed -n \"/$MARK/,\\\$p\"" > "$OUT/dmesg_$A.txt" || lost="$A"
    # a node that panicked and came back up has a fresh ring without the mark
    [ -z "$lost" ] && ! grep -aq "$MARK" "$OUT/dmesg_$A.txt" && lost="$A(mark-gone)"
fi
on "$B" 40 "dmesg | sed -n \"/$MARK/,\\\$p\"" > "$OUT/dmesg_$B.txt"
vmcap=""
if [ -n "$lost" ]; then
    MEMDUMP=0 "$REPO/tools/vm_lost_capture.sh" "${lost%%(*}" "$OUT" > "$OUT/vm_lost_capture.txt" 2>&1
    vmcap=$(grep -a 'VM_LOST_CAPTURE' "$OUT/vm_lost_capture.txt" | tail -1 | cut -c1-200)
fi
# every node's netconsole lines interleave in one log; the first mark opens this lap's region, and
# without it (the mark did not travel) the region is everything written since the lap began
tail -c +$((nc0 + 1)) "$NCLOG" 2>/dev/null | sed -n "/$MARK/,\$p" > "$OUT/netconsole_after_mark.txt"
[ -s "$OUT/netconsole_after_mark.txt" ] || tail -c +$((nc0 + 1)) "$NCLOG" 2>/dev/null > "$OUT/netconsole_after_mark.txt"
nc_rip=$(grep -a -m1 -o 'RIP: 0010:[^ ]*' "$OUT/netconsole_after_mark.txt")
# oopses per event, from any of their lines: a netconsole capture can lose the header
. "$REPO/tests/lib/oops_count.sh"
nc_panic=$(oops_events "$OUT/netconsole_after_mark.txt")
nc_marks=$(grep -a -c "$MARK" "$OUT/netconsole_after_mark.txt")

fa=0; wa=0; inj=0; ref=0
if [ -z "$lost" ]; then
    fa=$(grep -acE 'BUG:|Oops|Kernel panic|stack guard page|general protection' "$OUT/dmesg_$A.txt")
    wa=$(grep -acE 'WARNING:|Call Trace' "$OUT/dmesg_$A.txt")
    inj=$(grep -ac 'P-DBG-SLIFE-REFUSE-INJECTED' "$OUT/dmesg_$A.txt")
    ref=$(grep -ac 'P-SLIFE-REFUSED' "$OUT/dmesg_$A.txt")
fi
fb=$(grep -acE 'BUG:|Oops|Kernel panic|stack guard page|general protection|WARNING:|Call Trace' "$OUT/dmesg_$B.txt")
tailf="mrc=${mrc:-none} mount_ms=$mount_ms injected=$inj slife_refused=$ref faults_a=$fa warn_a=$wa faults_b=$fb netconsole=[rc=$ncst marks=$nc_marks panic=$nc_panic rip=${nc_rip:-none}]"

if [ -n "$lost" ] || [ "$fa" -gt 0 ]; then
    echo "MUR_LAP early=$EARLY lost=${lost:-none} $tailf" | tee "$OUT/lap.txt"
    [ -n "$vmcap" ] && echo "$vmcap"
    echo "RESULT: LOST srcversion=$VA early=$EARLY lost=${lost:-none} rip=${nc_rip:-none} evidence=$OUT"
    exit 5
fi
spent=$(on "$A" 20 "cat $P/dbg_slife_refuse")
if [ "${mrc:-1}" = 0 ]; then
    disarm
    echo "MUR_LAP early=$EARLY spent=$spent $tailf" | tee "$OUT/lap.txt"
    echo "RESULT: NOT-REFUSED srcversion=$VA early=$EARLY evidence=$OUT"
    exit 3
fi

rem=FAIL; rem_ms=-; tries=0
for tries in 1 2 3; do
    t1=$(date +%s%3N)
    r=$(on "$A" 45 "timeout 30 mount -t mxfs $dev $MNT 2>&1 | tail -2; echo mrc=\${PIPESTATUS[0]}; mountpoint -q $MNT && echo mounted=1 || echo mounted=0")
    echo "try=$tries $r" >> "$OUT/remount.txt"
    if grep -q '^mrc=0$' <<<"$r" && grep -q '^mounted=1$' <<<"$r"; then
        rem=PASS; rem_ms=$(( $(date +%s%3N) - t1 )); break
    fi
    sleep 10
done
disarm

if [ "$inj" -lt 1 ]; then
    verdict=OTHER-REFUSAL; rc=6
elif [ "$wa" -gt 0 ] || [ "$fb" -gt 0 ] || [ "$ref" -lt 1 ] || [ "$spent" != 0 ]; then
    verdict=DIRTY-REFUSAL; rc=4
else
    verdict=CLEAN-REFUSAL; rc=0
fi
echo "MUR_LAP early=$EARLY spent=$spent remount=$rem remount_tries=$tries remount_ms=$rem_ms $tailf" | tee "$OUT/lap.txt"
echo "RESULT: $verdict srcversion=$VA early=$EARLY mrc=$mrc injected=$inj warn_a=$wa faults_b=$fb remount=$rem evidence=$OUT"
exit "$rc"
