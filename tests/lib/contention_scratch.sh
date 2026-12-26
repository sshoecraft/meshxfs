# tests/lib/contention_scratch.sh -- sourced by the harnesses that put a host-side fio load on a scratch file in
# /mxfs/contention (tests/with_host_load.sh's HOSTLOAD_SHAPE, tests/net_partition_minority_lap.sh's CONTENTION).
#
# contention_extent_g <jobs>
#     The GiB the scratch file reaches.  Both harnesses run fio --size=16G --numjobs=<jobs> --offset_increment=4G: each
#     job writes its own 16 GiB region starting 4 GiB after the previous job's, so the file extends to
#     (jobs-1)*4 + 16 GiB, not 16.  The fitted storm 32:1024:1024:write:450 makes a 140 GiB file: the file lapq_cq1's f3
#     left behind on 2026-11-23 was exactly 150323855360 bytes.  Its space tests had budgeted 16 GiB.
#
# contention_reap <by> <log>
#     Removes scratch files in /mxfs/contention that a dead run left, and logs each one to <log>.  A file goes only
#     when its writer is proven gone:
#       hostload_<label>_<pid>.dat (tests/with_host_load.sh): <pid> is the run that made it; it must not exist.
#       npm_<stamp>.dat (tests/net_partition_minority_lap.sh): its name carries no pid; it must be unwritten for 300 s.
#     and no process may hold the file open (every /proc/<pid>/fd link is read once, with one ls; a symlink read takes
#     no mmap_lock, unlike /proc/<pid>/cmdline).  A file still held 3 s after the first look (time for a
#     tests/lib/contention_guard.sh guard to see its owner gone and clean up) is held either by a fio nothing guards,
#     the orphan of 2026-11-23, or by something else:
#       holders that are all fio, of a hostload_ file whose run is gone: stopped (TERM, then KILL after 5 s), then the
#         file is removed; logged 'REAPED ... holders_stopped=<pids>'
#       anything else: the file is left and logged 'REAP-SKIPPED ... held_by=<pid>:<comm>,...'
#     HOSTLOAD_REAP_SCRATCH=0 is the control: nothing is looked at or removed.
#     Bounds: one ls of /proc/*/fd per pass (two when a file is held), at most 5 s for a stopped fio.

contention_extent_g() { echo $(( ($1 - 1) * 4 + 16 )); }

# contention_live_scratch_g
#     Whole GiB (rounded down) the scratch files of RUNNING loads occupy now (a file some process holds open).  A shaped
#     load holds the host-load lock exclusive, so a run that will wait for that lock meets none of them once granted:
#     the free-space test made before the lock request credits them back (a run refused for another lane's 140 GiB
#     storm scratch would otherwise skip laps that would have fitted).  The test after the grant credits nothing.
#     Only a hostload_<label>_<pid>.dat whose run <pid> is alive counts (that run holds the exclusive lock and removes
#     its file at its end): an npm_ file (its lap need not hold the lock) and a file the reaper left REAP-SKIPPED (its
#     writer gone) would not go away when this run is granted.
contention_live_scratch_g() {
    local f b=0 s p
    for f in /mxfs/contention/hostload_*.dat; do
        [ -f "$f" ] || continue
        p=${f##*_}; p=${p%.dat}
        case $p in ''|*[!0-9]*) continue ;; esac
        [ -e "/proc/$p" ] || continue
        [ -n "$(contention_holders "$f")" ] || continue
        s=$(stat -c '%b %B' -- "$f" 2>/dev/null) || continue
        b=$(( b + ${s% *} * ${s#* } ))
    done
    echo $(( b / 1073741824 ))
}

contention_holders() {  # <file>: '<pid>:<comm>' for every process holding <file> open, space-separated
    local f=$1
    ls -l /proc/[0-9]*/fd 2>/dev/null | awk -v f="$f" '
        /^\/proc\/[0-9]+\/fd:$/ { split($0, a, "/"); pid = a[3]; next }
        $NF == f && $(NF-1) == "->" { held[pid] = 1 }
        END { for (p in held) print p }' |
    while read -r p; do echo "$p:$(cat "/proc/$p/comm" 2>/dev/null || echo gone)"; done | tr '\n' ' '
}

contention_reap() {
    local by=$1 log=$2 f base p held h hp hc allfio now mt stopped i
    [ "${HOSTLOAD_REAP_SCRATCH:-1}" = 0 ] && return 0
    now=$(date +%s)
    for f in /mxfs/contention/hostload_*.dat /mxfs/contention/npm_*.dat; do
        [ -f "$f" ] || continue
        base=${f##*/}
        p=""
        case $base in
            hostload_*)
                p=${base##*_}; p=${p%.dat}
                case $p in ''|*[!0-9]*) continue ;; esac
                [ "$p" = "$$" ] && continue
                [ -e "/proc/$p" ] && continue ;;
            npm_*)
                mt=$(stat -c %Y -- "$f" 2>/dev/null) || continue
                [ $(( now - mt )) -ge 300 ] || continue ;;
        esac
        held=$(contention_holders "$f")
        if [ -n "$held" ]; then
            sleep 3
            held=$(contention_holders "$f")
        fi
        stopped=""
        if [ -n "$held" ]; then
            allfio=1
            for h in $held; do [ "${h#*:}" = fio ] || allfio=0; done
            if [ -z "$p" ] || [ "$allfio" = 0 ]; then
                echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) REAP-SKIPPED file=$f writer_pid=${p:-unknown} held_by=$(echo $held | tr ' ' ',') by=$by" >> "$log"
                continue
            fi
            for h in $held; do hp=${h%%:*}; kill -TERM "$hp" 2>/dev/null; stopped="$stopped${stopped:+,}$hp"; done
            for i in 1 2 3 4 5; do
                held=$(contention_holders "$f")
                [ -z "$held" ] && break
                sleep 1
            done
            # KILL only what still holds this file and is still fio: a pid let go of in those 5 s may be reused
            for h in $(contention_holders "$f"); do
                [ "${h#*:}" = fio ] && kill -KILL "${h%%:*}" 2>/dev/null
            done
        fi
        rm -f -- "$f" &&
            echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) REAPED file=$f writer_pid=${p:-unknown} (gone)${stopped:+ holders_stopped=$stopped} by=$by" >> "$log"
    done
}
