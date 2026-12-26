#!/bin/bash
# peer_send_retry_lap.sh — one lock-network send failed before it reaches the
# socket, on a live 2-node TCP connection under a lock load, read for how many
# copies the send's retry put on the wire and whether the send then tore the
# connection down (D-PEER-SEND-RETRY-THAT-SUCCEEDS-RESENDS-AND-TEARS-THE-CONNECTION-DOWN).
#
# dlm/peer.c mxfs_peer_send retries a failed send up to three times (200, 500,
# 1000 ms).  With peer_send_retry_ok=0 (the control) a retry counts as delivered
# only when it returns the message length, but mxfs_pal_tcp_send returns 0 on
# success: every retry sends the message again and the third falls into the
# hard-error branch with ret 0.  With peer_send_retry_ok=1 a retry returning 0
# is delivered.  The injector (dbg_peer_send_fail_n, dbg_peer_send_fail_type)
# fails the first attempt of one send before any of it reaches the socket, as
# seven 5 s send timeouts in a row would; the counters peer_send_retry_copies_n
# (retries that put the whole message on the wire) and peer_send_retry_teardown_n
# (sends torn down after a retry had delivered) are exact whatever the kernel
# ring keeps, and the injected send logs one P-PSR-INJECT line.
#
# Per lap:
#   1. run.sh --pool prep_cluster on the pool's pair (fresh filesystem, module
#      loaded with the queue line's MXFS_EXTRA_MODARGS, which sets
#      peer_send_retry_ok);
#   2. the switch, the injector's knobs and the counters read on both nodes
#      (params.txt); a node whose peer_send_retry_ok is not <arm> aborts the lap;
#   3. both nodes run tests/peer_send_retry_load.sh in one shared directory for
#      LOAD_S;
#   4. INJECT_AT_S into the load, node A (the pair's first node) arms
#      dbg_peer_send_fail_type=TYPE and dbg_peer_send_fail_n=1 and waits up to
#      FIRE_S for dbg_peer_send_fail_n to read 0;
#   5. both nodes' kernel lines above debug level since the lap mark are kept
#      right after the fire (dmesg_<node>.fire.txt) and after the load
#      (dmesg_<node>.end.txt);
#   6. after the load: the counters on both nodes, then a create and fsync on
#      each node and the mount's type;
#   7. one RESULT line.
#
# MODE=partial runs the second injector instead
# (D-TCP-SEND-RETURNS-MID-MESSAGE-SO-THE-RETRY-MISFRAMES-THE-LOCK-STREAM): one
# send puts BYTES of its message in the socket and then takes a full socket's
# send timeout seven times (dbg_peer_send_partial_n/_bytes, the kernel PAL's
# mxfs_pal_tcp_inject_partial), and the arm is tcp_send_whole_msg.  Its
# witnesses: tcp_send_midmsg_returns_n and tcp_send_kept_going_n on A (sends
# that returned from the middle of a message, and sends the switch kept going),
# peer_recv_bad_frame_n on B (frames B's receiver refused for a bad magic or
# length).  AS-PREDICTED for arm 0: midmsg=1 and bad_frames_B >= 1; for arm 1:
# kept=1, midmsg=0, bad_frames_B=0, both loads clean and both final probes ok.
#
# MODE=partialhard is the same cut followed by ONE hard error instead of the
# timeouts (dbg_peer_send_partial_hard=1: the kernel PAL's kernel_sendmsg
# -EINTR, what a signal pending on the sending task gives), the path the
# timeouts never reach.  AS-PREDICTED for arm 0: midmsg=1, bad_frames_B >= 1
# (the retry resent the message behind the fragment); for arm 1: the send
# returned -EPROTO (psm_outcome=broken-stream) and the connection was torn down
# instead of resent, so midmsg=0 and bad_frames_B=0, and then nothing worse
# followed: both loads clean with slowest_ms under 30000, both final probes ok,
# and no TCP death, fence or self-fence line on either node (deaths=0; the
# teardown of a live peer must end in its reconnect, not its death).
#
# Usage: tests/peer_send_retry_lap.sh <label> <arm> [laps]
#        <arm> is the switch value the queue line loads (0 or 1):
#        peer_send_retry_ok (MODE=retry), tcp_send_whole_msg (MODE=partial).
# The pair is the pool's: a lap queue's '#@pool 2' holds two VMs and names them
# in MXFS_POOL_NODES (A first), and run.sh --pool forms the cluster on them.
# There is no default pair: a named group may be held by another run.
# Env:   CONFIG (2/net/mesh/direct), LOAD_S (40), INJECT_AT_S (10),
#        FIRE_S (20), TYPE (0 = the next lock message of any type),
#        MODE (retry), BYTES (8: MODE=partial's fragment -- the header's magic,
#        version and type, so the header the peer then reads takes its length
#        from the resent message's magic and is refused 'bad length' before
#        anything is dispatched; 16 or more would dispatch one misread message).
# Exit 0 iff every lap is AS-PREDICTED for its arm with no bad kernel line;
# 1 otherwise; 2 ABORT.
#
# Bound per lap (derived): prep 35 s (run.sh 2/net/mesh/direct prep_cluster,
# 27-34 s measured 2026-10-29) + 90 s when it power-cycles a wedged node; the
# read-back 20 s (both nodes at once); the mark 20 s; the load LOAD_S (40 s),
# inside which the arm and fire wait end (INJECT_AT_S + FIRE_S + 15 = 45 s, so
# up to 5 s past the load); the two captures 20 s each and the counters 20 s
# (both nodes at once); the final probe 20 s: 35 + 90 + 20 + 20 + 45 + 60 + 20
# = 290 s.  A healthy lap takes ~100 s.

