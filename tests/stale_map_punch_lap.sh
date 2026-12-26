#!/bin/bash
# tests/stale_map_punch_lap.sh -- a fallocate punch from an extent map another node has changed, on a prepared 2-node
# rig (a '#@pool 2' lap queue's prep_cluster first).
#
# FOR D-2CAW-SOAK-FREE-FROM-A-STALE-EXTENT-MAP-SKIPPED-ONLY-BECAUSE-STILL-FREE, cause candidate C1.  xfs_file_fallocate
# gates a poisoned shell (MXFS_IF_INCARN_STALE) before taking any lock (pal/linux/xfs_file.c:2239); the acquire inside
# xfs_unmap_extent's ILOCK (xfs/xfs_bmap_util.c:811) may reload the inode and find another incarnation on the platter,
# and xfs_bunmapi (:851) then frees the dead life's map.  unmap_incarn_refuse=1 refuses it there (P-UNMAP-INCARN-STALE,
# counter unmap_incarn_seen in both settings).  integ-soak and noino_reclaim never punch, so nothing measured C1.
#
# Each round, on node A (the puncher) and node B (the changer), in directory $D:
#   REMAP shape (same incarnation): A writes s<r> (NBLK 4 KiB blocks, pattern 1), syncs, reads it back (A now holds its
#     inode and extent map in core).  B truncates s<r> to 0 and writes it again (pattern 2, new blocks), then writes
#     CHURN files c<r>_<i> so the blocks s<r> gave up are allocated again, syncs.  A punches s<r>'s first half BY PATH
#     (fallocate -p).  A correct punch acquires the inode, reloads the changed map and frees pattern 2's blocks; a punch
#     from A's old map frees blocks the churn files now own: a cross-link, invisible to ag_skip_dblfree because the
#     blocks are live.
#   REUSE shape (another incarnation): A opens u<r> and keeps the descriptor (a holder process), writes and syncs it.
#     B unlinks u<r>, then makes REUSE new files n<r>_<i> and churn files so the number and the blocks can go to
#     others, syncs.  A's holder then punches u<r>'s first half THROUGH ITS DESCRIPTOR.  Correct: either u<r> still
#     lives (A's open kept it) and the punch is on it, or the punch is refused (-ESTALE).  A free from the dead life's
#     map is the C1 defect: P-UNMAP-INCARN-STALE refuse=0, then a P3-SKIP-DBLFREE (blocks still free) or a cross-link.
#   B then reads every churn and reuse file and s<r> (after drop_caches) against its pattern: content_bad counts any
#     file whose bytes are not what its writer wrote (s<r>: zeros in the punched half, pattern 2 in the rest).
# After the rounds: both nodes' kernel logs for the lap (P-UNMAP-INCARN-STALE by refuse=, P3-SKIP-DBLFREE by origin=,
# faults), the counters unmap_incarn_seen and skip_dblfree_count (reset at the start), the switches; then both nodes
# unmount and chk_mxfs -v runs on A (a cross-link shows there as a block both used and free).  The volume is left
# unmounted: the next prep forms the cluster again.
# RESULT: PASS (content_bad=0, chk clean, no fault, no free from a dead map) | FAIL | and EXPOSURE= the count of punches
# that met a poisoned shell under their lock (unmap_incarn_seen on A) plus REMAP rounds whose punch freed blocks the
# reload should have replaced.  A run whose exposure is 0 in its REUSE shape says so ('reuse_exposure=0'); the queue's
# READ decides what that means for its arm.
#
# Usage (inside a '#@pool 2' queue; MXFS_NODE_LIST from tests/lap_queue.sh): ROUNDS=<n> tests/stale_map_punch_lap.sh <label>
# Env: ROUNDS (20), NBLK (32: 128 KiB files), CHURN (24 churn files a round), REUSE (16 new files a round).
# Bound (derived from drc_recycle_lap's measured 86 s per 200 cross-node files on 2/disk/caw/mpath, ~0.43 s a file):
#   a round makes ~2 + CHURN + REUSE = 42 files and reads them back: ~20-40 s; ROUNDS=20 ~= 400-800 s; + logs 60 s +
#   unmount and chk ~60 s.  The caller bounds it at 2x the high end.
set -u
LABEL=${1:?usage: tests/stale_map_punch_lap.sh <label>}
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSHP="$REPO/tools/mxfs_sshpass.sh"
NL=${MXFS_NODE_LIST:?MXFS_NODE_LIST: the two pool nodes, from a lap queue with #@pool 2 (tests/lap_queue.sh)}
case $NL in *,*) ;; *) echo "MXFS_NODE_LIST=[$NL] names one node; this lap needs two" >&2; exit 2 ;; esac
A=${NL%%,*}
B=${NL##*,}
ROUNDS=${ROUNDS:-20}; NBLK=${NBLK:-32}; CHURN=${CHURN:-24}; REUSE=${REUSE:-16}
for v in ROUNDS NBLK CHURN REUSE; do
    case ${!v} in ''|*[!0-9]*) echo "$v=[${!v}] is not a whole number" >&2; exit 2 ;; esac
