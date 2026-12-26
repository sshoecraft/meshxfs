#!/bin/bash
# teardown_ack_park_lap.sh — a release acknowledgement held inside its send
# across the sending node's own transport stop, on a prepared 2-node rig
# (2/net/mesh/direct: `./run.sh 2/net/mesh/direct --pool prep_cluster` first,
# inside the lap queue that holds the two pool nodes).
#
# WHAT IT REPRODUCES.
#   D-PEER-TRANSPORT-FREED-UNDER-A-SENDING-LOCK-WORKER-UMOUNT-HANGS-ON-FREED-MUTEX:
#   a clean unmount freed the peer transport while a request worker was still
#   sending a release's acknowledgement through it; the worker slept for good on
#   a freed mutex and the unmount, joining it, never returned (lapq_dra4,
#   chk_clean).  The window was the few milliseconds between the worker's read of
#   the transport and its lock of the send lock.  dbg_teardown_ack_park holds the
#   first acknowledgement the victim sends after its teardown begins for PARK_MS
#   at exactly that point, so the transport is stopped while the worker holds it.
#   With the transport freed only after the workers are joined, the held send
#   finds the transport stopped and the unmount returns.
#
#   D-TEARDOWN-SEND-FAILURE-FENCES-A-DEPARTING-PEER-WHOSE-GOODBYE-IS-STILL-DRAINING
#   (H-TDF1, from the code): a send that fails during the victim's own stop, to a
#   peer whose GOODBYE the victim's receive thread is still draining behind its
#   request workers, declares that peer dead.  SHAPE=umount makes that likely:
#   both nodes unmount at once, and the held worker keeps the victim's receive
#   thread in the GOODBYE's drain.
#
# SHAPES.
#   SHAPE=drop (default): the victim unmounts while its peer stays mounted and
#     drops its caches, so the peer's releases of the victim's files arrive
#     during the victim's teardown and no GOODBYE comes from the peer.  Setup per
#     lap: the victim creates NFILES files and the peer stats them.
#   SHAPE=umount: both unmount at once (chk_clean's shape); the victim creates
#     NFILES files and the peer PNFILES (default NFILES), the victim stats all of
#     the peer's and the peer the first PSTAT of the victim's (default all).
#     With PARK=1 the peer's releases into the victim's teardown queue on the
#     held worker's shard and are served after the hold (lapq_pts1 lines 15-19:
#     P-RRQ-STATS max_depth ~2600 at 6000/6000, 11-17 s of drain after the
#     hold), so a small PNFILES and PSTAT keep the backlog, and the unmount's
#     time past the hold, small.
#
# DIRTY=1 (with PARK=1 for D-TEARDOWN-REQUEST-WORKER-USES-FREED-DISKLOCK-OOPS-AFTER-FAILED-REMOUNT; SHAPE=umount is
#   the shape whose peer releases still reach the victim inside its teardown -- the park straddled 4 of 4 there in
#   lapq_tdo1 -- while in SHAPE=drop they are served before it, or after the teardown has routed its mastership away,
#   lapq_tdo2/tdo5: park begin=0, rrq_after_gone=0): the
#   victim is armed with dbg_depart_race=1 before its unmount, a one-shot that poisons its own session just before the
#   clean-departure CAS, so the departure is unclean (P-DEPART-POISON-WINS): no GOODBYE, no late hand-off of the
#   disklock, which the teardown then destroys itself -- the path of a failed mount's unwind (pve1, lapq_pgc2).  A
#   clean unmount hands the disklock to the late release instead (P-TEARDOWN-ORDER disklock_gone=0), so it never
#   reaches that destroy (lapq_tdo1 line 5: 8 of 8 teardowns disklock_gone=0).  The peer, which stays mounted, then
#   declares the victim dead and fences it: those lines are counted (deaths=[...]) and do not fail the lap; an oops, a
#   failed remount or a bad readback still does.  A lap without one 'P-DEPART-RACE-INJECT point=1' and a
#   P-DEPART-POISON-WINS on the victim is VACUOUS.  Every lap prints the victim's
#   tord=[workers_first disklock_gone rrq_after_gone disklock_late_use].
#
# TRAFFIC_S=<s> (SHAPE=drop, no PEER_GBDELAY_MS): the peer's single cache drop becomes TRAFFIC_S seconds of stat passes
#   over the victim's directory, each followed by a cache drop, started 0.5 s before the victim's unmount -- grants and
#   releases the victim serves all through its teardown.  The single drop ends in ~120 ms, before the teardown starts:
#   lapq_tdo2 line 3 (DIRTY=1 PARK=1) served all 2954 of the peer's items before it (P-RRQ-STATS max_depth=1, no park,
#   rrq_after_gone=0).  pve1's oops had pve2 still sending releases into its teardown.  A lap's bound grows by
#   TRAFFIC_S.  (Measured in lapq_tdo4 line 3: one stat pass took ~24 s, blocked behind the departing victim, so the
#   loop made one pass a lap and nothing reached the teardown; TD_HOLD_MS below is the shape that does.)
#
# TD_HOLD_MS=<ms> (SHAPE=drop, no TRAFFIC_S/PEER_GBDELAY_MS) with PEER_DROP_AT_S=<s> (default 3, inside the hold): the
#   victim is armed with dbg_teardown_lease_hold_ms, a one-shot sleep in its DLM teardown after the lease stop -- peer
#   transport and request workers live, before the disklock block -- and its unmount starts first; the peer's cache
#   drop (its releases of the victim's files) starts PEER_DROP_AT_S later, inside the hold (the victim's whole unmount
#   took 0.26-1.8 s without a hold), so the releases are queued and served inside the teardown and, with PARK=1, the
#   first acknowledgement holds a worker past the hold, across the disklock block.  A lap without one
#   P-DBG-TEARDOWN-LEASE-HOLD line on the victim is VACUOUS.  The unmount budget grows by the hold.
#
# DISC=1 (with PARK=0; SHAPE=umount is the shape that serves releases in the
#   victim's teardown): instead of the hold, the victim is armed with
#   dbg_teardown_disconnect_cb=1, so the first release acknowledgement it sends
#   once its teardown has reached the release-all (past the point where
#   dl_suspect_lock_late_free=0 destroys the suspect mutex, in every arm alike)
#   first calls the lock network's disconnect callback for the peer, as a send
#   that met a reset does; the connection stays up.  An acknowledgement goes out
#   there only while the peer's own releases still arrive, so a lap whose peer
#   finished releasing before the victim's release-all began is VACUOUS.  That
#   runs D-TEARDOWN-SEND-FAILURE's decision on purpose: with
#   dl_suspect_lock_late_free=0 and dl_teardown_no_tcp_death=0 the record
#   predicts the immediate-death branch (the suspect table's mutex already
#   destroyed), with the switches on the deferred or the in-teardown branch.
#   A DISC lap is VACUOUS unless the victim logged exactly one
#   P-DBG-TEARDOWN-DISCONNECT-CB line; the branch the callback took after it,
#   and that line's suspect_lock (1 the mutex was there, 0 it was gone), are
#   printed as disc=[...].
#
# PEER_GBDELAY_MS=<ms> (with PARK=0 DISC=0, SHAPE=drop): the SURVIVING node (the
#   peer, which stays mounted) is armed with dbg_goodbye_rx_delay_ms=<ms>, so its
#   receive thread holds the victim's GOODBYE that long after the hand-off and
#   request drains (dlm/v5_mount.c NODE_LEAVE) and before the suspect clear.  The
#   drop alone is over in ~150 ms, before the GOODBYE, so the peer then goes on
#   taking grants on the victim's files (stat passes, about half of them mastered
#   by the victim) for TRAFFIC_S = the hold + 3 s; its requests meet the victim's
#   stopped transport while it still counts the victim a member:
#   D-SURVIVOR-SEND-FAILURE-DECLARES-A-DEPARTING-PEER-DEAD-WHILE-ITS-GOODBYE-DRAINS.
#   The kernel logs are read after the traffic ends, so they cover the hold's end.
#   A lap's bound grows by TRAFFIC_S + 2 s over the drop shape's 137 s.
#   A lap is VACUOUS unless the peer logged exactly one P-DBG-GOODBYE-RX-DELAY
#   line.  Printed per lap as gbdelay=[...]: on the peer, after that line, the
#   disconnect callback's deferrals for the victim, the grace checker's outcome
#   (declared dead, P-TCP-SUSPECT-DEPARTED, cancelled on an ACTIVE socket), the
#   fence and death lines, and the GOODBYE's own outcome (P-GOODBYE-RX or
#   P-GOODBYE-DEAD-IGNORED); with dl_goodbye_rx_no_tcp_death=1 (the fix) also its
#   P-TCP-DISCONNECT-GOODBYE-PENDING / P-TCP-SUSPECT-GOODBYE-PENDING lines, each a
#   broken connection to the victim met while its GOODBYE waited.  A death or
#   fence line fails the lap as everywhere.  PARAMS prints the switch per node.
#
# VIC_LATE_DELAY_MS=<ms> (with PARK=0 DISC=0, SHAPE=drop; alone or with
#   PEER_GBDELAY_MS): the VICTIM is armed with dbg_late_release_delay_ms=<ms>, so
#   its clean unmount holds its heartbeat-slot release that long (heartbeat still
#   beating), and the peer cannot retire it by seeing the slot released
#   (P163-CLEAN-DEPART) while its lock-network grace for it runs.  That is what
#   saved rig_depart_wall/20261106T191807Z: the survivor's ACK send to the
#   departing node failed (EPIPE) while its GOODBYE drained, the 2000 ms grace
#   armed, and the slot release was seen 1.41 s later; the GOODBYE was processed
#   10.5 s later.  A departure whose releases outlast its 3 s acknowledgement
#   wait (large NFILES) sends those ACKs naturally.  A lap is VACUOUS unless the
#   victim logged exactly one P-DBG-LATE-RELEASE-DELAY (and, with
#   PEER_GBDELAY_MS, the peer one P-DBG-GOODBYE-RX-DELAY); gbdelay=[...] then
#   also prints the peer's P-PEER-SEND-TEARDOWN and P163-CLEAN-DEPART counts.
#   The victim's unmount budget grows by the hold.  The victim's own files are
#   mastered by the victim (lapq_sgd3: 100,000 of them gave its departure 2,920
#   remote releases, all ACKed in 993 ms), so VSTAT=<n> has the peer make n files
#   in its own directory and the victim stat them: grants on the peer's inodes,
#   n releases to the peer at the departure (each seed bounded by SEED_S, the
#   victim's stats by STAT_S).
#
# EACH LAP: the setup; with PARK=1 the victim is armed (dbg_teardown_ack_park=1,
# dbg_teardown_ack_park_ms=PARK_MS, both read back); the module's debug lines on;
# the shape's unmount(s); both nodes disarmed (read back 0: the arm is a module
# global that a remount keeps, so an arm a VACUOUS lap left unconsumed would hold
# the next lap's peer too); both kernel logs for the window; with SHAPE=drop the
# peer then creates and stats a file; the unmounted node(s) mount again.  The
# victim alternates between the two nodes.  A PARK=1 lap whose PEER logged a
# P-DBG-ACK-PARK begin is INVALID and fails the run: it was not the shape it
# claims (peer_park=N in its park=[...]).
#
# A LAP FAILS on: an unmount not returning 0 within UMOUNT_BUDGET plus the hold;
# a hung-task, BUG, Oops, KASAN, general-protection or list/refcount corruption
# line on either node; a death declared or a fence issued by either node in the
# window (the legacy 'TCP peer N disconnected' with no grace, P-TCPDEATH*,
# P236-FENCEKIND, P-GOODBYE-DEAD-IGNORED); the peer's create or stat after the
# departure failing (drop); a node not mounting again; the readback after the
# remount (the victim's own directory, and with SHAPE=umount the peer's too:
# NFILES names, and every 100th file reading 'x') finding a name missing or a
# sampled file wrong.  A deferred-death line ('disconnected -- deferring death')
# and a P-TCP-DISCONNECT-IN-TEARDOWN line (dl_teardown_no_tcp_death) are
# counted and printed, not failed: each is the callback declaring nothing.
# Each node's dl_suspect_lock_late_free, dl_teardown_no_tcp_death and
# tcp_death_grace_ms are printed at the start (PARAMS), so a lap names its arm.
# A PARK=1 lap is VACUOUS unless the victim logged exactly one P-DBG-ACK-PARK
# begin and end and the end shows running_before=1 running_after=0, the
# transport stopped while the send was held.  Recorded with it: the end line's
# held_ms, send_ms and ret; whether P-RRQ-STATS (printed after the request
# workers' join) and 'peer: shutdown complete' (the transport's free) come after
# the end line; the victim's P-PEER-SEND-TEARDOWN count (a send that took the
# hard-error path) and teardown_releases_served; after the end line, the sends
# that took the hard-error path and which branch the disconnect callback took
# (legacy death, deferred, in_teardown), the GOODBYE lines, and
# decision_before_goodbye=1 when the callback's first line there came before the
# victim processed the peer's GOODBYE (H-TDF1's order).
#
# BUDGETS, from this rig (lapq_dra3's rig_depart_wall laps, 2026-11-06): one
# node created 100,000 files in 127-154 s (~700/s), so NFILES=6000 takes ~9 s:
# SEED_S=30.  The peer's stats each take a grant (~700/s): ~9 s, STAT_S=25; its
# drop of caches releases one grant per inode: DROP_S=25.  A clean unmount
# holding 100,000 grants took 16-24 s, and one holding ~9,000 (lapq_dra4) ~3 s:
# UMOUNT_BUDGET=12, plus the hold.  A remount took 5-6 s: MOUNT_S=15.  The
# readback is one directory read and 60 inode grants a directory (~700 grants/s
# on this rig): 5 s a directory, one with SHAPE=drop, two with SHAPE=umount.  A
# lap is at most SEED_S + STAT_S + UMOUNT_BUDGET + PARK_MS/1000 + MOUNT_S (twice
# with SHAPE=umount) + the readback + 40 s of log reads and probes: 157 s with
# the defaults, SHAPE=umount and PARK_MS=10000 (137 drop, 147 umount without the
# hold).  A queue line's bound: LAPS x 157 + 60.
#
# Usage: tests/teardown_ack_park_lap.sh
# Env:   MXFS_NODE_LIST "A,B" (a lap queue's '#@pool 2'; A is the first victim;
#        no default: a list of this script's own could name VMs another run
#        holds), SHAPE, PARK (default 1), PARK_MS (default 10000), LAPS (default
#        4), NFILES (default 6000), SEED_S, STAT_S, DROP_S, UMOUNT_BUDGET, MOUNT_S
# Evidence: /mxfs/evidence/teardown_ack_park/<UTC stamp>/
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSHP="$REPO/tools/mxfs_sshpass.sh"
NL=${MXFS_NODE_LIST:?MXFS_NODE_LIST: the two pool nodes, from a lap queue with #@pool 2 (tests/lap_queue.sh)}
case $NL in *,*) ;; *) echo "MXFS_NODE_LIST=[$NL] names one node; this lap needs two" >&2; exit 2 ;; esac
A=${NL%%,*}
B=${NL##*,}
SHAPE=${SHAPE:-drop}
case $SHAPE in drop|umount) ;; *) echo "SHAPE=[$SHAPE]: drop or umount" >&2; exit 2 ;; esac
PARK=${PARK:-1}
PARK_MS=${PARK_MS:-10000}
DISC=${DISC:-0}
DIRTY=${DIRTY:-0}
TRAFFIC=${TRAFFIC_S:-0}
TDHOLD=${TD_HOLD_MS:-0}
DROPAT=${PEER_DROP_AT_S:-3}
GBD=${PEER_GBDELAY_MS:-0}
VLD=${VIC_LATE_DELAY_MS:-0}
VSTAT=${VSTAT:-0}
LAPS=${LAPS:-4}
NFILES=${NFILES:-6000}
PNFILES=${PNFILES:-$NFILES}
PSTAT=${PSTAT:-$NFILES}
SEED_S=${SEED_S:-30}
STAT_S=${STAT_S:-25}
DROP_S=${DROP_S:-25}
UMOUNT_BUDGET=${UMOUNT_BUDGET:-12}
MOUNT_S=${MOUNT_S:-15}
for v in PARK PARK_MS DISC DIRTY TRAFFIC TDHOLD DROPAT GBD VLD VSTAT LAPS NFILES PNFILES PSTAT SEED_S STAT_S DROP_S UMOUNT_BUDGET MOUNT_S; do
    case ${!v} in ''|*[!0-9]*) echo "$v=[${!v}] is not a whole number" >&2; exit 2 ;; esac
