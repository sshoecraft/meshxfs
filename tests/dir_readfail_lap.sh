#!/bin/bash
# tests/dir_readfail_lap.sh <label> -- a lookup whose reload cannot read the directory's dinode, after a peer changed the
# names in it: is it answered from the fork of before the grant?  On a prepared 2-node rig (a '#@pool 2' lap queue's
# prep_cluster first).
#
# A directory's names are in its inode while they are few, so an acquire whose reload fails leaves the old names in core.
# The reload was then called done, and a lookup answered ENOENT for a name the peer had made, or found one it had removed.
# reload_readfail_refuse=1 (default) keeps the reload owed instead (P-RELOAD-READFAIL-OWED): the gate behind the grant
# repeats it before the lookup reads, and past dir_owed_reload_wait_ms (10 s) the lookup fails EIO.  0 is the old keep.
#
# Each round, directory d<r>:
#   A: makes it with the files keep and old; B lists it (B now holds a shared grant and the two names)
#   A: makes new, removes old, syncs
#   B: dbg_reload_readfail_dir=<its inode number>, dbg_reload_readfail=<shots>, then reads new and looks up old
# new is  ok (its content), enoent, eio  or other;  old is  gone, found, eio  or other.
# Three arms in one run:
#   ctl    refuse=0, a million shots (every reload of the round fails)   must serve old names (new=enoent or old=found)
#   fix    refuse=1, 3 shots (the reload lands at the gate's 4th try)    must be new=ok old=gone
#   bound  refuse=1, a million shots, one round                          must be eio, and nothing served from the old names
#
# RESULT (one line):  PASS     the control served old names in every round, fix ok in every round, bound all eio
#                     FAIL     fix or bound served an old name, or a fault was logged, or a step failed
#                     VACUOUS  the control served none (the shape or the injector is wrong), or fix fired no shot
# Usage (inside a '#@pool 2' queue): [ROUNDS=4] tests/dir_readfail_lap.sh <label>
# Bound (derived): a round is four short ssh commands (~1 s each) and a sync, ~6 s: 8 rounds = 48 s; the bound arm's two
# operations may each wait the gate's 10 s twice (40 s); knobs and logs 6 x 10 s = ~150 s; a queue line bounds it at 240.
# Evidence: /mxfs/evidence/dir_readfail/<UTC stamp>_<label>/
set -u
LABEL=${1:?usage: [ROUNDS=<n>] tests/dir_readfail_lap.sh <label>}
cd "$(dirname "$0")/.." || exit 2
NL=${MXFS_NODE_LIST:?MXFS_NODE_LIST: the two pool nodes, from a lap queue with '#@pool 2' (tests/lap_queue.sh)}
case $NL in *,*) ;; *) echo "RESULT: FAIL label=$LABEL MXFS_NODE_LIST=[$NL] names one node; this lap needs two"; exit 2 ;; esac
A=${NL%%,*} B=${NL#*,} B=${B%%,*} ROUNDS=${ROUNDS:-4}
MNT=/mnt/shared TOP=/mnt/shared/drf_$LABEL P=/sys/module/mxfs/parameters
EVID=/mxfs/evidence/dir_readfail/$(date -u +%Y%m%dT%H%M%SZ)_$LABEL
mkdir -p "$EVID" || exit 2
on() {  # <host> <seconds> <command>
    timeout "$2" tools/mxfs_sshpass.sh "$1" "timeout -k 2 $(($2 - 2)) bash -c $(printf '%q' "$3")" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'
    return "${PIPESTATUS[0]}"
}
say() { echo "[$(date -u +%H:%M:%S)] $*" | tee -a "$EVID/log"; }
die() { say "RESULT: FAIL label=$LABEL $* evidence=$EVID"; exit 2; }
disarm="echo 0 > $P/dbg_reload_readfail; echo 0 > $P/dbg_reload_readfail_dir; echo 1 > $P/reload_readfail_refuse"
trap 'on "$B" 12 "$disarm" > /dev/null' EXIT

for h in "$A" "$B"; do
    [ "$(on "$h" 12 "grep -c ' $MNT mxfs ' /proc/mounts")" = 1 ] || die "$h has no mxfs mount on $MNT; prepare the rig first"
done
on "$B" 12 "[ -w $P/dbg_reload_readfail_dir ] && echo HAVE" | grep -q HAVE || die "the module on $B lacks dbg_reload_readfail_dir"
say "label=$LABEL changer=$A reader=$B rounds=$ROUNDS srcversion=$(on "$B" 12 'cat /sys/module/mxfs/srcversion') evidence=$EVID"
on "$A" 20 "rm -rf $TOP; mkdir -p $TOP && sync && echo OK" | grep -q OK || die "could not make $TOP on $A"
on "$B" 12 "echo DRF-START-$LABEL > /dev/kmsg"

round() {  # <arm> <refuse> <shots> <round>: prints one line  <new> <old> <shots left>
    local arm=$1 refuse=$2 shots=$3 d=$TOP/$1$4 out ino
    on "$A" 20 "mkdir $d && echo k > $d/keep && echo o > $d/old && sync && echo W1" | grep -q W1 || { echo "SETUP A1"; return; }
    # the inode number is read here, before the change: any look at the directory after it reloads it
    out=$(on "$B" 12 "echo \$(stat -c %i $d) \$(ls $d | tr '\n' ' ')")
    ino=${out%% *}
    [ "${out#* }" = "keep old" ] && [[ $ino =~ ^[0-9]+$ ]] || { echo "SETUP B1"; return; }
    on "$A" 20 "echo fresh-$arm$4 > $d/new && rm $d/old && sync && echo W2" | grep -q W2 || { echo "SETUP A2"; return; }
    out=$(on "$B" 60 "
        echo $refuse > $P/reload_readfail_refuse; echo $ino > $P/dbg_reload_readfail_dir; echo $shots > $P/dbg_reload_readfail
        t0=\$(date +%s%N); c=\$(cat $d/new 2>&1); rc=\$?; t1=\$(date +%s%N)
        if [ \$rc = 0 ] && [ \"\$c\" = fresh-$arm$4 ]; then n=ok; else case \$c in *'No such file'*) n=enoent;; *'Input/output'*) n=eio;; *) n=other;; esac; fi
        if e=\$(stat -c %i $d/old 2>&1); then o=found; else case \$e in *'No such file'*) o=gone;; *'Input/output'*) o=eio;; *) o=other;; esac; fi
        left=\$(cat $P/dbg_reload_readfail); $disarm
        echo \"ROUND \$n \$o \$left new_ms=\$(((t1 - t0) / 1000000)) after=[\$(ls $d 2>&1 | tr '\n' ' ')]\"" | grep -a '^ROUND ')
    echo "${out#ROUND }"
}

