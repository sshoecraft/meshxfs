#!/bin/bash
# tests/grade_nak_soak_lap.sh <evidence-dir> [<evidence-dir> ...]
#
# Reads one tests/noino_reclaim_lap.sh evidence directory per argument (the
# storm soak lapq_rnk* runs) and prints, per lap, what the orphan-NAK fix of
# D-2TCP-RENAME-OF-OWN-JUST-CREATED-FILE-RETURNS-ENOENT and the stall record
# D-2TCP-NOINO-SOAK-OPS-STALL-OVER-30S-WITH-LOCK-TIMEOUTS-ON-THE-SHARED-DIR are
# graded on.  Counts and verbatim lines only; no verdict.
#
#   NAK_TX        P-UNCOND-REL-TX lines per node (an orphan NAK sent)
#   NAK_APPLY     P-RREL-UNCOND-APPLY outcomes per node (decided as master)
#   NAK_RETIRE_GE retire/retire-batch lines whose acq_seq >= acq_floor (floor
#                 != 0): a NAK that retired a grant acquired after it -- the
#                 defect's mechanism; must be 0 on the fixed build
#   ENOENT        RENAME-REVALIDATE-MISS lines, soak PROBLEM lines with Errno 2
#   STALL         soak STALL lines (ops >= 30 s), verbatim
#   SLOW_ITEM     P-RRQ-SLOW-ITEM lines per node and the five longest waits
#   VERIFY/CHK    NCL_VERIFY_RC per node, the cold chk_mxfs rc
#
# It reads only the named directories (never a recursive read of the
# evidence tree: that saturates clyde's sda under running laps).
#
# Budget: grep over a few MB of kept logs per lap, under a second a lap.
set -u
[ $# -ge 1 ] || { echo "usage: $0 <evidence-dir> ..."; exit 2; }
for d in "$@"; do
    [ -d "$d" ] || { echo "== $d: not a directory"; continue; }
    echo "== $(basename "$d")"
    for n in A B; do
        k="$d/kmsg_$n.txt"
        [ -f "$k" ] || { echo "  $n: no kmsg_$n.txt"; continue; }
        tx=$(grep -ac 'P-UNCOND-REL-TX' "$k")
        ap=$(grep -ao 'P-RREL-UNCOND-APPLY outcome=[a-z-]*' "$k" | sed 's/.*outcome=//' | sort | uniq -c | awk '{printf "%s=%s ", $2, $1}')
        ge=$(grep -a 'P-RREL-UNCOND-APPLY outcome=retire' "$k" |
             sed -n 's/.*acq_seq=\([0-9]*\) acq_floor=\([0-9]*\).*/\1 \2/p' |
             awk '$2 != 0 && $1 >= $2' | wc -l)
        miss=$(grep -ac 'RENAME-REVALIDATE-MISS' "$k")
        slow=$(grep -ac 'P-RRQ-SLOW-ITEM' "$k")
        echo "  $n: NAK_TX=$tx NAK_APPLY=[${ap% }] NAK_RETIRE_GE=$ge RENAME_MISS=$miss SLOW_ITEM=$slow"
        grep -a 'P-RRQ-SLOW-ITEM' "$k" |
            sed -n 's/.*\(shard=[0-9]* type=[0-9]* from=[0-9]* rtype=[-0-9]* ino=[0-9]* ag=[0-9]* mode=[-0-9]* waited_ms=\([0-9]*\) proc_ms=[0-9]* behind=[0-9]*\).*/\2 \1/p' |
            sort -rn | head -5 | cut -d' ' -f2- | sed 's/^/      slow: /'
    done
    for n in A B; do
        s="$d/soak_$n.txt"
        [ -f "$s" ] || continue
        e2=$(grep -a 'PROBLEM' "$s" | grep -ac 'Errno 2\]')
        echo "  soak_$n: PROBLEM=$(grep -ac 'PROBLEM' "$s") errno2=$e2 STALL=$(grep -ac 'STALL' "$s")"
        grep -a 'STALL' "$s" | cut -c1-200 | sed 's/^/      /'
        grep -a 'PROBLEM' "$s" | grep -a 'Errno 2\]' | cut -c1-200 | sed 's/^/      /'
    done
    v=""
    for n in A B; do
        v="$v $n:$(grep -ao 'NCL_VERIFY_RC=[0-9]*' "$d/verify_$n.txt" 2>/dev/null | head -1 | cut -d= -f2)"
    done
    echo "  VERIFY_RC$v CHK_RC=$(grep -ao '^NCL_CHK_RC=[0-9]*' "$d/chk.txt" 2>/dev/null | cut -d= -f2)"
done
