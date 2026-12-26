#!/bin/bash
# tests/idle_session_reset_lap.sh <configuration> <label> -- two IDLE mounts, the kernel log followed on both
# nodes, then ONE forced iSCSI outage of STALL_S seconds on both nodes at once, from the guest side, with no load
# on the lab host's drive (D-2TCP-IDLE-MOUNTS-WITHDRAW-ON-ISCSI-SESSION-RESET).
#
# WHY.  Twice both idle mounts of a 2-node TCP pair were found shut down after every guest's iSCSI session to the
# host target had reset during another lane's host write storm, and both times the guests' kernel lines for the
# moment were not kept, so which MXFS path withdrew, and on what I/O error, is unobserved.  This lap makes the
# reset itself, keeps every line, and separates the two readings the record names: (a) the LUN was away longer
# than the authority lease allows, so the node closed its own authority (the mechanism of
# D-2TCP-BOTH-NODES-SELF-FENCE-ON-LEASE-EXPIRY-WHEN-HB-IO-HELD-11S-UNDER-STORM); (b) a transport reset the lease
# could ride is treated as fatal by some passthrough path (lease, PR, COMPARE AND WRITE, FUA read).
#
# WHAT IT DOES.  run.sh prep_cluster on the pool's two nodes; a follower (cat /dev/kmsg) and the read-only LUN
# latency probe (tests/lib/lun_latency_probe.sh, 1 s) on both; one small create on each node (the baseline: a
# node that cannot create before the outage makes the lap INVALID); IDLE_S seconds idle; then
# tests/lib/iscsi_outage.sh on both nodes at once (METHOD=reject, the default: an iptables tcp-reset on the
# node's own segments to its portal, so the initiator sees the connection closed, a forced session reset, and
# cannot reconnect for STALL_S seconds; METHOD=drop: the segments vanish, a pure stall).  SETTLE_S seconds later
# each node creates and lists again, the logs and probes are pulled, both nodes unmount and chk_mxfs -n runs.
#
# OUTPUT.  ISR_* lines and one RESULT line:
#   ISR_LEASE   the node's own 'authority lease N ms, death window M ms' line (what its module derived)
#   ISR_OUTAGE  per node: the helper's lines (rule taken, session states one second in, relogin wall, and the
#               wall and rc of one 4 KiB O_DIRECT read issued 100 ms into the outage: the outage as the block
#               layer saw it).  The MEASURED OUTAGE of a node (outage_dd_ms) is the longer of that read's wall
#               and the rule's life plus the relogin wall.
#   ISR_KMSG    per node, from the mark: counts of conn errors, P-HB-IO-ABANDON, P-HB-IO-LATE (and the largest
#               held_ms), P290-AUTH-SUSPENDED / -RESUMED / -CLOSED, and LOSS lines (a shutdown, self-fence,
#               withdrawal or closed authority)
#   ISR_LOSS    the first LOSS lines of a node that has any (which path closed or withdrew), ISR_ERR the first
#               error lines before it (the I/O error that path saw); each capped, the total printed first
#   ISR_AFTER   per node: the create and the list after the outage, their rc and wall
#   RESULT: PASS        no LOSS line on either node, both nodes create and list after it, chk_mxfs -n rc 0
#   RESULT: FAIL        a LOSS line or an unusable mount on a node whose measured outage (ISO_DD ms) was under
#                       the ride bound: the death window less its clock allowance less one heartbeat interval
#                       (a beat issued up to one interval before the outage began is the last one landed), read
#                       from the node's own lease line; or no loss and chk_mxfs not clean
#   RESULT: PAST-LEASE  a LOSS line or an unusable mount where the measured outage was at or over that bound:
#                       not graded as a failure of this lap; it documents what an outage past the lease does
#                       (which path, which error, whether the mount comes back) for the lease-expiry record
#   RESULT: VACUOUS     METHOD=reject and a node's kernel log shows no connection error: no reset was forced
#   RESULT: INVALID     the prep, a follower, the baseline create, the helper or the rule's removal did not hold
# Exit: 0 PASS or PAST-LEASE, 1 FAIL, 3 prep failed, 4 INVALID or VACUOUS, 2 usage.
#
# ONLY=A or ONLY=B: the outage on that node alone, the other healthy (measurement M5 of
# /mxfs/evidence/design_review_lease_close_1128.txt, the asymmetric outage).  The healthy node may declare the
# stalled one dead, fence it and replay its slice; the stalled one either resumes (no peer's fence landed before
# its own beat) or loses its mount to that fence.  Its own RESULT lines replace PASS/FAIL/PAST-LEASE above:
#   RESULT: PASS  the healthy node has no LOSS line and creates and lists after it; the stalled node either resumed
#                 with no LOSS line or lost its mount to a completed fence (P236-FENCE-CERTIFIED, or P238-FENCE-DONE
#                 for another prover's certificate, on the healthy node); never both resumed past the window (a
#                 RESUMED line after P290-AUTH-DEEP-SUSPENDED) and fenced; chk_mxfs -n rc 0
#   RESULT: FAIL  any of those not held
#   outcome=resumed|fenced|neither names which way the stalled node went.  VACUOUS: no connection error on the
#   stalled node (METHOD=reject).
#   MMAP_READ=1 (measurement M6, the read stop): before the outage the stalled node maps a 4-page file of its own
#   MAP_SHARED and loads it every 20 ms (tests/withdrawn_mmap_reader.py, its log on the node's own disk).  FAIL
#   also when, fenced, any of its loads was served at or after the healthy node's PREEMPT AND ABORT (the P-PR-FENCE
#   line's kernel stamp turned into wall time with that node's own uptime/clock pair), or, resumed, the reader died
#   (a ridden outage killed an application).  mmap_last_ms= / fence_ms= / mmap_margin_ms= report it.
#   seal_ms= / mmap_seal_margin_ms= report the last load against the healthy node's seal (P236-FENCE-SEALED), after
#   which its replay may change what the mapping shows; a load served at or after it FAILs the lap.
#   WTHREAD_HOLD_MS=N (with MMAP_READ=1): the stalled node's withdraw thread is held N ms from just before the outage
#   (dbg_auth_withdraw_thread_pause_ms), so the suspension's read stop, which only that thread runs, cannot run;
#   FAIL also when the hold never fired (no P-DBG-AUTH-WITHDRAW-THREAD-PAUSE line).
#
# Bound for a lap queue line (derived, each step's own bound): run.sh's prep_cluster budget 300 s; followers
# 2 x 20 s; device and marks 2 x 20 s; probe starts 2 x 20 s; baseline creates 2 x 25 s; IDLE_S 20 s; outage
# starts 2 x 20 s; the outage and its relogin wait STALL_S + 100 s (the helper polls the session state 90 s);
# SETTLE_S 45 s (the 12 s death window, then the 22.9 s worst recovery measured at that window, doubled where it
# is a workload: 12 + 23 = 35, 45 with the pulls' slack); creates and lists after 2 x 45 s; rule checks 2 x 20 s;
# probe stops 2 x 20 s and pulls 2 x 30 s; helper pulls 2 x 20 s; end marks 2 x 20 s and kernel-log pulls
# 2 x 60 s; unmounts 2 x 40 s; the cold check 130 s.
# 300 + 40 + 40 + 40 + 50 + 20 + 40 + (STALL_S + 100) + 45 + 90 + 40 + 100 + 40 + 40 + 120 + 80 + 130
# = 1315 s + STALL_S (2: 1317 s, 5: 1320 s, 12: 1327 s).
#
# It loads no host disk beyond the prep's own format and mount, so it carries no host-load marker: the queue
# holds the host-load lock shared for it, and it never runs beside a loader's storm.
set -u
CONFIG=${1:-}
LABEL=${2:-}
[ -n "$CONFIG" ] && [ -n "$LABEL" ] || { echo "RESULT: INVALID usage: $0 <configuration> <label> (STALL_S, METHOD in the environment; nodes from the pool)"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: INVALID no pool nodes: run it from a lap queue with '#@pool 2' (tests/lap_queue.sh)"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
IFS=, read -r A B extra <<<"$MXFS_POOL_NODES"
[ -n "$A" ] && [ -n "$B" ] && [ -z "${extra:-}" ] || { echo "RESULT: INVALID the pool handed [$MXFS_POOL_NODES], not two nodes"; exit 2; }
AA=$(tools/mxfs_lab.sh addr "$A") && BA=$(tools/mxfs_lab.sh addr "$B") || { echo "RESULT: INVALID no address for $A or $B"; exit 2; }
STALL_S=${STALL_S:-}
case $STALL_S in ''|*[!0-9]*|0) echo "RESULT: INVALID STALL_S must be a positive whole number of seconds: '$STALL_S'"; exit 2 ;; esac
METHOD=${METHOD:-reject}
case $METHOD in reject|drop) ;; *) echo "RESULT: INVALID METHOD must be reject or drop, not '$METHOD'"; exit 2 ;; esac
ONLY=${ONLY:-}
case $ONLY in '') OUT_NODES="A B" ;; A|B) OUT_NODES=$ONLY ;; *) echo "RESULT: INVALID ONLY must be A, B or unset, not '$ONLY'"; exit 2 ;; esac
OUT_N=$(echo $OUT_NODES | wc -w)
IDLE_S=20
SETTLE_S=45
MNT=${MXFS_MNT:-/mnt/shared}
SSH=tools/mxfs_sshpass.sh
CHK=${ISR_CHK_BIN:-/src/mxfs/tools/chk_mxfs}
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/idle_session_reset/${stamp}_${LABEL}_${METHOD}${STALL_S}s_${A}-${B}"
mkdir -p "$EV" || { echo "RESULT: INVALID cannot make $EV"; exit 2; }
MARK="ISR-$stamp-$$"
KL=/root/isr_$stamp.kmsg
LATP=/root/isr_$stamp.latp
ISO=/root/isr_$stamp.iso
DIR="$MNT/isr_$stamp"
LOSS='Shutting down filesystem|P131-SELF-FENCE|P-PR-SELFFENCE|P-WITHDRAW-RELALL|P290-AUTH-CLOSED|P290-AUTH-WITHDRAW|P-SESSION-POISON|P163-WITHDRAW'
ERRS='I/O error|heartbeat write failed|P-HB-IO-ABANDON|P-PATH-UNANSWERED|P-FUA-READ-BOUND|Unit Attention|UNIT ATTENTION|hostbyte=|DID_|Sense Key|rc=-5[ ,]|rc=-110[ ,]|rc=-11[ ,]|error -5|error -110'
echo "ISR_LAP_START config=$CONFIG label=$LABEL method=$METHOD only=${ONLY:-both} stall_s=$STALL_S idle_s=$IDLE_S settle_s=$SETTLE_S A=$A B=$B modargs='${MXFS_EXTRA_MODARGS:-}' evidence=$EV $(date -u +%FT%TZ)"

