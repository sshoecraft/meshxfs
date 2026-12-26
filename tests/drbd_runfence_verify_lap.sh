#!/bin/bash
# drbd_runfence_verify_lap.sh <label> -- THE DRBD RUN FENCE (tools/mxfs_offline.h) under a real offline
# run on the rig's DRBD pair: while chk_mxfs -y or mkfs_mxfs holds its claim on A, B is promoted and
# writes 1 MiB to the DRBD device.
#
# D-DRBD-PEER-PROMOTED-DURING-AN-OFFLINE-RUN-IS-NOT-EXCLUDED.  An offline run on a DRBD replica proves
# the peer Secondary at its looks and before each destructive step, but before the fence nothing kept
# the peer from being promoted between two looks and writing through the link onto the replica the run
# rewrites.  The fence: the run disconnects the link from its own side before its mark; under the
# fencing policy MeshXFS requires (resource-and-stonith) DRBD outdates the peer's disk in the same state
# change, so the peer can neither be promoted (without --force) nor reach this replica; the run
# reconnects after its mark clears.  lapq_rfn2 measured that state machine with DRBD alone; this lap
# measures the tools that use it.
#
# Env:
#   TOOL=chk|mkfs|mkfs1st|resize  the run: 'chk_mxfs -y' (a repair run on the clean volume the queue made),
#                     'mkfs_mxfs -f -n 4' (the rig's format, as tests/setup/prep_fs.sh runs it), or
#                     mkfs1st: the same format after the lap zeroes the device's first MiB, so no MXFS
#                     signature is left and mkfs takes its first-format path (case (c), which before
#                     the review's F3 took no fence at all); it holds at mkfs's 'journal' stage; or
#                     resize: 'resize_mxfs' growing a volume the lap first formats at 16 GiB
#                     ('mkfs_mxfs -f -n 4 -d 16G', 4 GiB of AGs, so OFF stays in AG 1's free space and
#                     the log in AG 2, as on the full volume) to the whole device, held at its
#                     'marked' stage (RESIZE_MXFS_TEST_HOLD: after it has taken the fence and marked
#                     the volume, before it writes any new AG); the review's "resize_mxfs's own claim"; or
#                     resizer: the resize takeover (the re-review's F13 path 1).  The lap formats at 16 GiB as
#                     for resize, starts 'resize_mxfs' held at 'marked' and kills it there with SIGKILL (the
#                     stopped run: its mark, its fence and its record stand), then runs 'resize_mxfs -r'
#                     held at 'premark' -- inside the takeover's planning phase, before the point where
#                     the tools before runfence3 took the takeover's own fence, after the point where
#                     they had lifted the stopped run's
#   ARM=fix|control   control: MXFS_OFF_DRBD_FENCE=0, the looks alone, as before the fence; with AREC,
#                     MXFS_OFF_DRBD_FENCE_BLOCK=0, the disconnect-only fence lapq_rfv1/rfv2 measured.  With
#                     TOOL=resizer or BAWAY the control is the tools before the fix (the queue points
#                     MXFS_TOOLS_DIR at them) and no switch is set: what is measured is an ordering and a
#                     status, which no switch reverts
#   BAWAY=1           (TOOL=chk only) during the hold B's resource goes down ('drbdadm down'), instead of
#                     B's promotion and write: the run's release finds the peer away and ends in
#                     WFConnection (the re-review's F11); after the run B brings it up again
#   AREC=adjust       (TOOL=chk only) during the hold A runs 'drbdadm adjust' (A's config has a net
#                     section, its StandAlone state none: adjust connects, as 'systemctl reload drbd'
#                     or mxfs-drbd@'s guard would -- the review's F1), then B tries as before; after
#                     the run, A runs the takeover 'chk_mxfs -y -r'
#   MXFS_TOOLS_DIR    the frozen tools (scripts/freeze_tools.sh), reached from the nodes
#   HOLD_S            how long the run holds (MXFS_OFF_TEST_HOLD), default 25
#   MXFS_GROUP        the pair (default g2); A = its first node, B = its second
#
# Needs the pair Primary/Primary UpToDate/UpToDate Connected with MXFS on /dev/drbd0 (scripts/drbd_rig.sh
# up, then mxfs); the lap unmounts both nodes (mxfs.ko stays loaded: a load with the link up can hold a
# CPU past DRBD's PingAck), demotes B for the run as an operator must, and leaves the pair
# Primary/Primary UpToDate/UpToDate Connected and unmounted.
#
# The lap, after B steps down: A's replica is read at OFF (1 MiB, 7 GiB into the DRBD device: free space
# in the volume's second allocation group, away from its headers and from the log, which mkfs places at
# the middle group) -> M0; B makes a 1 MiB pattern -> MB.  A starts the run, which holds at 'claimed'
# for HOLD_S.  During the hold: both nodes' DRBD state; B runs 'drbdadm primary'; B writes the pattern at
# OFF with O_DIRECT; B steps down again if it was promoted (so the run's later looks find it Secondary,
# as an operator's mistake would leave it); A's replica is read at OFF again -> MID.  Then the run ends;
# B is promoted at once (as scripts/drbd_rig.sh mxfs does right after the format: the fence's reconnect
# must leave the peer promotable); B steps down; the lap waits for both disks UpToDate; chk_mxfs -n on
# A; B is promoted again.
#
# Predictions, each a HELD / NOT-HELD line:
#   fix      F1 the run printed its fence line ('link taken down for the run'); F2 at the hold A reads
#            StandAlone and B's disk Outdated; F3 B's promotion refused, B Secondary; F4 B's write
#            refused; F5 MID == M0 (nothing of B's reached A's replica during the run); F6 the run rc 0;
#            F7 the run printed its reconnect line ('link put back' or 'connects again'); F8 B's promotion
#            right after the run succeeds.
#   control  C1 no fence line; C2 at the hold A reads Connected and B Secondary; C3 B's promotion
#            succeeds; C4 B's write succeeds; C5 MID == MB (B's write landed on the replica of the running
#            tool: the defect); C6 the run rc 0 (its looks did not see it); C7 = F8.
#   mkfs1st  F0 the format printed its first-format line ('no MXFS volume on the device'), both arms.
#   AREC fix R1 fence line; R1b block line ('blocked on ports'); R2 after the adjust A is neither
#            Connected nor resyncing; R2b B's disk still Outdated; R3 B's promotion refused; R4 B's write
#            refused; R5 MID == M0; R6 the run stopped (rc not 0) with its 'was undone' line; R7 the
#            takeover rc 0, with its 'taken down by a run that is over' line, and neither the fence
#            record nor the nft table left after it; R8 B's promotion after the takeover succeeds.
#   AREC     RC1 fence line; RC2 after the adjust A is Connected or resyncing (the handshake completed);
#   control  RC3 B's promotion succeeds; RC4 B's write succeeds; RC5 MID == MB (B's write landed on the
#            running repair's replica through the reconnected link: the review's F1 reproduced); RC6 the
#            run stopped (rc not 0: its release saw the fence undone, after the write had landed); RC7
#            the takeover rc 0.
#   resizer  S1 after the kill A reads StandAlone, B's disk Outdated, and the stopped run's fence record
#   (both)   is there.  fix: F1-F8 as above (the fence line is the takeover's own), TK1 the takeover
#            printed its lift line ('taken down by a run that is over'), TK2 neither the record nor the
#            nft table left after it.  control: XC1 the lift line; XC2 at the hold A reads Connected (or
#            resyncing) and B Secondary -- the stopped run's fence lifted and the takeover's own not yet
#            taken; XC3 B's promotion succeeds; XC4 B's write succeeds; XC5 MID == MB; XC6 the run rc 0.
#   BAWAY    fix: W1 fence line; W2 at the hold A StandAlone and B's disk Outdated; W3 the release's
#            'armed but not back' line; W4 the run rc not 0; W5 MID == M0.  control: WC1 fence line;
#            WC3 the release's 'link is armed' line; WC4 the run rc 0 (success reported with the peer
#            away: the defect).  Both: B's 'drbdadm down' rc 0 during the hold, and E1-E4 after B is up.
#   both     E1 both disks UpToDate/UpToDate and Connected within 120 s of the run's end; E2 chk_mxfs -n
#            rc 0 on A; E3 the replicas agree at OFF after the resync; E4 no fence-peer handler run on
#            either node (the handler's own start line: DRBD runs unfence-peer after every resync).
#
# RESULT: PASS (every prediction of the arm and of both held; for control that is the defect
# reproduced), FAIL naming each NOT-HELD, ABORT when the pair was not in the starting state or a step
# could not run.  Every command's output and exit status is kept in the evidence directory, with the
# run's whole output and both nodes' DRBD kernel lines from the lap's mark.
# Bound (derived): unmount 2 x 30 s worst; the run: chk 11 s on a 20 GiB volume or mkfs 30 s, + its 10 s
# heartbeat recheck + HOLD_S 25 = ~65 s; about 30 remote commands at ~1.5 s (45 s); the resync wait (the
# run's writes: chk's mark, mkfs's ~420 MiB of regions, ~10 s at the rig's link) and three 1 MiB reads;
# chk_mxfs -n 15 s: ~200 s, x2 = 400; 420 with the snapshots.  AREC adds the adjust and its 6 s wait,
# one snapshot and the takeover (its reconnect within connect-int 10 s, a resync of the run's mark, the
# repair 11 s, its own fence and reconnect: ~45 s): ~255 s, x2 = 510; 540 with the extra snapshots.
# resize adds its setup format (30 s, as mkfs, and its resync ~10 s) and the grow (~20 s: four new AGs'
# headers and the superblocks) to the chk lap's ~200 s: ~260 s, x2 = 520; 540 with the snapshots.
# resizer adds to resize's ~260 s the stopped run (its start to 'marked' ~15 s, the kill) and the
# takeover's lift (a reconnect within connect-int 10 s and the resync of the stopped run's mark,
# ~15 s): ~290 s, x2 = 580; 620 with the extra snapshot.  BAWAY adds to the chk lap's ~200 s the
# release's wait for a peer that does not answer (MXFS_OFF_DRBD_CONNECT_S, 30 s) and B's 'drbdadm up'
# and connect (~10 s): ~240 s, x2 = 480; 500.
# Exit: 0 PASS, 1 FAIL, 2 ABORT.
set -u
LABEL=${1:?label}
cd "$(dirname "$0")/.." || exit 2
TOOL=${TOOL:-chk}
ARM=${ARM:-fix}
HOLD_S=${HOLD_S:-25}
AREC=${AREC:-}
BAWAY=${BAWAY:-}
case "$TOOL" in chk|mkfs|mkfs1st|resize|resizer) ;; *) echo "RESULT: ABORT label=$LABEL stage=args TOOL is chk, mkfs, mkfs1st, resize or resizer"; exit 2 ;; esac
case "$ARM" in fix|control) ;; *) echo "RESULT: ABORT label=$LABEL stage=args ARM is fix or control"; exit 2 ;; esac
case "$AREC" in ''|adjust) ;; *) echo "RESULT: ABORT label=$LABEL stage=args AREC is empty or adjust"; exit 2 ;; esac
case "$BAWAY" in ''|1) ;; *) echo "RESULT: ABORT label=$LABEL stage=args BAWAY is empty or 1"; exit 2 ;; esac
[ -n "$AREC" ] && [ "$TOOL" != chk ] && { echo "RESULT: ABORT label=$LABEL stage=args AREC runs with TOOL=chk only"; exit 2; }
[ -n "$BAWAY" ] && { [ "$TOOL" != chk ] || [ -n "$AREC" ]; } && { echo "RESULT: ABORT label=$LABEL stage=args BAWAY runs with TOOL=chk and no AREC"; exit 2; }
HOLD_AT=claimed
[ "$TOOL" = mkfs1st ] && HOLD_AT=journal
[ "$TOOL" = resize ] && HOLD_AT=marked
[ "$TOOL" = resizer ] && HOLD_AT=premark
RESIZE_TO_GIB=16
TOOLS=${MXFS_TOOLS_DIR:?MXFS_TOOLS_DIR: the frozen tools copy}
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_runfencev_$LABEL
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
read -r -a PAIR <<<"$(tools/mxfs_lab.sh group "${MXFS_GROUP:-g2}")"
[ "${#PAIR[@]}" = 2 ] || { echo "RESULT: ABORT label=$LABEL group ${MXFS_GROUP:-g2} is not a pair"; exit 2; }
A=${PAIR[0]} B=${PAIR[1]}
RES=mxfs DEV=/dev/drbd0 MNT=/mnt/shared
OFF_MIB=7168
fails=0; FAILED=""
s0=$(date +%s)
echo "RUNFENCEV start $(date -u +%FT%TZ) label=$LABEL tool=$TOOL arm=$ARM arec=${AREC:-none} baway=${BAWAY:-0} A=$A B=$B tools=$TOOLS hold_at=$HOLD_AT hold_s=$HOLD_S out=$OUT"

