#!/bin/bash
# caw_grant_hard_untracked.sh — D-CAW-AMBIGUOUS-GRANT-CAS-LEAVES-AN-UNTRACKED-BIT-PAST-A-CLEAN-DEPARTURE
#
# A swap that grants this node an inode lock may land on the target and still
# end in a hard error (an I/O error on every retry, -ESHUTDOWN).  The acquire
# fails with nothing recording the bit: no held-list entry, no tenure, no owed
# entry.  release_all walks only the held list and the clean-departure census
# reads only the held list and the owed registry, so the node can depart
# "cleanly" with its holder bit on the platter, and a peer that later wants the
# inode waits on a bit nobody holds.  caw_grant_amb_resolve=1 hands such a bit
# to the give-up discharge (owed until proven clear; owed at the census makes
# the departure unclean).
#
# Choreography, on a 2-node CAW cluster, both mounted:
#   0. caw_grant_amb_resolve=$RESOLVE on both nodes (the arm; one build).
#   1. SITE=1 (claim of a slot that is not live): H creates G and unmounts and
#      mounts again (its release tombstones G's slot), then R arms
#      caw_inject_grant_hard_n=1 site 1 and reads G (a PR claim).
#      SITE=2 (add to a live slot): H creates G, drops its caches and reads G
#      back (H holds G's PR), then R arms site 2 and reads G (a PR add).
#      The first matching grant lands and then reports -EIO on every attempt.
#   2. R's kernel lines: the injection, the hard-exit line (the slot read back
#      at the exit), any P226 (a retry granted on the untracked bit), any
#      lock-error shutdown.
#   3. R unmounts.  The departure is clean when R's own log certifies it the way
#      the CAW transport does ('dlm_caw: node N departed clean' and
#      'P278-LATE-RELEASE unmount_clean=1') and carries no P-DEPART-UNCLEAN.
#   4. The hit inode's slot is read from the platter (tools/caw_slotdump on H).
#   5. H takes the hit inode's EX (an append to the file, or a create inside a
#      directory) under the stall bar (data/release_policy.json stall_limit_s),
#      and the slot is read again.
#   6. RESOLVE=1 only: H unmounts and tools/chk_mxfs checks the volume.
# Verdict lines:
#   EXPOSED  the injection fired at the asked site, R was not shut down, R's
#            unmount returned 0 and its departure was certified clean.  Not
#            exposed = VACUOUS (exit 2): nothing about the defect was measured.
#   RESOLVE=0 (control) DEMONSTRATED: exposed, R's holder bit on the platter
#            after the clean departure, and H's acquire not granted within the
#            stall bar.  Exit 0 if demonstrated, 1 if exposed and not.
#   RESOLVE=1 (fix) PASS: exposed, no bit of R's on the platter after the
#            departure, H's acquire granted within the stall bar, chk_mxfs
#            clean, no kernel fault.  Exit 0 on PASS, 1 on FAIL.
# R is left unmounted, and in the control H may be left with a stuck acquire;
# the caller re-preps the pair before the next lap.
#
# Usage: RESOLVE=0|1|default SITE=1|2 tests/caw_grant_hard_untracked.sh [H] [R]
#   (default: the switch as the module loaded it, graded by the value read)
# Budget: setup ~10 s, the failed grant ~2 s (5 retries, 10-160 ms backoff),
# R's unmount (stall bar), the slot reads ~5 s each, H's acquire (stall bar +
# 5 s), H's unmount and chk ~20 s: about 2 x 30 + 45 = ~105 s; the caller
# bounds the lap from that.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSH="$REPO/tools/mxfs_sshpass.sh"
H="${1:-test1}"
R="${2:-test2}"
RESOLVE="${RESOLVE:-}"
SITE="${SITE:-1}"
. "$(dirname "$0")/lib/rig.sh"
if [ -n "${MXFS_DEV:-}" ]; then DEV=$MXFS_DEV; else mxfs_dev_resolve "$H"; DEV=$MXFS_DEV_RESOLVED; fi
MNT=/mnt/shared
DUMP=/src/mxfs/tools/caw_slotdump
CHK=/src/mxfs/tools/chk_mxfs
P=/sys/module/mxfs/parameters
STALL=$(python3 -c "import json;print(json.load(open('$REPO/data/release_policy.json'))['stall_limit_s'])")
TAG=cgh_$$
fail=0
on() { timeout "${3:-30}" "$SSH" "$1" "$2" </dev/null 2>/dev/null; }
ck() { if [ "$2" = 1 ]; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }

