#!/bin/bash
# tests/samefile_rename_lap.sh <configuration>
#
# D-16CAW-SAMEFILE-RENAMES-BETWEEN-TWO-SHARED-DIRS-TAKE-17-32S-ON-EVERY-NODE: the rename mode of the integrity suite's
# integ-samefile by itself, in minutes instead of a suite row: every node rewrites its own file while the next node
# renames that file back and forth between two directories all nodes share, and reads it after each rename.
#
# One prepared cluster, one run of the workload per arm, in the order given.  An arm is a list of module switches set
# at run time on every node, put back to their earlier values after it:
#   ARMS="base;caw_fair_handoff=0;caw_direct_handoff=0,caw_fair_handoff=0"     (default: "base")
# PROBES="P138-ACQ,P138-BAST" turns those kernel probes on (dynamic debug, thread id on each line) for the whole lap;
# the lines are in kmsg_<node>.txt, and INO <arm> names the two shared directories' inode numbers.
# WATCH=1 (default; disk/caw only) counts what the cluster sends to the one lock sector of the arm's shared directory:
#   SRL_SECTOR <n> slot=<index> reads=.. read_ms=<mean> swaps=.. missed=<compares lost> landed=.. swap_ms=<mean> busy=<
#   summed service time of all of them, seconds, over the arm's seconds>
# PROFILE=1 (default) samples every node's kernel stacks (tests/stack_profile.py) during each arm.
# COUNTERS="a,b" (default: the counters of the switches written for this defect) names module counters read on every
# node before and after each arm: SRL_COUNT <n> <name>=<increase, all nodes> ..., so an arm shows whether the part it
# switches ran at all.  A counter the loaded module does not have is left out.
# SLOW_MS=<n> (default 0): the last node's storage replies are held back n ms each (tools/storage_shape.sh, on the host),
# from the first arm to the last: one node whose path is slower than its peers'.  Its own figures are then printed too:
#   SRL_SLOW <n> node=<name> ops=<its timed operations> slowest=<s> others_per_node=<mean>
#
# Per arm: SRL_ARM <n> [<switches>] ops=<timed renames and reads, all nodes> per_node=<mean> slowest=<s> second=.. p50=..
#   bad=<nodes whose data checks failed> and, with the profile, the commonest stacks of the renaming threads.
# RESULT: PASS every arm ran to its end on every node with its data exact and no operation past 30 s; FAIL names the
# arms that did not; INVALID prep or mount failed.  The comparison between arms is the reader's.
#
# Bound for a queue line: prep 300 + arms x (SECONDS_ARM + 45) + unmount 40 + chk 60.
set -u
CONFIG=${1:?usage: samefile_rename_lap.sh <configuration>}
cd "$(dirname "$0")/.." || exit 2
IFS=, read -r -a NODES <<<"${MXFS_POOL_NODES:-}"
N=${#NODES[@]}
[ "$N" -ge 2 ] || { echo "RESULT: INVALID needs pool nodes (a lap queue with '#@pool <n>')"; exit 2; }
ADDR=(); for n in "${NODES[@]}"; do ADDR+=("$(tools/mxfs_lab.sh addr "$n")") || { echo "RESULT: INVALID no address for $n"; exit 2; }; done
ARMS=${ARMS:-base} SECONDS_ARM=${SECONDS_ARM:-60} PROFILE=${PROFILE:-1} MODE=${MODE:-rename}
PROBES=${PROBES:-} WATCH=${WATCH:-1}
COUNTERS=${COUNTERS:-caw_turn_rel_waits,caw_turn_acq_waits,caw_turn_waited_ms,caw_turn_quiet_n,acq_recall_spent_n,acq_recall_shared_n,dir_lookup_one_lock_n,dir_lookup_drop_short_n,dir_lookup_epoch_moved_n,acq_mode_lowered_n,rel_acq_inflight_abort,lookup_rebind_n,lookup_rebind_agreed_n}
MNT=${MXFS_MNT:-/mnt/shared} SSH=tools/mxfs_sshpass.sh P=/sys/module/mxfs/parameters
ST="python3 /src/mxfs/integrity/node/stampio.py"
WC="reads read_totms caws caw_totms miscmp err"
EV=/mxfs/evidence/samefile_rename/$(date -u +%Y%m%dT%H%M%SZ)_${CONFIG//\//-}_${N}n
mkdir -p "$EV" || { echo "RESULT: INVALID cannot make $EV"; exit 2; }
echo "SRL_START config=$CONFIG nodes=${NODES[*]} mode=$MODE seconds=$SECONDS_ARM arms=[$ARMS] modargs=[${MXFS_EXTRA_MODARGS:-}] evidence=$EV"
on() { timeout "$2" "$SSH" "$1" "$3" < /dev/null; }            # <addr> <seconds> <command>
all() {                                                         # <seconds> <name> <command, K is the node's number>
    local i pids=()
    for i in "${!ADDR[@]}"; do on "${ADDR[$i]}" "$1" "K=$((i + 1)); $3" > "$EV/$2_$((i + 1)).txt" 2>&1 & pids+=($!); done
    wait "${pids[@]}"
}

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1 || { tail -3 "$EV/prep.log"; echo "RESULT: INVALID prep failed"; exit 3; }
all 15 dev "echo DEV=\$(findmnt -n -o SOURCE $MNT); cat /sys/module/mxfs/srcversion"
DEV=$(sed -n 's/^DEV=//p' "$EV/dev_1.txt")
[ "$(grep -l '^DEV=/' "$EV"/dev_*.txt | wc -l)" = "$N" ] || { echo "RESULT: INVALID not mounted everywhere"; exit 4; }

if [ -n "$PROBES" ]; then
    c=""; for p in ${PROBES//,/ }; do c+="echo 'module mxfs format \"$p\" +pt' > /proc/dynamic_debug/control; "; done
    all 15 probes "$c grep -c '\[mxfs\].*=p' /proc/dynamic_debug/control; for p in ${PROBES//,/ }; do echo \$p \$(grep -E \"\$p\" /proc/dynamic_debug/control | grep -c '=pt'); done"
    sed 's/^/  probes on: /' "$EV/probes_1.txt"
fi
if [ "${SLOW_MS:-0}" -gt 0 ]; then
    export SHAPE_NODES=${NODES[$((N - 1))]}
    trap 'tools/storage_shape.sh remove' EXIT
    tools/storage_shape.sh apply "$SLOW_MS" 10000 > "$EV/shape.txt" 2>&1 || { tail -2 "$EV/shape.txt"; echo "RESULT: INVALID could not slow $SHAPE_NODES"; exit 4; }
    grep -a 'APPLY node' "$EV/shape.txt" | cut -c1-200
fi
cnt() { echo "for c in ${COUNTERS//,/ }; do [ -r $P/\$c ] && echo $1 \$c \$(cat $P/\$c); done; "; }  # <CNT0|CNT1>
bad="" a=0
IFS=';' read -r -a LIST <<<"$ARMS"
for arm in "${LIST[@]}"; do
    a=$((a + 1)) set="" put=""
    if [ "$arm" != base ]; then
        for kv in ${arm//,/ }; do set+="cat $P/${kv%%=*} > /run/srl.${kv%%=*}; echo ${kv#*=} > $P/${kv%%=*} || echo SET_FAILED $kv; "; put+="cat /run/srl.${kv%%=*} > $P/${kv%%=*}; "; done
    fi
    D=$MNT/srl/a$a
    on "${ADDR[0]}" 20 "mkdir -p $D && sync" > /dev/null 2>&1
    prof=:; [ "$PROFILE" = 1 ] && prof="python3 /src/mxfs/tests/stack_profile.py $SECONDS_ARM 0.25 python3 > /dev/shm/srl.prof 2>&1 &"
    [ "$prof" = : ] && prof=""
    watch="" unwatch="" slot=""
    if [ "$WATCH" = 1 ] && [[ $CONFIG == */caw/* ]]; then
        slot=$(on "${ADDR[0]}" 40 "i=\$(stat -c %i $D); /src/mxfs/tools/caw_slotdump $DEV --type inode --max 200000 2>/dev/null | grep -E \" ino=\$i \"" 2>/dev/null | grep -oE 'slot=[0-9]+' | head -1 | cut -d= -f2)
        [ -n "$slot" ] && watch="for c in $WC; do echo 0 > $P/caw_watch_\$c; done; echo $slot > $P/caw_watch_slot; " unwatch="echo WATCHED \$(for c in $WC; do cat $P/caw_watch_\$c; done); echo -1 > $P/caw_watch_slot; "
    fi
    all $((SECONDS_ARM + 45)) "a$a.load" "$set $watch $(cnt CNT0) echo SRL-$a > /dev/kmsg; $prof T=\$((K % $N + 1)); $ST samefile --mode $MODE --dir $D --node \$K --target \$T --run srl$a --blocks 64 --seconds $SECONDS_ARM --stall-s 30 | grep -vE '^(W|ACK|NAME|TRUNC|DEL) '; $unwatch $(cnt CNT1) wait; $put cat /dev/shm/srl.prof 2>/dev/null; echo LOAD_END"
    f=("$EV/a$a".load_*.txt)
    on "${ADDR[0]}" 40 "stat -c 'INO $a %i %n' $D $D/*/" 2>&1 | tee "$EV/a$a.ino.txt"
    ops=$(grep -haoE 'SLOWEST INTEG_SAMEFILE_MUTATOR .*' "${f[@]}" | sed -E 's/.* timed_ops=([0-9]+).*/\1/' | awk '{s += $1} END {print s + 0}')
    slow=$(grep -haoE 'SLOWEST INTEG_SAMEFILE_MUTATOR .*' "${f[@]}" | sed -E 's/.* took ([0-9.]+) s timed_ops.*/\1/' | sort -rn | awk '{v[NR] = $1} END {printf "slowest=%s second=%s p50=%s", v[1], v[2], v[int((NR + 1) / 2)]}')
    ends=$(grep -l '^LOAD_END' "${f[@]}" | wc -l) dones=$(grep -l '^SAMEFILE_DONE' "${f[@]}" | wc -l)
    wrong=$(grep -lE '^INTEG_SAMEFILE_.* (missing|torn|stale|foreign|future|gone|error|stall)=[1-9]' "${f[@]}" | wc -l)
    echo "SRL_ARM $a [$arm] ops=$ops per_node=$((ops / N)) $slow ended=$ends/$N done=$dones/$N bad=$wrong $(grep -h SET_FAILED "${f[@]}" | sort -u | tr '\n' ' ')"
    if [ "${SLOW_MS:-0}" -gt 0 ]; then
        so=$(grep -haoE 'SLOWEST INTEG_SAMEFILE_MUTATOR .*' "$EV/a$a.load_$N.txt" | sed -E 's/.* took ([0-9.]+) s timed_ops=([0-9]+).*/\2 \1/')
        echo "SRL_SLOW $a node=$SHAPE_NODES ops=${so% *} slowest=${so#* } others_per_node=$(((ops - ${so% *}) / (N - 1)))"
    fi
    [ -n "$slot" ] && grep -h '^WATCHED ' "${f[@]}" | awk -v a="$a" -v s="$slot" -v sec="$SECONDS_ARM" '{r += $2; rt += $3; c += $4; ct += $5; m += $6; e += $7; n++}
        END {if (!n) {print "SRL_SECTOR " a " no counters"; exit}
             printf "SRL_SECTOR %s slot=%s nodes=%d reads=%d read_ms=%.1f swaps=%d missed=%d landed=%d swap_ms=%.1f errors=%d busy=%.0fs/%ss\n", a, s, n, r, rt / (r ? r : 1), c, m, c - m, ct / (c ? c : 1), e, (rt + ct) / 1000, sec}'
    # read before the arm's switches are put back: writing a switch resets its counters
    grep -h '^CNT[01] ' "${f[@]}" | awk -v a="$a" '!($2 in v) {k[++n] = $2} {v[$2] += ($1 == "CNT1" ? $3 : -$3)}
        END {printf "SRL_COUNT %s", a; for (i = 1; i <= n; i++) printf " %s=%d", k[i], v[k[i]]; print ""}'
    { [ "$ends" = "$N" ] && [ "$dones" = "$N" ] && [ "$wrong" = 0 ]; } || bad="$bad arm$a[$arm]"
    if [ "$PROFILE" = 1 ]; then
        grep -haE '^S [0-9.]+ U ' "${f[@]}" | grep -E 'rename|xfs_vn_rename' | awk '{print $NF}' | cut -d'<' -f1-7 | sort | uniq -c | sort -rn | head -8 | sed "s/^/  a$a rename-thread /"
    fi
done
[ "${SLOW_MS:-0}" -gt 0 ] && { tools/storage_shape.sh remove | cut -c1-160; trap - EXIT; }
all 20 kmsg "dmesg | sed -n '/SRL-1\$/,\$p'"
all 40 umount "timeout 35 umount $MNT; echo UMOUNT rc=\$?"
[ "$(grep -l 'UMOUNT rc=0' "$EV"/umount_*.txt | wc -l)" = "$N" ] || bad="$bad unmount"
on "${ADDR[0]}" 60 "timeout 55 /src/mxfs/tools/chk_mxfs -n $DEV; echo CHK_RC=\$?" > "$EV/chk.txt" 2>&1
grep -q '^CHK_RC=0' "$EV/chk.txt" || bad="$bad chk"
[ -z "$bad" ] && { echo "RESULT: PASS arms=$a evidence=$EV"; exit 0; }
echo "RESULT: FAIL${bad} evidence=$EV"; exit 1