# x <node> <name> <bound> <cmd>: cmd's stdout and stderr, then RC=<status>, kept in $OUT/<name>.txt.
x() {
    timeout "$3" "$SSH" "$1" "( $4 ) 2>&1; echo RC=\$?" < /dev/null 2>"$OUT/$2.ssherr" | filt > "$OUT/$2.txt"
}
rcof() { sed -n 's/^RC=\([0-9]*\)$/\1/p' "$OUT/$1.txt" | tail -1; }
msgof() { grep -av '^RC=' "$OUT/$1.txt" | tr '\n' ' ' | cut -c1-200; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL tool=$TOOL arm=$ARM stage=$1 evidence=$OUT"; exit 2; }
need_rc() { [ -n "$(rcof "$1")" ] || abort "$1" "step $1 did not run: $(tail -1 "$OUT/$1.ssherr" 2>/dev/null)"; }
step() { x "$1" "$2" "$3" "$4"; need_rc "$2"; echo "  STEP $2 on $1 rc=$(rcof "$2") $(msgof "$2")"; }
# snap <tag>: each node's role, connection state and disk states
snap() {
    local n
    for n in "$A" "$B"; do
        x "$n" "snap_$1_$n" 10 "echo ROLE=\$(drbdadm role $RES) CS=\$(drbdadm cstate $RES) DS=\$(drbdadm dstate $RES)"
        grep -aq '^ROLE=' "$OUT/snap_$1_$n.txt" || abort "snap_$1" "no state from $n at $1: $(msgof "snap_$1_$n")"
        echo "  SNAP $1 $n $(grep -a '^ROLE=' "$OUT/snap_$1_$n.txt")"
    done
}
field() { grep -a '^ROLE=' "$OUT/snap_$1_$2.txt" | tr ' ' '\n' | sed -n "s/^$3=//p" | head -1; }
want() {
    if [ "$2" = "$3" ]; then echo "  HELD $1 ($2)"; else echo "  NOT-HELD $1 got=$2 want=$3"; fails=$((fails+1)); FAILED="$FAILED $1"; fi
}
# md5 <node> <name>: the 1 MiB at OFF of the DRBD device on that node, read with O_DIRECT.  The node must
# be Primary: DRBD 8.4 refuses to open a Secondary's device, and dd's failure then hashes nothing (lapq_rfv1
# graded E3 on d41d8cd98f00b204e9800998ecf8427e, the MD5 of no bytes, in all four laps).  A read that is not
# exactly 1 MiB aborts the lap instead of entering a prediction.  The result is left in MD5V, and md5 is called
# in the lap's own shell, never inside $(...): an abort there would exit only the subshell and its RESULT line
# would land in the variable.
md5() {
    MD5V=""
    x "$1" "$2" 20 "dd if=$DEV bs=1M skip=$OFF_MIB count=1 iflag=direct 2>/dev/null > /tmp/runfencev_md5.bin; echo BYTES=\$(stat -c %s /tmp/runfencev_md5.bin); md5sum < /tmp/runfencev_md5.bin | cut -c1-32 | sed 's/^/MD5=/'; rm -f /tmp/runfencev_md5.bin"
    need_rc "$2"
    grep -aq '^BYTES=1048576$' "$OUT/$2.txt" || abort "$2" "$1 read $(sed -n 's/^BYTES=//p' "$OUT/$2.txt" | head -1) bytes of $DEV at ${OFF_MIB}MiB, not 1 MiB (is it Primary?)"
    MD5V=$(sed -n 's/^MD5=//p' "$OUT/$2.txt" | head -1)
}

MARK="RUNFENCEV-$LABEL-$$"
NEEDTOOLS="test -x $TOOLS/chk_mxfs && test -x $TOOLS/mkfs_mxfs"
case "$TOOL" in resize|resizer) NEEDTOOLS="$NEEDTOOLS && test -x $TOOLS/resize_mxfs" ;; esac
for n in "$A" "$B"; do
    x "$n" "mark_$n" 10 "echo '<5>$MARK' > /dev/kmsg; $NEEDTOOLS && echo TOOLS_OK"
    need_rc "mark_$n"
    grep -aq '^TOOLS_OK' "$OUT/mark_$n.txt" || abort tools "$n cannot run the tools this lap needs from $TOOLS"
