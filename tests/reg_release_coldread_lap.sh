#!/bin/bash
# tests/reg_release_coldread_lap.sh <configuration> <label>
#
# Does a peer's cold read of a small regular file, taken right after the writer's EX release,
# see the writer's size and bytes?  The directed repro of D-A-REGULAR-FILE-S-EX-RELEASE-CAN-
# FINISH-WITH, with reg_release_land (the module switch for its fix) set from LAND.
#
# THE SHAPE, from lapq_drc32j's five incidents (32/disk/caw/mpath, rsync_paired): a file is
# created on a reused inode number (deferred publish re-armed, P128-REARM-UNPUB), written with a
# few dozen bytes and renamed into place, and a peer asks for it at once (P-FILE-YIELD req=3).
# The writer's release drain writes the pages back (the ioend logs di_size), mxfsaild copies the
# core in, the drain's 8 cluster flushes all skip it (P-REG-DURABLE-FAIL rerr=-11), the release
# pipeline's publish drain masks the slot (P-PUB-CLAIM-WRITE-MASKED), and the release barrier's
# in-place pass, outside the RELFLUSH window, restores the platter's older image over the core
# (P239 relflush=0 dlm_mode=0) whose completion discharges it clean (P241 CLEAN DETACH).  The
# unlock then hands the peer a platter that says di_size=0.
#
# THE WORKLOAD.  The queue's pool (MXFS_NODE_LIST, from '#@pool') at <configuration>, prepped by
# the lap or (NOPREP) by the queue.  Then every node at once, for T seconds, as a ring: node k is
# the WRITER of $MNT/rrc_<label>_<stamp>/w<k> and the READER of w<k-1>.
#   writer: rounds of M files; each file is written to a temp name and renamed to f_<r>_<i>, its
#           bytes a function of its directory, round and index (~72 bytes); after round r it
#           removes round r-2, so the next round's creates reuse those inode numbers.  Nothing is
#           synced: the bytes and size are in the writer's page cache and log only.
#   reader: lists the writer's directory over and over and reads every name it has not read
#           before, once, with `timeout 30 cat`.  A name the reader never had is a cold read of
#           the platter after the writer's release.  It compares the bytes with what the name
#           says they must be.  A name the writer has since removed reads ENOENT and is counted
#           apart; any other read error is a failure.
# Every node's kernel log is marked before the workload and read back after it, and the
# module's counters are reset at the mark and read after.
#
# Prints:
#   RRC_DEV node= srcversion= land=<value read back> mounted=        (one per node)
#   RRC_WRITER node= dir= rounds= files= max_op_ms=
#   RRC_READER node= dir= checked= bad= enoent= err= slow= max_read_ms=
#   RRC_BAD node= file= size= got=[...]                             (each bad read, capped 20/node)
#   RRC_PROBES node= durable_fail= p241_reg_clean= p241_reg_clean_inrel= merge_own= landed=
#       land_wedge= inode_wedge= oops= warn= hung=
#   RRC_COUNTERS node= reg_rel_undurable= reg_rel_land_retried= reg_rel_land_wedge=
#       reg_merge_own_seen= reg_blind_discharge=
#   RRC_AGB node= pass1= bounded= busy= max_ms= dirroom_slow= dirroom_max_ms=   (only with AGQ: the
#       module counters dir_room_pass1_n, ag_bounded_n, ag_bounded_busy_n, ag_bounded_max_ms, reset
#       at the mark; and the P-DIR-ROOM-SLOW lines in the kept kernel log, count and longest ms)
#   RRC_LAP config= label= land= nodes= checked= bad= err= slow= undurable= landed= nondurable_rel=
#       blind_inrel= merge_own= land_wedge= oops= hung= lines_*= wslow= max_op_ms= agq=
#       [pass1= bounded= busy= agb_max_ms= dirroom_slow= dirroom_max_ms=] evidence=
#       (wslow: writers whose longest create+write+rename took 30 s or more, the release policy's
#       stall bound; max_op_ms the longest over all writers)
#       (undurable/landed/blind_inrel/merge_own/land_wedge are the module counters reg_rel_undurable,
#       reg_rel_land_retried, reg_blind_discharge, reg_merge_own_seen, reg_rel_land_wedge, reset at
#       the mark and summed over the nodes; the lines_* are the rate-limited probe lines, a floor)
#   RESULT: STALE       a reader read a size or bytes other than the writer's (kept in evidence)
#   RESULT: WITNESS     no stale read, but a writer released a file non-durable: a drain that gave
#                       up with the core in the AIL and was not landed (nondurable_rel = undurable -
#                       landed), or a regular file discharged clean inside its release (blind_inrel)
#   RESULT: CLEAN       no stale read and no non-durable release witness
#   RESULT: FAULT       an oops, a hung task, a wedge, a read over 30 s, a writer's file operation
#                       of 30 s or more, or a read error: stability
#   RESULT: ABORT       the prep failed or the fleet did not come up at the asked LAND
#   (a FAULT is printed in place of the others when one happened; the counts are on RRC_LAP)
# Exit: 0 CLEAN, 1 STALE, 5 WITNESS, 6 FAULT, 3 ABORT, 2 usage.
#
# Env: LAND (reg_release_land, 0..3; written to every node's sysfs parameter before the workload
# and read back -- the switch is read at each release, so control and fix laps can alternate on
# one mount and one build; unset = leave the module's value), AGQ (ag_bounded_queued, 0|1, written
# and read back the same way, for D-32CAWMPATH-SMALL-FILE-CREATE-RENAME-STALLED-27-37S-UNDER-PEER-
# COLD-READS: the bounded AG acquire under a directory-room walk; with it set the lap also resets and
# reads the bounded-acquire counters and prints RRC_AGB; unset = leave the module's value and print
# no RRC_AGB), PARAMS ("name=value ..." module parameters written to every node's sysfs before the
# workload and each read back; a node reading back another value ABORTs the lap; printed as
# params=[...] on RRC_LAP; e.g. "pub_claim_write_guard=0 dbg_ail_reg_hold_ms=200" for the round-7
# record's mask-less forced A/B), XCTRS ("name ..." further module counters, each zeroed at the mark
# -- one that does not zero ABORTs the lap -- and read after, summed over the nodes as xctr_<name>=
# on RRC_LAP; one not read back counts as err), DYNDBG_OFF (1: turn every mxfs pr_debug site off on
# every node before the mark and require 0 left on, else ABORT; printed as dyndbg_off= on RRC_LAP;
# for a fleet insmodded with dyndbg=+p, whose traces wrap the ring inside one lap), NOPREP (set: do not prep, use the mounted fleet; the
# queue preps once on its own line), T (60), M (40).  Without NOPREP the lap preps with
# reg_release_land=$LAND and PARAMS on the insmod line as well.
# RRC_SELFTEST=1 (no rig, no arguments needed): runs the writer and the reader on this host
# against a fresh scratch directory for a few seconds, drops in one empty file the way a stale
# platter reads (size 0), and requires the reader to count it bad and every real file good: the
# detector is proven to fire and not to misfire before any rig time is spent.  ~15 s.
#
# Every ssh read-back is parsed from keyed lines (KEY=value), never by line position: the lab's
# login banner goes to the client's stderr and has been captured beside the values before
# (lapq_rrc1, every lap ABORTed reading the banner as the srcversion).
#
# Bound for a lap-queue line with NOPREP (derived): setting LAND, the read-backs and marks, every
# node in parallel, 30 s; the workload T=60 s plus the reader's 30 s tail and its last read's 30 s
# cap = 120 s (writers and readers in parallel); the probe counts and counter reads, in parallel,
# 30 s; the kernel-log copies, in parallel, 30 s.  30 + 120 + 30 + 30 = 210 s; bound 240.  Without
# NOPREP add the prep: 4-node prep_cluster walls measured 78-955 s in this rig's queues
# (lapq_brr4b 78, lapq_brr4 132, lapq_mvr1 343/362, lapq_pme3c7 819/955, lapq_rrc1 101), so a prep
# line is bounded 960 on its own.  The workload's native-XFS equivalent is a few seconds of
# creates; the lap runs for a fixed T, so it grades pace only as stalls (a read capped at 30 s,
# the release policy's stall bound).
set -u
cd "$(dirname "$0")/.." || exit 2
PAD="0123456789abcdef0123456789"

