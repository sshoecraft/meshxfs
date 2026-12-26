#!/bin/bash
# tests/never_multi_join_churn_lap.sh <label> -- a peer's first join onto a mount that has never had a peer, while
# that mount has slow-path lock acquires and inode-cluster writes in flight outside the join's freeze.
# (D-SOLE-SURVIVOR-ALONE-SKIPS-WITH-REJOIN-OR-HANG-REACH-UNSETTLED, sites 2 and 3: never_multi_sites.)
#
# WHY.  A never-multi mount skipped two counts the multi-node path keeps (dlm/v5_mount.c mxfs_v5_dlm_alone_skips):
# i_dlm_acq_inflight with the ACQUIRING state for a slow-path acquire (mxfs_dlm_ilock_begin, site 60), and the
# inode-cluster write registry (mxfs_icwr_submit, site 61).  The join (xfs/xfs_mxfs_join.c) freezes transactions,
# writes and faults, not an EX acquire from xfs_release's eofblocks trim or an inode-buffer write already submitted;
# such work, uncounted, can span the moment the peer is admitted.  never_multi_sites (default: sites 60 and 61)
# counts it on every mount.  This lap drives exactly that work across the join and checks that nothing hangs,
# fails, or diverges, and that the counted path is the one that ran (never_multi_ran_n on A).
#
# SHAPE (A = the first pool node, B = the second; a normal prep first, both mounted):
#   A: sole_survivor_count=1 (the counts), never_multi_sites=SITES when given.  Then ROUNDS times:
#   1. B unmounts, A unmounts, A mounts ALONE (a fresh mount: never multi).  A's never_multi_ran_n is read.
#   2. On A, two loops until told to stop: E appends 256 KiB to one of CHURN_FILES files and closes it (each close
#      of an extended file trims its post-EOF preallocation under the EX lock: xfs_release -> xfs_free_eofblocks),
#      and I flips the mode of one of CHURN_FILES other files and every 50 flips runs sync -f (dirty inode cores,
#      written as inode-cluster buffers).  Each loop records its op count, errors and its slowest op.
#   3. 3 s in, B mounts: the first join.  A must see active_count=2 within 30 s.  The loops run 8 s more, then stop.
#   4. A syncs; B lists the round's files cold (count and total bytes) and must match A's own listing.
#   5. Both nodes' kernel logs since the round's mark: BUG/Oops/hung task/'Shutting down filesystem', and the
#      lock-accounting probes P-ACQ-CONCURRENT, P-REL-ABORT-UNDER-ACQ, P-ACQWIN-PARK (counted, read, not graded).
#   Then: A removes the files; both unmount; chk_mxfs -n on A (clean = rc 0); both mount again (the rig as found).
#
# RESULT: PASS|FAIL|INVALID label= sites= rounds= joins_ok= ran60= ran61= ops_e= ops_i= errs= max_op_ms=
#   mismatches= bad_kmsg= acq_probes= chk_rc= umount_max_ms= out=
#   FAIL: any BUG/Oops/hung/shutdown line, any op error, an op slower than 30 s (a file operation stalled past 30 s
#     is a stability defect, data/release_policy.json), a cold listing that differs, chk_mxfs not clean, or an
#     unmount past 30 s.
#   INVALID: a join or a solo mount failed, A never saw active_count=2, or a round's loops did no work.
#   PASS otherwise.  ran60/ran61 (the counted steps a never-multi A ran, summed over rounds) say which path ran: > 0
#   with sites 60 and 61 set, 0 with SITES=0 (the control).
#
# BOUNDS: per round two unmounts and two mounts ~5 s each, churn 3 s + the join ~10 s + 8 s, stop and listings
#   ~10 s: ~50 s; 3 rounds 150 s, then chk_mxfs ~20 s and the restore ~15 s: 190 s, bound 300 s.  Every remote step
#   has its own timeout.
#
# Env: SITES (never_multi_sites to set on A; unset = the module's default), ROUNDS (3), CHURN_FILES (100),
#      MXFS_NODE_LIST (from the lap queue's #@pool line).
set -u
LABEL=${1:?usage: never_multi_join_churn_lap.sh <label>}
cd "$(dirname "$0")/.." || exit 2
ROUNDS=${ROUNDS:-3}
CHURN_FILES=${CHURN_FILES:-100}
SITES=${SITES:-}
NODES_CSV=${MXFS_NODE_LIST:-}
[ -n "$NODES_CSV" ] || { echo "RESULT: INVALID label=$LABEL (no MXFS_NODE_LIST: run it from a lap queue with a '#@pool' line)"; exit 3; }
read -r A B rest <<< "${NODES_CSV//,/ }"
[ -n "${B:-}" ] || { echo "RESULT: INVALID label=$LABEL (two nodes needed, got [$NODES_CSV])"; exit 3; }
export MXFS_NODE_LIST="$A,$B"
. tests/lib/rig.sh
mxfs_dev_resolve "$A"; DEV=$MXFS_DEV_RESOLVED
MNT=/mnt/shared
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_nmjoin_$LABEL
mkdir -p "$OUT" || exit 2
say() { echo "$(date -u +%FT%T.%3NZ) $*" | tee -a "$OUT/log"; }
on() {  # <node> <timeout s> <command>
    timeout "$2" tools/mxfs_sshpass.sh "$1" "$3" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'
}
P=/sys/module/mxfs/parameters
say "START label=$LABEL A=$A B=$B dev=$DEV rounds=$ROUNDS churn_files=$CHURN_FILES sites=${SITES:-default}"