set -u
LABEL=${1:?label}; ARM=${2:?arm: the peer_send_retry_ok the queue line loads}; LAPS=${3:-1}
case "$ARM" in 0|1) ;; *) echo "ABORT: arm must be 0 or 1"; exit 2 ;; esac
cd "$(dirname "$0")/.." || exit 2
REPO=$PWD
. tools/mxfs_lab.sh
SSH=tools/mxfs_sshpass.sh
CONFIG=${CONFIG:-2/net/mesh/direct}
LOAD_S=${LOAD_S:-40}; INJECT_AT_S=${INJECT_AT_S:-10}; FIRE_S=${FIRE_S:-20}; TYPE=${TYPE:-0}
MODE=${MODE:-retry}; BYTES=${BYTES:-8}
case "$MODE" in
    retry) SWITCH=peer_send_retry_ok; SHOTS=dbg_peer_send_fail_n; ARMCMD="" ;;
    partial) SWITCH=tcp_send_whole_msg; SHOTS=dbg_peer_send_partial_n; ARMCMD="echo $BYTES > /sys/module/mxfs/parameters/dbg_peer_send_partial_bytes && echo 0 > /sys/module/mxfs/parameters/dbg_peer_send_partial_hard && " ;;
    partialhard) SWITCH=tcp_send_whole_msg; SHOTS=dbg_peer_send_partial_n; ARMCMD="echo $BYTES > /sys/module/mxfs/parameters/dbg_peer_send_partial_bytes && echo 1 > /sys/module/mxfs/parameters/dbg_peer_send_partial_hard && " ;;
    *) echo "ABORT: MODE must be retry, partial or partialhard"; exit 2 ;;