case "$RESOLVE" in 0|1|default) ;; *) echo "ABORT: RESOLVE must be 0, 1 or default"; exit 2 ;; esac
case "$SITE" in 1|2|3|4) ;; *) echo "ABORT: SITE must be 1, 2, 3 or 4"; exit 2 ;; esac
echo "=== caw_grant_hard_untracked: H=$H R=$R dev=$DEV RESOLVE=$RESOLVE SITE=$SITE stall=${STALL}s ==="
for h in "$H" "$R"; do
    [ "$(on "$h" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \"Y\"}' /proc/mounts")" = Y ] \
        || { echo "ABORT: $h has no mxfs mount at $MNT"; exit 2; }
    for k in caw_inject_grant_hard_n caw_inject_grant_hard_site caw_grant_amb_resolve; do
        [ "$(on "$h" "[ -w $P/$k ] && echo Y")" = Y ] || { echo "ABORT: $h's module has no $P/$k"; exit 2; }
    done
    # RESOLVE=default: the switch as the module loaded it, untouched
    [ "$RESOLVE" = default ] || on "$h" "echo $RESOLVE > $P/caw_grant_amb_resolve" > /dev/null
    on "$h" "echo 0 > $P/caw_inject_grant_hard_n" > /dev/null
    echo "--- $h: caw_grant_amb_resolve=$(on "$h" "cat $P/caw_grant_amb_resolve") srcversion=$(on "$h" "cat /sys/module/mxfs/srcversion")"
done
if [ "$RESOLVE" = default ]; then
    RESOLVE=$(on "$R" "cat $P/caw_grant_amb_resolve")
    case "$RESOLVE" in 0|1) echo "--- default: the loaded switch is $RESOLVE" ;; *) echo "ABORT: cannot read R's loaded switch"; exit 2 ;; esac
fi
T0H=$(on "$H" "date +%s")
T0R=$(on "$R" "date +%s")
G=$MNT/.$TAG

# 1. the injected grant
if [ "$SITE" = 4 ]; then
    # MID-RUN arm: an upgrade's hard exit on a slot R already holds (tracked,
    # tenured), so the fix drops only the waiter bits and leaves the holder
    # bit; then a peer's incompatible acquire while R stays mounted
    on "$H" "dd if=/dev/urandom of=$G bs=64k count=4 conv=fsync 2>/dev/null; sync" > /dev/null
    [ -n "$(on "$H" "stat -c %i $G")" ] || { echo "ABORT: could not create $G on $H"; exit 2; }
    hr=$(on "$H" "timeout $STALL umount $MNT; u=\$?; timeout 60 mount -t mxfs $DEV $MNT; echo \$u \$?" $((STALL + 70)))
    echo "--- H remount (unmount rc, mount rc): ${hr:-<no answer>}"
    [ "$hr" = "0 0" ] || { echo "ABORT: H's remount failed ($hr)"; exit 2; }
    on "$R" "timeout 20 cat $G > /dev/null" 25 > /dev/null
    on "$R" "echo 4 > $P/caw_inject_grant_hard_site; echo 1 > $P/caw_inject_grant_hard_n" > /dev/null
    op=$(on "$R" "timeout 20 sh -c 'echo $TAG >> $G && sync'; echo \$?" 25)
elif [ "$SITE" = 3 ]; then
    # the claim the inode allocator makes on a candidate inode (try-reserve):
    # R creates G; the claim lands on a candidate no XFS state holds
    on "$R" "echo 1 > $P/caw_inject_grant_hard_site; echo 1 > $P/caw_inject_grant_hard_n" > /dev/null
    op=$(on "$R" "timeout 20 sh -c 'echo $TAG > $G && sync'; echo \$?" 25)
