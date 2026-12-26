#!/bin/bash
# sole_survivor_residue_lap.sh -- one FAULT lap for the steps a sole survivor used to skip (the D-SOLE-SURVIVOR-*
# records), on a prepared rig of two nodes (both mounted at /mnt/shared: `./run.sh <config> --pool prep_cluster`
# first).
#
# WHY.  tests/sole_survivor_steps_lap.sh shows a sole survivor REACHING each step's test (sole_survivor_ran_n) and
# taking the multi-node arm.  It leaves no residue: in lapq_ssn1's six survivor logs not one step printed the line
# it prints when it meets what it exists for (tests/sole_survivor_marker_count.py).  This lap leaves one named
# residue while the peer is a member, departs the peer cleanly, and makes the survivor (A) meet the residue alone.
#
# MODE=quar      (site 50, MXFS_SS_DIALLOC_QUARANTINE).  A frees inode X and its free image reaches the platter;
#                tests/dinode_inject.py plants a LIVE dinode under X (inobt FREE, platter LIVE, as
#                tests/dialloc_disklive_inject.sh does); A drops its caches and creates NQ files: its validator
#                quarantines X (P-DIALLOC-DISKLIVE ino=X).  B departs.  A, alone, creates NQA files in the same
#                directory.  STEP: P-DIALLOC-QUAR-STEP ino=X after the departure (the walk stepped over X).
#                DAMAGE: a created file with number X, P-CR62, a shutdown, a failed create.  X is set free on the
#                platter again before the cold check when no file took it.
# MODE=incarn    (site 40, MXFS_SS_RELOAD_CROSS_INCARN).  A creates F (inode N) and holds a descriptor on it
#                (tests/stale_fd_hold.py).  B chmods F and syncs: A's grant is gone and B's image is home.  B
#                departs.  tests/dinode_inject.py then plants another generation under N from A's host (after B's
#                unmount returned, so no flush of B's can overwrite it; before A does anything with N).  A, alone,
#                writes through the descriptor.  STEP: P977-RELOAD-EXPOSED-MISMATCH or P-RELOAD-XINCARN-POISON
#                ino=N after the departure, and the write refused.  DAMAGE: the write returned 0, the platter's
#                generation under N is no longer the planted one, or F's content changed.
# MODE=peerfree  (sites 41 and 42; with SITES_CLEAR=41,42 sites 54 and 57).  The shape of
#                tests/peer_last_closer_ab.sh: A removes F while dbg_unlink_live_delay_ms holds its rm after the
#                commit with the inode live; B's `touch -c F`, held after its lookup by dbg_setattr_time_delay_ms,
#                takes the grant, reads nlink 0, drops the last reference and frees the life.  B departs while
#                A's rm still sleeps.  A's rm wakes ALONE and inactivates a life its peer already freed.
#                STEP (default): P-INACT-LOCAL-EPOCH ino=N verdict=peer-freed after the departure.
#                STEP (SITES_CLEAR holds 41): P-DIFREE-DBL and IFREE-REVALIDATE-SKIP ino=N after the departure
#                (xfs_difree_inobt's abort for a bit already free), with P3-SKIP-DBLFREE counted beside it.
#                DAMAGE: a shutdown or fault line, a failed operation, a cold check that is not CLEAN.
#
# ARMS.  ARM=1 leaves sole_survivor_multi at the module's default; ARM=0 is the same-build control (alone now
# answers single-node, as before).  SITES_CLEAR=<n,n,...> clears those bits of sole_survivor_sites on A (one step's
# control with the rest of the mount on the multi-node arms).  ROLE=fix|control says how the lap is graded; it
# defaults to fix for ARM=1 and control for ARM=0.
#
#   RESULT: CLEAN            (fix) the residue was present at the departure, the step ran on the sole survivor,
#                            no damage, the platter's and A's view equal the expected set, the cold check CLEAN
#   RESULT: FAIL             (fix) the residue was present and the step ran, and there is damage (the line says)
#   RESULT: CONTROL-EXPOSED  (control) the residue was present, the step was skipped, and there is damage
#   RESULT: CONTROL-SKIPPED  (control) the residue was present and the step was skipped; no damage seen
#   RESULT: VACUOUS          the residue was absent at the departure, or (fix) the step did not run, or (control)
#                            the step was not skipped: the lap measured nothing and is NOT a pass
#   RESULT: OTHER            a view or the remount could not be read
#   RESULT: ABORT            a precondition or a step's command failed (stage= says which)
# The line carries residue_present=, step_ran=, step_skipped=, the mode's own measures, the counters' deltas for
# the mode's sites (the whole lists are in the evidence directory's counters_delta.txt), both views' missing= and
# extra=, the cold check's verdict and fault_lines=.
#
# Usage: MODE=quar|incarn|peerfree ARM=0|1 [SITES_CLEAR=41,42] [ROLE=fix|control] [LABEL=x] \
#            tests/sole_survivor_residue_lap.sh [<node-A> <node-B>]
#   (no nodes named: the first two of MXFS_POOL_NODES, as a lap queue with '#@pool 2' hands them over)
# Bound, derived from tests/sole_survivor_steps_lap.sh's measured laps (44 and 47 s in lapq_ssm1 for ~40 ssh
# calls, a few hundred file operations, B's unmount, the single-node wait, B's remount and the cold check),
# doubled: 94 s; plus the single-node wait at its cap (30 s) and per mode: quar six injector or geometry reads at
# ~3 s and 10 s of settling sleeps (30 s); incarn the same and the descriptor write's poll at its cap of 20 s
# (50 s); peerfree the live-unlink delay (60 s), the touch's delay and poll (15 s) and 15 s of settling (90 s).
# A queue line bounds the lap at 154 (quar), 174 (incarn) or 214 s (peerfree) after its prep.
# Evidence: /mxfs/evidence/sole_survivor_residue/<UTC stamp>_<label>/
# Exit: 0 CLEAN, CONTROL-EXPOSED or CONTROL-SKIPPED; 1 FAIL; 2 ABORT; 3 VACUOUS or OTHER.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSH="$REPO/tools/mxfs_sshpass.sh"
if [ "$#" -ge 2 ]; then
    A=$1
    B=$2
