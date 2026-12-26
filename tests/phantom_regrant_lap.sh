#!/bin/bash
# phantom_regrant_lap.sh — a same-node directory acquire made while this node's
# release of that directory is held between its clean-release marker and its
# wire unlock, on a prepared 2-node rig (2/net/mesh/direct: `./run.sh
# 2/net/mesh/direct --pool prep_cluster` first, inside the lap queue that holds
# the two pool nodes).
#
# WHAT IT TESTS.
#   D-2TCP-SOAK-RENAME-SOURCE-ENTRY-LOST-INODE-LEFT-NLINK-1-DISCONNECTED,
#   hypothesis H-PHANTOM-REGRANT: a local acquire that reaches the DLM after the
#   release's terminal store (mode NL, clean-release marker published) and
#   before its wire unlock is answered with the tenure being released (the
#   local-master "already granted" shortcut, dlm/dlm.c, or a remote re-affirm);
#   the install refuses it (P-RELMARK-REINSTALL-REFUSED), the acquire hands EX
#   to its caller anyway (P-ACQ-UNCERTIFIED), the release then retires that
#   same tenure on the wire, and two nodes edit one directory (P106-STALE-EX on
#   this node, the peer's P63-HANDOFF), losing an entry.
#
# EACH LAP, holder B (the second pool node) and peer A (the first):
#   1. B makes a fresh directory dN and one file in it, so B holds the
#      directory's EX grant cached; B arms dbg_rel_pause_ino=<dN's ino>,
#      dbg_rel_pause_stage=5 (xfs_mxfs_bast.c: after the clean-release marker,
#      before the wire unlock), dbg_rel_pause_ms=PAUSE_MS, and makes a second
#      file after arming (the grant is held and the pause armed when A asks).
#   2. A creates aN in dN in the background: its request BASTs B, whose release
#      reaches stage 5 and holds there for PAUSE_MS.
#   3. LOCAL_DELAY_MS after A starts, a separate task on B creates bN in dN and
#      reports its wall time.
#   4. Both creates are waited for; B is disarmed (read back 0).
#   5. Both kernel logs for the window, and the directory read back from A and
#      from B after each drops its caches: every name made (f1, f2, aN, bN)
#      present on both.
# Per lap it prints: the pause markers on B; on B for dN, after the pause
# began: P-RELMARK-REINSTALL-REFUSED, P-ACQ-UNCERTIFIED, P106-STALE-EX,
# P-REL-COMMIT-UNDER-ACQ; A's P63-HANDOFF for dN; B's local create wall; the
# readback on each node.
#
# TRAMPLE=1 (TEST ONLY, dbg_rel_pause_trample): the stage-5 pause also takes
#   the release's DEMOTING/BAST off the directory and wakes its waiters before
#   holding, so B's local create reaches the lock manager inside the
#   marker-to-unlock window whatever route the natural case took: it tests the
#   convergence point the fix guards (xfs_mxfs_ilock.c, acq_relmark_wait).
#
# VERDICTS, per lap:
#   VACUOUS  the pause did not engage on B (no P-D512-RELPAUSE stage=5 for dN):
#            nothing was tested.
#   PHANTOM  P-ACQ-UNCERTIFIED for dN on B after the pause began (EX handed out
#            on the released tenure: the hypothesis's mechanism), a refusal
#            with no fix wait after it, or the fix's wait running out
#            (P-ACQ-RELMARK-WAIT outcome=bound).
#   GUARDED  P-RELMARK-REINSTALL-REFUSED for dN followed by P-ACQ-RELMARK-WAIT
#            outcome=released and no P-ACQ-UNCERTIFIED: the answer named the
#            released tenure, was not used, and a fresh grant followed (the fix).
#   LOST     a name whose create reported success missing on either node's
#            readback (the record's damage).
#   UNMEASURED a create that never reported (its bound killed it) or failed,
#            with its name missing, or a readback that could not be read: no
#            entry is known to have existed (lapq_phr1 line 6 laps 1-2 read as
#            LOST before this verdict existed).
#   WAITED   none of those, and B's local create took at least the pause's
#            remainder (it waited for the release; the hypothesis's
#            falsifier for this route).
#   A lap is FAIL on LOST, PHANTOM or UNMEASURED, on a hung-task/BUG/Oops line,
#   or a create that failed; PASS on WAITED or GUARDED with every name read
#   back.  The trample is one-shot (it disarms itself and the pause), so each
#   TRAMPLE lap holds exactly one release.
#
# BUDGET (derived): setup ~2 s (mkdir + 2 creates + arm over ssh), the pause
# PAUSE_MS (3 s default), the local create bounded by the pause plus a handoff
# (~1 s): CREATE_S=PAUSE_MS/1000+10; readback 2 x 2 s; logs 2 x 3 s; ~20 s a
# lap.  A queue line's bound: LAPS x 30 + 30.
#
# Usage: tests/phantom_regrant_lap.sh
# Env:   MXFS_NODE_LIST "A,B" (a lap queue's '#@pool 2'; no default), LAPS
#        (default 4), PAUSE_MS (default 3000), LOCAL_DELAY_MS (default 800)
# Evidence: /mxfs/evidence/phantom_regrant/<UTC stamp>/
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSHP="$REPO/tools/mxfs_sshpass.sh"
NL=${MXFS_NODE_LIST:?MXFS_NODE_LIST: the two pool nodes, from a lap queue with #@pool 2 (tests/lap_queue.sh)}
case $NL in *,*) ;; *) echo "MXFS_NODE_LIST=[$NL] names one node; this lap needs two" >&2; exit 2 ;; esac
A=${NL%%,*}
B=${NL##*,}
LAPS=${LAPS:-4}
PAUSE_MS=${PAUSE_MS:-3000}
LOCAL_DELAY_MS=${LOCAL_DELAY_MS:-800}
TRAMPLE=${TRAMPLE:-0}
for v in LAPS PAUSE_MS LOCAL_DELAY_MS TRAMPLE; do
    case ${!v} in ''|*[!0-9]*) echo "$v=[${!v}] is not a whole number" >&2; exit 2 ;; esac
