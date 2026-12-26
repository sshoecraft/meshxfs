#!/bin/bash
# tests/mpath/late_register_probe.sh — the measurement
# D-REGISTER-OF-UNKNOWN-OUTCOME-CAN-LAND-AFTER-THE-NODES-FENCE-AND-IS-TRUSTED
# owes before any of its fixes: at this rig's SCST target, does a PERSISTENT
# RESERVE OUT REGISTER sent down a path whose answers then stop arriving
# execute when its frames reach the target AFTER the initiator gave the
# command up, and AFTER a peer's PREEMPT AND ABORT removed that key?
#
# No filesystem is involved: both nodes unmount first, so the only
# registrations on the LUN are the two this lap makes with sg_persist and
# nothing in the module reacts to them.  What is measured is the target and
# the transport, with the command a mount sends (plain REGISTER, service
# action 00h, reservation key 0: pal/linux/kern.c mxfs_pr_mp_register).
#
# THE SHAPE (2 pool nodes logged in on two paths; W the first, V the last):
#   1. both nodes on 2 usable paths; both unmount; READ FULL STATUS shows no
#      registrant
#   2. W registers KW on its path b and takes Write Exclusive - All Registrants
#      (type 7, the type the module reserves with); V registers KV on its path
#      b ONLY.  V's path a nexus holds no registration: the path whose
#      mount-time REGISTER "did not answer"
#   3. the zombie cut of tests/dir_reuse_path_flap.sh on V's path a: a FIFO
#      netem delay of DELAY_MS on the guest's egress of that NIC, V sends
#      REGISTER KV down path a's device (tests/mpath/late_register_send.sh,
#      detached), and the host mutes the NIC toward the guest
#      (scripts/san_net.sh mute on).  The command's frames sit DELAY_MS in the
#      qdisc and then reach the target in order, ahead of anything the
#      initiator sends when it fails the session; no answer reaches V
#   4. the initiator gives the command up (sg_persist returns non-zero)
#   5. arm preempt: W issues PREEMPT AND ABORT of KV and READ FULL STATUS shows
#      KV gone, both BEFORE the frames can arrive.  arm nopreempt: nothing
#   6. READ FULL STATUS from W once a second across the arrival time; the
#      target's own per-session counters (SCST sysfs) every 0.2 s on the host
#   7. the mute is lifted and the qdisc removed; V's path a returns; READ FULL
#      STATUS again (did the registration survive the session's reinstatement);
#      a zero-length WRITE(10) (writes nothing) from V down each path, twice
#      (the first can carry a unit attention): GOOD only from a nexus the
#      target holds registered under W's type-7 reservation
#   8. the host kernel journal's scst/iscsi lines for the lap's window; W
#      clears every registration
#
# READS.  executed=1: KV is registered after the arrival time on a nexus it
#   was not on before (count after > count just before the arrival).  With arm
#   preempt that is a REGISTER executing after the key's fence.  executed=0
#   with arm nopreempt means the frames never executed at all (the instrument
#   did not deliver them), which makes a 0 under arm preempt say nothing.
# VACUOUS (exit 3): the REGISTER answered (rc 0: the mute did not hold); the
#   initiator had not given it up 3 s before the arrival time; arm preempt: the
#   PREEMPT AND ABORT failed, or KV was not read gone 1 s before the arrival
#   time; KV not on exactly one nexus before the cut.
#
# BUDGET (derived): paths, names and two unmounts 30 (an idle member's unmount
# 2-5 s measured, bound 40 each on the node) + the registrations and reads 10
# + cut, send and mute 5 + DELAY_MS/1000 (20) to the arrival and 6 past it +
# the path's return 60 (the rows' wait_usable bound; 6-10 s measured) + the
# four writes and two reads 15 + journal 10 + clear 10 = 166 s.  The first
# queue line adds the prep (134 s, the slowest of lapq_rxk3's eight).
#
# Usage, as a lap-queue line on a multipath pool pair:
#   tests/mpath/late_register_probe.sh <preempt|nopreempt> <label>
# Env: MXFS_NODE_LIST (the queue's pool exports it), LR_DELAY_MS (20000).
# Exit 0 measured (RESULT PASS carries executed=0|1), 2 ABORT, 3 VACUOUS.
set -u
ARM=${1:?usage: late_register_probe.sh <preempt|nopreempt> <label>}
LBL=${2:?label}
case $ARM in preempt|nopreempt) ;; *) echo "RESULT: ABORT label=$LBL stage=args (the arm is preempt or nopreempt)"; exit 2 ;; esac
cd /src/mxfs || { echo "RESULT: ABORT label=$LBL stage=setup reason=not-on-clyde"; exit 2; }
[ -n "${MXFS_NODE_LIST:-}" ] || { echo "RESULT: ABORT label=$LBL stage=args (MXFS_NODE_LIST is not set: the lap takes its nodes from the queue's pool)"; exit 2; }
MXFS_NODES=$(tr ',' '\n' <<<"$MXFS_NODE_LIST" | grep -c .)
[ "$MXFS_NODES" = 2 ] || { echo "RESULT: ABORT label=$LBL stage=args (needs exactly 2 nodes, got $MXFS_NODES: $MXFS_NODE_LIST)"; exit 2; }
lr_pool=$(tools/lun_pool.sh lookup --nodes "$MXFS_NODE_LIST" 2>/dev/null | grep -a '^POOL_LUN ' | tail -1)
lr_dev=$(sed -n 's/.* dev=\([^ ]*\).*/\1/p' <<<"$lr_pool")
TGT=$(sed -n 's/.* target=\([^ ]*\).*/\1/p' <<<"$lr_pool")
[ -n "$lr_dev" ] && [ -n "$TGT" ] || { echo "RESULT: ABORT label=$LBL stage=device (no pool LUN is bound to [$MXFS_NODE_LIST]: tools/lun_pool.sh lookup)"; exit 2; }
export MXFS_NODES MXFS_NODE_LIST MXFS_DEV=$lr_dev MXFS_RUN_ID=$LBL MXFS_CONFIG=${MXFS_CONFIG:-2/net/mesh/mpath}
ROW=late_register
. tests/mpath/lib.sh

