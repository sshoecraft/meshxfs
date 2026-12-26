#!/bin/bash
# d0941_inode_reuse_estale.sh — drive the PROVEN root of D-0941 directly instead
# of waiting for the board row to flake into it.
#
# THE ROOT (proven sess566, evidence 20260910T012708Z_d0941_s566a/lap2_test1_kmsg.txt):
# a node that still holds an in-core inode for a number a PEER has since freed
# and reused will, on looking up the peer's new name for that number:
#
#   P103-RELOAD-REUSE-ADOPT   incore_gen != disk_gen
#   P34H-INCARN-POISON        clean shell vs cross-incarnation disk image
#   P34H-POISON-EVICT try=1..4   i_count=2 every time, no dentry alias
#   P34H-POISON-UNRETIRED     retirement failed
#   P-LKERR err=-116          -ESTALE
#
# ...and the caller sees ESTALE for a file that exists and whose dirent resolves
# correctly.  In the board row that surfaced as `ls | wc -l` under-counting the
# peer's directory by exactly the number of unretireable shells (128 -> 104, 24
# names, 24 shells).
#
# THE PRECONDITION, WHICH THE ROW ONLY REACHES BY LUCK (it fired in 1 lap of 18):
#   1. the reader has the inode IN CORE, clean, from a previous incarnation
#   2. the peer frees that number and reuses it
#   3. the reader looks the number up again under its new name
#   4. AND the reader's own INODE-CLUSTER BUFFER carries its own
#      logged-but-uncheckpointed modifications
#
# Condition 4 was missing from the first version of this harness, which ran a
# pure reader against a pure writer and passed 10 rounds clean.  It is not
# optional: the observed poison came from `src=freshsrc`, and that arm is only
# reachable when P91-RELOAD-PROTECT has already refused to stale the cluster
# buffer -- which happens exactly when THIS node has uncheckpointed mods in it.
# A reader with a clean buffer takes the ordinary path: the buffer is staled,
# re-read, and the peer's incarnation adopted without a poison.  In the board
# row both nodes create into ONE shared directory, so each node's inodes are
# co-resident in the other's cluster buffers and every node is dirty.
#
# So both nodes here are writers AND readers, symmetrically, and each round
# makes all four conditions hold on purpose: create, cross-read to force the
# prior incarnation into core, recycle the numbers, then look them up again.
#
# WHAT IT ASSERTS, and why each one is separate:
#   count   the reader sees all N of the peer's new names.  This is the row's
#           own assertion shape and catches silent under-listing.
#   stat    every one of those names stats successfully.  A name can be listed
#           and still fail to stat -- that is exactly this defect -- so counting
#           alone would report a pass while every open returns ESTALE.
#   estale  how many of the stat failures were specifically "Stale file handle".
#           Recorded separately so a different errno is not quietly folded into
#           this defect's evidence.
#
# the budget rule (derived): native XFS writes 128 small files in well under a second; the
# four phases of a round are 2 creates, 1 read sweep, 1 delete+recreate and 1
# stat sweep of N files each, so a round is ~4 x (2 x native) plus four ssh round
# trips at ~0.4 s => the per-ssh bound is 25 s and a round is budgeted 60 s.  A
# round that exceeds it is a FAILURE and is recorded as one, never re-run wider.
#
# WHAT A BAD ROUND IS, split so a slow phase is never read as a wrong answer:
#   coh   phase 4 listed a count other than the settled set (phase 5, counted on
#         both nodes after every writer has stopped), a stat or read failed, the
#         two nodes' settled counts differ, the settled set is not what the two
#         creators say they made, or (PEERWRITE) a file read empty or foreign.
#   pace  a phase stopped at its deadline on the node (cut=1; or the backstop
#         killed it, p<N>kill), or the round ran over its budget.  The names it
#         did not create are not an under-listing.
# Each round prints settled=<A>/<B>, created=<A>+<B>, every phase's wall per node
# and the cause, then each failing file with what was read; RESULT carries fails
# (any bad round, as before), coh_fails and pace_fails.
#
# Usage: tests/d0941_inode_reuse_estale.sh <label> [ROUNDS=10] [N=128]
# Env:   MXFS_NODE_LIST (default test1,test2), MNT (default /mnt/shared),
#        PEERWRITE=1 (phase 4 runs each node's peer appending to the reused files while
#        it looks them up and reads them; badcontent counts files holding any line other
#        than 'y' or the peer's own appends; every round prints EXPOSE counts per node)
set -u
LABEL=${1:?label}
ROUNDS=${2:-10}
N=${3:-128}
PEERWRITE=${PEERWRITE:-0}       # 1: the peer appends to the reused files during the reader's phase 4 (see phase 4)
cd "$(dirname "$0")/.." || exit 2

