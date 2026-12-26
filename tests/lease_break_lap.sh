#!/bin/bash
# tests/lease_break_lap.sh <configuration>
#
# D-FILE-LEASES-ARE-NODE-LOCAL-A-LEASE-HOLDER-IS-NOT-BROKEN-BY-ANOTHER-NODES-OPEN's reproducer, and the
# acceptance lap of its fix: whether a file lease (fcntl F_SETLEASE, the call Samba's kernel oplocks make, and
# the VFS path nfsd's delegations take) that one node's process holds on a file of the shared mount is broken
# when a process on the other node opens the file in conflict -- its holder told by SIGIO before that open
# proceeds -- or is refused outright.  A lease granted and never broken is the defect: a holder caching under
# it serves data the other node changed, and writes its cached copy over that node's.
#
# Its two nodes are the VM pool's: a lap queue with '#@pool 2' (tests/lap_queue.sh) takes them for its life
# and hands them over in MXFS_POOL_NODES, and the prep runs on them as run.sh --pool does (MXFS_EXTRA_MODARGS
# from the queue line reaches its module load).  The node side is tests/lease_probe.py, run from the rig
# tree every rig node mounts at /src/mxfs.
#
# A fresh prep of the pair at <configuration>; each node's arm read (srcversion, dbg_lease_node_local, or
# 'absent' on a build without it; lease_refused_n; /proc/sys/fs/leases-enable); a kernel-log mark on both;
# four files made on A; then, each check with what it WANTS written here before any lap ran:
#   L0  the control, on A alone: A holds a read lease on F0 for HOLD_S; a second process on A opens F0 for
#       writing.  A lease granted there must be broken (LSE_BROKEN): the probe sees a break when one comes,
#       so 'not broken' in L1-L3 means no break came.  Granted and not broken: INVALID.  Refused: n/a.
#   L1  A holds a read lease on F1 for HOLD_S; B opens F1 for writing and writes.
#   L2  A holds a write lease on F2 for HOLD_S; B opens F2 read-only.
#   L3  B holds a read lease on F3 for HOLD_S; A opens F3 for writing and writes.
#       Each of L1-L3 WANTS: the holder's lease refused, or the holder broken (LSE_BROKEN) during its hold.
#       FAIL: the lease granted and never broken while the other node's open went through.
#   COUNT  on each node whose lease was refused, lease_refused_n rose by exactly its refusals: the refusal
#       came from MXFS's ->setlease, not the VFS (leases-enable 0) or anything else.  n/a where the counter is
#       absent.
# Every check's line: LSE_CHECK id= want= got= verdict=PASS|FAIL.  Then both nodes' kernel logs from the
# mark: any BUG:/Oops/hung task/'blocked for more than'/Corruption line is an integrity hit.
#
# What each arm predicts, written before any lap ran:
#   dbg_lease_node_local=0 (the fix's default): L0 n/a; L1 L2 L3 PASS (refused, errno EINVAL); COUNT PASS (A +3,
#     B +1).  RESULT: PASS checks=4.
#   dbg_lease_node_local=1, or absent (a build from before the fix): L0 broken (the control holds); L1 L2 L3 FAIL
#     (granted, never broken; the breaker's open returned at once); COUNT PASS (+0) or n/a.
#     RESULT: FAIL failed=L1,L2,L3.
#
#   RESULT: PASS checks=<n>           every check PASS, no integrity hit
#   RESULT: FAIL failed=<ids> ...     any check FAIL, or an integrity hit (the ids name the checks)
#   RESULT: INVALID <why>             the lap could not measure (a node had no mount, the two nodes loaded
#                                     different arms, a holder printed nothing, the control saw no break)
# Exit: 0 PASS, 1 FAIL, 3 the prep failed, 4 INVALID, 2 usage.
#
# Bound for a lap queue line (derived): run.sh's prep_cluster budget 300 s (as tests/plock_exclusion_lap.sh);
# the arm reads and marks 2 x 10 s; the directory and its files, and B's listing, 2 x 20 s; L0-L3 each: the
# holder's start 10 s and its held poll 12 s, the breaker's open 70 s at most (its node-side bound 60 s, a
# lease-break-time's 45 s and margin; a refused or node-local lease lets it through at once), the holder's
# end HOLD_S + 15 = 23 s (115 s each, 460 s); the counters again 2 x 10 s; two kernel-log pulls 2 x 20 s; two
# unmounts 2 x 40 s.  300 + 20 + 40 + 460 + 20 + 40 + 80 = 960 s, so 960.  A healthy lap takes ~300 s of prep
# plus ~4 x (HOLD_S + ~6) s of checks.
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
HOLD_S=8
MNT=${MXFS_MNT:-/mnt/shared}
SSH=tools/mxfs_sshpass.sh
PROBE="python3 /src/mxfs/tests/lease_probe.py"
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/lease_break/${stamp}_${CONFIG//\//-}_${A}-${B}"
mkdir -p "$EV" || { echo "RESULT: INVALID cannot make $EV"; exit 2; }
MARK="LSE-$stamp-$$"
DIR="$MNT/lse_$stamp"
echo "LSE_LAP_START config=$CONFIG A=$A B=$B evidence=$EV $(date -u +%FT%TZ)"

failed=""
nchk=0
check() {  # <id> <want> <got> <verdict PASS|FAIL>
    nchk=$((nchk + 1))
    [ "$4" = PASS ] || failed="$failed${failed:+,}$1"
    echo "LSE_CHECK id=$1 want=[$2] got=[$3] verdict=$4"
}
rcmd() {  # <addr> <seconds> <outfile> <command>: one remote command, its capture kept
    timeout "$2" "$SSH" "$1" "$4" < /dev/null > "$3" 2>&1
}
lse() {  # <file>: the probe's own line(s), never the ssh client's chatter
    grep -a '^LSE_' "$1" | tr '\n' ' ' | sed 's/ $//'
}
addr_of() {  # <A|B>
    if [ "$1" = A ]; then echo "$AA"; else echo "$BA"; fi
}
field() {  # <file> <name>: the value of name= on the file's LSE_ARM line
    grep -a '^LSE_ARM' "$1" | tail -1 | grep -o "$2=[^ ]*" | cut -d= -f2
}

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1
prep_rc=$?
tail -3 "$EV/prep.log"
[ "$prep_rc" = 0 ] || { echo "RESULT: INVALID prep failed (rc=$prep_rc)"; exit 3; }

arm_read() {  # <A|B> <outfile> [mark]: the node's arm and refusal count, and the kernel-log mark when given
    local m=""
    [ -n "${3:-}" ] && m="; echo '$3' > /dev/kmsg"
    rcmd "$(addr_of "$1")" 10 "$2" "echo LSE_ARM dev=\$(findmnt -n -o SOURCE $MNT) srcversion=\$(cat /sys/module/mxfs/srcversion) dbg_lease_node_local=\$(cat /sys/module/mxfs/parameters/dbg_lease_node_local 2>/dev/null || echo absent) lease_refused_n=\$(cat /sys/module/mxfs/parameters/lease_refused_n 2>/dev/null || echo absent) leases_enable=\$(cat /proc/sys/fs/leases-enable) lease_break_time=\$(cat /proc/sys/fs/lease-break-time)$m"
}
for n in A B; do
    arm_read $n "$EV/arm0_$n.txt" "$MARK"
done
echo "LSE_ARMS A: $(lse "$EV/arm0_A.txt") B: $(lse "$EV/arm0_B.txt")"
[ -n "$(field "$EV/arm0_A.txt" dev | grep '^/')" ] && [ -n "$(field "$EV/arm0_B.txt" dev | grep '^/')" ] || { echo "RESULT: INVALID a node had no mount after the prep"; exit 4; }
armA=$(field "$EV/arm0_A.txt" dbg_lease_node_local)
armB=$(field "$EV/arm0_B.txt" dbg_lease_node_local)
[ -n "$armA" ] && [ "$armA" = "$armB" ] || { echo "RESULT: INVALID the nodes loaded different arms: dbg_lease_node_local A=[$armA] B=[$armB]"; exit 4; }

rcmd "$AA" 20 "$EV/setup_A.txt" "mkdir -p $DIR && for f in F0 F1 F2 F3; do echo v1 > $DIR/\$f; done && sync && echo LSE_SETUP_OK"
grep -aq '^LSE_SETUP_OK' "$EV/setup_A.txt" || { echo "RESULT: INVALID the files were not made on A: $(tail -2 "$EV/setup_A.txt" | tr '\n' ' ')"; exit 4; }
rcmd "$BA" 20 "$EV/setup_B.txt" "echo LSE_SEEN=\$(ls $DIR | wc -l)"
grep -aq '^LSE_SEEN=4' "$EV/setup_B.txt" || { echo "RESULT: INVALID B does not see A's four files: $(lse "$EV/setup_B.txt")"; exit 4; }

refused_A=0
refused_B=0
hold_start() {  # <tag> <A|B> <file> <type>: the holder in the background; 0 once it holds or was refused
    local o="/root/lse_${stamp}_$1.out"
    rcmd "$(addr_of "$2")" 10 "$EV/hold_$1_start.txt" "nohup timeout $(( HOLD_S + 30 )) $PROBE hold $DIR/$3 $4 $HOLD_S > $o 2>&1 < /dev/null & echo LSE_BG=\$!"
    rcmd "$(addr_of "$2")" 12 "$EV/hold_$1_held.txt" "for i in \$(seq 1 50); do grep -q -E 'LSE_(HELD|LEASE)' $o 2>/dev/null && break; sleep 0.2; done; cat $o"
    grep -aq -E '^LSE_(HELD|LEASE refused)' "$EV/hold_$1_held.txt"
}
hold_end() {  # <tag> <A|B>: the holder's end, read back
    local o="/root/lse_${stamp}_$1.out"
    rcmd "$(addr_of "$2")" $(( HOLD_S + 15 )) "$EV/hold_$1_end.txt" "for i in \$(seq 1 $(( (HOLD_S + 10) * 5 ))); do grep -q -E 'LSE_(RELEASED|LEASE refused)' $o 2>/dev/null && break; sleep 0.2; done; cat $o; rm -f $o"
}
breaker() {  # <tag> <A|B> <file> <rd|wr>: one conflicting open, bounded on the node
    rcmd "$(addr_of "$2")" 70 "$EV/open_$1.txt" "timeout 60 $PROBE open $DIR/$3 $4; echo LSE_OPEN_RC=\$?"
}
# one check: the holder on <holder>, the breaker on <breaker>; prints its outcome word
# (refused, broken, not_broken, none) after the LSE_CHECK line it may write
run_one() {  # <id> <holder A|B> <file> <type> <breaker A|B> <mode>
    local id=$1 t=$(echo "$1" | tr 'A-Z' 'a-z') hl bl
    if ! hold_start "$t" "$2" "$3" "$4"; then
        hold_end "$t" "$2"
        echo "none"
        return
    fi
    breaker "$t" "$5" "$3" "$6"
    hold_end "$t" "$2"
    hl=$(lse "$EV/hold_${t}_end.txt")
    bl=$(lse "$EV/open_$t.txt")
    echo "LSE_RUN $id holder=$2 type=$4 breaker=$5 mode=$6: holder [$hl] breaker [$bl]" >&2
    case $hl in
        *"LSE_LEASE refused"*) echo "refused" ;;
        *"LSE_BROKEN"*) echo "broken" ;;
        *"LSE_NOT_BROKEN"*) echo "not_broken" ;;
        *) echo "none" ;;
    esac
}

