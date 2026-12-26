#!/bin/bash
# tests/agifc_nullbuf_lap.sh <label> <guard 0|1> -- one arm of the AGI free-count audit's NULL-buffer A/B,
# for D-2CAWMPATH-ALL-LOST-VICTIM-UNREACHABLE-BY-SSH-AND-ITS-LOAD-HUNG.
#
# WHY.  mxfs_agifc_audit (xfs/libxfs/xfs_ialloc.c), run inside every multi-node xfs_dialloc, tests for shutdown
# once and then walks the inobt and finobt; after each walk it read the walk's leaf with xfs_btree_get_block even
# when the walk's lookup had failed and left the cursor with no level-0 buffer.  A shutdown landing between the
# test and the lookup makes the lookup fail (xfs_trans_read_buf_map returns -EIO for every read in a transaction
# once the mount is shut down) and get_block then dereferences the NULL buffer: 'BUG: kernel NULL pointer
# dereference, address: 0000000000000090', RIP xfs_btree_get_block+0x1e, under xfs_dialloc <- xfs_create, twice at a
# self-fence.  agifc_audit_nullbuf_guard (default 1) reads the leaf only after a clean walk with a held buffer; 0 is
# the old code.
#
# HOW, through the real failure path.  The window is a few instructions wide, so the test-only hold
# dbg_agifc_prewalk_n/_ms makes the next audit sleep between its shutdown test and its walks; during that hold this
# lap issues XFS_IOC_GOINGDOWN (tests/mxfs_shutdown.sh, flags 2), which ends in the same forced shutdown a
# self-fence does.  When the hold ends the walk's lookup fails the real way.
#
# WHAT.  On the first node of the pool (MXFS_NODE_LIST, a formed multi-node cluster mounted at MXFS_MNT): set the
# guard, set the hold (HOLD_MS, then the count 1 last), start creating FILES files in a fresh directory in the
# background (each create runs xfs_dialloc and so the audit), wait for P-AGIFC-PREWALK-HOLD, send GOINGDOWN, wait for
# the creates, then read the node's kernel log since the lap's mark and /mxfs/evidence/netconsole.log since the lap
# began.  The mount is shut down afterwards by design: the next arm needs a fresh prep.
#   VACUOUS (either arm): no P-AGIFC-PREWALK-HOLD (the audit never ran: single-node mount, or the AGI btrees are not
#     single-level), or P-AGIFC-PREWALK-RESUME says shutdown=0 (the shutdown did not land inside the hold).
#   guard=1 (the fix): PASS when the hold resumed with shutdown=1, P-AGIFC-NULLBUF-SKIP >= 1, no BUG/Oops in either
#     log, and the node answers ssh afterwards.  FAIL otherwise.
#   guard=0 (the control): REPRODUCED when either log shows 'BUG: kernel NULL pointer dereference' with RIP
#     xfs_btree_get_block after the hold; the node is then expected to stop answering (a lab VM; the pool shuts it
#     off at the queue's end).  NOT-REPRODUCED when the hold resumed with shutdown=1 and no oops followed.
# Creates after the shutdown fail by design; their counts are reported, not graded.
# Prints one RESULT line.  Bounds: the hold 4 s, the wait for it 20 s, the creates 60 s, each ssh 20-30 s.
set -u
cd "$(dirname "$0")/.." || exit 2
LABEL=${1:?usage: $0 <label> <guard 0|1>}
GUARD=${2:?usage: $0 <label> <guard 0|1>}
case $GUARD in 0|1) ;; *) echo "guard must be 0 or 1" >&2; exit 2 ;; esac
HOLD_MS=${HOLD_MS:-4000}
FILES=${FILES:-200}
MNT=${MXFS_MNT:-/mnt/shared}
NODES=${MXFS_NODE_LIST:?run from a lap queue with '#@pool'}
N1=${NODES%%,*}
SSH=tools/mxfs_sshpass.sh
OUT=/mxfs/evidence/agifc_nullbuf/${LABEL}_$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$OUT"
NCLOG=/mxfs/evidence/netconsole.log
nc0=$(wc -l < "$NCLOG" 2>/dev/null || echo 0)
on() { timeout "$1" "$SSH" "$N1" "$2" < /dev/null 2>&1 | grep -av -E 'Warning: Permanently|Unauthorized access|authorized user|^$'; }
result() { echo "RESULT: $1 label=$LABEL guard=$GUARD node=$N1 $2 evidence=$OUT"; exit "${3:-0}"; }
P=/sys/module/mxfs/parameters