# The writer and the reader, sent to a node (or run here by the self-test) as a script on stdin.
WRITER='d=$1; T=$2; M=$3; PAD=$4
mkdir -p "$d" && cd "$d" || { echo "WRITER_FAIL mkdir"; exit 1; }
end=$(( $(date +%s) + T )); r=0; n=0; maxms=0
while [ "$(date +%s)" -lt "$end" ]; do
    r=$((r + 1))
    for i in $(seq 1 "$M"); do
        t0=$(date +%s%N)
        printf "mxfs-rrc %s r%d f%d %s\n" "$d" "$r" "$i" "$PAD" > ".t$i" && mv -f ".t$i" "f_${r}_$i" && n=$((n + 1))
        ms=$(( ($(date +%s%N) - t0) / 1000000 )); [ "$ms" -gt "$maxms" ] && maxms=$ms
    done
    [ "$r" -gt 2 ] && rm -f f_$((r - 2))_*
done
echo "WRITER rounds=$r files=$n max_op_ms=$maxms"'
READER='d=$1; T=$2; PAD=$3
errf=$(mktemp)
end=$(( $(date +%s) + T )); checked=0; bad=0; enoent=0; err=0; slow=0; maxms=0; nb=0
declare -A seen
while [ "$(date +%s)" -lt "$end" ]; do
    for f in $(ls "$d" 2>/dev/null | grep "^f_"); do
        [ -n "${seen[$f]:-}" ] && continue
        seen[$f]=1
        ri=${f#f_}; i=${ri#*_}; r=${ri%_*}
        want=$(printf "mxfs-rrc %s r%d f%d %s" "$d" "$r" "$i" "$PAD")
        t0=$(date +%s%N)
        got=$(timeout 30 cat "$d/$f" 2>"$errf"); rc=$?
        ms=$(( ($(date +%s%N) - t0) / 1000000 )); [ "$ms" -gt "$maxms" ] && maxms=$ms
        if [ "$rc" = 124 ]; then slow=$((slow + 1)); echo "SLOW $f ms=$ms"; continue; fi
        if [ "$rc" != 0 ]; then
            if grep -q "No such file" "$errf"; then enoent=$((enoent + 1)); else err=$((err + 1)); echo "ERR $f rc=$rc $(head -c 200 "$errf")"; fi
            continue
        fi
        checked=$((checked + 1))
        if [ "$got" != "$want" ]; then
            bad=$((bad + 1)); nb=$((nb + 1))
            [ "$nb" -le 20 ] && echo "BAD $f size=$(stat -c %s "$d/$f" 2>/dev/null) got=[$(printf %s "$got" | head -c 60 | tr -c "[:print:]" ".")]"
        fi
    done
done
echo "READER checked=$checked bad=$bad enoent=$enoent err=$err slow=$slow max_read_ms=$maxms"'

if [ -n "${RRC_SELFTEST:-}" ]; then
    sd=$(mktemp -d)
    bash -s -- "$sd/w1" 6 10 "$PAD" <<< "$WRITER" > "$sd/writer.txt" 2>&1 &
    wp=$!
    bash -s -- "$sd/w1" 9 "$PAD" <<< "$READER" > "$sd/reader.txt" 2>&1 &
    rp=$!
    sleep 3
    : > "$sd/w1/f_999_1"	# a name whose bytes read back empty, as a di_size=0 platter does
    wait "$wp"; wait "$rp"
    w=$(grep -a '^WRITER ' "$sd/writer.txt"); r=$(grep -a '^READER ' "$sd/reader.txt")
    echo "RRC_SELFTEST writer=[$w] reader=[$r] dir=$sd"
    grep -a '^BAD \|^ERR \|^SLOW ' "$sd/reader.txt" | head -5
    chk=$(echo "$r" | grep -o 'checked=[0-9]*' | cut -d= -f2)
    bd=$(echo "$r" | grep -o 'bad=[0-9]*' | cut -d= -f2)
    er=$(echo "$r" | grep -o 'err=[0-9]*' | cut -d= -f2)
    badf=$(grep -a '^BAD ' "$sd/reader.txt" | grep -c 'f_999_1 size=0 ')
    if [ "${chk:-0}" -gt 1 ] && [ "${bd:-}" = 1 ] && [ "$badf" = 1 ] && [ "${er:-}" = 0 ]; then
        echo "RESULT: SELFTEST PASS checked=$chk: every real file read good and the one empty file read bad"; exit 0
    fi
    echo "RESULT: SELFTEST FAIL checked=${chk:--} bad=${bd:--} (want 1, the planted f_999_1: $badf) err=${er:--}"; exit 1
fi

CONFIG=${1:-}
LABEL=${2:-}
[ -n "$CONFIG" ] && [ -n "$LABEL" ] || { echo "RESULT: ABORT usage: $0 <configuration> <label>"; exit 2; }
[ -n "${MXFS_NODE_LIST:-}" ] || { echo "RESULT: ABORT no MXFS_NODE_LIST: run it from a lap queue with '#@pool'"; exit 2; }
NODES=$(echo "$MXFS_NODE_LIST" | tr ',' ' ')
set -- $NODES
NN=$#
[ "$NN" -ge 2 ] || { echo "RESULT: ABORT the ring needs two nodes; MXFS_NODE_LIST=[$MXFS_NODE_LIST]"; exit 2; }
if [ -n "${LAND+x}" ]; then
    case $LAND in 0|1|2|3) ;; *) echo "RESULT: ABORT LAND must be 0..3: $LAND"; exit 2 ;; esac
