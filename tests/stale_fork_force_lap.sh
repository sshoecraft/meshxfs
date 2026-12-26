#!/bin/bash
# tests/stale_fork_force_lap.sh <label> <publish_skip 0|1> <slot_skip 0|1> -- one arm of the four-arm A/B that asks
# whether the 0.75.46 mechanism can produce D-32CAWMPATH-DIR-REUSE-ROUND7-RANK9-FAILED-WITH-READDIR-AND-LOOKUPS-WHOLE's
# signature (a file whose bytes read wrong, or not at all, with its name listed and resolvable) on this code.
#
# THE MECHANISM (CHANGELOG 0.75.46).  A reload that keeps a cached inode-cluster buffer, because the buffer carries this
# node's uncheckpointed change to another inode of the cluster, adopts the inode's dinode from a private platter read.
# Before the kept-slot refresh existed, the buffer's slot for that inode kept the bytes it last held.  xfs_iflush copies
# a fork into the staged dinode only when the fork was logged, so a core-only change then flushed the adopted extent
# count over the slot's old fork bytes, and a peer's cold read failed extent validation.  Two things now stop it, each
# behind a test-only switch so one build carries all four arms:
#   dbg_iflush_fork_publish_skip=1   the flush does not re-encode an unlogged fork whose staged bytes differ
#                                    (xfs/xfs_inode.c mxfs_iflush_fork_publish)
#   dbg_kept_slot_whole_skip=1       the protected reload does not copy the fresh dinode into the kept slot
#                                    (xfs/xfs_mxfs_reload.c mxfs_reload_kept_slot_refresh)
# Both 1 is the flush and reload as they were before 0.75.46.  lapq_dfs1's dir_reuse arms set only the first, and the
# second kept every slot fresh: 240-2308 protected reloads per node, 0 stale forks at flush in either arm.
#
# THE FORCING, on the pool's two nodes A and B, both mounted (a prep line before this lap formats and mounts):
#   1. A creates 2*PAIRS empty files in a new directory and syncs: every slot holds an empty fork.  Pairs (target
#      f(2k-1), sibling f(2k)) whose inode numbers share a 32-inode cluster are the forcing's units; others are reported.
#   2. B appends one 4 KiB block of a known pattern to every target and fsyncs: the platter now holds one extent each,
#      and A's cached buffer still holds the empty slot (nothing on A re-read the cluster).
#   3. A chmods every sibling: its own inodes, a core change logged into the cached buffer, which is now protected.
#   4. A chmods every target: a core-only change (setattr logs XFS_ILOG_CORE only).  The EX comes back from B and the
#      reload runs under protection: the private read adopts one extent, and the kept slot is refreshed or, with
#      slot_skip, left empty.
#   5. A syncs: the target flushes with only its core logged.
#   6. B drops its caches and reads every target cold: names first (ls count, stat), then bytes.
#
# Counters read on A before step 3 and after step 5 (read-only module parameters): reload_protect_total,
# kept_slot_whole_refreshed, kept_slot_whole_skipped, iflush_fork_stale_total, iflush_fork_unlogged_ext.  Both kernel logs
# are kept from the mark, with P-IFLUSH-FORK-STALE, P-KEPT-SLOT-WHOLE-SKIP, P-KEPT-CORE-STALE, P34D-RELOAD-FRESHSRC and
# P91-RELOAD-PROTECT enabled through dynamic debug.
#
# READ, written before any lap runs:
#   VALID needs both nodes mounted on one srcversion carrying the switches and counters, the switches read back as set,
#     every create, append and chmod done, and at least one same-cluster pair.
#   EXPOSURE (A, deltas over steps 3-5): protect = reload_protect_total; slot = kept_slot_whole_skipped (slot_skip=1) or
#     kept_slot_whole_refreshed (slot_skip=0); unlogged = iflush_fork_unlogged_ext.
#   BASELINE arm (publish_skip=1 slot_skip=1): VACUOUS when protect = 0 or slot = 0 or unlogged = 0 (the stale fork never
#     reached a flush: the forcing failed, which says nothing about the mechanism).  REPRODUCED when unlogged >= 1, every
#     name is listed and stats, and at least one target reads wrong (bytes, size, or an error).  NOT-REPRODUCED when
#     unlogged >= 1 and every target reads right: a stale fork reached the flush and the platter still served the bytes.
#   REPAIR-ONLY arm (publish_skip=0 slot_skip=1): needs unlogged >= 1 (the repair ran) else VACUOUS; PASS when every
#     target reads right.
#   REFRESH-ONLY arm (publish_skip=1 slot_skip=0): needs protect >= 1 and slot >= 1 else VACUOUS; PASS when unlogged = 0
#     and every target reads right.
#   DEFAULT arm (0 0): needs protect >= 1 else VACUOUS; PASS when every target reads right.
#   Any shutdown, BUG, Oops, 'Corruption' or 'Metadata corruption' line on either node outside the BASELINE arm is a
#   FAIL.  In the BASELINE arm such a line on B reading a target is part of the reproduced signature and is reported.
#
# Bounds (each step's own, native XFS doing each in well under a second): every ssh 30 s, counter reads 20 s, kernel-log
# pulls 30 s; 16 steps at most: 16 x 30 = 480 s.  A queue line gives it 480 s.
# Exit: 0 PASS or REPRODUCED or NOT-REPRODUCED (the grade is the RESULT word), 1 FAIL, 3 VACUOUS, 2 usage.
set -u
cd "$(dirname "$0")/.." || exit 2
LABEL=${1:?usage: $0 <label> <publish_skip 0|1> <slot_skip 0|1>}
PSKIP=${2:?usage}; SSKIP=${3:?usage}
case "$PSKIP$SSKIP" in 00|01|10|11) ;; *) echo "publish_skip and slot_skip must each be 0 or 1" >&2; exit 2 ;; esac
PAIRS=${PAIRS:-16}
MNT=${MXFS_MNT:-/mnt/shared}
NODES=${MXFS_NODE_LIST:?run from a lap queue with '#@pool 2'}
A=${NODES%%,*}; REST=${NODES#*,}; B=${REST%%,*}
[ -n "$B" ] && [ "$B" != "$A" ] || { echo "need two pool nodes in MXFS_NODE_LIST"; exit 2; }
SSH=tools/mxfs_sshpass.sh
P=/sys/module/mxfs/parameters
OUT=/mxfs/evidence/stale_fork_force/${LABEL}_$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$OUT"
on() { timeout "$2" "$SSH" "$1" "$3" < /dev/null 2>&1 | grep -av -E 'Warning: Permanently|Unauthorized access|authorized user|^$'; }
result() { echo "RESULT: $1 label=$LABEL publish_skip=$PSKIP slot_skip=$SSKIP a=$A b=$B $2 evidence=$OUT"; exit "${3:-0}"; }
num() { sed -n "s/.*\\b$1=\\([0-9-]*\\).*/\\1/p" <<<"$2"; }

CNT="for x in reload_protect_total kept_slot_whole_refreshed kept_slot_whole_skipped iflush_fork_stale_total iflush_fork_unlogged_ext dbg_iflush_fork_publish_skip dbg_kept_slot_whole_skip unlprev_tenure; do printf '%s=%s ' \$x \$(cat $P/\$x 2>/dev/null || echo missing); done; echo"
DYN="c=/proc/dynamic_debug/control; [ -w \$c ] || c=/sys/kernel/debug/dynamic_debug/control; for f in P-IFLUSH-FORK-STALE P-KEPT-SLOT-WHOLE-SKIP P-KEPT-CORE-STALE P34D-RELOAD-FRESHSRC P91-RELOAD-PROTECT; do echo \"module mxfs format \\\"\$f\\\" +p\" > \$c 2>/dev/null || echo SETFAIL \$f; done; grep -c ' =p .*P-IFLUSH-FORK-STALE' \$c"
# A: create 2n empty files, sync, print each name and inode number
PYC='import os,sys
d,n=sys.argv[1],int(sys.argv[2])
os.makedirs(d,exist_ok=True)
for i in range(1,2*n+1):
    fd=os.open("%s/f%d"%(d,i),os.O_CREAT|os.O_WRONLY|os.O_EXCL,0o644); os.close(fd)
os.sync()
for i in range(1,2*n+1): print("INO f%d %d"%(i,os.stat("%s/f%d"%(d,i)).st_ino),flush=True)'
# B: append one 4 KiB block of the target's pattern and fsync
PYW='import os,sys
d=sys.argv[1]
for t in sys.argv[2:]:
    fd=os.open("%s/%s"%(d,t),os.O_WRONLY|os.O_APPEND); os.write(fd,(("%-16s"%t).encode())*256); os.fsync(fd); os.close(fd)
    print("APPENDED %s"%t,flush=True)'
# A: chmod a list of files (a core-only change)
PYM='import os,sys
d=sys.argv[1]
for t in sys.argv[2:]:
    os.chmod("%s/%s"%(d,t),0o600); print("CHMOD %s"%t,flush=True)'
# B: cold read: names, stat, bytes
PYR='import os,sys,errno
d=sys.argv[1]; ts=sys.argv[2:]
names=set(os.listdir(d)); print("LS count=%d"%len(names),flush=True)
for t in ts:
    p="%s/%s"%(d,t); want=(("%-16s"%t).encode())*256
    if t not in names: print("TREAD %s listed=0"%t,flush=True); continue
    try: st=os.stat(p)
    except OSError as e: print("TREAD %s listed=1 stat=%s"%(t,errno.errorcode.get(e.errno,e.errno)),flush=True); continue
    try:
        fd=os.open(p,os.O_RDONLY); b=os.read(fd,8192); os.close(fd)
        v="ok" if b==want else "wrong"
        print("TREAD %s listed=1 stat=ok ino=%d size=%d blocks=%d read=%d verdict=%s head=%r"%(t,st.st_ino,st.st_size,st.st_blocks,len(b),v,b[:16]),flush=True)
    except OSError as e:
        print("TREAD %s listed=1 stat=ok ino=%d size=%d blocks=%d verdict=error err=%s"%(t,st.st_ino,st.st_size,st.st_blocks,errno.errorcode.get(e.errno,e.errno)),flush=True)'

for n in "$A" "$B"; do
    on "$n" 20 "grep -c ' $MNT mxfs ' /proc/mounts" | grep -q '^[1-9]' || result VACUOUS "stage=pre: $MNT not mounted on $n" 3
done
SRCV_A=$(on "$A" 20 "cat /sys/module/mxfs/srcversion"); SRCV_B=$(on "$B" 20 "cat /sys/module/mxfs/srcversion")
[ "$SRCV_A" = "$SRCV_B" ] || result VACUOUS "stage=pre: srcversion differs a=$SRCV_A b=$SRCV_B" 3
for n in "$A" "$B"; do
    on "$n" 20 "echo $PSKIP > $P/dbg_iflush_fork_publish_skip; echo $SSKIP > $P/dbg_kept_slot_whole_skip" > /dev/null
done
c0a=$(on "$A" 20 "$CNT"); c0b=$(on "$B" 20 "$CNT")
case "$c0a$c0b" in *missing*) result VACUOUS "stage=pre: the loaded module lacks a switch or counter ($c0a | $c0b)" 3 ;; esac
for c in "$c0a" "$c0b"; do
    [ "$(num dbg_iflush_fork_publish_skip "$c")" = "$PSKIP" ] && [ "$(num dbg_kept_slot_whole_skip "$c")" = "$SSKIP" ] \
        || result VACUOUS "stage=pre: the switches did not read back as set ($c)" 3
