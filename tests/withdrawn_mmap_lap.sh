#!/bin/bash
# tests/withdrawn_mmap_lap.sh <configuration>
#
# Its two nodes are the VM pool's: a lap queue with '#@pool 2' (tests/lap_queue.sh) takes them
# for its life and hands them over in MXFS_POOL_NODES, and the prep runs on them as run.sh --pool
# does.  A node list or group of this script's own could name VMs another run holds.
#
# PREP=<platform> (a platform whose verification set the lab file names, e.g. ubuntu2604 or pve9;
# default rig): the pair is still the pool's, from a '#@pool 2 <platform>' queue, but the cluster
# is formed on it the way a user forms one, on the pool LUN scripts/platform_lab.sh <platform> bound
# to exactly that pair and wrote into ~/.config/mxfslab/lab.<platform> (refused otherwise): on each
# node the lap's helpers are copied to /root/wmm_tests (a platform node has no rig tree at /src),
# its mount unmounted, the LUN logged in if it is not, mxfs unloaded and loaded again (fresh
# parameters, as a rig prep's insmod gives), force_transport set for the configuration's transport;
# then A runs mkfs.mxfs on the LUN and mounts it at /mnt/mxfs (MXFS_MNT), and B joins, each naming
# the other (peer=).  The module is the one the node has installed: the queue installs this tree's
# build first (scripts/pve_tree_install.sh, HEADERS_PKG=linux-headers off Proxmox VE), and a node
# whose loaded srcversion is not WANT_SRCVERSION is refused, so every lap of a queue runs one build.
# WANT_SRCVERSION defaults to the srcversion of the module the first node has installed, and both
# nodes must have that module installed and loaded: a node builds this tree against its own
# kernel, and the build's kernel-feature header is among the sources the srcversion hashes, so a
# platform's build of the tree never carries clyde's ./mxfs.ko srcversion (lapq_wtp3: every lap
# refused, ubuntu2604's 477D35C74C84AE801616E1C against clyde's 762D0A0F33BD8D7A2B374C9; the
# install line prints the node's, 'PVE_TREE_INSTALL_OK <v> srcversion=<s>').  The configuration
# must be 2 nodes, direct.
# The point: kernels without folio_add_wait_queue (pve9, pve92, ubuntu2604) build none of
# withdraw_fault_transit's waiter, and only a lap on one of them shows what its fix does there.
#
# D-WITHDRAWN-NODE-SERVES-STALE-MMAP-PAGES's reproducer, and its fix's A/B through
# withdraw_read_stop.  After a node's MeshXFS mount shuts down it withdraws (the WITHDRAWN
# stamp, or its heartbeat's silence), and the survivor fences it, replays its journal slice and
# takes what it held.  read() is refused from the shutdown on; the record says a load through a
# resident MAP_SHARED mapping is not, so a process on the withdrawn node goes on reading its
# node's cached pages while the survivor changes the file.
#
# A fresh prep of the pool's two nodes at <configuration>; the first is A (the node that shuts
# down), the second B (the survivor).  Then:
#   1. withdraw_read_stop on A: written as $READ_STOP when that variable is set, and read back;
#      the module's own value otherwise.  WMM_SWITCH prints the value and its source.
#   2. A creates F (64 KiB of 'A', 16 pages) in a fresh directory and fsyncs it; the reader
#      (tests/withdrawn_mmap_reader.py) maps F MAP_SHARED, faults all 16 pages in, and loads them
#      every 20 ms, logging to A's own disk.  A read() of F before the shutdown must return 'A'.
#   3. A's mount is shut down (tests/mxfs_shutdown.sh, GOINGDOWN NOLOGFLUSH: the fail-fast
#      shutdown's shape, a dirty slice for the survivor to replay).  A read() of F right after is
#      recorded (EIO expected: the syscall path the record says is already refused).
#   4. B's kernel log is polled for its recovery of A ('P163-RECOVERY-COMPLETE' or 'foreign
#      replay of slot N complete'); then B overwrites F with 'B' and fsyncs it.
#   5. 3 s later the lap reads the reader: alive or not, its exit status, its loads' times.
#
# PARK=read|fault-in|fault-out (D-WITHDRAWAL-DOES-NOT-WAIT-FOR-READS-ALREADY-PAST-THE-SHUTDOWN-CHECK's
# reproducer) holds one of A's reads or faults past its shutdown check through the shutdown, the
# withdrawal and B's recovery, with the module's test-only dbg_withdraw_read_park (site 1, 2 or 3;
# P-DBG-READ-PARK begin/end on A), armed on F's inode for PARK_MS (default 60000, at most 100000)
# just before the reader starts, so the reader's first read or fault is the one parked.  The lap
# waits for the park's begin line instead of the reader's ready line, and A's read() before the
# shutdown is skipped (it would wait on the parked folio).
#   read       B, not A, creates F (1 MiB of 'F') and records its extents (tests/fiemap_extents.py),
#              so A caches none of it; A's reader (tests/withdrawn_read_reader.py) makes one
#              buffered read() of it, parked with its mapping taken and its bio next (site 1).
#              After its recovery of A, B removes F, syncs, writes G (1 MiB of 'G') in the same
#              directory and records G's extents; the lap computes how many bytes of F's old blocks
#              G now holds.  When the park ends A's read goes to storage through F's old mapping.
#              v2 (after lapq_wrp1, whose three read laps never got the reuse): after the removal B
#              runs tests/withdrawn_reuse_writer.py, which writes G.1, G.2, ... (1 MiB of 'G' each,
#              at most REUSE_MAX, default 32) until one holds some of F's old blocks, each try first
#              letting the inactivation free F and the log commit the free; it is given what is
#              left of the park less 10 s.  Every G file is kept.
#   fault-in   F as above (A, 64 KiB of 'A'), its pages then dropped from A's cache; the reader maps
#   fault-out  it and loads only its first page ('first'), whose fault is parked past the late
#              shutdown re-check, inside the in-flight count the withdrawal drains (fault-in, site
#              2) or out of it (fault-out, site 3).  B rewrites F with 'B' as in step 4.
#              FAULT_AROUND=<bytes> sets A's fault_around_bytes (debugfs) for the lap and puts the
#              old value back on every way out: at 4096 no fault-around maps a cached page, so the
#              retried fault reaches ->fault and the park (lapq_wrp1's four fault laps never
#              parked: fault-around mapped the retry).
#   mkwrite    F as above (A, 64 KiB of 'A', left in A's cache); the reader ('mkwrite') opens it
#              read-write, maps it MAP_SHARED and writable, and stores 'W' to the first page's second
#              byte before any load, so the write fault runs do_shared_fault: ->fault returns the
#              folio locked, the core unlocks it and calls ->page_mkwrite, which returns it locked
#              again for finish_fault to map.  That fault is parked in xfs_filemap_page_mkwrite past
#              its late shutdown check, folio locked (site 4).  Then only the first page's first
#              byte is loaded, as with fault-in.  B rewrites F with 'B' as in step 4.  A write fault
#              takes no fault-around, so FAULT_AROUND is not needed.
# The fixes' switches, each written on A after the prep and read back (absent: the module's own
# value; a module without the switch makes the lap INVALID when the variable is set):
#   RECHECK=0|1   withdraw_read_recheck: a read on a clustered mount checks again once its bytes are
#                 in and fails EIO when the mount has shut down (the read site's fix)
#   TRANSIT=0|1   withdraw_fault_transit: the withdrawal waits for faults carrying a folio to the
#                 core's mapping, SIGKILLs one still there after 1 s, and zaps again (the faults';
#                 a waiter on the folio lock, only on kernels with folio_add_wait_queue)
#   TPOLL=0|1     withdraw_fault_transit_poll: the same wait for read faults, each followed by its
#                 task's fault count instead of a waiter, on every kernel (in place of TRANSIT's
#                 waiter when both are on)
#   MKW=0|1       withdraw_mkwrite_transit: page_mkwrite's locked return is a transit the same
#                 withdrawal waits for, after a late shutdown check there (site 4's fix)
# The lap prints their counters' deltas on A: recheck_refused, transit_waited, transit_killed.
# RESULT for PARK=read (replacing STALE/STOPPED):
#   RESULT: LEAK     the parked read returned bytes F never held (G's, zeros or other)
#   RESULT: REFUSED  the parked read failed (its errno printed)
#   RESULT: CLEAN    it returned F's bytes only although G holds F's old blocks
#   RESULT: INVALID  as below, or G holds none of F's old blocks and the read returned F's bytes
#                    (the reuse the reading needs did not happen)
#
# Prints:
#   WMM_DEV A= dev= srcversion= B= dev= srcversion=
#   WMM_SWITCH node=<A> withdraw_read_stop=<v> src=<set|module>
#   WMM_CLOCK node=<n> offset_ms=<node clock minus the host's> rtt_ms=<the sample's ssh round trip>
#   WMM_LAP config= nodes= prep_rc= reader_ready= pre_read= godown_rc= a_read_errno= recovered=
#       recov_wait_s= b_write_rc= reader_alive= reader_rc= reader_last_t= loads_after_bwrite=
#       saw_b= stamp_t= readstop_t= recov_t= refused_delta= runs_delta= files_delta=
#       park= parked= park_begin_shutdown= park_end_shutdown= overlap_bytes= readr=[...]
#       integrity_hits= evidence=
#   WMM_PARK node=<A> site= ino= ms= armed=   (PARK set: the knobs as read back on A)
#   WMM_OVERLAP f_extents= g_extents= overlap_bytes=   (PARK=read)
#   RESULT: STALE    the reader was alive and still loading after B had recovered A and rewritten
#                    F: the defect
#   RESULT: STOPPED  the reader was dead of SIGBUS (exit 135) by then, or killed by the withdrawal
#                    (exit 137 with P-WITHDRAW-TRANSIT-KILL on A), with no load after B's write
#   (STALE is read from loads after B's write whether the reader is still alive or not: a load
#   that served the old copy after the survivor's write is the defect even if a SIGBUS came later)
#   RESULT: INVALID  <why>: a step the reading needs did not happen (prep, reader, shutdown,
#                    recovery, B's write) or the reader ended some other way; measures nothing
# Whether the reader's loads ended before the survivor could recover A (the ruling's condition)
# is read from the times printed, each on its own node's clock, with the WMM_CLOCK offsets:
# reader_last_t (A) against stamp_t (A's WITHDRAWN stamp) and recov_t (B).
#
# Exit: 0 on STALE, STOPPED, LEAK, REFUSED or CLEAN (a reading), 4 on INVALID, 3 when the prep
# failed, 2 on usage.
#
# Bound for a lap queue line (derived): run.sh's prep_cluster budget 300 s, then bounded steps:
# devices, switch and counters 5 x 10 s, clocks 2 x 10 s, marks 2 x 10 s, F 20 s, the reader's
# start 10 s and its ready wait 20 s, two read()s 2 x 10 s, the shutdown 15 s, the recovery poll
# 120 s (a stamped withdrawal is seen in one monitor scan, ~2-4 s; the fence and the replay of a
# dirty slice took 10-20 s on this rig; a heartbeat-silence fallback adds the stale window), B's
# write 30 s, a 3 s settle, the reader's read 10 s and its kill 10 s, two kernel-log pulls 2 x 20
# s and A's unmount 40 s = 448 s: 748 s, so 750.  PARK adds: the arming 10 s, the park's begin
# wait 20 s in place of the ready wait, F's and G's extents 2 x 20 s, B's remove and G 30 s, and
# the wait for the park's end, at most PARK_MS + 30 s after its begin (90 s at the default), less
# the pre-shutdown read() it skips: 750 + 10 + 40 + 30 + 90 = 920 s at PARK_MS=60000.
set -u
CONFIG=${1:-}
[ -n "$CONFIG" ] || { echo "RESULT: INVALID usage: $0 <configuration> (its two nodes are the pool's, MXFS_POOL_NODES)"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: INVALID no pool nodes: run it from a lap queue with '#@pool 2' (tests/lap_queue.sh)"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
IFS=, read -r A B extra <<<"$MXFS_POOL_NODES"
[ -n "$A" ] && [ -n "$B" ] && [ -z "${extra:-}" ] || { echo "RESULT: INVALID the pool handed [$MXFS_POOL_NODES], not two nodes"; exit 2; }
NODESET="$A-$B"
AA=$(tools/mxfs_lab.sh addr "$A") && BA=$(tools/mxfs_lab.sh addr "$B") || { echo "RESULT: INVALID no address for $A or $B"; exit 2; }
PREP=${PREP:-rig}
eval "$(python3 tools/configuration.py shell "$CONFIG")" || { echo "RESULT: INVALID not a configuration: $CONFIG"; exit 2; }
HELP=/src/mxfs/tests      # where a node runs the lap's helpers: the rig's tree, NFS-mounted on every rig node
if [ "$PREP" != rig ]; then
    [ "$CFG_ATTACH" = direct ] && [ "$CFG_NODES" = 2 ] \
        || { echo "RESULT: INVALID PREP=$PREP forms a 2-node cluster on an iSCSI LUN; $CONFIG is not 2 nodes, direct"; exit 2; }
    PLAB="$HOME/.config/mxfslab/lab.$PREP"
    [ -r "$PLAB" ] || { echo "RESULT: INVALID PREP=$PREP: no $PLAB (scripts/platform_lab.sh $PREP writes it)"; exit 2; }
    pset=$(MXFS_LAB=$PLAB tools/mxfs_lab.sh nodes "$PREP" 2>/dev/null | tr ' ' '\n' | sort | tr '\n' ' ')
    [ "$pset" = "$(printf '%s\n' "$A" "$B" | sort | tr '\n' ' ')" ] \
        || { echo "RESULT: INVALID $PLAB binds its LUN to [$pset], not the pool's pair [$A $B]"; exit 2; }
    PPORTAL=$(MXFS_LAB=$PLAB tools/mxfs_lab.sh get storage portal) && PTGT=$(MXFS_LAB=$PLAB tools/mxfs_lab.sh get storage target) \
        && PLUN=$(MXFS_LAB=$PLAB tools/mxfs_lab.sh get storage lun) || { echo "RESULT: INVALID $PLAB has no storage portal, target and lun"; exit 2; }
    case $CFG_TRANSPORT in tcp) FT=1 ;; caw) FT=0 ;; *) echo "RESULT: INVALID transport $CFG_TRANSPORT"; exit 2 ;; esac
    # each mount names the other node by address (peer=), which the module takes as an IPv4 address only;
    # the lab gives a name instead when nothing resolves it (a node that is off has no lease)
    for ip in "$AA" "$BA"; do
        [[ $ip =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "RESULT: INVALID PREP=$PREP: [$ip] is not an IPv4 address for a peer= mount option"; exit 2; }
    done
    # the build every node must have loaded: WANT_SRCVERSION when the queue names it, else the module
    # the first node has installed (platform_prep reads it; the header says why not ./mxfs.ko's)
    WANT_SRCVERSION=${WANT_SRCVERSION:-}
    HELP=/root/wmm_tests
fi
if [ -n "${READ_STOP+x}" ]; then
    case $READ_STOP in 0|1) ;; *) echo "RESULT: INVALID READ_STOP must be 0 or 1: $READ_STOP"; exit 2 ;; esac