fi
if [ -n "${AGQ+x}" ]; then
    case $AGQ in 0|1) ;; *) echo "RESULT: ABORT AGQ must be 0 or 1: $AGQ"; exit 2 ;; esac
fi
PARAMS=${PARAMS:-}; XCTRS=${XCTRS:-}
XCTRS=${XCTRS//,/ }	# commas allowed: a queue line keeps one quoted word per assignment
for pv in $PARAMS; do
    case $pv in [a-z]*=*) ;; *) echo "RESULT: ABORT PARAMS entries are name=value: [$pv]"; exit 2 ;; esac
    case ${pv%%=*} in *[!a-z0-9_]*) echo "RESULT: ABORT PARAMS name must be [a-z0-9_]: [$pv]"; exit 2 ;; esac
    case ${pv#*=} in ''|*[!A-Za-z0-9_.-]*) echo "RESULT: ABORT PARAMS value must be [A-Za-z0-9_.-]: [$pv]"; exit 2 ;; esac
done
for c in $XCTRS; do
    case $c in *[!a-z0-9_]*) echo "RESULT: ABORT XCTRS names must be [a-z0-9_]: [$c]"; exit 2 ;; esac
done
AGB_CTRS="dir_room_pass1_n ag_bounded_n ag_bounded_busy_n ag_bounded_max_ms"
T=${T:-60}; M=${M:-40}
MNT=${MXFS_MNT:-/mnt/shared}
SSH=tools/mxfs_sshpass.sh
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/reg_release_coldread/${stamp}_${CONFIG//\//-}_${LABEL}"
mkdir -p "$EV" || { echo "RESULT: ABORT cannot make $EV"; exit 2; }
echo "RRC_LAP_START config=$CONFIG label=$LABEL nodes=[$NODES] land=${LAND:-module} agq=${AGQ:-module} T=$T M=$M evidence=$EV $(date -u +%FT%TZ)"
addr() { tools/mxfs_lab.sh addr "$1"; }
kv() { grep -a "^$1=" "$2" | tail -1 | cut -d= -f2-; }	# <KEY> <file>: the value of a keyed read-back line

if [ -z "${NOPREP:-}" ]; then
    if [ -n "${LAND+x}" ]; then
        MXFS_FORCE_PREP=1 MXFS_EXTRA_MODARGS="reg_release_land=$LAND $PARAMS ${MXFS_EXTRA_MODARGS:-}" ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1
    elif [ -n "$PARAMS" ]; then
        MXFS_FORCE_PREP=1 MXFS_EXTRA_MODARGS="$PARAMS ${MXFS_EXTRA_MODARGS:-}" ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1
    else
        MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1
    fi
    prc=$?
    tail -3 "$EV/prep.log"
    [ "$prc" = 0 ] || { echo "RRC_LAP config=$CONFIG label=$LABEL land=${LAND:--} nodes=$NN evidence=$EV"; echo "RESULT: ABORT prep failed (rc=$prc)"; exit 3; }
fi

MARK="RRC-$stamp-$$"
P=/sys/module/mxfs/parameters
SETL=":"
[ -n "${LAND+x}" ] && SETL="echo $LAND > $P/reg_release_land"
# AGQ: set the switch, read it back, and zero the bounded-acquire counters at the mark; a build
# without them reads back empty and the fleet check below refuses the lap
SETQ=":"
[ -n "${AGQ+x}" ] && SETQ="echo $AGQ > $P/ag_bounded_queued; echo RB_AGQ=\$(cat $P/ag_bounded_queued); for c in $AGB_CTRS; do echo 0 > $P/\$c && echo RB_Z_\$c=ok; done"
# PARAMS: write each and read it back (RB_P_<name>); XCTRS: zero each at the mark (RB_ZX_<name>)
SETP=":"
for pv in $PARAMS; do SETP="$SETP; echo ${pv#*=} > $P/${pv%%=*}; echo RB_P_${pv%%=*}=\$(cat $P/${pv%%=*})"; done
for c in $XCTRS; do SETP="$SETP; echo 0 > $P/$c && echo RB_ZX_$c=ok"; done
# DYNDBG_OFF=1: turn every mxfs pr_debug site off before the mark and read back how many are still
# on (RB_DD, must be 0).  With them on (an insmod with dyndbg=+p) the 16 MB ring held ~70 s and the
# journal rate-limited kernel lines, so every node's kernel log read back empty and the lap was a
# FAULT with nothing graded (lapq_rrh1 line 3: 1757 mxfs sites =p on test1).
DYNDBG_OFF=${DYNDBG_OFF:-0}
SETD=":"
DDC=/sys/kernel/debug/dynamic_debug/control
# (the count reads the flags field only, ' =<flags> ': a bare '=p' also matches format text such as
# 'ops=plain' and 'at=put_super' -- lapq_rrh2 ABORTed every line on 9 such sites, all of them '=_')
[ "$DYNDBG_OFF" = 1 ] && SETD="echo 'module mxfs -p' > $DDC; echo RB_DD=\$(grep '\\[mxfs\\]' $DDC | grep -cE ' =[a-z]*p[a-z]* ')"
for n in $NODES; do
    ( timeout 30 "$SSH" "$(addr "$n")" "$SETL; $SETQ; $SETP; $SETD; echo RB_SV=\$(cat /sys/module/mxfs/srcversion); echo RB_LAND=\$(cat $P/reg_release_land); echo RB_MNT=\$(grep -c ' $MNT mxfs ' /proc/mounts); for c in reg_rel_undurable reg_rel_land_retried reg_rel_land_wedge reg_merge_own_seen reg_blind_discharge; do echo 0 > $P/\$c; done; echo $MARK > /dev/kmsg; echo RB_MARK=ok" < /dev/null > "$EV/dev_$n.txt" 2> "$EV/dev_$n.err" ) &
done
wait
want_sv=""; bad_dev=""; lval=""; qval=""
for n in $NODES; do
    sv=$(kv RB_SV "$EV/dev_$n.txt"); lv=$(kv RB_LAND "$EV/dev_$n.txt" | tr -dc '0-9'); mt=$(kv RB_MNT "$EV/dev_$n.txt" | tr -dc '0-9'); mk=$(kv RB_MARK "$EV/dev_$n.txt")
    qv=$(kv RB_AGQ "$EV/dev_$n.txt" | tr -dc '0-9')
    echo "RRC_DEV node=$n srcversion=${sv:--} land=${lv:--} agq=${qv:--} mounted=${mt:--} mark=${mk:--}"
    [ -z "$want_sv" ] && want_sv=$sv
    [ -z "$lval" ] && lval=$lv
    [ -z "$qval" ] && qval=$qv
    [ -n "$sv" ] && [ "$sv" = "$want_sv" ] || bad_dev="$bad_dev $n:srcversion=${sv:--}"
    [ "$mt" = 1 ] || bad_dev="$bad_dev $n:mounted=${mt:--}"
    [ "$mk" = ok ] || bad_dev="$bad_dev $n:mark"
    if [ "$DYNDBG_OFF" = 1 ] && [ "$(kv RB_DD "$EV/dev_$n.txt" | tr -dc 0-9)" != 0 ]; then bad_dev="$bad_dev $n:dyndbg_on=$(kv RB_DD "$EV/dev_$n.txt")"; fi
    if [ -n "${LAND+x}" ] && [ "$lv" != "$LAND" ]; then bad_dev="$bad_dev $n:land=${lv:--}"; fi
    for pv in $PARAMS; do
        pr=$(kv "RB_P_${pv%%=*}" "$EV/dev_$n.txt")
        [ "$pr" = "${pv#*=}" ] || bad_dev="$bad_dev $n:${pv%%=*}=${pr:--}"
    done
    for c in $XCTRS; do [ "$(kv RB_ZX_$c "$EV/dev_$n.txt")" = ok ] || bad_dev="$bad_dev $n:zero_$c"; done
    if [ -n "${AGQ+x}" ]; then
        [ "$qv" = "$AGQ" ] || bad_dev="$bad_dev $n:agq=${qv:--}"
        for c in $AGB_CTRS; do [ "$(kv RB_Z_$c "$EV/dev_$n.txt")" = ok ] || bad_dev="$bad_dev $n:zero_$c"; done
    fi
done
[ -z "$bad_dev" ] || { echo "RRC_LAP config=$CONFIG label=$LABEL land=${lval:--} nodes=$NN evidence=$EV"; echo "RESULT: ABORT the fleet is not uniform:$bad_dev"; exit 3; }

TOP="$MNT/rrc_${LABEL}_${stamp}"
first=$(echo $NODES | awk '{print $1}')
timeout 30 "$SSH" "$(addr "$first")" "mkdir -p $TOP && sync && echo RB_TOP=ok" < /dev/null > "$EV/top.txt" 2> "$EV/top.err"
[ "$(kv RB_TOP "$EV/top.txt")" = ok ] || { echo "RRC_LAP config=$CONFIG label=$LABEL land=${lval:--} nodes=$NN evidence=$EV"; echo "RESULT: ABORT could not make $TOP on $first"; exit 3; }

i=0
for n in $NODES; do
    i=$((i + 1)); prev=$(( (i + NN - 2) % NN + 1 ))
    a=$(addr "$n")
    ( timeout $((T + 60)) "$SSH" "$a" "bash -s -- $TOP/w$i $T $M $PAD" <<< "$WRITER" > "$EV/writer_$n.txt" 2>&1 ) &
    ( timeout $((T + 90)) "$SSH" "$a" "bash -s -- $TOP/w$prev $((T + 30)) $PAD" <<< "$READER" > "$EV/reader_$n.txt" 2>&1 ) &
done
wait

tchecked=0; tbad=0; terr=0; tslow=0; twslow=0; tmaxop=0
i=0
for n in $NODES; do
    i=$((i + 1)); prev=$(( (i + NN - 2) % NN + 1 ))
    w=$(grep -a '^WRITER ' "$EV/writer_$n.txt" | tail -1); r=$(grep -a '^READER ' "$EV/reader_$n.txt" | tail -1)
    echo "RRC_WRITER node=$n dir=w$i $([ -n "$w" ] && echo "${w#WRITER }" || echo no-answer)"
    echo "RRC_READER node=$n dir=w$prev $([ -n "$r" ] && echo "${r#READER }" || echo no-answer)"
    grep -a '^BAD ' "$EV/reader_$n.txt" | head -20 | sed "s/^BAD /RRC_BAD node=$n file=/"
    # the writer's longest create+write+rename: 30 s or more is a stall (release policy)
    if [ -z "$w" ]; then terr=$((terr + 1)); else
        mo=$(echo "$w" | grep -o 'max_op_ms=[0-9]*' | cut -d= -f2)
        if [ -z "$mo" ]; then terr=$((terr + 1)); else
            [ "$mo" -ge 30000 ] && twslow=$((twslow + 1))
            [ "$mo" -gt "$tmaxop" ] && tmaxop=$mo
        fi
    fi
    if [ -z "$r" ]; then terr=$((terr + 1)); continue; fi
    v() { echo "$r" | grep -o " $1=[0-9]*" | cut -d= -f2; }
    tchecked=$((tchecked + $(v checked))); tbad=$((tbad + $(v bad))); terr=$((terr + $(v err))); tslow=$((tslow + $(v slow)))
done

for n in $NODES; do
    # the ring can wrap past the mark inside one lap (rrc2c1: ~124k probe lines a node, every
    # read-back empty); the node's journal holds the same kernel lines for longer
    ( timeout 30 "$SSH" "$(addr "$n")" "if dmesg | grep -q '$MARK'; then dmesg | sed -n '/$MARK/,\$p'; else journalctl -k -b --no-pager -o short-monotonic | sed -n '/$MARK/,\$p'; fi" < /dev/null > "$EV/kmsg_$n.txt" 2>/dev/null
      timeout 30 "$SSH" "$(addr "$n")" "for c in reg_rel_undurable reg_rel_land_retried reg_rel_land_wedge reg_merge_own_seen reg_blind_discharge $([ -n "${AGQ+x}" ] && echo "$AGB_CTRS"); do echo \$c=\$(cat $P/\$c); done; for c in $XCTRS; do echo XC_\$c=\$(cat $P/\$c); done" < /dev/null > "$EV/counters_$n.txt" 2>/dev/null ) &
done
wait

. tests/lib/oops_count.sh
tdf=0; tinrel=0; tmo=0; tland=0; twedge=0; toops=0; thung=0; tcu=0; tcr=0; tcw=0; tcm=0; tcb=0
tp1=0; tbn=0; tbb=0; tbm=0; tdrs=0; tdrm=0
declare -A xsum
for n in $NODES; do
    k="$EV/kmsg_$n.txt"
    df=$(grep -a 'P-REG-DURABLE-FAIL' "$k" | grep -a -c 'reg=1 held_mode=5 ')
    rc=$(grep -a 'P241-BLIND-DISCHARGE' "$k" | grep -a -c 'reg=1 .*CLEAN DETACH')
    inrel=$(grep -a 'P241-BLIND-DISCHARGE' "$k" | grep -a 'reg=1 ' | grep -a 'CLEAN DETACH' | grep -a -c -E 'dlm_state=(2|3) ')
    mo=$(grep -a -c 'P-REG-MERGE-OWN' "$k")
    ld=$(grep -a -c 'P-REG-REL-LANDED' "$k")
    lw=$(grep -a -c 'P-REG-REL-LAND-WEDGE' "$k")
    iw=$(grep -a -c 'P-INODE-WEDGE' "$k")
    hung=$(grep -a -c 'blocked for more than' "$k")
    cen=$(oops_census "$k"); oo=$(echo "$cen" | grep -o 'oops=[0-9]*' | cut -d= -f2); ww=$(echo "$cen" | grep -o 'warn=[0-9]*' | cut -d= -f2)
    echo "RRC_PROBES node=$n durable_fail=$df p241_reg_clean=$rc p241_reg_clean_inrel=$inrel merge_own=$mo landed=$ld land_wedge=$lw inode_wedge=$iw oops=${oo:--} warn=${ww:--} hung=$hung"
    echo "RRC_COUNTERS node=$n $(tr '\n' ' ' < "$EV/counters_$n.txt")"
    [ -s "$k" ] || { echo "RRC_NOTE node=$n kernel log read back empty: its probe counts are NOT measured"; terr=$((terr + 1)); }
    cv() { kv "$1" "$EV/counters_$n.txt" | tr -dc 0-9; }
    cu=$(cv reg_rel_undurable); cr=$(cv reg_rel_land_retried); cw=$(cv reg_rel_land_wedge); cm=$(cv reg_merge_own_seen); cb=$(cv reg_blind_discharge)
    if [ -z "$cu" ] || [ -z "$cr" ] || [ -z "$cw" ] || [ -z "$cm" ] || [ -z "$cb" ]; then
        echo "RRC_NOTE node=$n counters not read back: the witness is NOT measured on this node"; terr=$((terr + 1))
    else
        tcu=$((tcu + cu)); tcr=$((tcr + cr)); tcw=$((tcw + cw)); tcm=$((tcm + cm)); tcb=$((tcb + cb))
    fi
    for c in $XCTRS; do
        xv=$(kv "XC_$c" "$EV/counters_$n.txt" | tr -dc 0-9)
        if [ -z "$xv" ]; then echo "RRC_NOTE node=$n counter $c not read back"; terr=$((terr + 1)); else xsum[$c]=$(( ${xsum[$c]:-0} + xv )); fi
    done
    tdf=$((tdf + df)); tinrel=$((tinrel + inrel)); tmo=$((tmo + mo)); tland=$((tland + ld)); twedge=$((twedge + lw + iw)); toops=$((toops + ${oo:-0})); thung=$((thung + hung))
    if [ -n "${AGQ+x}" ]; then
        p1=$(cv dir_room_pass1_n); bn=$(cv ag_bounded_n); bb=$(cv ag_bounded_busy_n); bm=$(cv ag_bounded_max_ms)
        drs=$(grep -a -c 'P-DIR-ROOM-SLOW' "$k")
        drm=$(grep -a -o 'P-DIR-ROOM-SLOW site=[a-z-]* ms=[0-9]*' "$k" | sed 's/.* ms=//' | sort -n | tail -1)
        echo "RRC_AGB node=$n pass1=${p1:--} bounded=${bn:--} busy=${bb:--} max_ms=${bm:--} dirroom_slow=$drs dirroom_max_ms=${drm:-0}"
        if [ -z "$p1" ] || [ -z "$bn" ] || [ -z "$bb" ] || [ -z "$bm" ]; then
            echo "RRC_NOTE node=$n bounded-acquire counters not read back: the exposure is NOT measured on this node"; terr=$((terr + 1))
        else
            tp1=$((tp1 + p1)); tbn=$((tbn + bn)); tbb=$((tbb + bb)); [ "$bm" -gt "$tbm" ] && tbm=$bm
        fi
        tdrs=$((tdrs + drs)); [ "${drm:-0}" -gt "$tdrm" ] && tdrm=${drm:-0}
    fi
done

# The verdict reads the counters: the probe lines are rate-limited prints, so their counts are a
# floor, never a measurement.  A non-durable release is a drain that gave up with the core in
# the AIL and was NOT then landed by reg_release_land bit 1 (undurable - retried, which with
# LAND=0 is every one), or a regular file discharged clean over a merged-away image inside its
# release (blind).
tnd=$((tcu - tcr))
twedge=$((twedge > tcw ? twedge : tcw))
agbf=""
[ -n "${AGQ+x}" ] && agbf=" pass1=$tp1 bounded=$tbn busy=$tbb agb_max_ms=$tbm dirroom_slow=$tdrs dirroom_max_ms=$tdrm"
xf=""
for c in $XCTRS; do xf="$xf xctr_$c=${xsum[$c]:--}"; done
echo "RRC_LAP config=$CONFIG label=$LABEL land=${lval:--} nodes=$NN checked=$tchecked bad=$tbad err=$terr slow=$tslow undurable=$tcu landed=$tcr nondurable_rel=$tnd blind_inrel=$tcb merge_own=$tcm land_wedge=$twedge oops=$toops hung=$thung lines_durable_fail=$tdf lines_p241_inrel=$tinrel lines_merge_own=$tmo lines_landed=$tland wslow=$twslow max_op_ms=$tmaxop agq=${qval:--}$agbf params=[$PARAMS]$xf dyndbg_off=$DYNDBG_OFF evidence=$EV $(date -u +%FT%TZ)"
if [ "$toops" -gt 0 ] || [ "$thung" -gt 0 ] || [ "$twedge" -gt 0 ] || [ "$tslow" -gt 0 ] || [ "$twslow" -gt 0 ] || [ "$terr" -gt 0 ]; then
    echo "RESULT: FAULT oops=$toops hung=$thung wedge=$twedge slow=$tslow wslow=$twslow err=$terr (stale=$tbad nondurable_rel=$tnd blind_inrel=$tcb)"; exit 6
fi
[ "$tchecked" -gt 0 ] || { echo "RESULT: FAULT no reader checked a file: the workload did not run"; exit 6; }
if [ "$tbad" -gt 0 ]; then echo "RESULT: STALE $tbad of $tchecked cold reads saw other bytes than the writer's (nondurable_rel=$tnd blind_inrel=$tcb)"; exit 1; fi
if [ $((tnd + tcb)) -gt 0 ]; then echo "RESULT: WITNESS no stale read of $tchecked, but nondurable_rel=$tnd blind_inrel=$tcb"; exit 5; fi
echo "RESULT: CLEAN $tchecked cold reads saw the writer's bytes; no non-durable release (undurable=$tcu landed=$tcr merge_own=$tcm)"
exit 0
