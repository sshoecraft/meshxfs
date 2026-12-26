#!/bin/bash
# net_partition_sustained.sh — a 2-node lock-network partition held past every
# death window, with the LUN still reachable: the cluster must end with exactly
# one node holding the filesystem.
#
# tests/suite/fault_netpartition.sh holds its cut UNDER the dead-node window on
# purpose (nobody may be fenced), so a partition that forces the fencing
# decision had never run on 2-node TCP.  The comparison benchmark's
# integ-partition did (bench/cmpbench/wl/integ.sh), and in 1 run of 3 on
# 2/net/mesh/direct both nodes lost the filesystem: the cut-off node fenced the
# other, which shut down, registered its key again (P-PR-SURRENDER,
# slot_desc=none) and then preempted the cut-off node with it
# (D-PR-SURRENDER-RE-REGISTERS-A-FENCED-KEY-AFTER-ITS-FENCE-CLEARED).
#
# Its two nodes are the pool's: a lap queue's '#@pool 2' (tests/lap_queue.sh) takes
# them for its life and hands them over in MXFS_POOL_NODES (the first is A, the
# second B), and every prep runs on them as run.sh --pool.  There is no default
# group: a node list of the script's own could name VMs another run holds.
#
# Per lap:
#   1. run.sh --pool prep_cluster (fresh filesystem; it power-cycles a
#      node left wedged by the lap before);
#   2. both nodes run the stamped ledger writer (bench/cmpbench/node/stampio.py)
#      for WRITE_S, acknowledgements streamed to clyde;
#   3. CUT_AT_S in, the second node drops every packet to and from the first
#      node's lock-network address; held HOLD_S;
#   4. both nodes' kernel logs from the lap mark are kept BEFORE anything else
#      touches the nodes;
#   5. each node tries to create a file (bounded PROBE_S, the wait recorded):
#        ONE   exactly one node keeps the filesystem    (correct)
#        NONE  neither does                             (FAIL: mutual fence)
#        BOTH  both do                                  (FAIL: nobody fenced)
#   6. counted from the logs: a node that fenced its peer AFTER its own
#      filesystem shut down (FENCED_AFTER_OWN_SHUTDOWN, the mechanism above),
#      and P-PR-SURRENDER lines;
#   7. the survivor verifies every acknowledged block of both nodes (stampio
#      verify against the ledgers kept on clyde);
#   8. the cut is healed.
#
# FAULT=kill replaces the cut with a death: at CUT_AT_S the second node's VM is
# destroyed (tools/node_power.sh destroy: it stops at once, no unmount, no word
# to its peer), the silent peer death of
# D-SILENT-PEER-DEATH-TAKES-35S-TO-DETECT-SO-SURVIVORS-STALL-OVER-30S.  Then
# only the first node probes (the dead node's hold and shard directories, so
# its operations wait on locks the dead node held: the kill-to-resumption), only
# its kernel log is kept (the dead node's last lines are in netconsole.log), it
# alone tries the create of step 5 (ONE: it kept the filesystem; NONE: it lost
# it), it verifies both writers' acknowledged blocks (the dead node's up to its
# death), and step 8 starts the dead node's VM again and waits for its ssh.
# The cut's time zero is taken just before the destroy is issued, so its wall
# (printed) can only lengthen a measured resumption, never shorten it.
#
# FAULT=disk replaces the cut with the loss of the shared disk on a node that stays alive: at
# CUT_AT_S the second node sets the SCSI device(s) under its mounted volume offline in its own
# kernel (echo offline > /sys/block/<sd>/device/state; for a multipath map, every path under
# it), so every I/O it issues to the LUN fails while its lock network stays up.  That is
# path_all_lost (tests/mpath/path_all_lost.sh) for an attachment with no in-guest path to take
# down: on pass the disk reaches the guest through this host's own iSCSI session, and taking
# that session down would put the host's kernel in the fault.  As after a kill, only the first
# node probes and is probed for the create; both nodes' kernel logs are kept (the victim is
# alive and its self-stop is evidence); step 8 sets the devices running again.  Time zero is
# taken just before the offline is issued.
#
# Usage: tests/net_partition_sustained.sh <label> [laps]
# Env:   MXFS_POOL_NODES (the queue's two pool nodes, required), CONFIG
#        (2/net/mesh/direct), FAULT (cut | kill; cut), CUT_AT_S (15), HOLD_S (75),
#        WRITE_S (60), PROBE_S (180), GRACE_A_MS (unset: both nodes keep the
#        default tcp_death_grace_ms), A_PARAMS ("name=value ...": more module
#        parameters set and read back on node A after each lap's prep),
#        XP_DIRS (0: none; K: each node also makes K directories in K distinct
#        eight-inode shards, warms the other's WARM_LEAD_S (5) before the cut,
#        and after the cut probes every one of them at once, one XDPROBE line
#        per node -- whichever node is cut off then masters about half of the
#        survivor's targets, whatever the formation's hash decided),
#        SURVIVOR_SLOT (unset: the second pool node is always the victim, whatever
#        slots the prep gave out; hi | lo: after each lap's prep both nodes' disklock
#        slots are read from their last 'P-SLIFE slot=<n> ... lifecycle at claim' line
#        and, when the first pool node does not hold that slot, the two trade roles
#        for that lap, so the survivor holds the higher (hi) or lower (lo) slot.
#        At a TCP death only the lower slot proves the fence; the higher one yields
#        the death to the heartbeat monitor (P-TCPDEATH-YIELD), a different path to
#        the survivor's resumption.  The prep's node order does not decide the slot
#        (lapq_tdp2 lap 13), hence the reading.  A slot that cannot be read ABORTs).
# Exit 0 iff every lap is ONE with no verify failure; 1 otherwise; 2 ABORT.
#
# Budget (derived): prep ~35 s (run.sh 2/net/mesh/direct prep_cluster, 27-34 s
# measured 2026-10-29), +90 s a power cycle; lap = prep + CUT_AT_S + HOLD_S +
# probes (<= 2 x PROBE_S) + verify (~5 s) ~= 3-8 min.  FAULT=kill: one probe
# (<= PROBE_S), the dead node's writer bounded at CUT_AT_S + 60 s, and its
# restart up to 60 s for the start + 180 s for its ssh.

