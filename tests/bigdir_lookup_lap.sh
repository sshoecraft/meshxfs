#!/bin/bash
# tests/bigdir_lookup_lap.sh <configuration> -- what does a name lookup cost in a large shared directory that a peer keeps
# changing, and is every answer right?
#
# A directory whose block map outgrows its inode has to read that map again after each reload.  The local lock has to be
# exclusive for that; the cluster lock does not (XFS_ILOCK_MXFS_PRIREAD).  When the reload happens inside the acquire of
# the lookup's own lock, the lock is taken a second time (mxfs_ilock_map_recheck), and a second request without that tag
# asks the whole cluster for the exclusive lock, once a node per change.
#
# One prepared cluster, one directory of FILES names, one run of tests/bigdir_lookup_node.py per arm on every node at
# once: node 1 changes the directory, the others look names up.  An arm is a list of module switches set at run time on
# every node and put back after it, as in tests/samefile_rename_lap.sh:
#   ARMS="dir_lookup_one_lock=0;dir_lookup_one_lock=3"          (default: "base")
# PROBES="P192-ILOCK-MAP-RACE" turns those kernel probes on for the whole lap (kmsg_<node>.txt).
# COUNTERS names module counters read before and after each arm; one the loaded module does not have is left out.
#
# Per arm: BDL_ARM <n> [<switches>] lookups=<all readers> per_reader=<mean> slowest_ms= p99_ms=<worst reader's>
#            p50_ms=<worst reader's> changes=<node 1's operations> change_slowest_ms= ended=<nodes> bad=<wrong answers>
#          BDL_COUNT <n> <counter>=<increase, all nodes> ...
# RESULT: PASS every arm ran on every node, every answer right, no operation past 30 s, volume clean; FAIL names what was
# not; INVALID prep or setup failed.  The comparison between arms is the reader's.
#
# Bound for a queue line: prep 300 + directory 60 + arms x (SECONDS_ARM + 25) + unmount 40 + chk 60.
set -u
CONFIG=${1:?usage: bigdir_lookup_lap.sh <configuration>}
cd "$(dirname "$0")/.." || exit 2
IFS=, read -r -a NODES <<<"${MXFS_POOL_NODES:-}"
N=${#NODES[@]}
[ "$N" -ge 2 ] || { echo "RESULT: INVALID needs pool nodes (a lap queue with '#@pool <n>')"; exit 2; }
ADDR=(); for n in "${NODES[@]}"; do ADDR+=("$(tools/mxfs_lab.sh addr "$n")") || { echo "RESULT: INVALID no address for $n"; exit 2; }; done
ARMS=${ARMS:-base} SECONDS_ARM=${SECONDS_ARM:-20} FILES=${FILES:-3000} CHANGE_MS=${CHANGE_MS:-50} PROBES=${PROBES:-}
COUNTERS=${COUNTERS:-ilock_recheck_n,ilock_recheck_ex_n,dir_lookup_one_lock_n,dir_lookup_drop_short_n,dir_lookup_epoch_moved_n,lookup_rebind_n,acq_recall_spent_n,acq_recall_shared_n}
MNT=${MXFS_MNT:-/mnt/shared} SSH=tools/mxfs_sshpass.sh P=/sys/module/mxfs/parameters
W="python3 /src/mxfs/tests/bigdir_lookup_node.py"
EV=/mxfs/evidence/bigdir_lookup/$(date -u +%Y%m%dT%H%M%SZ)_${CONFIG//\//-}_${N}n
mkdir -p "$EV" || { echo "RESULT: INVALID cannot make $EV"; exit 2; }
echo "BDL_START config=$CONFIG nodes=${NODES[*]} files=$FILES change_ms=$CHANGE_MS seconds=$SECONDS_ARM arms=[$ARMS] evidence=$EV"
on() { timeout "$2" "$SSH" "$1" "$3" < /dev/null; }            # <addr> <seconds> <command>
all() {                                                         # <seconds> <name> <command, K is the node's number>
    local i pids=()
    for i in "${!ADDR[@]}"; do on "${ADDR[$i]}" "$1" "K=$((i + 1)); $3" > "$EV/$2_$((i + 1)).txt" 2>&1 & pids+=($!); done
    wait "${pids[@]}"
}

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1 || { tail -3 "$EV/prep.log"; echo "RESULT: INVALID prep failed"; exit 3; }
all 15 dev "echo DEV=\$(findmnt -n -o SOURCE $MNT); cat /sys/module/mxfs/srcversion; echo BDL-START > /dev/kmsg"
DEV=$(sed -n 's/^DEV=//p' "$EV/dev_1.txt")
[ "$(grep -l '^DEV=/' "$EV"/dev_*.txt | wc -l)" = "$N" ] || { echo "RESULT: INVALID not mounted everywhere"; exit 4; }
if [ -n "$PROBES" ]; then
    c=""; for p in ${PROBES//,/ }; do c+="echo 'module mxfs format \"$p\" +p' > /proc/dynamic_debug/control; "; done
    all 15 probes "$c grep -cE '${PROBES//,/|}' /proc/dynamic_debug/control"
fi
D=$MNT/bdl
on "${ADDR[0]}" 60 "mkdir -p $D && $W make $D $FILES" > "$EV/make.txt" 2>&1
grep -q "^MADE $FILES" "$EV/make.txt" || { tail -2 "$EV/make.txt"; echo "RESULT: INVALID could not make the directory"; exit 4; }

cnt() { echo "for c in ${COUNTERS//,/ }; do [ -r $P/\$c ] && echo $1 \$c \$(cat $P/\$c); done; "; }  # <CNT0|CNT1>
field() { grep -hoE "^BIGDIR .*role=$1 .*" "${f[@]}" | grep -oE " $2=[0-9.]+" | cut -d= -f2; }        # <role> <name>
bad="" a=0
IFS=';' read -r -a LIST <<<"$ARMS"
for arm in "${LIST[@]}"; do
    a=$((a + 1)) set="" put=""
    if [ "$arm" != base ]; then
        for kv in ${arm//,/ }; do set+="cat $P/${kv%%=*} > /run/bdl.${kv%%=*}; echo ${kv#*=} > $P/${kv%%=*} || echo SET_FAILED $kv; "; put+="cat /run/bdl.${kv%%=*} > $P/${kv%%=*}; "; done
    fi
    all $((SECONDS_ARM + 45)) "a$a.load" "$set $(cnt CNT0) echo BDL-$a > /dev/kmsg; $W run $D \$K $SECONDS_ARM $CHANGE_MS; $(cnt CNT1) $put echo LOAD_END"
    f=("$EV/a$a".load_*.txt)
    ended=$(grep -l '^BIGDIR ' "${f[@]}" | wc -l) wrong=$(grep -hoE '^BIGDIR .* bad=[0-9]+' "${f[@]}" | sed 's/.*bad=//' | awk '{s += $1} END {print s + 0}')
    echo "BDL_ARM $a [$arm] lookups=$(field reader ops | awk '{s += $1} END {print s + 0}') per_reader=$(field reader ops | awk '{s += $1} END {printf "%d", NR ? s / NR : 0}')" \
        "slowest_ms=$(field reader slowest_ms | sort -rn | head -1) p99_ms=$(field reader p99_ms | sort -rn | head -1) p50_ms=$(field reader p50_ms | sort -rn | head -1)" \
        "changes=$(field writer ops) change_slowest_ms=$(field writer slowest_ms) ended=$ended/$N bad=$wrong $(grep -h SET_FAILED "${f[@]}" | sort -u | tr '\n' ' ')"
    grep -h '^CNT[01] ' "${f[@]}" | awk -v a="$a" '!($2 in v) {k[++n] = $2} {v[$2] += ($1 == "CNT1" ? $3 : -$3)}
        END {printf "BDL_COUNT %s", a; for (i = 1; i <= n; i++) printf " %s=%d", k[i], v[k[i]]; print ""}'
    slow=$( (field reader slowest_ms; field writer slowest_ms) | sort -rn | head -1)
    { [ "$ended" = "$N" ] && [ "$wrong" = 0 ] && [ "${slow%.*}" -lt 30000 ]; } || bad="$bad arm$a[$arm]"
done
all 20 kmsg "dmesg | sed -n '/BDL-START\$/,\$p'"
[ -z "$PROBES" ] || echo "BDL_PROBES $(for p in ${PROBES//,/ }; do echo "$p=$(cat "$EV"/kmsg_*.txt | grep -c "$p")"; done | tr '\n' ' ') $(cat "$EV"/kmsg_*.txt | grep -oE 'P192-ILOCK-MAP-RACE .*fmt=[0-9]+ nextents=[0-9]+' | grep -oE 'fmt=.*' | sort | uniq -c | sort -rn | head -3 | tr '\n' ';')"
faults=$(cat "$EV"/kmsg_*.txt | grep -cE 'BUG:|Oops|blocked for more than|Filesystem has been shut down|Corruption of in-memory')
[ "$faults" = 0 ] || bad="$bad kernel_faults=$faults"
all 40 umount "timeout 35 umount $MNT; echo UMOUNT rc=\$?"
[ "$(grep -l 'UMOUNT rc=0' "$EV"/umount_*.txt | wc -l)" = "$N" ] || bad="$bad unmount"
on "${ADDR[0]}" 60 "timeout 55 /src/mxfs/tools/chk_mxfs -n $DEV; echo CHK_RC=\$?" > "$EV/chk.txt" 2>&1
grep -q '^CHK_RC=0' "$EV/chk.txt" || bad="$bad chk"
[ -z "$bad" ] && { echo "RESULT: PASS arms=$a evidence=$EV"; exit 0; }
echo "RESULT: FAIL${bad} evidence=$EV"; exit 1