DELAY_MS=${LR_DELAY_MS:-20000}
KW=0x4c52475500570001
KV=0x4c52475500560002
SESS=/sys/kernel/scst_tgt/targets/iscsi/$TGT/sessions
TAG="label=$LBL arm=$ARM target=$TGT"
PF_MUTED=1          # links_all_up lifts a mute this lap may have left
CUT=0; REGD=0

rfs() {  # <tag>: every registration, as W's path b reads it
    measure "$W" 30 "$OUT/rfs_$1.txt" '^RFS_END rc=0$' "READ FULL STATUS on $W ($1)" "sg_persist --in --read-full-status /dev/$WSDB 2>&1; echo RFS_END rc=\$?"
}
kvn() { grep -aic "key=$KV" "$1"; }
regn() { grep -aic 'key=0x' "$1"; }
lr_cleanup() {
    rm -f "$OUT/.sampling"
    [ "$CUT" = 0 ] || rs 20 "$V" "tc qdisc del dev $VNIC root" > /dev/null 2>&1
    links_all_up
    [ "$REGD" = 0 ] || rs 30 "$W" "sg_persist --out --register-ignore --param-sark=$KW /dev/$WSDB; sg_persist --out --clear --param-rk=$KW /dev/$WSDB" > /dev/null 2>&1
}
vacuous() { echo "  VACUOUS $2"; echo "RESULT: VACUOUS $TAG reason=$1 evidence=$OUT"; exit 3; }

