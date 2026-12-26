#!/bin/bash
# tests/slife_zero_proof_check.sh <label> <prefill|poison> -- the first mount's log-slice zero, checked from outside
# the module that wrote it (D-FIRST-MOUNT-SLICE-ZERO-SERIAL-FUA-TAKES-16S-UNDER-TARGET-LOAD-PREP-OVERRAN).
#
# A line of a '#@pool' lap queue on a 512-byte-sector configuration (2/disk/caw/direct), right after a forced prep
# whose MXFS_EXTRA_MODARGS armed the test injector (dlm/bootstrap.c, mxfs_slife_claim_init):
#
#   prefill  the prep loaded slife_dbg_prefill=1: each node's first mount wrote its slice payload with 0xa5 and then
#            zeroed it (FUA writes, flush, read-back).  For every node this reads, from the node's kernel log, its
#            P-SLIFE-DBG-PREFILL (rc=0), its P-SLIFE-ZEROING (slice, payload_off, len) and P-SLIFE-READY, then reads
#            that payload byte range from the LUN's HOST IMAGE (tools/lun_pool.sh lookup, plain reads through the
#            host page cache, which is where the target's writes are) and counts every non-zero byte.  The offset
#            base is proved, not assumed: the slice's lifecycle record at slife_offset + slice x 512 in the same
#            image (slife_offset from tools/chk_mxfs -v's first lines on the image) must carry the record magic
#            'SLFE', else ABORT.  The payload is the node's log once it is READY, and a mounted node writes log
#            records into it (lapq_slz1: 285 non-zero bytes at the first payload byte of the node that had worked
#            on the mount), so 'all zero' is not the test: the prefill wrote whole 64 KiB chunks of 0xa5, and any
#            sector the zero missed is still a whole 512-byte sector of 0xa5, which a log record never is.  PASS:
#            every node prefilled (rc=0) and READY, and no 512-byte sector of its payload in the image is all 0xa5;
#            the count of non-zero sectors and the first one's leading bytes (fe ed ba be: an XFS log record) are
#            printed beside it.
#   poison   the prep loaded slife_dbg_readback_poison=1 (one-shot): the first mount's read-back saw one non-zero
#            byte.  PASS: a node's kernel log has 'P-SLIFE-ZERO-READBACK ... poison=1' (the mount refused, the record
#            left ZEROING) and its slife_readback_refused_n reads >= 1 where the module is still loaded.  The queue's
#            next line, a forced prep with no injector, must then succeed: the next claim zeroes the slice again.
#   phases   no injector: each node's P-SLIFE-ZERO-PHASES line (write_ms, flush_ms, read_ms, threads) printed, for
#            the quiet timing pairs; PASS when at least one node logged it.
#
# Prints SZP_NODE / SZP_IMAGE lines and one RESULT: PASS|FAIL|ABORT.  Exit 0 PASS, 1 FAIL, 2 ABORT.
# Bound (derived): two nodes' kernel-log reads 2 x 20 s; the image's super lines (chk_mxfs, head) 30 s; reading two
# 64 MiB payloads from the host page cache ~2 s; 90 s for the line.
set -u
LABEL=${1:?usage: tests/slife_zero_proof_check.sh <label> <prefill|poison>}
MODE=${2:?mode}
case $MODE in prefill|poison|phases) ;; *) echo "RESULT: ABORT label=$LABEL mode=$MODE (prefill|poison|phases)"; exit 2 ;; esac
cd "$(dirname "$0")/.." || exit 2
. tools/mxfs_lab.sh
SSH=tools/mxfs_sshpass.sh
NODES=$(echo "${MXFS_NODE_LIST:?MXFS_NODE_LIST (a #@pool queue sets it)}" | tr ',' ' ')
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_slifeproof_$LABEL
mkdir -p "$OUT"
on() { timeout "$3" "$SSH" "$(lab_addr "$1")" "$2" < /dev/null 2>/dev/null | grep -avE '^Warning:|^Unauthorized|^If you|^$'; }
echo "=== slife_zero_proof_check label=$LABEL mode=$MODE nodes=[$NODES] out=$OUT $(date -u +%FT%TZ) ==="

for n in $NODES; do
    on "$n" "dmesg | grep -a -E 'P-SLIFE-|P-SLIFE-ZERO'; echo REFUSED_N=\$(cat /sys/module/mxfs/parameters/slife_readback_refused_n 2>/dev/null || echo none)" 20 > "$OUT/kmsg_$n.txt"
done

if [ "$MODE" = phases ]; then
    # the quiet-host timing pairs: each node's zero phases as the prep left them, nothing judged
    np=0
    for n in $NODES; do
        ph=$(grep -a 'P-SLIFE-ZERO-PHASES' "$OUT/kmsg_$n.txt" | tail -1 | grep -o 'slice=.*threads=[0-9]*')
        echo "SZP_NODE node=$n ${ph:-no P-SLIFE-ZERO-PHASES line}"
        [ -n "$ph" ] && np=$((np + 1))
    done
    [ "$np" -ge 1 ] && { echo "RESULT: PASS label=$LABEL mode=phases nodes_with_phases=$np evidence=$OUT"; exit 0; }
    echo "RESULT: FAIL label=$LABEL mode=phases no node logged its zero phases evidence=$OUT"; exit 1
fi