done
case $DIRTY in 0|1) ;; *) echo "DIRTY=[$DIRTY]: 0 or 1" >&2; exit 2 ;; esac
# DIRTY=1 with SHAPE=umount: the peer is departing too while the victim departs unclean; its own unmount still has to
# return rc 0 within the budget, which the lap checks as for any umount-shape lap
if [ "$TRAFFIC" -gt 0 ]; then
    [ "$SHAPE" = drop ] && [ "$GBD" = 0 ] \
        || { echo "TRAFFIC_S needs SHAPE=drop and no PEER_GBDELAY_MS (which runs its own traffic)" >&2; exit 2; }
fi
if [ "$TDHOLD" -gt 0 ]; then
    [ "$SHAPE" = drop ] && [ "$GBD" = 0 ] && [ "$TRAFFIC" = 0 ] \
        || { echo "TD_HOLD_MS needs SHAPE=drop, no PEER_GBDELAY_MS and no TRAFFIC_S (the peer's drop is timed into the hold)" >&2; exit 2; }
    [ $((DROPAT * 1000)) -lt "$TDHOLD" ] \
        || { echo "PEER_DROP_AT_S=$DROPAT must fall inside TD_HOLD_MS=$TDHOLD" >&2; exit 2; }
fi
[ "$DISC" = 1 ] && [ "$PARK" = 1 ] && { echo "DISC=1 and PARK=1 together: one exerciser a lap" >&2; exit 2; }
if [ "$GBD" -gt 0 ] || [ "$VLD" -gt 0 ]; then
    [ "$PARK" = 0 ] && [ "$DISC" = 0 ] && [ "$SHAPE" = drop ] \
        || { echo "PEER_GBDELAY_MS / VIC_LATE_DELAY_MS need PARK=0 DISC=0 SHAPE=drop (one exerciser a lap, and a peer that stays mounted)" >&2; exit 2; }
