#!/bin/bash
# tests/tauth_ticket_census_lap.sh <label> <control|fix|default> -- after a lap on a LUN of blocks larger than 512
# bytes: did a ledger commit start the ticket protocol there, was it refused, and did it leave a commit ticket on the
# platter?  (D-TAUTH-4K-TICKET-FALLBACK-LEAVES-A-LIVE-TICKET-ON-A-ZERO-TAIL-SPARE)
#
# WHY A LAP OF ITS OWN.  The board rows grade a mount and a workload.  On such a LUN with the one-swap page commit
# unavailable (caw_span=0) no ledger page can be committed with either setting of tauth_page_ticket_refuse, so the
# rows cannot tell the two apart: what differs is what the attempt left behind.  With the switch at 0 the ticket swap
# lands on a spare copy whose bytes past the first sector are zero, the body write of sectors 1..7 is refused
# (P-TAUTH-WRITE-FAIL rc=-22), and the ticket stays; with it at 1 nothing is issued (P-TAUTH-TICKET-REFUSED).  Only
# a read of the platter says which, and no row reads it.
#
# WHAT IT READS, and changes nothing:
#   every pool node (in parallel, each its own capture and exit code; a node that does not answer is recorded and
#   left out, because a death row leaves its victim powered off):
#     the module's switches and counters (caw_span, caw_span_n, tauth_page_swap_batch, tauth_page_ticket_refuse,
#     tauth_page_ticket_refused_n, tauth_page_ticket_entered_n; counted since the module was last loaded, absent
#     when it is not loaded), and the count of each tag in the node's kernel log: /root/dmesg.stream when the prep
#     left one (every line since the prep, tests/setup/prep_node.sh), else dmesg.  The log lines are capped by the
#     module (ENTERED the first 10, REFUSED the first 40 and each 1000th, MISCOMPARE and BUSY the first 40 a load), so
#     a tag count is "at least"; the counters are exact for the last load.
#   the first node that answered: tools/tauth_page_auth.py <dev> --tickets, read O_DIRECT from the pool's LUN
#     (tests/lib/rig.sh mxfs_dev_resolve: the live mount's device, else the LUN the pool bound to these nodes), one
#     TICKET line per page copy whose first sector is a commit ticket and a TICKETS summary by writer.  On this LUN
#     the one-swap commit writes no ticket, so every ticket found is one a commit abandoned.
#
# RESULT, one line (lap_queue.sh keeps it), by the arm named:
#   control  PASS     the fallback was entered (counter or tag >= 1) and >= 1 ticket is on the platter: EXPOSED
#            VACUOUS  the fallback was never entered, or it was and left no ticket: nothing was exposed
#   fix      PASS     >= 1 commit refused (counter or tag), and tickets 0, entered 0, P-TAUTH-WRITE-FAIL rc=-22 0,
#                     P-TAUTH-TICKET-MISCOMPARE 0, P-TAUTH-TICKET-BUSY 0
#            VACUOUS  no commit reached the refusal
#            FAIL     otherwise, naming what was found
#   default  PASS     tickets 0, entered 0, refused 0, rc=-22 write failures 0, miscompares 0, busy 0
#            FAIL     otherwise (a refusal here means a commit found no one-swap commit on the shipped path)
#   ABORT    no node answered, the device could not be established, or the census did not finish
#
# Bound (derived): the node reads 30 s (in parallel; tests/node_kmsg_keep.sh's bound for a whole dmesg from the same
# nodes, and these are twelve greps of that log) + the device 65 s (mxfs_dev_resolve's own bounds: the mount table
# 20, the by-id link 20, the identity 25) + the census 50 s (tests/pool_volume_check.sh's census: the tool's 40 s for
# the same read of both copies of every page, and the ssh) = 145 s.  It takes the host-load lock as any measuring lap
# does (no marker here): the platter read is bounded, and what it reads waits (the tickets are on the LUN, the log in
# the node's stream file).
#
# Usage (a line of a '#@pool' lap queue):  145 tests/tauth_ticket_census_lap.sh <label> <control|fix|default> < /dev/null
# Exit: 0 PASS, 1 FAIL, 2 ABORT, 3 VACUOUS.
set -u
LABEL=${1:?label}
ARM=${2:?arm: control, fix or default}
case $ARM in control|fix|default) ;; *) echo "RESULT: ABORT label=$LABEL arm=$ARM is not control, fix or default"; exit 2 ;; esac
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: ABORT label=$LABEL no pool nodes: run it from a lap queue with '#@pool' (tests/lap_queue.sh)"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_ticketcensus_$LABEL
mkdir -p "$OUT" || exit 2
. tests/lib/rig.sh
IFS=, read -r -a NODES <<<"$MXFS_POOL_NODES"
[ "${#NODES[@]}" -ge 1 ] && [ -n "${NODES[0]}" ] || { echo "RESULT: ABORT label=$LABEL the pool handed no node ($MXFS_POOL_NODES)"; exit 2; }
echo "TICKETCENSUS start $(date -u +%FT%TZ) label=$LABEL arm=$ARM pool=$MXFS_POOL_NODES out=$OUT"