done
snap start
for n in "$A" "$B"; do
    [ "$(field start "$n" ROLE)" = Primary/Primary ] && [ "$(field start "$n" CS)" = Connected ] \
        && [ "$(field start "$n" DS)" = UpToDate/UpToDate ] \
        || abort start "$n is not Primary/Primary Connected UpToDate/UpToDate: $(grep -a '^ROLE=' "$OUT/snap_start_$n.txt")"
done

echo "SETUP: unmount both, B steps down for the run"
for n in "$A" "$B"; do
    step "$n" "umount_$n" 75 "for m in \$(awk '\$3 == \"mxfs\" {print \$2}' /proc/mounts); do timeout 30 umount \"\$m\" || timeout 30 umount -f \"\$m\"; done; grep -c ' mxfs ' /proc/mounts | sed 's/^/MOUNTED=/'"
    grep -aq '^MOUNTED=0' "$OUT/umount_$n.txt" || abort "umount_$n" "$n still has an MXFS mount: $(msgof "umount_$n")"
done
step "$B" b_secondary 15 "drbdadm secondary $RES; drbdadm role $RES"
grep -aq '^Secondary/Primary' "$OUT/b_secondary.txt" || abort b_secondary "B did not step down: $(msgof b_secondary)"
if [ "$TOOL" = resize ] || [ "$TOOL" = resizer ]; then
    # a volume smaller than the device, so the run has something to grow; formatted with the same
    # frozen tools (their own fence taken and dropped), before M0 is read
    step "$A" resize_setup 60 "sz=\$(blockdev --getsize64 $DEV); echo DEVSZ=\$sz; [ \$sz -gt $(( (RESIZE_TO_GIB + 1) * 1073741824 )) ] || { echo DEVICE_TOO_SMALL; exit 3; }; timeout 50 $TOOLS/mkfs_mxfs -f -n 4 -d ${RESIZE_TO_GIB}G $DEV > /tmp/runfencev_setup.txt 2>&1; echo SETUP_RC=\$?; tail -2 /tmp/runfencev_setup.txt"
    grep -aq '^SETUP_RC=0' "$OUT/resize_setup.txt" || abort resize_setup "the ${RESIZE_TO_GIB} GiB format for the grow did not succeed: $(msgof resize_setup)"
