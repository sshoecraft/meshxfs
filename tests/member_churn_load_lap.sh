#!/bin/bash
# tests/member_churn_load_lap.sh <configuration> -- a node leaves and joins the cluster over and over while the others work on
# the same files: does a lock message that is under way at such a moment ever give one file to two nodes?
#
# On the network lock manager every join and leave makes each node drop what it knew of the other nodes' locks and read it again
# from the lock table on disk.  A release sent before that and repeated after it, or a grant for a request given up meanwhile,
# could then end or fake a lock in use (dlm/dlm.c: dl_rel_superseded, dl_import_keeps_gen, dl_grant_names_wait,
# dl_residue_spares_adopted, dl_cancel_spares_held; shown on a simulated cluster by tests/tauth/late_release_test.sh).
#
# One prepared cluster of N pool nodes.  Nodes 1 to N-1 run integrity/node/shared_append_load.py for SECONDS_ARM seconds: numbered
# lines appended to a few shared files, counters under a POSIX lock, names made, moved and removed in two shared directories.
# Any moment with two holders of one file loses a line, an increment or a name.  Node N reads those files (so it holds shared
# locks), unmounts, mounts again, and so on until shortly before the end.  Then all nodes sync and drop their caches, and every
# node checks everything against what the workers were told was done.
#
# CHURN=0: node N stays mounted and only reads, the control that says whether the leaving and joining matters at all.
# CHURN=none: every node works, node N too, and nobody leaves or only reads; the one form that runs on two nodes.
#
# An arm is a list of module switches set on every node for its run:  ARMS="base;base"  (default "base")
# A control arm (the switches at 0) can damage the volume: give it a queue line of its own, for the check at the end is one.
# COUNTERS names the module counters read before and after each arm on every node; NEED names those that must have risen in
# every arm (default dl_import_gen_kept_n on net/mesh: the rule was at work), NEED= (empty) for a control arm.
#
# Per arm: MCL_ARM <n> [<switches>] ops=<all workers> slowest_ms= (<operation>) cycles=<leave and join> umount_max_ms=
#            mount_max_ms= exact=<nodes that found everything>/<N> faults=<kernel log lines>
#          MCL_COUNT <n> <counter>=<increase, all nodes> ...
#          TURNS c0|c1 ...   the POSIX lock of each counter: turns, waits, how many turns passed a waiter by (the load's header)
# RESULT (one line): PASS     every arm: everything exact on every node, no operation past 30 s, no fault line; volume clean
#                    FAIL     names what was not
#                    VACUOUS  fewer than MIN_CYCLES (5) leaves and joins in an arm, or a NEED counter did not rise
#                    INVALID  the rig could not be prepared
# Bound for a queue line: prep 300 (N <= 4) + arms x (SECONDS_ARM + 60) + unmount 40 + chk 60.
# Evidence: /mxfs/evidence/member_churn/<UTC stamp>_<configuration>/
set -u
CONFIG=${1:?usage: member_churn_load_lap.sh <configuration>}
cd "$(dirname "$0")/.." || exit 2
IFS=, read -r -a NODES <<<"${MXFS_POOL_NODES:-}"
N=${#NODES[@]}
[ "$N" -ge 3 ] || { [ "$N" = 2 ] && [ "${CHURN:-1}" = none ]; } || { echo "RESULT: INVALID needs at least three pool nodes, two with CHURN=none (a lap queue with '#@pool <n>')"; exit 2; }
ADDR=(); for n in "${NODES[@]}"; do ADDR+=("$(tools/mxfs_lab.sh addr "$n")") || { echo "RESULT: INVALID no address for $n"; exit 2; }; done
ARMS=${ARMS:-base} SECONDS_ARM=${SECONDS_ARM:-60} FILES=${FILES:-6} PROCESSES=${PROCESSES:-4} MIN_CYCLES=${MIN_CYCLES:-5} CHURN=${CHURN:-1}
COUNTERS=${COUNTERS:-dl_import_gen_kept_n,dl_rel_superseded_n,dl_rel_held_back_n,dl_rel_mark_owed_n,dl_rel_mode_refused_n,dl_grant_older_n,dl_residue_adopted_n,rel_lost_grant_n}
need=""; case $CONFIG in */net/*) [ "$CHURN" != 1 ] || need=dl_import_gen_kept_n ;; esac
[ "$CHURN" = 1 ] || MIN_CYCLES=0
W=$((N - 1)); [ "$CHURN" = none ] && W=$N      # nodes that work on the files
NEED=${NEED-$need}
for c in ${NEED//,/ }; do case ",$COUNTERS," in *",$c,"*) ;; *) COUNTERS=$COUNTERS,$c ;; esac; done      # one that is not read never rises
MNT=${MXFS_MNT:-/mnt/shared} SSH=tools/mxfs_sshpass.sh P=/sys/module/mxfs/parameters
LOAD="python3 /src/mxfs/integrity/node/shared_append_load.py"
EV=/mxfs/evidence/member_churn/$(date -u +%Y%m%dT%H%M%SZ)_${CONFIG//\//-}
MARK=MCL-$(date +%s)-$$                 # this lap's own: guests keep their kernel log over several laps
FAULT='BUG:|Oops|blocked for more than|Filesystem has been shut down|Corruption of in-memory|P-ACQ-MODE-LOWERED|P-REL-LOST-GRANT|P247-AUTH-PHANTOM-LOSS'
mkdir -p "$EV" || { echo "RESULT: INVALID cannot make $EV"; exit 2; }
echo "MCL_START config=$CONFIG workers=${NODES[*]:0:$W} churner=$([ "$CHURN" = none ] && echo none || echo "${NODES[$((N - 1))]}") seconds=$SECONDS_ARM arms=[$ARMS] evidence=$EV"
on() { timeout "$2" "$SSH" "$1" "$3" < /dev/null; }            # <addr> <seconds> <command>
all() {                                                         # <seconds> <name> <command, K is the node's number>
    local i pids=()
    for i in "${!ADDR[@]}"; do on "${ADDR[$i]}" "$1" "K=$((i + 1)); $3" > "$EV/$2_$((i + 1)).txt" 2>&1 & pids+=($!); done
    wait "${pids[@]}"
}
cnt() { echo "for c in ${COUNTERS//,/ }; do [ -r $P/\$c ] && echo $1 \$c \$(cat $P/\$c); done; "; }  # <CNT0|CNT1>

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1 || { tail -3 "$EV/prep.log"; echo "RESULT: INVALID prep failed"; exit 3; }
all 15 dev "echo DEV=\$(findmnt -n -o SOURCE $MNT); cat /sys/module/mxfs/srcversion"
[ "$(grep -l '^DEV=/' "$EV"/dev_*.txt | wc -l)" = "$N" ] || { echo "RESULT: INVALID not mounted everywhere"; exit 4; }
DEVN=$(sed -n 's/^DEV=//p' "$EV/dev_$N.txt")

bad="" vac="" a=0
IFS=';' read -r -a LIST <<<"$ARMS"
for arm in "${LIST[@]}"; do
    a=$((a + 1)) set="" put=""
    if [ "$arm" != base ]; then
        for kv in ${arm//,/ }; do set+="cat $P/${kv%%=*} > /run/mcl.${kv%%=*}; echo ${kv#*=} > $P/${kv%%=*} || echo SET_FAILED $kv; "; put+="cat /run/mcl.${kv%%=*} > $P/${kv%%=*}; "; done
    fi
    D=$MNT/mcl/a$a
    on "${ADDR[0]}" 20 "mkdir -p $D/n0 $D/n1 && for f in \$(seq 0 $((FILES - 1))); do : > $D/f\$f; done; printf %020d 0 > $D/c0; printf %020d 0 > $D/c1; sync; stat -c 'INO %n %i' $D/*; echo MADE" > "$EV/a$a.make.txt" 2>&1
    grep -q '^MADE' "$EV/a$a.make.txt" || { bad="$bad arm$a(setup)"; break; }
    all 15 "a$a.set" "$set $(cnt CNT0) echo $MARK-$a > /dev/kmsg; echo MCL-CLOCK real=\$(date +%s%N) > /dev/kmsg"
    pids=()
    for ((i = 0; i < W; i++)); do
        on "${ADDR[$i]}" $((SECONDS_ARM + 45)) "$LOAD run $D $((i + 1)) $SECONDS_ARM $PROCESSES $FILES" > "$EV/a$a.ledger_$((i + 1)).txt" 2>&1 &
        pids+=($!)
    done
    # each step is timed on the node; a leave or a join past 30 s ends the loop and fails the arm
    [ "$CHURN" = none ] && echo "CHURN_DONE cycles=0" > "$EV/a$a.churn.txt" ||
    on "${ADDR[$((N - 1))]}" $((SECONDS_ARM + 45)) "end=\$((\$(date +%s) + $SECONDS_ARM - 6)); c=0; sleep 1
        ms() { echo \$(((\$(date +%s%N) - \$1) / 1000000)); }
        while [ \$(date +%s) -lt \$end ]; do
            cat $D/f* $D/c0 > /dev/null; ls $D/n0 $D/n1 > /dev/null; [ $CHURN = 1 ] || { sleep 0.2; continue; }
            t=\$(date +%s%N); timeout 30 umount $MNT; rc=\$?; u=\$(ms \$t); [ \$rc = 0 ] || { echo CYCLE_FAILED umount rc=\$rc ms=\$u; break; }
            t=\$(date +%s%N); timeout 30 mount -t mxfs $DEVN $MNT; rc=\$?; m=\$(ms \$t); [ \$rc = 0 ] || { echo CYCLE_FAILED mount rc=\$rc ms=\$m; break; }
            c=\$((c + 1)); echo CYCLE \$c umount_ms=\$u mount_ms=\$m
        done; echo CHURN_DONE cycles=\$c" > "$EV/a$a.churn.txt" 2>&1 &
    pids+=($!)
    wait "${pids[@]}"
    all 60 "a$a.end" "$(cnt CNT1) $put sync; echo 3 > /proc/sys/vm/drop_caches; echo SYNCED"
    pids=()
    for i in "${!ADDR[@]}"; do
        cat "$EV/a$a".ledger_*.txt | timeout 60 "$SSH" "${ADDR[$i]}" "$LOAD verify $D $FILES $W /dev/stdin" > "$EV/a$a.verify_$((i + 1)).txt" 2>&1 &
        pids+=($!)
    done
    wait "${pids[@]}"
    all 30 "a$a.kmsg" "dmesg | sed -n '/$MARK-$a\$/,\$p'"
    read -r ops slow what < <(grep -h '^OPS ' "$EV/a$a".ledger_*.txt | sed -E 's/.* ops=([0-9]+) slowest_ms=([0-9]+) slowest=([^ ]+) .*/\1 \2 \3/' |
        awk '{o += $1; if ($2 + 0 >= s) {s = $2 + 0; w = $3}} END {print o + 0, s + 0, w}')
    cycles=$(sed -n 's/^CHURN_DONE cycles=//p' "$EV/a$a.churn.txt")
    um=$(sed -nE 's/^CYCLE .*umount_ms=([0-9]+) .*/\1/p' "$EV/a$a.churn.txt" | sort -n | tail -1)
    mm=$(sed -nE 's/^CYCLE .* mount_ms=([0-9]+)$/\1/p' "$EV/a$a.churn.txt" | sort -n | tail -1)
    exact=$(grep -lE "^VERIFY lines=[1-9][0-9]* missing=0 twice=0 disorder=0 strange=0 counter_off=0 names=[0-9]+ names_missing=0 names_extra=0 load_errors=0 nodes=$W\$" "$EV/a$a".verify_*.txt | wc -l)
    faults=$(cat "$EV/a$a".kmsg_*.txt | grep -cE "$FAULT")
    echo "MCL_ARM $a [$arm] ops=$ops slowest_ms=$slow ($what) cycles=${cycles:-none} umount_max_ms=${um:-none} mount_max_ms=${mm:-none} exact=$exact/$N faults=$faults $(cat "$EV/a$a".set_*.txt | grep SET_FAILED | sort -u | tr '\n' ' ')$(grep -h CYCLE_FAILED "$EV/a$a.churn.txt")"
    python3 integrity/node/shared_append_load.py turns "$EV/a$a".ledger_*.txt       # how the counters' locks went round
    [ "$exact" = "$N" ] || grep -hE '^(PROBLEM|VERIFY) ' "$EV/a$a".verify_*.txt | sort -u | head -12
    sum=$(cat "$EV/a$a".set_*.txt "$EV/a$a".end_*.txt | grep '^CNT[01] ' | awk '!($2 in v) {k[++n] = $2} {v[$2] += ($1 == "CNT1" ? $3 : -$3)} END {for (i = 1; i <= n; i++) printf " %s=%d", k[i], v[k[i]]}')
    echo "MCL_COUNT $a$sum"
    why=""
    [ "$exact" = "$N" ] || why+=",data"
    [ "$faults" = 0 ] || why+=",faults"
    [ "${slow:-99999}" -le 30000 ] || why+=",stall"
    { [ -n "$cycles" ] && ! grep -q CYCLE_FAILED "$EV/a$a.churn.txt"; } || why+=",churn"
    [ -z "$why" ] || bad="$bad arm$a[$arm](${why#,})"
    [ "${cycles:-0}" -ge "$MIN_CYCLES" ] || vac="$vac arm$a(cycles=${cycles:-0})"
    for c in ${NEED//,/ }; do grep -qE " $c=[1-9]" <<<"$sum" || vac="$vac arm$a($c)"; done
done
all 40 umount "timeout 35 umount $MNT; echo UMOUNT rc=\$?"
[ "$(grep -l 'UMOUNT rc=0' "$EV"/umount_*.txt | wc -l)" = "$N" ] || bad="$bad unmount"
on "${ADDR[0]}" 60 "timeout 55 /src/mxfs/tools/chk_mxfs -n $(sed -n 's/^DEV=//p' "$EV/dev_1.txt"); echo CHK_RC=\$?" > "$EV/chk.txt" 2>&1
grep -q '^CHK_RC=0' "$EV/chk.txt" || bad="$bad chk"
[ -n "$bad" ] && { echo "RESULT: FAIL$bad evidence=$EV"; exit 1; }
[ -n "$vac" ] && { echo "RESULT: VACUOUS$vac evidence=$EV"; exit 1; }
echo "RESULT: PASS arms=$a evidence=$EV"