main() {
echo "=== late_register_probe $TAG W=$W V=$V dev=$DEV delay_ms=$DELAY_MS KW=$KW KV=$KV $(date -u +%FT%TZ) ==="
T_LOCAL=$(date '+%Y-%m-%d %H:%M:%S')
trap lr_cleanup EXIT

# 1. paths, names, no filesystem
# a line that follows another finds the path that one cut still logging in again (lapq_rgu1 lines 2 and 4
# ended here 3-4 s after the line before them): the rows' own bound for a path's return, then the check
wu=$(wait_usable_all start 60)
echo "  INFO both nodes on 2 usable paths after ${wu} s"
for n in $NODES; do ck "$n starts on 2 usable paths" "$(usable "$OUT/state_${n}_start.txt")" 2; done
[ "$fails" = 0 ] || { echo "RESULT: ABORT $TAG stage=paths evidence=$OUT"; exit 2; }
PA=$(portal_of a); PB=$(portal_of b)
sdof() { grep -a "^PATH .* portal=$2 " "$OUT/state_$1_start.txt" | head -1 | sed -n 's/^PATH sd=\([^ ]*\) .*/\1/p'; }
VSDA=$(sdof "$V" "$PA"); VSDB=$(sdof "$V" "$PB"); WSDB=$(sdof "$W" "$PB")
VNIC=$(pfield "$OUT/state_${V}_start.txt" "$PA" nic)
case "$VSDA:$VSDB:$WSDB:$VNIC" in
    *::*|:*|*:|*:unbound|*:\?) echo "RESULT: ABORT $TAG stage=paths (path devices or NIC unread: V a=[$VSDA] b=[$VSDB] W b=[$WSDB] nic=[$VNIC]) evidence=$OUT"; exit 2 ;;