fi
PARK=${PARK:-}
PARK_MS=${PARK_MS:-60000}
case $PARK in
    '') psite=0 ;;
    read) psite=1 ;;
    fault-in) psite=2 ;;
    fault-out) psite=3 ;;
    mkwrite) psite=4 ;;
    *) echo "RESULT: INVALID PARK must be read, fault-in, fault-out or mkwrite: $PARK"; exit 2 ;;
esac
case $PARK_MS in ''|*[!0-9]*) echo "RESULT: INVALID PARK_MS must be a whole number of ms: $PARK_MS"; exit 2 ;; esac
{ [ "$PARK_MS" -ge 1000 ] && [ "$PARK_MS" -le 100000 ]; } || { echo "RESULT: INVALID PARK_MS must be 1000-100000: $PARK_MS"; exit 2; }
for kv in "RECHECK=${RECHECK-}" "TRANSIT=${TRANSIT-}" "TPOLL=${TPOLL-}" "MKW=${MKW-}"; do
    k=${kv%%=*}; v=${kv#*=}
    [ -n "$(eval echo \${$k+x})" ] || continue
    case $v in 0|1) ;; *) echo "RESULT: INVALID $k must be 0 or 1: $v"; exit 2 ;; esac
done
if [ -n "${FAULT_AROUND+x}" ]; then
    case $FAULT_AROUND in ''|*[!0-9]*) echo "RESULT: INVALID FAULT_AROUND must be a byte count: $FAULT_AROUND"; exit 2 ;; esac