rcmd() {  # <addr> <seconds> <outfile> <command>: one remote command, its capture kept
    timeout "$2" "$SSH" "$1" "$4" < /dev/null > "$3" 2>&1
}
isr() {  # <file>: the lap's own lines, never the ssh client's chatter
    grep -a '^IS[RO]_' "$1" | tr '\n' ' ' | sed 's/ $//'
}
addr_of() { if [ "$1" = A ]; then echo "$AA"; else echo "$BA"; fi; }
field() {  # <file> <line prefix> <name>: the value of name= on the first line with that prefix
    grep -a -m1 "^$2" "$1" 2>/dev/null | grep -o " $3=[^ ]*" | head -1 | cut -d= -f2
}
prepped=0
cleanup() {  # every exit after the prep: no rule left on a node the pool hands to the next lap, followers and probes stopped
    trap - EXIT
    [ "$prepped" = 1 ] || return
    local n
    for n in A B; do
        rcmd "$(addr_of $n)" 20 "$EV/cleanup_$n.txt" "iptables -S OUTPUT | grep -- '--dport 3260' | sed 's/^-A/-D/' | while read -r r; do iptables \$r; done; echo ISR_RULES_LEFT=\$(iptables -S OUTPUT | grep -c -- '--dport 3260'); touch $LATP.stop; kill \$(cat $KL.pid 2>/dev/null) 2>/dev/null; rm -f $KL.pid" &
    done
    wait
    echo "ISR_CLEANUP A: $(isr "$EV/cleanup_A.txt") B: $(isr "$EV/cleanup_B.txt")"
}
trap cleanup EXIT
invalid() {  # <why>
    echo "RESULT: INVALID label=$LABEL stall_s=$STALL_S method=$METHOD why=$1 evidence=$EV"
    exit 4
}

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1
prep_rc=$?
tail -3 "$EV/prep.log" | cut -c1-300
[ "$prep_rc" = 0 ] || { echo "RESULT: INVALID label=$LABEL stall_s=$STALL_S method=$METHOD why=prep_rc=$prep_rc evidence=$EV"; exit 3; }
prepped=1