# One read of a node.  Runs on the node; no single quote in it but awk's.
nodecmd=$(cat <<'EOF'
P=/sys/module/mxfs/parameters
if [ -d /sys/module/mxfs ]; then
    echo "MODULE loaded srcversion=$(cat /sys/module/mxfs/srcversion 2>/dev/null)"
    for k in caw_span caw_span_n tauth_page_swap_batch tauth_page_ticket_refuse tauth_page_ticket_refused_n tauth_page_ticket_entered_n; do
        echo "PARAM $k=$(cat $P/$k 2>/dev/null || echo absent)"
    done
else
    echo "MODULE absent"
fi
echo "MOUNTS=$(awk '$3=="mxfs"' /proc/mounts | wc -l)"
klog() { if [ -s /root/dmesg.stream ]; then cat /root/dmesg.stream; else dmesg; fi; }
echo "KLOG source=$([ -s /root/dmesg.stream ] && echo stream || echo dmesg) lines=$(klog | wc -l)"
for t in P-TAUTH-TICKET-ENTERED P-TAUTH-TICKET-REFUSED P-TAUTH-TICKET-MISCOMPARE P-TAUTH-TICKET-BUSY P-TAUTH-TICKET-TAKEOVER P-TAUTH-WRITE-FAIL P-TAUTH-POISON P-TAUTH-FAILSTOP P-TAUTH-SPAN-UNSUPPORTED P-CAW-SPAN-REFUSED P-LBS-REFUSED; do
    echo "TAG $t=$(klog | grep -ac -- "$t")"
done
echo "TAG WRITE-FAIL-RC22=$(klog | grep -a -- P-TAUTH-WRITE-FAIL | grep -ac -- "rc=-22")"
klog | grep -a -- "P-TAUTH-TICKET-\|P-TAUTH-WRITE-FAIL\|P-TAUTH-FAILSTOP\|P-LBS-REFUSED" | cut -c1-300 | head -12 | sed "s/^/LINE /"
echo NODE-DONE
EOF
)
for n in "${NODES[@]}"; do
    ( rsx 30 "$n" "$nodecmd" > "$OUT/node_$n.txt"; echo $? > "$OUT/node_$n.rc" ) &
done
wait
ANS=()
for n in "${NODES[@]}"; do
    rc=$(cat "$OUT/node_$n.rc" 2>/dev/null)
    if [ "${rc:-1}" = 0 ] && grep -qa '^NODE-DONE$' "$OUT/node_$n.txt"; then
        ANS+=("$n")
        echo "  $n: $(grep -a '^MODULE \|^PARAM \|^MOUNTS=\|^KLOG ' "$OUT/node_$n.txt" | tr '\n' ' ')"
        echo "  $n: $(grep -a '^TAG ' "$OUT/node_$n.txt" | sed 's/^TAG //' | tr '\n' ' ')"
        grep -a '^LINE ' "$OUT/node_$n.txt" | sed "s/^LINE /  $n| /"
    else
        echo "  $n: NO ANSWER rc=${rc:-none} (left out; $OUT/node_$n.txt)"
    fi
