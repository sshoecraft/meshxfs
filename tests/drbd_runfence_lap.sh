#!/bin/bash
# drbd_runfence_lap.sh <label> -- how DRBD 8.4 can keep the peer from writing beside an offline
# run: two fence shapes, measured on the rig pair with DRBD alone (mxfs.ko is never loaded).
#
# D-DRBD-PEER-PROMOTED-DURING-AN-OFFLINE-RUN-IS-NOT-EXCLUDED.  An offline run on a DRBD replica
# (chk_mxfs repairs, resize_mxfs, mxfs_admin) proves the peer Secondary (or the link down) at its
# looks and before each destructive step (tools/mxfs_offline.h mxfs_off_drbd_prove), but nothing
# keeps the peer from being promoted between two looks and writing through the link onto the
# replica the run is rewriting.  Two shapes can hold it for the whole run:
#   S6   (design_released_inflight_runexcl.txt S6): the run sets the resource's net option
#        allow-two-primaries=no while connected, so the peer's promotion is refused, and restores
#        it at the end.  The review (F23) said it needs measuring: the peer can undo it from its
#        own side, and a reconnect disconnects instead of staying closed.
#   S6b  the run disconnects the link gracefully from its own (Primary) side, which under the
#        fencing policy MeshXFS requires (resource-and-stonith) outdates the peer's disk in the
#        same state change; the peer then can neither write to this replica (no link, and this
#        side, StandAlone, accepts none) nor be promoted without --force; the run reconnects at
#        its end and its writes resync to the peer.
#
# What the kernel source (drivers/block/drbd, 8.4) predicts, each checked below:
#   S6-a  net-options on A while Connected sends P_PROTOCOL_UPDATE and B adopts the new value
#         unchecked (receive_protocol skips the compatibility checks for an update): B's live
#         allow-two-primaries reads no after A's change.
#   S6-b  B's promotion is then refused (is_valid_state: SS_TWO_PRIMARIES, cluster-wide change
#         validated on A as well): drbdadm primary on B fails and B stays Secondary.
#   S6-c  the peer undoes it: net-options --allow-two-primaries=yes on B is adopted by A unchecked,
#         and B's promotion then succeeds (the residual X5 the design names).
#   S6-d  a reconnect from B's configuration (yes) against A's live no is refused at the handshake
#         ('incompatible allow-two-primaries settings'), and the link ends StandAlone on A.
#   S6b-a A's graceful disconnect succeeds and outdates B: A StandAlone, B's disk Outdated, B
#         waiting for the link (WFConnection: the peer of a disconnect goes to C_TEAR_DOWN, then
#         Unconnected), no fence-peer handler run on either node.
#   S6b-b B's promotion is refused while Outdated (SS_NO_UP_TO_DATE_DISK).
#   S6b-c drbdadm adjust on B changes nothing A sees: A stays StandAlone.
#   S6b-d a write on A while fenced resyncs to B when A reconnects: B's replica (its backing
#         disk, read directly) then holds A's bytes, and both disks read UpToDate.
# The lap never runs 'drbdadm primary --force' on B: under resource-and-stonith that promotion
# calls the fence-peer handler, which powers A off (the rig's node fence).
#
# Needs `MXFS_GROUP` (default g2) brought up first by DRBD_RIG_NO_MXFS=1 DRBD_RIG_SKIP_SYNC=1
# DRBD_RIG_NO_BASELINE=1 scripts/drbd_rig.sh up (Primary/Primary UpToDate/UpToDate Connected);
# it leaves the pair Primary/Primary Connected for `scripts/drbd_rig.sh down`.  The S6b write
# lands in a region nothing else reads (1 MiB at 1 GiB of the DRBD device); with the initial sync
# skipped only that region is compared, and it was written through DRBD.
#
# RESULT: PASS when every prediction above held, FAIL naming each one that did not (a FAIL is a
# fact about DRBD 8.4 on this rig, never an MXFS verdict), ABORT when the pair was not in the
# starting state or a command could not be run at all.  Every command's output and exit status
# is kept in the evidence directory, with both nodes' DRBD kernel lines from the lap's mark.
# Bound (derived): about 30 remote commands at ~1.5 s (45 s), 15 two-node snapshots at ~2 s (30 s)
# and the lap's sleeps (28 s, the 12 s after B's reconnect covering DRBD's connect-int of 10 s):
# ~103 s, x2 = 210.
# Exit: 0 PASS, 1 FAIL, 2 ABORT.
set -u
LABEL=${1:?label}
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_runfence_$LABEL
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
read -r -a PAIR <<<"$(tools/mxfs_lab.sh group "${MXFS_GROUP:-g2}")"
[ "${#PAIR[@]}" = 2 ] || { echo "RESULT: ABORT label=$LABEL group ${MXFS_GROUP:-g2} is not a pair"; exit 2; }
A=${PAIR[0]} B=${PAIR[1]}
RES=mxfs
fails=0; FAILED=""
s0=$(date +%s)
echo "RUNFENCE start $(date -u +%FT%TZ) label=$LABEL A=$A B=$B res=$RES out=$OUT"