fi
[ "$PSTAT" -le "$NFILES" ] || { echo "PSTAT=$PSTAT is more than the victim's NFILES=$NFILES" >&2; exit 2; }
# the hold's own time only with a hold
UB=$UMOUNT_BUDGET
[ "$PARK" = 1 ] && UB=$((UMOUNT_BUDGET + PARK_MS / 1000))
# the victim's held slot release is inside its unmount
[ "$VLD" -gt 0 ] && UB=$((UB + (VLD + 999) / 1000))
# and so is its teardown's hold
[ "$TDHOLD" -gt 0 ] && UB=$((UB + (TDHOLD + 999) / 1000))
MNT=/mnt/shared
EVID="/mxfs/evidence/teardown_ack_park/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$EVID" || exit 2

on() {  # <host> <cmd> [timeout]: the command bounded on the node too, 2 s inside
    # the local bound, so a step that overruns is killed where it runs and
    # cannot keep the mount busy for the next step (the local timeout alone ends
    # only the ssh client: lapq_pts1 line 12's stat ran on and its umount failed
    # 'target is busy')
    local t=${3:-60}
    timeout "$t" "$SSHP" "$1" "timeout -k 2 $((t > 4 ? t - 2 : 2)) bash -c $(printf '%q' "$2")" </dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'
    return "${PIPESTATUS[0]}"
}
say() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$EVID/log"; }
mounted() { on "$1" "grep -c ' $MNT mxfs ' /proc/mounts" 20; }
dyndbg() {  # <+p|-p>: the module's debug lines on or off, on both nodes
    local h
    for h in "$A" "$B"; do
        on "$h" "echo 'module mxfs format \"%s%pV\" $1' > /proc/dynamic_debug/control && echo DD_OK" 20 | grep -q DD_OK \
            || say "dynamic debug $1 refused on $h"
    done
}
disarm() {
    local h
    for h in "$A" "$B"; do
        on "$h" "echo 0 > /sys/module/mxfs/parameters/dbg_teardown_ack_park; if [ -w /sys/module/mxfs/parameters/dbg_teardown_disconnect_cb ]; then echo 0 > /sys/module/mxfs/parameters/dbg_teardown_disconnect_cb; fi; echo 0 > /sys/module/mxfs/parameters/dbg_goodbye_rx_delay_ms; if [ -w /sys/module/mxfs/parameters/dbg_late_release_delay_ms ]; then echo 0 > /sys/module/mxfs/parameters/dbg_late_release_delay_ms; fi; if [ -w /sys/module/mxfs/parameters/dbg_depart_race ]; then echo 0 > /sys/module/mxfs/parameters/dbg_depart_race; fi; if [ -w /sys/module/mxfs/parameters/dbg_teardown_lease_hold_ms ]; then echo 0 > /sys/module/mxfs/parameters/dbg_teardown_lease_hold_ms; fi" 20 >/dev/null
    done
    dyndbg -p
}
trap disarm EXIT
# <node> <dir> [n]: n files (default NFILES) made in it, s1..sn
seed() {
    on "$1" "mkdir -p $MNT/$2 && cd $MNT/$2 && for i in \$(seq 1 ${3:-$NFILES}); do echo x > s\$i || exit 1; done; echo SEED_OK" "$SEED_S" | grep -q SEED_OK
}
# <node> <dir> [n]: every file in it stat'ed (each takes the inode's lock), or
# only s1..sn; prints the count stat'ed
statall() {
    if [ -n "${3:-}" ]; then
        on "$1" "cd $MNT/$2 && echo STAT_N=\$(seq -f 's%.0f' 1 $3 | xargs stat -c %i | wc -l)" "$STAT_S" | grep -ao 'STAT_N=[0-9]*' | cut -d= -f2
    else
        on "$1" "cd $MNT/$2 && echo STAT_N=\$(find . -type f -exec stat -c %i {} + | wc -l)" "$STAT_S" | grep -ao 'STAT_N=[0-9]*' | cut -d= -f2
    fi
}
# <file> <key>: the value of the first key=N in a step's output
val() { grep -ao "$2=-\?[0-9]*" "$1" 2>/dev/null | head -1 | cut -d= -f2; }
# <node> <dir>: what a lap's node wrote before the unmounts, read after the
# remount: the names in the directory counted (one directory read, no inode
# lock), and every 100th file's content read (each takes its inode's lock, ~1 s
# for 60).  Prints <names>/<bad>: n/0 when nothing was lost (n, the third
# argument, the files the node made there, default NFILES).
readback() {
    on "$1" "cd $MNT/$2 && n=\$(ls -f | grep -c '^s[0-9][0-9]*\$'); b=0; for i in \$(seq 1 100 ${3:-$NFILES}); do [ \"\$(cat s\$i 2>/dev/null)\" = x ] || b=\$((b+1)); done; echo RB=\$n/\$b" 30 | grep -ao 'RB=[0-9]*/[0-9]*' | cut -d= -f2
}

