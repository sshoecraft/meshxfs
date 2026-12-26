#!/bin/bash
# tests/crash_audit_purge_grade.sh <board-dir> [<kept-kmsg-dir>] -- the counts one crash_audit lap is graded on for
# D-4TCP4K-ROOT-PARKED-AFTER-CRASH-AUDIT-UMOUNT-HUNG-90S: did the elected replayer's recovery completion purge the dead
# identity's ledger records and publish, or did it refuse (and how often, and did the wait end).
#
# WHY.  The row's own verdict says only that the oracle failed; the record's cause shows in the replayer's kernel log
# (P-TAUTH-COMPLETE-LEDGER-PURGEFAIL, P-TAUTH-TICKET-MISCOMPARE, P163-RECOVERY-COMPLETE, P234-COMPLETE-RETRY/DEADLINE)
# and in every survivor's (P240-QUAR-PARK, shutdowns).  This prints those counts, raw, for one lap, so a C/F A/B is
# graded on the same numbers in every lap.  It decides nothing.
#
# <board-dir>: /mxfs/evidence/board_<run>_crash_audit (oracle.log, umount_<node>.txt, chk_<node>.txt).
# <kept-kmsg-dir>: tests/node_kmsg_keep.sh's output for the lap (dmesg_<node>.txt, stream_<node>.txt.gz); the
#   stream holds every line since the prep, the ring only its tail, so the stream is read where it exists.
# Reads files only; touches no node.
set -u
B=${1:?usage: $0 <board-dir> [<kept-kmsg-dir>]}
K=${2:-}
[ -d "$B" ] || { echo "ABORT: no board dir $B"; exit 2; }

oline=$(grep -a '^RESULT:' "$B/oracle.log" 2>/dev/null | tail -1 | cut -c1-240)
echo "ORACLE ${oline:-<no RESULT line>}"
ev=$(printf '%s' "$oline" | grep -ao 'evidence=[^ ]*' | cut -d= -f2)
[ -z "$ev" ] && ev=$(grep -ao '/mxfs/evidence/[0-9TZ]*_tcpdr_ca_[^ ]*' "$B/oracle.log" 2>/dev/null | head -1)
ev=${ev%/}

count() {  # <file> <pattern> -- a count, or '-' when the file is absent
    local f=$1 p=$2
    if [ ! -s "$f" ]; then echo -; return; fi
    case "$f" in
        *.gz) zcat "$f" 2>/dev/null | grep -ac -- "$p" ;;
        *)    grep -ac -- "$p" "$f" ;;
    esac
}
PATS='P-TAUTH-COMPLETE-LEDGER-PURGEFAIL P-TAUTH-TICKET-MISCOMPARE P-TAUTH-PURGE-COMMIT-REFUSE P163-RECOVERY-COMPLETE P234-COMPLETE-RETRY P234-COMPLETE-DEADLINE WITHDRAWING P240-QUAR-PARK BUG: Oops Shutting.down.filesystem MX-DOUBLEGRANT P-TAUTH-DOUBLE-GRANT'

if [ -n "$ev" ] && [ -d "$ev" ]; then
    echo "ORACLE_EVIDENCE $ev"
    line="W(oracle dmesg_test1.txt)"
    for p in $PATS; do line="$line $p=$(count "$ev/dmesg_test1.txt" "$p")"; done
    echo "$line"
fi

if [ -n "$K" ] && [ -d "$K" ]; then
    for f in "$K"/dmesg_*.txt; do
        [ -e "$f" ] || continue
        n=${f##*/dmesg_}; n=${n%.txt}
        src="$K/stream_$n.txt.gz"; [ -s "$src" ] || src=$f
        line="NODE $n src=${src##*/}"
        for p in $PATS; do line="$line $p=$(count "$src" "$p")"; done
        echo "$line"
    done
    # the replayer's wait, timed from its own log: the first purge failure, the deadline verdict, and the
    # retries' announced next delays
    for f in "$K"/stream_*.txt.gz "$K"/dmesg_*.txt; do
        [ -s "$f" ] || continue
        case "$f" in *.gz) cat_=zcat ;; *) cat_=cat ;; esac
        first=$($cat_ "$f" 2>/dev/null | grep -a -m1 'P-TAUTH-COMPLETE-LEDGER-PURGEFAIL' | grep -ao '^\[ *[0-9.]*\]' | tr -d '[] ')
        [ -n "$first" ] || continue
        dl=$($cat_ "$f" 2>/dev/null | grep -a -m1 'P234-COMPLETE-DEADLINE' | grep -ao '^\[ *[0-9.]*\]' | tr -d '[] ')
        nexts=$($cat_ "$f" 2>/dev/null | grep -a 'P234-COMPLETE-RETRY' | grep -ao 'site=[a-z-]* rc=-*[0-9]* reread_rc=-*[0-9]* attempt=[0-9]* next_ms=[0-9]*' | head -12 | tr '\n' ';')
        echo "WAIT ${f##*/} first_purgefail=${first}s deadline=${dl:-none}s retries=[${nexts}]"
    done
fi

for f in "$B"/umount_*.txt; do
    [ -e "$f" ] || continue
    n=${f##*/umount_}; n=${n%.txt}
    echo "UMOUNT $n $(grep -a '^UMOUNT_RC=' "$f" | head -1)"
done
for f in "$B"/chk_*.out; do
    [ -e "$f" ] || continue
    echo "CHK ${f##*/} errs=$(grep -ciE 'error|corrupt|bad magic|inconsistent' "$f") $(grep -a 'Chunk/free-space aliasing' "$f" | head -1 | sed 's/^ *//;s/ \+/ /g')"
done
exit 0