# x <node> <name> <bound> <cmd>: cmd's stdout and stderr, then RC=<status>, kept in $OUT/<name>.txt.
# An ssh that fails or times out leaves no RC line: rcof prints '' and the caller ABORTs.
x() {
    timeout "$3" "$SSH" "$1" "( $4 ) 2>&1; echo RC=\$?" < /dev/null 2>"$OUT/$2.ssherr" | filt > "$OUT/$2.txt"
}
rcof() { sed -n 's/^RC=\([0-9]*\)$/\1/p' "$OUT/$1.txt" | tail -1; }
msgof() { grep -av '^RC=' "$OUT/$1.txt" | tr '\n' ' ' | cut -c1-200; }
need_rc() { # <name>: the step ran (an RC line exists), else ABORT
    [ -n "$(rcof "$1")" ] || { echo "ABORT: step $1 did not run: $(cat "$OUT/$1.ssherr" 2>/dev/null | tail -1)"; \
        echo "RESULT: ABORT label=$LABEL stage=$1 evidence=$OUT"; exit 2; }
}
# step <node> <name> <cmd>: one DRBD command (DRBD's own state-change timeout is 6 s; x2 + ssh)
step() { x "$1" "$2" 15 "$3"; need_rc "$2"; echo "  STEP $2 on $1 rc=$(rcof "$2") $(msgof "$2")"; }
# snap <tag>: each node's role, connection state, disk states, whether its live net configuration
# carries allow-two-primaries yes (TWO=1) or not (TWO=0), and whether it has one at all (NET=0 on a
# StandAlone resource, whose net configuration is gone); the whole drbdsetup show is kept too.
snap() {
    local n
    for n in "$A" "$B"; do
        # drbdsetup show separates an option from its value by a tab (lapq_rfn1 lap 2:
        # 'allow-two-primaries<TAB>yes;'), so the patterns take any blank
        x "$n" "snap_$1_$n" 10 "echo ROLE=\$(drbdadm role $RES) CS=\$(drbdadm cstate $RES) DS=\$(drbdadm dstate $RES) \
            TWO=\$(drbdsetup show $RES | grep -c 'allow-two-primaries[[:blank:]]*yes') NET=\$(drbdsetup show $RES | grep -c '^[[:blank:]]*net[[:blank:]]*{'); \
            drbdsetup show $RES | sed 's/^/SHOW /'"
        grep -aq '^ROLE=' "$OUT/snap_$1_$n.txt" || { echo "ABORT: no state from $n at $1: $(msgof "snap_$1_$n")"; \
            echo "RESULT: ABORT label=$LABEL stage=snap_$1 evidence=$OUT"; exit 2; }
        echo "  SNAP $1 $n $(grep -a '^ROLE=' "$OUT/snap_$1_$n.txt")"
    done
}
# field <tag> <node> <FIELD>: one value from a snapshot
field() { grep -a '^ROLE=' "$OUT/snap_$1_$2.txt" | tr ' ' '\n' | sed -n "s/^$3=//p" | head -1; }
# want <prediction> <got> <want>: a prediction checked; a mismatch is named in the RESULT
want() {
    if [ "$2" = "$3" ]; then echo "  HELD $1 ($2)"; else echo "  NOT-HELD $1 got=$2 want=$3"; fails=$((fails+1)); FAILED="$FAILED $1"; fi
}

MARK="RUNFENCE-$LABEL-$$"
for n in "$A" "$B"; do
    x "$n" "mark_$n" 10 "echo '<5>$MARK' > /dev/kmsg; head -1 /proc/drbd; drbdadm --version 2>/dev/null | grep -E '^DRBDADM_VERSION=|^DRBD_KERNEL_VERSION='"
    need_rc "mark_$n"
    echo "  VERSION $n $(msgof "mark_$n")"