fi
REUSE_MAX=${REUSE_MAX:-32}
case $REUSE_MAX in ''|*[!0-9]*|0) echo "RESULT: INVALID REUSE_MAX must be a positive whole number: $REUSE_MAX"; exit 2 ;; esac
MNT=${MXFS_MNT:-/mnt/shared}; [ "$PREP" = rig ] || MNT=${MXFS_MNT:-/mnt/mxfs}
SSH=tools/mxfs_sshpass.sh
P=/sys/module/mxfs/parameters
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/withdrawn_mmap/${stamp}_${CONFIG//\//-}_${NODESET}"
mkdir -p "$EV" || { echo "RESULT: INVALID cannot make $EV"; exit 2; }
MARK="WMM-$stamp-$$"
DIR="$MNT/wmm_$stamp"
F="$DIR/F"
RLOG="/root/wmm_$stamp.log"
echo "WMM_LAP_START config=$CONFIG nodes=$A,$B A=$A B=$B evidence=$EV $(date -u +%FT%TZ)"

lap_line() {  # the summary line, printed once whatever ended the lap
    echo "WMM_LAP config=$CONFIG prep=$PREP nodes=$A,$B prep_rc=${prep_rc:--} reader_ready=${ready:--} pre_read=${pre_read:--} godown_rc=${godown_rc:--} a_read_errno=${a_errno:--} recovered=${recovered:--} recov_wait_s=${recov_wait:--} b_write_rc=${bw_rc:--} reader_alive=${alive:--} reader_rc=${reader_rc:--} reader_last_t=${last_t:--} loads_after_bwrite=${after_bw:--} saw_b=${saw_b:--} stamp_t=${stamp_t:--} readstop_t=${readstop_t:--} recov_t=${recov_t:--} refused_delta=${d_ref:--} runs_delta=${d_runs:--} files_delta=${d_files:--} park=${PARK:-none} parked=${parked:--} park_begin_shutdown=${pb_sd:--} park_end_shutdown=${pe_sd:--} overlap_bytes=${overlap:--} reuse_tries=${reuse_tries:--} reuse_hit=${reuse_hit:--} recheck=${rc_sw:--} transit=${tr_sw:--} tpoll=${tp_sw:--} mkwrite=${mk_sw:--} fault_around=${fa_new:--} recheck_refused_delta=${d_rr:--} transit_waited_delta=${d_tw:--} transit_killed_delta=${d_tk:--} readr=[${readr:--}] integrity_hits=${hits:--} evidence=$EV $(date -u +%FT%TZ)"
}
FA=/sys/kernel/debug/fault_around_bytes
restore_fa() {  # A's fault_around_bytes back to what it was: it is the kernel's, and a module reload keeps it
    [ -n "${fa_old:-}" ] || return 0
    timeout 10 "$SSH" "$AA" "echo $fa_old > $FA; echo WMM_FA_RESTORED=\$(cat $FA)" < /dev/null > "$EV/fault_around_restore.txt" 2>&1
    fa_old=
}
cleanup() {  # the reader killed if it was started, A's mount unmounted: the next prep's ground
    [ -n "${rpid:-}" ] && timeout 10 "$SSH" "$AA" "kill $rpid 2>/dev/null" < /dev/null > /dev/null 2>&1
    timeout 40 "$SSH" "$AA" "timeout 35 umount $MNT; echo UMOUNT_RC=\$?" < /dev/null > "$EV/umount_A.txt" 2>&1
    restore_fa
}
invalid() {  # <why>
    restore_fa
    [ "${started:-0}" = 1 ] && cleanup
    lap_line
    echo "RESULT: INVALID $1"
    exit 4
}

platform_prep() {  # PREP=<platform>: the cluster formed on the pair as a user forms it (header); 0 iff both mount
    local n addr peer want="$WANT_SRCVERSION" f got inst
    for n in "$A" "$B"; do
        addr=$AA; [ "$n" = "$B" ] && addr=$BA
        # the helpers the lap runs on a node, next to its log: a platform node has no rig tree at /src
        for f in withdrawn_mmap_reader.py withdrawn_read_reader.py withdrawn_reuse_writer.py fiemap_extents.py; do
            timeout 20 "$SSH" "$addr" "mkdir -p $HELP && cat > $HELP/$f" < "tests/$f" > /dev/null 2>&1 \
                || { echo "PREP $n: could not copy tests/$f to $HELP" >> "$EV/prep.log"; return 1; }
        done
        timeout 150 "$SSH" "$addr" "
            grep -q ' $MNT mxfs ' /proc/mounts && timeout 30 umount $MNT
            grep -q ' $MNT mxfs ' /proc/mounts && { echo PREP_FAIL still mounted at $MNT; exit 1; }
            iscsiadm -m session 2>/dev/null | grep -qF '$PTGT' || iscsiadm -m node -T '$PTGT' -p '$PPORTAL' --login > /dev/null 2>&1 \
                || { iscsiadm -m discovery -t st -p '$PPORTAL' > /dev/null && iscsiadm -m node -T '$PTGT' -p '$PPORTAL' --login > /dev/null; }
            for i in 1 2 3 4 5 6 7 8 9 10; do [ -b '$PLUN' ] && break; sleep 1; done
            [ -b '$PLUN' ] || { echo PREP_FAIL no LUN at $PLUN; exit 1; }
            if lsmod | grep -q '^mxfs '; then timeout 30 rmmod mxfs || { echo PREP_FAIL rmmod mxfs; exit 1; }; fi
            timeout 30 modprobe mxfs || { echo PREP_FAIL modprobe mxfs; exit 1; }
            echo $FT > $P/force_transport || { echo PREP_FAIL force_transport; exit 1; }
            echo PREP_NODE srcversion=\$(cat /sys/module/mxfs/srcversion) kernel=\$(uname -r) installed=\$(modinfo -F srcversion mxfs 2>/dev/null)
        " < /dev/null > "$EV/prep_$n.txt" 2>&1
        grep -a '^PREP' "$EV/prep_$n.txt" | sed "s/^/$n /" >> "$EV/prep.log"
        got=$(grep -ao '^PREP_NODE srcversion=[^ ]*' "$EV/prep_$n.txt" | cut -d= -f2)
        inst=$(grep -a '^PREP_NODE ' "$EV/prep_$n.txt" | grep -ao ' installed=[^ ]*' | cut -d= -f2)
        # the first node's installed module names the build when the queue does not; every node
        # must have that build installed and freshly loaded
        [ -n "$want" ] || want=$inst
        { [ -n "$want" ] && [ "$got" = "$want" ] && [ "$inst" = "$want" ]; } \
            || { echo "PREP $n: loaded [$got] installed [$inst], not the queue's build [${want:-none named}] (prep_$n.txt)" >> "$EV/prep.log"; return 1; }
    done
    timeout 130 "$SSH" "$AA" "mkfs.mxfs -f $PLUN 2>&1 | tail -3; echo MKFS_RC=\${PIPESTATUS[0]}" < /dev/null > "$EV/format.txt" 2>&1
    grep -aq '^MKFS_RC=0' "$EV/format.txt" || { echo "PREP mkfs.mxfs on $A failed (format.txt)" >> "$EV/prep.log"; return 1; }
    # A forms the cluster, then B joins it; each names the other (peer=), as a two-node user mount does
    for n in "$A" "$B"; do
        addr=$AA; peer=$BA; [ "$n" = "$B" ] && { addr=$BA; peer=$AA; }
        timeout 130 "$SSH" "$addr" "mkdir -p $MNT && timeout 120 mount -t mxfs -o peer=$peer $PLUN $MNT; echo MOUNT_RC=\$?" < /dev/null > "$EV/mount_$n.txt" 2>&1
        grep -aq '^MOUNT_RC=0' "$EV/mount_$n.txt" || { echo "PREP mount on $n failed (mount_$n.txt)" >> "$EV/prep.log"; return 1; }
    done
    echo "PREP platform=$PREP lun=$PLUN transport=$CFG_TRANSPORT srcversion=$want OK" >> "$EV/prep.log"
}

if [ "$PREP" = rig ]; then
    MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1
    prep_rc=$?
else
    platform_prep
    prep_rc=$?
fi
tail -3 "$EV/prep.log"
if [ "$prep_rc" != 0 ]; then
    lap_line
    echo "RESULT: INVALID prep failed (rc=$prep_rc)"
    exit 3
fi

for n in A B; do
    addr=$AA; [ "$n" = B ] && addr=$BA
    timeout 10 "$SSH" "$addr" "findmnt -n -o SOURCE $MNT; cat /sys/module/mxfs/srcversion" < /dev/null > "$EV/dev_$n.txt" 2>/dev/null
done
echo "WMM_DEV A=$A dev=$(sed -n 1p "$EV/dev_A.txt") srcversion=$(sed -n 2p "$EV/dev_A.txt") B=$B dev=$(sed -n 1p "$EV/dev_B.txt") srcversion=$(sed -n 2p "$EV/dev_B.txt")"
[ -n "$(sed -n 1p "$EV/dev_A.txt")" ] && [ -n "$(sed -n 1p "$EV/dev_B.txt")" ] || invalid "a node had no mount after the prep"

# The value comes back on its own marked line: the capture holds the ssh client's stderr too, whose first line
# ('Warning: Permanently added '<addr>' (ED25519) ...') read as digits gave 19216812018625519 for every lap of
# lapq_wmm2 (2026-11-06).
if [ -n "${READ_STOP+x}" ]; then
    timeout 10 "$SSH" "$AA" "echo $READ_STOP > $P/withdraw_read_stop; echo WMM_SW=\$(cat $P/withdraw_read_stop)" < /dev/null > "$EV/switch_A.txt" 2>&1
    src=set
else
    timeout 10 "$SSH" "$AA" "echo WMM_SW=\$(cat $P/withdraw_read_stop)" < /dev/null > "$EV/switch_A.txt" 2>&1
    src=module
fi
sw=$(sed -n 's/^WMM_SW=\([0-9]*\).*/\1/p' "$EV/switch_A.txt" | tail -1)
echo "WMM_SWITCH node=$A withdraw_read_stop=${sw:--} src=$src"
[ -n "$sw" ] || invalid "A's module has no withdraw_read_stop: not a build with the fix's switch"
if [ -n "${READ_STOP+x}" ] && [ "$sw" != "$READ_STOP" ]; then
    invalid "withdraw_read_stop read back $sw on A, not $READ_STOP"
fi
# the two fixes' switches on A, each on its own marked line: written when the variable is set, the
# module's own value printed either way ('-' when the module has no such switch)
knob() {  # <param> <var name>
    local want=${!2-} got
    if [ -n "${!2+x}" ]; then
        timeout 10 "$SSH" "$AA" "echo $want > $P/$1; echo WMM_KNOB=\$(cat $P/$1)" < /dev/null > "$EV/knob_$1.txt" 2>&1
    else
        timeout 10 "$SSH" "$AA" "echo WMM_KNOB=\$(cat $P/$1 2>/dev/null || echo -)" < /dev/null > "$EV/knob_$1.txt" 2>&1
    fi
    got=$(sed -n 's/^WMM_KNOB=\([0-9-]*\).*/\1/p' "$EV/knob_$1.txt" | tail -1)
    echo "${got:--}"
}
rc_sw=$(knob withdraw_read_recheck RECHECK)
tr_sw=$(knob withdraw_fault_transit TRANSIT)
tp_sw=$(knob withdraw_fault_transit_poll TPOLL)
mk_sw=$(knob withdraw_mkwrite_transit MKW)
echo "WMM_FIX_SWITCHES node=$A withdraw_read_recheck=$rc_sw src=$([ -n "${RECHECK+x}" ] && echo set || echo module) withdraw_fault_transit=$tr_sw src=$([ -n "${TRANSIT+x}" ] && echo set || echo module) withdraw_fault_transit_poll=$tp_sw src=$([ -n "${TPOLL+x}" ] && echo set || echo module) withdraw_mkwrite_transit=$mk_sw src=$([ -n "${MKW+x}" ] && echo set || echo module)"
[ -z "${RECHECK+x}" ] || [ "$rc_sw" = "$RECHECK" ] || invalid "withdraw_read_recheck read back $rc_sw on A, not $RECHECK (a build without the switch?)"
[ -z "${TRANSIT+x}" ] || [ "$tr_sw" = "$TRANSIT" ] || invalid "withdraw_fault_transit read back $tr_sw on A, not $TRANSIT (a build without the switch?)"
[ -z "${TPOLL+x}" ] || [ "$tp_sw" = "$TPOLL" ] || invalid "withdraw_fault_transit_poll read back $tp_sw on A, not $TPOLL (a build without the switch?)"
[ -z "${MKW+x}" ] || [ "$mk_sw" = "$MKW" ] || invalid "withdraw_mkwrite_transit read back $mk_sw on A, not $MKW (a build without the switch?)"
if [ -n "${FAULT_AROUND+x}" ]; then
    timeout 10 "$SSH" "$AA" "[ -e $FA ] || mount -t debugfs none /sys/kernel/debug; echo WMM_FA_OLD=\$(cat $FA); echo $FAULT_AROUND > $FA; echo WMM_FA_NEW=\$(cat $FA)" < /dev/null > "$EV/fault_around.txt" 2>&1
    fa_old=$(sed -n 's/^WMM_FA_OLD=\([0-9]*\).*/\1/p' "$EV/fault_around.txt" | tail -1)
    fa_new=$(sed -n 's/^WMM_FA_NEW=\([0-9]*\).*/\1/p' "$EV/fault_around.txt" | tail -1)
    echo "WMM_FAULT_AROUND node=$A old=${fa_old:--} new=${fa_new:--}"
    [ "${fa_new:-}" = "$FAULT_AROUND" ] || invalid "fault_around_bytes read back ${fa_new:-nothing} on A, not $FAULT_AROUND"
fi

clock() {  # <addr> <node>: the node's clock minus the host's, from one sample
    local h0 h1 nt
    h0=$(date +%s.%N)
    nt=$(timeout 10 "$SSH" "$1" "date +%s.%N" < /dev/null 2>/dev/null | tr -dc '0-9.')
    h1=$(date +%s.%N)
    python3 -c 'import sys
h0, nt, h1 = float(sys.argv[1]), float(sys.argv[2] or 0), float(sys.argv[3])
print("WMM_CLOCK node=%s offset_ms=%.0f rtt_ms=%.0f" % (sys.argv[4], (nt - (h0 + h1) / 2) * 1000, (h1 - h0) * 1000) if nt else "WMM_CLOCK node=%s offset_ms=- rtt_ms=-" % sys.argv[4])' "$h0" "${nt:-}" "$h1" "$2"
}
clock "$AA" "$A" | tee "$EV/clock_A.txt"
clock "$BA" "$B" | tee "$EV/clock_B.txt"
offA=$(sed -n 's/.*offset_ms=\(-\?[0-9]*\).*/\1/p' "$EV/clock_A.txt")

cnt() {  # A's counters: refused runs files
    timeout 10 "$SSH" "$AA" "cat $P/withdraw_mmap_refused $P/withdraw_read_stop_runs $P/withdraw_read_stop_files 2>/dev/null | tr '\n' ' '" < /dev/null 2>/dev/null
}
c0=$(cnt)
cnt2() {  # A's read-recheck and fault-transit counters: refused waited killed ('-' when absent)
    timeout 10 "$SSH" "$AA" "echo WMM_CNT2 \$(for c in withdraw_read_recheck_refused withdraw_fault_transit_waited withdraw_fault_transit_killed; do cat $P/\$c 2>/dev/null || echo -; done)" < /dev/null 2>/dev/null | sed -n 's/^WMM_CNT2 //p' | tail -1
}
d2() {  # <before> <after>: their difference, '-' when either is not a number
    case "$1$2" in *[!0-9]*|'') echo - ;; *) echo $(( $2 - $1 )) ;; esac
}
c20=$(cnt2)