declare -A served good refused bad shot
for arm in ctl fix bound; do served[$arm]=0 good[$arm]=0 refused[$arm]=0 bad[$arm]=0 shot[$arm]=0; done
setup=""
for spec in "ctl 0 1000000 $ROUNDS" "fix 1 3 $ROUNDS" "bound 1 1000000 1"; do
    read -r arm refuse shots n <<<"$spec"
    for r in $(seq 1 "$n"); do
        out=$(round "$arm" "$refuse" "$shots" "$r")
        say "$arm $r refuse=$refuse shots=$shots new/old/left: $out"
        read -r new old left _ <<<"$out"
        [ "$new" = SETUP ] || [ -z "$new" ] && { setup="$setup $arm$r"; continue; }
        [ "${left:-$shots}" -lt "$shots" ] && shot[$arm]=$((shot[$arm] + 1))
        if [ "$new" = enoent ] || [ "$old" = found ]; then served[$arm]=$((served[$arm] + 1))
        elif [ "$new" = ok ] && [ "$old" = gone ]; then good[$arm]=$((good[$arm] + 1))
        elif [ "$new" = eio ]; then refused[$arm]=$((refused[$arm] + 1))
        else bad[$arm]=$((bad[$arm] + 1)); fi
    done
done
for h in "$A" "$B"; do on "$h" 30 "dmesg | sed -n '/DRF-START-$LABEL/,\$p;' ; [ $h = $A ] && dmesg | tail -200" > "$EVID/kmsg_$h.txt"; done
faults=$(cat "$EVID"/kmsg_*.txt | grep -cE 'BUG:|Oops|blocked for more than|Filesystem has been shut down|Corruption of in-memory')
owed=$(grep -c 'P-RELOAD-READFAIL-OWED' "$EVID/kmsg_$B.txt")
res=PASS rc=0
{ [ "${served[ctl]}" = "$ROUNDS" ] && [ "${shot[fix]}" = "$ROUNDS" ]; } || { res=VACUOUS; rc=1; }
{ [ "${good[fix]}" = "$ROUNDS" ] && [ "${refused[bound]}" = 1 ]; } || { res=FAIL; rc=1; }
{ [ "$faults" -gt 0 ] || [ -n "$setup" ]; } && { res=FAIL; rc=1; }
for arm in ctl fix bound; do say "ARM $arm served_old=${served[$arm]} good=${good[$arm]} eio=${refused[$arm]} other=${bad[$arm]} fired=${shot[$arm]}"; done
say "RESULT: $res label=$LABEL rounds=$ROUNDS ctl_served_old=${served[ctl]} fix_good=${good[fix]} fix_served_old=${served[fix]} bound_eio=${refused[bound]} owed_lines=$owed faults=$faults setup=[${setup# }] evidence=$EVID"
exit $rc