else  # inside a lap queue that holds its VMs with '#@pool 2'
    IFS=, read -r A B rest <<<"${MXFS_POOL_NODES:-}"
fi
[ -n "${A:-}" ] && [ -n "${B:-}" ] || { echo "RESULT: ABORT stage=args two nodes are needed: name them, or run from a lap queue with '#@pool 2'"; exit 2; }
MODE=${MODE:?MODE=quar, incarn or peerfree}
case "$MODE" in quar|incarn|peerfree) ;; *) echo "RESULT: ABORT stage=args MODE must be quar, incarn or peerfree"; exit 2 ;; esac
ARM=${ARM:?ARM=0 (control) or 1 (a sole survivor stays on the multi-node arms)}
case "$ARM" in 0|1) ;; *) echo "RESULT: ABORT stage=args ARM must be 0 or 1"; exit 2 ;; esac
SITES_CLEAR=${SITES_CLEAR:-}
ROLE=${ROLE:-}
[ -n "$ROLE" ] || { [ "$ARM" = 1 ] && ROLE=fix || ROLE=control; }
case "$ROLE" in fix|control) ;; *) echo "RESULT: ABORT stage=args ROLE must be fix or control"; exit 2 ;; esac
mask=-1
for b in ${SITES_CLEAR//,/ }; do
    case "$b" in ''|*[!0-9]*) echo "RESULT: ABORT stage=args SITES_CLEAR holds '$b'"; exit 2 ;; esac
    [ "$b" -lt 64 ] || { echo "RESULT: ABORT stage=args SITES_CLEAR holds '$b'"; exit 2; }
    mask=$(( mask & ~(1 << b) ))
done
MASK_HEX=$(printf '0x%x' "$mask")
MASK_DEC=$(printf '%u' "$mask")
NQ=${NQ:-16}          # quar: files A creates while B is a member (the validator meets X)
NQA=${NQA:-80}        # quar: files A creates alone (more than one inode record's 64)
LIVE_MS=${LIVE_MS:-60000}    # peerfree: how long A's rm holds the unlinked inode live
TOUCH_MS=${TOUCH_MS:-3000}   # peerfree: how long B's touch waits after its lookup
NK=8                  # peerfree: files A creates alone afterwards
NPY=/src/mxfs/tests   # the tree's tests/ as the nodes see it
NTOOLS=/src/mxfs/tools
MNT=/mnt/shared
P=/sys/module/mxfs/parameters
DD=/sys/kernel/debug/dynamic_debug/control
T=$(printf '%04x' $((RANDOM & 0xffff)))
R=$MNT/ssr$T
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
LABEL=${LABEL:-ssr$MODE$ARM}
MARK="SSRLAP-MARK-$STAMP-$T"
OUT="/mxfs/evidence/sole_survivor_residue/${STAMP}_$LABEL"
mkdir -p "$OUT" || { echo "RESULT: ABORT stage=evidence no directory"; exit 2; }