done
echo "dyndbg a=$(on "$A" 20 "$DYN" | tr '\n' ' ') b=$(on "$B" 20 "$DYN" | tr '\n' ' ')" > "$OUT/dyndbg.txt"
MARK="SFF-$LABEL-$$"
on "$A" 20 "echo $MARK > /dev/kmsg" > /dev/null; on "$B" 20 "echo $MARK > /dev/kmsg" > /dev/null
keepk() { on "$A" 30 "dmesg | sed -n '/$MARK/,\$p'" > "$OUT/kmsg_a.txt"; on "$B" 30 "dmesg | sed -n '/$MARK/,\$p'" > "$OUT/kmsg_b.txt"; }

d="$MNT/sff_${LABEL}_$$"
on "$A" 30 "python3 -c '$PYC' $d $PAIRS" > "$OUT/a_create.txt"
[ "$(grep -c '^INO ' "$OUT/a_create.txt")" = $((2 * PAIRS)) ] || { keepk; result VACUOUS "stage=create: $(grep -c '^INO ' "$OUT/a_create.txt") of $((2 * PAIRS)) files" 3; }
targets=""; sibs=""; same=0; split=0
for k in $(seq "$PAIRS"); do
    ti=$(awk -v f="f$((2 * k - 1))" '$1=="INO" && $2==f {print $3}' "$OUT/a_create.txt")
    si=$(awk -v f="f$((2 * k))" '$1=="INO" && $2==f {print $3}' "$OUT/a_create.txt")
    if [ $((ti >> 5)) = $((si >> 5)) ]; then
        targets="$targets f$((2 * k - 1))"; sibs="$sibs f$((2 * k))"; same=$((same + 1))
        echo "PAIR target=f$((2 * k - 1)) ino=$ti sibling=f$((2 * k)) ino=$si cluster=$((ti >> 5))" >> "$OUT/pairs.txt"
    else
        split=$((split + 1)); echo "SPLIT f$((2 * k - 1)) ino=$ti f$((2 * k)) ino=$si" >> "$OUT/pairs.txt"
    fi