pre=$(on 20 "grep -c ' $MNT mxfs ' /proc/mounts; cat /sys/module/mxfs/srcversion; ls $P/agifc_audit_nullbuf_guard $P/dbg_agifc_prewalk_ms $P/dbg_agifc_prewalk_n 2>&1 | grep -c 'No such'")
echo "$pre" > "$OUT/pre.txt"
set -- $pre
[ "${1:-0}" -ge 1 ] || result ABORT "stage=pre: $MNT is not mounted on $N1" 2
[ "${3:-1}" = 0 ] || result ABORT "stage=pre: the loaded module (${2:-?}) has no agifc_audit_nullbuf_guard/dbg_agifc_prewalk_*" 2
SRCV=$2
MARK="AGIFC-LAP-$LABEL-$$"
# every setting first, the hold count last
on 20 "echo $MARK > /dev/kmsg; echo $GUARD > $P/agifc_audit_nullbuf_guard; echo $HOLD_MS > $P/dbg_agifc_prewalk_ms; echo 1 > $P/dbg_agifc_prewalk_n; echo ARMED" > "$OUT/arm.txt"
grep -q ARMED "$OUT/arm.txt" || result ABORT "stage=arm: $(tr '\n' ' ' < "$OUT/arm.txt")" 2
on 60 "d=$MNT/agifc_$LABEL.\$\$; mkdir -p \$d; ok=0; bad=0; for i in \$(seq $FILES); do if : > \$d/f\$i 2>/dev/null; then ok=\$((ok+1)); else bad=\$((bad+1)); fi; done; echo CREATES ok=\$ok bad=\$bad" > "$OUT/creates.txt" &
cpid=$!
held=0
for t in $(seq 20); do
    if [ "$(on 20 "dmesg | sed -n '/$MARK/,\$p' | grep -c P-AGIFC-PREWALK-HOLD")" -ge 1 ] 2>/dev/null; then held=1; break; fi
    sleep 1
done
echo "held=$held after ${t}s" > "$OUT/hold_wait.txt"
if [ "$held" = 1 ]; then
    timeout 30 tests/mxfs_shutdown.sh "$N1" "$MNT" 2 > "$OUT/goingdown.txt" 2>&1
fi
wait "$cpid"
on 20 "echo 0 > $P/dbg_agifc_prewalk_n" > /dev/null
sleep 3
on 30 "dmesg | sed -n '/$MARK/,\$p'" > "$OUT/kmsg.txt"
alive=$( [ -n "$(on 20 'echo ALIVE' | grep -a ALIVE)" ] && echo yes || echo no )
tail -n +"$((nc0 + 1))" "$NCLOG" > "$OUT/netconsole.txt" 2>/dev/null
cnt() { cat "$OUT/kmsg.txt" "$OUT/netconsole.txt" 2>/dev/null | grep -ac -E "$1"; }
hold=$(cnt 'P-AGIFC-PREWALK-HOLD')
resumed_sd=$(cnt 'P-AGIFC-PREWALK-RESUME .* shutdown=1')
skip=$(grep -ac 'P-AGIFC-NULLBUF-SKIP' "$OUT/kmsg.txt")
# per event, from any of an oops's lines: the netconsole copy can lose the 'BUG:' line
. tests/lib/oops_count.sh
oops=$(oops_events "$OUT/kmsg.txt" "$OUT/netconsole.txt" 2>/dev/null)
ripgb=$(cnt 'RIP: .*xfs_btree_get_block')
cre=$(grep -a '^CREATES' "$OUT/creates.txt" | tail -1)
m="srcversion=$SRCV hold=$hold resumed_shut=$resumed_sd nullbuf_skips=$skip oops=$oops rip_get_block=$ripgb alive=$alive goingdown=[$(tr '\n' ' ' < "$OUT/goingdown.txt" 2>/dev/null | grep -o 'GOINGDOWN[^ ]* sent' )] ${cre:-CREATES none}"
[ "$GUARD" = 0 ] && [ "$ripgb" -ge 1 ] && result REPRODUCED "$m"
[ "$hold" -ge 1 ] || result VACUOUS "$m (the audit never ran: no P-AGIFC-PREWALK-HOLD)" 3
[ "$resumed_sd" -ge 1 ] || result VACUOUS "$m (the shutdown did not land inside the hold)" 3
if [ "$GUARD" = 1 ]; then
    [ "$skip" -ge 1 ] && [ "$oops" = 0 ] && [ "$alive" = yes ] && result PASS "$m"
    result FAIL "$m" 1
fi
result NOT-REPRODUCED "$m" 1