# L0 the control: a same-node open must break a granted lease
o0=$(run_one L0 A F0 rd A wr 2>"$EV/run_l0.txt")
cat "$EV/run_l0.txt"
case $o0 in
    refused) refused_A=$((refused_A + 1)); echo "LSE_CONTROL L0 n/a: the lease was refused" ;;
    broken) echo "LSE_CONTROL L0 ok: a same-node open broke the lease" ;;
    not_broken) echo "RESULT: INVALID the control's lease was granted and a same-node open did not break it: the probe cannot see a break (evidence=$EV)"; exit 4 ;;
    *) echo "RESULT: INVALID the control's holder printed nothing: $(lse "$EV/hold_l0_held.txt") (evidence=$EV)"; exit 4 ;;
esac

for spec in "L1 A F1 rd B wr" "L2 A F2 wr B rd" "L3 B F3 rd A wr"; do
    set -- $spec
    o=$(run_one "$1" "$2" "$3" "$4" "$5" "$6" 2>"$EV/run_$1.txt")
    cat "$EV/run_$1.txt"
    want="the $4 lease on $2 refused, or broken by $5's $6 open"
    case $o in
        refused)
            [ "$2" = A ] && refused_A=$((refused_A + 1)) || refused_B=$((refused_B + 1))
            check "$1" "$want" "refused: $(grep -a -o 'LSE_LEASE refused[^ ]* [^ ]* [^ ]*' "$EV/hold_$(echo "$1" | tr 'A-Z' 'a-z')_end.txt")" PASS ;;
        broken)
            check "$1" "$want" "broken: $(lse "$EV/hold_$(echo "$1" | tr 'A-Z' 'a-z')_end.txt")" PASS ;;
        not_broken)
            check "$1" "$want" "granted, never broken; $5's open: $(lse "$EV/open_$(echo "$1" | tr 'A-Z' 'a-z').txt")" FAIL ;;
        *)
            echo "RESULT: INVALID $1's holder printed nothing: $(lse "$EV/hold_$(echo "$1" | tr 'A-Z' 'a-z')_held.txt") (evidence=$EV)"; exit 4 ;;
    esac