for h in "$A" "$B"; do
    [ "$(mounted "$h")" = 1 ] || { say "FAIL: $h has no mxfs mount on $MNT; prepare the rig first"; exit 1; }
    on "$h" "test -w /sys/module/mxfs/parameters/dbg_teardown_ack_park && echo HAVE" 20 | grep -q HAVE \
        || { say "FAIL: $h's loaded module has no dbg_teardown_ack_park"; exit 1; }
    if [ "$DIRTY" = 1 ]; then
        on "$h" "test -w /sys/module/mxfs/parameters/dbg_depart_race && echo HAVE" 20 | grep -q HAVE \
            || { say "FAIL: $h's loaded module has no dbg_depart_race"; exit 1; }
    fi
    if [ "$DISC" = 1 ]; then
        on "$h" "test -w /sys/module/mxfs/parameters/dbg_teardown_disconnect_cb && echo HAVE" 20 | grep -q HAVE \
            || { say "FAIL: $h's loaded module has no dbg_teardown_disconnect_cb"; exit 1; }
    fi
    if [ "$GBD" -gt 0 ]; then
        on "$h" "test -w /sys/module/mxfs/parameters/dbg_goodbye_rx_delay_ms && echo HAVE" 20 | grep -q HAVE \
            || { say "FAIL: $h's loaded module has no dbg_goodbye_rx_delay_ms"; exit 1; }
    fi
    if [ "$VLD" -gt 0 ]; then
        on "$h" "test -w /sys/module/mxfs/parameters/dbg_late_release_delay_ms && echo HAVE" 20 | grep -q HAVE \
            || { say "FAIL: $h's loaded module has no dbg_late_release_delay_ms"; exit 1; }
    fi
done
DEV=$(on "$A" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" { print \$1 }' /proc/mounts" 20)
[ -n "$DEV" ] || { say "FAIL: cannot read the mounted device"; exit 1; }
say "nodes A=$A B=$B dev=$DEV shape=$SHAPE park=$PARK park_ms=$PARK_MS disc=$DISC dirty=$DIRTY peer_gbdelay_ms=$GBD vic_late_delay_ms=$VLD laps=$LAPS nfiles=$NFILES umount_budget=${UB}s builds: $(on "$A" 'cat /sys/module/mxfs/srcversion' 20) $(on "$B" 'cat /sys/module/mxfs/srcversion' 20)"
# the switches an A/B arm sets at its prep (MXFS_EXTRA_MODARGS), read from each
# loaded module, so every lap's evidence names its arm ('absent' on a build
# without the switch)
params() {
    on "$1" "cd /sys/module/mxfs/parameters && for p in dl_suspect_lock_late_free dl_teardown_no_tcp_death dl_goodbye_rx_no_tcp_death tcp_death_grace_ms; do printf '%s=%s ' \$p \"\$(cat \$p 2>/dev/null || echo absent)\"; done; echo" 20
}
for h in "$A" "$B"; do
    say "PARAMS $h $(params "$h")"
done