for n in $A $B; do
    st=$(on "$n" 20 "echo mnt=\$(grep -c ' $MNT mxfs ' /proc/mounts) sv=\$(cat /sys/module/mxfs/srcversion 2>/dev/null)")
    say "precondition $n: $st"
    case "$st" in *mnt=1*) ;; *) say "RESULT: INVALID label=$LABEL ($n is not mounted at $MNT: $st) out=$OUT"; exit 3 ;; esac
done
set_cmd="echo 1 > $P/sole_survivor_count"
[ -n "$SITES" ] && set_cmd="$set_cmd && echo $SITES > $P/never_multi_sites"
# the switch and the counts must exist: nmj1's laps ran on a module without them (its build line was refused) and
# the old check passed on an empty SITES_NOW
on "$A" 20 "$set_cmd && echo SITES_NOW=\$(cat $P/never_multi_sites) COUNT=\$(cat $P/sole_survivor_count) RAN_N=\$(cat $P/never_multi_ran_n | tr ',' '\n' | wc -l)" > "$OUT/switches.txt"
grep -qE '^SITES_NOW=[0-9]+ COUNT=1 RAN_N=64$' "$OUT/switches.txt" || { say "RESULT: INVALID label=$LABEL (could not set or read A's switches: $(tr '\n' ' ' < "$OUT/switches.txt" | cut -c1-200); a module without never_multi_sites?) out=$OUT"; exit 3; }
SITES_NOW=$(sed -n 's/^SITES_NOW=\([0-9]*\).*/\1/p' "$OUT/switches.txt")
ran_site() {  # <file holding never_multi_ran_n> <site>: that site's count
    local v
    v=$(tr ',' '\n' < "$1" | sed -n "$(( $2 + 1 ))p" | tr -dc '0-9')
    echo "${v:-0}"
}

JOINS_OK=0; RAN60=0; RAN61=0; OPS_E=0; OPS_I=0; ERRS=0; MAXMS=0; MISM=0; BADK=0; ACQP=0; UMAX=0; INVALID=""
for r in $(seq 1 "$ROUNDS"); do
    D=$MNT/nmj_${LABEL}_$r
    MARK="NMJ-MARK-$LABEL-$r-$(date +%s%N)"
    # 1. both leave in reverse join order; A comes back alone
    ub=$(on "$B" 70 "t0=\$(date +%s%N); timeout 60 umount $MNT; echo B_UMOUNT_RC=\$? ms=\$(( (\$(date +%s%N) - t0) / 1000000 ))")
    ua=$(on "$A" 70 "t0=\$(date +%s%N); timeout 60 umount $MNT; echo A_UMOUNT_RC=\$? ms=\$(( (\$(date +%s%N) - t0) / 1000000 )); echo $MARK > /dev/kmsg; timeout 60 mount -t mxfs $DEV $MNT; echo A_SOLO_RC=\$?; cat $P/never_multi_ran_n > /root/nmj_ran0.txt")
    on "$B" 10 "echo $MARK > /dev/kmsg" > /dev/null
    say "round $r leave+solo: $(echo "$ub" "$ua" | tr '\n' ' ')"
    for u in $(echo "$ub $ua" | grep -o 'ms=[0-9]*' | cut -d= -f2); do [ "$u" -gt "$UMAX" ] && UMAX=$u; done
    case "$ua" in *A_SOLO_RC=0*) ;; *) INVALID="$INVALID round$r:solo-mount"; break ;; esac
    # 2. the churn on A
    on "$A" 30 "mkdir -p $D/e $D/i && for k in \$(seq 1 $CHURN_FILES); do : > $D/i/f\$k; done && sync -f $MNT && rm -f /root/nmj_stop /root/nmj_e.txt /root/nmj_i.txt && echo PRE_OK" > "$OUT/pre_$r.txt"
    grep -q PRE_OK "$OUT/pre_$r.txt" || { INVALID="$INVALID round$r:pre"; break; }
    on "$A" 20 "nohup bash -c 'i=0; e=0; mx=0; end=\$((\$(date +%s) + 120)); while [ ! -e /root/nmj_stop ] && [ \$(date +%s) -lt \$end ]; do i=\$((i+1)); t0=\$(date +%s%N); dd if=/dev/zero bs=64k count=4 status=none >> $D/e/f\$((i % $CHURN_FILES)) || e=\$((e+1)); ms=\$(( (\$(date +%s%N) - t0) / 1000000 )); [ \$ms -gt \$mx ] && mx=\$ms; done; echo E ops=\$i errs=\$e max_ms=\$mx' > /root/nmj_e.txt 2>&1 &