done
MNT=/mnt/shared
D=$MNT/smp
EVID="/mxfs/evidence/stale_map_punch/$(date -u +%Y%m%dT%H%M%SZ)_$LABEL"
mkdir -p "$EVID" || exit 2
on() {  # <host> <cmd> [timeout]: bounded here and on the node
    local t=${3:-60}
    timeout "$t" "$SSHP" "$1" "timeout -k 2 $((t > 4 ? t - 2 : 2)) bash -c $(printf '%q' "$2")" </dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'
    return "${PIPESTATUS[0]}"
}
say() { echo "[$(date -u +%H:%M:%S)] $*" | tee -a "$EVID/log"; }
SZ=$((NBLK * 4096)); HALF=$(( (NBLK / 2) * 4096 ))
# p <tag> <bytes>: deterministic content, the tag repeated
pat='p() { local s="$1 "; while [ ${#s} -lt $2 ]; do s="$s$s"; done; printf %s "${s:0:$2}"; }'

for h in "$A" "$B"; do
    [ "$(on "$h" "grep -c ' $MNT mxfs ' /proc/mounts" 20)" = 1 ] || { say "FAIL: $h has no mxfs mount on $MNT; prepare the rig first"; exit 1; }
done
params() {
    on "$1" "cd /sys/module/mxfs/parameters && echo srcversion=\$(cat ../srcversion) unmap_incarn_refuse=\$(cat unmap_incarn_refuse 2>/dev/null || echo absent) unmap_incarn_seen=\$(cat unmap_incarn_seen 2>/dev/null || echo absent) skip_dblfree_count=\$(cat skip_dblfree_count 2>/dev/null || echo absent) reread=\$(cat recycle_poisoned_reread 2>/dev/null || echo absent)" 20
}
for h in "$A" "$B"; do
    # the skip counter is reset (a write resets it), so the lap reads its own
    on "$h" "echo 0 > /sys/module/mxfs/parameters/skip_dblfree_count 2>/dev/null; true" 20 > /dev/null
done
say "stale_map_punch $LABEL: puncher=$A changer=$B rounds=$ROUNDS nblk=$NBLK churn=$CHURN reuse=$REUSE evidence=$EVID"
say "PARAMS $A $(params "$A")"
say "PARAMS $B $(params "$B")"
seen0=$(params "$A" | grep -o 'unmap_incarn_seen=[0-9]*' | cut -d= -f2)
t_start=$(date +%s)
on "$A" "rm -rf $D; mkdir -p $D && sync && echo OK" 60 | grep -q OK || { say "FAIL: could not make $D on $A"; exit 1; }
on "$B" "ls $D > /dev/null && echo OK" 30 | grep -q OK || { say "FAIL: $B cannot see $D"; exit 1; }

# A's holder for the REUSE shape: opens u<r>, writes it, then waits for the go file and punches through its descriptor
HOLDER='import ctypes, os, sys, time
path, go, out, half = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
libc = ctypes.CDLL("libc.so.6", use_errno=True)
fd = os.open(path, os.O_RDWR)
st = os.fstat(fd)
with open(out, "w") as o:
    o.write("HELD ino=%d size=%d\n" % (st.st_ino, st.st_size)); o.flush()
    t = time.time()
    while not os.path.exists(go):
        if time.time() - t > 600: o.write("NOGO\n"); sys.exit(1)
        time.sleep(0.05)
    r = libc.fallocate(fd, 3, ctypes.c_long(0), ctypes.c_long(half))   # PUNCH_HOLE | KEEP_SIZE
    e = ctypes.get_errno() if r != 0 else 0
    o.write("PUNCH rc=%d errno=%s\n" % (r, os.strerror(e) if e else "0")); o.flush()
os.close(fd)'