done
[ "$same" -ge 1 ] || { keepk; result VACUOUS "stage=pairs: no target and sibling share a cluster (split=$split)" 3; }
on "$B" 30 "python3 -c '$PYW' $d $targets" > "$OUT/b_append.txt"
[ "$(grep -c '^APPENDED ' "$OUT/b_append.txt")" = "$same" ] || { keepk; result VACUOUS "stage=append: $(grep -c '^APPENDED ' "$OUT/b_append.txt") of $same" 3; }
c1a=$(on "$A" 20 "$CNT")
on "$A" 30 "python3 -c '$PYM' $d $sibs" > "$OUT/a_chmod_sib.txt"
on "$A" 30 "python3 -c '$PYM' $d $targets" > "$OUT/a_chmod_tgt.txt"
nch=$(( $(grep -c '^CHMOD ' "$OUT/a_chmod_sib.txt") + $(grep -c '^CHMOD ' "$OUT/a_chmod_tgt.txt") ))
on "$A" 30 "sync; echo SYNCED" > "$OUT/a_sync.txt"
c2a=$(on "$A" 20 "$CNT")
on "$B" 30 "echo 3 > /proc/sys/vm/drop_caches; python3 -c '$PYR' $d $targets" > "$OUT/b_read.txt"
c2b=$(on "$B" 20 "$CNT")
keepk
printf 'a pre=%s\na before-step3=%s\na after-step5=%s\nb pre=%s\nb end=%s\n' "$c0a" "$c1a" "$c2a" "$c0b" "$c2b" > "$OUT/counters.txt"
on "$A" 30 "rm -rf $d; echo RMRC=\$?" > "$OUT/a_rm.txt"