elif [ "$SITE" = 2 ]; then
    on "$H" "dd if=/dev/urandom of=$G bs=64k count=4 conv=fsync 2>/dev/null; sync; echo 3 > /proc/sys/vm/drop_caches; cat $G > /dev/null; stat -c %i $G" > /dev/null
    [ -n "$(on "$H" "stat -c %i $G")" ] || { echo "ABORT: could not create $G on $H"; exit 2; }
    on "$R" "echo 2 > $P/caw_inject_grant_hard_site; echo 1 > $P/caw_inject_grant_hard_n" > /dev/null
    op=$(on "$R" "timeout 20 cat $G > /dev/null 2>&1; echo \$?" 25)
else
    # H creates G, then unmounts and mounts again: its departure's release
    # clears G's slot and, nobody else holding it, tombstones it, so R's read
    # of G is a claim of a slot that is not live.  (A cache drop leaves the
    # slot live, so the read was an add: lapq_cgh3 s1 laps, no claim.)
    on "$H" "dd if=/dev/urandom of=$G bs=64k count=4 conv=fsync 2>/dev/null; sync" > /dev/null
    [ -n "$(on "$H" "stat -c %i $G")" ] || { echo "ABORT: could not create $G on $H"; exit 2; }
    hr=$(on "$H" "timeout $STALL umount $MNT; u=\$?; timeout 60 mount -t mxfs $DEV $MNT; echo \$u \$?" $((STALL + 70)))
    echo "--- H remount (unmount rc, mount rc): ${hr:-<no answer>}"
    [ "$hr" = "0 0" ] || { echo "ABORT: H's remount failed ($hr)"; exit 2; }
    on "$R" "echo 1 > $P/caw_inject_grant_hard_site; echo 1 > $P/caw_inject_grant_hard_n" > /dev/null
    op=$(on "$R" "timeout 20 cat $G > /dev/null 2>&1; echo \$?" 25)
fi
left=$(on "$R" "cat $P/caw_inject_grant_hard_n")
on "$R" "echo 0 > $P/caw_inject_grant_hard_n; echo 0 > $P/caw_inject_grant_hard_site" > /dev/null
echo "--- R's operation rc=${op:-?} (injections left=$left)"

# 2. R's kernel lines
on "$R" "journalctl -k --since @$T0R --no-pager -o cat" 30 > "/tmp/cgh.$TAG.$R.a.log"
grep -oE 'P-CAW-GRANT-HARD-(INJECT|EXIT) .*|P226-UNTRACKED-HOLD-TAKEN .*' "/tmp/cgh.$TAG.$R.a.log" | sed 's/ -- .*//' | sed "s/^/  $R: /"
inj=$(grep -c 'P-CAW-GRANT-HARD-INJECT' "/tmp/cgh.$TAG.$R.a.log")
case "$SITE" in 2) want=add ;; 4) want=upgrade ;; *) want=claim ;; esac
inj_site=$(grep -m1 -o 'P-CAW-GRANT-HARD-INJECT .* site=[a-z]*' "/tmp/cgh.$TAG.$R.a.log" | sed 's/.*site=//')
INO=$(grep -m1 -o 'P-CAW-GRANT-HARD-INJECT .* ino=[0-9]*' "/tmp/cgh.$TAG.$R.a.log" | sed 's/.*ino=//')
self=$(grep -m1 -o 'P-CAW-GRANT-HARD-INJECT .*self=0x[0-9a-f]*' "/tmp/cgh.$TAG.$R.a.log" | sed 's/.*self=//')
exit_line=$(grep -m1 -o 'P-CAW-GRANT-HARD-EXIT .*' "/tmp/cgh.$TAG.$R.a.log" | sed 's/ -- .*//')
p226=$(grep -c 'P226-UNTRACKED-HOLD-TAKEN' "/tmp/cgh.$TAG.$R.a.log")
rdown=$(grep -cE 'DLM inode lock unrecoverable|Filesystem has been shut down|shutting down filesystem' "/tmp/cgh.$TAG.$R.a.log")
echo "--- R: injections=$inj site=${inj_site:-none} ino=${INO:-?} self=${self:-?} p226=$p226 shutdown_lines=$rdown"
echo "--- R: exit: ${exit_line:-<no hard-exit line>}"