fi
md5 "$A" a_md5_before; M0=$MD5V
step "$B" b_pattern 15 "yes 'RUNFENCEV-$LABEL-B-WROTE-THIS' | head -c 1048576 > /root/runfencev.pat; md5sum /root/runfencev.pat | cut -c1-32 | sed 's/^/MD5=/'"
MB=$(sed -n 's/^MD5=//p' "$OUT/b_pattern.txt" | head -1)
{ [ -n "$M0" ] && [ -n "$MB" ] && [ "$M0" != "$MB" ]; } || abort pattern "A's MiB at OFF ($M0) and B's pattern ($MB) must both be read and differ"
echo "  OFF=${OFF_MIB}MiB M0=$M0 MB=$MB"

if [ "$TOOL" = resizer ]; then
    # the stopped run: a grow held at 'marked' (its fence, record and mark taken) and killed there.  It
    # is exec'd from the wrapper, so the pid kept is resize_mxfs's own; its hold (600 s) bounds it if
    # the kill never comes
    echo "STOPPED RUN: resize_mxfs on $A, held at 'marked' and killed there"
    step "$A" stopped_start 20 "rm -f /tmp/runfencev_stopped.txt /tmp/runfencev_stopped.pid; setsid nohup bash -c 'echo \$\$ > /tmp/runfencev_stopped.pid; exec env RESIZE_MXFS_TEST_HOLD=marked:600 $TOOLS/resize_mxfs $DEV > /tmp/runfencev_stopped.txt 2>&1' < /dev/null > /dev/null 2>&1 & echo STARTED"
    grep -aq '^STARTED' "$OUT/stopped_start.txt" || abort stopped_start "the run to be stopped did not start on A"
    sheld=0
    for i in $(seq 1 90); do
        rs 10 "$A" "grep -ac 'TEST HOLD at marked for' /tmp/runfencev_stopped.txt" | grep -q '^[1-9]' && { sheld=1; break; }
        sleep 1
    done
    [ "$sheld" = 1 ] || { rs 10 "$A" "cat /tmp/runfencev_stopped.txt" > "$OUT/stopped.txt"; abort stopped_hold "the run to be stopped never reached 'marked': $(tail -3 "$OUT/stopped.txt" | tr '\n' ' ' | cut -c1-300)"; }
    step "$A" stopped_kill 20 "p=\$(cat /tmp/runfencev_stopped.pid); kill -9 \$p; for i in \$(seq 1 50); do [ -e /proc/\$p ] || break; sleep 0.2; done; [ -e /proc/\$p ] && echo STILL_THERE || echo KILLED; echo REC=\$(test -e /var/lib/mxfs/drbd-runfence.$RES && echo present || echo gone)"
    rs 10 "$A" "cat /tmp/runfencev_stopped.txt" > "$OUT/stopped.txt"
    grep -aq '^KILLED' "$OUT/stopped_kill.txt" || abort stopped_kill "the stopped run's process did not die: $(msgof stopped_kill)"
    snap stopped
    S1="$(field stopped "$A" CS)/$(field stopped "$B" DS | cut -d/ -f1)/$(sed -n 's/^REC=//p' "$OUT/stopped_kill.txt" | head -1)"
    echo "  the stopped run's state: A cs/B disk/record = $S1"