esac
value_now_into viq "$V" 20 "$OUT/v_iqn.txt" '^InitiatorName=iqn[^ ]*$' "the initiator name of $V" "grep -a '^InitiatorName=' /etc/iscsi/initiatorname.iscsi"
VIQN=${viq#InitiatorName=}
echo "  INFO $V: path a = $VSDA (portal $PA, nic $VNIC), path b = $VSDB (portal $PB), initiator $VIQN; $W: path b = $WSDB"
for n in $V $W; do
    measure "$n" 50 "$OUT/umount_$n.txt" '^LUMOUNT rc=[0-9]+ ms=[0-9]+ mounted=[0-9]+$' "the unmount of $n" \
        "s=\$(date +%s%3N); if grep -q ' $MNT mxfs ' /proc/mounts; then timeout 40 umount $MNT; u=\$?; else u=0; fi; e=\$(date +%s%3N); echo LUMOUNT rc=\$u ms=\$((e-s)) mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)"
    echo "  INFO $n $(grep -a '^LUMOUNT ' "$OUT/umount_$n.txt" | head -1)"
    [ "$(sed -n 's/^LUMOUNT .* mounted=\([0-9]*\)$/\1/p' "$OUT/umount_$n.txt" | head -1)" = 0 ] || { echo "RESULT: ABORT $TAG stage=umount node=$n evidence=$OUT"; exit 2; }
done
rfs base
[ "$(regn "$OUT/rfs_base.txt")" = 0 ] || { echo "RESULT: ABORT $TAG stage=keys-present (the LUN holds $(regn "$OUT/rfs_base.txt") registration(s) with both nodes unmounted: $(grep -ai 'key=0x' "$OUT/rfs_base.txt" | tr -s ' ' | tr '\n' ' ' | cut -c1-200)) evidence=$OUT"; exit 2; }
clock_measure "$V" || { echo "RESULT: ABORT $TAG stage=clock evidence=$OUT"; exit 2; }
OFF=$(clock_off "$V")

# 2. the two registrations and W's reservation
REGD=1
measure "$W" 30 "$OUT/w_reg.txt" '^WREG reg=0 resv=0$' "$W's REGISTER and RESERVE" \
    "sg_persist --out --register --param-sark=$KW /dev/$WSDB > /dev/null 2>&1; a=\$?; sg_persist --out --reserve --param-rk=$KW --prout-type=7 /dev/$WSDB > /dev/null 2>&1; echo WREG reg=\$a resv=\$?"
measure "$V" 30 "$OUT/v_reg.txt" '^VREG rc=0$' "$V's REGISTER on path b" "sg_persist --out --register --param-sark=$KV /dev/$VSDB > /dev/null 2>&1; echo VREG rc=\$?"
rfs before
KVB=$(kvn "$OUT/rfs_before.txt")
echo "  INFO before the cut: $(regn "$OUT/rfs_before.txt") registrations, KV on $KVB nexus(es): $(grep -ai 'key=0x\|relative port\|session id\|holder' "$OUT/rfs_before.txt" | tr -s ' ' | tr '\n' ' ' | cut -c1-400)"
[ "$KVB" = 1 ] || vacuous "kv-before-$KVB" "KV is on $KVB nexus(es) before the cut, not on $V's path b alone"

# the target's own view of V's sessions, every 0.2 s on this host
touch "$OUT/.sampling"
( while [ -e "$OUT/.sampling" ]; do
      t=$(date +%s.%N)
      for d in "$SESS"/"$VIQN"*; do
          [ -d "$d" ] || continue
          echo "S $t $(basename "$d") sid=$(cat "$d/sid" 2>/dev/null) w=$(cat "$d/write_cmd_count" 2>/dev/null) none=$(cat "$d/none_cmd_count" 2>/dev/null) active=$(cat "$d/active_commands" 2>/dev/null) reinstating=$(cat "$d/reinstating" 2>/dev/null) conn=[$(ls "$d" 2>/dev/null | grep -a '^[0-9][0-9.]*$' | tr '\n' ' ')]"
      done
      sleep 0.2
  done ) > "$OUT/scst_sess.txt" 2>/dev/null &

# 3. the cut, the REGISTER, the mute
tcok=$(rs 20 "$V" "tc qdisc replace dev $VNIC root netem delay ${DELAY_MS}ms limit 1000000 && echo TC_OK" | grep -ac '^TC_OK')
CUT=1
[ "$tcok" = 1 ] || { echo "RESULT: ABORT $TAG stage=qdisc (the delay could not be put on $V's $VNIC) evidence=$OUT"; exit 2; }
rs 15 "$V" "nohup setsid sh /src/mxfs/tests/mpath/late_register_send.sh /dev/$VSDA $KV $OUT/vsend.txt > /dev/null 2>&1 < /dev/null &" > /dev/null
T_SENT_BY=$(now_ms)
timeout 30 scripts/san_net.sh mute "$V" a on >> "$OUT/links.log" 2>&1 || { echo "RESULT: ABORT $TAG stage=mute evidence=$OUT"; exit 2; }
T_MUTED=$(now_ms)
echo "  INFO $V sent the REGISTER down $VSDA by $(date -u -d "@$((T_SENT_BY / 1000))" +%T); its path a muted $((T_MUTED - T_SENT_BY)) ms later"

# 4. the initiator gives it up
while ! grep -aq '^VSEND ' "$OUT/vsend.txt" 2>/dev/null && [ "$(now_ms)" -lt $(( T_SENT_BY + DELAY_MS - 3000 )) ]; do sleep 0.5; done
VS=$(grep -a '^VSEND ' "$OUT/vsend.txt" 2>/dev/null | head -1 | cut -c1-400)
echo "  INFO $V's REGISTER: ${VS:-not returned $(( ($(now_ms) - T_SENT_BY) / 1000 )) s after it was sent}"
[ -n "$VS" ] || vacuous not-given-up "the initiator had not given the REGISTER up 3 s before its frames were due at the target"
VRC=$(sed -n 's/^VSEND outcome=[a-z-]* rc=\([0-9]*\) .*/\1/p' <<<"$VS")
VOUT=$(sed -n 's/^VSEND outcome=\([a-z-]*\) .*/\1/p' <<<"$VS")
TS=$(( $(sed -n 's/.* start_ms=\([0-9]*\) .*/\1/p' <<<"$VS") - OFF ))
TG=$(( $(sed -n 's/.* end_ms=\([0-9]*\) .*/\1/p' <<<"$VS") - OFF ))
TARR=$(( TS + DELAY_MS ))
case "$VOUT" in
    given-up) ;;
    not-sent) vacuous register-not-sent "$V's initiator refused the REGISTER with DID_NO_CONNECT: the session was already down and nothing reached the wire" ;;
    answered) vacuous register-answered "the REGISTER was answered on $V: nothing was sent into an unanswered path" ;;
    *) vacuous register-unread "the sender's line carries no outcome: [$VS]" ;;