tot_bad=0 rounds_done=0 bad=0 punch_err=0 reuse_ino=0
for r in $(seq 1 "$ROUNDS"); do
    # --- REMAP shape
    on "$A" "$pat; cd $D && p s$r-a $SZ > s$r && sync && cmp -s <(p s$r-a $SZ) s$r && echo SOK" 60 | grep -q SOK \
        || { say "FAIL: round $r: $A could not write and read s$r"; bad=1; break; }
    on "$B" "$pat; cd $D && : > s$r && p s$r-b $SZ > s$r && for i in \$(seq 1 $CHURN); do p c${r}_\$i $SZ > c${r}_\$i || exit 1; done; sync; echo BOK" 120 | grep -q BOK \
        || { say "FAIL: round $r: $B could not remap s$r and write the churn files"; bad=1; break; }
    pr=$(on "$A" "cd $D && fallocate -p -o 0 -l $HALF s$r; echo PRC=\$?; sync" 60 | grep -ao 'PRC=[0-9]*')
    # --- REUSE shape: A's holder opens u<r>; B unlinks it and reuses
    on "$A" "$pat; cd $D && p u$r-a $SZ > u$r && sync && rm -f /tmp/smp_go_$r /tmp/smp_out_$r && (nohup setsid python3 -c '$HOLDER' $D/u$r /tmp/smp_go_$r /tmp/smp_out_$r $HALF < /dev/null > /dev/null 2>&1 &) ; for i in 1 2 3 4 5 6 7 8 9 10; do grep -q HELD /tmp/smp_out_$r 2>/dev/null && break; sleep 0.2; done; cat /tmp/smp_out_$r" 60 > "$EVID/r$r-hold.txt"
    grep -q HELD "$EVID/r$r-hold.txt" || { say "FAIL: round $r: $A's holder did not open u$r: $(tr '\n' ' ' < "$EVID/r$r-hold.txt")"; bad=1; break; }
    uino=$(sed -n 's/.*HELD ino=\([0-9]*\).*/\1/p' "$EVID/r$r-hold.txt")
    on "$B" "$pat; cd $D && rm -f u$r && sync && for i in \$(seq 1 $REUSE); do p n${r}_\$i $SZ > n${r}_\$i || exit 1; done; for i in \$(seq 1 $CHURN); do p d${r}_\$i $SZ > d${r}_\$i || exit 1; done; sync; for i in \$(seq 1 $REUSE); do stat -c %i n${r}_\$i; done" 180 > "$EVID/r$r-reuse-ino.txt" \
        || { say "FAIL: round $r: $B could not unlink u$r and write the new files"; bad=1; break; }
    hit=$(grep -cx "$uino" "$EVID/r$r-reuse-ino.txt")
    reuse_ino=$((reuse_ino + hit))
    on "$A" "touch /tmp/smp_go_$r; for i in \$(seq 1 300); do grep -q '^PUNCH\|^NOGO' /tmp/smp_out_$r && break; sleep 0.2; done; cat /tmp/smp_out_$r" 90 > "$EVID/r$r-hold.txt"
    up=$(grep -a '^PUNCH\|^NOGO' "$EVID/r$r-hold.txt" | tr ' ' ',' | head -1)
    # --- B reads everything cold and compares
    rb=$(on "$B" "$pat; cd $D && echo 3 > /proc/sys/vm/drop_caches; n=0; names=''; chk() { cmp -s <(p \$1 $SZ) \$2 || { n=\$((n + 1)); [ \${#names} -lt 160 ] && names=\"\$names \$2\"; }; }; for i in \$(seq 1 $CHURN); do chk c${r}_\$i c${r}_\$i; chk d${r}_\$i d${r}_\$i; done; for i in \$(seq 1 $REUSE); do chk n${r}_\$i n${r}_\$i; done; cmp -s <(head -c $HALF /dev/zero; p s$r-b $SZ | tail -c +$((HALF + 1))) s$r || { n=\$((n + 1)); names=\"\$names s$r\"; }; echo RBAD=\$n names=[\$names]" 180 | grep -a 'RBAD=')
    rbn=$(grep -ao 'RBAD=[0-9]*' <<<"$rb" | cut -d= -f2)
    [ -n "$rbn" ] || { say "FAIL: round $r: $B's read-back returned nothing"; bad=1; break; }
    case $pr in PRC=0) ;; *) punch_err=$((punch_err + 1)) ;; esac
    tot_bad=$((tot_bad + rbn)); rounds_done=$r
    say "round $r remap_punch=${pr:-none} reuse_ino=$uino reused_by_B=$hit reuse_punch=${up:-none} content_bad=$rbn ${rb#*RBAD=$rbn }"
    on "$B" "cd $D && rm -f c${r}_* d${r}_* n${r}_* s$r && sync" 120 > /dev/null
    on "$A" "rm -f /tmp/smp_go_$r /tmp/smp_out_$r" 20 > /dev/null