on() {  # <host> <timeout> <cmd>
    timeout "$2" "$SSH" "$1" "$3" < /dev/null 2>/dev/null | grep -avE '^Warning:|^Unauthorized|^If you'
    return "${PIPESTATUS[0]}"
}
view() {  # <host> <file>: every name under R with its type and, for a regular file, its content hash
    on "$1" 90 "cd $R && find . -mindepth 1 \\( -type d -printf 'd %p\\n' \\) -o \\( -type f -printf 'f %p ' -exec sh -c 'md5sum < \"\$1\" | cut -c1-32' x {} \\; \\) | sort" > "$2"
}
counters() {  # <file>: A's three sole-survivor counters, one per line
    on "$A" 20 "cat $P/sole_survivor_multi_n; cat $P/sole_survivor_ran_n; cat $P/sole_survivor_skipped_n" > "$1"
}
inject() {  # <out file> <ino> <op> [<gen>]: tests/dinode_inject.py on A's host against the shared device
    on "$A" 30 "python3 $NPY/dinode_inject.py $dev $XOFF $2 $3 ${4:-}" > "$1" 2>&1
}
klines() {  # <fixed text>: lines of A's kernel log since the lap's mark that hold it
    on "$A" 30 "dmesg | sed -n '/$MARK/,\$p' | grep -acF -- '$1'"
}
md5of() { printf '%s\n' "$1" | md5sum | cut -c1-32; }
restored=0
restore() {
    [ "$restored" = 1 ] && return
    restored=1
    on "$A" 20 "echo ${multi0:-1} > $P/sole_survivor_multi; echo ${count0:-0} > $P/sole_survivor_count; echo ${sites0:-18446744073709551615} > $P/sole_survivor_sites; echo 0 > $P/dbg_unlink_live_delay_ms; true" > /dev/null
    on "$B" 20 "[ -e $P/dbg_setattr_time_delay_ms ] && echo 0 > $P/dbg_setattr_time_delay_ms; true" > /dev/null
}
abort() { restore; echo "RESULT: ABORT label=$LABEL mode=$MODE arm=$ARM stage=$1 $2 evidence=$OUT"; exit 2; }

# 1. precondition, knobs, geometry
for h in "$A" "$B"; do
    [ "$(on "$h" 20 "grep -c ' $MNT mxfs ' /proc/mounts")" = 1 ] || abort precondition "$h does not have one mxfs mount on $MNT"
done
dev=$(on "$A" 20 "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1; exit}' /proc/mounts")
k0=$(on "$A" 20 "cat $P/sole_survivor_multi $P/sole_survivor_count $P/sole_survivor_sites 2>/dev/null | tr '\n' ' '")
read -r multi0 count0 sites0 <<<"$k0"
[ -n "${sites0:-}" ] || abort precondition "A's module lacks the sole-survivor switches (read '$k0', srcversion $(on "$A" 20 "cat /sys/module/mxfs/srcversion"))"
on "$A" 20 "echo $ARM > $P/sole_survivor_multi && echo $MASK_HEX > $P/sole_survivor_sites && echo 1 > $P/sole_survivor_count && echo 'format MXFS-MEMBERSHIP +p' > $DD" > /dev/null
kn=$(on "$A" 20 "cat $P/sole_survivor_multi $P/sole_survivor_count $P/sole_survivor_sites | tr '\n' ' '")
[ "$kn" = "$ARM 1 $MASK_DEC " ] || abort knobs "A read back '$kn', wanted '$ARM 1 $MASK_DEC '"
VA=$(on "$A" 20 "cat /sys/module/mxfs/srcversion")
VB=$(on "$B" 20 "cat /sys/module/mxfs/srcversion")
# --geometry: the form that answers on a mounted node (the full check is refused there, rc 4), as
# tests/create_dir_room_lap.sh reads it; 30 s as that lap allows
on "$A" 30 "$NTOOLS/chk_mxfs --geometry $dev 2>&1" > "$OUT/geometry.txt"
XOFF=$(grep -aoE 'xfs_data_offset=[0-9]+' "$OUT/geometry.txt" | head -1 | cut -d= -f2)
[ -n "$XOFF" ] || abort geometry "chk_mxfs --geometry printed no xfs_data_offset on $A: $(head -2 "$OUT/geometry.txt" | tr '\n' ' ' | cut -c1-160)"
echo "SSR_DEV A=$A B=$B srcversion_a=$VA srcversion_b=$VB mode=$MODE arm=$ARM role=$ROLE sites_clear=[$SITES_CLEAR] sites=$MASK_HEX dev=$dev xfs_off=$XOFF root=$R knobs_before=[multi=$multi0 count=$count0 sites=$sites0]" | tee "$OUT/dev.txt"
for h in "$A" "$B"; do on "$h" 20 "echo '$MARK' > /dev/kmsg" > /dev/null; done
on "$A" 20 "mkdir -p $R" > /dev/null || abort root "A could not make $R"

residue=0       # 1 = the residue was there when B left
measures=""     # the mode's own fields for the RESULT line
X=""
GEN=""