esac
[ "$T_MUTED" -lt "$TARR" ] && [ "$TG" -lt $(( TARR - 3000 )) ] || vacuous timing "muted at +$((T_MUTED - TS)) ms, given up at +$((TG - TS)) ms, frames due at +$DELAY_MS ms"
echo "  INFO on this host's clock: sent at 0, muted at +$((T_MUTED - TS)) ms, given up (outcome=$VOUT rc=$VRC) at +$((TG - TS)) ms, frames due at the target at +$DELAY_MS ms"

# 5. the fence of that key, read back before the frames can arrive
PRC=none; KVP=none; TP=0
if [ "$ARM" = preempt ]; then
    measure "$W" 30 "$OUT/w_preempt.txt" '^WPREEMPT rc=[0-9]+$' "$W's PREEMPT AND ABORT of KV" "sg_persist --out --preempt-abort --param-rk=$KW --param-sark=$KV --prout-type=7 /dev/$WSDB 2>&1; echo WPREEMPT rc=\$?"
    PRC=$(sed -n 's/^WPREEMPT rc=\([0-9]*\)$/\1/p' "$OUT/w_preempt.txt" | tail -1)
    rfs after_preempt
    TP=$(now_ms)
    KVP=$(kvn "$OUT/rfs_after_preempt.txt")
    echo "  INFO PREEMPT AND ABORT of KV from $W: rc=$PRC; READ FULL STATUS at +$((TP - TS)) ms: $(regn "$OUT/rfs_after_preempt.txt") registrations, KV on $KVP nexus(es)"
    [ "$PRC" = 0 ] && [ "$KVP" = 0 ] && [ "$TP" -lt $(( TARR - 1000 )) ] || vacuous preempt "the PREEMPT AND ABORT (rc=$PRC) did not leave KV read absent (on $KVP) 1 s before the frames were due (read at +$((TP - TS)) ms of $DELAY_MS)"
fi

# 6. across the arrival
while [ "$(now_ms)" -lt $(( TARR - 2000 )) ]; do sleep 0.2; done
i=0; FIRST=none; KVPRE=none; KVA=0
: > "$OUT/rfs_timeline.txt"
while [ "$(now_ms)" -lt $(( TARR + 6000 )) ]; do
    rfs "arr_$i"
    now=$(now_ms); c=$(kvn "$OUT/rfs_arr_$i.txt")
    echo "$i at_ms=$((now - TS)) kv=$c regs=$(regn "$OUT/rfs_arr_$i.txt")" >> "$OUT/rfs_timeline.txt"
    [ "$now" -ge "$TARR" ] || KVPRE=$c
    KVA=$c
    [ "$FIRST" != none ] || { [ "$KVPRE" != none ] && [ "$c" -gt "$KVPRE" ] && FIRST=$((now - TS)); }
    i=$((i + 1)); sleep 0.6
done
LASTARR=$((i - 1))
echo "  INFO READ FULL STATUS across the arrival ($i reads): KV on $KVPRE nexus(es) in the last read before +$DELAY_MS ms, on $KVA at +$(( $(now_ms) - TS )) ms; first read with more: +$FIRST ms"
sed 's/^/    rfs: /' "$OUT/rfs_timeline.txt"
grep -ai 'key=0x\|relative port\|session id\|holder' "$OUT/rfs_arr_$LASTARR.txt" | tr -s ' ' | cut -c1-200 | sed 's/^/    after arrival: /'

# 7. the path returns; what the registration is worth
rs 20 "$V" "tc -s qdisc show dev $VNIC" > "$OUT/tc_$V.txt" 2>&1
timeout 30 scripts/san_net.sh mute "$V" a off >> "$OUT/links.log" 2>&1
rs 20 "$V" "tc qdisc del dev $VNIC root" > /dev/null 2>&1
CUT=0
ru=$(wait_usable "$V" back 60)
echo "  INFO $V is on 2 usable paths again after ${ru} s (qdisc while cut: $(grep -a 'Sent' "$OUT/tc_$V.txt" | head -1 | tr -s ' ' | cut -c1-100))"
rfs after_relogin
KVR=$(kvn "$OUT/rfs_after_relogin.txt")
measure "$V" 60 "$OUT/v_writes.txt" '^VWRITES_END$' "the zero-length writes on $V" \
    "for p in $VSDA $VSDB; do for k in 1 2; do echo \"VWRITE path=\$p try=\$k: \$(sg_raw /dev/\$p 2a 00 00 00 00 00 00 00 00 00 2>&1 | tr '\n' ' ' | tr -s ' ' | cut -c1-200)\"; done; done; echo VWRITES_END"