nohup bash -c 'i=0; e=0; mx=0; end=\$((\$(date +%s) + 120)); while [ ! -e /root/nmj_stop ] && [ \$(date +%s) -lt \$end ]; do i=\$((i+1)); t0=\$(date +%s%N); if [ \$((i % 2)) = 0 ]; then chmod 600 $D/i/f\$((i % $CHURN_FILES + 1)) || e=\$((e+1)); else chmod 644 $D/i/f\$((i % $CHURN_FILES + 1)) || e=\$((e+1)); fi; [ \$((i % 50)) = 0 ] && { sync -f $MNT || e=\$((e+1)); }; ms=\$(( (\$(date +%s%N) - t0) / 1000000 )); [ \$ms -gt \$mx ] && mx=\$ms; done; echo I ops=\$i errs=\$e max_ms=\$mx' > /root/nmj_i.txt 2>&1 &
echo CHURN_STARTED" > "$OUT/churn_$r.txt"
    sleep 3
    # 3. the first join
    bj=$(on "$B" 90 "t0=\$(date +%s%N); timeout 80 mount -t mxfs $DEV $MNT; echo B_JOIN_RC=\$? ms=\$(( (\$(date +%s%N) - t0) / 1000000 ))")
    cv=$(on "$A" 40 "for i in \$(seq 1 30); do dmesg | awk -v m='$MARK' 'index(\$0, m) { f = 1 } f' | grep -a 'MXFS-MEMBERSHIP' | tail -1 | grep -q 'active_count=2' && { echo CONVERGED_S=\$i; break; }; sleep 1; done")
    say "round $r join: $(echo "$bj" "$cv" | tr '\n' ' ')"
    case "$bj" in *B_JOIN_RC=0*) ;; *) INVALID="$INVALID round$r:join" ;; esac
    case "$cv" in *CONVERGED_S=*) JOINS_OK=$((JOINS_OK + 1)) ;; *) INVALID="$INVALID round$r:converge" ;; esac
    sleep 8
    # stop the churn; its results; A's counts
    on "$A" 50 "touch /root/nmj_stop; for i in \$(seq 1 40); do grep -q ops= /root/nmj_e.txt 2>/dev/null && grep -q ops= /root/nmj_i.txt 2>/dev/null && break; sleep 1; done; cat /root/nmj_e.txt /root/nmj_i.txt; sync -f $MNT; echo SYNC_RC=\$?; cat $P/never_multi_ran_n > /root/nmj_ran1.txt; echo RAN0=\$(cat /root/nmj_ran0.txt); echo RAN1=\$(cat /root/nmj_ran1.txt); echo A_LIST \$(find $D -type f -printf '%s\n' | awk '{ n++; s += \$1 } END { print n + 0, s + 0 }')" > "$OUT/stop_$r.txt"
    sed -n 's/^RAN0=//p' "$OUT/stop_$r.txt" > "$OUT/ran0_$r.txt"; sed -n 's/^RAN1=//p' "$OUT/stop_$r.txt" > "$OUT/ran1_$r.txt"
    d60=$(( $(ran_site "$OUT/ran1_$r.txt" 60) - $(ran_site "$OUT/ran0_$r.txt" 60) ))
    d61=$(( $(ran_site "$OUT/ran1_$r.txt" 61) - $(ran_site "$OUT/ran0_$r.txt" 61) ))
    RAN60=$((RAN60 + d60)); RAN61=$((RAN61 + d61))
    for k in E I; do
        L=$(grep -a "^$k ops=" "$OUT/stop_$r.txt" | tail -1)
        o=$(sed -n 's/.* ops=\([0-9]*\).*/\1/p' <<< "$L"); e=$(sed -n 's/.* errs=\([0-9]*\).*/\1/p' <<< "$L"); m=$(sed -n 's/.* max_ms=\([0-9]*\).*/\1/p' <<< "$L")
        [ -n "$o" ] || { INVALID="$INVALID round$r:no-$k-result"; continue; }
        [ "$o" -gt 0 ] || INVALID="$INVALID round$r:no-$k-ops"
        [ "$k" = E ] && OPS_E=$((OPS_E + o)) || OPS_I=$((OPS_I + o))
        ERRS=$((ERRS + e)); [ "$m" -gt "$MAXMS" ] && MAXMS=$m
    done
    # 4. B's cold listing against A's
    AL=$(sed -n 's/^A_LIST //p' "$OUT/stop_$r.txt" | tail -1)
    BL=$(on "$B" 40 "echo 3 > /proc/sys/vm/drop_caches; find $D -type f -printf '%s\n' | awk '{ n++; s += \$1 } END { print n + 0, s + 0 }'" | tail -1)
    [ -n "$AL" ] && [ "$AL" = "$BL" ] || MISM=$((MISM + 1))
    # 5. both kernel logs since the mark
    for n in $A $B; do
        on "$n" 30 "dmesg | awk -v m='$MARK' 'index(\$0, m) { f = 1 } f' | grep -aE 'BUG:|Oops|blocked for more than|hutting down filesystem|P-ACQ-CONCURRENT|P-REL-ABORT-UNDER-ACQ|P-ACQWIN-PARK'" > "$OUT/kmsg_${r}_$n.txt"
        BADK=$((BADK + $(grep -acE 'BUG:|Oops|blocked for more than|hutting down filesystem' "$OUT/kmsg_${r}_$n.txt")))
        ACQP=$((ACQP + $(grep -acE 'P-ACQ-CONCURRENT|P-REL-ABORT-UNDER-ACQ|P-ACQWIN-PARK' "$OUT/kmsg_${r}_$n.txt")))
    done
    say "round $r: ran60=$d60 ran61=$d61 $(grep -a -E '^(E|I) ops=' "$OUT/stop_$r.txt" | tr '\n' ' ') A=[$AL] B=[$BL] bad_kmsg_total=$BADK acq_probes_total=$ACQP"
    on "$A" 60 "rm -rf $D; echo RM_RC=\$?" >> "$OUT/stop_$r.txt"