# 2. the residue, while B is a member
case "$MODE" in
quar)
    X=$(on "$A" 40 "mkdir $R/q && cd $R/q && dd if=/dev/zero of=f0 bs=4k count=1 status=none && sync -f . && x=\$(stat -c %i f0) && rm -f f0 && sync -f . && sleep 2 && sync && echo \$x")
    case "$X" in ''|*[!0-9]*) abort seed "A could not create and free the seed inode (got '$X')" ;; esac
    inject "$OUT/show_seed.txt" "$X" show
    grep -aq 'before magic=4d4e mode=00 ' "$OUT/show_seed.txt" || abort seed "X=$X is not free on the platter: $(grep -a '^before' "$OUT/show_seed.txt" | cut -c1-120)"
    GEN=$(( (RANDOM << 15 | RANDOM) & 0x7fffffff ))
    inject "$OUT/plant.txt" "$X" setlive "$GEN"
    grep -aq "after magic=4d4e mode=0100644 nlink=1 gen=$GEN crc=0x[0-9a-f]* crc_ok=1" "$OUT/plant.txt" || abort plant "the live image under X=$X did not verify"
    on "$A" 40 "sync; echo 2 > /proc/sys/vm/drop_caches; sleep 1; echo 2 > /proc/sys/vm/drop_caches; echo dropped" | grep -q dropped || abort plant "A could not drop its caches"
    on "$A" 60 "cd $R/q && bad=0; i=0; while [ \$i -lt $NQ ]; do echo q-g\$i > g\$i || bad=\$((bad + 1)); i=\$((i + 1)); done; sync -f . ; echo create_bad=\$bad; stat -c %i g* | sort -n | tr '\n' ' '; echo" > "$OUT/creates_multi.txt" 2>&1
    on "$B" 30 "ls $R/q | wc -l" > "$OUT/b_lists_q.txt"
    multi_bad=$(grep -ao 'create_bad=[0-9]*' "$OUT/creates_multi.txt" | cut -d= -f2)
    multi_gotx=$(grep -av 'create_bad' "$OUT/creates_multi.txt" | tr ' ' '\n' | grep -acx "$X")
    quar_multi=$(klines "P-DIALLOC-DISKLIVE ino=$X ")
    inject "$OUT/show_depart.txt" "$X" show
    live=0
    grep -aq "before magic=4d4e mode=0100644 nlink=1 gen=$GEN " "$OUT/show_depart.txt" && live=1
    [ "${quar_multi:-0}" -ge 1 ] && [ "$live" = 1 ] && [ "${multi_gotx:-1}" = 0 ] && residue=1
    measures="x=$X quarantined_multi=${quar_multi:-?} platter_live_at_departure=$live multi_create_bad=${multi_bad:-?} multi_got_x=${multi_gotx:-?}"
    ;;
incarn)
    N=$(on "$A" 30 "mkdir $R/i && printf 'incarn-original\n' > $R/i/f && sync -f $R && stat -c %i $R/i/f")
    case "$N" in ''|*[!0-9]*) abort file "A could not create F (got '$N')" ;; esac
    X=$N
    on "$A" 20 "nohup python3 $NPY/stale_fd_hold.py $R/i/f /tmp/ssr$T.go /tmp/ssr$T.res 170 > /dev/null 2>&1 < /dev/null & sleep 2; cat /tmp/ssr$T.res" > "$OUT/holder_ready.txt"
    grep -aq "^READY ino=$N " "$OUT/holder_ready.txt" || abort holder "A's descriptor holder printed '$(tr '\n' ' ' < "$OUT/holder_ready.txt" | cut -c1-120)'"
    gen_a=$(grep -ao 'gen=[0-9?]*' "$OUT/holder_ready.txt" | head -1 | cut -d= -f2)
    on "$B" 30 "chmod 0640 $R/i/f && sync -f $R && sleep 2 && sync" > /dev/null || abort b-chmod "B could not chmod F"
    home=0
    for try in 1 2 3; do
        inject "$OUT/show_home.txt" "$N" show
        grep -aq 'before magic=4d4e mode=0100640 ' "$OUT/show_home.txt" && { home=1; break; }
        on "$B" 20 "sync; sleep 2" > /dev/null
    done
    [ "$home" = 1 ] || abort settle "B's chmod is not on the platter under N=$N: $(grep -a '^before' "$OUT/show_home.txt" | cut -c1-120)"
    gen_home=$(grep -a '^before' "$OUT/show_home.txt" | grep -ao 'gen=[0-9]*' | cut -d= -f2)
    GEN=$(( (RANDOM << 15 | RANDOM) & 0x7fffffff ))
    [ "$GEN" = "$gen_home" ] && GEN=$(( (GEN + 1) & 0x7fffffff ))
    measures="n=$N gen_in_core=${gen_a:-?} gen_home=${gen_home:-?} gen_planted=$GEN"
    ;;