for n in A B; do
    addr=$(addr_of $n)
    rcmd "$addr" 20 "$EV/follow_$n.txt" "rm -f $KL $KL.pid; nohup setsid sh -c 'echo \$\$ > $KL.pid; exec cat /dev/kmsg > $KL' > /dev/null 2>&1 < /dev/null & sleep 1; echo ISR_FOLLOW pid=\$(cat $KL.pid 2>/dev/null)"
    grep -aq '^ISR_FOLLOW pid=[0-9]' "$EV/follow_$n.txt" || invalid "no_follower_on_$n"
    rcmd "$addr" 20 "$EV/dev_$n.txt" "echo '$MARK' > /dev/kmsg; echo ISR_DEV=\$(findmnt -n -o SOURCE $MNT) srcversion=\$(cat /sys/module/mxfs/srcversion) sessions=\$(iscsiadm -m session 2>/dev/null | grep -c .) dead_timeout_ms=\$(cat /sys/module/mxfs/parameters/dead_timeout_ms 2>/dev/null || echo absent)"
    grep -aq '^ISR_DEV=/' "$EV/dev_$n.txt" || invalid "no_mount_on_${n}_after_prep"
done
# the lease this module derived for this attachment, in its own words: the mount's line from the followed ring, or
# from the node's journal when the mount's own lines have already pushed it out of the ring
# (the pattern is the derivation line's own shape: 'authority lease' alone also matches P-HB-BEAT-THREAD's line, which
# voided all five laps of lapq_isr1 at this step)
rcmd "$AA" 40 "$EV/lease_A.txt" "l=\$(grep -a 'authority lease [0-9]* ms, death window' $KL | tail -1); [ -n \"\$l\" ] || l=\$(timeout 30 journalctl -k -b 0 --no-pager 2>/dev/null | grep -a 'authority lease [0-9]* ms, death window' | tail -1); echo ISR_LEASE \$l | cut -c1-240"
echo "ISR_DEVICES A: $(isr "$EV/dev_A.txt" | cut -c1-360) B: $(isr "$EV/dev_B.txt" | cut -c1-360)"
SRCV=$(grep -a -o 'srcversion=[^ ]*' "$EV/dev_A.txt" | head -1 | cut -d= -f2)
SRCVB=$(grep -a -o 'srcversion=[^ ]*' "$EV/dev_B.txt" | head -1 | cut -d= -f2)
[ -n "$SRCV" ] && [ "$SRCV" = "$SRCVB" ] || invalid "modules_differ_${SRCV}_${SRCVB}"
DEV=$(grep -a -o '^ISR_DEV=[^ ]*' "$EV/dev_A.txt" | head -1 | cut -d= -f2)
# the ride bound, from the node's own lease line: the death window less the clock allowance (2 x 500 ppm, rounded
# up, as auth_window_eff_ms) less one heartbeat interval (2000 ms)
echo "ISR_LEASE A: $(isr "$EV/lease_A.txt" | cut -c1-240)"
WINDOW=$(grep -a -m1 '^ISR_LEASE' "$EV/lease_A.txt" | sed -n 's/.*death window \([0-9][0-9]*\) ms.*/\1/p')
LEASE=$(grep -a -m1 '^ISR_LEASE' "$EV/lease_A.txt" | sed -n 's/.*authority lease \([0-9][0-9]*\) ms.*/\1/p')
[ -n "$WINDOW" ] && [ -n "$LEASE" ] || invalid "no_authority_lease_line_in_${A}_kernel_log_or_journal"
RIDE_MS=$(( WINDOW - (WINDOW * 1000 + 999999) / 1000000 - 2000 ))
echo "ISR_BOUND lease_ms=$LEASE window_ms=$WINDOW ride_must_ms=$RIDE_MS (an outage measured under it must be ridden; at or over the window the authority closes by design)"