# 2b. SITE=4 only: the peer's incompatible acquire while R stays mounted
mid_rc="-"; mid_ms="-"; mid_granted="-"
if [ "$SITE" = 4 ]; then
    m=$(on "$H" "s=\$(date +%s%N); timeout -k 2 $STALL sh -c 'echo ${TAG}m >> $G && sync'; rc=\$?; echo \$rc \$(( (\$(date +%s%N) - s) / 1000000 ))" $((STALL + 10)))
    mid_rc=${m%% *}; mid_ms=${m##* }
    mid_granted=0
    [ "$mid_rc" = 0 ] && [ -n "$mid_ms" ] && [ "$mid_ms" -lt $((STALL * 1000)) ] && mid_granted=1
    echo "--- MID-RUN: H's append to G while R stays mounted: rc=${mid_rc:-?} ms=${mid_ms:-?} (stall bar ${STALL}s)"
    [ -n "$INO" ] && echo "--- slot mid-run: $(on "$H" "$DUMP $DEV --type inode --max 200000 | grep -E ' ino=$INO '" 60)"
fi

# 3. R departs
um=$(on "$R" "s=\$(date +%s%N); timeout $STALL umount $MNT; rc=\$?; echo \$rc \$(( (\$(date +%s%N) - s) / 1000000 ))" $((STALL + 10)))
echo "--- R unmount: rc and ms = ${um:-<no answer>}"
sleep 2
on "$R" "journalctl -k --since @$T0R --no-pager -o cat" 30 > "/tmp/cgh.$TAG.$R.log"
on "$H" "journalctl -k --since @$T0H --no-pager -o cat" 30 > "/tmp/cgh.$TAG.$H.a.log"
unclean=$(grep -c 'P-DEPART-UNCLEAN' "/tmp/cgh.$TAG.$R.log")
grep -oE 'P-DEPART-UNCLEAN[A-Z-]* .*' "/tmp/cgh.$TAG.$R.log" | sed 's/ -- .*//' | sed "s/^/  $R: /"
# the CAW clean departure as R's own log certifies it: the DLM's verdict and
# the heartbeat slot's clean release (P-GOODBYE-RX is the TCP transport's)
cawclean=$(grep -cE 'dlm_caw: node [0-9]+ departed clean' "/tmp/cgh.$TAG.$R.log")
latecln=$(grep -c 'P278-LATE-RELEASE unmount_clean=1' "/tmp/cgh.$TAG.$R.log")
grep -oE 'dlm_caw: node [0-9]+ departed clean.*|P-CAW-RELALL-WALL node=[0-9]+ slots=[0-9]+|P278-LATE-RELEASE .*|P-DEPART-AMB-SWEEP .*' "/tmp/cgh.$TAG.$R.log" | sed 's/ -- .*//' | sed "s/^/  $R: /"
rdown=$(grep -cE 'DLM inode lock unrecoverable|Filesystem has been shut down|shutting down filesystem' "/tmp/cgh.$TAG.$R.log")
depart_clean=$([ "$cawclean" -ge 1 ] && [ "$latecln" -ge 1 ] && [ "$unclean" = 0 ] && echo 1 || echo 0)
echo "--- departure: caw_departed_clean=$cawclean late_release_clean=$latecln unclean_lines=$unclean clean=$depart_clean R_shutdown_lines=$rdown"

exposed=0
[ "$inj" -ge 1 ] && [ "$inj_site" = "$want" ] && [ -n "$INO" ] && [ -n "$self" ] && [ "$rdown" = 0 ] && \
    [ "${um%% *}" = 0 ] && [ "$depart_clean" = 1 ] && exposed=1
echo "EXPOSED=$exposed (injection at $want: ${inj_site:-none}; R not shut down: $rdown lines; R unmount rc ${um%% *}; clean departure $depart_clean)"

# 4./5. the slot from the platter, then H's acquire
r_bits() {   # $1 = slotdump row; prints the fields that carry R's bit
    local f v out=""
    for f in $(grep -oE '\b(ex|pw|pr|cw|cr|wait|wait_ex)=0x[0-9a-f]+' <<<"$1"); do
        v=${f#*=}
        [ $(( v & self )) -ne 0 ] && out="$out ${f%%=*}"
    done
    echo "${out# }"
}
slot_row() { on "$H" "$DUMP $DEV --type inode --max 200000 | grep -E ' ino=$INO '" 60; }
row1=""; bits1="?"
if [ -n "$INO" ] && [ -n "$self" ]; then
    row1=$(slot_row)
    bits1=$(r_bits "$row1")
    echo "--- slot after R's departure: ${row1:-<none: ino $INO has no live slot>}"
fi
echo "--- R's bits on the platter after its departure: ${bits1:-none}"
holder_left=0
grep -qE '\b(ex|pw|pr|cw|cr)\b' <<<" $bits1 " && holder_left=1
any_left=0
[ -n "$bits1" ] && [ "$bits1" != "?" ] && any_left=1

acq_rc=""; acq_ms=""; orphan_alloc="-"
if [ "$SITE" = 3 ] && [ -n "$INO" ]; then
    # the hit inode is a free candidate with no path; a peer reaches it only by
    # allocating: H creates 32 files beside G, timed, and says whether any of
    # them got the hit inode
    a=$(on "$H" "s=\$(date +%s%N); timeout -k 2 $STALL sh -c 'for i in \$(seq 1 32); do echo x > $MNT/.${TAG}_h\$i || exit 1; done; sync'; rc=\$?; echo \$rc \$(( (\$(date +%s%N) - s) / 1000000 ))" $((STALL + 10)))
    acq_rc=${a%% *}; acq_ms=${a##* }
    orphan_alloc=$(on "$H" "stat -c %i $MNT/.${TAG}_h* 2>/dev/null | grep -cx '$INO'")
    echo "--- H's 32 creates beside G: rc=${acq_rc:-?} ms=${acq_ms:-?}; the hit inode $INO allocated by them: ${orphan_alloc:-?}"
    path=$MNT
elif [ -n "$INO" ]; then
    path=$(on "$H" "timeout 20 find $MNT -xdev -inum $INO -print -quit 2>/dev/null" 25)
    [ -z "$path" ] && [ "$(on "$H" "stat -c %i $MNT")" = "$INO" ] && path=$MNT
    if [ -n "$path" ] && [ "$(on "$H" "[ -d '$path' ] && echo D")" = D ]; then
        cmd="echo $TAG > '$path/.${TAG}_h' && sync"
    else
        cmd="echo $TAG >> '$path' && sync"
    fi
    echo "--- H's acquire of ino $INO: ${path:-<path not found>}"
    if [ -n "$path" ]; then
        a=$(on "$H" "s=\$(date +%s%N); timeout -k 2 $STALL sh -c \"$cmd\"; rc=\$?; echo \$rc \$(( (\$(date +%s%N) - s) / 1000000 ))" $((STALL + 10)))
        acq_rc=${a%% *}; acq_ms=${a##* }
    fi
fi
echo "--- H's acquire: rc=${acq_rc:-?} ms=${acq_ms:-?} (stall bar ${STALL}s)"
granted=0
[ "$acq_rc" = 0 ] && [ -n "$acq_ms" ] && [ "$acq_ms" -lt $((STALL * 1000)) ] && granted=1
if [ -n "$INO" ] && [ -n "$self" ]; then
    row2=$(slot_row)
    echo "--- slot after H's acquire: ${row2:-<none>} (R's bits: $(r_bits "$row2"))"
fi

# 6. health, and in the fix arm the volume check
on "$H" "journalctl -k --since @$T0H --no-pager -o cat" 30 > "/tmp/cgh.$TAG.$H.log"
bad=$(cat "/tmp/cgh.$TAG.$H.log" "/tmp/cgh.$TAG.$R.log" | grep -cE 'BUG:|WARNING:|Oops|general protection|Kernel panic')
hung=$(cat "/tmp/cgh.$TAG.$H.log" "/tmp/cgh.$TAG.$R.log" | grep -c 'blocked for more than')
hsd=$(grep -cE 'Filesystem has been shut down|shutting down filesystem' "/tmp/cgh.$TAG.$H.log")
echo "--- kernel: faults=$bad hung_task=$hung H_shutdown_lines=$hsd"
[ "$bad" = 0 ] || cat "/tmp/cgh.$TAG.$H.log" "/tmp/cgh.$TAG.$R.log" | grep -E 'BUG:|WARNING:|Oops' | head -5
chk="not run"
if [ "$RESOLVE" = 1 ]; then
    on "$H" "rm -f '$G' '${path:-/nonexistent}/.${TAG}_h' $MNT/.${TAG}_h[0-9]* 2>/dev/null; sync" > /dev/null
    hu=$(on "$H" "timeout $STALL umount $MNT; echo \$?" $((STALL + 10)))
    if [ "$hu" = 0 ]; then
        chk_out=$(on "$H" "timeout 120 $CHK $DEV 2>&1; echo CHK_RC=\$?" 130)
        chk=$(grep -o 'CHK_RC=[0-9]*' <<<"$chk_out")
        tail -3 <<<"$chk_out" | sed "s/^/  chk: /"
    else
        chk="H unmount rc=${hu:-?}"
    fi
fi
echo "--- chk: $chk"

echo "RESULT arm=$([ "$RESOLVE" = 1 ] && echo fix || echo control) site=$want$([ "$SITE" = 3 ] && echo -alloc) exposed=$exposed op_rc=${op:-?} p226=$p226 depart_clean=$depart_clean r_bits_after_depart=${bits1:-none} holder_left=$holder_left h_acquire_rc=${acq_rc:-?} h_acquire_ms=${acq_ms:-?} granted_within_stall=$granted orphan_ino_allocated=$orphan_alloc mid_rc=$mid_rc mid_ms=$mid_ms mid_granted=$mid_granted faults=$bad hung=$hung chk=$chk exit='${exit_line:-none}'"
if [ "$exposed" != 1 ]; then
    echo "=== caw_grant_hard_untracked VACUOUS: the clean departure over an injected grant was not reached ==="
    exit 2
fi
if [ "$RESOLVE" = 0 ]; then
    # SITE=3: the hit inode is a free allocator candidate with no path, and the
    # allocator only trylocks candidates (it skips a held one), so no peer
    # acquire can wait on it: the control demonstrates the bit's survival past
    # the clean departure, and H's creates are reported beside it
    # SITE=4 is a measurement of the mid-run strand in both arms: graded on the
    # peer's mid-run grant, which the control must also show for the strand to
    # be pre-existing-free
    if [ "$SITE" = 4 ]; then
        echo "=== caw_grant_hard_untracked control MEASURED (mid-run upgrade): H's append while R stayed mounted rc=$mid_rc in $mid_ms ms (granted within ${STALL}s: $mid_granted) ==="
        [ "$mid_granted" = 1 ] && exit 0
        exit 1
    fi
    if [ "$SITE" = 3 ] && [ "$holder_left" = 1 ]; then
        echo "=== caw_grant_hard_untracked control DEMONSTRATED (alloc site): R's holder bit on a free candidate inode outlived its clean departure; H's 32 creates rc=${acq_rc:-?} in ${acq_ms:-?} ms, the inode allocated by them: $orphan_alloc ==="
        exit 0
    fi
    if [ "$holder_left" = 1 ] && [ "$granted" = 0 ]; then
        echo "=== caw_grant_hard_untracked control DEMONSTRATED: R's holder bit outlived its clean departure and H waited past the stall bar ==="
        exit 0
    fi
    echo "=== caw_grant_hard_untracked control NOT DEMONSTRATED (holder_left=$holder_left granted=$granted) ==="
    exit 1
fi
ck "F1 no bit of R's on the platter after its clean departure (${bits1:-none})" "$([ "$any_left" = 0 ] && echo 1)"
ck "F2 H's acquire granted within ${STALL}s (rc=${acq_rc:-?} ms=${acq_ms:-?})" "$granted"
[ "$SITE" = 4 ] && ck "F2m H's MID-RUN acquire while R stayed mounted granted within ${STALL}s (rc=$mid_rc ms=$mid_ms)" "$mid_granted"
ck "F3 chk_mxfs clean ($chk)" "$([ "$chk" = CHK_RC=0 ] && echo 1)"
ck "F4 no kernel fault or hung task ($bad, $hung), H not shut down ($hsd)" "$([ "$bad" = 0 ] && [ "$hung" = 0 ] && [ "$hsd" = 0 ] && echo 1)"
[ "$fail" = 0 ] && { echo "=== caw_grant_hard_untracked fix PASS ==="; exit 0; }
echo "=== caw_grant_hard_untracked fix FAIL ==="; exit 1