peerfree)
    N=$(on "$A" 30 "mkdir $R/p && head -c 65536 /dev/urandom > $R/p/f && sync -f $R && stat -c %i $R/p/f")
    case "$N" in ''|*[!0-9]*) abort file "A could not create F (got '$N')" ;; esac
    X=$N
    on "$B" 20 "stat -c %i $R/p/f" > /dev/null || abort b-stat "B could not stat F"
    ka=$(on "$A" 20 "echo 0 > $P/inact_local_peerfreed; echo $LIVE_MS > $P/dbg_unlink_live_delay_ms; cat $P/dbg_unlink_live_delay_ms $P/inact_local_peerfreed $P/inact_local_epoch_guard | tr '\n' ' '")
    kb=$(on "$B" 20 "echo $TOUCH_MS > $P/dbg_setattr_time_delay_ms; cat $P/dbg_setattr_time_delay_ms $P/dbg_setattr_delay_any | tr '\n' ' '")
    [ "$ka" = "$LIVE_MS 0 1 " ] || abort knobs "A read back '$ka' for the live-unlink delay, its counter and the guard"
    [ "$kb" = "$TOUCH_MS 0 " ] || abort knobs "B read back '$kb' for the touch delay"
    on "$B" 20 "nohup sh -c 'touch -c $R/p/f; echo TOUCH_RC=\$? > /tmp/ssr$T.touch' > /dev/null 2>&1 < /dev/null & echo started" | grep -q started || abort b-touch "B could not start its touch"
    sleep 1
    on "$A" 20 "nohup sh -c 'rm $R/p/f; echo RM_RC=\$? END=\$(date +%s) > /tmp/ssr$T.rm' > /dev/null 2>&1 < /dev/null & echo started" | grep -q started || abort a-rm "A could not start its rm"
    touch_rc=""
    s=$SECONDS
    while [ $((SECONDS - s)) -lt $((TOUCH_MS / 1000 + 10)) ]; do
        touch_rc=$(on "$B" 20 "cat /tmp/ssr$T.touch 2>/dev/null" | grep -ao 'TOUCH_RC=[0-9]*' | cut -d= -f2)
        [ -n "$touch_rc" ] && break
        sleep 1
    done
    on "$B" 30 "sync -f $MNT; sleep 2; sync; echo 0 > $P/dbg_setattr_time_delay_ms" > /dev/null
    freed=0
    for try in 1 2 3 4; do
        inject "$OUT/show_freed.txt" "$N" show
        grep -aq 'before magic=4d4e mode=00 ' "$OUT/show_freed.txt" && { freed=1; break; }
        sleep 2
    done
    measures="n=$N touch_rc=${touch_rc:-none} platter_free_before_departure=$freed"
    ;;
esac

# 3. B leaves
on "$A" 20 "echo '$MARK-DEPART' > /dev/kmsg" > /dev/null
u=$(on "$B" 60 "timeout 50 umount $MNT; echo URC=\$?")
echo "$u" > "$OUT/umount_b.txt"
grep -q '^URC=0$' <<<"$u" || abort depart "B's umount: $(tr '\n' ' ' <<<"$u")"
if [ "$MODE" = incarn ]; then  # the other incarnation, planted once B's unmount has returned
    inject "$OUT/plant.txt" "$N" setlive "$GEN"
    grep -aq "after magic=4d4e mode=0100644 nlink=1 gen=$GEN crc=0x[0-9a-f]* crc_ok=1" "$OUT/plant.txt" || abort plant "the other incarnation under N=$N did not verify"
fi
ac=""
s=$SECONDS
while [ $((SECONDS - s)) -lt 30 ]; do
    ac=$(on "$A" 20 "dmesg | awk '/$MARK/{f=1} f && /MXFS-MEMBERSHIP/{m=\$0} END{print m}' | grep -oE 'active_count=[0-9]+' | cut -d= -f2")
    [ "$ac" = 1 ] && break
    sleep 1
done
[ "$ac" = 1 ] || abort alone "A's membership beacon after B's unmount reads active_count='${ac:-none}' after 30 s"
alone_s=$((SECONDS - s))
alone_epoch=$(on "$A" 20 "echo '$MARK-ALONE' > /dev/kmsg; date +%s")
case "$MODE" in
incarn)
    inject "$OUT/show_alone.txt" "$N" show
    holder=$(on "$A" 20 "grep -c '^DONE\|^TIMEOUT' /tmp/ssr$T.res")
    grep -aq "before magic=4d4e mode=0100644 nlink=1 gen=$GEN " "$OUT/show_alone.txt" && [ "$holder" = 0 ] && residue=1
    ;;
peerfree)
    rm_state=$(on "$A" 20 "[ -e /tmp/ssr$T.rm ] && echo done || echo asleep")
    [ "$freed" = 1 ] && [ "$rm_state" = asleep ] && residue=1
    measures="$measures rm_at_alone=$rm_state"
    ;;