esac
MNT=/mnt/shared
NREPO=/src/$(basename "$REPO")
P=/sys/module/mxfs/parameters
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "ABORT: no pool nodes: run it from a lap queue with '#@pool 2' (tests/lap_queue.sh)"; exit 2; }
IFS=, read -r A B extra <<<"$MXFS_POOL_NODES"
[ -n "${A:-}" ] && [ -n "${B:-}" ] || { echo "ABORT: the pool handed [$MXFS_POOL_NODES], not two nodes or more"; exit 2; }
# a larger pool (a queue that also runs 4-node laps) lends its first two: run.sh
# then forms the 2-node cluster on exactly that pair, under the same holder
PAIR="$A,$B"
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_peer_send_retry_$LABEL
mkdir -p "$OUT"
SUM="$OUT/summary.txt"
say() { echo "[$(date -u +%T)] $*" | tee -a "$SUM"; }
on() { timeout "$1" "$SSH" "$2" "$3" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'; return "${PIPESTATUS[0]}"; }
# field <name> <text>: the value of name=<value> in text, '-' when absent
field() { local v; v=$(grep -aoE "(^| )$1=[^ ]*" <<<"$2" | tail -1); v=${v#*=}; echo "${v:--}"; }
KNOBS="peer_send_retry_ok dbg_peer_send_fail_type dbg_peer_send_fail_n peer_send_retry_copies_n peer_send_retry_teardown_n"
[ "$MODE" != retry ] && KNOBS="$KNOBS tcp_send_whole_msg dbg_peer_send_partial_n dbg_peer_send_partial_bytes dbg_peer_send_partial_hard tcp_send_midmsg_returns_n tcp_send_kept_going_n peer_recv_bad_frame_n"
readknobs() { on 20 "$1" "cd $P && for p in $KNOBS; do printf '%s=%s ' \$p \$(cat \$p 2>/dev/null || echo -); done; echo srcversion=\$(cat /sys/module/mxfs/srcversion 2>/dev/null)" | tail -1; }
BAD='BUG:|Oops|blocked for more than|WARNING:|[Cc]orrupt|Filesystem has been shut down|shutting down filesystem'

say "peer_send_retry $LABEL: $CONFIG pool pair ($A, $B), arm peer_send_retry_ok=$ARM, $LAPS lap(s), load ${LOAD_S}s, inject at +${INJECT_AT_S}s type $TYPE"
pred=0; notpred=0; invalid=0; badtotal=0
for ((lap = 1; lap <= LAPS; lap++)); do
    L="$OUT/lap$lap"; mkdir -p "$L"
    # the whole error block, not its first line: lapq_srt1/tsm1 (2026-11-07) kept
    # only 'the tree's node-side tools do not run on test1:' and lost the
    # TOOL_MISSING lines under it that named the cause
    MXFS_POOL_NODES=$PAIR MXFS_NODE_LIST=$PAIR ./run.sh "$CONFIG" --pool prep_cluster > "$L/prep.log" 2>&1 \
        || { say "lap $lap: ABORT prep failed: $(grep -a -E -A6 'FAIL|ERROR' "$L/prep.log" | tail -12 | tr '\n' ' ')"; exit 2; }
    for n in "$A" "$B"; do
        k=$(readknobs "$n"); echo "PARAMS $n $k" >> "$L/params.txt"
        [ "$(field "$SWITCH" "$k")" = "$ARM" ] \
            || { say "lap $lap: ABORT $n has $SWITCH=$(field "$SWITCH" "$k"), not $ARM ([$k])"; exit 2; }
    done
    mark="PSRLAP-$LABEL-$lap-$$"
    for n in "$A" "$B"; do
        on 20 "$n" "echo '<4>$mark' > /dev/kmsg; mkdir -p $MNT/psr && echo MARK_OK" | grep -q MARK_OK \
            || { say "lap $lap: ABORT the mark or the load directory on $n was not made"; exit 2; }
    done
    for n in "$A" "$B"; do
        ( on $((LOAD_S + 30)) "$n" "bash $NREPO/tests/peer_send_retry_load.sh $MNT/psr $n $LOAD_S" > "$L/load_$n.txt" 2>&1
          echo "rc=$?" >> "$L/load_$n.txt" ) &
    done
    sleep "$INJECT_AT_S"
    arm=$(on $((FIRE_S + 15)) "$A" "${ARMCMD}echo $TYPE > $P/dbg_peer_send_fail_type && echo 1 > $P/$SHOTS || { echo ARM_FAILED; exit 3; }
        for k in \$(seq 1 $FIRE_S); do sleep 1; [ \"\$(cat $P/$SHOTS)\" = 0 ] && { echo FIRED_S=\$k; exit 0; }; done
        echo NOT_FIRED left=\$(cat $P/$SHOTS); echo 0 > $P/$SHOTS; exit 4")
    echo "$arm" > "$L/arm.txt"
    for n in "$A" "$B"; do
        on 20 "$n" "dmesg -l emerg,alert,crit,err,warn,notice,info | sed -n '/$mark/,\$p'" > "$L/dmesg_$n.fire.txt" &
    done
    wait
    for n in "$A" "$B"; do
        on 20 "$n" "dmesg -l emerg,alert,crit,err,warn,notice,info | sed -n '/$mark/,\$p'" > "$L/dmesg_$n.end.txt" &
    done
    wait
    for n in "$A" "$B"; do echo "COUNTERS $n $(readknobs "$n")" >> "$L/counters.txt" & done
    wait
    for n in "$A" "$B"; do
        on 20 "$n" "echo y > $MNT/psr/final.$n && sync -f $MNT/psr/final.$n && echo FINAL_OK fstype=\$(findmnt -n -o FSTYPE $MNT)" > "$L/final_$n.txt" &
    done
    wait

    ca=$(grep -a "^COUNTERS $A " "$L/counters.txt")
    copies=$(field peer_send_retry_copies_n "$ca"); tdown=$(field peer_send_retry_teardown_n "$ca")
    fired=0; grep -q '^FIRED_S=' <<<"$arm" && fired=1
    inj=$(grep -ah 'P-PSR-INJECT' "$L/dmesg_$A.end.txt" "$L/dmesg_$A.fire.txt" 2>/dev/null | tail -1)
    ninj=$(grep -ac 'P-PSR-INJECT' "$L/dmesg_$A.end.txt")
    lost0=$(grep -acE 'communication with node [0-9]+ lost \(err 0\)' "$L/dmesg_$A.end.txt")
    discb=$(grep -acE 'peer: node [0-9]+ disconnected' "$L/dmesg_$B.end.txt")
    # 'no corruption verdict' is how P946-DIALLOC-PUBPEND-STORM says it found
    # none; lapq_tsr2 lap 12 counted that line as bad=1 through [Cc]orrupt
    bad=$(cat "$L/dmesg_$A.end.txt" "$L/dmesg_$B.end.txt" | sed 's/no corruption verdict//g' | grep -acE "$BAD")
    badtotal=$((badtotal + bad))
    la=$(grep -a '^PSRLOAD' "$L/load_$A.txt" | tail -1); lb=$(grep -a '^PSRLOAD' "$L/load_$B.txt" | tail -1)
    ea=$(field errors "$la"); eb=$(field errors "$lb")
    fa=FAIL; grep -q 'FINAL_OK fstype=mxfs' "$L/final_$A.txt" && fa=ok
    fb=FAIL; grep -q 'FINAL_OK fstype=mxfs' "$L/final_$B.txt" && fb=ok
    clean=0
    [ "$ea" = 0 ] && [ "$eb" = 0 ] && [ "$fa" = ok ] && [ "$fb" = ok ] && clean=1
    extra=""
    if [ "$MODE" = partialhard ]; then
        cb=$(grep -a "^COUNTERS $B " "$L/counters.txt")
        midmsg=$(field tcp_send_midmsg_returns_n "$ca"); kept=$(field tcp_send_kept_going_n "$ca")
        badfr=$(field peer_recv_bad_frame_n "$cb")
        psm=$(grep -ah 'P-PSM-INJECT' "$L/dmesg_$A.end.txt" "$L/dmesg_$A.fire.txt" 2>/dev/null | tail -1)
        psmo=$(field outcome "$psm"); psmh=$(field hard "$psm")
        deaths=$(cat "$L/dmesg_$A.end.txt" "$L/dmesg_$B.end.txt" | grep -acE 'P-TCPDEATH|P236-FENCE-INTENT|P-PR-FENCE|P-PR-SELFFENCE|P131-SELF-FENCE')
        sa=$(field slowest_ms "$la"); sb=$(field slowest_ms "$lb")
        extra=" midmsg_A=$midmsg kept_A=$kept bad_frames_B=$badfr psm_hard=$psmh psm_ret=$(field ret "$psm") psm_outcome=$psmo deaths=$deaths slowest_A=$sa slowest_B=$sb"
        if [ "$fired" != 1 ] || [ "$midmsg" = - ] || [ "$badfr" = - ] || [ "$psmh" != 1 ]; then
            verdict=INVALID; invalid=$((invalid + 1))
        elif [ "$ARM" = 0 ] && [ "$midmsg" = 1 ] && [ "$badfr" -ge 1 ] 2>/dev/null; then
            verdict=AS-PREDICTED; pred=$((pred + 1))
        elif [ "$ARM" = 1 ] && [ "$psmo" = broken-stream ] && [ "$midmsg" = 0 ] && [ "$badfr" = 0 ] \
             && [ "$clean" = 1 ] && [ "$deaths" = 0 ] && [ "${sa:-99999}" -lt 30000 ] 2>/dev/null \
             && [ "${sb:-99999}" -lt 30000 ] 2>/dev/null; then
            verdict=AS-PREDICTED; pred=$((pred + 1))
        else
            verdict=NOT-PREDICTED; notpred=$((notpred + 1))
        fi
    elif [ "$MODE" = partial ]; then
        cb=$(grep -a "^COUNTERS $B " "$L/counters.txt")
        midmsg=$(field tcp_send_midmsg_returns_n "$ca"); kept=$(field tcp_send_kept_going_n "$ca")
        badfr=$(field peer_recv_bad_frame_n "$cb")
        psm=$(grep -ah 'P-PSM-INJECT' "$L/dmesg_$A.end.txt" "$L/dmesg_$A.fire.txt" 2>/dev/null | tail -1)
        extra=" midmsg_A=$midmsg kept_A=$kept bad_frames_B=$badfr psm_ret=$(field ret "$psm") psm_outcome=$(field outcome "$psm")"
        if [ "$fired" != 1 ] || [ "$midmsg" = - ] || [ "$badfr" = - ]; then
            verdict=INVALID; invalid=$((invalid + 1))
        elif [ "$ARM" = 0 ] && [ "$midmsg" = 1 ] && [ "$badfr" -ge 1 ] 2>/dev/null; then
            verdict=AS-PREDICTED; pred=$((pred + 1))
        elif [ "$ARM" = 1 ] && [ "$kept" = 1 ] && [ "$midmsg" = 0 ] && [ "$badfr" = 0 ] && [ "$clean" = 1 ]; then
            verdict=AS-PREDICTED; pred=$((pred + 1))
        else
            verdict=NOT-PREDICTED; notpred=$((notpred + 1))
        fi
    elif [ "$fired" != 1 ] || [ "$copies" = - ]; then
        verdict=INVALID; invalid=$((invalid + 1))
    elif [ "$ARM" = 0 ] && [ "$copies" = 3 ] && [ "$tdown" = 1 ]; then
        verdict=AS-PREDICTED; pred=$((pred + 1))
    elif [ "$ARM" = 1 ] && [ "$copies" = 1 ] && [ "$tdown" = 0 ] && [ "$lost0" = 0 ] && [ "$discb" = 0 ] \
         && [ "$clean" = 1 ]; then
        verdict=AS-PREDICTED; pred=$((pred + 1))
    else
        verdict=NOT-PREDICTED; notpred=$((notpred + 1))
    fi
    say "lap $lap: RESULT: mode=$MODE arm=$ARM fired=$fired $(head -1 <<<"$arm") copies=$copies teardown=$tdown inject_lines=$ninj outcome=$(field outcome "$inj") type=$(field type "$inj") ret=$(field ret "$inj") lost0_A=$lost0 disc_B=$discb$extra load_A=[${la#PSRLOAD }] load_B=[${lb#PSRLOAD }] final_A=$fa final_B=$fb bad=$bad -> $verdict"
done
say "DONE laps=$LAPS as_predicted=$pred not_predicted=$notpred invalid=$invalid bad_lines=$badtotal evidence $OUT"
[ "$notpred" = 0 ] && [ "$invalid" = 0 ] && [ "$badtotal" = 0 ] && exit 0
exit 1