for n in A B; do
    rcmd "$(addr_of $n)" 20 "$EV/latp_start_$n.txt" "rm -f $LATP $LATP.stop; nohup setsid bash /src/mxfs/tests/lib/lun_latency_probe.sh $DEV $LATP 1 $LATP.stop 600 > /dev/null 2>&1 < /dev/null & sleep 1; head -1 $LATP"
done
rcmd "$AA" 25 "$EV/before_A.txt" "mkdir -p $DIR && timeout 20 touch $DIR/before_A; echo ISR_BEFORE touch_rc=\$?"
rcmd "$BA" 25 "$EV/before_B.txt" "timeout 20 touch $DIR/before_B; echo ISR_BEFORE touch_rc=\$? entries=\$(ls $DIR | grep -c .)"
echo "ISR_BASELINE A: $(isr "$EV/before_A.txt") B: $(isr "$EV/before_B.txt")"
grep -aq '^ISR_BEFORE touch_rc=0' "$EV/before_A.txt" && grep -aq '^ISR_BEFORE touch_rc=0' "$EV/before_B.txt" || invalid "baseline_create_failed"
sleep "$IDLE_S"

# PREINTENT_HOLD_MS (ONLY laps): arm the healthy node's one-shot hold between its read of the stalled node's record
# and the fencing intent's compare-and-write (dl_fence_preintent_hold_ms), so a stalled node whose storage returns
# inside the hold can beat first (measurement M1, the forced race)
MMR=/root/isr_$stamp.mmr
if [ -n "$ONLY" ] && [ "${MMAP_READ:-0}" = 1 ]; then
    rcmd "$(addr_of $ONLY)" 30 "$EV/mmr_start.txt" "head -c 16384 /dev/zero | tr '\000' O > $DIR/mmapf_$ONLY && sync -f $DIR && rm -f $MMR && nohup setsid sh -c 'python3 /src/mxfs/tests/withdrawn_mmap_reader.py $DIR/mmapf_$ONLY $MMR; echo READER_EXIT rc=\$? t=\$(date +%s.%N) >> $MMR' > /dev/null 2>&1 < /dev/null & sleep 2; grep -a -m1 READER_READY $MMR"
    grep -aq 'READER_READY' "$EV/mmr_start.txt" || invalid "mmap_reader_not_ready_on_$ONLY"
    echo "ISR_MMAP $ONLY: $(grep -a -m1 READER_READY "$EV/mmr_start.txt" | cut -c1-120)"
fi
HOLD_ARMED=0
if [ -n "$ONLY" ] && [ -n "${PREINTENT_HOLD_MS:-}" ]; then
    if [ "$ONLY" = A ]; then hn=B; else hn=A; fi
    rcmd "$(addr_of $hn)" 20 "$EV/hold_$hn.txt" "echo $PREINTENT_HOLD_MS > /sys/module/mxfs/parameters/dl_fence_preintent_hold_ms; echo ISR_HOLD_ARMED=\$(cat /sys/module/mxfs/parameters/dl_fence_preintent_hold_ms)"
    grep -aq "^ISR_HOLD_ARMED=$PREINTENT_HOLD_MS\$" "$EV/hold_$hn.txt" || invalid "preintent_hold_not_armed_on_$hn"
    HOLD_ARMED=$PREINTENT_HOLD_MS
    echo "ISR_HOLD $hn: $(isr "$EV/hold_$hn.txt")"