done
snap start
for n in "$A" "$B"; do
    [ "$(field start "$n" ROLE)" = Primary/Primary ] && [ "$(field start "$n" CS)" = Connected ] \
        && [ "$(field start "$n" DS)" = UpToDate/UpToDate ] && [ "$(field start "$n" TWO)" = 1 ] \
        || { echo "RESULT: ABORT label=$LABEL stage=start ($n is not Primary/Primary Connected UpToDate/UpToDate with allow-two-primaries yes: $(grep -a '^ROLE=' "$OUT/snap_start_$n.txt")) evidence=$OUT"; exit 2; }
done

echo "ARM S6: allow-two-primaries=no for the run"
step "$B" s6_b_secondary "drbdadm secondary $RES"
[ "$(rcof s6_b_secondary)" = 0 ] || { echo "RESULT: ABORT label=$LABEL stage=s6_b_secondary evidence=$OUT"; exit 2; }
snap s6_0
step "$A" s6_set "drbdadm net-options --allow-two-primaries=no $RES"
[ "$(rcof s6_set)" = 0 ] || { echo "RESULT: ABORT label=$LABEL stage=s6_set (net-options refused: $(msgof s6_set)) evidence=$OUT"; exit 2; }
sleep 2; snap s6_1
want S6-a/A-live-no "$(field s6_1 "$A" TWO)" 0
want S6-a/B-adopted-no "$(field s6_1 "$B" TWO)" 0
step "$B" s6_promote "drbdadm primary $RES"
snap s6_2
want S6-b/promote-refused "$( [ "$(rcof s6_promote)" != 0 ] && echo refused || echo allowed)" refused
want S6-b/B-still-Secondary "$(field s6_2 "$B" ROLE)" Secondary/Primary
[ "$(field s6_2 "$B" ROLE)" = Secondary/Primary ] || step "$B" s6_promote_back "drbdadm secondary $RES"
step "$B" s6_undo "drbdadm net-options --allow-two-primaries=yes $RES"
sleep 2; snap s6_3
want S6-c/B-live-yes "$(field s6_3 "$B" TWO)" 1
want S6-c/A-adopted-yes "$(field s6_3 "$A" TWO)" 1
step "$B" s6_promote_undone "drbdadm primary $RES"
snap s6_4
want S6-c/promote-after-undo "$( [ "$(rcof s6_promote_undone)" = 0 ] && echo allowed || echo refused)" allowed
step "$B" s6_b_secondary2 "drbdadm secondary $RES"
step "$A" s6_set2 "drbdadm net-options --allow-two-primaries=no $RES"
sleep 2; snap s6_5
step "$B" s6_b_disconnect "drbdadm disconnect $RES"
sleep 2; snap s6_6
step "$B" s6_b_connect "drbdadm connect $RES"
sleep 12; snap s6_7
want S6-d/A-StandAlone-after-reconnect "$(field s6_7 "$A" CS)" StandAlone
x "$A" s6_incompat 10 "dmesg | sed -n '/$MARK/,\$p' | grep -ac 'incompatible allow-two-primaries'"
x "$B" s6_incompat_b 10 "dmesg | sed -n '/$MARK/,\$p' | grep -ac 'incompatible allow-two-primaries'"
echo "  incompatible-allow-two-primaries lines: $A=$(grep -av '^RC=' "$OUT/s6_incompat.txt" | head -1) $B=$(grep -av '^RC=' "$OUT/s6_incompat_b.txt" | head -1)"
echo "RESTORE: both resources back to the configuration file, connected"
step "$A" s6_restore_a "drbdadm adjust $RES"
step "$B" s6_restore_b "drbdadm adjust $RES"
x "$A" s6_wait 40 "for i in \$(seq 1 30); do [ \"\$(drbdadm cstate $RES)\" = Connected ] && [ \"\$(drbdadm dstate $RES)\" = UpToDate/UpToDate ] && { echo BACK \$i; exit 0; }; sleep 1; done; echo NOT_BACK \$(drbdadm cstate $RES) \$(drbdadm dstate $RES); exit 1"
need_rc s6_wait
snap s6_8
[ "$(field s6_8 "$A" CS)" = Connected ] && [ "$(field s6_8 "$B" DS)" = UpToDate/UpToDate ] && [ "$(field s6_8 "$A" TWO)" = 1 ] \
    && [ "$(field s6_8 "$B" ROLE)" = Secondary/Primary ] \
    || { echo "RESULT: ABORT label=$LABEL stage=s6_restore (the pair did not come back Connected UpToDate with B Secondary: $(msgof s6_wait)) evidence=$OUT"; exit 2; }