done
[ "$LOCAL_DELAY_MS" -lt "$PAUSE_MS" ] || { echo "LOCAL_DELAY_MS=$LOCAL_DELAY_MS must fall inside PAUSE_MS=$PAUSE_MS" >&2; exit 2; }
CREATE_S=$((PAUSE_MS / 1000 + 10))
MNT=/mnt/shared
P=/sys/module/mxfs/parameters
EVID="/mxfs/evidence/phantom_regrant/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$EVID" || exit 2

on() {  # <host> <cmd> [timeout]: bounded on the node too, 2 s inside the local bound
    local t=${3:-30}
    timeout "$t" "$SSHP" "$1" "timeout -k 2 $((t > 4 ? t - 2 : 2)) bash -c $(printf '%q' "$2")" </dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'
    return "${PIPESTATUS[0]}"
}
say() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$EVID/log"; }
disarm() {
    on "$B" "echo 0 > $P/dbg_rel_pause_ms; echo 0 > $P/dbg_rel_pause_stage; echo 0 > $P/dbg_rel_pause_ino; if [ -w $P/dbg_rel_pause_trample ]; then echo 0 > $P/dbg_rel_pause_trample; fi; echo DISARM \$(cat $P/dbg_rel_pause_ms)" 20 | grep -aq '^DISARM 0' \
        || say "disarming $B did not read back 0"
}
# the three probes the verdicts read are dynamic debug (pal/mxfs_probe.h):
# on for this run only, by format, on both nodes
PROBES="P-D512-RELPAUSE P106-STALE-EX P63-HANDOFF"
probes() {  # <+p|-p>
    local h f
    for h in "$A" "$B"; do
        for f in $PROBES; do
            on "$h" "echo 'module mxfs format \"$f\" $1' > /proc/dynamic_debug/control && echo DD_OK" 20 | grep -q DD_OK \
                || say "dynamic debug $f $1 refused on $h"
        done
    done
}
# with rel_late_run bit 64 no local acquire asks the lock manager before the
# unlock has returned, so TRAMPLE=1 would never reach the marker-to-unlock
# window this lap is about: that bit is cleared on B for the run
RLR=""
cleanup() { disarm; probes -p; [ -z "$RLR" ] || on "$B" "echo $RLR > $P/rel_late_run" 20; }
trap cleanup EXIT

for h in "$A" "$B"; do
    [ "$(on "$h" "grep -c ' $MNT mxfs ' /proc/mounts" 20)" = 1 ] || { say "FAIL: $h has no mxfs mount on $MNT; prepare the rig first"; exit 1; }
    on "$h" "test -w $P/dbg_rel_pause_ino && echo HAVE" 20 | grep -q HAVE || { say "FAIL: $h's module has no dbg_rel_pause_ino"; exit 1; }
done
say "nodes A=$A B=$B laps=$LAPS pause_ms=$PAUSE_MS local_delay_ms=$LOCAL_DELAY_MS trample=$TRAMPLE builds: $(on "$A" 'cat /sys/module/mxfs/srcversion' 20) $(on "$B" 'cat /sys/module/mxfs/srcversion' 20)"
for h in "$A" "$B"; do
    say "PARAMS $h $(on "$h" "cd $P && for p in acq_relmark_wait acq_relmark_wait_ms dbg_rel_pause_trample; do printf '%s=%s ' \$p \"\$(cat \$p 2>/dev/null || echo absent)\"; done; echo" 20)"