if [ "$MODE" = poison ]; then
    hit=""; refused=""
    for n in $NODES; do
        p=$(grep -a 'P-SLIFE-ZERO-READBACK' "$OUT/kmsg_$n.txt" | grep -a -c 'poison=1')
        r=$(sed -n 's/^REFUSED_N=//p' "$OUT/kmsg_$n.txt" | tail -1)
        echo "SZP_NODE node=$n readback_poison_lines=$p refused_n=${r:-unread}"
        [ "$p" -ge 1 ] && hit="$hit $n"
        case ${r:-none} in ''|none) ;; *) [ "$r" -ge 1 ] && refused="$refused $n" ;; esac
    done
    if [ -n "$hit" ]; then
        echo "RESULT: PASS label=$LABEL mode=poison refused_on=[${hit# }] counted_on=[${refused# }] evidence=$OUT"; exit 0
    fi
    echo "RESULT: FAIL label=$LABEL mode=poison no node logged a poisoned read-back refusal evidence=$OUT"; exit 1
fi

line=$(timeout 20 tools/lun_pool.sh lookup --nodes "$(echo "$NODES" | tr ' ' ',')" 2>/dev/null)
IMG=$(sed -n 's/.* img=\([^ ]*\).*/\1/p' <<<"$line")
[ -n "$IMG" ] && [ -r "$IMG" ] || { echo "RESULT: ABORT label=$LABEL stage=image no readable host image for [$NODES]: [$line] evidence=$OUT"; exit 2; }
SLIFE_OFF=$(timeout 30 tools/chk_mxfs -v "$IMG" 2>/dev/null | head -60 | sed -n 's/.*slife_offset=\([0-9]*\).*/\1/p' | head -1)
[ -n "$SLIFE_OFF" ] || { echo "RESULT: ABORT label=$LABEL stage=super chk_mxfs printed no slife_offset for $IMG evidence=$OUT"; exit 2; }
echo "SZP_IMAGE img=$IMG slife_offset=$SLIFE_OFF"

bad=0; nn=0
for n in $NODES; do
    nn=$((nn + 1))
    k="$OUT/kmsg_$n.txt"
    pre=$(grep -a 'P-SLIFE-DBG-PREFILL' "$k" | tail -1 | sed -n 's/.* rc=\(-\{0,1\}[0-9]*\).*/\1/p')
    zl=$(grep -a 'P-SLIFE-ZEROING' "$k" | tail -1)
    s=$(sed -n 's/.*P-SLIFE-ZEROING slice=\([0-9]*\).*/\1/p' <<<"$zl")
    po=$(sed -n 's/.* payload_off=\([0-9]*\).*/\1/p' <<<"$zl")
    pl=$(sed -n 's/.* len=\([0-9]*\).*/\1/p' <<<"$zl")
    rdy=$(grep -a -c "P-SLIFE-READY slice=${s:-x} " "$k")
    ph=$(grep -a 'P-SLIFE-ZERO-PHASES' "$k" | tail -1 | grep -o 'threads=[0-9]*')
    if [ -z "$s" ] || [ -z "$po" ] || [ -z "$pl" ]; then
        echo "SZP_NODE node=$n no P-SLIFE-ZEROING line (prefill=${pre:-none}): this node's zero was not seen"
        bad=$((bad + 1)); continue
    fi
    res=$(python3 - "$IMG" "$SLIFE_OFF" "$s" "$po" "$pl" <<'EOF'
import sys
img, soff, s, po, pl = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5])
A5 = b'\xa5' * 512
with open(img, 'rb') as f:
    f.seek(soff + s * 512)
    rec = f.read(4)
    f.seek(po)
    a5 = 0; nzs = 0; first = -1; fmagic = '-'; left = pl; at = po
    while left > 0:
        b = f.read(min(left, 1 << 20))
        if not b:
            break
        for i in range(0, len(b), 512):
            sec = b[i:i + 512]
            if sec == A5:
                a5 += 1
            if sec.count(0) != len(sec):
                nzs += 1
                if first < 0:
                    first = at + i
                    fmagic = sec[:4].hex()
        at += len(b); left -= len(b)
print("magic=%s a5_sectors=%d nonzero_sectors=%d first_nonzero=%d first_magic=%s read=%d"
      % (rec.hex(), a5, nzs, first, fmagic, pl - left))
EOF
)
    echo "SZP_NODE node=$n slice=$s payload_off=$po len=$pl prefill_rc=${pre:-none} ready=$rdy ${ph:-threads=?} $res"
    case $res in
        magic=534c4645*) ;;
        *) echo "RESULT: ABORT label=$LABEL stage=base the lifecycle record at slife_offset+slice*512 does not carry SLFE, so the offset base is not proved: $res evidence=$OUT"; exit 2 ;;
    esac
    [ "${pre:-x}" = 0 ] && [ "$rdy" -ge 1 ] && [[ $res == *" a5_sectors=0 "* ]] && [[ $res == *" read=$pl" ]] || bad=$((bad + 1))
done
if [ "$bad" = 0 ] && [ "$nn" -ge 1 ]; then
    echo "RESULT: PASS label=$LABEL mode=prefill nodes=$nn every slice prefilled with 0xa5 and READY, and no 512-byte sector of 0xa5 left in its payload in the host image evidence=$OUT"; exit 0
fi
echo "RESULT: FAIL label=$LABEL mode=prefill nodes=$nn bad=$bad evidence=$OUT"; exit 1