fi
# WTHREAD_HOLD_MS (ONLY laps): hold the STALLED node's withdraw thread (dbg_auth_withdraw_thread_pause_ms) from just
# before the outage, so the suspension's mapping read stop, which only that thread runs, does not run while the
# peer declares, fences and seals (the starved-thread residual of the deep-suspension review: resident PTEs have no
# fault-side check).  The hold starts at the thread's next 100 ms tick and lapses by itself.
WT_ARMED=0
if [ -n "$ONLY" ] && [ -n "${WTHREAD_HOLD_MS:-}" ]; then
    rcmd "$(addr_of $ONLY)" 20 "$EV/wthold_$ONLY.txt" "echo $WTHREAD_HOLD_MS > /sys/module/mxfs/parameters/dbg_auth_withdraw_thread_pause_ms; echo ISR_WTHOLD_ARMED=\$(cat /sys/module/mxfs/parameters/dbg_auth_withdraw_thread_pause_ms)"
    grep -aq "^ISR_WTHOLD_ARMED=$WTHREAD_HOLD_MS\$" "$EV/wthold_$ONLY.txt" || invalid "withdraw_thread_hold_not_armed_on_$ONLY"
    WT_ARMED=$WTHREAD_HOLD_MS
    echo "ISR_WTHOLD $ONLY: $(isr "$EV/wthold_$ONLY.txt")"
fi

# THE OUTAGE, on both nodes at once (ONLY: on that node alone)
for n in $OUT_NODES; do
    rcmd "$(addr_of $n)" 20 "$EV/iso_start_$n.txt" "rm -f $ISO; nohup setsid bash /src/mxfs/tests/lib/iscsi_outage.sh $METHOD $STALL_S $DEV $ISO > /dev/null 2>&1 < /dev/null & echo ISR_ISO_STARTED" &
done
wait
echo "ISR_OUTAGE_STARTED $(date -u +%FT%TZ) nodes=[$OUT_NODES] A: $(isr "$EV/iso_start_A.txt" 2>/dev/null) B: $(isr "$EV/iso_start_B.txt" 2>/dev/null)"
waited=0
done_n=0
while [ "$waited" -lt $(( STALL_S + 100 )) ]; do
    sleep 5; waited=$((waited + 5))
    done_n=0
    for n in $OUT_NODES; do
        rcmd "$(addr_of $n)" 15 "$EV/iso_$n.txt" "cat $ISO"
        grep -aq '^ISO_DONE\|^ISO_ABORT' "$EV/iso_$n.txt" && done_n=$((done_n + 1))
    done
    [ "$done_n" = "$OUT_N" ] && break
done
for n in $OUT_NODES; do echo "ISR_OUTAGE $n: $(isr "$EV/iso_$n.txt" | cut -c1-600)"; done
for n in $OUT_NODES; do grep -aq '^ISO_ABORT' "$EV/iso_$n.txt" && invalid "outage_helper_aborted_on_$n"; done
[ "$done_n" = "$OUT_N" ] || invalid "outage_helper_not_done_after_$(( STALL_S + 100 ))s"
sleep "$SETTLE_S"

for n in A B; do
    rcmd "$(addr_of $n)" 45 "$EV/after_$n.txt" "s=\$(date +%s%3N); timeout 20 touch $DIR/after_$n; t=\$?; timeout 20 ls $DIR > /dev/null; l=\$?; e=\$(date +%s%3N); echo ISR_AFTER touch_rc=\$t ls_rc=\$l ms=\$((e - s)) mounted=\$(findmnt -n -t mxfs $MNT | grep -c .) entries=\$(timeout 20 ls $DIR 2>/dev/null | grep -c .) sessions=[\$(cat /sys/class/iscsi_session/session*/state 2>/dev/null | tr '\n' ' ')]"
    echo "ISR_AFTER $n: $(isr "$EV/after_$n.txt" | cut -c1-300)"
done
for n in A B; do
    rcmd "$(addr_of $n)" 20 "$EV/rules_$n.txt" "echo ISR_RULES_LEFT=\$(iptables -S OUTPUT | grep -c -- '--dport 3260')"
done
for n in A B; do
    addr=$(addr_of $n)
    rcmd "$addr" 20 "$EV/latp_stop_$n.txt" "touch $LATP.stop"
    rcmd "$addr" 30 "$EV/latp_$n.txt" "sleep 2; cat $LATP; rm -f $LATP $LATP.stop"
    echo "ISR_LATP $n: $(tests/lib/latp_summary.sh "$EV/latp_$n.txt" 1 2>&1 | cut -c1-300)"
done
unread=""
for n in A B; do
    addr=$(addr_of $n)
    rcmd "$addr" 20 "$EV/end_$n.txt" "echo '$MARK-END' > /dev/kmsg; sleep 1; echo ISR_END_MARKED"
    rcmd "$addr" 60 "$EV/kmsg_$n.txt" "kill \$(cat $KL.pid 2>/dev/null) 2>/dev/null; awk '/$MARK\$/{f=1} f' $KL"
    grep -aq "$MARK\$" "$EV/kmsg_$n.txt" && grep -aq "$MARK-END\$" "$EV/kmsg_$n.txt" || unread="$unread $n"
done

