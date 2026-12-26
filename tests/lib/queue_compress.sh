#!/bin/bash
# tests/lib/queue_compress.sh [--after-done] <label> -- after a lap queue's end, gzip the large text files in the run
# directories its own consoles name, losslessly (tools/compress_evidence.py: replaced by a verified .gz, never deleted).
#
# WHY.  /mxfs (the lab host's sda) carries every pool LUN, every guest root image and the evidence tree, and nothing
# bounded what the rig kept there (D-RIG-EVIDENCE-DISK-MXFS-AT-17G-FREE-NO-RETENTION-BOUND-STORM-LAPS-ABORT).  The census
# of 2026-11-25 (/mxfs/evidence/census_20261125.tsv, tools/evidence_census.py) found the evidence tree at 517 GiB, growing
# about 8.6 GiB a day, its largest producers per-lap text that no grader reads after the lap: net_partition_minority's
# load_<node>/ops.log (up to 0.9 GiB per node per lap), noino_reclaim's soak and kmsg files, board_* row directories.
# Such text compresses ~25:1.  tests/lap_queue.sh starts this at QUEUE DONE (LAPQ_COMPRESS_AT_DONE=0 is the control:
# nothing compressed, the old footprint).
#
# --after-done (how lap_queue.sh runs it, detached with no inherited descriptor, so the queue ends at once and its VM
# pool and hold are released for a chained queue): waits 130 s first, so every file the queue's last lap wrote is past
# the 2-minute floor below, then compresses as a host loader, under tests/lib/host_load_lock.sh exclusive (it reads and
# writes sda under every other lane's laps), with its hold and its timeout derived from the bytes it found: 30 s + twice
# what those bytes take at 186 MiB/s, the rate measured over 2026-11-25's slices of net_partition_minority (89.8 GiB in
# 483 s of holds).  A queue with nothing to compress takes no lock.
#
# WHAT IT TOUCHES.  The directories named as /mxfs/evidence/<...> in lapq_<label>_<n>.console whose own name is a run's:
# a UTC stamp (20261116T103505Z_...), run_<row>_..., or one carrying the queue's label; canonicalised, and only inside the
# evidence tree.  A shared parent (net_partition_minority, modules, tools) is never taken whole.  Inside them, files of
# LAPQ_COMPRESS_MIN_MB (default 20) or more whose first 64 KiB is text, not modified for 2 minutes in a directory born
# after the queue started (LAPQ_QUEUE_START, epoch; stat %W: one of its own laps', all ended), for 120 minutes (the
# tool's default) in an older one (another queue's run may still be written).  compress_evidence.py keeps the original
# when the file changed while it was being compressed (a writer /proc cannot see, such as a node over NFS).
# Consoles, logs and wait files at the top of /mxfs/evidence are not touched (every session greps them by name).
# Readers of a compressed file read its .gz (tests/pds_regrade.py, tests/rrc_lap_decompose.py, tests/bwc_ab_grade.py,
# tests/rrc_fit_pick.sh, tests/soak_stall_summary.sh).  At idle I/O priority.
# Prints 'QUEUE COMPRESS label=<l> dirs=<n> files=<n> before_mib=<n> after_mib=<n> ...'.
# LAPQ_EVIDENCE_DIR overrides /mxfs/evidence (selftests).  LAPQ_COMPRESS_WAIT_S overrides the 130 s wait (selftests).
set -u
AFTER=0
[ "${1:-}" = --after-done ] && { AFTER=1; shift; }
LABEL=${1:?usage: queue_compress.sh [--after-done] <label>}
cd "$(dirname "$0")/../.." || exit 2
EVD=$(readlink -f -- "${LAPQ_EVIDENCE_DIR:-/mxfs/evidence}")
MIN_MB=${LAPQ_COMPRESS_MIN_MB:-20}
RATE_MIBS=186

if [ "$AFTER" = 1 ]; then
    echo "QUEUE COMPRESS label=$LABEL started pid=$$ after QUEUE DONE: waits ${LAPQ_COMPRESS_WAIT_S:-130} s, then compresses under the host-load lock $(date -u +%FT%TZ)"
    sleep "${LAPQ_COMPRESS_WAIT_S:-130}"
    # the same label run again meanwhile: its consoles and directories are the new run's, not this one's to take
    last=$(grep -a '^QUEUE START label=' "$EVD/lapq_$LABEL.log" 2>/dev/null | tail -1 | awk '{print $NF}')
    last_s=$(date -d "$last" +%s 2>/dev/null || echo 0)
    if [ -n "${LAPQ_QUEUE_START:-}" ] && [ "$last_s" -gt $(( LAPQ_QUEUE_START + 1 )) ]; then
        echo "QUEUE COMPRESS label=$LABEL skipped: the label was run again ($last) after this queue started"
        exit 0
    fi
fi