[ "$nch" = $((2 * same)) ] && grep -q '^SYNCED' "$OUT/a_sync.txt" || result VACUOUS "stage=chmod: $nch of $((2 * same)) chmods, sync=$(grep -c '^SYNCED' "$OUT/a_sync.txt")" 3
dlt() { echo $(( $(num "$1" "$c2a") - $(num "$1" "$c1a") )); }
protect=$(dlt reload_protect_total); refreshed=$(dlt kept_slot_whole_refreshed); skipped=$(dlt kept_slot_whole_skipped)
unlogged=$(dlt iflush_fork_unlogged_ext); stale=$(dlt iflush_fork_stale_total)
slot=$([ "$SSKIP" = 1 ] && echo "$skipped" || echo "$refreshed")
lsc=$(sed -n 's/^LS count=//p' "$OUT/b_read.txt")
nread=$(grep -c '^TREAD ' "$OUT/b_read.txt"); nok=$(grep -c '^TREAD .*verdict=ok' "$OUT/b_read.txt")
nbad=$(grep '^TREAD ' "$OUT/b_read.txt" | grep -c -E 'verdict=(wrong|error)|stat=E')
nunlisted=$(grep -c '^TREAD .*listed=0' "$OUT/b_read.txt")
KBAD='Shutting down filesystem|BUG:|Oops|Corruption|Metadata corruption|corruption detected'
ka=$(grep -a -c -E "$KBAD" "$OUT/kmsg_a.txt"); kb=$(grep -a -c -E "$KBAD" "$OUT/kmsg_b.txt")
grep -a -E "$KBAD" "$OUT/kmsg_a.txt" "$OUT/kmsg_b.txt" | head -20 > "$OUT/kbad.txt"
lstale0=$(grep -a 'P-IFLUSH-FORK-STALE' "$OUT/kmsg_a.txt" | grep -ac 'logged=0')
m="srcversion=$SRCV_A pairs_same_cluster=$same split=$split protect=$protect slot_refreshed=$refreshed slot_skipped=$skipped stale_at_flush=$stale unlogged_at_flush=$unlogged lines_unlogged_a=$lstale0 ls_count=${lsc:-?} of=$((2 * PAIRS)) targets=$same read=$nread ok=$nok bad=$nbad unlisted=$nunlisted kbad_a=$ka kbad_b=$kb"
echo "$m" > "$OUT/summary.txt"
[ "$nread" = "$same" ] || result VACUOUS "$m (B's cold read did not report every target)" 3
case "$PSKIP$SSKIP" in
11)
    { [ "$protect" -ge 1 ] && [ "$slot" -ge 1 ] && [ "$unlogged" -ge 1 ]; } || result VACUOUS "$m (no stale unlogged fork reached a flush)" 3
    [ "$nbad" -ge 1 ] && [ "$nunlisted" = 0 ] && [ "${lsc:-0}" = $((2 * PAIRS)) ] && result REPRODUCED "$m"
    [ "$nbad" = 0 ] && result NOT-REPRODUCED "$m"
    result FAIL "$m (names did not stay whole: unlisted=$nunlisted ls_count=${lsc:-?})" 1 ;;
01)
    [ "$unlogged" -ge 1 ] || result VACUOUS "$m (the repair never ran: no stale unlogged fork at flush)" 3 ;;
10)
    { [ "$protect" -ge 1 ] && [ "$slot" -ge 1 ]; } || result VACUOUS "$m (no protected reload refreshed a slot)" 3
    [ "$unlogged" = 0 ] || result FAIL "$m (a stale unlogged fork reached the flush although the slot was refreshed)" 1 ;;
00)
    [ "$protect" -ge 1 ] || result VACUOUS "$m (no protected reload)" 3 ;;
esac
[ "$nbad" = 0 ] && [ "$ka" = 0 ] && [ "$kb" = 0 ] && result PASS "$m"
result FAIL "$m" 1