done
[ "${#ANS[@]}" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM no pool node answered: nothing was read evidence=$OUT"; exit 2; }

# sum_of <line prefix> <name>: the named value summed over the nodes that answered (a value that is not a number,
# such as a parameter of a module that is not loaded, adds nothing)
sum_of() {
    local kind=$1 name=$2 n v s=0
    for n in "${ANS[@]}"; do
        v=$(sed -n "s/^$kind $name=\([0-9][0-9]*\)$/\1/p" "$OUT/node_$n.txt" | head -1)
        s=$((s + ${v:-0}))
    done
    echo "$s"
}
entered_ctr=$(sum_of PARAM tauth_page_ticket_entered_n)
refused_ctr=$(sum_of PARAM tauth_page_ticket_refused_n)
entered_tag=$(sum_of TAG P-TAUTH-TICKET-ENTERED)
refused_tag=$(sum_of TAG P-TAUTH-TICKET-REFUSED)
mis=$(sum_of TAG P-TAUTH-TICKET-MISCOMPARE)
busy=$(sum_of TAG P-TAUTH-TICKET-BUSY)
takeover=$(sum_of TAG P-TAUTH-TICKET-TAKEOVER)
wfail=$(sum_of TAG P-TAUTH-WRITE-FAIL)
wfail22=$(sum_of TAG WRITE-FAIL-RC22)
poison=$(sum_of TAG P-TAUTH-POISON)
failstop=$(sum_of TAG P-TAUTH-FAILSTOP)
lbs=$(sum_of TAG P-LBS-REFUSED)
entered=$(( entered_ctr > entered_tag ? entered_ctr : entered_tag ))
refused=$(( refused_ctr > refused_tag ? refused_ctr : refused_tag ))

# the platter, from the first node that answered
A=${ANS[0]}
mxfs_dev_resolve "$A"
DEV=$MXFS_DEV_RESOLVED
measure "$A" 50 "$OUT/tickets_$A.txt" '^TICKETS copies=[0-9]+ ' "the ledger's ticket census of $DEV on $A" \
    "[ -r /src/mxfs/tools/tauth_page_auth.py ] || { echo 'no /src/mxfs/tools/tauth_page_auth.py on this node' >&2; exit 3; }; timeout 40 python3 /src/mxfs/tools/tauth_page_auth.py $DEV --tickets"
grep -a '^region \|^pages=' "$OUT/tickets_$A.txt" | sed 's/^/  /'
grep -a '^TICKET ' "$OUT/tickets_$A.txt" | head -20 | sed 's/^/  /'
tline=$(grep -a '^TICKETS copies=' "$OUT/tickets_$A.txt" | tail -1)
echo "  $tline"
tickets=$(printf '%s\n' "$tline" | sed -n 's/^TICKETS copies=\([0-9][0-9]*\) .*/\1/p')
[ -n "$tickets" ] || { echo "RESULT: ABORT label=$LABEL arm=$ARM the census printed no ticket count evidence=$OUT"; exit 2; }

facts="arm=$ARM nodes=${#ANS[@]}/${#NODES[@]} entered=$entered(ctr=$entered_ctr,tag=$entered_tag) refused=$refused(ctr=$refused_ctr,tag=$refused_tag) tickets=$tickets ${tline#TICKETS copies=* } write_fail=$wfail write_fail_rc22=$wfail22 miscompare=$mis busy=$busy takeover=$takeover poison=$poison failstop=$failstop lbs_refused=$lbs dev=$DEV"
case $ARM in
control)
    if [ "$entered" -ge 1 ] && [ "$tickets" -ge 1 ]; then
        echo "RESULT: PASS label=$LABEL EXPOSED the ticket protocol ran on this LUN and left $tickets ticket(s) on the platter $facts evidence=$OUT"; exit 0
    fi
    if [ "$entered" -lt 1 ]; then why="no commit entered the ticket protocol"; else why="the ticket protocol was entered and left no ticket"; fi
    echo "RESULT: VACUOUS label=$LABEL $why: nothing was exposed $facts evidence=$OUT"; exit 3 ;;
fix)
    if [ "$refused" -lt 1 ]; then
        echo "RESULT: VACUOUS label=$LABEL no commit reached the refusal $facts evidence=$OUT"; exit 3
    fi
    bad=""
    [ "$tickets" = 0 ] || bad="$bad tickets=$tickets"
    [ "$entered" = 0 ] || bad="$bad entered=$entered"
    [ "$wfail22" = 0 ] || bad="$bad write_fail_rc22=$wfail22"
    [ "$mis" = 0 ] || bad="$bad miscompare=$mis"
    [ "$busy" = 0 ] || bad="$bad busy=$busy"
    if [ -z "$bad" ]; then
        echo "RESULT: PASS label=$LABEL $refused commit(s) refused before the ticket protocol, no ticket on the platter $facts evidence=$OUT"; exit 0
    fi
    echo "RESULT: FAIL label=$LABEL found:$bad $facts evidence=$OUT"; exit 1 ;;
default)
    bad=""
    [ "$tickets" = 0 ] || bad="$bad tickets=$tickets"
    [ "$entered" = 0 ] || bad="$bad entered=$entered"
    [ "$refused" = 0 ] || bad="$bad refused=$refused"
    [ "$wfail22" = 0 ] || bad="$bad write_fail_rc22=$wfail22"
    [ "$mis" = 0 ] || bad="$bad miscompare=$mis"
    [ "$busy" = 0 ] || bad="$bad busy=$busy"
    if [ -z "$bad" ]; then
        echo "RESULT: PASS label=$LABEL no commit left the one-swap path and no ticket is on the platter $facts evidence=$OUT"; exit 0
    fi
    echo "RESULT: FAIL label=$LABEL found:$bad $facts evidence=$OUT"; exit 1 ;;
esac