export MXFS_NODE_LIST=${MXFS_NODE_LIST:-test1,test2}
A=${MXFS_NODE_LIST%%,*}          # both nodes are writers AND readers, symmetrically:
B=${MXFS_NODE_LIST##*,}          # a pure reader has a clean cluster buffer and cannot reach the fault
SSH=tools/mxfs_sshpass.sh
MNT=${MNT:-/mnt/shared}
D=$MNT/d0941_$LABEL
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_d0941reuse_$LABEL
mkdir -p "$OUT"

filt() { grep -av '^Unauthorized\|^Warning:\|^If you\|^$'; }
rs() { timeout "$1" $SSH "$2" "$3" 2>/dev/null | filt; }

# The module a lap queue pinned for its laps (MXFS_KO, what its prep deployed)
# is the one the nodes must run; the tree's mxfs.ko is another worker's the
# moment they rebuild (lapq_prc3 lap 8 refused a correctly prepped pair for it).
SV=$(modinfo "${MXFS_KO:-mxfs.ko}" 2>/dev/null | sed -n 's/^srcversion: *//p')
echo "=== d0941_inode_reuse_estale label=$LABEL nodes=$A,$B rounds=$ROUNDS n=$N sv=$SV $(date -u +%FT%TZ) ==="

# Precondition.  A lap run against a stale module measures the previous build,
# and its evidence is a lie about which code produced it.
bad=0
for n in $A $B; do
    info=$(rs 25 "$n" "echo sv=\$(cat /sys/module/mxfs/srcversion 2>/dev/null) mounted=\$(grep -c ' $MNT mxfs ' /proc/mounts)")
    echo "  INFO $n $info"
    echo "$info" | grep -q "sv=$SV"  || { echo "  PRECOND $n srcversion != ${MXFS_KO:-tree mxfs.ko} ($SV)"; bad=1; }
    echo "$info" | grep -q "mounted=1" || { echo "  PRECOND $n not mounted"; bad=1; }
done
[ "$bad" = 0 ] || { echo "RESULT: INFRA label=$LABEL precondition not met"; exit 2; }

rs 30 "$A" "rm -rf $D; mkdir -p $D; sync" >/dev/null

fails=0
coh_fails=0     # rounds with a wrong answer (see coh_bad)
pace_fails=0    # rounds with a phase cut at its bound or over the round budget
rounds_run=0
# Both nodes run every phase CONCURRENTLY (backgrounded ssh, then wait), with
# the orchestrator as the barrier between phases.  Symmetry is the point: each
# node must be dirty in the cluster buffers that hold the peer's inodes, which
# a serialised writer/reader split cannot produce.
#
# A PHASE STOPS ON THE NODE, BETWEEN FILES.  Bounding only the ssh client left
# the node's loop creating into the next phase, and phase 4 then listed a set
# that was still being built (lapq_prc2 round 7: 252 names on one node against
# 256 on the other inside the same second, errs=0) -- an under-listing and a
# slow phase 3 read the same.  So every writing loop checks its own deadline
# before each file and reports 'cut=1' with what it did; it is never signalled
# in the middle of a file.  (Killing it there was tried first, lapq_prc3: the
# signal lands inside the create, which is where the time goes, and leaves a
# name with no content -- a reader then counts an empty file the test made.)
# The node's own timeout is only the backstop for one operation stuck past the
# deadline, 10 s after it (rc 124, reported as p<N>kill).  Each node's rc and
# wall are kept in <label>_<node>.rc.
phase_node() {  # <bound> <label> <node> <cmd>
    local t0n rcn
    t0n=$(date +%s)
    printf '%s\n' "$4" | timeout $(( $1 + 25 )) $SSH "$3" "timeout -k 3 $(( $1 + 10 )) bash -s" 2>/dev/null | filt > "$OUT/${2}_$3"
    rcn=${PIPESTATUS[1]}
    echo "rc=$rcn wall=$(( $(date +%s) - t0n ))" > "$OUT/${2}_$3.rc"
}
pfield() { tail -1 "$OUT/${1}_$2" 2>/dev/null | sed -n 's/.*\<'"$3"'=\([0-9]*\).*/\1/p'; }  # <phase> <node> <field> of its summary line
phase() {   # <bound> <label> <cmd-for-A> <cmd-for-B>  -> writes $OUT/<label>_<node> and .rc
    local b=$1 lbl=$2 ca=$3 cb=$4
    ( phase_node "$b" "$lbl" "$A" "$ca" ) &
    local pa=$!
    ( phase_node "$b" "$lbl" "$B" "$cb" ) &
    local pb=$!
    wait $pa; wait $pb
}
prc() { sed -n 's/^rc=\([0-9]*\) .*/\1/p' "$OUT/${1}_$2.rc" 2>/dev/null; }      # a phase's rc on a node
pwall() { sed -n 's/.* wall=\([0-9]*\)$/\1/p' "$OUT/${1}_$2.rc" 2>/dev/null; }  # and its wall, s

for r in $(seq 1 "$ROUNDS"); do
    rounds_run=$r
    mark="D0941R-$LABEL-r$r"
    for n in $A $B; do rs 20 "$n" "echo $mark > /dev/kmsg" >/dev/null; done
    t0=$(date +%s)

    # 1. both nodes create the FIRST incarnation of N inode numbers each, into
    #    ONE shared directory, so the two sets interleave in the same clusters.
    mk='SECONDS=0; c=0; cut=0; for i in $(seq 1 '"$N"'); do [ $SECONDS -ge 25 ] && { cut=1; break; }; echo x > '"$D"'/@WHO@_r'"$r"'_a_$i && c=$((c+1)); done; sync; echo "created=$c cut=$cut"'
    phase 25 "r${r}p1" "${mk//@WHO@/$A}" "${mk//@WHO@/$B}"

    # 2. each node reads EVERY file, its own and the peer's, forcing the peer's
    #    current incarnation into core.  Without this the shell that later gets
    #    poisoned may simply not exist.
    rd='for f in '"$D"'/*_r'"$r"'_a_*; do cat "$f" >/dev/null 2>&1; done; ls '"$D"'/ | grep -c "_r'"$r"'_a_"'
    phase 25 "r${r}p2" "$rd" "$rd"

    # 3. each node frees ITS OWN set and immediately creates a new one, which
    #    recycles those inode numbers under different names and generations
    #    while the peer still holds the old incarnation in core.
    rc='SECONDS=0; cut=0; for i in $(seq 1 '"$N"'); do [ $SECONDS -ge 25 ] && { cut=1; break; }; rm -f '"$D"'/@WHO@_r'"$r"'_a_$i; done; sync; c=0; for i in $(seq 1 '"$N"'); do [ $SECONDS -ge 25 ] && { cut=1; break; }; echo y > '"$D"'/@WHO@_r'"$r"'_b_$i && c=$((c+1)); done; sync; echo "created=$c cut=$cut"'
    phase 25 "r${r}p3" "${rc//@WHO@/$A}" "${rc//@WHO@/$B}"

    # 4. each node looks up ALL the recycled numbers under their new names.
    #    Count and stat are asked separately: a name that lists but cannot be
    #    stat'd is precisely this defect, and counting alone would call it a pass.
    if [ "$PEERWRITE" = 1 ]; then
        # PEERWRITE: while a node looks up and READS its peer's new files (the
        # lookups poison and revoke its in-core copies of the old incarnations),
        # the peer keeps APPENDING to those same files -- the live incarnation is
        # being written while the local revocation runs.  Every line read must be
        # 'y' (the create) or 'w<peer>' (the peer's appends): anything else is a
        # foreign or stale image, counted as badcontent.  A file that reads as
        # nothing is counted apart (empty): every name phase 3 made got its 'y'
        # before the creator moved on and was synced, so the peer must read it.
        # The appender only appends to names that exist -- '>>' on a name phase 3
        # did not reach would create it during the listing it is compared with.
        # Each failing file is printed with what was read (ERRFILE / EMPTYFILE /
        # BADFILE), so the count is never the only evidence.
        # nullglob: when the peer made no file at all (its phase 3 was cut before
        # its first create) the loop must run zero times, not stat the pattern
        # itself and count a failed stat (lapq_prc4 arm B rounds 6 and 7).
        pw='shopt -s nullglob; SECONDS=0; ( for k in 1 2 3; do for i in $(seq 1 '"$N"'); do [ $SECONDS -ge 40 ] && break 2; f='"$D"'/@WHO@_r'"$r"'_b_$i; [ -e "$f" ] && echo w@WHO@ >> "$f"; done; done ) & wp=$!; n=$(ls '"$D"'/ 2>/dev/null | grep -c "_r'"$r"'_b_"); errs=0; estale=0; badc=0; empty=0; k=0; cut=0; for f in '"$D"'/@PEER@_r'"$r"'_b_*; do [ $SECONDS -ge 40 ] && { cut=1; break; }; k=$((k+1)); e=$(stat "$f" 2>&1 >/dev/null); if [ -n "$e" ]; then errs=$((errs+1)); echo "ERRFILE $f stat: $e"; case "$e" in *[Ss]tale*) estale=$((estale+1));; esac; continue; fi; c=$(cat "$f" 2>/dev/null) || { errs=$((errs+1)); echo "ERRFILE $f read failed"; continue; }; if [ -z "$c" ]; then empty=$((empty+1)); echo "EMPTYFILE $f $(stat -c "size=%s blocks=%b mtime=%y" "$f" 2>&1)"; continue; fi; b=$(printf "%s\n" "$c" | grep -cvxE "y|w@PEER@"); if [ "$b" -gt 0 ]; then badc=$((badc+1)); echo "BADFILE $f badlines=$b $(stat -c "size=%s" "$f" 2>&1) read=$(printf "%s" "$c" | head -c 96 | od -An -c | tr -s " \n" " ")"; fi; done; wait $wp; echo "listed=$n checked=$k errs=$errs estale=$estale badcontent=$badc empty=$empty cut=$cut"'
        pa=${pw//@WHO@/$A}; pa=${pa//@PEER@/$B}
        pb=${pw//@WHO@/$B}; pb=${pb//@PEER@/$A}
        phase 40 "r${r}p4" "$pa" "$pb"
    else
        vf='shopt -s nullglob; SECONDS=0; n=$(ls '"$D"'/ 2>/dev/null | grep -c "_r'"$r"'_b_"); errs=0; estale=0; cut=0; for f in '"$D"'/*_r'"$r"'_b_*; do [ $SECONDS -ge 25 ] && { cut=1; break; }; e=$(stat "$f" 2>&1 >/dev/null); if [ -n "$e" ]; then errs=$((errs+1)); echo "ERRFILE $f stat: $e"; case "$e" in *[Ss]tale*) estale=$((estale+1));; esac; fi; done; echo "listed=$n errs=$errs estale=$estale cut=$cut"'
        phase 25 "r${r}p4" "$vf" "$vf"
    fi

    wall=$(( $(date +%s) - t0 ))
    # the lab host's own I/O pressure as the round ends (PSI, share of the last
    # 10 s in which every runnable task was stalled on I/O): the pool LUN and
    # every guest's root share one drive with the other lanes, and a round run
    # while one of them saturates it is slow for that reason (lapq_prc4 arm B
    # rounds 6-8: 100% util, 430-525 MB/s of another lane's writes).
    hio=$(sed -n 's/^full avg10=\([0-9.]*\).*/\1/p' /proc/pressure/io 2>/dev/null)

    # 5. the set that exists once every writer has stopped, counted on both
    #    nodes: what phase 4's listing is compared against.  Nothing creates a
    #    name after phase 3 (phase 4 only appends to names that exist).  Outside
    #    the round's wall: it is the grader's read.
    fc='ls '"$D"'/ 2>/dev/null | grep -c "_r'"$r"'_b_"'
    phase 25 "r${r}p5" "$fc" "$fc"

    want=$(( N * 2 ))
    bad_round=0
    coh_bad=0       # a wrong answer: under-listing against the settled set, a failed stat/read, empty or foreign content
    pace_bad=0      # a phase cut at its bound, or the round over its budget
    cause=""
    tmo=""
    pw=""
    for p in 1 2 3 4; do
        for n in $A $B; do
            x=$(prc "r${r}p$p" "$n")
            [ "$x" = 124 ] && tmo="$tmo p${p}kill@$n"
            [ "$(pfield "r${r}p$p" "$n" cut)" = 1 ] && tmo="$tmo p$p@$n"
            # phases 1, 3 and 4 end in a command that returns 0; any other rc is the ssh or the shell failing
            case "$p:$x" in 2:*|*:0|*:124) ;; *) cause="$cause p${p}rc=${x:-none}@$n"; bad_round=1 ;; esac
        done
        pw="$pw$(pwall "r${r}p$p" "$A")/$(pwall "r${r}p$p" "$B") "
    done
    [ -z "$tmo" ] || { pace_bad=1; cause="$cause timeout:${tmo# }"; }
    fa=$(tr -dc '0-9' < "$OUT/r${r}p5_$A" 2>/dev/null); fb=$(tr -dc '0-9' < "$OUT/r${r}p5_$B" 2>/dev/null)
    [ -n "$fa" ] && [ "$fa" = "$fb" ] || { coh_bad=1; cause="$cause settled-count-differs(${fa:-none}/${fb:-none})"; }
    # what the two creators say they made is what must exist
    ca=$(pfield "r${r}p3" "$A" created); cb=$(pfield "r${r}p3" "$B" created)
    if [ -n "$ca" ] && [ -n "$cb" ] && [ "${fa:-x}" != "$(( ca + cb ))" ]; then
        coh_bad=1; cause="$cause settled=${fa:-none}-but-created=$ca+$cb"
    fi
    line="round=$r"
    for n in $A $B; do
        res=$(tail -1 "$OUT/r${r}p4_$n" 2>/dev/null)
        cached=$(cat "$OUT/r${r}p2_$n" 2>/dev/null | tr -dc '0-9')
        listed=$(echo "$res" | sed -n 's/.*listed=\([0-9]*\).*/\1/p')
        errs=$(echo   "$res" | sed -n 's/.*errs=\([0-9]*\).*/\1/p')
        estale=$(echo "$res" | sed -n 's/.*estale=\([0-9]*\).*/\1/p')
        badc=$(echo   "$res" | sed -n 's/.*badcontent=\([0-9]*\).*/\1/p')
        empty=$(echo  "$res" | sed -n 's/.*empty=\([0-9]*\).*/\1/p')
        [ -n "$listed" ] || listed=-1
        [ -n "$errs" ]   || errs=-1
        [ -n "$estale" ] || estale=-1
        [ "$listed" = "$want" ] || bad_round=1
        [ "$errs" = 0 ]         || bad_round=1
        # a phase 4 that printed its summary answered, in full or up to its cut:
        # its listing must be the settled set, and every stat and read it made
        # must have worked.  One that printed nothing (the backstop killed it) is
        # the pace failure already counted.
        if [ "$listed" != -1 ]; then
            [ "$listed" = "${fa:-x}" ] || { coh_bad=1; cause="$cause underlist@$n($listed-of-${fa:-none})"; }
            [ "$errs" = 0 ] || { coh_bad=1; cause="$cause errs@$n=$errs"; }
            [ "${empty:-0}" = 0 ] || { coh_bad=1; cause="$cause empty@$n=$empty"; }
        fi
        if [ "$PEERWRITE" = 1 ]; then
            [ -n "$badc" ] || badc=-1
            [ "$badc" = 0 ] || bad_round=1
            [ "$badc" = 0 ] || [ "$badc" = -1 ] || { coh_bad=1; cause="$cause badcontent@$n=$badc"; }
        fi
        line="$line | $n cached=${cached:-?} listed=$listed/$want errs=$errs estale=$estale${badc:+ badcontent=$badc}${empty:+ empty=$empty}"
    done
    # PEERWRITE adds three appends per file and a content read to phase 4 (bound 40 s, the
    # other three phases as before): a round is budgeted 75 s
    rb=60; [ "$PEERWRITE" = 1 ] && rb=75
    [ "$wall" -le "$rb" ] || { bad_round=1; pace_bad=1; cause="$cause wall>${rb}s"; }  # budget: a timeout IS a failure
    [ "$coh_bad" = 0 ] && [ "$pace_bad" = 0 ] || bad_round=1
    [ "$bad_round" = 0 ] || fails=$((fails+1))
    [ "$coh_bad" = 0 ]   || coh_fails=$((coh_fails+1))
    [ "$pace_bad" = 0 ]  || pace_fails=$((pace_fails+1))
    echo "$line wall=${wall}s host_io_full10=${hio:-?} settled=${fa:-none}/${fb:-none} created=${ca:-none}+${cb:-none} phase_s(A/B)=${pw% } $([ $bad_round = 0 ] && echo OK || echo "BAD cause:${cause:- listed-or-errs}")" | tee -a "$OUT/rounds.txt"
    # every file phase 4 could not stat or read, or read wrong, with what it read
    for n in $A $B; do
        grep -ahE '^(ERRFILE|EMPTYFILE|BADFILE) ' "$OUT/r${r}p4_$n" 2>/dev/null | head -12 | sed "s/^/    $n /" | tee -a "$OUT/rounds.txt"
    done

    if [ "$PEERWRITE" = 1 ]; then
        # exposure on every round, not only a bad one: how many old copies were
        # poisoned and revoked while the peer wrote, and the drain's invalidate failures
        for n in $A $B; do
            ek=$(rs 45 "$n" "dmesg | awk '/$mark/{f=1} f'")
            echo "    EXPOSE $n poison=$(printf '%s\n' "$ek" | grep -ac 'P34H-INCARN-POISON') revoked=$(printf '%s\n' "$ek" | grep -ac 'P34H-INCARN-REVOKED') exposed_mismatch=$(printf '%s\n' "$ek" | grep -ac 'P977-RELOAD-EXPOSED-MISMATCH') invfail=$(printf '%s\n' "$ek" | grep -ac 'P-D512-REL-DRAIN-INVFAIL') unretired=$(printf '%s\n' "$ek" | grep -ac 'P34H-POISON-UNRETIRED') faults=$(printf '%s\n' "$ek" | grep -acE 'BUG:|Oops|blocked for more than|Shutting down filesystem')" | tee -a "$OUT/rounds.txt"
        done
    fi

    if [ "$bad_round" != 0 ]; then
        for n in $A $B; do
            rs 45 "$n" "dmesg | awk '/$mark/{f=1} f'" > "$OUT/round${r}_${n}_kmsg.txt" 2>/dev/null
            k="$OUT/round${r}_${n}_kmsg.txt"
            echo "    $n poison=$(grep -ac 'P34H-INCARN-POISON' "$k") evict=$(grep -ac 'P34H-POISON-EVICT' "$k") unretired=$(grep -ac 'P34H-POISON-UNRETIRED' "$k") lkerr116=$(grep -a 'P-LKERR' "$k" | grep -ac 'err=-116') drainwait=$(grep -ac 'P566-POISON-DRAINWAIT' "$k") grabst=$(grep -ac 'P566-GRABST' "$k") protect=$(grep -ac 'P91-RELOAD-PROTECT' "$k")" \
                | tee -a "$OUT/rounds.txt"
        done
    fi
done

echo "RESULT: label=$LABEL rounds=$rounds_run fails=$fails coh_fails=$coh_fails pace_fails=$pace_fails n=$N sv=$SV evidence=$OUT"
[ "$fails" = 0 ]