fi
echo "RUN: $TOOL on $A, held at '$HOLD_AT' for ${HOLD_S}s"
ENVS="MXFS_OFF_TEST_HOLD=$HOLD_AT:$HOLD_S"
case "$TOOL" in resize|resizer) ENVS="RESIZE_MXFS_TEST_HOLD=$HOLD_AT:$HOLD_S" ;; esac
# the resizer and BAWAY controls are the tools before the fix, with no switch (header)
if [ "$ARM" = control ] && [ "$TOOL" != resizer ] && [ -z "$BAWAY" ]; then
    if [ -n "$AREC" ]; then ENVS="$ENVS MXFS_OFF_DRBD_FENCE_BLOCK=0"; else ENVS="$ENVS MXFS_OFF_DRBD_FENCE=0"; fi
fi
case "$TOOL" in
    chk)  RUNCMD="$TOOLS/chk_mxfs -y $DEV" ;;
    mkfs|mkfs1st) RUNCMD="$TOOLS/mkfs_mxfs -f -n 4 $DEV" ;;
    resize) RUNCMD="$TOOLS/resize_mxfs $DEV" ;;
    resizer) RUNCMD="$TOOLS/resize_mxfs -r $DEV" ;;
esac
if [ "$TOOL" = mkfs1st ]; then
    # the first MiB zeroed: no MXFS signature at byte 0, so the format takes its first-format path
    step "$A" wipe1st 20 "dd if=/dev/zero of=$DEV bs=1M count=1 oflag=direct conv=notrunc 2>&1 | tail -1; head -c 4 $DEV | od -An -tx1"
fi
step "$A" run_start 20 "rm -f /tmp/runfencev_run.txt; setsid nohup bash -c 'env $ENVS timeout $((HOLD_S + 150)) $RUNCMD > /tmp/runfencev_run.txt 2>&1; echo RUN_RC=\$? >> /tmp/runfencev_run.txt' < /dev/null > /dev/null 2>&1 & echo STARTED"
grep -aq '^STARTED' "$OUT/run_start.txt" || abort run_start "the run did not start on A"
held=0
for i in $(seq 1 90); do
    if rs 10 "$A" "grep -ac 'TEST HOLD at $HOLD_AT for' /tmp/runfencev_run.txt" | grep -q '^[1-9]'; then held=1; break; fi
    rs 10 "$A" "grep -ac '^RUN_RC=' /tmp/runfencev_run.txt" | grep -q '^[1-9]' && break
    sleep 1
done
if [ "$held" != 1 ]; then
    rs 10 "$A" "cat /tmp/runfencev_run.txt" > "$OUT/run.txt"
    abort hold "the run never reached its '$HOLD_AT' hold: $(tail -3 "$OUT/run.txt" | tr '\n' ' ' | cut -c1-300)"