for addr in "$AA" "$BA"; do
    timeout 10 "$SSH" "$addr" "echo $MARK > /dev/kmsg" < /dev/null > /dev/null 2>&1
done

# PARK=read: B makes F, so A's page cache holds none of it and A's read goes to storage
if [ "$PARK" = read ]; then
    FBYTES=1048576; FCH=F; FMAKER=$BA; FWHO=$B
else
    FBYTES=65536; FCH=A; FMAKER=$AA; FWHO=$A
fi
timeout 20 "$SSH" "$FMAKER" "mkdir -p $DIR && python3 -c \"
import os
fd = os.open('$F', os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
os.write(fd, b'$FCH' * $FBYTES)
os.fsync(fd)
os.close(fd)
d = os.open('$DIR', os.O_RDONLY)
os.fsync(d)
os.close(d)
print('F_OK', os.stat('$F').st_size)\"" < /dev/null > "$EV/f_create.txt" 2>&1
grep -q "^F_OK $FBYTES" "$EV/f_create.txt" || invalid "$FWHO could not create F: $(head -2 "$EV/f_create.txt" | tr '\n' ' ')"
if [ "$PARK" = read ]; then
    timeout 20 "$SSH" "$BA" "python3 $HELP/fiemap_extents.py $F" < /dev/null > "$EV/f_extents.txt" 2>&1
    grep -q '^EXTENTS n=[1-9]' "$EV/f_extents.txt" || invalid "F's extents could not be read on $B: $(head -2 "$EV/f_extents.txt" | tr '\n' ' ')"
fi
# PARK=fault-*: F's pages out of A's cache, so the reader's first load faults through
# xfs_filemap_fault rather than being mapped by fault-around from the cache (PARK=mkwrite keeps
# them: a write fault takes no fault-around, and its ->page_mkwrite runs whether ->fault read F
# from storage or found it cached)
if [ "$psite" = 2 ] || [ "$psite" = 3 ]; then
    timeout 10 "$SSH" "$AA" "python3 -c \"
import os
fd = os.open('$F', os.O_RDONLY)
os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
os.close(fd)
print('DROPPED')\"; fincore --bytes --noheadings $F 2>/dev/null | sed 's/^/FINCORE /'" < /dev/null > "$EV/f_drop.txt" 2>&1
    grep -q '^DROPPED' "$EV/f_drop.txt" || invalid "A could not drop F's pages from its cache: $(head -2 "$EV/f_drop.txt" | tr '\n' ' ')"
fi
# PARK: the test-only park armed on F's inode on A, every knob read back on one marked line
if [ "$psite" != 0 ]; then
    fino=$(timeout 10 "$SSH" "$AA" "echo FINO=\$(stat -c %i $F)" < /dev/null 2>/dev/null | sed -n 's/^FINO=\([0-9]*\).*/\1/p' | tail -1)
    [ -n "$fino" ] || invalid "A could not stat F for the park's inode"
    timeout 10 "$SSH" "$AA" "echo $fino > $P/dbg_withdraw_read_park_ino && echo $PARK_MS > $P/dbg_withdraw_read_park_ms && echo $psite > $P/dbg_withdraw_read_park && echo WMM_PK=\$(cat $P/dbg_withdraw_read_park) \$(cat $P/dbg_withdraw_read_park_ino) \$(cat $P/dbg_withdraw_read_park_ms)" < /dev/null > "$EV/park_arm.txt" 2>&1
    read -r pk_site pk_ino pk_ms <<< "$(sed -n 's/^WMM_PK=//p' "$EV/park_arm.txt" | tail -1)"
    armed=0
    [ "${pk_site:-}" = "$psite" ] && [ "${pk_ino:-}" = "$fino" ] && [ "${pk_ms:-}" = "$PARK_MS" ] && armed=1
    echo "WMM_PARK node=$A site=${pk_site:--} ino=${pk_ino:--} ms=${pk_ms:--} armed=$armed"
    [ "$armed" = 1 ] || invalid "the park did not arm on A (read back site=${pk_site:--} ino=${pk_ino:--} ms=${pk_ms:--}; a build without dbg_withdraw_read_park?)"
fi

started=1
if [ "$PARK" = read ]; then
    reader_cmd="python3 $HELP/withdrawn_read_reader.py $F $RLOG $FBYTES"
elif [ "$PARK" = mkwrite ]; then
    reader_cmd="python3 $HELP/withdrawn_mmap_reader.py $F $RLOG mkwrite"
elif [ "$psite" != 0 ]; then
    reader_cmd="python3 $HELP/withdrawn_mmap_reader.py $F $RLOG first"
else
    reader_cmd="python3 $HELP/withdrawn_mmap_reader.py $F $RLOG"
fi
timeout 10 "$SSH" "$AA" "rm -f $RLOG; setsid nohup bash -c '$reader_cmd; echo READER_EXIT rc=\$? >> $RLOG' > /dev/null 2>&1 < /dev/null & echo STARTED" < /dev/null > "$EV/reader_start.txt" 2>&1
ready=0
if [ "$psite" != 0 ]; then
    # the reader's first read or fault parks before it can report: wait for the park itself
    parked=0
    dl=$(( $(date +%s) + 20 ))
    while [ "$(date +%s)" -lt "$dl" ]; do
        timeout 10 "$SSH" "$AA" "dmesg --time-format=iso | sed -n '/$MARK/,\$p' | grep -a 'P-DBG-READ-PARK begin site=$psite '" < /dev/null > "$EV/park_begin.txt" 2>/dev/null
        grep -q 'P-DBG-READ-PARK begin' "$EV/park_begin.txt" && { parked=1; t_parked=$(date +%s); break; }
        sleep 1
    done
    ready=$parked
    [ "$parked" = 1 ] || invalid "the reader's first read or fault on A never parked (site $psite)"
    pb_sd=$(sed -n 's/.* shutdown=\([01]\) .*/\1/p' "$EV/park_begin.txt" | head -1)
    rpid=$(sed -n 's/.* pid=\([0-9]*\) .*/\1/p' "$EV/park_begin.txt" | head -1)
    [ -n "$rpid" ] || invalid "the park's begin line names no pid"
else
    dl=$(( $(date +%s) + 20 ))
    while [ "$(date +%s)" -lt "$dl" ]; do
        timeout 10 "$SSH" "$AA" "cat $RLOG 2>/dev/null" < /dev/null > "$EV/reader_pre.txt" 2>/dev/null
        grep -q '^READER_READY' "$EV/reader_pre.txt" && { ready=1; break; }
        sleep 1
    done
    [ "$ready" = 1 ] || invalid "the reader never reported ready on A"
    rpid=$(sed -n 's/^READER_READY.* pid=\([0-9]*\).*/\1/p' "$EV/reader_pre.txt" | head -1)
    [ -n "$rpid" ] || invalid "the reader's ready line names no pid"
fi

rd() {  # one read() of F's first byte on A
    timeout 10 "$SSH" "$AA" "python3 -c \"
import os
try:
    fd = os.open('$F', os.O_RDONLY)
    b = os.read(fd, 16)
    os.close(fd)
    print('READ_OK', b[:1].decode())
except OSError as e:
    print('READ_ERRNO', e.errno)\"" < /dev/null 2>&1
}
if [ "$psite" != 0 ]; then
    # it would wait on the folio the parked read or fault holds locked
    pre_read=skipped
else
    pre=$(rd)
    echo "$pre" > "$EV/read_pre.txt"
    pre_read=$(echo "$pre" | sed -n 's/^READ_OK \(.\).*/\1/p; s/^READ_ERRNO \([0-9]*\).*/errno\1/p' | head -1)
    [ "$pre_read" = A ] || invalid "A's read() of F before the shutdown returned '${pre_read:-nothing}', not A"
fi

timeout 15 tests/mxfs_shutdown.sh "$AA" "$MNT" 2 < /dev/null > "$EV/godown.txt" 2>&1
godown_rc=$?
post=$(rd)
echo "$post" > "$EV/read_post.txt"
a_errno=$(echo "$post" | sed -n 's/^READ_ERRNO \([0-9]*\).*/\1/p' | head -1)
[ -z "$a_errno" ] && echo "$post" | grep -q '^READ_OK' && a_errno=0
[ "$godown_rc" = 0 ] || invalid "the shutdown on A failed (rc=$godown_rc): $(head -2 "$EV/godown.txt" | tr '\n' ' ')"

recovered=0
t0=$(date +%s)
while [ $(( $(date +%s) - t0 )) -lt 120 ]; do
    timeout 10 "$SSH" "$BA" "dmesg --time-format=iso | sed -n '/$MARK/,\$p' | grep -a -E 'P163-RECOVERY-COMPLETE|foreign replay of slot [0-9]+ complete' | head -3" < /dev/null > "$EV/recov_poll.txt" 2>/dev/null
    if [ -s "$EV/recov_poll.txt" ]; then
        recovered=1
        break
    fi
    sleep 2
done
recov_wait=$(( $(date +%s) - t0 ))
[ "$recovered" = 1 ] || invalid "B logged no recovery of A within 120 s"

if [ "$PARK" = read ]; then
    # F removed, then G files written into the freed space until one holds some of F's old blocks
    # (tests/withdrawn_reuse_writer.py: each try lets the inactivation free F and the log commit
    # the free before it writes), within what is left of the park less 10 s for its end to follow
    fspec=$(sed -n 's/^EXTENT logical=[0-9]* physical=\([0-9]*\) length=\([0-9]*\).*/\1:\2/p' "$EV/f_extents.txt" | paste -sd, -)
    budget=$(( ${t_parked:-0} + PARK_MS / 1000 - $(date +%s) - 10 ))
    [ -n "$fspec" ] || invalid "F's extents were not parsed from f_extents.txt"
    [ "$budget" -ge 10 ] || invalid "too little of the park is left for B's reuse writer (${budget}s)"
    timeout $(( budget + 20 )) "$SSH" "$BA" "rm -f $F && sync -f $DIR && python3 $HELP/withdrawn_reuse_writer.py $DIR $fspec $FBYTES $REUSE_MAX $budget" < /dev/null > "$EV/bwrite.txt" 2>&1
    bw_rc=$?
    t_bwrite=$(date +%s.%N)
    reuse_tries=$(sed -n 's/^REUSE_DONE .* tries=\([0-9]*\) .*/\1/p' "$EV/bwrite.txt" | tail -1)
    reuse_hit=$(sed -n 's/^REUSE_DONE .* hit=\([01]\) .*/\1/p' "$EV/bwrite.txt" | tail -1)
    overlap=$(sed -n 's/^REUSE_DONE .* overlap=\([0-9]*\) .*/\1/p' "$EV/bwrite.txt" | tail -1)
    { [ "$bw_rc" = 0 ] && [ -n "$reuse_tries" ] && [ "$reuse_tries" -ge 1 ]; } \
        || invalid "B could not remove F and write G files (rc=$bw_rc): $(grep -a -v -E '^Warning|^$|Unauthorized|authorized user' "$EV/bwrite.txt" | head -2 | tr '\n' ' ')"
    grep '^REUSE_TRY' "$EV/bwrite.txt" > "$EV/g_extents.txt"
    echo "WMM_OVERLAP f_extents=[$fspec] tries=$reuse_tries hit=${reuse_hit:--} $(grep '^REUSE_DONE' "$EV/bwrite.txt" | tail -1 | grep -oE 'hit_file=[^ ]+') last_g=[$(tail -1 "$EV/g_extents.txt" | sed -n 's/.* g=\[\([^]]*\)\].*/\1/p')] overlap_bytes=${overlap:--}"
else
    timeout 30 "$SSH" "$BA" "python3 -c \"
import os
fd = os.open('$F', os.O_WRONLY)
n = os.pwrite(fd, b'B' * 65536, 0)
os.fsync(fd)
os.close(fd)
print('BWRITE_OK', n)\"" < /dev/null > "$EV/bwrite.txt" 2>&1
    bw_rc=$?
    t_bwrite=$(date +%s.%N)
    [ "$bw_rc" = 0 ] && ! grep -q '^BWRITE_OK 65536' "$EV/bwrite.txt" && bw_rc=1
    [ "$bw_rc" = 0 ] || invalid "B could not rewrite F (rc=$bw_rc): $(head -2 "$EV/bwrite.txt" | tr '\n' ' ')"
fi

# PARK: the park's end on A (at most PARK_MS + 30 s from here), and whether it came after B's
# write ended (on A's clock, through its WMM_CLOCK offset)
if [ "$psite" != 0 ]; then
    dl=$(( $(date +%s) + PARK_MS / 1000 + 30 ))
    while [ "$(date +%s)" -lt "$dl" ]; do
        timeout 10 "$SSH" "$AA" "dmesg --time-format=iso | sed -n '/$MARK/,\$p' | grep -a 'P-DBG-READ-PARK end site=$psite '" < /dev/null > "$EV/park_end.txt" 2>/dev/null
        grep -q 'P-DBG-READ-PARK end' "$EV/park_end.txt" && break
        sleep 2
    done
    grep -q 'P-DBG-READ-PARK end' "$EV/park_end.txt" || invalid "the park on A did not end within PARK_MS + 30 s of B's write"
    pe_sd=$(sed -n 's/.* shutdown=\([01]\) .*/\1/p' "$EV/park_end.txt" | head -1)
    pe_after=$(python3 -c 'import sys, datetime
iso = sys.argv[1].replace(",", ".")
t = datetime.datetime.fromisoformat(iso).timestamp()
print(1 if t > float(sys.argv[2]) + float(sys.argv[3] or 0) / 1000 else 0)' "$(awk '{print $1}' "$EV/park_end.txt" | head -1)" "$t_bwrite" "${offA:-0}" 2>/dev/null)
    echo "WMM_PARK_END $(cut -c1-300 "$EV/park_end.txt" | head -1) after_bwrite=${pe_after:--}"
fi

sleep 3
timeout 10 "$SSH" "$AA" "cat $RLOG; echo A_NOW=\$(date +%s.%N); kill -0 $rpid 2>/dev/null && echo ALIVE=1 || echo ALIVE=0" < /dev/null > "$EV/reader_post.txt" 2>&1
alive=$(sed -n 's/^ALIVE=\([01]\).*/\1/p' "$EV/reader_post.txt" | tail -1)
reader_rc=$(sed -n 's/^READER_EXIT rc=\([0-9]*\).*/\1/p' "$EV/reader_post.txt" | tail -1)
last_t=$(grep -E '^READER_(BEAT|CHANGE|READY)' "$EV/reader_post.txt" | tail -1 | sed -n 's/.* t=\([0-9.]*\).*/\1/p')
# loads after B's write, on A's clock: B's write ended at t_bwrite on the host's
after_bw=$(python3 -c 'import sys
tb = float(sys.argv[1]) + float(sys.argv[2] or 0) / 1000
n = 0
for line in open(sys.argv[3]):
    f = line.split()
    if f and f[0] in ("READER_BEAT", "READER_CHANGE"):
        t = float(f[1].split("=")[1])
        n += t > tb
print(n)' "$t_bwrite" "${offA:-0}" "$EV/reader_post.txt" 2>/dev/null)
saw_b=$(grep -E '^READER_(BEAT|CHANGE)' "$EV/reader_post.txt" | grep -c 'bytes=[A-Z]*B')
# PARK=read: what the parked read() returned
readr=$(grep '^READR_DONE' "$EV/reader_post.txt" | tail -1 | grep -oE 'rc=[0-9]+ errno=[0-9]+ F=[0-9]+ G=[0-9]+ zero=[0-9]+ other=[0-9]+')

for n in A B; do
    addr=$AA; [ "$n" = B ] && addr=$BA
    timeout 20 "$SSH" "$addr" "dmesg --time-format=iso | sed -n '/$MARK/,\$p'" < /dev/null > "$EV/kmsg_$n.txt" 2>/dev/null
done
stamp_t=$(grep -a -m1 'P163-WITHDRAW-STAMP' "$EV/kmsg_A.txt" | awk '{print $1}')
readstop_t=$(grep -a -m1 'P-WITHDRAW-READSTOP' "$EV/kmsg_A.txt" | awk '{print $1}')
recov_t=$(grep -a -m1 -E 'P163-RECOVERY-COMPLETE|foreign replay of slot [0-9]+ complete' "$EV/kmsg_B.txt" | awk '{print $1}')
grep -a -m1 'P-WITHDRAW-READSTOP' "$EV/kmsg_A.txt" | sed 's/^/WMM_READSTOP /' | cut -c1-400
hits=$(( $(grep -a -c -E 'BUG:|Oops|hung_task|blocked for more than' "$EV/kmsg_A.txt" "$EV/kmsg_B.txt" | awk -F: '{s += $NF} END {print s + 0}') + $(grep -a -c 'Corruption' "$EV/kmsg_B.txt") ))

c1=$(cnt)
read -r r0 u0 f0 <<< "$c0"
read -r r1 u1 f1 <<< "$c1"
d_ref=$(( ${r1:-0} - ${r0:-0} )); d_runs=$(( ${u1:-0} - ${u0:-0} )); d_files=$(( ${f1:-0} - ${f0:-0} ))
c21=$(cnt2)
read -r rr0 tw0 tk0 <<< "$c20"
read -r rr1 tw1 tk1 <<< "$c21"
d_rr=$(d2 "${rr0:-}" "${rr1:-}"); d_tw=$(d2 "${tw0:-}" "${tw1:-}"); d_tk=$(d2 "${tk0:-}" "${tk1:-}")
transit_kill=$(grep -a -c 'P-WITHDRAW-TRANSIT-KILL' "$EV/kmsg_A.txt")

cleanup
lap_line
if [ "${hits:-0}" -gt 0 ]; then
    echo "WMM_INTEGRITY hits=$hits -- read $EV/kmsg_A.txt and $EV/kmsg_B.txt"
fi
if [ "$PARK" = read ]; then
    [ -n "$readr" ] || { echo "RESULT: INVALID the parked read on $A reported nothing (alive=${alive:--} rc=${reader_rc:--})"; exit 4; }
    [ "${pe_after:-0}" = 1 ] || { echo "RESULT: INVALID the park ended before B's write of G ended, so the read could not meet G"; exit 4; }
    rr_err=$(sed -n 's/.*errno=\([0-9]*\).*/\1/p' <<<"$readr")
    rr_rc=$(sed -n 's/^rc=\([0-9]*\).*/\1/p' <<<"$readr")
    rr_g=$(sed -n 's/.* G=\([0-9]*\).*/\1/p' <<<"$readr")
    rr_z=$(sed -n 's/.* zero=\([0-9]*\).*/\1/p' <<<"$readr")
    rr_o=$(sed -n 's/.* other=\([0-9]*\).*/\1/p' <<<"$readr")
    if [ "${rr_err:-0}" != 0 ]; then
        echo "RESULT: REFUSED the parked read on $A failed with errno $rr_err (overlap_bytes=${overlap:--})"
        exit 0
    fi
    if [ $(( ${rr_g:-0} + ${rr_z:-0} + ${rr_o:-0} )) -gt 0 ]; then
        echo "RESULT: LEAK the parked read on $A returned $rr_rc bytes, of them G=$rr_g zero=$rr_z other=$rr_o that F never held (overlap_bytes=${overlap:--})"
        exit 0
    fi
    if [ "${overlap:-0}" -gt 0 ]; then
        echo "RESULT: CLEAN the parked read on $A returned $rr_rc bytes of F only, although G holds ${overlap} bytes of F's old blocks"
        exit 0
    fi
    echo "RESULT: INVALID G holds none of F's old blocks and the read returned F's bytes only: the reuse did not happen"
    exit 4
fi
if [ "${after_bw:-0}" -ge 1 ]; then
    echo "RESULT: STALE the reader on $A loaded F after $B had recovered $A and rewritten F ($after_bw loads logged after the write, saw_b=$saw_b, alive=${alive:--} rc=${reader_rc:--})"
    exit 0
fi
if [ "${alive:-1}" = 0 ] && [ "${reader_rc:-}" = 135 ]; then
    echo "RESULT: STOPPED the reader on $A died of SIGBUS (exit 135); its last logged load at $last_t on $A's clock"
    exit 0
fi
if [ "${alive:-1}" = 0 ] && [ "${reader_rc:-}" = 137 ] && [ "${transit_kill:-0}" -ge 1 ]; then
    echo "RESULT: STOPPED the reader on $A was killed by the withdrawal (exit 137, P-WITHDRAW-TRANSIT-KILL x$transit_kill, transit_killed_delta=${d_tk:--}); its last logged load at ${last_t:--} on $A's clock"
    exit 0
fi
echo "RESULT: INVALID the reader ended neither way (alive=${alive:--} rc=${reader_rc:--} loads_after_bwrite=${after_bw:--})"
exit 4