esac
counters "$OUT/counters_before.txt"

# 4. A, alone, meets the residue
ops_errs=0
expected="$OUT/expected.txt"
: > "$expected"
case "$MODE" in
quar)
    on "$A" 90 "cd $R/q && bad=0; i=0; while [ \$i -lt $NQA ]; do echo q-h\$i > h\$i || bad=\$((bad + 1)); i=\$((i + 1)); done; sync -f . ; echo create_bad=\$bad; stat -c %i h* | sort -n | tr '\n' ' '; echo" > "$OUT/creates_alone.txt" 2>&1
    alone_bad=$(grep -ao 'create_bad=[0-9]*' "$OUT/creates_alone.txt" | cut -d= -f2)
    alone_gotx=$(grep -av 'create_bad' "$OUT/creates_alone.txt" | tr ' ' '\n' | grep -acx "$X")
    ops_errs=${alone_bad:-999}
    measures="$measures alone_create_bad=${alone_bad:-?} alone_got_x=${alone_gotx:-?}"
    echo "d ./q" >> "$expected"
    i=0; while [ "$i" -lt "$NQ" ]; do echo "f ./q/g$i $(md5of "q-g$i")" >> "$expected"; i=$((i + 1)); done
    i=0; while [ "$i" -lt "$NQA" ]; do echo "f ./q/h$i $(md5of "q-h$i")" >> "$expected"; i=$((i + 1)); done
    ;;
incarn)
    on "$A" 40 "touch /tmp/ssr$T.go; i=0; while [ \$i -lt 40 ] && ! grep -q '^DONE' /tmp/ssr$T.res; do sleep 0.5; i=\$((i + 1)); done; cat /tmp/ssr$T.res" > "$OUT/holder_write.txt"
    wr=$(grep -a '^WRITE ' "$OUT/holder_write.txt" | tail -1)
    grep -aq '^DONE' "$OUT/holder_write.txt" || wr="WRITE none (no DONE after 20 s)"
    name_md5=$(on "$A" 30 "md5sum < $R/i/f | cut -c1-32")
    [ "$name_md5" = "$(md5of incarn-original)" ] || ops_errs=$((ops_errs + 1))
    on "$A" 30 "sync -f $R; sleep 2; sync" > /dev/null
    inject "$OUT/show_after.txt" "$N" show
    gen_after=$(grep -a '^before' "$OUT/show_after.txt" | grep -ao 'gen=[0-9]*' | cut -d= -f2)
    measures="$measures write=[${wr#WRITE }] read_by_name_md5=${name_md5:-none} gen_after=${gen_after:-?}"
    echo "d ./i" >> "$expected"
    echo "f ./i/f $(md5of incarn-original)" >> "$expected"
    ;;
peerfree)
    rm_out=""
    s=$SECONDS
    while [ $((SECONDS - s)) -lt $((LIVE_MS / 1000 + 15)) ]; do
        rm_out=$(on "$A" 20 "cat /tmp/ssr$T.rm 2>/dev/null")
        [ -n "$rm_out" ] && break
        sleep 2
    done
    rm_rc=$(grep -ao 'RM_RC=[0-9]*' <<<"$rm_out" | cut -d= -f2)
    rm_end=$(grep -ao 'END=[0-9]*' <<<"$rm_out" | cut -d= -f2)
    [ "${rm_rc:-1}" = 0 ] || ops_errs=$((ops_errs + 1))
    # the rm must have woken after A was alone, or the inactivation ran while B was still a member
    if [ -z "$rm_end" ] || [ -z "$alone_epoch" ] || [ "$rm_end" -lt "$alone_epoch" ]; then residue=0; fi
    kerr=$(on "$A" 60 "echo 0 > $P/dbg_unlink_live_delay_ms; sync -f $MNT; df $MNT > /dev/null; sleep 3; sync; e=0; i=0; while [ \$i -lt $NK ]; do echo p-k\$i > $R/p/k\$i || e=\$((e + 1)); i=\$((i + 1)); done; sync -f $MNT || e=\$((e + 1)); echo K_ERRS=\$e")
    kerr=$(grep -ao 'K_ERRS=[0-9]*' <<<"$kerr" | cut -d= -f2)
    ops_errs=$((ops_errs + ${kerr:-99}))
    pf=$(on "$A" 20 "cat $P/inact_local_peerfreed")
    measures="$measures rm_rc=${rm_rc:-none} rm_end_after_alone_s=$(( ${rm_end:-0} - ${alone_epoch:-0} )) inact_local_peerfreed=${pf:-?} k_errs=${kerr:-?}"
    echo "d ./p" >> "$expected"
    i=0; while [ "$i" -lt "$NK" ]; do echo "f ./p/k$i $(md5of "p-k$i")" >> "$expected"; i=$((i + 1)); done
    ;;