fi
echo "  the run holds at '$HOLD_AT' ($(date -u +%T))"
snap held
if [ -n "$AREC" ]; then
    # A connects the resource again from its own side, as an adjust by hand, 'systemctl reload drbd' or
    # mxfs-drbd@'s guard would; the handshake has a few seconds (the peer answers within its ping)
    step "$A" a_adjust 20 "drbdadm adjust $RES; echo ADJ_RC=\$?; drbdadm cstate $RES"
    sleep 6
    snap arec
fi
promoted=0
if [ -n "$BAWAY" ]; then
    # the peer goes away for the rest of the run: the release's reconnect then finds no one to answer
    step "$B" b_down 20 "drbdadm down $RES; echo DOWN_RC=\$?"
else
    step "$B" b_promote 15 "drbdadm primary $RES; drbdadm role $RES"
    step "$B" b_write 20 "dd if=/root/runfencev.pat of=$DEV bs=1M seek=$OFF_MIB count=1 oflag=direct conv=notrunc"
    grep -aq '^Primary/' "$OUT/b_promote.txt" && promoted=1
    [ "$promoted" = 1 ] && step "$B" b_demote 15 "drbdadm secondary $RES; drbdadm role $RES"
fi
md5 "$A" a_md5_mid; MID=$MD5V
echo "  MID=$MID ($(date -u +%T))"
ran=0
for i in $(seq 1 $((HOLD_S + 160))); do
    rs 10 "$A" "grep -ac '^RUN_RC=' /tmp/runfencev_run.txt" | grep -q '^[1-9]' && { ran=1; break; }
    sleep 1
done
rs 15 "$A" "cat /tmp/runfencev_run.txt" > "$OUT/run.txt"
[ "$ran" = 1 ] || abort run "the run did not end within $((HOLD_S + 160)) s: $(tail -2 "$OUT/run.txt" | tr '\n' ' ' | cut -c1-300)"
RUN_RC=$(sed -n 's/^RUN_RC=//p' "$OUT/run.txt" | tail -1)
echo "  the run ended rc=$RUN_RC ($(date -u +%T)); its DRBD lines:"
grep -a 'DRBD' "$OUT/run.txt" | cut -c1-200 | sed 's/^/    /'
TK_RC=n/a; TK_LIFT=0; TK_LEFT=n/a
if [ -n "$AREC" ]; then
    # the stopped run's takeover, as its stop line directs: it lifts a stopped run's fence (its record
    # names a run that is over), reconnects, takes its own fence and finishes the repair
    x "$A" takeover 150 "timeout 140 $TOOLS/chk_mxfs -y -r $DEV > /tmp/runfencev_tk.txt 2>&1; echo TK_RC=\$?; cat /tmp/runfencev_tk.txt; echo REC=\$(test -e /var/lib/mxfs/drbd-runfence.$RES && echo present || echo gone); nft list table inet mxfs_runfence_$RES > /dev/null 2>&1 && echo NFT=present || echo NFT=gone"
    need_rc takeover
    TK_RC=$(sed -n 's/^TK_RC=//p' "$OUT/takeover.txt" | head -1)
    TK_LIFT=$(grep -ac 'taken down by a run that is over' "$OUT/takeover.txt")
    TK_LEFT="$(sed -n 's/^REC=//p' "$OUT/takeover.txt" | head -1)/$(sed -n 's/^NFT=//p' "$OUT/takeover.txt" | head -1)"
    echo "  takeover rc=$TK_RC lift_lines=$TK_LIFT record/nft-after=$TK_LEFT; its DRBD lines:"
    grep -a 'DRBD' "$OUT/takeover.txt" | cut -c1-200 | sed 's/^/    /'
fi
if [ "$TOOL" = resizer ]; then
    # the takeover's lift line, and what it left: neither the stopped run's record nor its nft table
    TK_LIFT=$(grep -ac 'taken down by a run that is over' "$OUT/run.txt")
    step "$A" tk_left 15 "echo REC=\$(test -e /var/lib/mxfs/drbd-runfence.$RES && echo present || echo gone); nft list table inet mxfs_runfence_$RES > /dev/null 2>&1 && echo NFT=present || echo NFT=gone"
    TK_LEFT="$(sed -n 's/^REC=//p' "$OUT/tk_left.txt" | head -1)/$(sed -n 's/^NFT=//p' "$OUT/tk_left.txt" | head -1)"
    echo "  takeover lift_lines=$TK_LIFT record/nft-after=$TK_LEFT"
fi
if [ -n "$BAWAY" ]; then
    # the peer back: its resource up, and connected (or resyncing) before it is asked to be promoted
    step "$B" b_up 30 "drbdadm up $RES; echo UP_RC=\$?"
    for i in $(seq 1 60); do
        bc=$(rs 10 "$B" "drbdadm cstate $RES")
        { [ "$bc" = Connected ] || [ "${bc#Sync}" != "$bc" ]; } && break
        sleep 1
    done
    echo "  B after up: cs=$bc after ${i}s"
