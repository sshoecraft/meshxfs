#!/bin/bash
# tests/plock_exclusion_lap.sh <configuration>
#
# D-POSIX-AND-FLOCK-LOCKS-ARE-NODE-LOCAL-TWO-NODES-HOLD-ONE-EXCLUSIVE-LOCK's reproducer, and the acceptance
# lap of its fix: whether a lock one node's process holds on a file of the shared mount excludes a
# process on the other node, for flock(), POSIX (fcntl F_SETLK/F_SETLKW/F_GETLK) and OFD (F_OFD_*) locks.
#
# Its two nodes are the VM pool's: a lap queue with '#@pool 2' (tests/lap_queue.sh) takes them for its
# life and hands them over in MXFS_POOL_NODES, and the prep runs on them as run.sh --pool does.  The
# first is A (it holds), the second B (it contends).  The node side is tests/plock_probe.py, run from the
# rig tree every rig node mounts at /src/mxfs.
#
# A fresh prep of the pair at <configuration>, a kernel-log mark on both, a directory of five files made
# on A, then, each check with what it WANTS written here before any lap ran:
#   C1  A holds flock(LOCK_EX) on F1 for 8 s.  B: flock(LOCK_EX|LOCK_NB) -> busy (C1a);
#       flock(LOCK_SH|LOCK_NB) -> busy (C1b).
#   C2  A holds a POSIX write lock on byte 0 of F2 for 8 s.  B: F_SETLK write byte 0 -> busy (C2a);
#       F_GETLK write byte 0 -> reports a write lock (C2b); F_SETLK write byte 10 -> got (C2c, a range
#       no lock covers: POSIX grants it).
#   C3  A holds an OFD read lock on byte 100 of F3 for 8 s (QEMU's image lock shape).  B: F_OFD_SETLK read
#       byte 100 -> got (C3a, shared); F_OFD_GETLK write byte 200 -> unlocked (C3b, nothing holds 200);
#       F_OFD_GETLK write byte 100 -> reports a read lock (C3c).
#   C4  A holds a POSIX write lock on all of F4 for 6 s.  B: F_SETLKW write on all of F4 -> got, after
#       waiting at least 2500 ms (it began within ~2 s of A's hold) and at most A's hold + 2000 ms (C4).
#   C5  A holds flock(LOCK_EX) on F5 for 6 s.  B: flock(LOCK_EX) blocking -> got, waited as C4 (C5).
#   C6  A and B at once, 500 rounds each on F6's counter block: lockf(LOCK_EX) on the whole file, O_DIRECT
#       read, write value+1 with fsync, unlock, every value written logged.  Read on the host: every value
#       1..1000 written exactly once (C6: values_written_twice_or_more=0 missing=0).  Each node's run is
#       bounded at COUNTER_S (default 10 s, see the bound); a run that overran is a pace failure and its
#       missing values are not read as lost updates (a killed round can raise the counter unlogged).
#   C7  C6 with flock(LOCK_EX) in place of lockf, on F7's counter block (C7: the same two counts).
# Every check's line: PLK_CHECK id= want= got= verdict=PASS|FAIL.  Then both nodes' kernel logs from the
# mark: any BUG:/Oops/hung task/'blocked for more than'/Corruption line is an integrity hit.
#
# With no .lock/.flock in xfs_file_operations the record predicts C1a C1b C2a C2b C3c C4 C5 C6 C7 FAIL
# and C2c C3a C3b PASS: every lock is node-local, so B is granted everything and sees nothing of A's.
# With the flock handler and cluster_flock=1 (MXFS_EXTRA_MODARGS on the queue line), C1a C1b C5 C7 PASS
# while POSIX and OFD locks stay node-local.
#
#   RESULT: PASS checks=15            every check PASS, no integrity hit
#   RESULT: FAIL failed=<ids> ...     any check FAIL, or an integrity hit (the ids name the checks)
#   RESULT: INVALID <why>             the lap could not measure (a node unmounted, a holder never held)
#
# Exit: 0 PASS, 1 FAIL, 3 the prep failed, 4 INVALID, 2 usage.
#
# Bound for a lap queue line (derived): run.sh's prep_cluster budget 300 s; devices and marks 4 x 10 s;
# the directory and its files 2 x 20 s; C1-C3 each: the holder's start and held poll 10 + 12 s, B's
# commands 3 x 10 s, the holder's end H + 10 = 18 s (70 s each, 210 s); C4/C5 each: 10 + 12 s, B's wait
# 20 s, the end 16 s (58 s each, 116 s); C6 and C7 each: both runs COUNTER_S + 10 s at once, two ledger
# pulls 2 x 20 s (60 s each at COUNTER_S=10, 120 s; both counter blocks are made with the directory);
# two kernel-log pulls 2 x 20 s; two unmounts 2 x 40 s.
# 300 + 40 + 40 + 210 + 116 + 120 + 40 + 80 = 946 s, so 950.
#
# COUNTER_S, the counter's pace assertion: single-node XFS on the rig's LUNs ran integ-soak's same
# round (lock, O_DIRECT read, write + fsync, unlock) at 547 a second (integrity results v-sata/xfs/1n
# 20261102T185243Z: 984112 in 1800 s); 1000 rounds is 1.8 s, twice that 3.7 s, plus ~1 s for ssh and
# python3 starting on each node and the lock layer's first acquires: 5 s.  The default 10 s is twice
# that, so a first measurement of the fix is not cut short; a run past 5 s is recorded as over the 2x
# ceiling on its own line (PLK_PACE) whatever the verdict.
set -u
CONFIG=${1:-}
[ -n "$CONFIG" ] || { echo "RESULT: INVALID usage: $0 <configuration> (its two nodes are the pool's, MXFS_POOL_NODES)"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: INVALID no pool nodes: run it from a lap queue with '#@pool 2' (tests/lap_queue.sh)"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
IFS=, read -r A B extra <<<"$MXFS_POOL_NODES"
[ -n "$A" ] && [ -n "$B" ] && [ -z "${extra:-}" ] || { echo "RESULT: INVALID the pool handed [$MXFS_POOL_NODES], not two nodes"; exit 2; }
AA=$(tools/mxfs_lab.sh addr "$A") && BA=$(tools/mxfs_lab.sh addr "$B") || { echo "RESULT: INVALID no address for $A or $B"; exit 2; }
eval "$(python3 tools/configuration.py shell "$CONFIG")" || { echo "RESULT: INVALID not a configuration: $CONFIG"; exit 2; }
[ "$CFG_NODES" = 2 ] || { echo "RESULT: INVALID $CONFIG is not a 2-node configuration"; exit 2; }
COUNTER_S=${COUNTER_S:-10}
case $COUNTER_S in ''|*[!0-9]*|0) echo "RESULT: INVALID COUNTER_S must be a positive whole number of seconds: $COUNTER_S"; exit 2 ;; esac
COUNTER_N=500
PACE_S=5
MNT=${MXFS_MNT:-/mnt/shared}
SSH=tools/mxfs_sshpass.sh
PROBE="python3 /src/mxfs/tests/plock_probe.py"
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/plock_exclusion/${stamp}_${CONFIG//\//-}_${A}-${B}"
mkdir -p "$EV" || { echo "RESULT: INVALID cannot make $EV"; exit 2; }
MARK="PLK-$stamp-$$"
DIR="$MNT/plk_$stamp"
echo "PLK_LAP_START config=$CONFIG A=$A B=$B evidence=$EV $(date -u +%FT%TZ)"

failed=""
nchk=0
check() {  # <id> <want> <got> <verdict PASS|FAIL>
    nchk=$((nchk + 1))
    [ "$4" = PASS ] || failed="$failed${failed:+,}$1"
    echo "PLK_CHECK id=$1 want=[$2] got=[$3] verdict=$4"
}
rcmd() {  # <addr> <seconds> <outfile> <command>: one remote command, its capture kept
    timeout "$2" "$SSH" "$1" "$4" < /dev/null > "$3" 2>&1
}
plk() {  # <file>: the probe's own line(s), never the ssh client's chatter
    grep -a '^PLK_' "$1" | tr '\n' ' ' | sed 's/ $//'
}

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1
prep_rc=$?
tail -3 "$EV/prep.log"
[ "$prep_rc" = 0 ] || { echo "RESULT: INVALID prep failed (rc=$prep_rc)"; exit 3; }

for n in A B; do
    addr=$AA; [ "$n" = B ] && addr=$BA
    # the arm this node loaded (each switch, 'absent' on a build without it)
    # and whether its lock records came up at mount (P-PLOCK-READY or
    # P-PLOCK-UNAVAILABLE, printed before the mark, so read here)
    rcmd "$addr" 10 "$EV/dev_$n.txt" "echo PLK_DEV=\$(findmnt -n -o SOURCE $MNT) srcversion=\$(cat /sys/module/mxfs/srcversion) cluster_flock=\$(cat /sys/module/mxfs/parameters/cluster_flock 2>/dev/null || echo absent) cluster_plock=\$(cat /sys/module/mxfs/parameters/cluster_plock 2>/dev/null || echo absent); dmesg | grep -a -E 'P-PLOCK-(READY|UNAVAILABLE)' | tail -1 | sed 's/^/PLK_PLOCK_STATE /'; echo '$MARK' > /dev/kmsg"
done
echo "PLK_DEVICES A: $(plk "$EV/dev_A.txt") B: $(plk "$EV/dev_B.txt")"
grep -aq '^PLK_DEV=/' "$EV/dev_A.txt" && grep -aq '^PLK_DEV=/' "$EV/dev_B.txt" || { echo "RESULT: INVALID a node had no mount after the prep"; exit 4; }

rcmd "$AA" 20 "$EV/setup_A.txt" "mkdir -p $DIR && for f in F1 F2 F3 F4 F5; do : > $DIR/\$f; done && $PROBE counter-init $DIR/F6 && $PROBE counter-init $DIR/F7 && sync && echo PLK_SETUP_OK"
grep -aq '^PLK_SETUP_OK' "$EV/setup_A.txt" || { echo "RESULT: INVALID the files were not made on A: $(tail -2 "$EV/setup_A.txt" | tr '\n' ' ')"; exit 4; }
rcmd "$BA" 20 "$EV/setup_B.txt" "ls $DIR | tr '\n' ' '; echo; echo PLK_SEEN=\$(ls $DIR | wc -l)"
grep -aq '^PLK_SEEN=7' "$EV/setup_B.txt" || { echo "RESULT: INVALID B does not see A's seven files: $(plk "$EV/setup_B.txt")"; exit 4; }

hold_start() {  # <tag> <file> <kind> <type> <start> <len> <secs>: A's holder in the background; 0 once it holds
    local o="/root/plk_${stamp}_$1.out"
    rcmd "$AA" 10 "$EV/hold_$1_start.txt" "nohup timeout $(( $7 + 30 )) $PROBE hold $DIR/$2 $3 $4 $5 $6 $7 > $o 2>&1 < /dev/null & echo PLK_BG=\$!"
    rcmd "$AA" 12 "$EV/hold_$1_held.txt" "for i in \$(seq 1 50); do grep -q PLK_HELD $o 2>/dev/null && break; sleep 0.2; done; cat $o"
    grep -aq '^PLK_HELD' "$EV/hold_$1_held.txt"
}
hold_end() {  # <tag> <secs>: the holder's release, read back
    local o="/root/plk_${stamp}_$1.out"
    rcmd "$AA" $(( $2 + 10 )) "$EV/hold_$1_end.txt" "for i in \$(seq 1 $(( ($2 + 8) * 5 ))); do grep -q PLK_RELEASED $o 2>/dev/null && break; sleep 0.2; done; cat $o; rm -f $o"
    echo "PLK_HOLDER $1: $(plk "$EV/hold_$1_end.txt")"
}
bcmd() {  # <tag> <args...>: one probe command on B
    local tag=$1; shift
    rcmd "$BA" 10 "$EV/b_$tag.txt" "$PROBE $*"
    plk "$EV/b_$tag.txt"
}
want_busy() {  # <id> <line>
    case $2 in *"PLK_TRY busy"*) check "$1" busy "$2" PASS ;; *) check "$1" busy "${2:-no line}" FAIL ;; esac
}
want_got() {
    case $2 in *"PLK_TRY got"*) check "$1" got "$2" PASS ;; *) check "$1" got "${2:-no line}" FAIL ;; esac
}
want_getlk() {  # <id> <want type> <line>
    case $3 in *"PLK_GETLK"*" type=$2 "*) check "$1" "type=$2" "$3" PASS ;; *) check "$1" "type=$2" "${3:-no line}" FAIL ;; esac
}

