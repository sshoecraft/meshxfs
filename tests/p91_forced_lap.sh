#!/bin/bash
# tests/p91_forced_lap.sh <label> -- force a regular file's in-core image to be built from a P91-CLUSTER-PROTECT kept
# cluster buffer after a peer rewrote that file, and read it (D-32CAWMPATH-DIR-REUSE-ROUND7 CLASS1-P91-FORCED).
#
# WHY.  CLASS1-VERDICT (lapq_r7ci1/r7ci2) measured the P91 keep site NOT ENTERED on four natural rows (r7_cinst_p91_n 0):
# xfs_iget_cache_miss keeps a cached cluster buffer when it carries this node's uncheckpointed change to a co-resident
# inode (mxfs_buf_has_uncheckpointed_mods: pinned, items attached, or a buf log item), and builds the inode from it with
# no platter read.  This lap holds such a buffer on the reader R with the existing TEST ONLY switch dbg_ail_reg_hold_ms
# (xfs/xfs_trans_ail.c xfsaild_dbg_reg_hold: xfsaild's push waits before issuing its queued writes when one carries a
# regular file's inode it copied in; the buffer is unlocked on the delwri list with the inode item attached for the
# whole wait), while the writer W rewrites a co-resident file with a new size and content.
#
# SEQUENCE (the cluster prepped and mounted on both nodes by the queue line before this one; A = R, B = W):
#   both: r7_census=1, the r7_* counters read (before)
#   W: 16 files p91/f0..f15 of 4096 bytes ('V1 f<i>' repeated), fsync, sync: consecutive inodes of one cluster
#   R: stat and read every file (the cluster buffer cached on R)
#   R: dbg_ail_reg_hold_ms=HOLD_MS; chmod f2 (R's own logged change to a co-resident inode); a background sync pushes
#      it: xfsaild copies f2 into the cluster buffer and holds the write HOLD_MS (ail_reg_hold_n counts it)
#   R: drop_caches 2 (f1's in-core inode evicted; f2 is dirty and stays), then 8 s: drop_caches leaves an evicted
#      inode a reclaimable shell in the radix tree until the background reclaim worker (every ~5 s) frees it, and a
#      lookup of a shell recycles it (xfs_iget_recycle) instead of the cache miss this lap needs
#   W: rewrite f1 with 8192 bytes 'V2 f1', fsync, sync
#   R: read f1 -> a cache miss whose cluster buffer is the held one (P91 keep) when HOLD_MS > 0; bytes compared with
#      W's V2; counters read (after); R's kernel lines from the lap's mark: P91-CLUSTER-PROTECT, P-R7-CINST-DIFF,
#      P-R7-CINST-BEHIND
#   R: dbg_ail_reg_hold_ms=0 and the background sync awaited
# HOLD_MS (required): 0 = the control (the ordinary platter read; r7_cinst_p91_n must not move), e.g. 20000 = forced.
# RESULT: one line with the counter deltas, ail_reg_hold_n, bytes_match, the probe line counts; PASS (forced arm:
#   p91 entered and bytes match V2 with no differing install mapped without a reload; control: p91 0 and bytes match),
#   FAIL (bytes not V2, or a differing install mapped without a reload), VACUOUS (forced arm: p91 not entered, or the
#   install did not differ), ABORT (an instrument failed).
# BOUND: W's 16 small creates and syncs (~5 s), R's reads (~2 s), the hold HOLD_MS, W's rewrite (~2 s), R's read
#   (blocked at most by the hold: HOLD_MS), counters and kmsg (~10 s): HOLD_MS/1000 x 2 + 60 s.
set -u
LABEL=${1:?label}
cd "$(dirname "$0")/.." || exit 2
. tests/lib/rig.sh
HOLD_MS=${HOLD_MS:?HOLD_MS (0 = control)}
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
IFS=, read -r -a ALL <<<"$MXFS_NODE_LIST"
[ "${#ALL[@]}" -ge 2 ] || { echo "RESULT: ABORT label=$LABEL stage=nodes"; exit 2; }
R=${ALL[0]}; W=${ALL[1]}
MNT=/mnt/shared; D=$MNT/p91_$LABEL; P=/sys/module/mxfs/parameters
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_p91forced_$LABEL
mkdir -p "$OUT"
MARK="P91LAP-$LABEL-$$"
echo "=== p91_forced_lap label=$LABEL R=$R W=$W hold_ms=$HOLD_MS out=$OUT $(date -u +%FT%TZ) ==="
r7() { rs 20 "$1" "cd $P && for f in r7_* census_r3_* ail_reg_hold_n; do printf '%s=%s ' \$f \$(cat \$f 2>/dev/null); done; echo" | tr -d '\r'; }
RECLAIM_WAIT_S=${RECLAIM_WAIT_S:-8}
# xfsaild's kernel stack (MXFS names it mxfsaild/<dev>), from /proc by comm and stack only
AILSTK="for p in /proc/[0-9]*; do c=\$(cat \$p/comm 2>/dev/null); case \"\$c\" in *xfsaild*) echo \"== \$c pid=\${p#/proc/}\"; head -8 \$p/stack 2>/dev/null;; esac; done"
for n in "$R" "$W"; do
    rs 15 "$n" "grep -q ' $MNT mxfs ' /proc/mounts && echo 1 > $P/r7_census && echo '$MARK' > /dev/kmsg && echo OK" | grep -q OK ||
        { echo "RESULT: ABORT label=$LABEL stage=setup $n (no mount, or r7_census not settable)"; exit 2; }