done
if [ "$TRAMPLE" = 1 ]; then
    on "$B" "test -w $P/dbg_rel_pause_trample && echo HAVE" 20 | grep -q HAVE || { say "FAIL: $B's module has no dbg_rel_pause_trample (TRAMPLE=1)"; exit 1; }
    RLR=$(on "$B" "cat $P/rel_late_run 2>/dev/null" 20 | grep -aoE '^[0-9]+$')
    [ -z "$RLR" ] || on "$B" "echo $((RLR & ~64)) > $P/rel_late_run" 20
    say "rel_late_run on $B: ${RLR:-absent}, for this run $([ -z "$RLR" ] || echo $((RLR & ~64)))"
fi
probes +p
TAG="PHR-$(date -u +%Y%m%dT%H%M%SZ)-$$"
D0="$MNT/.phr_$TAG"
on "$B" "mkdir -p '$D0' && echo OK" 20 | grep -q OK || { say "FAIL: cannot make $D0 on $B"; exit 1; }

bad=0 vac=0 phantom=0 lost=0 waited=0 guarded=0
for lap in $(seq 1 "$LAPS"); do
    d="$D0/d$lap"
    t_start=$(on "$B" "date +%s" 20)
    # 1. B: fresh dir, a file, arm, a second file (grant held, pause armed)
    out=$(on "$B" "echo '$TAG lap$lap' > /dev/kmsg; mkdir '$d' && echo x > '$d/f1' || exit 1
        ino=\$(stat -c %i '$d')
        if [ $TRAMPLE = 1 ]; then echo 1 > $P/dbg_rel_pause_trample; fi
        echo \$ino > $P/dbg_rel_pause_ino; echo 5 > $P/dbg_rel_pause_stage; echo $PAUSE_MS > $P/dbg_rel_pause_ms
        echo x > '$d/f2' || exit 1
        echo INO=\$ino ARM=\$(cat $P/dbg_rel_pause_stage)/\$(cat $P/dbg_rel_pause_ms)" 20)
    dino=$(grep -ao 'INO=[0-9]*' <<<"$out" | cut -d= -f2)
    arm=$(grep -ao 'ARM=[0-9/]*' <<<"$out" | cut -d= -f2)
    if [ -z "$dino" ] || [ "$arm" != "5/$PAUSE_MS" ]; then
        say "FAIL: lap$lap setup on $B: [$out]"; bad=1; disarm; continue
    fi
    # 2. A's create in the background: BASTs B, whose release pauses at stage 5
    on "$A" "T0=\$(date +%s%N); echo y > '$d/a$lap'; echo A_RC=\$?; echo A_MS=\$(( (\$(date +%s%N) - T0) / 1000000 ))" "$CREATE_S" > "$EVID/lap$lap-a.txt" & pa=$!
    # 3. B's local create, LOCAL_DELAY_MS into the pause
    sleep "$(awk "BEGIN{print $LOCAL_DELAY_MS/1000}")"
    on "$B" "T0=\$(date +%s%N); echo z > '$d/b$lap'; echo B_RC=\$?; echo B_MS=\$(( (\$(date +%s%N) - T0) / 1000000 ))" "$CREATE_S" > "$EVID/lap$lap-b.txt"
    wait $pa
    # 4. disarm (read back 0)
    disarm
    # 5. logs, then the readback after each node drops its caches
    since=$(( ${t_start:-$(date +%s)} - 2 ))
    kb="$EVID/kmsg-lap$lap-$B.txt"; ka="$EVID/kmsg-lap$lap-$A.txt"
    on "$B" "journalctl -k --since @$since --no-pager -o short-unix" 40 > "$kb"
    on "$A" "journalctl -k --since @$since --no-pager -o short-unix" 40 > "$ka"
    arc=$(grep -ao 'A_RC=[0-9]*' "$EVID/lap$lap-a.txt" | cut -d= -f2); ams=$(grep -ao 'A_MS=[0-9]*' "$EVID/lap$lap-a.txt" | cut -d= -f2)
    brc=$(grep -ao 'B_RC=[0-9]*' "$EVID/lap$lap-b.txt" | cut -d= -f2); bms=$(grep -ao 'B_MS=[0-9]*' "$EVID/lap$lap-b.txt" | cut -d= -f2)
    # LOST: a name whose create reported success (f1/f2 in the setup, aN with
    # A_RC=0, bN with B_RC=0) missing on a node.  A create that never reported
    # (its bound killed it) or failed, or a readback that could not be read, is
    # UNMEASURED: no entry is known to have existed, so none is called lost.
    rb=""
    rbad=0 unmeas=0
    for h in "$A" "$B"; do
        got=$(on "$h" "sync; echo 2 > /proc/sys/vm/drop_caches; cd '$d' && for n in f1 f2 a$lap b$lap; do [ -e \$n ] && printf '%s+' \$n || printf '%s-' \$n; done; echo" 20 | tail -1)
        rb="$rb $h=[$got]"
        case $got in
            '') unmeas=1 ;;
            *f1-*|*f2-*) rbad=1 ;;
        esac
        case $got in *a$lap-*) [ "${arc:-x}" = 0 ] && rbad=1 || unmeas=1 ;; esac
        case $got in *b$lap-*) [ "${brc:-x}" = 0 ] && rbad=1 || unmeas=1 ;; esac
    done
    np=$(grep -ac "P-D512-RELPAUSE ino=$dino stage=5" "$kb")
    ne=$(grep -ac "P-D512-RELPAUSE-END ino=$dino stage=5" "$kb")
    # B's lines for dN after its pause began
    ord=$(awk -v ino="ino=$dino " '
        index($0, "P-D512-RELPAUSE " ino) && !p {p=NR}
        p && index($0, ino) && /P-RELMARK-REINSTALL-REFUSED/ {rr++}
        p && index($0, ino) && /P-ACQ-UNCERTIFIED/ {un++}
        p && index($0, ino) && /P106-STALE-EX/ {st++}
        p && index($0, ino) && /P-REL-COMMIT-UNDER-ACQ/ {cu++}
        p && index($0, ino) && /P-ACQ-RELMARK-WAIT/ && /outcome=released/ {wr++}
        p && index($0, ino) && /P-ACQ-RELMARK-WAIT/ && /outcome=bound/ {wb++}
        p && index($0, ino) && /P-PHR-ROUTE/ {pr++}
        index($0, "P-DBG-REL-TRAMPLE " ino) {tr++}
        END {printf "reinstall_refused=%d acq_uncertified=%d stale_ex=%d commit_under_acq=%d relmark_wait_released=%d relmark_wait_bound=%d route_lines=%d trample=%d", rr, un, st, cu, wr, wb, pr, tr}' "$kb")
    hand=$(grep -ac "P63-HANDOFF ino=$dino " "$ka")
    oops=$(cat "$ka" "$kb" | grep -acE 'blocked for more than|BUG:|Oops|KASAN|general protection|list_add corruption|list_del corruption|refcount_t:')
    v=PASS
    if [ "$np" = 0 ]; then
        v=VACUOUS; vac=$((vac + 1))
    elif grep -qE 'acq_uncertified=[1-9]|relmark_wait_bound=[1-9]' <<<"$ord"; then
        # EX handed out on the released tenure (the hypothesis's damage path),
        # or the fix's wait ran out
        v=PHANTOM; phantom=$((phantom + 1))
    elif grep -qE 'reinstall_refused=[1-9]' <<<"$ord"; then
        # the answer named the released tenure and was not used: the fix's
        # wait for the release's unlock, then a fresh grant
        if grep -qE 'relmark_wait_released=[1-9]' <<<"$ord"; then
            v=GUARDED; guarded=$((guarded + 1))
        else
            v=PHANTOM; phantom=$((phantom + 1))
        fi
    fi
    [ "$unmeas" = 1 ] && [ "$v" != PHANTOM ] && v=UNMEASURED
    [ "$rbad" = 1 ] && { v=LOST; lost=$((lost + 1)); }
    if [ "$v" = PASS ]; then
        rem=$((PAUSE_MS - LOCAL_DELAY_MS - 300))
        if [ "${bms:-0}" -ge "$rem" ]; then v=WAITED; waited=$((waited + 1)); fi
    fi
    [ "${arc:-x}" = 0 ] && [ "${brc:-x}" = 0 ] || bad=1
    [ "$oops" = 0 ] || bad=1
    case $v in PHANTOM|LOST|UNMEASURED) bad=1 ;; esac
    say "lap$lap $v dir=$dino pause=[begin=$np end=$ne] B=[$ord] A_handoff=$hand creates=[A rc${arc:-?}/${ams:-?}ms B rc${brc:-?}/${bms:-?}ms] oops_lines=$oops readback:$rb"
done
# The run's directories are left in place: removing them freed their inode
# numbers, the next run's mkdir reused them, and the peer's stale cached
# incarnation of the reused number (poison, recycle, ~1 s acquire attempts)
# pushed creates past CREATE_S -- lapq_phr2 line 8 laps 1-3, UNMEASURED.  Each
# queue's prep makes the filesystem anew.
res=PASS
[ "$bad" = 1 ] && res=FAIL
[ "$res" = PASS ] && [ $((waited + guarded)) = 0 ] && res=VACUOUS
say "RESULT: $res laps=$LAPS trample=$TRAMPLE waited=$waited guarded=$guarded phantom=$phantom lost=$lost vacuous=$vac evidence=$EVID"
[ "$res" = PASS ]