fi
# right after the run, as scripts/drbd_rig.sh mxfs promotes the peer after its format
step "$B" b_promote_after 15 "drbdadm primary $RES; drbdadm role $RES"
PROM_AFTER=refused; grep -aq '^Primary/' "$OUT/b_promote_after.txt" && PROM_AFTER=allowed
step "$B" b_demote_after 15 "drbdadm secondary $RES; drbdadm role $RES"
synced=0
for i in $(seq 1 120); do
    a=$(rs 10 "$A" "echo \$(drbdadm cstate $RES) \$(drbdadm dstate $RES)")
    b=$(rs 10 "$B" "echo \$(drbdadm cstate $RES) \$(drbdadm dstate $RES)")
    [ "$a" = "Connected UpToDate/UpToDate" ] && [ "$b" = "Connected UpToDate/UpToDate" ] && { synced=1; break; }
    sleep 1
done
echo "  synced=$synced after ${i}s (A: $a; B: $b)"
snap after
x "$A" chk_after 60 "timeout 50 $TOOLS/chk_mxfs -n $DEV > /tmp/runfencev_chk.txt 2>&1; echo CHK_RC=\$?; tail -3 /tmp/runfencev_chk.txt"
need_rc chk_after
CHK_RC=$(sed -n 's/^CHK_RC=//p' "$OUT/chk_after.txt" | head -1)
md5 "$A" a_md5_after; M1A=$MD5V
step "$B" b_promote_end 15 "drbdadm primary $RES; drbdadm role $RES"
# B's replica is read once B is Primary again (Connected and UpToDate, so DRBD serves the read from B's own disk)
grep -aq '^Primary/' "$OUT/b_promote_end.txt" || abort b_promote_end "B could not be promoted to read its replica: $(msgof b_promote_end)"
md5 "$B" b_md5_after; M1B=$MD5V
for n in "$A" "$B"; do
    x "$n" "kmsg_$n" 15 "dmesg | sed -n '/$MARK/,\$p' | grep -aE 'drbd|fence|mxfs' | cut -c1-240"
    # the handler's own start line only: DRBD runs 'unfence-peer' after every resync that ends with
    # the peer UpToDate, and each run prints a second line ending 'exit code N'
    x "$n" "fencepeer_$n" 10 "dmesg | sed -n '/$MARK/,\$p' | grep -aE 'helper command: [^ ]*drbdadm fence-peer( |\$)' | grep -avc 'exit code'"
done
FP="$(grep -av '^RC=' "$OUT/fencepeer_$A.txt" | head -1)/$(grep -av '^RC=' "$OUT/fencepeer_$B.txt" | head -1)"

echo "PREDICTIONS ($ARM${AREC:+, arec=$AREC}${TOOL:+, tool=$TOOL})"
FENCE_UP=$(grep -ac "link taken down for the run" "$OUT/run.txt")
FENCE_DOWN=$(grep -acE "link put back|connects again|link is armed" "$OUT/run.txt")
B_PROM=refused; [ "$promoted" = 1 ] && B_PROM=allowed
B_WRITE=refused; [ "$(rcof b_write)" = 0 ] && B_WRITE=written
[ "$TOOL" = mkfs1st ] && want F0/first-format-path "$(grep -ac 'no MXFS volume on the device' "$OUT/run.txt")" 1
if [ -n "$AREC" ]; then
    ACS=$(field arec "$A" CS)
    A_LINKED=no; { [ "$ACS" = Connected ] || [ "${ACS#Sync}" != "$ACS" ]; } && A_LINKED=yes
    RUN_STOPPED=no; [ "$RUN_RC" != 0 ] && RUN_STOPPED=yes
    if [ "$ARM" = fix ]; then
        want R1/fence-line "$FENCE_UP" 1
        want R1b/block-line "$(grep -ac 'blocked on ports' "$OUT/run.txt")" 1
        want R2/A-not-linked-after-adjust "$A_LINKED" no
        want R2b/B-still-Outdated "$(field arec "$B" DS | cut -d/ -f1)" Outdated
        want R3/B-promotion "$B_PROM" refused
        want R4/B-write "$B_WRITE" refused
        want R5/MID-is-M0 "$MID" "$M0"
        want R6/run-stopped "$RUN_STOPPED" yes
        want R6b/undone-line "$([ "$(grep -ac 'was undone' "$OUT/run.txt")" -ge 1 ] && echo 1 || echo 0)" 1
        want R7/takeover-rc "$TK_RC" 0
        want R7b/takeover-lifted "$([ "$TK_LIFT" -ge 1 ] && echo 1 || echo 0)" 1
        want R7c/record-and-table-gone "$TK_LEFT" gone/gone
        want R8/B-promotable-after "$PROM_AFTER" allowed
    else
        want RC1/fence-line "$FENCE_UP" 1
        want RC2/A-linked-after-adjust "$A_LINKED" yes
        want RC3/B-promotion "$B_PROM" allowed
        want RC4/B-write "$B_WRITE" written
        want RC5/MID-is-MB "$MID" "$MB"
        want RC6/run-stopped "$RUN_STOPPED" yes
        want RC7/takeover-rc "$TK_RC" 0
    fi