# C1 flock exclusion
hold_start c1 F1 flock wr 0 0 8 || { echo "RESULT: INVALID A's flock holder never held: $(plk "$EV/hold_c1_held.txt")"; exit 4; }
want_busy C1a "$(bcmd c1a try $DIR/F1 flock wr 0 0)"
want_busy C1b "$(bcmd c1b try $DIR/F1 flock rd 0 0)"
hold_end c1 8
# C2 POSIX write conflict, F_GETLK, a disjoint range
hold_start c2 F2 posix wr 0 1 8 || { echo "RESULT: INVALID A's POSIX holder never held: $(plk "$EV/hold_c2_held.txt")"; exit 4; }
want_busy C2a "$(bcmd c2a try $DIR/F2 posix wr 0 1)"
want_getlk C2b wrlck "$(bcmd c2b getlk $DIR/F2 posix wr 0 1)"
want_got C2c "$(bcmd c2c try $DIR/F2 posix wr 10 1)"
hold_end c2 8
# C3 OFD shared read, the QEMU probe shape
hold_start c3 F3 ofd rd 100 1 8 || { echo "RESULT: INVALID A's OFD holder never held: $(plk "$EV/hold_c3_held.txt")"; exit 4; }
want_got C3a "$(bcmd c3a try $DIR/F3 ofd rd 100 1)"
want_getlk C3b unlck "$(bcmd c3b getlk $DIR/F3 ofd wr 200 1)"
want_getlk C3c rdlck "$(bcmd c3c getlk $DIR/F3 ofd wr 100 1)"
hold_end c3 8
# C4/C5 a blocking wait ends only with A's release
for c in 4 5; do
    kind=posix; [ "$c" = 5 ] && kind=flock
    hold_start c$c F$c $kind wr 0 0 6 || { echo "RESULT: INVALID A's $kind holder never held: $(plk "$EV/hold_c${c}_held.txt")"; exit 4; }
    line=$(bcmd c$c wait $DIR/F$c $kind wr 0 0 20)
    hold_end c$c 6
    held=$(grep -a -o 'PLK_RELEASED kind=[a-z]* held_ms=[0-9]*' "$EV/hold_c${c}_end.txt" | grep -o '[0-9]*$')
    w=$(echo "$line" | grep -o 'PLK_WAIT got .*waited_ms=[0-9]*' | grep -o '[0-9]*$')
    if [ -n "$w" ] && [ -n "$held" ] && [ "$w" -ge 2500 ] && [ "$w" -le $(( held + 2000 )) ]; then
        check C$c "got after 2500..$(( held + 2000 )) ms" "$line" PASS
    else
        check C$c "got after 2500..$(( ${held:-0} + 2000 )) ms" "${line:-no line} (A held ${held:-?} ms)" FAIL
    fi