declare -A loss closed susp resumed connerr late latemax abandon ddms ddrc usable
for n in A B; do
    k="$EV/kmsg_$n.txt"
    loss[$n]=$(grep -a -c -E "$LOSS" "$k")
    closed[$n]=$(grep -a -c 'P290-AUTH-CLOSED' "$k")
    susp[$n]=$(grep -a -c 'P290-AUTH-SUSPENDED ' "$k")
    resumed[$n]=$(grep -a -c 'P290-AUTH-RESUMED' "$k")
    connerr[$n]=$(grep -a -c 'detected conn error' "$k")
    abandon[$n]=$(grep -a -c 'P-HB-IO-ABANDON' "$k")
    late[$n]=$(grep -a -c 'P-HB-IO-LATE' "$k")
    latemax[$n]=$(grep -a 'P-HB-IO-LATE' "$k" | grep -o 'held_ms=[0-9]*' | cut -d= -f2 | sort -n | tail -1)
    # the measured outage: the held read's wall, or the rule's life plus the relogin wall when that is longer (a
    # read the initiator FAILED returns early and says nothing about how long the LUN was away); a session that
    # never logged in again within the helper's 90 s is an outage of at least that
    if [ -n "$ONLY" ] && [ "$n" != "$ONLY" ]; then
        # the healthy node of an ONLY lap: no outage made on it
        ddms[$n]=0; ddrc[$n]=none
    else
        ddms[$n]=$(field "$EV/iso_$n.txt" ISO_DD ms)
        ddrc[$n]=$(field "$EV/iso_$n.txt" ISO_DD rc)
        endms=$(field "$EV/iso_$n.txt" ISO_END ms)
        relog=$(field "$EV/iso_$n.txt" ISO_RELOGIN ms_after_end)
        case $relog in ''|*[!0-9]*) relog=90000 ;; esac
        if [ -n "${ddms[$n]}" ] && [ -n "$endms" ] && [ $(( endms + relog )) -gt "${ddms[$n]}" ]; then ddms[$n]=$(( endms + relog )); fi
    fi
    usable[$n]=0
    grep -aq '^ISR_AFTER touch_rc=0 ls_rc=0 ' "$EV/after_$n.txt" && grep -aq ' mounted=1 ' "$EV/after_$n.txt" && usable[$n]=1
    echo "ISR_KMSG $n: lines=$(grep -a -c . "$k") conn_err=${connerr[$n]} hb_abandon=${abandon[$n]} hb_late=${late[$n]} hb_late_max_ms=${latemax[$n]:-0} suspended=${susp[$n]} resumed=${resumed[$n]} closed=${closed[$n]} loss=${loss[$n]} usable=${usable[$n]} outage_dd_ms=${ddms[$n]:-none} dd_rc=${ddrc[$n]:-none}"
    grep -a -m2 -E 'detected conn error|session recovery timed out' "$k" | cut -c1-300 | sed "s/^/ISR_ISCSI $n: /"
    grep -a -m2 -E 'P290-AUTH-SUSPENDED |P290-AUTH-RESUMED' "$k" | cut -c1-400 | sed "s/^/ISR_AUTH $n: /"
    if [ "${loss[$n]}" -gt 0 ]; then
        echo "ISR_LOSS $n: total=${loss[$n]} lines, the first 6:"
        grep -a -m6 -E "$LOSS" "$k" | cut -c1-400 | sed "s/^/ISR_LOSS $n: /"
        first=$(grep -a -n -m1 -E "$LOSS" "$k" | cut -d: -f1)
        echo "ISR_ERR $n: total=$(head -n "$first" "$k" | grep -a -c -E "$ERRS") error lines before the first LOSS line (line $first), the first 8:"
        head -n "$first" "$k" | grep -a -m8 -E "$ERRS" | cut -c1-300 | sed "s/^/ISR_ERR $n: /"
    else
        echo "ISR_ERR $n: total=$(grep -a -c -E "$ERRS" "$k") error lines in the window, the first 4:"
        grep -a -m4 -E "$ERRS" "$k" | cut -c1-300 | sed "s/^/ISR_ERR $n: /"
    fi
done
left_a=$(grep -a -o '^ISR_RULES_LEFT=[0-9]*' "$EV/rules_A.txt" | cut -d= -f2)
left_b=$(grep -a -o '^ISR_RULES_LEFT=[0-9]*' "$EV/rules_B.txt" | cut -d= -f2)
echo "ISR_RULES left_A=${left_a:-unread} left_B=${left_b:-unread}"

# MMAP_READ: the reader's log, then the reader ended by its own logged pid (it holds the file open, which would
# refuse the unmount below)
if [ -n "$ONLY" ] && [ "${MMAP_READ:-0}" = 1 ]; then
    mpid=$(grep -a -m1 -o 'READER_READY t=[0-9.]* pid=[0-9]*' "$EV/mmr_start.txt" | sed 's/.*pid=//')
    rcmd "$(addr_of $ONLY)" 30 "$EV/mmr_log.txt" "cat $MMR; [ -n '$mpid' ] && kill $mpid 2>/dev/null; sleep 1; true"
    echo "ISR_MMAP_LOG $ONLY: lines=$(grep -a -c '^READER_' "$EV/mmr_log.txt") last=[$(grep -a '^READER_' "$EV/mmr_log.txt" | tail -1 | cut -c1-120)]"