esac
LC_ALL=C sort -o "$expected" "$expected"

# 5. A's view, the counters, then the platter's view (B mounts cold)
view "$A" "$OUT/view_a.txt"
counters "$OUT/counters_after.txt"
rb=FAIL
for i in 1 2 3 4 5 6; do
    MXFS_DEV=$dev MXFS_NODE_LIST="$A,$B" "$REPO/tests/remount_node.sh" "ssr$T" "$B" > "$OUT/remount_b_$i.txt" 2>&1
    grep -q '^RESULT: PASS' "$OUT/remount_b_$i.txt" && { rb="PASS(try $i)"; break; }
    sleep 5
done
[ "$rb" != FAIL ] && view "$B" "$OUT/view_b.txt"
x_restored=na
if [ "$MODE" = quar ]; then  # X back to free on the platter before the cold check, unless a file took it
    x_restored=0
    if [ "${alone_gotx:-1}" = 0 ] && [ "${multi_gotx:-1}" = 0 ]; then
        on "$A" 30 "sync; echo 2 > /proc/sys/vm/drop_caches; echo dropped" > /dev/null
        inject "$OUT/restore.txt" "$X" setfree
        grep -aq 'after magic=4d4e mode=00 ' "$OUT/restore.txt" && x_restored=1
    fi
fi
restore

diffs() {  # <view file> -> "missing=N extra=N" against the expected set
    [ -s "$1" ] || { echo "missing=? extra=?"; return; }
    LC_ALL=C sort "$1" > "$1.sorted"
    echo "missing=$(LC_ALL=C comm -23 "$expected" "$1.sorted" | tee "$1.missing" | wc -l) extra=$(LC_ALL=C comm -13 "$expected" "$1.sorted" | tee "$1.extra" | wc -l)"
}
pd=$(diffs "$OUT/view_b.txt")
ad=$(diffs "$OUT/view_a.txt")
case "$MODE" in quar) SITES="50 52" ;; incarn) SITES="4 40 41 42" ;; peerfree) SITES="41 42 54 57" ;; esac
cdelta=$(python3 - "$OUT/counters_before.txt" "$OUT/counters_after.txt" "$OUT/counters_delta.txt" $SITES <<'EOF'
import sys
def rd(p):
    try:
        l = [x.strip() for x in open(p) if x.strip()]
        return int(l[0]), [int(x) for x in l[1].split(",")], [int(x) for x in l[2].split(",")]
    except Exception:
        return None
b, a = rd(sys.argv[1]), rd(sys.argv[2])
want = [int(x) for x in sys.argv[4:]]
if not b or not a:
    print("multi_n=? ran=? skipped=?")
else:
    f = lambda x, y, only: ",".join(f"{i}:{q - p}" for i, (p, q) in enumerate(zip(x, y)) if q != p and (only is None or i in only)) or "none"
    with open(sys.argv[3], "w") as o:
        o.write(f"multi_n={a[0] - b[0]} ran={f(b[1], a[1], None)} skipped={f(b[2], a[2], None)}\n")
    print(f"multi_n={a[0] - b[0]} ran={f(b[1], a[1], want)} skipped={f(b[2], a[2], want)}")
EOF
)

# 6. the cold check
chk="not-run"
if [ "$rb" != FAIL ]; then
    "$REPO/tests/fleet_offline_chk.sh" "$A" "$B" "ssr$T" > "$OUT/offline_chk.txt" 2>&1
    chk=$(grep -a '^RESULT:' "$OUT/offline_chk.txt" | tail -1 | awk '{print $2}')
fi
x_final=na
if [ "$MODE" = quar ]; then
    inject "$OUT/show_final.txt" "$X" show
    x_final=$(grep -a '^before' "$OUT/show_final.txt" | grep -ao 'mode=[0-9]*' | cut -d= -f2)
fi

# 7. the kernel logs, the step's own lines after the departure, faults
for h in "$A" "$B"; do
    on "$h" 40 "dmesg | sed -n \"/$MARK/,\\\$p\"" > "$OUT/dmesg_$h.txt"
