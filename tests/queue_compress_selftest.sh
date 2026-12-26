#!/bin/bash
# tests/queue_compress_selftest.sh -- tests/lap_queue.sh's QUEUE DONE compression (tests/lib/queue_compress.sh) and
# tools/compress_evidence.py's guard against a file still being written, off the rig.
#
# WHY.  The rig's evidence tree had no bound (D-RIG-EVIDENCE-DISK-MXFS-AT-17G-FREE-NO-RETENTION-BOUND-STORM-LAPS-ABORT);
# its largest producers are per-lap text files in run directories (net_partition_minority's per-node ops.log, noino
# soak and kmsg files).  lap_queue.sh compresses a queue's own run directories' large text after QUEUE DONE;
# LAPQ_COMPRESS_AT_DONE=0 is the control.  What this proves, and why each matters:
#   - the last lap's files are compressed too (the first version's 2-minute floor, applied at QUEUE DONE, skipped every
#     file the last lap wrote: a one-lap queue's were never compressed);
#   - the compressor is DETACHED and holds none of the queue's descriptors (the VM pool and host-load locks are flocks
#     on open descriptors: a compressor inheriting them kept a chained queue's pool take refused), and the queue itself
#     ends at once;
#   - a fresh file in a directory older than the queue is left alone (another queue's run may still be written there);
#   - a file that changes while it is being compressed keeps its original (a writer /proc cannot see, such as a node
#     over NFS, would otherwise lose what it wrote after the copy).
#
# Runs the real lap_queue.sh on a private evidence directory under /mxfs/evidence (ext4: stat %W birth times) and a
# private host-load lock.  Each lap writes a run directory '<stamp>_qcst<arm>_<lap>/ops.log' (LAPQ_COMPRESS_MIN_MB=1, a
# 2 MiB text file) and names it in its console.  A directory made BEFORE the queue starts, written just before it and
# named by lap 1, stands for another queue's run.  Arms:
#   on        default (LAPQ_COMPRESS_WAIT_S=125, so the laps' files pass the 2-minute floor, as the default 130 s does):
#             the queue returns within 30 s; the compressor's 'started pid=' process holds no descriptor beyond stdio and
#             its own script; then both laps' ops.log are replaced by a .gz equal to what the lap wrote (zcat | cmp), the
#             older directory's file is left, and 'QUEUE COMPRESS ... files=2 failed=0' is in the queue log
#   control   LAPQ_COMPRESS_AT_DONE=0: every file left plain (the old footprint), no QUEUE COMPRESS line
#   changing  compress_evidence.py --min-age-min 0 on a 64 MiB text file a background writer appends to: 'FAIL the file
#             changed while it was being compressed', the original kept, no .gz and no .gz.tmp left
# Prints each check and the footprint (du -k of the run directories) per arm; 'RESULT: PASS|FAIL queue_compress_selftest'.
# BUDGET: two queues of two laps (each lap < 1 s plus the queue's per-lap census ~1 s), the on arm's 125 s wait plus
# compressing 2 x 2 MiB (< 5 s), the changing arm < 10 s: ~160 s.  Every wait is bounded from those numbers.
set -u
cd "$(dirname "$0")/.." || exit 2
mktext() {  # <file>: 2 MiB of text
    mkdir -p "$(dirname "$1")"
    awk 'BEGIN { for (i = 0; i < 32768; i++) printf "%08d ops line of the queue_compress selftest .........................\n", i }' > "$1"
}
# 'lap <run dir> [older run dir]': one queue lap (the queue lines call this script back)
if [ "${1:-}" = lap ]; then
    mktext "$2/ops.log" || exit 1
    echo "run dir: $2/ops.log"
    [ -n "${3:-}" ] && echo "older run dir: $3/ops.log"
    exit 0