done
# C6/C7 the lock-guarded counter, both nodes at once: lockf on F6, flock on F7
counter_check() {  # <id> <file> <kind posix|flock>
    local id=$1 f=$2 kind=$3 n addr ver over ms dups miss total
    for n in A B; do
        addr=$AA; [ "$n" = B ] && addr=$BA
        timeout $(( COUNTER_S + 10 )) "$SSH" "$addr" "timeout $COUNTER_S $PROBE counter $DIR/$f $COUNTER_N /root/plk_${stamp}_${id}_ledger.txt $kind; echo PLK_COUNTER_RC=\$?" < /dev/null > "$EV/counter_${id}_$n.txt" 2>&1 &
    done
    wait
    for n in A B; do
        addr=$AA; [ "$n" = B ] && addr=$BA
        rcmd "$addr" 20 "$EV/ledger_${id}_$n.txt" "cat /root/plk_${stamp}_${id}_ledger.txt; rm -f /root/plk_${stamp}_${id}_ledger.txt"
        echo "PLK_COUNTER_RUN $id $n: $(plk "$EV/counter_${id}_$n.txt")"
    done
    ver=$(python3 tests/plock_probe.py verify "$EV/ledger_${id}_A.txt" "$EV/ledger_${id}_B.txt")
    echo "$id $ver"
    over=0
    for n in A B; do
        grep -aq '^PLK_COUNTER_RC=0' "$EV/counter_${id}_$n.txt" || over=1
        ms=$(grep -a -o 'PLK_COUNTER kind=[a-z]* rounds=[0-9]* wall_ms=[0-9]*' "$EV/counter_${id}_$n.txt" | grep -o '[0-9]*$')
        if [ -z "$ms" ] || [ "$ms" -gt $(( PACE_S * 1000 )) ]; then
            echo "PLK_PACE id=$id node=$n wall_ms=${ms:-none} -- over the 2x-native ceiling of ${PACE_S}000 ms for its share of 1000 rounds"
        fi
    done
    dups=$(echo "$ver" | grep -o 'values_written_twice_or_more=[0-9]*' | grep -o '[0-9]*$')
    miss=$(echo "$ver" | grep -o 'missing=[0-9]*' | grep -o '[0-9]*$')
    total=$(echo "$ver" | grep -o 'increments=[0-9]*' | grep -o '[0-9]*$')
    if [ "$over" = 1 ]; then
        check "$id" "$kind: both runs inside ${COUNTER_S}s, 1000 values once each" "overran: ${ver:-no verify line}" FAIL
    elif [ "${total:-0}" = $(( 2 * COUNTER_N )) ] && [ "${dups:-x}" = 0 ] && [ "${miss:-x}" = 0 ]; then
        check "$id" "$kind: 1000 values once each" "$ver" PASS
    else
        check "$id" "$kind: 1000 values once each" "${ver:-no verify line}" FAIL
    fi
}
counter_check C6 F6 posix
counter_check C7 F7 flock