done
after() {  # <ERE>: lines of A's log after the ALONE mark that match it
    awk -v m="$MARK-ALONE" -v p="$1" 'index($0, m) {f = 1} f && $0 ~ p {n++} END {print n + 0}' "$OUT/dmesg_$A.txt"
}
python3 "$REPO/tests/sole_survivor_marker_count.py" "$OUT/dmesg_$A.txt" > "$OUT/markers_a.txt" 2>&1
faults=$(cat "$OUT/dmesg_$A.txt" "$OUT/dmesg_$B.txt" | grep -acE 'BUG:|Oops|hung_task|blocked for more than|Corruption of in-memory|stack guard page|xfs_do_force_shutdown|Shutting down filesystem')
sole_line=$(grep -ac 'P-SOLE-SURVIVOR' "$OUT/dmesg_$A.txt")
marks=$(grep -ac "$MARK" "$OUT/dmesg_$A.txt")
skipped_at() { grep -ao ' skipped=[^ ]*' <<<" $cdelta" | tr ',=' '\n\n' | grep -c "^$1:"; }
ran=0
skip=0
damage=""
case "$MODE" in
quar)
    st=$(after "P-DIALLOC-QUAR-STEP ino=$X ")
    re=$(after "P-DIALLOC-DISKLIVE ino=$X ")
    cr=$(after "P-CR62")
    p951=$(after "P951-VALIDATE-OFF-SOLE")
    [ "$st" -ge 1 ] && ran=1
    [ "$st" = 0 ] && [ "$(skipped_at 50)" -ge 1 ] && skip=1
    [ "${alone_gotx:-0}" != 0 ] && damage="$damage a-file-took-x"
    [ "$cr" != 0 ] && damage="$damage p-cr62"
    measures="$measures quar_step_after=$st disklive_again_after=$re p_cr62_after=$cr p951_after=$p951 x_restored=$x_restored x_final_mode=${x_final:-?}"
    ;;
incarn)
    st=$(after "(P977-RELOAD-EXPOSED-MISMATCH|P-RELOAD-XINCARN-POISON) ino=$N ")
    [ "$st" -ge 1 ] && ran=1
    [ "$st" = 0 ] && [ "$(skipped_at 40)" -ge 1 ] && skip=1
    case "$wr" in "WRITE rc=0"*) damage="$damage stale-write-landed" ;; esac
    [ "${gen_after:-}" = "$GEN" ] || damage="$damage planted-generation-gone"
    measures="$measures poison_after=$st"
    ;;
peerfree)
    ep=$(after "P-INACT-LOCAL-EPOCH ino=$N .*verdict=peer-freed")
    dbl=$(after "P-DIFREE-DBL ")
    rv=$(after "IFREE-REVALIDATE-SKIP ino=$N ")
    p3=$(after "P3-SKIP-DBLFREE")
    case ",$SITES_CLEAR," in
    *,41,*) [ "$dbl" -ge 1 ] && [ "$rv" -ge 1 ] && ran=1
            [ "$rv" = 0 ] && [ "$(skipped_at 54)" -ge 1 ] && skip=1 ;;
    *)      [ "$ep" -ge 1 ] && ran=1
            [ "$ep" = 0 ] && [ "$(skipped_at 41)" -ge 1 ] && skip=1 ;;
    esac
    measures="$measures inact_epoch_peerfreed_after=$ep difree_dbl_after=$dbl ifree_revalidate_skip_after=$rv p3_skip_dblfree_after=$p3"
    ;;
esac
[ "$faults" != 0 ] && damage="$damage fault-lines"
[ "${ops_errs:-1}" != 0 ] && damage="$damage ops-errs"
[ "$pd" != "missing=0 extra=0" ] && damage="$damage platter-view"
[ "$ad" != "missing=0 extra=0" ] && damage="$damage a-view"
[ "$chk" != CLEAN ] && damage="$damage chk"
damage=${damage# }

line="alone_after_s=$alone_s residue_present=$residue step_ran=$ran step_skipped=$skip $measures ops_errs=${ops_errs:-?} platter=[$pd] a_view=[$ad] $cdelta sole_survivor_lines=$sole_line kmsg_marks_a=$marks remount_b=$rb chk=${chk:-none} fault_lines=$faults damage=[${damage:-none}]"
echo "SSR_LAP mode=$MODE arm=$ARM role=$ROLE sites_clear=[$SITES_CLEAR] $line" | tee "$OUT/lap.txt"
if [ "$residue" != 1 ]; then
    verdict=VACUOUS; rc=3
elif [ "$ROLE" = fix ] && [ "$ran" != 1 ]; then
    verdict=VACUOUS; rc=3
elif [ "$ROLE" = control ] && [ "$skip" != 1 ]; then
    verdict=VACUOUS; rc=3
elif [ "$rb" = FAIL ] && [ "$ROLE" = fix ]; then
    verdict=OTHER; rc=3
elif [ "$ROLE" = fix ] && [ -z "$damage" ]; then
    verdict=CLEAN; rc=0
elif [ "$ROLE" = fix ]; then
    verdict=FAIL; rc=1
elif [ -n "$damage" ]; then
    verdict=CONTROL-EXPOSED; rc=0
else
    verdict=CONTROL-SKIPPED; rc=0
fi
echo "RESULT: $verdict label=$LABEL mode=$MODE arm=$ARM role=$ROLE sites_clear=[$SITES_CLEAR] srcversion=$VA $line evidence=$OUT"
exit "$rc"