fi
ROOT=$(mktemp -d /mxfs/evidence/queue_compress_selftest.XXXXXX) || exit 2
unset HOSTLOAD_LOCK HOSTLOAD_LOCK_HELD HOSTLOAD_LOCK_SELF LAPQ_COMPRESS_AT_DONE LAPQ_SKIP_FAILED_PRECOND MXFS_LAPQ_LABEL MXFS_LAPQ_LAP
fails=0
ok() { if [ "$2" = "$3" ]; then echo "  PASS $1 ($2)"; else echo "  FAIL $1 got=$2 want=$3"; fails=$((fails + 1)); fi; }
WAIT_S=125
for a in on control; do
    echo "=== $a"
    ev=$ROOT/$a; mkdir -p "$ev"
    old=$ev/20261101T000000Z_qcst${a}_older
    mktext "$old/ops.log"          # born before the queue, written just before it: another queue's run, still live
    sleep 1
    q=$ev/q.queue
    st=$(date -u +%Y%m%dT%H%M%SZ)
    {
        echo "# queue_compress selftest arm $a"
        echo "30 tests/queue_compress_selftest.sh lap $ev/${st}_qcst${a}_1 $old"
        echo "30 tests/queue_compress_selftest.sh lap $ev/${st}_qcst${a}_2"
    } > "$q"
    ctl=""; [ "$a" = control ] && ctl="LAPQ_COMPRESS_AT_DONE=0"
    if [ "$a" = on ]; then
        # another lane's shared holder still on the lock when the compressor asks (10 s past its wait), and the queue's
        # environment carrying a wait cap of 0, as a queue's last lap leaves it: the compressor must wait, not refuse
        HOSTLOAD_LOCK_BASE="$ev/lock" HOSTLOAD_LOCK_HOLD_S=$((WAIT_S + 40)) \
            tests/lib/host_load_lock.sh with shared selftest_other_lane sleep $((WAIT_S + 15)) > "$ev/other_lane.out" 2>&1 &
        sleep 1
    fi
    t0=$(date +%s)
    env $ctl LAPQ_EVIDENCE_DIR="$ev" LAPQ_COMPRESS_MIN_MB=1 LAPQ_COMPRESS_WAIT_S=$WAIT_S HOSTLOAD_LOCK_BASE="$ev/lock" \
        HOSTLOAD_LOCK_MAX_WAIT_S=0 timeout 60 tests/lap_queue.sh "qcst$a" "$q" < /dev/null > "$ev/qout" 2>&1
    qwall=$(( $(date +%s) - t0 ))
    log=$ev/lapq_qcst$a.log
    mapfile -t runs < <(grep -aho "^run dir: [^ ]*" "$ev"/lapq_qcst${a}_[0-9]*.console | awk '{print $3}' | sed 's#/ops.log$##')
    ok "$a: two laps named their run dirs" "${#runs[@]}" 2
    if [ "$a" = on ]; then
        ok "on: the queue returned within 30 s (compression detached)" "$(( qwall <= 30 ))" 1
        cpid=$(grep -ao 'QUEUE COMPRESS label=qcston started pid=[0-9]*' "$log" | head -1 | grep -o '[0-9]*$')
        extra=none
        if [ -n "$cpid" ] && [ -d "/proc/$cpid" ]; then
            extra=$(for fdp in /proc/$cpid/fd/*; do
                        fd=${fdp##*/}; [ "$fd" -gt 2 ] || continue
                        case $(readlink "$fdp") in */tests/lib/queue_compress.sh) ;; *) echo "$fd" ;; esac
                    done | tr '\n' ',')
            extra=${extra:-none}
        else
            extra="no_compressor_pid($cpid)"
        fi
        ok "on: the detached compressor holds no inherited descriptor" "$extra" none
        for t in $(seq 1 $(( (WAIT_S + 45) * 2 ))); do
            grep -aq 'QUEUE COMPRESS label=qcston dirs=' "$log" && break
            sleep 0.5
        done
    fi
    plain=0; gz=0; same=0
    for d in "${runs[@]}"; do
        [ -f "$d/ops.log" ] && plain=$((plain + 1))
        if [ -f "$d/ops.log.gz" ]; then
            gz=$((gz + 1))
            mktext "$ROOT/expect.txt"
            zcat "$d/ops.log.gz" | cmp -s - "$ROOT/expect.txt" && same=$((same + 1))
        fi
    done
    echo "  footprint: $(du -sk "${runs[@]}" | awk '{s += $1} END {print s}') KiB in the queue's run dirs ($(grep -a 'QUEUE COMPRESS label=qcst[a-z]* dirs=' "$log" | tail -1))"
    if [ "$a" = on ]; then
        ok "on: both laps' ops.log compressed (the last lap's included)" "$gz" 2
        ok "on: no plain ops.log left" "$plain" 0
        ok "on: the .gz holds what the lap wrote" "$same" 2
        ok "on: the older run dir's fresh file left alone" "$([ -f "$old/ops.log" ] && [ ! -e "$old/ops.log.gz" ] && echo 1 || echo 0)" 1
        ok "on: QUEUE COMPRESS files=2 failed=0" "$(grep -ac 'QUEUE COMPRESS label=qcston .* files=2 failed=0 ' "$log")" 1
        ok "on: it waited for the other lane's hold (an inherited wait cap of 0 did not refuse it)" \
            "$(grep -ac 'HOSTLOAD-LOCK exclusive granted to \[queue_compress_qcston\]' "$log")" 1
        wait 2>/dev/null
    else
        ok "control: both laps' ops.log left plain" "$plain" 2
        ok "control: no .gz" "$gz" 0
        ok "control: no QUEUE COMPRESS line" "$(grep -ac 'QUEUE COMPRESS' "$log")" 0
    fi
done

echo "=== changing"
cd_dir=$ROOT/changing/20261125T000000Z_qcstchg
mkdir -p "$cd_dir"
awk 'BEGIN { for (i = 0; i < 1048576; i++) printf "%08d a line a writer is still appending to ........................\n", i }' > "$cd_dir/ops.log"
( end=$(( $(date +%s) + 20 )); while [ "$(date +%s)" -lt "$end" ]; do echo "late line $(date +%s.%N)" >> "$cd_dir/ops.log"; sleep 0.05; done ) &
wpid=$!
sleep 0.5
out=$(timeout 60 python3 tools/compress_evidence.py --min-mb 1 --min-age-min 0 --jobs 1 "$cd_dir" 2>&1)
kill "$wpid" 2>/dev/null; wait "$wpid" 2>/dev/null
echo "$out" | sed 's/^/  | /' | head -4
ok "changing: refused as changed" "$(echo "$out" | grep -c 'FAIL the file changed while it was being compressed')" 1
ok "changing: the original kept" "$([ -f "$cd_dir/ops.log" ] && echo 1 || echo 0)" 1
ok "changing: no .gz and no .gz.tmp left" "$(ls "$cd_dir" | grep -c '\.gz')" 0

echo "evidence: $ROOT"
if [ "$fails" = 0 ]; then echo "RESULT: PASS queue_compress_selftest"; exit 0; fi
echo "RESULT: FAIL queue_compress_selftest fails=$fails"; exit 1