done

for n in A B; do
    arm_read $n "$EV/arm1_$n.txt"
done
echo "LSE_ARMS_AFTER A: $(lse "$EV/arm1_A.txt") B: $(lse "$EV/arm1_B.txt")"
c0A=$(field "$EV/arm0_A.txt" lease_refused_n); c1A=$(field "$EV/arm1_A.txt" lease_refused_n)
c0B=$(field "$EV/arm0_B.txt" lease_refused_n); c1B=$(field "$EV/arm1_B.txt" lease_refused_n)
if [ "$c0A" = absent ] || [ "$c0B" = absent ] || [ -z "$c1A" ] || [ -z "$c1B" ]; then
    echo "LSE_COUNT n/a: lease_refused_n A=[$c0A..$c1A] B=[$c0B..$c1B] (refusals A=$refused_A B=$refused_B)"
else
    dA=$(( c1A - c0A )); dB=$(( c1B - c0B ))
    if [ "$dA" = "$refused_A" ] && [ "$dB" = "$refused_B" ]; then
        check COUNT "lease_refused_n rose by each node's refusals: A $refused_A B $refused_B" "A +$dA B +$dB" PASS
    else
        check COUNT "lease_refused_n rose by each node's refusals: A $refused_A B $refused_B" "A +$dA B +$dB" FAIL
    fi
fi

for n in A B; do
    rcmd "$(addr_of $n)" 20 "$EV/kmsg_$n.txt" "dmesg | sed -n '/$MARK/,\$p'"
done
hits=$(grep -a -c -E 'BUG:|Oops|hung_task|blocked for more than|Corruption' "$EV/kmsg_A.txt" "$EV/kmsg_B.txt" | awk -F: '{s += $NF} END {print s + 0}')
echo "LSE_INTEGRITY hits=$hits -- read $EV/kmsg_A.txt and $EV/kmsg_B.txt"
[ "$hits" = 0 ] || failed="$failed${failed:+,}integrity"
for n in A B; do
    rcmd "$(addr_of $n)" 40 "$EV/umount_$n.txt" "timeout 35 umount $MNT; echo LSE_UMOUNT_RC=\$?"
done
echo "LSE_UMOUNT A: $(lse "$EV/umount_A.txt") B: $(lse "$EV/umount_B.txt")"

if [ -z "$failed" ]; then
    echo "RESULT: PASS checks=$nchk arm=dbg_lease_node_local=$armA evidence=$EV"
    exit 0
fi
echo "RESULT: FAIL failed=$failed (of $nchk checks) arm=dbg_lease_node_local=$armA evidence=$EV"
exit 1