done
r7 "$R" > "$OUT/r_before.txt"
rs 60 "$W" "mkdir -p $D && for i in \$(seq 0 15); do yes \"V1 f\$i\" | head -c 4096 > $D/f\$i; done && sync -f $D && stat -c '%n %i %s' $D/f1 $D/f2 && echo W_OK" > "$OUT/w_create.txt" 2>&1
grep -q W_OK "$OUT/w_create.txt" || { echo "RESULT: ABORT label=$LABEL stage=create $(tail -2 "$OUT/w_create.txt" | tr '\n' ' ')"; exit 2; }
i1=$(awk '$1 ~ /f1$/ {print $2}' "$OUT/w_create.txt"); i2=$(awk '$1 ~ /f2$/ {print $2}' "$OUT/w_create.txt")
echo "STAGE files: f1 ino=$i1 f2 ino=$i2 (cluster of 16 512-byte inodes: $(( ${i1:-0} / 16 )) / $(( ${i2:-0} / 16 )))"
rs 30 "$R" "cat $D/f* > /dev/null && stat -c '%n %i %s' $D/f1 $D/f2 && echo R_OK" > "$OUT/r_warm.txt" 2>&1
grep -q R_OK "$OUT/r_warm.txt" || { echo "RESULT: ABORT label=$LABEL stage=warm $(tail -2 "$OUT/r_warm.txt" | tr '\n' ' ')"; exit 2; }
h0=$(rs 10 "$R" "cat $P/ail_reg_hold_n" | tr -dc '0-9')
rs 30 "$R" "echo $HOLD_MS > $P/dbg_ail_reg_hold_ms && chmod 600 $D/f2 && (timeout $(( HOLD_MS / 1000 + 60 )) sync -f $D > /dev/null 2>&1 &) ; sleep 2; cat $P/ail_reg_hold_n; echo 2 > /proc/sys/vm/drop_caches; sleep 1; echo 2 > /proc/sys/vm/drop_caches; sleep $RECLAIM_WAIT_S; echo HOLD_OK" > "$OUT/r_hold.txt" 2>&1
grep -q HOLD_OK "$OUT/r_hold.txt" || { echo "RESULT: ABORT label=$LABEL stage=hold $(tail -2 "$OUT/r_hold.txt" | tr '\n' ' ')"; exit 2; }
h1=$(head -1 "$OUT/r_hold.txt" | tr -dc '0-9')
# xfsaild's stack once the hold should be running (after the drops and the reclaim wait): msleep = the hold is live
rs 20 "$R" "for p in /proc/[0-9]*; do c=\$(cat \$p/comm 2>/dev/null); case \"\$c\" in *xfsaild*) echo \"== \$c pid=\${p#/proc/}\"; head -8 \$p/stack 2>/dev/null;; esac; done" > "$OUT/r_xfsaild_hold.txt" 2>&1
tw=$SECONDS
# while W rewrites, R's xfsaild is sampled 3 s in: still in the hold's msleep while W waits = the rewrite is held behind R's write
( sleep 3; rs 20 "$R" "$AILSTK" > "$OUT/r_xfsaild_during_w.txt" 2>&1 ) &
spid=$!
rs $(( HOLD_MS / 1000 + 60 )) "$W" "yes 'V2 f1' | head -c 8192 > $D/f1.new && cat $D/f1.new > $D/f1 && rm -f $D/f1.new && sync -f $D && stat -c '%s' $D/f1 && echo W2_OK" > "$OUT/w_rewrite.txt" 2>&1
w_s=$(( SECONDS - tw ))
wait "$spid"
grep -q W2_OK "$OUT/w_rewrite.txt" || { echo "RESULT: ABORT label=$LABEL stage=rewrite $(tail -2 "$OUT/w_rewrite.txt" | tr '\n' ' ')"; exit 2; }
# the read's own install path: counters just before it (r_preread.txt; the final read's delta = r_after - r_preread)
# and xfsaild's kernel stack at that moment (whether the hold's msleep is still running), from /proc by comm only
r7 "$R" > "$OUT/r_preread.txt"
rs 20 "$R" "$AILSTK" > "$OUT/r_xfsaild_preread.txt" 2>&1
t0=$SECONDS
rs $(( HOLD_MS / 1000 + 60 )) "$R" "cat $D/f1 | md5sum; stat -c '%s' $D/f1; yes 'V2 f1' | head -c 8192 | md5sum; echo READ_OK" > "$OUT/r_read.txt" 2>&1
rt=$(( SECONDS - t0 ))
grep -q READ_OK "$OUT/r_read.txt" || { echo "RESULT: ABORT label=$LABEL stage=read $(tail -2 "$OUT/r_read.txt" | tr '\n' ' ')"; exit 2; }
got=$(sed -n 1p "$OUT/r_read.txt" | awk '{print $1}'); size=$(sed -n 2p "$OUT/r_read.txt" | tr -dc '0-9'); want=$(sed -n 3p "$OUT/r_read.txt" | awk '{print $1}')
r7 "$R" > "$OUT/r_after.txt"
rs 15 "$R" "echo 0 > $P/dbg_ail_reg_hold_ms" > /dev/null
sleep $(( HOLD_MS / 1000 + 2 ))
window_into "$OUT/kmsg_R.txt" "$R" 40 "$MARK"
p91l=$(grep -ac 'P91-CLUSTER-PROTECT' "$OUT/kmsg_R.txt"); dfl=$(grep -ac 'P-R7-CINST-DIFF' "$OUT/kmsg_R.txt"); bhl=$(grep -ac 'P-R7-CINST-BEHIND' "$OUT/kmsg_R.txt")
flt=$(grep -acE 'BUG:|Oops|Shutting down filesystem|[Cc]orruption' "$OUT/kmsg_R.txt")
delta() { local b a; b=$(grep -o "$1=[0-9]*" "$OUT/r_before.txt" | cut -d= -f2); a=$(grep -o "$1=[0-9]*" "$OUT/r_after.txt" | cut -d= -f2); echo $(( ${a:-0} - ${b:-0} )); }
p91=$(delta r7_cinst_p91_n); own=$(delta r7_cinst_owned_n)
dgen=$(delta r7_cinst_gen_n); dcc=$(delta r7_cinst_cc_n); dsz=$(delta r7_cinst_size_n)
fm=$(delta r7_fmap_n); fmnr=$(delta r7_fmap_noreload_n); fmd=$(delta r7_fmap_diff_n); fmdnr=$(delta r7_fmap_diff_noreload_n); fmb=$(delta r7_fmap_behind_n)
crl=$(delta r7_cinst_reload_n)
# whether f1's lookup recycled a reclaimable shell (census_r3_rec*: not the cache miss the keep needs) or the shell was
# freed first (census_r3_rcl*), and why the reclaim walk left shells (census_r3_skip_*)
c3="rec=$(delta census_r3_rec) rec_nc=$(delta census_r3_rec_nc) rcl=$(delta census_r3_rcl) skip_hold=$(delta census_r3_skip_hold) skip_dirty=$(delta census_r3_skip_dirty) skip_flushing=$(delta census_r3_skip_flushing) skip_pinned=$(delta census_r3_skip_pinned)"
match=$([ "$got" = "$want" ] && [ "$size" = 8192 ] && echo 1 || echo 0)
rdelta() { local b a; b=$(grep -o "$1=[0-9]*" "$OUT/r_preread.txt" | cut -d= -f2); a=$(grep -o "$1=[0-9]*" "$OUT/r_after.txt" | cut -d= -f2); echo $(( ${a:-0} - ${b:-0} )); }
fin="final_read=[p91=$(rdelta r7_cinst_p91_n) owned=$(rdelta r7_cinst_owned_n) reload=$(rdelta r7_cinst_reload_n) fmap=$(rdelta r7_fmap_n) rec=$(rdelta census_r3_rec) aild_in_msleep=$(grep -ac 'msleep\|schedule_timeout' "$OUT/r_xfsaild_preread.txt") aild_in_msleep_at_hold=$(grep -ac 'msleep\|schedule_timeout' "$OUT/r_xfsaild_hold.txt") aild_threads=$(grep -ac '^== ' "$OUT/r_xfsaild_hold.txt") aild_in_msleep_during_w=$(grep -ac 'msleep\|schedule_timeout' "$OUT/r_xfsaild_during_w.txt") w_rewrite_s=$w_s]"
summ="hold_ms=$HOLD_MS holds=$(( ${h1:-0} - ${h0:-0} )) p91=$p91 owned=$own diff_gen=$dgen diff_cc=$dcc diff_size=$dsz reload=$crl fmap=$fm fmap_noreload=$fmnr fmap_diff=$fmd fmap_diff_noreload=$fmdnr fmap_behind=$fmb bytes_match=$match size=$size read_s=$rt p91_lines=$p91l diff_lines=$dfl behind_lines=$bhl faults=$flt f1=$i1 f2=$i2 c3=[$c3] $fin reclaim_wait_s=$RECLAIM_WAIT_S"
echo "STAGE counters (R, after - before): $summ"
if [ "$match" != 1 ] || [ "$fmdnr" -gt 0 ] || [ "$fmb" -gt 0 ] || [ "$flt" -gt 0 ]; then v=FAIL
elif [ "$HOLD_MS" -gt 0 ] && { [ "$p91" -le 0 ] || [ $((dgen + dcc + dsz)) -le 0 ]; }; then v=VACUOUS
elif [ "$HOLD_MS" = 0 ] && [ "$p91" -gt 0 ]; then v=VACUOUS
else v=PASS; fi
echo "RESULT: $v label=$LABEL $summ evidence=$OUT"
[ "$v" = PASS ]