for n in A B; do
    addr=$AA; [ "$n" = B ] && addr=$BA
    rcmd "$addr" 20 "$EV/kmsg_$n.txt" "dmesg | sed -n '/$MARK/,\$p'"
done
hits=$(grep -a -c -E 'BUG:|Oops|hung_task|blocked for more than|Corruption' "$EV/kmsg_A.txt" "$EV/kmsg_B.txt" | awk -F: '{s += $NF} END {print s + 0}')
echo "PLK_INTEGRITY hits=$hits -- read $EV/kmsg_A.txt and $EV/kmsg_B.txt"
[ "$hits" = 0 ] || failed="$failed${failed:+,}integrity"
for n in A B; do
    addr=$AA; [ "$n" = B ] && addr=$BA
    rcmd "$addr" 40 "$EV/umount_$n.txt" "timeout 35 umount $MNT; echo PLK_UMOUNT_RC=\$?"
done
echo "PLK_UMOUNT A: $(plk "$EV/umount_A.txt") B: $(plk "$EV/umount_B.txt")"

if [ -z "$failed" ]; then
    echo "RESULT: PASS checks=$nchk evidence=$EV"
    exit 0
fi
echo "RESULT: FAIL failed=$failed (of $nchk checks) evidence=$EV"
exit 1