# the run directories, each with its age floor (minutes)
dirs=() ages=()
declare -A seen=()
for con in "$EVD"/lapq_"$LABEL"_[0-9]*.console; do
    [ -f "$con" ] || continue
    while read -r p; do
        p=${p%/}
        while [ -n "$p" ] && [ "$p" != "$EVD" ] && [ ! -d "$p" ]; do p=${p%/*}; done
        [ -d "$p" ] || continue
        p=$(readlink -f -- "$p") || continue
        case $p in "$EVD"/*) ;; *) continue ;; esac
        b=${p##*/}
        case $b in
            # the label as a whole word of the name (cq1 is not cq10's)
            [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z*|run_*|"$LABEL"|"$LABEL"[_.-]*|*[_.-]"$LABEL"|*[_.-]"$LABEL"[_.-]*) ;;
            *) continue ;;
        esac
        [ -n "${seen[$p]:-}" ] && continue
        seen[$p]=1
        age=120
        born=$(stat -c %W -- "$p" 2>/dev/null)
        [ -n "${LAPQ_QUEUE_START:-}" ] && [ "${born:-0}" -gt 0 ] && [ "$born" -ge "$LAPQ_QUEUE_START" ] && age=2
        dirs+=("$p") ages+=("$age")
    done < <(grep -ao "$EVD/[A-Za-z0-9_./=:+-]*" "$con" | sort -u)
done

# what there is to compress, from the tool's own selection (--dry-run prints '<bytes> <path>' per candidate).  The scan
# stats a queue's few hundred to few thousand files and reads 64 KiB of each large one: about 2 s; bounded at 30 s.
SCAN_S=30
scan_bytes() {
    local i want=0 sz path
    for i in "${!dirs[@]}"; do
        while read -r sz path; do
            [[ $sz =~ ^[0-9]+$ ]] && want=$((want + sz))
        done < <(timeout "$SCAN_S" ionice -c3 nice -n19 python3 tools/compress_evidence.py --dry-run --min-mb "$MIN_MB" \
                     --min-age-min "${ages[$i]}" "${dirs[$i]}" 2>/dev/null | tail -n +2)
    done
    echo "$want"
}
bound_of() { echo $(( 30 + 2 * $1 / (RATE_MIBS * 1048576) )); }

compress_all() {  # the work, with its own deadline from what it finds now (after any lock wait)
    local before=0 after=0 files=0 failed=0 i out line want bound deadline left
    want=$(scan_bytes)
    bound=$(bound_of "$want")
    deadline=$(( $(date +%s) + bound ))
    for i in "${!dirs[@]}"; do
        left=$(( deadline - $(date +%s) ))
        if [ "$left" -le 0 ]; then
            echo "QUEUE COMPRESS label=$LABEL FAIL: past its bound of ${bound}s before ${dirs[$i]} (a timeout is a failure)"
            failed=$((failed + 1))
            continue
        fi
        out=$(timeout "$left" ionice -c3 nice -n19 python3 tools/compress_evidence.py --jobs 2 --min-mb "$MIN_MB" \
                  --min-age-min "${ages[$i]}" "${dirs[$i]}" 2>&1)
        rc=$?
        [ "$rc" = 124 ] && { echo "QUEUE COMPRESS label=$LABEL FAIL: ${dirs[$i]} timed out inside the bound of ${bound}s"; failed=$((failed + 1)); }
        # compress_evidence.py prints '<bytes> <path>: OK <gz bytes> bytes' per file it replaced
        while read -r line; do
            if [[ $line =~ ^([0-9]+)\ .*:\ OK\ ([0-9]+)\ bytes$ ]]; then
                files=$((files + 1))
                before=$((before + BASH_REMATCH[1]))
                after=$((after + BASH_REMATCH[2]))
            elif [[ $line =~ ^[0-9]+\ .*:\ FAIL ]]; then
                failed=$((failed + 1))
            fi
        done <<< "$out"
    done
    echo "QUEUE COMPRESS label=$LABEL dirs=${#dirs[@]} files=$files failed=$failed before_mib=$(( before / 1048576 )) after_mib=$(( after / 1048576 )) min_mb=$MIN_MB bound=${bound}s"
}
# the work runs in a second invocation of this script (QC_WORK=1): after a queue, under the host-load lock exclusive;
# called by hand (no --after-done) it takes no lock: the caller holds what it needs
if [ "${QC_WORK:-0}" = 1 ]; then
    compress_all
    exit 0
fi
want=$(scan_bytes)
if [ "$want" = 0 ]; then
    echo "QUEUE COMPRESS label=$LABEL dirs=${#dirs[@]} files=0 before_mib=0 after_mib=0 min_mb=$MIN_MB (nothing to compress)"
    exit 0
fi
hold=$(( $(bound_of "$want") + SCAN_S ))
if [ "$AFTER" = 1 ]; then
    # nothing of the queue's lock state may come along: its last lap's wait cap (often 0) would refuse this request at
    # once, and its lap identity is not this loader's.  The lock's own cap is computed at the request.
    QC_WORK=1 HOSTLOAD_LOCK_HOLD_S=$hold env -u HOSTLOAD_LOCK_HELD -u HOSTLOAD_LOCK_SELF -u HOSTLOAD_LOCK_MAX_WAIT_S \
        -u MXFS_LAPQ_LABEL -u MXFS_LAPQ_LAP tests/lib/host_load_lock.sh with exclusive "queue_compress_$LABEL" "$0" "$LABEL"
else
    QC_WORK=1 "$0" "$LABEL"
fi
rc=$?
[ "$rc" = 0 ] || echo "QUEUE COMPRESS label=$LABEL FAIL rc=$rc$([ "$rc" = 75 ] && echo ' (the host-load lock was not granted: nothing compressed)')"
exit "$rc"