set -u
LABEL=${1:?label}; LAPS=${2:-10}
cd "$(dirname "$0")/.." || exit 2
REPO=$PWD
. tools/mxfs_lab.sh
SSH=tools/mxfs_sshpass.sh
CONFIG=${CONFIG:-2/net/mesh/direct}
CUT_AT_S=${CUT_AT_S:-15}; HOLD_S=${HOLD_S:-75}; WRITE_S=${WRITE_S:-60}; PROBE_S=${PROBE_S:-180}
XP_DIRS=${XP_DIRS:-0}; WARM_LEAD_S=${WARM_LEAD_S:-5}
FAULT=${FAULT:-cut}
case $FAULT in cut|kill|disk) ;; *) echo "ABORT: FAULT=[$FAULT] is not cut, kill or disk"; exit 2 ;; esac
# the nodes' mount point; set before DISK_STATE below, which expands it at once (under set -u an
# unset MNT there ended every run at this line before it did anything: lapq_kpp1, 16 laps)
MNT=/mnt/shared
# FAULT=disk, run on the victim: the SCSI disks under the volume mounted at $MNT (the map's paths
# for a device-mapper volume, else the disk itself), each set to the state in $1
# (only an mxfs volume mounted exactly at $MNT: without one nothing is touched, never the root disk)
DISK_STATE='d=$(findmnt -n -o SOURCE --mountpoint '"$MNT"' -t mxfs | grep "^/dev/" | head -1); s=""; if [ -n "$d" ]; then b=$(basename "$(readlink -f "$d")"); s=$(ls /sys/block/$b/slaves 2>/dev/null); [ -n "$s" ] || s=$b; fi; ok=""; for x in $s; do [ -w /sys/block/$x/device/state ] && echo @ST@ > /sys/block/$x/device/state && ok="$ok $x"; done; echo "DISK_STATE @ST@ dev=$d disks=[${ok# }]"'
PROBE_PY="python3 /src/$(basename "$REPO")/tests/net_partition_probe.py"
ST="python3 /src/$(basename "$REPO")/integrity/node/stampio.py"
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "ABORT: no pool nodes: run it from a lap queue with '#@pool 2' (tests/lap_queue.sh)"; exit 2; }
IFS=, read -r A B extra <<<"$MXFS_POOL_NODES"
[ -n "${A:-}" ] && [ -n "${B:-}" ] && [ -z "${extra:-}" ] || { echo "ABORT: the pool handed [$MXFS_POOL_NODES], not two nodes"; exit 2; }
SURVIVOR_SLOT=${SURVIVOR_SLOT:-}
case $SURVIVOR_SLOT in ''|hi|lo) ;; *) echo "ABORT: SURVIVOR_SLOT=[$SURVIVOR_SLOT] is not hi or lo"; exit 2 ;; esac
POOL_A=$A; POOL_B=$B
AIP=$(lab_addr "$A"); BIP=$(lab_addr "$B")
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_net_partition_sustained_$LABEL
mkdir -p "$OUT"
# the same directory as the nodes see it: they mount /mxfs/evidence at the same path
# (tools/node_evidence_mount.sh, from each node's prep)
NOUT=$OUT
SUM="$OUT/summary.txt"
say() { echo "[$(date -u +%T)] $*" | tee -a "$SUM"; }
on() { timeout "$1" "$SSH" "$2" "$3" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'; return "${PIPESTATUS[0]}"; }
# the same, each output line passed on as it arrives (grep block-buffers into a pipe otherwise)
on_lb() { timeout "$1" "$SSH" "$2" "$3" < /dev/null 2>&1 | grep --line-buffered -avE '^Warning:|^Unauthorized|^If you|^$'; return "${PIPESTATUS[0]}"; }
# stamp each line with this host's clock as it arrives: <epoch s.us> <line>
stamp_lines() { local l; while IFS= read -r l; do echo "$EPOCHREALTIME $l"; done; }
# ack_stall <stamped ledger> <cut epoch s>: the writer's longest gap between two acknowledgements
# that ends after the cut, and when it ended, as 'stall_ms=<ms> resumed_s=<s after the cut>'
# ('stall_ms=- resumed_s=-' when the writer acknowledged nothing after the cut).  A node that keeps
# its filesystem stalls from the cut until its recovery lets the writer through: that gap is the
# partition's cut-to-resumption for that node.
ack_stall() {
    awk -v cut="$2" '$2 == "ACK" { t = $1 + 0; if (prev != "" && t > cut && (t - prev) > g) { g = t - prev; end = t } prev = t }
        END { if (end == "") print "stall_ms=- resumed_s=-"; else printf "stall_ms=%d resumed_s=%.1f\n", g * 1000, end - cut }' "$1"
}

say "net_partition_sustained $LABEL: $CONFIG pool nodes ($A $AIP, $B $BIP), $LAPS laps, fault=$FAULT at +${CUT_AT_S}s held ${HOLD_S}s, writers ${WRITE_S}s"
# FAULT=kill: the dead node's writer ends with it, so its ssh is bounded at 60 s past the kill (a
# destroyed VM's connection carries nothing more, and clyde's ssh would otherwise wait it out)
B_WRITE_BOUND=$((WRITE_S + 240)); [ "$FAULT" != cut ] && B_WRITE_BOUND=$((CUT_AT_S + 60))
# the nodes that probe, log and are probed for a create once the fault is in (AFTER, set per lap
# once the lap's roles are known): both after a cut, the survivor alone after a kill or a disk loss
one=0; none=0; both=0; vfail=0; fafter=0
for ((lap = 1; lap <= LAPS; lap++)); do
    L="$OUT/lap$lap"; mkdir -p "$L"
    ./run.sh "$CONFIG" --pool prep_cluster > "$L/prep.log" 2>&1 \
        || { say "lap $lap: ABORT prep failed: $(grep -a -E 'FAIL|ERROR' "$L/prep.log" | tail -2 | tr '\n' ' ')"; exit 2; }
    # SURVIVOR_SLOT: this lap's roles from the slots the prep's mounts claimed (A survives, B is
    # the victim); the first pool node is A unless the slots say otherwise
    A=$POOL_A; B=$POOL_B; slots="-"
    if [ -n "$SURVIVOR_SLOT" ]; then
        sa=$(on 15 "$A" "dmesg | grep -a 'P-SLIFE slot=.*lifecycle at claim' | tail -1 | sed -n 's/.*P-SLIFE slot=\([0-9]*\).*/\1/p'" | tail -1 | tr -dc '0-9')
        sb=$(on 15 "$B" "dmesg | grep -a 'P-SLIFE slot=.*lifecycle at claim' | tail -1 | sed -n 's/.*P-SLIFE slot=\([0-9]*\).*/\1/p'" | tail -1 | tr -dc '0-9')
        [ -n "$sa" ] && [ -n "$sb" ] && [ "$sa" != "$sb" ] || { say "lap $lap: ABORT SURVIVOR_SLOT=$SURVIVOR_SLOT but the claimed slots read [$POOL_A=${sa:-?} $POOL_B=${sb:-?}]"; exit 2; }
        if { [ "$SURVIVOR_SLOT" = hi ] && [ "$sa" -lt "$sb" ]; } || { [ "$SURVIVOR_SLOT" = lo ] && [ "$sa" -gt "$sb" ]; }; then
            A=$POOL_B; B=$POOL_A; t=$sa; sa=$sb; sb=$t
        fi
        slots="survivor=$A:$sa victim=$B:$sb want=$SURVIVOR_SLOT"
        echo "SLOTS $slots" >> "$L/params.txt"
    fi
    AIP=$(lab_addr "$A"); BIP=$(lab_addr "$B")
    AFTER=("$A" "$B"); [ "$FAULT" != cut ] && AFTER=("$A")
    mark="NETPART-$LABEL-$lap-$$"; run="np-$LABEL-$lap"
    # GRACE_A_MS: node A's TCP death grace (tcp_death_grace_ms), so A declares
    # B dead after B has fenced A and A has surrendered its key -- the 6 s
    # detection skew the benchmark's failing run had, made certain.
    # A_PARAMS="name=value ...": further module parameters on node A, each
    # read back (fence_closed_guard=0 is the guard's control)
    for kv in ${GRACE_A_MS:+tcp_death_grace_ms=$GRACE_A_MS} ${A_PARAMS:-}; do
        k=${kv%%=*}; v=${kv#*=}
        g=$(on 20 "$A" "echo $v > /sys/module/mxfs/parameters/$k && cat /sys/module/mxfs/parameters/$k" | tail -1)
        [ "$g" = "$v" ] || { say "lap $lap: ABORT $k on $A reads [$g], not $v"; exit 2; }
    done
    # the lock-network timers this lap ran with, on both nodes (an arm sets them at module load
    # through MXFS_EXTRA_MODARGS, which the prep above passes to insmod)
    for n in "$A" "$B"; do
        echo "PARAMS $n $(on 20 "$n" "cd /sys/module/mxfs/parameters && for p in tcp_keepidle_s tcp_keepintvl_s tcp_keepcnt tcp_user_timeout_ms tcp_death_grace_ms memb_settle_ms dead_timeout_ms acq_unconfirmed_leave acq_unconfirmed_reach acq_unconfirmed_reach_ms acq_unconfirmed_reach_probes; do printf '%s=%s ' \$p \$(cat \$p 2>/dev/null || echo -); done" | tail -1)" >> "$L/params.txt"
    done
    # A timer left at -1 (automatic) takes its value from the mount's cluster size, which the
    # mount logs (P-TCP-PROFILE, and P-TCP-PROFILE-APPLIED when connections up before it were set
    # again): the values this lap's connections run with, read before the cut.  'none' on a module
    # without the automatic profile.
    for n in "$A" "$B"; do
        prof=$(on 20 "$n" "dmesg | grep -a 'P-TCP-PROFILE two_node' | tail -n 1 | sed -e 's/^.*P-TCP-PROFILE //' -e 's/ -- .*//'" | tail -1)
        appl=$(on 20 "$n" "dmesg | grep -a 'P-TCP-PROFILE-APPLIED' | tail -n 1 | sed -e 's/^.*P-TCP-PROFILE-APPLIED //' -e 's/ -- .*//'" | tail -1)
        echo "PROFILE $n [${prof:-none}] applied=[${appl:-none}]" >> "$L/params.txt"
        echo "BUILD $n $(on 20 "$n" "cat /sys/module/mxfs/srcversion" | tail -1)" >> "$L/params.txt"
    done
    for n in "$A" "$B"; do on 20 "$n" "echo $mark > /dev/kmsg; mkdir -p $MNT/np && echo MKDIR_OK" > /dev/null; done
    # the holds: each node makes a directory and a 1 MiB file in it, synced, so their locks sit
    # with it at the cut; after the cut each node probes the OTHER's (tests/net_partition_probe.py:
    # stat, read, create there), so whichever node keeps the filesystem makes an operation that
    # needs a lock the cut-off node holds, and its wait is the partition's cut-to-resumption.  The
    # ledger writers below rewrite files their own node already holds, which need no lock across
    # the cut, so their acknowledgements alone need not stall.
    for n in "$A" "$B"; do
        on 40 "$n" "mkdir -p $MNT/np/hold.$n && head -c 1048576 /dev/urandom > $MNT/np/hold.$n/h.dat && sync -f $MNT/np/hold.$n/h.dat && echo HOLD_OK" | grep -q HOLD_OK \
            || { say "lap $lap: ABORT the hold on $n was not made"; exit 2; }
    done
    # XP_DIRS: the shard directories, listed with their inode numbers in the evidence directory
    # (bound 30 s: up to 8K mkdirs, each with a 64 KiB fsynced file, ~35 ms apiece at two nodes,
    # twice that)
    if [ "$XP_DIRS" -gt 0 ]; then
        for n in "$A" "$B"; do
            on 30 "$n" "$PROBE_PY --make $MNT/np $n $XP_DIRS $NOUT/lap$lap/xs_$n.txt" | grep -q "XS_OK k=$XP_DIRS " \
                || { say "lap $lap: ABORT $n made fewer than $XP_DIRS shard directories ($(wc -l < "$L/xs_$n.txt" 2>/dev/null || echo 0) listed)"; exit 2; }
        done
    fi
    # each node's clock against this host's (the probes stamp on the node's clock): offset_ms =
    # node - host, from the midpoint of one ssh round trip
    declare -A off_ms=()
    for n in "$A" "$B"; do
        h1=$(date +%s%3N); nt=$(on 10 "$n" "date +%s%3N" | tail -1); h2=$(date +%s%3N)
        off_ms[$n]=$(( ${nt:-0} - (h1 + h2) / 2 ))
        echo "CLOCK $n offset_ms=${off_ms[$n]} rtt_ms=$((h2 - h1))" >> "$L/params.txt"
    done
    # each acknowledgement also kept stamped with this host's clock as it arrives (ledger_ts.<node>),
    # for the stall; the plain ledger is what verify reads
    ( on_lb $((WRITE_S + 240)) "$A" "$ST ledger --dir $MNT/np --node 1 --run $run --files 8 --blocks 64 --seconds $WRITE_S" | tee "$L/ledger.$A" | stamp_lines > "$L/ledger_ts.$A" ) & pa=$!
    ( on_lb "$B_WRITE_BOUND" "$B" "$ST ledger --dir $MNT/np --node 2 --run $run --files 8 --blocks 64 --seconds $WRITE_S" | tee "$L/ledger.$B" | stamp_lines > "$L/ledger_ts.$B" ) & pb=$!
    # XP_DIRS: WARM_LEAD_S before the cut, after the writers have made their files in np, each node
    # stats the other's shard directories, so at the cut it holds a read grant on np and on each of
    # them, and its probe below waits on each x.dat's own master rather than all on np's
    if [ "$XP_DIRS" -gt 0 ] && [ "$CUT_AT_S" -gt "$WARM_LEAD_S" ]; then
        sleep $(( CUT_AT_S - WARM_LEAD_S ))
        for n in "$A" "$B"; do
            o=$B; [ "$n" = "$B" ] && o=$A
            on 30 "$n" "stat -c %i \$(awk '{print \$1}' $NOUT/lap$lap/xs_$o.txt) > /dev/null && echo WARM_OK" | grep -q WARM_OK \
                || { say "lap $lap: ABORT $n could not stat $o's shard directories before the cut"; exit 2; }
        done
        sleep "$WARM_LEAD_S"
    else
        sleep "$CUT_AT_S"
    fi
    if [ "$FAULT" = kill ]; then
        # time zero before the destroy is issued (its wall below can only lengthen a resumption)
        tcut=$(date +%s); tcut_us=$EPOCHREALTIME; tcut_ms=$(date +%s%3N)
        tools/node_power.sh destroy "$B" > "$L/kill.txt" 2>&1; krc=$?
        echo "KILL $B rc=$krc destroy_ms=$(( $(date +%s%3N) - tcut_ms ))" >> "$L/kill.txt"
        [ "$krc" = 0 ] || { say "lap $lap: ABORT the kill of $B failed: $(tr '\n' ' ' < "$L/kill.txt" | cut -c1-200)"; exit 2; }
    elif [ "$FAULT" = disk ]; then
        tcut=$(date +%s); tcut_us=$EPOCHREALTIME; tcut_ms=$(date +%s%3N)
        dout=$(on 20 "$B" "${DISK_STATE//@ST@/offline}" | grep -a '^DISK_STATE' | tail -1)
        echo "DISKOFF $B ${dout:-no answer} issue_ms=$(( $(date +%s%3N) - tcut_ms ))" >> "$L/kill.txt"
        case $dout in *"disks=[]"*|"") say "lap $lap: ABORT no SCSI disk under $B's volume went offline: ${dout:-no answer}"; exit 2 ;; esac
    else
        on 20 "$B" "iptables -I INPUT -s $AIP -j DROP && iptables -I OUTPUT -d $AIP -j DROP && echo CUT_OK" | grep -q CUT_OK \
            || { say "lap $lap: ABORT the cut was not applied"; exit 2; }
        tcut=$(date +%s)
        tcut_us=$EPOCHREALTIME
        tcut_ms=$(date +%s%3N)
    fi
    # 5 s after the cut, each node probes the other's hold, detached, writing to the evidence
    # directory over NFS (off the filesystem under test); after a kill, the survivor alone
    sleep 5
    on 15 "$A" "nohup setsid python3 /src/$(basename "$REPO")/tests/net_partition_probe.py $MNT/np/hold.$B/h.dat $MNT/np/hold.$B/p.$A $NOUT/lap$lap/probe_$A.txt < /dev/null > /dev/null 2>&1 &" > /dev/null
    [ "$FAULT" = kill ] || on 15 "$B" "nohup setsid python3 /src/$(basename "$REPO")/tests/net_partition_probe.py $MNT/np/hold.$A/h.dat $MNT/np/hold.$A/p.$B $NOUT/lap$lap/probe_$B.txt < /dev/null > /dev/null 2>&1 &" > /dev/null
    if [ "$XP_DIRS" -gt 0 ]; then
        for n in "${AFTER[@]}"; do
            o=$B; [ "$n" = "$B" ] && o=$A
            on 15 "$n" "nohup setsid $PROBE_PY --dirs $NOUT/lap$lap/dprobe_$n.txt $n \$(awk '{print \$1}' $NOUT/lap$lap/xs_$o.txt) < /dev/null > /dev/null 2>&1 &" > /dev/null
        done
    fi
    sleep $(( HOLD_S > 5 ? HOLD_S - 5 : 0 ))
    # each probe's result before anything else touches the nodes: ended (when, on this host's
    # clock, after the cut), or still waiting
    for n in "${AFTER[@]}"; do
        pe=$(grep -a '^PROBE_END' "$L/probe_$n.txt" 2>/dev/null | tail -1)
        if [ -n "$pe" ]; then
            ce=$(sed -n 's/.*create_end_ms=\([0-9]*\).*/\1/p' <<<"$pe")
            res=$(sed -n 's/.*stat=\([^ ]*\) .*read=\([^ ]*\) .*create=\([^ ]*\) .*/stat=\1,read=\2,create=\3/p' <<<"$pe")
            echo "XPROBE $n ended_after_cut_s=$(awk -v c="$ce" -v o="${off_ms[$n]}" -v t="$tcut_ms" 'BEGIN {printf "%.1f", (c - o - t) / 1000}') $res" >> "$L/xprobe.txt"
        elif grep -aq '^PROBE_START' "$L/probe_$n.txt" 2>/dev/null; then
            echo "XPROBE $n still_waiting_at_${HOLD_S}s" >> "$L/xprobe.txt"
        else
            echo "XPROBE $n never_started" >> "$L/xprobe.txt"
        fi
    done
    # XP_DIRS: each node's shard-directory probes at HOLD_S, 'XDPROBE <node> dirs=<finished>/<K>
    # ok= err= codes=[stat/read/create x count,...] first_err_s= last_end_s=' (seconds after the cut
    # on this host's clock; a target is ok when all three of its steps were)
    if [ "$XP_DIRS" -gt 0 ]; then
        for n in "${AFTER[@]}"; do
            f=$L/dprobe_$n.txt
            if ! grep -aq '^DPROBE_START' "$f" 2>/dev/null; then echo "XDPROBE $n never_started" >> "$L/xprobe.txt"; continue; fi
            awk -v o="${off_ms[$n]}" -v t="$tcut_ms" -v n="$n" -v k="$XP_DIRS" '
                /^DPROBE / { d++; for (i = 2; i <= NF; i++) { split($i, kv, "="); v[kv[1]] = kv[2] }
                    e = (v["create_end_ms"] - o - t) / 1000; if (e > last) last = e
                    if (v["stat"] == "ok" && v["read"] == "ok" && v["create"] == "ok") ok++
                    else { err++; codes[v["stat"] "/" v["read"] "/" v["create"]]++
                        fe = v["stat"] != "ok" ? v["stat_end_ms"] : (v["read"] != "ok" ? v["read_end_ms"] : v["create_end_ms"])
                        fe = (fe - o - t) / 1000; if (first == "" || fe < first) first = fe } }
                END { cs = ""; for (c in codes) cs = cs (cs == "" ? "" : ",") c "x" codes[c]
                      printf "XDPROBE %s dirs=%d/%d ok=%d err=%d codes=[%s] first_err_s=%s last_end_s=%.1f\n", n, d, k, ok, err, cs, (first == "" ? "-" : sprintf("%.1f", first)), last }' "$f" >> "$L/xprobe.txt"
        done
    fi
    wait "$pa" "$pb"
    # the decision as each node logged it, before anything else touches them (after a kill, the
    # survivor's; the dead node's last lines are in /mxfs/evidence/netconsole.log)
    for n in "${AFTER[@]}"; do on 60 "$n" "dmesg | sed -n '/$mark/,\$p'" > "$L/dmesg.$n.txt"; done
    # a disk loss leaves the victim alive: its own account (authority closed, shut down) is kept too
    [ "$FAULT" = disk ] && on 60 "$B" "dmesg | sed -n '/$mark/,\$p'" > "$L/dmesg_victim.$B.txt"
    alive=()
    for n in "${AFTER[@]}"; do
        p0=$(date +%s)
        pout=$(on "$PROBE_S" "$n" "touch $MNT/np/.probe.$n && sync -f $MNT/np && echo PROBE_OK"); prc=$?
        echo "PROBE $n rc=$prc waited=$(( $(date +%s) - p0 ))s since_cut=$(( $(date +%s) - tcut ))s $(grep -o PROBE_OK <<<"$pout" || tail -1 <<<"$pout" | cut -c1-120)" >> "$L/probe.txt"
        grep -q PROBE_OK <<<"$pout" && alive+=("$n")
    done
    case ${#alive[@]} in 1) out=ONE; one=$((one + 1)) ;; 0) out=NONE; none=$((none + 1)) ;; *) out=BOTH; both=$((both + 1)) ;; esac
    # a node that preempted its peer after its own filesystem had shut down
    fa=""
    for n in "${AFTER[@]}"; do
        sd=$(grep -a -m1 'Shutting down filesystem' "$L/dmesg.$n.txt" | sed -n 's/^\[ *\([0-9.]*\)\].*/\1/p')
        [ -n "$sd" ] || continue
        if grep -a 'P-PR-FENCE preempt' "$L/dmesg.$n.txt" | sed -n 's/^\[ *\([0-9.]*\)\].*/\1/p' | awk -v s="$sd" '$1 > s {f = 1} END {exit !f}'; then fa="$fa $n"; fi
    done
    [ -n "$fa" ] && fafter=$((fafter + 1))
    ver="-"
    if [ "${#alive[@]}" -ge 1 ]; then
        S=${alive[0]}
        on 30 "$S" "rm -rf /root/np_ledgers && mkdir -p /root/np_ledgers" > /dev/null
        for f in "$L"/ledger.*; do timeout 60 "$SSH" "$S" SCP "$f" "/root/np_ledgers/$(basename "$f")" < /dev/null > /dev/null 2>&1; done
        on 300 "$S" "sync; echo 3 > /proc/sys/vm/drop_caches; $ST verify --dir $MNT/np --run $run --blocks 64 /root/np_ledgers/ledger.*" > "$L/verify.txt"; vrc=$?
        ver=$(grep -a '^INTEG_VERIFY' "$L/verify.txt" | cut -c1-200); [ "$vrc" = 0 ] || { vfail=$((vfail + 1)); ver="FAIL rc=$vrc ${ver:-no result}"; }
    fi
    if [ "$FAULT" = kill ]; then
        # the dead node's VM started again and its ssh waited for (bounded, as run.sh's power
        # cycle: 60 s for the start, 180 s for ssh); the next lap's prep mounts /src and the volume
        b0=$(date +%s); up=no
        if tools/node_power.sh start "$B" >> "$L/kill.txt" 2>&1; then
            while [ $(( $(date +%s) - b0 )) -lt 240 ]; do
                on 10 "$B" "echo NODE_UP" | grep -q NODE_UP && { up=yes; break; }
                sleep 5
            done
        fi
        echo "RESTART $B up=$up wall=$(( $(date +%s) - b0 ))s" >> "$L/kill.txt"
        [ "$up" = yes ] || say "lap $lap: $B did not answer ssh within 240 s of its restart (the next prep power-cycles it)"
    elif [ "$FAULT" = disk ]; then
        # the victim's disks back to running; the next lap's prep forms the cluster again (and
        # power-cycles a node left wedged)
        # by the names taken offline (the shut-down volume may be gone from the mount table by now)
        offd=$(sed -n 's/.*DISKOFF .* disks=\[\([^]]*\)\].*/\1/p' "$L/kill.txt" | tail -1)
        echo "DISKON $B $(on 20 "$B" "ok=''; for x in $offd; do echo running > /sys/block/\$x/device/state && ok=\"\$ok \$x\"; done; echo \"DISK_STATE running dev=- disks=[\${ok# }]\"" | grep -a '^DISK_STATE' | tail -1)" >> "$L/kill.txt"
    else
        on 20 "$B" "iptables -D INPUT -s $AIP -j DROP; iptables -D OUTPUT -d $AIP -j DROP; echo HEAL_OK" > /dev/null
    fi
    # each writer's stall across the cut; the survivor's is the cut-to-resumption
    stall_a=$(ack_stall "$L/ledger_ts.$A" "$tcut_us"); stall_b=$(ack_stall "$L/ledger_ts.$B" "$tcut_us")
    surv="-"; [ "$out" = ONE ] && { [ "${alive[0]}" = "$A" ] && surv="$stall_a" || surv="$stall_b"; }
    # the path A's kernel took to the victim's death: proved it at the TCP death (lower slot),
    # yielded it to the heartbeat monitor (higher slot), and whether the monitor's expiry ran
    dpath="death_path[$A]: yield=$(grep -a -c 'P-TCPDEATH-YIELD ' "$L/dmesg.$A.txt" 2>/dev/null) prove=$(grep -a -c 'P-TCPDEATH-PROVE ' "$L/dmesg.$A.txt" 2>/dev/null) hb_expired=$(grep -a -c 'heartbeat expired after' "$L/dmesg.$A.txt" 2>/dev/null) slots=[$slots]"
    say "lap $lap: $out alive=[${alive[*]}] fault=$FAULT $dpath$( [ "$FAULT" != cut ] && tr '\n' ' ' < "$L/kill.txt" | grep -aoE 'KILL [^ ]+ rc=[0-9]+ destroy_ms=[0-9]+|RESTART [^ ]+ up=[a-z]+ wall=[0-9]+s|DISK(OFF|ON) [^ ]+ DISK_STATE [a-z]+ dev=[^ ]+ disks=\[[^]]*\]' | tr '\n' ' ')$(tr '\n' ' ' < "$L/xprobe.txt")ack_stall survivor: $surv stall_$A: $stall_a stall_$B: $stall_b fenced_after_own_shutdown=[${fa# }] refused_closed=$(cat "$L"/dmesg.*.txt | grep -a -c 'P-FENCE-REFUSED-OWN-AUTHORITY-CLOSED') surrender_lines=$(cat "$L"/dmesg.*.txt | grep -a -c 'P-PR-SURRENDER ') acks=$(grep -c '^ACK' "$L/ledger.$A")/$(grep -c '^ACK' "$L/ledger.$B") verify: $ver; $(tr '\n' ' ' < "$L/probe.txt") $(tr '\n' ' ' < "$L/params.txt")"
done
say "RESULT $LABEL: laps=$LAPS ONE=$one NONE=$none BOTH=$both fenced_after_own_shutdown=$fafter verify_failures=$vfail evidence=$OUT"
[ "$none" = 0 ] && [ "$both" = 0 ] && [ "$vfail" = 0 ]
