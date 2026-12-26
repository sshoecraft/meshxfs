#!/bin/bash
# pathload_mutex_estale_ab.sh — does the path rows' load still get ESTALE from
# its cross-node mutex, with the lookup's re-reading on and off, on one build?
# (D-4CAWMPATH-PATHLOAD-MUTEX-DIR-CONTENTION-RETURNS-ESTALE)
#
# THE SHAPE.  tests/mpath/pathload.py's mutex is mkdir of one shared name
# (pathload/shared/LOCK; EEXIST = busy), an O_EXCL marker inside, a listing,
# unlink, rmdir.  Every node runs it every lap.  On the path rows it failed
# 'mutex ERR ESTALE' 1-12 times a node a row at 2 and 4 nodes, CAW and TCP,
# inside the fault windows and outside them.  Every one on
# board_20261109T014544Z-pool-test3-test4-test19-test20_path_failover was the
# same kernel sequence on the failing node (test3 7 of 7, test4 9 of 9):
#   P-RECYCLE-POISONED ... disk_mode=00 outcome=refused error=-116
#   P26-IGET-FAIL dp=<shared> name="LOCK" ... err=-116
#   P-LKERR name="LOCK" stage=2 err=-116
#   P-ESTALE-OUT op=lookup attempt=1
# i.e. the lookup of LOCK read an entry naming LOCK's previous number, which a
# peer's rmdir had freed; the get of that number met this node's dead shell,
# re-read the platter, found it free and refused -ESTALE, and xfs_lookup
# returned that.  attempt=1 only: filename_mkdirat returns an -ESTALE from its
# own lookup (filename_create) without the LOOKUP_REVAL retry, so the mkdir
# failed outright.
#
# HYPOTHESIS (written before the first lap): the application ESTALE is that
# lookup's -ESTALE, and reading the parent again on it (the module parameter
# lookup_iget_estale_relookup, default 8 readings; 0 returns the -ESTALE as
# before) turns each one into the name's current answer: gone (mkdir creates
# it), another number, or this one live.  FALSIFIED if an arm at 8 still
# returns ESTALE to the load, or the arms at 0 return ESTALE with no
# P-RECYCLE-POISONED outcome=refused / P-ESTALE-OUT op=lookup beside them
# (then the ESTALE has another source and the fix answers the wrong one).
#
# THE LAP.  One prep of MXFS_CONFIG on the queue's pool nodes; then ARMS runs
# of the load with no fault, ARM_S seconds each, all on one mount, the
# parameter written on every node before each (no module argument, so the
# build and the prep are the same for both arms).  pathload.py now logs which
# call failed: 'mutex ERR ESTALE at=<call> path=<path>'.  Per arm and node:
# the load's report (laps, errors, mutex held/busy, double grants), every
# failed operation, the parameter's counters (lookup_iget_estale_relookup_n,
# lookup_iget_estale_exhausted_n) and estale_out; per arm, from each node's
# kernel log between the arm's marks, the four lines above and
# 'P201-RELOOKUP ... why=iget-estale'.  The volume's cold audit is the next
# queue line (tests/pool_volume_check.sh), not this lap's.
#
# VERDICT (written before the first lap):
#   PASS     every arm at a non-zero value had no failed operation, no double
#            grant and the mutex held on every node, its re-readings ran
#            (relookup_n > 0 summed over those arms), and the arms at 0 had at
#            least one ESTALE in all: the control reproduced, the fix did not.
#   FAIL     an arm at a non-zero value had a failed operation or a double
#            grant, or a load ran no lap / did not report.
#   VACUOUS  the fix arms were clean but the control arms had no ESTALE (the
#            race was not reached; nothing proved), or no re-reading ran.
#   ABORT    the prep, a node's build or mount, the parameter, or a capture
#            failed: nothing about MXFS was measured.
#
# BOUNDS (derived): prep 300 s (tests/suite/manifest prep_cluster); each arm:
# the parameter and marks 20 s, the load start 30 s, ARM_S, the stop and
# report 60 s (tests/lib/lap_load.sh), the counters 20 s; the kernel logs 120 s
# in parallel.  At ARMS="0 8 0 8" ARM_S=120: 300 + 4 x 250 + 120 = 1420 s;
# queue bound 1500.
#
# Usage: tests/pathload_mutex_estale_ab.sh <label>
# Env:   MXFS_NODE_LIST (the queue's pool nodes; required), MXFS_CONFIG
#        (2/disk/caw/direct), ARMS ("0 8 0 8": the parameter's value per arm),
#        ARM_S (120)
# Exit 0 PASS, 1 FAIL, 2 ABORT, 3 VACUOUS.
set -u
LABEL=${1:?label}
cd "$(dirname "$0")/.." || exit 2
NREPO=/src/$(basename "$PWD")
export MXFS_CONFIG=${MXFS_CONFIG:-2/disk/caw/direct}
ARMS=${ARMS:-"0 8 0 8"}
ARM_S=${ARM_S:-120}
case "$ARM_S$(tr -d ' ' <<<"$ARMS")" in *[!0-9]*) echo "RESULT: ABORT label=$LABEL -- ARMS and ARM_S must be numbers"; exit 2 ;; esac
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_pmxestale_$LABEL
mkdir -p "$OUT"
fails=0
. tests/lib/rig.sh
. tests/lib/lap_load.sh
[ -n "${MXFS_NODE_LIST:-}" ] || { echo "RESULT: ABORT label=$LABEL -- no MXFS_NODE_LIST: run it from a lap queue with a #@pool line evidence=$OUT"; exit 2; }
IFS=, read -r -a ALLN <<<"$MXFS_NODE_LIST"
NN=${MXFS_CONFIG%%/*}
[ "${#ALLN[@]}" -ge "$NN" ] && [ "$NN" -ge 2 ] || { echo "RESULT: ABORT label=$LABEL -- MXFS_NODE_LIST has ${#ALLN[@]} nodes, $MXFS_CONFIG needs $NN (>= 2) evidence=$OUT"; exit 2; }
NODES=("${ALLN[@]:0:$NN}")
PARM=/sys/module/mxfs/parameters
KNOB=$PARM/lookup_iget_estale_relookup
MNT=/mnt/shared
MARK="PMXESTALE-$LABEL-$$"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
want=$(modinfo -F srcversion "${MXFS_KO:-mxfs.ko}")
echo "=== pathload_mutex_estale_ab label=$LABEL $MXFS_CONFIG [${NODES[*]}] arms=[$ARMS] arm_s=$ARM_S build=$want ko=${MXFS_KO:-mxfs.ko} out=$OUT $(date -u +%FT%TZ) ==="

MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" prep_cluster > "$OUT/prep.log" 2>&1
prc=$?
echo "STAGE prep rc=$prc wall=$(el)s"
[ $prc = 0 ] && grep -aq 'prep_cluster OK' "$OUT/prep.log" \
    || { echo "RESULT: ABORT label=$LABEL stage=prep wall=$(el)s evidence=$OUT"; exit 2; }
for n in "${NODES[@]}"; do
    measure "$n" 20 "$OUT/${n}_info.txt" '^INFO sv=' "$n's build, mount, parameter and kernel-log stream" \
        "echo INFO sv=\$(cat /sys/module/mxfs/srcversion) m=\$(grep -c ' $MNT mxfs ' /proc/mounts) knob=\$(test -w $KNOB && cat $KNOB || echo none) stream=\$(test -s /root/dmesg.stream && echo 1 || echo 0); echo $MARK > /dev/kmsg"
    echo "  $(cat "$OUT/${n}_info.txt")"
    ck "$n runs the queue's build" "$(field "$OUT/${n}_info.txt" sv)" "$want"
    ck "$n has the volume mounted" "$(field "$OUT/${n}_info.txt" m)" 1
    ck "$n has /root/dmesg.stream (the prep starts it)" "$(field "$OUT/${n}_info.txt" stream)" 1
    [ "$(field "$OUT/${n}_info.txt" knob)" != none ] || { echo "  FAIL $n's build has no $KNOB (not the fix's build)"; fails=$((fails + 1)); }
done
[ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL stage=setup wall=$(el)s evidence=$OUT"; exit 2; }

LD=""
LOADS=0
lap_exit() {
    [ "$LOADS" = 1 ] && [ -n "$LD" ] && lap_load_end "$LD" "$OUT" "${NODES[@]}" > /dev/null
    # leave every node at the shipped default
    for n in "${NODES[@]}"; do rs 15 "$n" "echo 8 > $KNOB" > /dev/null 2>&1; done
}
trap lap_exit EXIT

k=0
A_VAL=(); A_ESTALE=(); A_ERRS=(); A_DG=(); A_RELOOK=(); A_EXH=(); A_BADLOAD=()
for v in $ARMS; do
    k=$((k + 1))
    mkdir -p "$OUT/arm$k"
    LD=/run/pmxestale_${LABEL}_$k
    for n in "${NODES[@]}"; do
        measure "$n" 20 "$OUT/arm$k/${n}_set.txt" '^SET v=[0-9]+$' "$n's parameter for arm $k" \
            "echo $v > $KNOB && echo 0 > $PARM/estale_out && echo '$MARK-arm$k-start' > /dev/kmsg && echo SET v=\$(cat $KNOB)"
        ck "arm $k: $n's lookup_iget_estale_relookup reads back" "$(field "$OUT/arm$k/${n}_set.txt" v)" "$v"
    done
    [ $fails = 0 ] || { echo "RESULT: ABORT label=$LABEL stage=arm$k-set wall=$(el)s evidence=$OUT"; exit 2; }
    LOADS=1
    lap_load_prefix $(( 2 * (ARM_S + 60) ))
    for n in "${NODES[@]}"; do
        measure "$n" 30 "$OUT/arm$k/${n}_load_start.txt" '^LOAD_STARTED$' "$n's load for arm $k" \
            "rm -rf $LD; mkdir -p $LD; rm -f $LD.stop; nohup setsid $LAP_LOAD_PFX python3 $NREPO/tests/mpath/pathload.py run $n $MNT $LD $LD.stop > $LD.out 2>&1 < /dev/null & echo LOAD_STARTED"
    done
    sleep "$ARM_S"
    lap_load_end "$LD" "$OUT/arm$k" "${NODES[@]}"
    LOADS=0
    A_VAL[$k]=$v; A_ESTALE[$k]=0; A_ERRS[$k]=0; A_DG[$k]=0; A_RELOOK[$k]=0; A_EXH[$k]=0; A_BADLOAD[$k]=0
    for n in "${NODES[@]}"; do
        measure "$n" 20 "$OUT/arm$k/${n}_counters.txt" '^CNT relookup_n=[0-9]+ exhausted_n=[0-9]+ ' "$n's counters for arm $k" \
            "echo '$MARK-arm$k-end' > /dev/kmsg; echo CNT relookup_n=\$(cat $PARM/lookup_iget_estale_relookup_n) exhausted_n=\$(cat $PARM/lookup_iget_estale_exhausted_n) estale_out=[\$(cat $PARM/estale_out)]"
        le=$OUT/arm$k/${n}_load_end.txt
        pl=$(grep -a '^PATHLOAD ' "$le" | tail -1)
        if [ -z "$pl" ]; then
            echo "  FAIL arm $k: $n's load printed no report"; A_BADLOAD[$k]=$((A_BADLOAD[$k] + 1)); continue
        fi
        e=$(sed -n 's/.* err=\([0-9]*\).*/\1/p' <<<"$pl"); d=$(sed -n 's/.*double_grant=\([0-9]*\).*/\1/p' <<<"$pl")
        lp=$(sed -n 's/.* laps=\([0-9]*\).*/\1/p' <<<"$pl"); h=$(sed -n 's/.*mutex_held=\([0-9]*\).*/\1/p' <<<"$pl")
        es=$(awk '/^--- failed operations/{f=1;next} /^--- /{f=0} f && / ERR ESTALE/' "$le" | grep -ac .)
        [ "${lp:-0}" -gt 1 ] && [ "${h:-0}" -gt 0 ] || { echo "  FAIL arm $k: $n's load ran ${lp:-no} laps, held the mutex ${h:-no} times"; A_BADLOAD[$k]=$((A_BADLOAD[$k] + 1)); }
        r=$(field "$OUT/arm$k/${n}_counters.txt" relookup_n); x=$(field "$OUT/arm$k/${n}_counters.txt" exhausted_n)
        A_ESTALE[$k]=$((A_ESTALE[$k] + es)); A_ERRS[$k]=$((A_ERRS[$k] + ${e:-0})); A_DG[$k]=$((A_DG[$k] + ${d:-0}))
        A_RELOOK[$k]=$((A_RELOOK[$k] + r)); A_EXH[$k]=$((A_EXH[$k] + x))
        echo "  arm $k v=$v $n: ${pl#PATHLOAD } estale=$es relookup_n=$r exhausted_n=$x $(grep -ao 'estale_out=\[[^]]*\]' "$OUT/arm$k/${n}_counters.txt")"
        awk '/^--- failed operations/{f=1;next} /^--- /{f=0} f' "$le" | head -8 | sed 's/^/      /'
    done
    echo "  arm $k v=$v done at +$(el)s: estale=${A_ESTALE[$k]} errors=${A_ERRS[$k]} double_grant=${A_DG[$k]} relookup_n=${A_RELOOK[$k]} exhausted_n=${A_EXH[$k]} bad_loads=${A_BADLOAD[$k]}"
done
LD=""

# each node's kernel log, and per arm the lines that say where an ESTALE came from
pids=()
for n in "${NODES[@]}"; do
    ( timeout 120 "$SSH" "$n" "gzip -c /root/dmesg.stream" < /dev/null 2>/dev/null > "$OUT/${n}_dmesg_stream.gz" ) & pids+=($!)
done
wait "${pids[@]}"
for n in "${NODES[@]}"; do
    m=$(zcat "$OUT/${n}_dmesg_stream.gz" 2>/dev/null | grep -acF -- "$MARK-arm$k-end")
    [ "${m:-0}" -ge 1 ] || { echo "RESULT: ABORT label=$LABEL stage=kernel-log -- $n's kernel log does not hold the last arm's end mark evidence=$OUT"; exit 2; }
done
for i in $(seq 1 "$k"); do
    for n in "${NODES[@]}"; do
        zcat "$OUT/${n}_dmesg_stream.gz" | awk -v a="$MARK-arm$i-start" -v b="$MARK-arm$i-end" 'index($0, a) {f=1} f; index($0, b) {f=0}' > "$OUT/arm$i/${n}_kmsg.txt"
        printf '  arm %s v=%s %s kernel: estale_out_lookup=%s recycle_refused=%s iget_fail_116=%s lkerr_stage2_116=%s relookup_iget_estale=%s\n' "$i" "${A_VAL[$i]}" "$n" \
            "$(grep -ac 'P-ESTALE-OUT op=lookup' "$OUT/arm$i/${n}_kmsg.txt")" \
            "$(grep -ac 'P-RECYCLE-POISONED.*outcome=refused' "$OUT/arm$i/${n}_kmsg.txt")" \
            "$(grep -ac 'P26-IGET-FAIL.*err=-116' "$OUT/arm$i/${n}_kmsg.txt")" \
            "$(grep -ac 'P-LKERR.*stage=2 err=-116' "$OUT/arm$i/${n}_kmsg.txt")" \
            "$(grep -ac 'P201-RELOOKUP.*why=iget-estale' "$OUT/arm$i/${n}_kmsg.txt")"
    done
done

c_es=0; c_err=0; c_dg=0; f_es=0; f_err=0; f_dg=0; f_rl=0; f_ex=0; bad=0
for i in $(seq 1 "$k"); do
    bad=$((bad + A_BADLOAD[$i]))
    if [ "${A_VAL[$i]}" = 0 ]; then
        c_es=$((c_es + A_ESTALE[$i])); c_err=$((c_err + A_ERRS[$i])); c_dg=$((c_dg + A_DG[$i]))
    else
        f_es=$((f_es + A_ESTALE[$i])); f_err=$((f_err + A_ERRS[$i])); f_dg=$((f_dg + A_DG[$i]))
        f_rl=$((f_rl + A_RELOOK[$i])); f_ex=$((f_ex + A_EXH[$i]))
    fi
done
REP="control_estale=$c_es control_errors=$c_err control_double_grant=$c_dg fix_estale=$f_es fix_errors=$f_err fix_double_grant=$f_dg fix_relookups=$f_rl fix_exhausted=$f_ex bad_loads=$bad wall=$(el)s"
if [ "$f_err" != 0 ] || [ "$f_dg" != 0 ] || [ "$bad" != 0 ] || [ "$c_dg" != 0 ]; then
    echo "RESULT: FAIL pathload_mutex_estale_ab label=$LABEL $REP evidence=$OUT"; exit 1
fi
if [ "$c_es" = 0 ] || [ "$f_rl" = 0 ]; then
    echo "RESULT: VACUOUS pathload_mutex_estale_ab label=$LABEL $REP -- the control returned no ESTALE or the fix arms read nothing again evidence=$OUT"; exit 3
fi
echo "RESULT: PASS pathload_mutex_estale_ab label=$LABEL $REP evidence=$OUT"
exit 0