done

since=$((t_start - 2))
for h in "$A" "$B"; do
    on "$h" "journalctl -k --since @$since --no-pager -o short-unix" 60 > "$EVID/kmsg-$h.txt"
done
faults=0
for h in "$A" "$B"; do
    k="$EVID/kmsg-$h.txt"
    s=$(awk '/P-UNMAP-INCARN-STALE/ { if ($0 ~ /refuse=1/) ur++; else uf++ }
             /P3-SKIP-DBLFREE / { o = "?"; if (match($0, /origin=[a-z]+/)) o = substr($0, RSTART + 7, RLENGTH - 7); sk[o]++ }
             /BUG:|Oops|blocked for more than|Filesystem has been shut down|Corruption/ { ft++ }
             END { s = ""; for (o in sk) s = s " skipdbl_" o "=" sk[o]
                   printf "unmap_stale_refused=%d unmap_stale_freed=%d%s faults=%d", ur, uf, s, ft }' "$k")
    say "KERNEL $h $s"
    n=$(grep -o 'faults=[0-9]*' <<<"$s" | cut -d= -f2); faults=$((faults + ${n:-0}))
done
say "PARAMS-AFTER $A $(params "$A")"
say "PARAMS-AFTER $B $(params "$B")"
seen1=$(params "$A" | grep -o 'unmap_incarn_seen=[0-9]*' | cut -d= -f2)
exposure=$(( ${seen1:-0} - ${seen0:-0} ))
freed=$(grep -ho 'unmap_stale_freed=[0-9]*' "$EVID/log" | cut -d= -f2 | awk '{ s += $1 } END { print s + 0 }')
skips=$(params "$A" | grep -o 'skip_dblfree_count=[0-9]*' | cut -d= -f2)
skipsB=$(params "$B" | grep -o 'skip_dblfree_count=[0-9]*' | cut -d= -f2)
# the platter: the device A's volume is mounted from (read while it is mounted), both unmount, then a cold check on A
# (a cross-link is a block both used and free)
dev=$(on "$A" "awk '\$2==\"$MNT\" && \$3==\"mxfs\" {print \$1}' /proc/mounts | head -1" 20 | tail -1)
for h in "$B" "$A"; do
    say "UMOUNT $h $(on "$h" "timeout 45 umount $MNT; echo rc=\$?" 60 | tail -1)"
done
chk=$(on "$A" "d=$(printf '%q' "$dev"); [ -b \"\$d\" ] || { echo 'CHK_RC=nodev'; exit 0; }; grep -q ' $MNT mxfs ' /proc/mounts && { echo 'CHK_RC=still_mounted'; exit 0; }; /src/mxfs/tools/chk_mxfs -v \"\$d\" > /tmp/smp_chk.txt 2>&1; echo CHK_RC=\$?; tail -5 /tmp/smp_chk.txt" 240)
echo "$chk" > "$EVID/chk.txt"
crc=$(grep -ao 'CHK_RC=[a-z0-9]*' <<<"$chk" | head -1 | cut -d= -f2)
say "CHK $A rc=${crc:-none} $(grep -av 'CHK_RC' <<<"$chk" | tail -2 | tr '\n' ' ' | cut -c1-200)"
res=PASS
[ "$bad" = 1 ] && res=FAIL
[ "$tot_bad" -gt 0 ] && res=FAIL
[ "$faults" -gt 0 ] && res=FAIL
[ "${freed:-0}" -gt 0 ] && res=FAIL
[ "${crc:-x}" = 0 ] || res=FAIL
say "RESULT: $res label=$LABEL rounds=$rounds_done/$ROUNDS content_bad=$tot_bad reuse_exposure=$exposure unmap_stale_freed=${freed:-0} reused_numbers=$reuse_ino skip_dblfree=${skips:-?}/${skipsB:-?} remap_punch_errors=$punch_err chk_rc=${crc:-none} faults=$faults evidence=$EVID"
[ "$res" = PASS ]