done

# the volume, offline: both unmount, chk_mxfs -n on A, both mount again
ub=$(on "$B" 70 "t0=\$(date +%s%N); timeout 60 umount $MNT; echo B_UMOUNT_RC=\$? ms=\$(( (\$(date +%s%N) - t0) / 1000000 ))")
ua=$(on "$A" 70 "t0=\$(date +%s%N); timeout 60 umount $MNT; echo A_UMOUNT_RC=\$? ms=\$(( (\$(date +%s%N) - t0) / 1000000 ))")
for u in $(echo "$ub $ua" | grep -o 'ms=[0-9]*' | cut -d= -f2); do [ "$u" -gt "$UMAX" ] && UMAX=$u; done
on "$A" 90 "timeout 80 /src/mxfs/tools/chk_mxfs -n $DEV > /root/nmj_chk.txt 2>&1; echo CHK_RC=\$?; tail -n 5 /root/nmj_chk.txt" > "$OUT/chk.txt"
CHK_RC=$(sed -n 's/^CHK_RC=//p' "$OUT/chk.txt" | tail -1)
rm_=$(on "$A" 70 "timeout 60 mount -t mxfs $DEV $MNT; echo A_MOUNT_RC=\$?"; on "$B" 90 "timeout 80 mount -t mxfs $DEV $MNT; echo B_MOUNT_RC=\$?")
on "$A" 10 "echo 0 > $P/sole_survivor_count" > /dev/null
say "end: $(echo "$ub" "$ua" | tr '\n' ' ') chk_rc=${CHK_RC:-none} restore: $(echo "$rm_" | tr '\n' ' ')"

if [ -n "$INVALID" ]; then
    V_=INVALID
elif [ "$BADK" -gt 0 ] || [ "$ERRS" -gt 0 ] || [ "$MAXMS" -gt 30000 ] || [ "$MISM" -gt 0 ] || [ "${CHK_RC:-1}" != 0 ] || [ "$UMAX" -gt 30000 ]; then
    V_=FAIL
else
    V_=PASS
fi
say "RESULT: $V_ label=$LABEL sites=$SITES_NOW rounds=$ROUNDS joins_ok=$JOINS_OK ran60=$RAN60 ran61=$RAN61 ops_e=$OPS_E ops_i=$OPS_I errs=$ERRS max_op_ms=$MAXMS mismatches=$MISM bad_kmsg=$BADK acq_probes=$ACQP chk_rc=${CHK_RC:-none} umount_max_ms=$UMAX invalid=[${INVALID# }] out=$OUT"
case "$V_" in PASS) exit 0 ;; FAIL) exit 1 ;; *) exit 3 ;; esac