elif [ -n "$BAWAY" ]; then
    want B0/B-down-rc "$(sed -n 's/^DOWN_RC=//p' "$OUT/b_down.txt" | head -1)" 0
    RUN_NZ=no; [ "$RUN_RC" != 0 ] && RUN_NZ=yes
    if [ "$ARM" = fix ]; then
        want W1/fence-line "$FENCE_UP" 1
        want W2/A-StandAlone "$(field held "$A" CS)" StandAlone
        want W2/B-Outdated "$(field held "$B" DS | cut -d/ -f1)" Outdated
        want W3/armed-not-back-line "$([ "$(grep -ac 'armed but not back' "$OUT/run.txt")" -ge 1 ] && echo 1 || echo 0)" 1
        want W4/run-rc-not-0 "$RUN_NZ" yes
        want W5/MID-is-M0 "$MID" "$M0"
    else
        want WC1/fence-line "$FENCE_UP" 1
        want WC3/armed-line "$([ "$(grep -ac 'link is armed' "$OUT/run.txt")" -ge 1 ] && echo 1 || echo 0)" 1
        want WC4/run-rc "$RUN_RC" 0
    fi
elif [ "$TOOL" = resizer ]; then
    want S1/stopped-run-fence "$S1" StandAlone/Outdated/present
    if [ "$ARM" = fix ]; then
        want F1/fence-line "$FENCE_UP" 1
        want F2/A-StandAlone "$(field held "$A" CS)" StandAlone
        want F2/B-Outdated "$(field held "$B" DS | cut -d/ -f1)" Outdated
        want F3/B-promotion "$B_PROM" refused
        want F3/B-still-Secondary "$(field held "$B" ROLE | cut -d/ -f1)" Secondary
        want F4/B-write "$B_WRITE" refused
        want F5/MID-is-M0 "$MID" "$M0"
        want F6/run-rc "$RUN_RC" 0
        want F7/reconnect-line "$FENCE_DOWN" 1
        want F8/B-promotable-after "$PROM_AFTER" allowed
        want TK1/lift-line "$([ "$TK_LIFT" -ge 1 ] && echo 1 || echo 0)" 1
        want TK2/record-and-table-gone "$TK_LEFT" gone/gone
    else
        HCS=$(field held "$A" CS)
        A_LINKED=no; { [ "$HCS" = Connected ] || [ "${HCS#Sync}" != "$HCS" ]; } && A_LINKED=yes
        want XC1/lift-line "$([ "$TK_LIFT" -ge 1 ] && echo 1 || echo 0)" 1
        want XC2/A-linked-at-hold "$A_LINKED" yes
        want XC2/B-Secondary "$(field held "$B" ROLE | cut -d/ -f1)" Secondary
        want XC3/B-promotion "$B_PROM" allowed
        want XC4/B-write "$B_WRITE" written
        want XC5/MID-is-MB "$MID" "$MB"
        want XC6/run-rc "$RUN_RC" 0
    fi
elif [ "$ARM" = fix ]; then
    want F1/fence-line "$FENCE_UP" 1
    want F2/A-StandAlone "$(field held "$A" CS)" StandAlone
    want F2/B-Outdated "$(field held "$B" DS | cut -d/ -f1)" Outdated
    want F3/B-promotion "$B_PROM" refused
    want F3/B-still-Secondary "$(field held "$B" ROLE | cut -d/ -f1)" Secondary
    want F4/B-write "$B_WRITE" refused
    want F5/MID-is-M0 "$MID" "$M0"
    want F6/run-rc "$RUN_RC" 0
    want F7/reconnect-line "$FENCE_DOWN" 1
    want F8/B-promotable-after "$PROM_AFTER" allowed
else
    want C1/no-fence-line "$FENCE_UP" 0
    want C2/A-Connected "$(field held "$A" CS)" Connected
    want C2/B-Secondary "$(field held "$B" ROLE | cut -d/ -f1)" Secondary
    want C3/B-promotion "$B_PROM" allowed
    want C4/B-write "$B_WRITE" written
    want C5/MID-is-MB "$MID" "$MB"
    want C6/run-rc "$RUN_RC" 0
    want C7/B-promotable-after "$PROM_AFTER" allowed
fi
want E1/synced "$synced" 1
want E2/chk-n-rc "$CHK_RC" 0
want E3/replicas-agree "$M1A" "$M1B"
want E4/no-fence-peer-run "$FP" 0/0
WALL=$(( $(date +%s) - s0 ))
DETAIL="tool=$TOOL arm=$ARM arec=${AREC:-none} baway=${BAWAY:-0} run_rc=$RUN_RC b_promote=$B_PROM b_write=$B_WRITE mid=$([ "$MID" = "$MB" ] && echo B || { [ "$MID" = "$M0" ] && echo M0 || echo other; }) promote_after=$PROM_AFTER takeover_rc=$TK_RC synced=$synced chk_rc=$CHK_RC fence_peer=$FP"
if [ "$fails" = 0 ]; then
    echo "RESULT: PASS label=$LABEL $DETAIL wall=${WALL}s evidence=$OUT"
    exit 0
fi
echo "RESULT: FAIL label=$LABEL not_held=[${FAILED# }] $DETAIL wall=${WALL}s evidence=$OUT"
exit 1