fi

for n in A B; do
    rcmd "$(addr_of $n)" 40 "$EV/umount_$n.txt" "timeout 35 umount $MNT; echo ISR_UMOUNT_RC=\$?"
done
echo "ISR_UMOUNT A: $(isr "$EV/umount_A.txt") B: $(isr "$EV/umount_B.txt")"
chk_rc=none
if grep -aq '^ISR_UMOUNT_RC=0' "$EV/umount_A.txt" && grep -aq '^ISR_UMOUNT_RC=0' "$EV/umount_B.txt"; then
    rcmd "$AA" 130 "$EV/chk.txt" "timeout 120 $CHK -n $DEV; echo ISR_CHK_RC=\$?"
    chk_rc=$(grep -a -o '^ISR_CHK_RC=[0-9]*' "$EV/chk.txt" | cut -d= -f2)
    echo "ISR_CHK $DEV on A rc=${chk_rc:-none} $(grep -a 'ERROR\|clean\|NOT REPLAYED' "$EV/chk.txt" | head -2 | tr '\n' ' ' | cut -c1-240)"
fi

FIELDS="label=$LABEL stall_s=$STALL_S method=$METHOD srcversion=$SRCV lease_ms=$LEASE window_ms=$WINDOW ride_must_ms=$RIDE_MS outage_dd_ms=${ddms[A]:-none}/${ddms[B]:-none} dd_rc=${ddrc[A]:-none}/${ddrc[B]:-none} conn_err=${connerr[A]}/${connerr[B]} hb_late_max_ms=${latemax[A]:-0}/${latemax[B]:-0} suspended=${susp[A]}/${susp[B]} resumed=${resumed[A]}/${resumed[B]} closed=${closed[A]}/${closed[B]} loss=${loss[A]}/${loss[B]} usable=${usable[A]}/${usable[B]} chk_rc=${chk_rc:-none} evidence=$EV"
[ -z "$unread" ] || { echo "RESULT: INVALID why=kernel_log_without_both_marks:${unread// /_} $FIELDS"; exit 4; }
[ "${left_a:-1}" = 0 ] && [ "${left_b:-1}" = 0 ] || { echo "RESULT: INVALID why=outage_rule_left_on_a_node $FIELDS"; exit 4; }
[ -n "${ddms[A]:-}" ] && [ -n "${ddms[B]:-}" ] || { echo "RESULT: INVALID why=no_measured_outage $FIELDS"; exit 4; }
if [ "$METHOD" = reject ]; then
    for n in $OUT_NODES; do
        [ "${connerr[$n]}" = 0 ] && { echo "RESULT: VACUOUS why=no_connection_error_on_$n $FIELDS"; exit 4; }
    done