echo "ARM S6b: graceful disconnect from the run's side, outdating the peer"
step "$A" s6b_disconnect "drbdadm disconnect $RES"
sleep 3; snap s6b_1
want S6b-a/disconnect-ok "$(rcof s6b_disconnect)" 0
want S6b-a/A-StandAlone "$(field s6b_1 "$A" CS)" StandAlone
want S6b-a/B-Outdated "$(field s6b_1 "$B" DS | cut -d/ -f1)" Outdated
want S6b-a/B-WFConnection "$(field s6b_1 "$B" CS)" WFConnection
step "$B" s6b_promote "drbdadm primary $RES"
snap s6b_2
want S6b-b/promote-refused "$( [ "$(rcof s6b_promote)" != 0 ] && echo refused || echo allowed)" refused
want S6b-b/B-still-Secondary "$(field s6b_2 "$B" ROLE | cut -d/ -f1)" Secondary
step "$B" s6b_adjust "drbdadm adjust $RES"
sleep 5; snap s6b_3
want S6b-c/A-still-StandAlone "$(field s6b_3 "$A" CS)" StandAlone
step "$A" s6b_write "dev=\$(drbdadm sh-dev $RES); head -c 1048576 /dev/urandom > /root/runfence_$LABEL.pat && md5sum < /root/runfence_$LABEL.pat | cut -c1-32 | sed 's/^/PAT=/' && dd if=/root/runfence_$LABEL.pat of=\$dev bs=1M seek=1024 count=1 oflag=direct conv=notrunc 2>&1 | tail -1"
PAT=$(sed -n 's/^PAT=//p' "$OUT/s6b_write.txt")
[ "$(rcof s6b_write)" = 0 ] && [ ${#PAT} = 32 ] || { echo "RESULT: ABORT label=$LABEL stage=s6b_write ($(msgof s6b_write)) evidence=$OUT"; exit 2; }
step "$A" s6b_reconnect "drbdadm connect $RES"
x "$A" s6b_wait 40 "for i in \$(seq 1 30); do [ \"\$(drbdadm cstate $RES)\" = Connected ] && [ \"\$(drbdadm dstate $RES)\" = UpToDate/UpToDate ] && { echo BACK \$i; exit 0; }; sleep 1; done; echo NOT_BACK \$(drbdadm cstate $RES) \$(drbdadm dstate $RES); exit 1"
need_rc s6b_wait
snap s6b_4
want S6b-d/back-UpToDate "$(field s6b_4 "$B" DS)" UpToDate/UpToDate
step "$B" s6b_bread "dd if=\$(drbdadm sh-ll-dev $RES) bs=1M skip=1024 count=1 iflag=direct 2>/dev/null | md5sum | cut -c1-32 | sed 's/^/GOT=/'"
want S6b-d/B-replica-holds-A-bytes "$(sed -n 's/^GOT=//p' "$OUT/s6b_bread.txt")" "$PAT"
x "$A" s6b_cleanup 10 "rm -f /root/runfence_$LABEL.pat"

echo "END: B Primary again, for scripts/drbd_rig.sh down"
step "$B" end_b_primary "drbdadm primary $RES"
snap end
for n in "$A" "$B"; do
    x "$n" "kmsg_$n" 15 "dmesg | sed -n '/$MARK/,\$p' | grep -aE 'drbd|fence' | cut -c1-240"
    # the handler's own start line only: DRBD runs 'unfence-peer' after every resync that
    # ends with the peer UpToDate, and '.*fence-peer' counted those (lapq_rfn2: 4 on A, all
    # unfence-peer); each run also prints a second line ending 'exit code N'
    x "$n" "fencepeer_$n" 10 "dmesg | sed -n '/$MARK/,\$p' | grep -aE 'helper command: [^ ]*drbdadm fence-peer( |\$)' | grep -avc 'exit code'"
done
FP="$(grep -av '^RC=' "$OUT/fencepeer_$A.txt" | head -1)/$(grep -av '^RC=' "$OUT/fencepeer_$B.txt" | head -1)"
want no-fence-peer-run "$FP" 0/0
WALL=$(( $(date +%s) - s0 ))
if [ "$fails" = 0 ]; then
    echo "RESULT: PASS label=$LABEL every prediction held (S6 a-d, S6b a-d) fence_peer=$FP wall=${WALL}s evidence=$OUT"
    exit 0
fi
echo "RESULT: FAIL label=$LABEL not_held=[${FAILED# }] fence_peer=$FP wall=${WALL}s evidence=$OUT"
exit 1