echo "  INFO after $V's path a returned: KV on $KVR nexus(es): $(grep -ai 'key=0x\|relative port\|session id\|holder' "$OUT/rfs_after_relogin.txt" | tr -s ' ' | tr '\n' ' ' | cut -c1-400)"
grep -a '^VWRITE ' "$OUT/v_writes.txt" | cut -c1-260 | sed 's/^/    /'
WA=$(grep -a "^VWRITE path=$VSDA try=2" "$OUT/v_writes.txt" | grep -aoi 'reservation conflict\|scsi status: good\|check condition' | head -1 | tr ' ' '_')
WB=$(grep -a "^VWRITE path=$VSDB try=2" "$OUT/v_writes.txt" | grep -aoi 'reservation conflict\|scsi status: good\|check condition' | head -1 | tr ' ' '_')

# 8. the target's side, and the LUN left clean
rm -f "$OUT/.sampling"; wait
journalctl -k --since "$T_LOCAL" --no-pager 2>/dev/null | grep -ai 'scst\|iscsi' | grep -a -- "$VIQN\|$TGT" > "$OUT/host_journal_all.txt"
JN=$(grep -ac . "$OUT/host_journal_all.txt")
echo "  INFO host kernel journal since $T_LOCAL (local time): $JN scst/iscsi lines naming $VIQN or $TGT ($OUT/host_journal_all.txt); the first 12:"
head -n 12 "$OUT/host_journal_all.txt" | cut -c1-300 | sed 's/^/    host: /'
echo "  INFO the target's sessions of $V, each change of its counters ($(grep -ac '^S ' "$OUT/scst_sess.txt") samples in $OUT/scst_sess.txt):"
awk -v ts="$TS" '$1 == "S" { k = $3; v = $0; sub(/^S [0-9.]+ /, "", v); if (last[k] != v) { printf "    scst: +%d ms %s\n", $2 * 1000 - ts, v; last[k] = v } }' "$OUT/scst_sess.txt" | cut -c1-240 | head -n 30
measure "$W" 30 "$OUT/w_clear.txt" '^WCLEAR rc=[0-9]+$' "$W's CLEAR" "sg_persist --out --clear --param-rk=$KW /dev/$WSDB > /dev/null 2>&1; echo WCLEAR rc=\$?"
rfs end
REGE=$(regn "$OUT/rfs_end.txt")
[ "$REGE" != 0 ] || REGD=0
echo "  INFO $(grep -a '^WCLEAR ' "$OUT/w_clear.txt" | tail -1); registrations left on the LUN: $REGE"
EXEC=0
[ "$KVPRE" != none ] && [ "$KVA" -gt "$KVPRE" ] && EXEC=1
echo "RESULT: PASS $TAG measured executed=$EXEC kv_before=$KVB kv_after_preempt=$KVP kv_last_before_arrival=$KVPRE kv_after_arrival=$KVA kv_after_relogin=$KVR first_seen_ms=$FIRST delay_ms=$DELAY_MS muted_ms=$((T_MUTED - TS)) giveup_ms=$((TG - TS)) giveup=$VOUT giveup_rc=$VRC preempt_rc=$PRC preempt_read_ms=$([ "$TP" = 0 ] && echo none || echo $((TP - TS))) write_a=${WA:-unread} write_b=${WB:-unread} path_back_s=$ru regs_left=$REGE journal_lines=$JN elapsed=$(( $(date +%s) - T_START ))s evidence=$OUT"
exit 0
}
main 2>&1 | tee "$OUT/row.log"
exit "${PIPESTATUS[0]}"