bad=0 vac=0 straddled=0 exercised=0 hung=0 deaths=0
vic=$A
for lap in $(seq 1 "$LAPS"); do
    [ "$vic" = "$A" ] && peer=$B || peer=$A
    tag="lap$lap-$vic"
    d="tap$lap"
    t=$(date +%s)
    if [ "$SHAPE" = drop ]; then
        seed "$vic" "$d-$vic" || { say "FAIL: $tag: the seed on $vic did not complete within ${SEED_S}s"; bad=1; break; }
        sn=$(statall "$peer" "$d-$vic")
        vn=""
        if [ "$VSTAT" -gt 0 ]; then
            # grants the victim holds on inodes the peer made (and masters), so
            # its departure sends VSTAT releases to the peer
            seed "$peer" "$d-$peer-v" "$VSTAT" || { say "FAIL: $tag: the seed of $VSTAT files on $peer did not complete within ${SEED_S}s"; bad=1; break; }
            vn=$(statall "$vic" "$d-$peer-v")
        fi
    else
        seed "$vic" "$d-$vic" & p1=$!
        seed "$peer" "$d-$peer" "$PNFILES" & p2=$!
        wait $p1; r1=$?
        wait $p2; r2=$?
        [ "$r1" = 0 ] && [ "$r2" = 0 ] || { say "FAIL: $tag: seed rc $vic=$r1 $peer=$r2 (bound ${SEED_S}s)"; bad=1; break; }
        pn=""
        [ "$PSTAT" -lt "$NFILES" ] && pn=$PSTAT
        statall "$peer" "$d-$vic" $pn > "$EVID/$tag-stat-$peer.txt" & p1=$!
        statall "$vic" "$d-$peer" > "$EVID/$tag-stat-$vic.txt" & p2=$!
        wait $p1
        wait $p2
        sn="$(head -1 "$EVID/$tag-stat-$peer.txt")/$(head -1 "$EVID/$tag-stat-$vic.txt")"
    fi
    # every file stat'ed within STAT_S, or the peer holds fewer grants than the
    # lap assumes and the stat overran its budget: the lap fails
    setup_ok=1
    if [ "$SHAPE" = drop ]; then
        [ "${sn:-x}" = "$NFILES" ] || setup_ok=0
        [ "$VSTAT" = 0 ] || [ "${vn:-x}" = "$VSTAT" ] || setup_ok=0
        vs=""
        [ "$VSTAT" -gt 0 ] && vs=", victim stats of the $VSTAT files of $peer: ${vn:-none}"
        say "$tag setup: $NFILES files, stats ${sn:-none}$vs, in $(( $(date +%s) - t ))s setup_ok=$setup_ok"
    else
        [ "${sn:-x}" = "$PSTAT/$PNFILES" ] || setup_ok=0
        say "$tag setup: $vic $NFILES files, $peer $PNFILES, stats $peer/$vic ${sn:-none} (want $PSTAT/$PNFILES), in $(( $(date +%s) - t ))s setup_ok=$setup_ok"
    fi
    if [ "$PARK" = 1 ]; then
        got=$(on "$vic" "echo $PARK_MS > /sys/module/mxfs/parameters/dbg_teardown_ack_park_ms && echo 1 > /sys/module/mxfs/parameters/dbg_teardown_ack_park && echo ARM \$(cat /sys/module/mxfs/parameters/dbg_teardown_ack_park) \$(cat /sys/module/mxfs/parameters/dbg_teardown_ack_park_ms)" 20 | grep -a '^ARM ')
        [ "$got" = "ARM 1 $PARK_MS" ] || { say "FAIL: $tag: arming $vic read back [$got]"; bad=1; break; }
    fi
    if [ "$TDHOLD" -gt 0 ]; then
        # one-shot: the victim's teardown sleeps TD_HOLD_MS after its lease stop, with its peer transport and request
        # workers live and before the disklock block, so the peer's releases, timed into the hold, are queued and served
        # inside the teardown
        got=$(on "$vic" "echo $TDHOLD > /sys/module/mxfs/parameters/dbg_teardown_lease_hold_ms && echo HARM \$(cat /sys/module/mxfs/parameters/dbg_teardown_lease_hold_ms)" 20 | grep -a '^HARM ')
        [ "$got" = "HARM $TDHOLD" ] || { say "FAIL: $tag: arming $vic's teardown hold read back [$got]"; bad=1; break; }
    fi
    if [ "$DIRTY" = 1 ]; then
        # one-shot: the victim's teardown poisons its own session at point 1, just before the clean-departure CAS, so
        # the departure is unclean (P-DEPART-POISON-WINS): no late hand-off, and the disklock is destroyed in the
        # teardown itself, as in a failed mount's unwind
        got=$(on "$vic" "echo 1 > /sys/module/mxfs/parameters/dbg_depart_race && echo RARM \$(cat /sys/module/mxfs/parameters/dbg_depart_race)" 20 | grep -a '^RARM ')
        [ "$got" = "RARM 1" ] || { say "FAIL: $tag: arming $vic's unclean departure read back [$got]"; bad=1; break; }
    fi
    if [ "$DISC" = 1 ]; then
        got=$(on "$vic" "echo 1 > /sys/module/mxfs/parameters/dbg_teardown_disconnect_cb && echo DARM \$(cat /sys/module/mxfs/parameters/dbg_teardown_disconnect_cb)" 20 | grep -a '^DARM ')
        [ "$got" = "DARM 1" ] || { say "FAIL: $tag: arming $vic's disconnect exerciser read back [$got]"; bad=1; break; }
    fi
    if [ "$GBD" -gt 0 ]; then
        got=$(on "$peer" "echo $GBD > /sys/module/mxfs/parameters/dbg_goodbye_rx_delay_ms && echo GARM \$(cat /sys/module/mxfs/parameters/dbg_goodbye_rx_delay_ms)" 20 | grep -a '^GARM ')
        [ "$got" = "GARM $GBD" ] || { say "FAIL: $tag: arming $peer's GOODBYE delay read back [$got]"; bad=1; break; }
    fi
    if [ "$VLD" -gt 0 ]; then
        got=$(on "$vic" "echo $VLD > /sys/module/mxfs/parameters/dbg_late_release_delay_ms && echo LARM \$(cat /sys/module/mxfs/parameters/dbg_late_release_delay_ms)" 20 | grep -a '^LARM ')
        [ "$got" = "LARM $VLD" ] || { say "FAIL: $tag: arming $vic's slot-release delay read back [$got]"; bad=1; break; }
    fi
    dyndbg +p
    t_start=$(on "$vic" "date +%s" 20)
    ucmd="T0=\$(date +%s%N); timeout $UB umount $MNT; echo UMOUNT_RC=\$?; echo UMOUNT_MS=\$(( (\$(date +%s%N) - T0) / 1000000 ))"
    if [ "$SHAPE" = drop ] && [ "$GBD" -gt 0 ]; then
        # the drop alone ends in ~150 ms, before the victim's GOODBYE (lapq_sgd1
        # line 5: deferred=0 in every lap), so the peer then has nothing to send
        # the victim while it holds the GOODBYE.  Here it keeps taking grants on
        # the victim's files (stat passes over the directory, about half of them
        # mastered by the victim) for TRAFFIC_S = the hold + 3 s, so its requests
        # meet the victim's stopped transport inside the hold.  The lap's kernel
        # logs are read after this returns, so they cover the hold's end too.
        TRAFFIC_S=$((GBD / 1000 + 3))
        on "$peer" "T0=\$(date +%s%N); sync; echo 2 > /proc/sys/vm/drop_caches; echo DROP_MS=\$(( (\$(date +%s%N) - T0) / 1000000 )); end=\$((SECONDS + $TRAFFIC_S)); n=0; while [ \$SECONDS -lt \$end ]; do find $MNT/$d-$vic -type f -exec stat -c %i {} + > /dev/null 2>&1; n=\$((n + 1)); done; echo TRAFFIC_PASSES=\$n TRAFFIC_MS=\$(( (\$(date +%s%N) - T0) / 1000000 ))" $((DROP_S + TRAFFIC_S + STAT_S)) > "$EVID/$tag-drop-$peer.txt" & pd=$!
        sleep 0.5
        on "$vic" "$ucmd" $((UB + 15)) > "$EVID/$tag-umount-$vic.txt"
        wait $pd
        sleep 2
    elif [ "$SHAPE" = drop ] && [ "$TDHOLD" -gt 0 ]; then
        # the victim's unmount first; the peer's cache drop (its releases of the victim's files) PEER_DROP_AT_S later,
        # inside the victim's teardown hold (the victim's whole unmount took 0.26-1.8 s without a hold, lapq_tdo2), so
        # they arrive while the teardown is still before its disklock block
        on "$vic" "$ucmd" $((UB + 15)) > "$EVID/$tag-umount-$vic.txt" & pu=$!
        sleep "$DROPAT"
        on "$peer" "T0=\$(date +%s%N); sync; echo 2 > /proc/sys/vm/drop_caches; echo DROP_MS=\$(( (\$(date +%s%N) - T0) / 1000000 ))" "$DROP_S" > "$EVID/$tag-drop-$peer.txt"
        wait $pu
    elif [ "$SHAPE" = drop ] && [ "$TRAFFIC" -gt 0 ]; then
        # TRAFFIC_S: the peer keeps granting and releasing the victim's files through the victim's teardown -- a stat
        # pass over the victim's directory (grants, about half mastered by the victim), then a cache drop (their
        # releases), repeated for TRAFFIC_S -- so the victim's request workers still have the peer's items queued when
        # its teardown stops them, as pve2's ~47,000 queued releases were still arriving in pve1's (lapq_pgc2).
        on "$peer" "T0=\$(date +%s%N); sync; echo 2 > /proc/sys/vm/drop_caches; echo DROP_MS=\$(( (\$(date +%s%N) - T0) / 1000000 )); end=\$((SECONDS + $TRAFFIC)); n=0; while [ \$SECONDS -lt \$end ]; do find $MNT/$d-$vic -type f -exec stat -c %i {} + > /dev/null 2>&1; echo 2 > /proc/sys/vm/drop_caches; n=\$((n + 1)); done; echo TRAFFIC_PASSES=\$n TRAFFIC_MS=\$(( (\$(date +%s%N) - T0) / 1000000 ))" $((DROP_S + TRAFFIC + STAT_S)) > "$EVID/$tag-drop-$peer.txt" & pd=$!
        sleep 0.5
        on "$vic" "$ucmd" $((UB + 15)) > "$EVID/$tag-umount-$vic.txt"
        wait $pd
    elif [ "$SHAPE" = drop ]; then
        on "$peer" "T0=\$(date +%s%N); sync; echo 2 > /proc/sys/vm/drop_caches; echo DROP_MS=\$(( (\$(date +%s%N) - T0) / 1000000 ))" "$DROP_S" > "$EVID/$tag-drop-$peer.txt" & pd=$!
        sleep 0.5
        on "$vic" "$ucmd" $((UB + 15)) > "$EVID/$tag-umount-$vic.txt"
        wait $pd
    else
        on "$vic" "$ucmd" $((UB + 15)) > "$EVID/$tag-umount-$vic.txt" & p1=$!
        on "$peer" "$ucmd" $((UB + 15)) > "$EVID/$tag-umount-$peer.txt" & p2=$!
        wait $p1
        wait $p2
    fi
    dyndbg -p
    # Both nodes disarmed once the unmounts return, before anything else: the
    # arm is a module-global, a remount does not clear it, and a lap whose
    # victim never sent an acknowledgement inside its teardown (VACUOUS) left
    # it set.  The next lap, with the roles swapped, then held that node too as
    # the peer: lapq_tdc2 line 5 lap 2 (2026-11-08) parked both nodes, and the
    # peer's 2490-deep request backlog drained 20 s past its own hold and
    # overran its unmount -- a shape the lap does not claim to test.
    for h in "$A" "$B"; do
        on "$h" "echo 0 > /sys/module/mxfs/parameters/dbg_teardown_ack_park; if [ -w /sys/module/mxfs/parameters/dbg_teardown_disconnect_cb ]; then echo 0 > /sys/module/mxfs/parameters/dbg_teardown_disconnect_cb; fi; echo 0 > /sys/module/mxfs/parameters/dbg_goodbye_rx_delay_ms; if [ -w /sys/module/mxfs/parameters/dbg_late_release_delay_ms ]; then echo 0 > /sys/module/mxfs/parameters/dbg_late_release_delay_ms; fi; echo DISARM \$(cat /sys/module/mxfs/parameters/dbg_teardown_ack_park)\$(cat /sys/module/mxfs/parameters/dbg_goodbye_rx_delay_ms)\$(cat /sys/module/mxfs/parameters/dbg_late_release_delay_ms 2>/dev/null || echo 0)" 20 | grep -aq '^DISARM 000' \
            || say "$tag: disarming $h did not read back 0"
        if [ "$TDHOLD" -gt 0 ]; then
            on "$h" "echo 0 > /sys/module/mxfs/parameters/dbg_teardown_lease_hold_ms; echo HDISARM \$(cat /sys/module/mxfs/parameters/dbg_teardown_lease_hold_ms)" 20 | grep -aq '^HDISARM 0' \
                || say "$tag: disarming $h's teardown hold did not read back 0"
        fi
        if [ "$DIRTY" = 1 ]; then
            on "$h" "echo 0 > /sys/module/mxfs/parameters/dbg_depart_race; echo RDISARM \$(cat /sys/module/mxfs/parameters/dbg_depart_race)" 20 | grep -aq '^RDISARM 0' \
                || say "$tag: disarming $h's unclean departure did not read back 0"
        fi
    done
    since=$(( ${t_start:-$(date +%s)} - 2 ))
    kv="$EVID/kmsg-$tag-$vic.txt"
    kp="$EVID/kmsg-$tag-$peer.txt"
    on "$vic" "journalctl -k --since @$since --no-pager -o short-unix" 60 > "$kv"
    on "$peer" "journalctl -k --since @$since --no-pager -o short-unix" 60 > "$kp"

    v=PASS
    [ "$setup_ok" = 1 ] || v=FAIL
    urc=$(val "$EVID/$tag-umount-$vic.txt" UMOUNT_RC)
    ums=$(val "$EVID/$tag-umount-$vic.txt" UMOUNT_MS)
    [ "${urc:-x}" = 0 ] || v=FAIL
    um="$vic=rc${urc:-?}/${ums:-?}ms"
    if [ "$SHAPE" = umount ]; then
        prc=$(val "$EVID/$tag-umount-$peer.txt" UMOUNT_RC)
        pms=$(val "$EVID/$tag-umount-$peer.txt" UMOUNT_MS)
        [ "${prc:-x}" = 0 ] || v=FAIL
        um="$um $peer=rc${prc:-?}/${pms:-?}ms"
    fi
    oops=0 dead=0 legacy=0 deferred=0 inteardown=0
    for f in "$kv" "$kp"; do
        n=$(grep -acE 'blocked for more than|BUG:|Oops|KASAN|general protection|list_add corruption|list_del corruption|refcount_t:' "$f")
        oops=$((oops + n))
        n=$(grep -acE 'mxfs: TCP peer [0-9]+ disconnected$' "$f")
        legacy=$((legacy + n))
        n=$(grep -acE 'P-TCPDEATH|P236-FENCEKIND|P-GOODBYE-DEAD-IGNORED' "$f")
        dead=$((dead + n))
        n=$(grep -ac 'disconnected -- deferring death' "$f")
        deferred=$((deferred + n))
        # a disconnect the callback met inside that node's own teardown and
        # declared nothing for (dl_teardown_no_tcp_death=1): counted, not failed
        n=$(grep -ac 'P-TCP-DISCONNECT-IN-TEARDOWN' "$f")
        inteardown=$((inteardown + n))
    done
    [ "$oops" = 0 ] || { v=FAIL; hung=$((hung + oops)); }
    # DIRTY=1: the victim departs unclean on purpose, so the peer declaring it dead and fencing it is the expected
    # recovery, counted and printed, not a failure (an oops, a failed remount or a bad readback still fails the lap)
    [ $((legacy + dead)) = 0 ] || { [ "$DIRTY" = 1 ] || v=FAIL; deaths=$((deaths + legacy + dead)); }
    sendtd=$(grep -ac 'P-PEER-SEND-TEARDOWN' "$kv")
    served=$(grep -a 'P-GOODBYE-SENT' "$kv" | tail -1 | grep -aoE 'teardown_releases_served=[0-9]+')
    pk="park=off"
    if [ "$PARK" = 1 ]; then
        nb=$(grep -ac 'P-DBG-ACK-PARK begin' "$kv")
        ne=$(grep -ac 'P-DBG-ACK-PARK end' "$kv")
        pv=$(grep -a 'P-DBG-ACK-PARK end' "$kv" | tail -1 | grep -aoE 'held_ms=[0-9]+ send_ms=[0-9]+ running_before=[01] running_after=[01] ret=-?[0-9]+')
        # after the end line: a send through the stopped transport that took the
        # hard-error path, and what the disconnect callback did with it (H-TDF1)
        ord=$(awk '/P-DBG-ACK-PARK end/ && !e {e=NR}
                   /P-RRQ-STATS/ {if (e) ra++; else rb++}
                   /peer: shutdown complete/ {if (e) fa++; else fb++}
                   /P-PEER-SEND-TEARDOWN/ {if (e) sa++}
                   /mxfs: TCP peer [0-9]+ disconnected$/ {if (e) la++}
                   /disconnected -- deferring death/ {if (e) da++}
                   /P-TCP-DISCONNECT-IN-TEARDOWN/ {if (e) ta++}
                   /P-GOODBYE-RX/ {if (e) ga++; else gb++}
                   /mxfs: TCP peer [0-9]+ disconnected$|disconnected -- deferring death|P-TCP-DISCONNECT-IN-TEARDOWN/ {if (e && !dl) dl=NR}
                   /P-GOODBYE-RX|P-GOODBYE-DEAD-IGNORED/ {if (e && !gl) gl=NR}
                   END {printf "rrq_stats_before=%d after=%d free_before=%d after=%d after_end=[send_teardown=%d legacy=%d deferred=%d in_teardown=%d goodbye_rx=%d] goodbye_rx_before_end=%d decision_before_goodbye=%d", rb, ra, fb, fa, sa, la, da, ta, ga, gb, (dl && (!gl || dl < gl)) ? 1 : 0}' "$kv")
        # the peer must not have parked: only the victim was armed this lap, so
        # a peer park line means an arm left over from an earlier lap held it,
        # and the lap is not the shape it claims (see the per-lap disarm)
        npb=$(grep -ac 'P-DBG-ACK-PARK begin' "$kp")
        if [ "$nb" = 1 ] && [ "$ne" = 1 ] && [ "$npb" = 0 ] && grep -q 'running_before=1 running_after=0' <<<"$pv"; then
            straddled=$((straddled + 1))
        else
            [ "$v" = PASS ] && v=VACUOUS
            [ "$npb" = 0 ] || v=INVALID
            vac=$((vac + 1))
        fi
        pk="park=[begin=$nb end=$ne peer_park=$npb ${pv:-no end line} $ord]"
    fi
    dk=""
    if [ "$DISC" = 1 ]; then
        # the exerciser's call, and after it which branch the callback took
        # and any death or fence line on the victim
        nd=$(grep -ac 'P-DBG-TEARDOWN-DISCONNECT-CB' "$kv")
        dsl=$(grep -a 'P-DBG-TEARDOWN-DISCONNECT-CB' "$kv" | head -1 | grep -aoE 'suspect_lock=[01]')
        dord=$(awk '/P-DBG-TEARDOWN-DISCONNECT-CB/ && !e {e=NR}
                    /mxfs: TCP peer [0-9]+ disconnected$/ {if (e) la++}
                    /disconnected -- deferring death/ {if (e) da++}
                    /P-TCP-DISCONNECT-IN-TEARDOWN/ {if (e) ta++}
                    /P-TCPDEATH|P236-FENCEKIND|P-GOODBYE-DEAD-IGNORED/ {if (e) xa++}
                    END {printf "legacy=%d deferred=%d in_teardown=%d death_or_fence=%d", la, da, ta, xa}' "$kv")
        if [ "$nd" = 1 ]; then
            exercised=$((exercised + 1))
        else
            [ "$v" = PASS ] && v=VACUOUS
            vac=$((vac + 1))
        fi
        dk="disc=[calls=$nd ${dsl:-suspect_lock=?} after=[$dord]]"
    fi
    rk=""
    if [ "$DIRTY" = 1 ]; then
        # the one-shot fired at point 1 and the clean departure was refused: otherwise the lap departed clean and
        # handed its disklock off, which does not run the teardown's destroy (VACUOUS)
        ni=$(grep -ac 'P-DEPART-RACE-INJECT point=1' "$kv")
        npw=$(grep -ac 'P-DEPART-POISON-WINS' "$kv")
        if [ "$ni" = 1 ] && [ "$npw" -ge 1 ]; then
            exercised=$((exercised + 1))
        else
            [ "$v" = PASS ] && v=VACUOUS
            vac=$((vac + 1))
        fi
        rk="dirty=[inject=$ni poison_wins=$npw]"
    fi
    if [ "$TDHOLD" -gt 0 ]; then
        # the hold ran once, and the peer's releases reached the victim inside the teardown (served in it)
        nh=$(grep -ac 'P-DBG-TEARDOWN-LEASE-HOLD' "$kv")
        rk="${rk:+$rk }hold=[lines=$nh]"
        [ "$nh" = 1 ] || { [ "$v" = PASS ] && v=VACUOUS; vac=$((vac + 1)); }
    fi
    # the teardown's order and what ran after the disklock's destroy (dl_teardown_workers_first's instrument)
    tord=$(grep -a 'P-TEARDOWN-ORDER' "$kv" | tail -1 | grep -aoE 'workers_first=[01] disklock_gone=[01] rrq_after_gone=[0-9]+ disklock_late_use=-?[0-9]+')
    tk="tord=[${tord:-no P-TEARDOWN-ORDER line}]"
    gk=""
    if [ "$GBD" -gt 0 ] || [ "$VLD" -gt 0 ]; then
        # on the peer, from its GOODBYE hold on (from the window's start when
        # the peer holds nothing): what its disconnect callback and grace
        # checker did with the victim, and what became of the GOODBYE
        ng=$(grep -ac 'P-DBG-GOODBYE-RX-DELAY' "$kp")
        nl=$(grep -ac 'P-DBG-LATE-RELEASE-DELAY' "$kv")
        ncd=$(grep -ac 'P163-CLEAN-DEPART' "$kp")
        nst=$(grep -ac 'P-PEER-SEND-TEARDOWN' "$kp")
        anchor='P-DBG-GOODBYE-RX-DELAY'
        [ "$GBD" -gt 0 ] || anchor='.'
        gord=$(awk -v A="$anchor" '$0 ~ A && !e {e=NR}
                    /disconnected -- deferring death/ {if (e) da++; else db++}
                    /did not reconnect within .* declaring dead/ {if (e) xa++}
                    /P-TCP-SUSPECT-DEPARTED/ {if (e) sd++}
                    /suspect grace expired but peer socket is ACTIVE/ {if (e) ca++}
                    /closed after clean departure/ {if (e) cc++}
                    /P236-FENCEKIND|P-TCPDEATH/ {if (e) fa++}
                    /P-GOODBYE-DEAD-IGNORED/ {if (e) gi++}
                    /P-GOODBYE-RX node/ {if (e) gr++}
                    /P-TCP-DISCONNECT-GOODBYE-PENDING/ {if (e) dp++; else dpb++}
                    /P-TCP-SUSPECT-GOODBYE-PENDING/ {if (e) sp++}
                    END {printf "deferred_before=%d disc_goodbye_pending_before=%d after=[deferred=%d disc_goodbye_pending=%d grace_goodbye_pending=%d declared_dead=%d fence_or_death=%d suspect_departed=%d active_cancel=%d closed_clean=%d goodbye_rx=%d goodbye_dead_ignored=%d]", db, dpb, da, dp, sp, xa, fa, sd, ca, cc, gr, gi}' "$kp")
        ok=1
        [ "$GBD" -gt 0 ] && [ "$ng" != 1 ] && ok=0
        [ "$VLD" -gt 0 ] && [ "$nl" != 1 ] && ok=0
        if [ "$ok" = 1 ]; then
            exercised=$((exercised + 1))
        else
            [ "$v" = PASS ] && v=VACUOUS
            vac=$((vac + 1))
        fi
        gk="gbdelay=[peer=$peer holds=$ng victim_slot_holds=$nl peer_send_teardown=$nst peer_clean_depart=$ncd $gord]"
    fi
    pr=""
    if [ "$SHAPE" = drop ]; then
        dms=$(val "$EVID/$tag-drop-$peer.txt" DROP_MS)
        pr=$(on "$peer" "echo y > $MNT/$d-$vic/probe && stat -c %s $MNT/$d-$vic/probe > /dev/null && echo PROBE_OK" 20 | grep -ao PROBE_OK)
        [ "$pr" = PROBE_OK ] || v=FAIL
        pr="peer_drop_ms=${dms:-?} peer_probe=${pr:-FAILED}"
        { [ "$GBD" -gt 0 ] || [ "$TRAFFIC" -gt 0 ]; } && pr="$pr peer_traffic=[passes=$(val "$EVID/$tag-drop-$peer.txt" TRAFFIC_PASSES) ms=$(val "$EVID/$tag-drop-$peer.txt" TRAFFIC_MS)]"
    fi
    gbrx=$(grep -ac 'P-GOODBYE-RX' "$kv")
    say "$tag $v umount[$um] $pk${dk:+ $dk}${rk:+ $rk} $tk${gk:+ $gk} send_teardown=$sendtd ${served:-teardown_releases_served=?} goodbye_rx=$gbrx oops_lines=$oops deaths=[legacy=$legacy declared_or_fenced=$dead deferred=$deferred in_teardown=$inteardown] $pr"
    case $v in FAIL|INVALID) bad=1 ;; esac
    ups=$vic
    [ "$SHAPE" = umount ] && ups="$vic $peer"
    for h in $ups; do
        t1=$(date +%s)
        on "$h" "timeout $MOUNT_S mount -t mxfs $DEV $MNT; echo MOUNT_RC=\$?" $((MOUNT_S + 10)) | grep -q 'MOUNT_RC=0' \
            || { say "FAIL: $tag: $h did not mount again within ${MOUNT_S}s"; bad=1; break 2; }
        say "$tag $h mounted again after $(( $(date +%s) - t1 ))s"
    done
    # the victim reads back its own files, and with SHAPE=umount the peer's too
    rbs=""
    rbv=ok
    rdirs="$d-$vic:$NFILES"
    [ "$SHAPE" = umount ] && rdirs="$d-$vic:$NFILES $d-$peer:$PNFILES"
    for rdn in $rdirs; do
        rd=${rdn%:*}
        rn=${rdn##*:}
        rb=$(readback "$vic" "$rd" "$rn")
        rbs="$rbs $rd=${rb:-unread}/want=$rn/0"
        [ "${rb:-x}" = "$rn/0" ] || { bad=1; rbv=FAIL; }
    done
    say "$tag readback on $vic:$rbs (every name and 0 bad sampled files each) $rbv"
    [ "$vic" = "$A" ] && vic=$B || vic=$A
done
res=PASS
[ "$bad" = 1 ] && res=FAIL
[ "$res" = PASS ] && [ "$PARK" = 1 ] && [ "$straddled" = 0 ] && res=VACUOUS
[ "$res" = PASS ] && [ "$DISC" = 1 ] && [ "$exercised" = 0 ] && res=VACUOUS
[ "$res" = PASS ] && [ "$DIRTY" = 1 ] && [ "$exercised" = 0 ] && res=VACUOUS
[ "$res" = PASS ] && { [ "$GBD" -gt 0 ] || [ "$VLD" -gt 0 ]; } && [ "$exercised" = 0 ] && res=VACUOUS
say "RESULT: $res shape=$SHAPE park=$PARK disc=$DISC dirty=$DIRTY peer_gbdelay_ms=$GBD vic_late_delay_ms=$VLD laps=$LAPS straddled=$straddled exercised=$exercised vacuous_laps=$vac oops_lines=$hung death_or_fence_lines=$deaths evidence=$EVID"
[ "$res" = PASS ]