fi
if [ -n "$ONLY" ]; then
    # the asymmetric outage's own grade (see ONLY in the header)
    if [ "$ONLY" = A ]; then H=B; else H=A; fi
    S=$ONLY
    # readmissions after the suspension passed revalidate_by: any RESUMED line after a DEEP-SUSPENDED one (a build
    # whose readmission log keyed on the bound alone printed the plain RESUMED line there)
    deep_res=$(awk '/P290-AUTH-DEEP-SUSPENDED/{d=1} d && /P290-AUTH-(DEEP-)?RESUMED/{n++} END{print n+0}' "$EV/kmsg_$S.txt")
    # a completed fence: this node's own certificate (P236-FENCE-CERTIFIED; P238-FENCE-DONE prints only when another
    # prover had already certified the victim, which lapq_deep2 line 2 showed is not the two-node case)
    fdone=$(grep -a -c -E 'P236-FENCE-CERTIFIED|P238-FENCE-DONE' "$EV/kmsg_$H.txt")
    abandoned=$(grep -a -c 'P238-FENCE-DEATH-ABANDONED' "$EV/kmsg_$H.txt")
    if [ "${loss[$S]}" = 0 ] && [ "${usable[$S]}" = 1 ]; then outcome=resumed
    elif [ "$fdone" -gt 0 ]; then outcome=fenced
    else outcome=neither; fi
    held=$(grep -a -c 'P236-FENCE-PREINTENT-HOLD ' "$EV/kmsg_$H.txt")
    alive=$(grep -a -c 'P236-FENCE-VICTIM-ALIVE' "$EV/kmsg_$H.txt")
    MF=""
    why=""
    if [ "${MMAP_READ:-0}" = 1 ]; then
        rcmd "$(addr_of $H)" 20 "$EV/clock_$H.txt" "echo ISR_CLOCK wall_ms=\$(date +%s%3N) up=\$(cut -d' ' -f1 /proc/uptime)"
        # the last load the reader saw served: its last BEAT or CHANGE line's wall time
        mlast=$(grep -a -E '^READER_(READY|BEAT|CHANGE) ' "$EV/mmr_log.txt" | tail -1 | sed -n 's/.* t=\([0-9.]*\).*/\1/p' | awk '{printf "%d", $1 * 1000}')
        mexit=$(grep -a -o 'READER_EXIT rc=[0-9]*' "$EV/mmr_log.txt" | cut -d= -f2)
        cw=$(field "$EV/clock_$H.txt" ISR_CLOCK wall_ms)
        cu=$(field "$EV/clock_$H.txt" ISR_CLOCK up)
        fus=$(grep -a -m1 'P-PR-FENCE preempt-and-aborted' "$EV/kmsg_$H.txt" | cut -d, -f3)
        fms=""
        if [ -n "$fus" ] && [ -n "$cw" ] && [ -n "$cu" ]; then
            fms=$(awk -v w="$cw" -v u="$cu" -v f="$fus" 'BEGIN{printf "%d", w - u * 1000 + f / 1000}')
        fi
        margin=none
        [ -n "$fms" ] && [ -n "$mlast" ] && margin=$(( fms - mlast ))
        # the peer's seal (P236-FENCE-SEALED), after which its replay and grant release may change what the stalled
        # node's mappings show: the hazard's own boundary (the PREEMPT above is the earlier, stricter one)
        sus=$(grep -a -m1 'P236-FENCE-SEALED' "$EV/kmsg_$H.txt" | cut -d, -f3)
        sms=""
        if [ -n "$sus" ] && [ -n "$cw" ] && [ -n "$cu" ]; then
            sms=$(awk -v w="$cw" -v u="$cu" -v f="$sus" 'BEGIN{printf "%d", w - u * 1000 + f / 1000}')
        fi
        smargin=none
        [ -n "$sms" ] && [ -n "$mlast" ] && smargin=$(( sms - mlast ))
        wtpause=$(grep -a -c 'P-DBG-AUTH-WITHDRAW-THREAD-PAUSE ' "$EV/kmsg_$S.txt")
        rsruns=$(grep -a -c -E 'P-SUSPEND-READSTOP|P-WITHDRAW-READSTOP' "$EV/kmsg_$S.txt")
        MF="mmap_last_ms=${mlast:-none} mmap_exit=${mexit:-alive} fence_ms=${fms:-none} mmap_margin_ms=$margin seal_ms=${sms:-none} mmap_seal_margin_ms=$smargin wthread_hold_ms=$WT_ARMED wthread_paused_$S=$wtpause readstop_lines_$S=$rsruns "
        [ "$WT_ARMED" = 0 ] || [ "$wtpause" -gt 0 ] || why="${why}withdraw_thread_hold_never_fired,"
        if [ "$outcome" = fenced ] && [ -n "$sms" ] && [ -n "$mlast" ] && [ "$mlast" -ge "$sms" ]; then
            why="${why}mmap_load_served_after_the_peers_seal,"
        fi
        [ -n "$mlast" ] || why="${why}mmap_reader_log_unread,"
        if [ "$outcome" = fenced ]; then
            [ -n "$fms" ] || why="${why}fence_time_unread,"
            [ -n "$fms" ] && [ -n "$mlast" ] && [ "$mlast" -ge "$fms" ] && why="${why}mmap_load_served_after_the_peers_preempt,"
        elif [ "$outcome" = resumed ] && [ -n "$mexit" ]; then
            why="${why}mmap_reader_died_on_a_resumed_node_rc_${mexit},"
        fi
    fi
    OF="only=$S healthy=$H outcome=$outcome deep_resumed_$S=$deep_res fence_done_$H=$fdone death_abandoned_$H=$abandoned victim_alive_$H=$alive preintent_hold_ms=$HOLD_ARMED hold_fired_$H=$held ${MF}$FIELDS"
    [ "${loss[$H]}" = 0 ] || why="${why}healthy_node_loss,"
    [ "${usable[$H]}" = 1 ] || why="${why}healthy_node_unusable,"
    [ "$outcome" != neither ] || why="${why}stalled_node_neither_resumed_nor_fenced,"
    [ "$deep_res" -gt 0 ] && [ "$fdone" -gt 0 ] && why="${why}stalled_node_resumed_and_fenced,"
    [ "$chk_rc" = 0 ] || why="${why}chk_rc_${chk_rc:-none},"
    if [ -n "$why" ]; then echo "RESULT: FAIL why=${why%,} $OF"; exit 1; fi
    echo "RESULT: PASS $OF"
    exit 0
fi
bad_under=0; bad_over=0
for n in A B; do
    if [ "${loss[$n]}" -gt 0 ] || [ "${usable[$n]}" = 0 ]; then
        if [ "${ddms[$n]}" -lt "$RIDE_MS" ]; then bad_under=$((bad_under + 1)); else bad_over=$((bad_over + 1)); fi
    fi
done
if [ "$bad_under" -gt 0 ]; then
    echo "RESULT: FAIL why=${bad_under}_node(s)_lost_or_unusable_with_an_outage_under_the_ride_bound $FIELDS"; exit 1
fi
if [ "$bad_over" -gt 0 ]; then
    echo "RESULT: PAST-LEASE why=${bad_over}_node(s)_lost_or_unusable_with_an_outage_at_or_over_the_ride_bound $FIELDS"; exit 0
fi
if [ "$chk_rc" != 0 ]; then
    echo "RESULT: FAIL why=no_loss_but_chk_rc_${chk_rc:-none} $FIELDS"; exit 1
fi
echo "RESULT: PASS $FIELDS"
exit 0
