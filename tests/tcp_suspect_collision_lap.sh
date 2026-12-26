#!/bin/bash
# tests/tcp_suspect_collision_lap.sh <exact 0|1> <configuration> <group>
#   <group> is 'pool' from a lap queue that took its nodes with '#@pool <n>' (below)
#
# The reproducer of D-TCP-SUSPECT-TABLE-INDEXED-BY-NODE-ID-MOD-64-DROPS-A-COLLIDING-PEERS-DEATH.
# The TCP death grace keeps its suspect peers in a 64-entry table; with tcp_suspect_exact=0 an
# entry is node_id % 64, so while one peer is suspect a second peer on the same index that drops
# out is never armed (P-TCP-SUSPECT-ARM-DROPPED) and its TCP death is never declared; with 1 an
# entry is found by the peer's id (dlm/v5_mount.c v5_tcp_suspect_entry).  Node ids are random, so
# the lap makes the collision certain: node_id_override (0644, read at the mount) pins
#   A = the group's 1st node to id 1000 and B = its 2nd to id 1064 (both 40 mod 64),
# each by an unmount and a mount of the same device; C, the 3rd, is the observer.  Then C cuts
# all traffic to and from A and B (iptables, as tests/net_partition_sustained.sh cuts a lock
# network); the disks stay reachable, so every disk heartbeat stays live and only C's TCP path
# decides.  With 4 or more nodes C's live membership stays above one, so each declaration takes
# v5_tcp_declare_dead's logged branch (P-TCPDEATH-DEFERRED node=<id>: retired, nothing fenced).
# The lap needs 5 or more: at 4, once the fix arms both A and B, C counts 2 of 4 live and
# withdraws as a minority (v5_tcp_minority_check, P-TCP-MINORITY-WITHDRAW), which is correct and
# would make the fix arm look like a shutdown (pre-grade review, 2026-11-14).  The control's
# dropped arm also hides that withdraw at 4 nodes: a second consequence of the defect.
# C's kernel log from the cut is graded:
#   TSC <arm> drops=<P-TCP-SUSPECT-ARM-DROPPED lines> deferred_A=<'TCP peer 1000 disconnected'>
#       deferred_B=<...1064...> declared_A=<P-TCPDEATH-DEFERRED node=1000> declared_B=<...1064>
#       first_disc_s= last_decl_s= (seconds from the cut)
#   VERDICT: EXPOSED (exact=0: drops >= 1 and exactly one of A, B declared -- the defect on
#   this build), FIXED (exact=1: drops = 0 and both declared), and otherwise NOT-EXPOSED or
#   NOT-FIXED with the counts; INVALID when the knob, the pins or the cut did not take.
# Then A and B are destroyed (C's and the 4th node's disk heartbeats recover them), C's cut is
# removed and A and B are started again for the next prep.  Evidence:
# /mxfs/evidence/tcp_suspect_collision/<stamp>_x<arm>_<config>_<group>/.
# Exit: 0 EXPOSED or FIXED; 1 NOT-EXPOSED / NOT-FIXED; 3 prep failed; 4 INVALID; 2 usage.
#
# Bound for a lap queue line (derived): prep 300 s (run.sh prep_cluster's budget) + knobs 20 s +
# two pinned remounts (umount 55 s + mount 60 s each: a joiner's mount takes ~5 s, the floor of
# D-MOUNT-HAS-A-FIXED-FIVE-SECOND-FLOOR-ON-ANY-LUN, 60 s is a hang) 230 s + C seeing both
# pinned ids 30 s + the cut 20 s + the wait for the declarations 80 s (TCP drops an idle
# connection in 19.2-25 s, pal/linux/kern.c's keepalive and user timeout, + the 40 s grace + the
# checker's pass and 10 s of margin) + the log pull 20 s + clean-up (destroy 60 s, both at once
# through tools/node_power.sh; heal 20 s; two starts 2 x 60 s and the ssh wait 180 s) = 1160 s.
# The ssh wait's 180 s is the probe's ceiling, not the boot: a lab VM's sshd listens ~3 s after
# its kernel starts (test2's journal, 2026-11-14).
set -u
ARM=${1:-}
CONFIG=${2:-}
GROUP=${3:-}
case $ARM in 0|1) ;; *) echo "TSC_FAIL usage: $0 <exact 0|1> <configuration> <group>"; exit 2 ;; esac
[ -n "$CONFIG" ] && [ -n "$GROUP" ] || { echo "TSC_FAIL usage: $0 <exact 0|1> <configuration> <group>"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
# <group> 'pool': the nodes a lap queue took from the VM pool for its life ('#@pool <n>',
# tests/lap_queue.sh), handed over in MXFS_POOL_NODES in the order A, B, C, ...; run.sh runs
# --pool on them.  A named rig group is the old form, kept so an old queue line still parses.
if [ "$GROUP" = pool ]; then
    [ -n "${MXFS_POOL_NODES:-}" ] || { echo "TSC_FAIL group pool: no pool nodes (run it from a lap queue with '#@pool <n>')"; exit 2; }
    nodes=$(tr ',' ' ' <<<"$MXFS_POOL_NODES")
    RUNSEL=(--pool)
else
    nodes=$(tools/mxfs_lab.sh group "$GROUP") || { echo "TSC_FAIL group $GROUP has no nodes"; exit 2; }
    RUNSEL=(--group "$GROUP")
fi
set -- $nodes
[ $# -ge 5 ] || { echo "TSC_FAIL group $GROUP has $# nodes; the lap needs 5 or more (at 4 the observer is a minority once both pinned peers are suspect, and withdraws by design)"; exit 2; }
A=$1; B=$2; C=$3
AIP=$(tools/mxfs_lab.sh addr "$A"); BIP=$(tools/mxfs_lab.sh addr "$B"); CIP=$(tools/mxfs_lab.sh addr "$C")
ID_A=1000; ID_B=1064
MNT=${MXFS_MNT:-/mnt/shared}
P=/sys/module/mxfs/parameters
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/tcp_suspect_collision/${stamp}_x${ARM}_${CONFIG//\//-}_${GROUP}"
mkdir -p "$EV" || { echo "TSC_FAIL cannot make $EV"; exit 2; }
on() { timeout "$1" tools/mxfs_sshpass.sh "$2" "$3" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'; return "${PIPESTATUS[0]}"; }
say() { echo "[$(date -u +%T)] $*" | tee -a "$EV/summary.txt"; }
say "TSC_LAP_START exact=$ARM config=$CONFIG group=$GROUP A=$A($AIP) id=$ID_A B=$B($BIP) id=$ID_B observer C=$C($CIP) evidence=$EV"
lap_end() {
    say "TSC_LAP exact=$ARM config=$CONFIG group=$GROUP verdict=$1 ${2:-} evidence=$EV $(date -u +%FT%TZ)"
}
cleanup() {
    # A and B go down hard (the survivors' disk heartbeats recover them), then C's cut is removed
    # and both come back up for the next prep; each step bounded and recorded
    # through tools/node_power.sh, the pool's own power path (it also reaches a
    # node libvirt does not host), then each node's ssh answered with a token
    timeout 60 tools/node_power.sh destroy "$A" > "$EV/destroy_$A.out" 2>&1 &
    timeout 60 tools/node_power.sh destroy "$B" > "$EV/destroy_$B.out" 2>&1 &
    wait
    on 20 "$CIP" "iptables -D INPUT -s $AIP -j DROP; iptables -D OUTPUT -d $AIP -j DROP; iptables -D INPUT -s $BIP -j DROP; iptables -D OUTPUT -d $BIP -j DROP; echo HEAL_OK" > "$EV/heal.out"
    local n t0 up=""
    for n in "$A" "$B"; do timeout 60 tools/node_power.sh start "$n" >> "$EV/power_up.out" 2>&1; done
    t0=$(date +%s)
    for n in "$A" "$B"; do
        while [ $(( $(date +%s) - t0 )) -lt 180 ]; do
            on 10 "$n" "echo NODE_UP" | grep -q NODE_UP && { up="$up $n@$(( $(date +%s) - t0 ))s"; break; }
            sleep 5
        done
    done
    say "CLEANUP destroy=[$(cat "$EV/destroy_$A.out" "$EV/destroy_$B.out" | tr '\n' ' ')] heal=$(grep -c HEAL_OK "$EV/heal.out") up=[${up# }]"
}

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" "${RUNSEL[@]}" prep_cluster < /dev/null > "$EV/prep.log" 2>&1
prep_rc=$?
if [ "$prep_rc" != 0 ]; then
    # the error block itself (lapq_tsc1's PREP-FAILED laps carried only the rc)
    lap_end PREP-FAILED "prep_rc=$prep_rc why=[$(grep -a -E -A6 'FAIL|ERROR' "$EV/prep.log" | tail -12 | tr '\n' ' ')]"
    exit 3
fi

# the switch on every node, read back with the build it is set on
bad=0
for n in $nodes; do
    a=$(tools/mxfs_lab.sh addr "$n")
    r=$(on 20 "$a" "echo $ARM > $P/tcp_suspect_exact && echo exact=\$(cat $P/tcp_suspect_exact) srcversion=\$(cat /sys/module/mxfs/srcversion)" | tail -1)
    say "KNOB $n $r"
    case $r in "exact=$ARM srcversion="?*) ;; *) bad=1 ;; esac
done
[ "$bad" = 0 ] || { lap_end INVALID "why=knob"; cleanup; exit 4; }

# the pins: each node unmounted and mounted again on the same device with its id overridden
for pair in "$A:$ID_A:$AIP" "$B:$ID_B:$BIP"; do
    n=${pair%%:*}; rest=${pair#*:}; id=${rest%%:*}; a=${rest#*:}
    # the remount carries the options the prep mounted with: a TCP mount names its
    # lock manager and peers in them, and a bare 'mount -t mxfs' is not that mount
    r=$(on 130 "$a" "d=\$(findmnt -n -o SOURCE $MNT); o=\$(awk '\$2==\"$MNT\" && \$3==\"mxfs\" {print \$4}' /proc/mounts); echo dev=\$d opts=\$o; t0=\$(date +%s%N); timeout 55 umount $MNT; echo umount_rc=\$?; echo $id > $P/node_id_override; timeout 60 mount -t mxfs -o \$o \$d $MNT; echo mount_rc=\$?; echo 0 > $P/node_id_override; echo wall_ms=\$(( (\$(date +%s%N) - t0) / 1000000 ))")
    say "PIN $n id=$id $(echo "$r" | tr '\n' ' ')"
    echo "$r" | grep -q '^umount_rc=0$' && echo "$r" | grep -q '^mount_rc=0$' || bad=1
done
[ "$bad" = 0 ] || { lap_end INVALID "why=pin"; cleanup; exit 4; }

# C must know both pinned identities before the cut
seen=no
for i in $(seq 1 10); do
    on 15 "$CIP" "dmesg | grep -q 'TCP peer $ID_A connected' && dmesg | grep -q 'TCP peer $ID_B connected' && echo BOTH" | grep -q BOTH && { seen=yes; break; }
    sleep 2
done
say "SEEN observer=$C both_pinned_ids_connected=$seen"
[ "$seen" = yes ] || { lap_end INVALID "why=observer-never-saw-both-pinned-ids"; cleanup; exit 4; }

MARK="TSC-MARK-$stamp"
on 10 "$CIP" "echo '$MARK' > /dev/kmsg" > /dev/null
r=$(on 20 "$CIP" "iptables -I INPUT -s $AIP -j DROP && iptables -I OUTPUT -d $AIP -j DROP && iptables -I INPUT -s $BIP -j DROP && iptables -I OUTPUT -d $BIP -j DROP && echo CUT_OK")
tcut=$(date +%s)
say "CUT observer=$C from $A,$B: $(echo "$r" | grep -c CUT_OK)"
echo "$r" | grep -q CUT_OK || { lap_end INVALID "why=cut"; cleanup; exit 4; }

# the declarations as C logs them; stop as soon as both are in, or at the bound
log="$EV/kmsg_$C.txt"
while [ $(( $(date +%s) - tcut )) -lt 80 ]; do
    on 20 "$CIP" "dmesg" | awk -v m="$MARK" 'index($0, m) {keep = 1} keep' > "$log"
    grep -q "P-TCPDEATH-DEFERRED node=$ID_A " "$log" && grep -q "P-TCPDEATH-DEFERRED node=$ID_B " "$log" && break
    sleep 5
done
on 20 "$CIP" "dmesg" | awk -v m="$MARK" 'index($0, m) {keep = 1} keep' > "$log"
waited=$(( $(date +%s) - tcut ))

drops=$(grep -c 'P-TCP-SUSPECT-ARM-DROPPED' "$log")
dA=$(grep -c "TCP peer $ID_A disconnected -- deferring death" "$log")
dB=$(grep -c "TCP peer $ID_B disconnected -- deferring death" "$log")
xA=$(grep -c "P-TCPDEATH-DEFERRED node=$ID_A " "$log")
xB=$(grep -c "P-TCPDEATH-DEFERRED node=$ID_B " "$log")
t0=$(awk -v m="$MARK" 'index($0, m) {match($0, /^\[ *[0-9.]+\]/); print substr($0, 2, RLENGTH - 2) + 0; exit}' "$log")
fd=$(awk -v t0="${t0:-0}" '/disconnected -- deferring death/ {match($0, /^\[ *[0-9.]+\]/); printf "%.1f", substr($0, 2, RLENGTH - 2) - t0; exit}' "$log")
ld=$(awk -v t0="${t0:-0}" '/P-TCPDEATH-DEFERRED/ {match($0, /^\[ *[0-9.]+\]/); v = substr($0, 2, RLENGTH - 2) - t0} END {if (v != "") printf "%.1f", v}' "$log")
dec=$(( (xA > 0) + (xB > 0) ))
# C's own state: with both A and B suspect, C's live count is n - 2; at 4 nodes
# that is not a majority and the fix arm's correct arming of both makes C
# withdraw as a minority (P-TCP-MINORITY-WITHDRAW, ~6 s after the second arm:
# v5_tcp_minority_check), which is the design, not this defect.  Run at 5 or
# more nodes, where C keeps its majority; a withdraw or a bad line there is a
# finding.
wd=$(grep -c 'P-TCP-MINORITY-WITHDRAW' "$log")
badc=$(grep -cE 'BUG:|Oops|blocked for more than|[Cc]orrupt|Filesystem has been shut down|shutting down filesystem' "$log")
counts="drops=$drops deferred_A=$dA deferred_B=$dB declared_A=$xA declared_B=$xB first_disc_s=${fd:--} last_decl_s=${ld:--} waited_s=$waited minority_withdraw_C=$wd bad_C=$badc nodes=$#"
say "TSC exact=$ARM $counts"
if [ "$ARM" = 0 ]; then
    if [ "$drops" -ge 1 ] && [ "$dec" = 1 ]; then v=EXPOSED; else v=NOT-EXPOSED; fi
else
    if [ "$drops" = 0 ] && [ "$dec" = 2 ] && [ "$wd" = 0 ] && [ "$badc" = 0 ]; then v=FIXED; else v=NOT-FIXED; fi
fi
cleanup
lap_end "$v" "$counts"
case $v in EXPOSED|FIXED) exit 0 ;; *) exit 1 ;; esac
