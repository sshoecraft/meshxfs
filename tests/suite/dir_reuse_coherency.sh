#!/bin/bash
# dir_reuse_coherency — concurrent same-directory create coherency under
# inode/daddr REUSE churn, with a LEAF-HASH-index integrity check.
#
# This is the harsher sibling of crash_consistency.  crash_consistency does ONE
# wave of concurrent same-dir creates from every node and checks file content
# survives a cold reload — but it never removes+recreates the directory, so it
# never reuses the dir inode / dir-block daddrs across iterations.  That left a
# real, durable bug uncovered (sess20): under rm-rf + recreate churn (which
# frees and reuses the dir inode and its leaf/data block daddrs), a concurrent
# create RMWs a STALE dir base and durably drops a peer's hash entry from the
# directory LEAF index — readdir still lists the name (it is in the data block)
# but lookup/statx ENOENTs (its hash is gone from the leaf).  A pure count check
# misses the leaf-hash variant entirely; this test adds a per-entry lookup.
#
# Each round, every node writes NF data files + NF .md5 sidecars into ONE shared
# directory, barriers, then EVERY node (cold cache) asserts BOTH:
#   (a) every expected entry is present (readdir count == 2*T*NF), AND
#   (b) every entry readdir lists is actually lookup-able (no leaf-hash hole).
# Then rank 1 rm-rf's + recreates the directory (the reuse stressor) and the
# next round runs on the reused inode/daddrs.
#
# coord=barrier, min_nodes=2.
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/lib.sh"

R="$RANK"; T="$NODES"
D="$MNT/.dir_reuse_coherency"

# sess69 DIAGNOSTIC: stream the kernel ring to a file (immune to ring rotation
# under the always-on probe flood) so per-round EVDECIDE/handoff events at the
# failure survive.  Enabled only when DRC_STREAM is set.
if [ -n "${DRC_STREAM:-}" ]; then
    pkill -f 'dmesg --follow' 2>/dev/null || true
    # sess304: stream lands on /dev/shm (tmpfs), NOT /root.  Writing it to the
    # root fs forced ~17MB/round/node through vda→qcow2→the same host NVMe that
    # backs the LUN; at 32 nodes that is 540MB/round of harness-only IO, and the
    # sess303 null-mxfs repro (tests/drc_synth_sync.sh) proved it alone collapses
    # host NVMe write latency enough to fail a back-to-back run.  The stream is
    # harvested post-run over ssh, so tmpfs is equivalent for diagnostics.
    rm -f "/dev/shm/drc_stream_rank${R}.log"
    ( dmesg --follow > "/dev/shm/drc_stream_rank${R}.log" 2>&1 & )
fi
# sess17(ccloop): persistent NFS capture — survives a node panic/reboot (the
# fatal round's trace was lost when rank1 rebooted).  /src is clyde's NFS export
# (rw), so the stream lands on the dev host.  Opt-in (DRC_STREAM) so it never
# perturbs a full-suite criterion run.
if [ -n "${DRC_STREAM:-}" ] && [ -d /src/mxfs ] && \
   touch "/src/mxfs/tests/tcp/drc_cap/.w" 2>/dev/null; then
    pkill -f 'dmesg --follow' 2>/dev/null || true
    rm -f "/src/mxfs/tests/tcp/drc_cap/stream_rank${R}.log"
    ( dmesg --follow > "/src/mxfs/tests/tcp/drc_cap/stream_rank${R}.log" 2>&1 & )
fi

# sess14(a9a03929): /root persists across VM reboots, so per-round forensic
# snapshots from PREVIOUS runs survive and get pulled into the NEXT failing
# run's artifact as if they were current (r4 post-mortem chased a "divergent
# DIRID incarnation" for an hour that was really iter-r3's files from an
# earlier boot).  Start every run with a clean forensic slate.
rm -f /root/drc_create_r*.dmesg /dev/shm/drc_create_r*.dmesg /root/drc_fail_r*.dmesg \
      /root/drc_failverify_r*.dmesg /root/drc_failrounds.txt 2>/dev/null
rm -rf /root/drc_blkdump_r* 2>/dev/null
# ccloop c7ee71c6 sess6: the newer capture families were MISSING from this
# clean-slate rm — run 155524Z's artifact contained drc_dchang_r14 /
# drc_hang_rm_r{1,3,4} snapshots whose in-file uptimes (134s..5329s) span
# FIVE different boots; they read as "this run reached round 14 and hung rm
# three times" when the run actually died in round 1.  Every /root capture
# family this script can emit must be cleared here.
rm -f /root/drc_dchang_r*.dmesg /root/drc_dchang_r*.stack /root/drc_hang_rm_r*.dmesg \
      /root/drc_hang_mkdir_r*.dmesg 2>/dev/null

# sess8 (ccloop 72513a13) TEST REARCHITECTURE — user directive: 1380s for one
# test is itself the failure; a debug loop that takes 20+ minutes per attempt
# is unusable.  The coherency SIGNALS this test exists for are kept intact:
#   (1) concurrent same-dir create waves from every node (dirent/leaf RMW),
#   (2) cold cross-node verify: readdir count + per-listed-name lookup
#       (the leaf-hash-hole check),
#   (3) rm-rf + recreate cycling that reuses the dir inode + block daddrs,
#   (4) content integrity spot-check.
# What changes is the COST model:
#   - No .md5 sidecar FILES (they doubled every dirent/create/unlink/lookup).
#     Content is a deterministic pattern of (name, round) — verified by read,
#     no md5sum forks, no second file.
#   - Total files per round is N-INVARIANT (DRC_TOTAL, default 128, split
#     across nodes, min 4/node): the dir-EX rotation serializes the TOTAL, so
#     round wall no longer grows with N.  The old 50/node meant 3200
#     files/round at 32 nodes = a 1380s wedge-burn when anything went wrong.
#   - Rounds are TIME-BOXED: run up to DRC_ROUNDS rounds but stop cleanly
#     once DRC_TIME_BUDGET_S (default 100s) is spent.  A hard pace assertion
#     stays: fewer than DRC_MIN_ROUNDS (default 8) completed rounds inside
#     the window = FAIL SLOW_ROUNDS — slowness is a first-class failure
#     (budget), it just fails FAST now instead of after 24 slow rounds.
#   - FAIL-FAST: a failed round ends the test immediately (the old loop ran
#     all remaining rounds after a failure, multiplying a wedge into 1380s).
# Diagnosis-mode heavy shapes remain available via the env knobs.
DRC_TOTAL="${DRC_TOTAL:-128}"
NFILES="${DRC_NFILES:-$(( DRC_TOTAL / T > 4 ? DRC_TOTAL / T : 4 ))}"
ROUNDS="${DRC_ROUNDS:-24}"
MIN_ROUNDS="${DRC_MIN_ROUNDS:-8}"
TIME_BUDGET_S="${DRC_TIME_BUDGET_S:-100}"
EXP=$(( T * NFILES ))         # data files only, every node
# The flat 20s this used to be assumed "native mkdir/rm-rf is well under 1s"
# — true for a SINGLE node, false for T-node coherent rm-rf: every removed
# dirent needs a durable per-inode owner-scan flush (CAW/DLM round trips),
# and that cost is O(T)-ish, not constant.  run.sh already measured rm-rf
# ~21s at just 8 nodes (see its dir_reuse_coherency case-arm comments); live
# 2026-07-11 measurement at 32 nodes (build 1BAFC14435BA2FFEBEF0742, 2
# rounds): rm-rf 32s/38s, mkdir/verify comparable.  A flat 20s false-
# positives "SYSCALL_HANG" on this legitimate cost at T>=8 — confirmed via
# nanosecond-precision realns fields showing the "hung" rm PID continuing to
# make forward progress for 9+ seconds after the threshold tripped — which
# then cascades (coord_signal_abort) into every peer reporting
# ABORTED_BY_PEER even though nothing was stuck.  Scale with T instead;
# floor of 20 keeps small-T behavior unchanged.  Stay comfortably under
# run.sh's per-test COORD_TIMEOUT override for this test (see its
# dir_reuse_coherency case-arm) so a GENUINE forever-hang still self-reports
# via finish_hang before peers hit the less-specific BARRIER_TIMEOUT.
drc_hang_floor=$(( T * 10 ))
[ "$drc_hang_floor" -lt 20 ] && drc_hang_floor=20
DRC_HANG_THRESHOLD_S="${DRC_HANG_THRESHOLD_S:-$drc_hang_floor}"

# drc_barrier <tag> — abort-aware barrier for this test's round loop.  A
# genuine timeout OR a peer-broadcast abort ends the test IMMEDIATELY with
# a specific structured RESULT, instead of recording one more FAIL (via ck)
# and cascading through every remaining round/barrier.  Proven costly
# 2026-07-11 (run61b): one node's hung rm cost ~2h of repeated 120s
# timeouts across 31 peers — itself a budget rule violation — before the outer
# per-run timeout killed everything with zero RESULT lines anywhere (see
# docs/rulings/dir-reuse-32-architectural-review.md).
drc_barrier() {
    local tag="$1" out rc
    out=$(coord_barrier_or_abort "$tag"); rc=$?
    # a row that ends at a barrier still says how many of its rounds' drops overran
    [ "$rc" != 0 ] && SUITE_MEASURED_EXTRA="rounds=${rounds_done:-0} dc_hung=${DRC_DC_HUNG:-0}"
    case "$rc" in
        0) PASS_N=$((PASS_N + 1)); return 0 ;;
        2) FAIL_N=$((FAIL_N + 1))
           finish_aborted "round=${round:-?} barrier=${tag} peer_reason=[$out]"
           exit 1 ;;
        *) FAIL_N=$((FAIL_N + 1))
           # The diag carries the barrier's own account of WHY it failed: a
           # spent reporting budget (it never waited) versus a full window with
           # the peer absent, plus the counts.  Without it the recorded reason
           # names only the tag, which cannot distinguish those causes.
           finish_state BARRIER_TIMEOUT "round=${round:-?} barrier=${tag} diag=[${out:-none}]"
           exit 1 ;;
    esac
}

# Deterministic per-file content: verifiable by read alone (no sidecar, no
# md5 fork).  Size still varies 1-8 4k blocks by round (the multi-block dir
# data/extent shapes the old test exercised).
#
# sess9 (16/net/mesh/direct pace instrumented): the original `yes | head -c` spawned a 2-fork
# pipeline PER CREATE; that 20-50ms client-side gap exceeds the DLM's 40ms
# tenure grace, so every create forfeited the shared-dir EX tenure and
# re-queued behind N-1 peers (~35ms/create × 128 = the 4.5-5.1s create wave
# measured at 16/net/mesh/direct; the sess8 cc@32 "burst fragmentation" anatomy, exact).
# Pure-bash string doubling emits identical bytes (repeated "line\n"
# truncated) with ZERO forks, so back-to-back creates stay inside the grace
# window and tenure batching serves a node's whole wave in one rotation.
drc_pat_str() {  # name round -> $DRC_PAT
    local line="DRC $1 r$2"$'\n'
    local need=$(( (($2 % 8) + 1) * 4096 ))
    local s="$line"
    while [ "${#s}" -lt "$need" ]; do s="$s$s"; done
    DRC_PAT="${s:0:need}"
}
drc_pat() {  # name round -> stdout (kept for the verify-side cmp)
    drc_pat_str "$1" "$2"
    printf '%s' "$DRC_PAT"
}

# drc_create <path> -- one create of $DRC_PAT, timed with bash's $EPOCHREALTIME (a variable, no fork, so the
# tenure batching above is undisturbed), adding to the wave's count, sum and worst create; drc_create_report
# prints them to kmsg once per half-wave as mxfs-drc-CREATEMS.  Counting only: no verdict reads it.  Two rows
# under slowed shared storage (lapq_e09a e09as1/e09as2, 22 ms per target reply) spent their whole 120 s box in
# round 1's first half-wave (8 creates a node, 70-107 s) and nothing timed a single create, so whether one of
# them stalled past the release bar's 30 s could not be read from the row.
DRC_CW_N=0; DRC_CW_SUM=0; DRC_CW_MAX=0; DRC_CW_MAXNM=""
drc_create() {
    local t0=${EPOCHREALTIME//[.,]/} ms rc
    printf '%s' "$DRC_PAT" > "$1"
    rc=$?
    ms=$(( (${EPOCHREALTIME//[.,]/} - t0) / 1000 ))
    # A create whose write failed used to vanish here: the name exists, readdir and lookup pass, and the
    # file's content reads wrong later, which is round 7's signature (D-32CAWMPATH-DIR-REUSE-ROUND7).  The
    # failure is now a kmsg line beside the kernel's own P-IOEND-ERR; counting only, no verdict reads it.
    if [ "$rc" -ne 0 ]; then
        echo "mxfs-drc-WRERR rank=${R} name=${1##*/} rc=$rc ms=$ms" > /dev/kmsg 2>/dev/null || true
    fi
    DRC_CW_N=$((DRC_CW_N + 1)); DRC_CW_SUM=$((DRC_CW_SUM + ms))
    if [ "$ms" -gt "$DRC_CW_MAX" ]; then DRC_CW_MAX=$ms; DRC_CW_MAXNM=${1##*/}; fi
    # a create of 1 s or more is printed on its own at once: a row killed at its budget mid-wave never
    # reaches drc_create_report, and these lines are what is left of that wave's times
    if [ "$ms" -ge 1000 ]; then
        echo "mxfs-drc-SLOWCREATE rank=${R} name=${1##*/} ms=$ms" > /dev/kmsg 2>/dev/null || true
    fi
    return 0
}
drc_create_report() {  # round wave
    echo "mxfs-drc-CREATEMS r=$1 rank=${R} wave=$2 n=${DRC_CW_N} sum_ms=${DRC_CW_SUM} max_ms=${DRC_CW_MAX} max_name=${DRC_CW_MAXNM:-none}" > /dev/kmsg 2>/dev/null || true
    DRC_CW_N=0; DRC_CW_SUM=0; DRC_CW_MAX=0; DRC_CW_MAXNM=""
}

# drc_xover_check <tag> <file...> -- block exclusivity across the named files, from FIEMAP
# (filefrag -v; xfs_io's bmap refuses an mxfs mount).  Physical offsets are filesystem blocks
# shifted by the envelope's constant offset, which cannot change whether two extents overlap.
# Delalloc, unknown-location and inline extents own no block yet and are counted as unmapped.
# Sets DRC_XO_PAIRS (overlapping extent pairs between DIFFERENT files) and prints one
# mxfs-drc-XOVER line per check plus up to 8 mxfs-drc-XOVERLAP lines naming the pairs.
drc_xover_check() {
    local tag=$1 res sum frc ff="/dev/shm/drc_ff.$$.$BASHPID"
    shift
    # bounded: a map query stuck on a lock must not hold the round (rank 1 waits on this before rm)
    timeout 30 filefrag -v "$@" > "$ff" 2>/dev/null; frc=$?
    res=$(awk '
        /^File size of / { f = $4; next }
        $1 ~ /^[0-9]+:$/ && f != "" {
            p = $4; sub(/\.\.$/, "", p); q = $5; sub(/:$/, "", q)
            if (p !~ /^[0-9]+$/ || q !~ /^[0-9]+$/ || p == 0 || $0 ~ /unknown_loc|delalloc|inline/) { print "U 0 -"; next }
            print p, q, f
        }' "$ff" | sort -n -k1,1 | awk '
        $1 == "U" { u++; next }
        { n++
          if (n > 1 && $1 <= mx && $3 != mo) { c++; if (c <= 8) printf "OV %s [%s..%s] overlaps %s [..%s]\n", $3, $1, $2, mo, mx }
          if (n == 1 || $2 > mx) { mx = $2; mo = $3 } }
        END { printf "SUM pairs=%d extents=%d unmapped=%d\n", c, n, u }')
    sum=$(printf '%s\n' "$res" | grep '^SUM ' | tail -1)
    DRC_XO_PAIRS=$(printf '%s' "$sum" | sed -n 's/.*pairs=\([0-9]*\).*/\1/p')
    DRC_XO_PAIRS=${DRC_XO_PAIRS:-0}
    rm -f "$ff"
    # to the ring AND to this rank's stderr (kept as the artifact's <node>.raw): at 2 nodes the probe
    # volume wrapped rank 1's ring past rounds 1-6 before run.sh pulled it (lapq_drx1), so the ring
    # alone loses early rounds
    echo "mxfs-drc-XOVER $tag files=$# ${sum#SUM } filefrag_rc=$frc" > /dev/kmsg 2>/dev/null
    echo "drc-XOVER $tag files=$# ${sum#SUM } filefrag_rc=$frc" >&2
    printf '%s\n' "$res" | grep '^OV ' | while IFS= read -r ov; do
        echo "mxfs-drc-XOVERLAP $tag ${ov#OV }" > /dev/kmsg 2>/dev/null
        echo "drc-XOVERLAP $tag ${ov#OV }" >&2
    done
}

# drc_content_forensics <name> -- on a content failure, keep what this node saw, in
# /root/drc_content_r<round>_rank<R>/ (run.sh pulls /root/drc_* into the artifact): the exact
# bytes of the failing read (read.bin, its stderr read.err), the file's extent map and stat as
# this node holds them now, an O_DIRECT read through the same mapping that bypasses the page
# cache (direct.bin), and the extent maps of every file in the round with their exclusivity
# (allmaps.txt).  Gathered after the failing read, so these are what the node holds at the
# failure, not a replay of it.  Logging only.
drc_content_forensics() {
    local nm=$1 fd="/root/drc_content_r${round}_rank${R}"
    mkdir -p "$fd" 2>/dev/null || return 0
    cp "$drc_rd" "$fd/${nm}.read.bin" 2>/dev/null
    cp "$drc_rd.err" "$fd/${nm}.read.err" 2>/dev/null
    stat "$D/$nm" > "$fd/${nm}.stat" 2>&1
    filefrag -v "$D/$nm" > "$fd/${nm}.filefrag" 2>&1
    dd if="$D/$nm" of="$fd/${nm}.direct.bin" bs=4096 iflag=direct 2> "$fd/${nm}.direct.err"
    cmp -s <(drc_pat "$nm" "$round") "$fd/${nm}.direct.bin"
    echo "mxfs-drc-FORENSIC round=$round rank=$R name=$nm direct_cmp_rc=$? read_bytes=$(stat -c %s "$fd/${nm}.read.bin" 2>/dev/null) direct_bytes=$(stat -c %s "$fd/${nm}.direct.bin" 2>/dev/null) dir=$fd" > /dev/kmsg 2>/dev/null
    filefrag -v "$D"/node*_f* > "$fd/allmaps.txt" 2>&1
    drc_xover_check "round=$round rank=$R view=failing-reader" "$D"/node*_f*
}

# drc_platter_check -- read every file THIS rank wrote this round from the shared LUN itself, outside
# the filesystem (O_DIRECT on the block device at the FIEMAP physical offsets, which already include
# the envelope's offset: pal/linux/xfs_iomap.c sets iomap->addr from daddr + bt_sector_offset), and
# compare it with the round's pattern.  The sampled cold reads above check one file in NFILES and
# cannot say whether wrong bytes came from the platter or from the reader; this covers every file
# and answers that: platter right + a reader wrong = a reader-side fault; another name's or round's
# pattern on the platter = a filesystem-originated write (a late or misdirected write, a shared
# block); zeros or a short map = a write that never landed; any other bytes = a writer outside the
# filesystem.  Runs after the round's cold verify, while every file is still live (rank 1's rm waits
# on the round's verify barrier, and this rank waits for the check before it enters it).  Counting
# only, no verdict reads it: one mxfs-drc-PLATTER line per mismatching or unreadable file (bytes and
# map kept in /root/drc_platter_r<round>_rank<R>/), one mxfs-drc-PLATSTAT line per rank at the end.
# filefrag -b512 so physical offsets are exact sectors whatever the envelope's alignment; the
# fields are split on '..' and ':' because a wide number joins them into one whitespace field.
drc_platter_check() {  # writes "checks bad unmapped" to /dev/shm/drc_pl.$$
    local i nm f ff img want_sz checks=0 bad=0 unm=0 frc why head fd
    ff="/dev/shm/drc_plff.$$.$BASHPID"; img="/dev/shm/drc_plimg.$$.$BASHPID"
    for i in $(seq 1 "$NFILES"); do
        nm="node${R}_f${i}"; f="$D/$nm"
        want_sz=$(( ((round % 8) + 1) * 4096 ))
        checks=$((checks + 1))
        pl_t_rd=$(date +%s.%N)
        timeout 5 filefrag -v -b512 "$f" > "$ff" 2>&1; frc=$?
        : > "$img"
        # one line per extent: "<logical> <physical> <length> <flagged 0|1>", 512-byte units
        why=$(awk '
            $1 ~ /^[0-9]+:$/ {
                fl = ($0 ~ /unwritten|unknown_loc|delalloc|inline|encoded|not_aligned/) ? 1 : 0
                l = $0; gsub(/\.\./, " ", l); gsub(/:/, " ", l); split(l, a, " ")
                print a[2], a[4], a[6], fl
            }' "$ff" | {
                rc=ok
                while read -r lo po ln fl; do
                    if [ "$fl" = 1 ] || [ "$po" = 0 ]; then rc=unmapped; continue; fi
                    timeout 5 dd if="$DRC_PDEV" of="$img" bs=64k iflag=direct,skip_bytes,count_bytes \
                        oflag=seek_bytes conv=notrunc skip=$((po * 512)) seek=$((lo * 512)) \
                        count=$((ln * 512)) status=none 2>/dev/null || rc=readerr
                done
                echo "$rc"
            })
        truncate -s "$want_sz" "$img" 2>/dev/null
        [ "$frc" != 0 ] && why=filefrag_rc=$frc
        pl_ok=0
        [ "$why" = ok ] && cmp -s <(drc_pat "$nm" "$round") "$img" && pl_ok=1
        # DRC_MAPLOG=1 (TEST ONLY, default 0): every file's LUN sectors with the time its data was durable
        # (t_wr: this rank's sync1 for the first half-wave, its second sync for the rest; node wall clock) and
        # the time this check read it back (t_rd), so an abandoned path write's sectors and landing time
        # (tests/iotrace_late_writes.py) can be matched against the file that held those sectors then
        # (tests/round7_a_reuse_match.py).  One mxfs-drc-MAP line per file per round, counting only.
        if [ "${DRC_MAPLOG:-0}" = 1 ]; then
            if [ "$i" -le "$(( NFILES / 2 > 0 ? NFILES / 2 : 1 ))" ]; then pl_w=1; pl_t_wr=${drc_s1_ep:-0}; else pl_w=2; pl_t_wr=${drc_s2_ep:-0}; fi
            pl_ext=$(awk '$1 ~ /^[0-9]+:$/ { l = $0; gsub(/\.\./, " ", l); gsub(/:/, " ", l); split(l, a, " "); printf "%s%s+%s", s, a[4], a[6]; s = "," }' "$ff")
            echo "mxfs-drc-MAP r=$round rank=$R name=$nm wave=$pl_w t_wr=$pl_t_wr t_rd=$pl_t_rd ok=$pl_ok ext=${pl_ext:-none}" > /dev/kmsg 2>/dev/null
        fi
        if [ "$pl_ok" = 1 ]; then
            continue
        fi
        [ "$why" = unmapped ] && unm=$((unm + 1))
        bad=$((bad + 1))
        # what is on the platter where this file's bytes should be
        if [ "$why" = ok ]; then
            why="mismatch first_diff=[$(cmp <(drc_pat "$nm" "$round") "$img" 2>&1 | head -1 | sed 's/.*differ: //' | tr -c '[:print:]' ' ')]"
            if [ "$(tr -d '\000' < "$img" | wc -c)" = 0 ]; then why="$why class=zero"
            elif head -c 40 "$img" | grep -aq "^DRC $nm r$round\$"; then why="$why class=own-head"
            elif head -c 40 "$img" | grep -aq '^DRC node[0-9]*_f[0-9]* r[0-9]*$'; then why="$why class=foreign-drc"
            else why="$why class=other"; fi
        fi
        head=$(head -c 40 "$img" 2>/dev/null | tr -c '[:print:]' '.')
        fd="/root/drc_platter_r${round}_rank${R}"
        mkdir -p "$fd" 2>/dev/null && { cp "$img" "$fd/${nm}.platter.bin"; cp "$ff" "$fd/${nm}.filefrag"; }
        echo "mxfs-drc-PLATTER round=$round rank=$R name=$nm want_size=$want_sz $why head=[$head] map=[$(grep -E '^ +[0-9]+:' "$ff" | tr -s ' ' | tr '\n' ';' | cut -c1-200)] dev=$DRC_PDEV" > /dev/kmsg 2>/dev/null
        echo "drc-PLATTER round=$round rank=$R name=$nm $why head=[$head]" >&2
    done
    rm -f "$ff" "$img"
    echo "$checks $bad $unm" > "/dev/shm/drc_pl.$$"
}
drc_platter_collect() {  # wait for this round's check and add it to the rank's totals
    local c b u
    [ -n "$drc_pl_pid" ] || return 0
    wait "$drc_pl_pid"; drc_pl_pid=""
    read -r c b u < "/dev/shm/drc_pl.$$" 2>/dev/null
    DRC_PL_CHECKS=$((DRC_PL_CHECKS + ${c:-0})); DRC_PL_BAD=$((DRC_PL_BAD + ${b:-0}))
    DRC_PL_UNM=$((DRC_PL_UNM + ${u:-0}))
    rm -f "/dev/shm/drc_pl.$$"
}
DRC_PDEV=$(findmnt -n -o SOURCE -T "$MNT" 2>/dev/null | head -1)
DRC_PL_CHECKS=0; DRC_PL_BAD=0; DRC_PL_UNM=0; drc_pl_pid=""

# The round's drop_caches is bounded, and a round whose drop does not finish inside the bound is not
# a pass (D-DRC-ROUND-VERDICT-IGNORES-DROPCACHES-HUNG-AND-PASSES-A-WARM-VERIFY).  Its verify then
# reads warm caches, so it cannot vouch for the cold cross-node read this test exists to make, and
# a drop that long is an eviction stall the release bar counts as a stability failure.  Such a round
# still runs its checks (a wrong read or a missing entry is a filesystem result whatever the cache
# held), but the row ends in DROPCACHES_HUNG with the count of such rounds, never PASS, and never
# as a coherency FAIL unless a check failed too.
#
# The bound is the release policy's stall limit (data/release_policy.json stall_limit_s, 30 s): a
# drop longer than that is already the stability failure, and it is the longest bound this row can
# report from at all.  The bound was 120 s, which equals the row's whole kill box (manifest 120 s)
# and is three times the peers' 40 s barrier timeout at 2 nodes, so a hung drop was killed with the
# row or turned into a peer BARRIER_TIMEOUT before the round could record it.  A drop is never
# retried: one that overruns is a stall to diagnose, and its stack and the node's blocked tasks
# are kept (/root/drc_dchang_r<round>_rank<R>.{stack,dmesg}, which run.sh pulls into the run's
# evidence) at the moment the bound expires.
DRC_DC_BOUND_S=30
DRC_DC_HUNG=0; DRC_DC_HUNG_ROUNDS=""
# The last drop that overran, while it may still be running: (pid, start time) so a reused pid is
# never taken for it.  A round that starts while it still runs is graded hung as well: its own drop
# and its reads run beside an eviction that has not ended.
drc_dc_prev_pid=""; drc_dc_prev_st=""; drc_dc_prev_round=""
# "<round>:<start ms>" of each overrun drop whose round marker has not landed yet
drc_dc_late=""
# Test-only fault injector, default off: DRC_TEST_DC_STALL_ROUND=<round> holds that round's drop
# DRC_TEST_DC_STALL_S seconds (default the bound + 10, so it outlasts the bound and is still
# running when the next round starts) before it drops, so the hung-drop grading can be exercised.
# It reaches a node only through run.sh's MXFS_TEST_ENV, which run.sh records as a variant, and
# the script refuses it unless run.sh says the run is not a board run (MXFS_BOARD_RUN=0; absent
# counts as a board run, so a run that cannot say refuses).
DRC_TEST_DC_STALL_ROUND="${DRC_TEST_DC_STALL_ROUND:-}"
DRC_TEST_DC_STALL_S="${DRC_TEST_DC_STALL_S:-$(( DRC_DC_BOUND_S + 10 ))}"
if [ -n "$DRC_TEST_DC_STALL_ROUND" ]; then
    if [ "${MXFS_BOARD_RUN:-1}" != 0 ]; then
        finish_state KNOB_REFUSED "DRC_TEST_DC_STALL_ROUND=${DRC_TEST_DC_STALL_ROUND} is a test-only fault injector; MXFS_BOARD_RUN=${MXFS_BOARD_RUN:-unset} (a board run, or a run that does not say)"
        exit 1
    fi
    case "$DRC_TEST_DC_STALL_ROUND$DRC_TEST_DC_STALL_S" in
        *[!0-9]*) finish_state KNOB_REFUSED "DRC_TEST_DC_STALL_ROUND=${DRC_TEST_DC_STALL_ROUND} DRC_TEST_DC_STALL_S=${DRC_TEST_DC_STALL_S} must be whole numbers"
                  exit 1 ;;
    esac
    echo "mxfs-drc-DCSTALL-ARMED rank=${R} round=${DRC_TEST_DC_STALL_ROUND} stall_s=${DRC_TEST_DC_STALL_S} bound_s=${DRC_DC_BOUND_S}" > /dev/kmsg 2>/dev/null || true
fi
drc_dc_alive() {  # <pid> <start time> -> 0 while that very process still runs
    local st
    [ -n "$1" ] || return 1
    st=$(suite_proc_starttime "$1") || return 1
    [ -n "$st" ] && [ "$st" = "$2" ]
}
drc_dc_late_check() {  # <when> -- report each overrun drop whose marker has landed since, with its real length
    local e r t0 t1 keep=""
    for e in $drc_dc_late; do
        r=${e%%:*}; t0=${e#*:}
        if [ -s "/tmp/.drc_dc_done.$$.r$r" ]; then
            t1=$(cat "/tmp/.drc_dc_done.$$.r$r" 2>/dev/null)
            echo "mxfs-drc-DROPCACHES-LATE round=$r rank=$R seen_at=$1 drop_ms=$(( ${t1:-0} - t0 ))" > /dev/kmsg 2>/dev/null
            echo "drc-DROPCACHES-LATE round=$r rank=$R seen_at=$1 drop_ms=$(( ${t1:-0} - t0 ))" >&2
            rm -f "/tmp/.drc_dc_done.$$.r$r"
        else
            keep="$keep $e"
        fi
    done
    drc_dc_late=$keep
}
drc_dc_stack() {  # <pid> -- the process's kernel stack, and each child's (a stand-in sleep, a forked writer)
    local c
    echo "pid=$1 comm=[$(cat /proc/$1/comm 2>/dev/null)] wchan=[$(cat /proc/$1/wchan 2>/dev/null)] state=[$(grep '^State:' /proc/$1/status 2>/dev/null)]"
    cat "/proc/$1/stack" 2>/dev/null
    for c in $(cat /proc/$1/task/*/children 2>/dev/null); do
        echo "child pid=$c comm=[$(cat /proc/$c/comm 2>/dev/null)] wchan=[$(cat /proc/$c/wchan 2>/dev/null)] state=[$(grep '^State:' /proc/$c/status 2>/dev/null)]"
        cat "/proc/$c/stack" 2>/dev/null
    done
}

drc_t0=$(date +%s)
rounds_done=0
DRC_WR_CHECKS=0; DRC_WR_DIFF=0; DRC_WR_UNKNOWN=0; drc_wr_round=0
DRC_XOVER=0; DRC_XO_PAIRS=0

# D-0939: the row's own stall evidence.  Eight consecutive PASS laps on
# 0.75.116 each carried seven first-timeout stack dumps on the shared
# directory inode (a 2 s wait per round on rank 1's stat, every round) and the
# board could not tell those laps from healthy ones, because the only
# assertion was the barrier.  Stamp a start marker so the end-of-run count is
# scoped to THIS run whatever the ring holds from before, then carry the
# per-node acquire-timeout counts and the allocator's failed-sweep count in the
# RESULT line's measured= payload.  A PASS that stalls now says so.
drc_mark="mxfs-drc-START rank=${R} run=$$"
echo "$drc_mark" > /dev/kmsg 2>/dev/null || true
drc_stall_counts() {  # -> SUITE_MEASURED_EXTRA
    local ring n_retry n_rem n_hold n_sweep n_stack
    ring=$(dmesg 2>/dev/null | sed -n "/${drc_mark}/,\$p")
    n_retry=$(printf '%s\n' "$ring" | grep -c 'P36-RETRY ')
    n_stack=$(printf '%s\n' "$ring" | grep -c 'P36-STACK ')
    n_rem=$(printf '%s\n' "$ring" | grep -c 'P-LKTIMEOUT-REMOTE ')
    n_hold=$(printf '%s\n' "$ring" | grep -c 'P-LKTIMEOUT-HOLDER ')
    n_sweep=$(printf '%s\n' "$ring" | grep -c 'P-DIALLOC-SWEEP-RETRY ')
    SUITE_MEASURED_EXTRA="rounds=${rounds_done} p36_retry=${n_retry} p36_stack=${n_stack} lkto_remote=${n_rem} lkto_holder=${n_hold} dialloc_sweep_retry=${n_sweep} xoverlap=${DRC_XOVER} dc_hung=${DRC_DC_HUNG}"
    echo "mxfs-drc-STALLCOUNT rank=${R} ${SUITE_MEASURED_EXTRA}" > /dev/kmsg 2>/dev/null || true
    # What the directory held-checks and the recycle check did and found on this
    # node since its module load (counting-only module parameters; 'none' on a
    # module that has no such counter).  A phantom grant's own line is a
    # dynamic-debug probe the kept ring holds only as far back as it reaches, and
    # the ring holds no count of the checks at all: 727 kept 16- and 32-node runs
    # showed no P106 line and none of them could say how many checks had run.
    # Read only; tests/held_check_census.py sums the line per row.
    local hc="" hn hv
    for hn in p106_check_n p106_stale_n p106_bail_n verify_site_s6_n verify_site_s7_n verify_site_direx_n \
              direx_reacq_n verify_site_p108_n p108_reacq_n recycle_grant_cached recycle_grant_phantom \
              recycle_grant_unsampled; do
        hv=$(cat "/sys/module/mxfs/parameters/$hn" 2>/dev/null) || hv=none
        hc="$hc $hn=${hv:-none}"
    done
    # the sampler's own line: how many of those checks really read the record
    # (verify_sampled) and how many were refused unread (verify_skip_*)
    hv=$(cat /sys/module/mxfs/parameters/verify_stats 2>/dev/null) || hv=""
    hc="$hc ${hv:-verify_stats=none}"
    echo "mxfs-drc-HELDCHK rank=${R}$hc" > /dev/kmsg 2>/dev/null || true
}

drc_barrier "drc_ready"

for round in $(seq 1 "$ROUNDS"); do
    # Time box, COORDINATED: rank 1 alone decides whether this round starts
    # (peers' clocks/skew must not desynchronize the barrier sequence — an
    # uncoordinated per-node break would deadlock the round barriers).  The
    # coord kv is retained, so late getters still see it.
    if [ "$R" = 1 ]; then
        if [ $(( $(date +%s) - drc_t0 )) -ge "$TIME_BUDGET_S" ]; then
            coord_put "drc_go_r${round}" 0
        else
            coord_put "drc_go_r${round}" 1
        fi
    fi
    drc_go=$(coord_get "drc_go_r${round}" 60) || drc_go=0
    [ "$drc_go" = 1 ] || break
    # An earlier round's overrun drop still running as this round starts grades this round hung too
    # (see DRC_DC_BOUND_S above); one that has ended is forgotten, and its marker reported if it landed.
    drc_dc_late_check "r${round}-start"
    drc_dc_prior=""
    if drc_dc_alive "$drc_dc_prev_pid" "$drc_dc_prev_st"; then
        drc_dc_prior=$drc_dc_prev_round
    else
        drc_dc_prev_pid=""; drc_dc_prev_st=""; drc_dc_prev_round=""
    fi
    # rank 1 owns the dir lifecycle; everyone waits until it (re)exists.
    if [ "$R" = 1 ]; then
        # sess9: no sync after mkdir — peers reach the new dir through the
        # DLM-coordinated path (that coherency IS the assertion under test);
        # the sync was sidecar-era belt-and-braces costing ~1-1.5s/round of
        # log-force against the pace budget.
        if run_bounded "drc-mkdir-r${round}" "$DRC_HANG_THRESHOLD_S" mkdir -p "$D"; then
            :
        else
            dmesg > "/root/drc_hang_mkdir_r${round}_rank${R}.dmesg" 2>/dev/null || true
            coord_signal_abort "SYSCALL_HANG rank=${R} op=mkdir round=${round}"
            finish_hang mkdir "round=${round} dir=${D}"
            exit 1
        fi
    fi
    drc_barrier "drc_r${round}_mk"
    echo "mxfs-DRCph r=${round} rank=${R} PHASE=create-start" > /dev/kmsg 2>/dev/null || true

    # sess10(a9a03929): arm the kernel storm-dir probe family (P9-LFREE,
    # P13-LADD, P11-DATALOG, P49-STALEBASE, P10-RDBLK, P-DIRWR) on THIS
    # round's dir inode.  In-suite the dir allocates high (r8: ino=2529) and
    # the legacy ino<=256 scope left every probe blind exactly when the flake
    # reproduces.  Per-node, per-round; harmless if the param is absent.
    # MXFS_WATCH_ARM=0 (harness env) = unarmed r8-parity iteration: the
    # per-op probe I/O also perturbs (possibly protects) the race.
    if [ "${MXFS_WATCH_ARM:-1}" = 1 ]; then
        drc_watch=$(stat -c '%i' "$D" 2>/dev/null)
        [ -n "$drc_watch" ] && echo "$drc_watch" > /sys/module/mxfs/parameters/watch_ino 2>/dev/null || true
    fi

    # Concurrent same-dir create wave in TWO half-waves with a sync between
    # (the old data-then-sidecar shape's mid-wave sync is preserved — the RMW
    # stale-base window it opens is part of the signal).  One sync per wave,
    # not per file: the bug family is dir leaf/data coherency, not per-file
    # fsync durability.
    half=$(( NFILES / 2 )); [ "$half" -lt 1 ] && half=1
    for i in $(seq 1 "$half"); do
        drc_pat_str "node${R}_f${i}" "$round"
        drc_create "$D/node${R}_f${i}"
    done
    drc_create_report "$round" 1
    echo "mxfs-DRCph r=${round} rank=${R} PHASE=wave1-done" > /dev/kmsg 2>/dev/null || true
    # DRC_SYNC1_HOLD_S (TEST ONLY, default 0 = no wait): keep the first half-wave's data dirty this long
    # before its sync, so a path fault paced on PHASE=wave1-done (tests/dir_reuse_path_flap.sh CUT_AT=wave1)
    # is in place when that data is written (D-32CAWMPATH-DIR-REUSE-ROUND7 item
    # round7-late-write-shape-and-natural-reach, arm A: a late abandoned DATA write).  Without it the sync
    # finishes ~25 ms after the mark, before any external cut can land.
    # DRC_SYNC1_GO_FILE (TEST ONLY, with DRC_SYNC1_HOLD_S): end the hold as soon as this file appears (the flap
    # harness creates it in the same command that puts the path fault in place, SYNC1_GO=1), so the data
    # burst leaves within ~10 ms of the fault: a frame sent after the path's first retransmission timeout
    # (~200 ms) never leaves the socket (lapq_cr3a2: cuts landing 2.4 s before the sync let 5-12 packets out).
    if [ "${DRC_SYNC1_HOLD_S:-0}" != 0 ]; then
        if [ -n "${DRC_SYNC1_GO_FILE:-}" ]; then
            rm -f "$DRC_SYNC1_GO_FILE"
            drc_go_end=$(( $(date +%s%3N) + DRC_SYNC1_HOLD_S * 1000 ))
            while [ ! -e "$DRC_SYNC1_GO_FILE" ] && [ "$(date +%s%3N)" -lt "$drc_go_end" ]; do sleep 0.01; done
            [ -e "$DRC_SYNC1_GO_FILE" ] && echo "mxfs-DRCph r=${round} rank=${R} PHASE=sync1-go" > /dev/kmsg 2>/dev/null
            rm -f "$DRC_SYNC1_GO_FILE"
        else
            sleep "$DRC_SYNC1_HOLD_S"
        fi
    fi
    sync
    drc_s1_ep=$(date +%s.%N)
    echo "mxfs-DRCph r=${round} rank=${R} PHASE=sync1-done" > /dev/kmsg 2>/dev/null || true
    for i in $(seq $(( half + 1 )) "$NFILES"); do
        drc_pat_str "node${R}_f${i}" "$round"
        drc_create "$D/node${R}_f${i}"
    done
    drc_create_report "$round" 2
    echo "mxfs-DRCph r=${round} rank=${R} PHASE=wave2-done" > /dev/kmsg 2>/dev/null || true
    sync
    # WRITER-vs-READER STAT (D-32CAWMPATH-DIR-REUSE-ROUND7, candidate R2: data or size not yet
    # published at the cold read).  The writer's own view of its first file after its sync --
    # size, 512-byte blocks, inode number -- is published here, before the write barrier, so every
    # reader below has it retained before it reads.  Counting only: no verdict reads it.
    drc_wst=$(stat -c '%s %b %i' "$D/node${R}_f1" 2>/dev/null)
    coord_put "drc_wst_r${round}_n${R}" "${drc_wst:-none}"
    drc_s2_ep=$(date +%s.%N)

    echo "mxfs-DRCph r=${round} rank=${R} PHASE=create-done" > /dev/kmsg 2>/dev/null || true
    # sess62: snapshot the create-phase ring NOW (before verify-phase reads +
    # the next round flood it out).  Per-round so a node1_f1-losing round's
    # create snapshot (holding the clobber) can be correlated after the fact.
    # sess304: target is /dev/shm (tmpfs), NOT /root.  The full 16.9MB ring
    # dumped to the root fs every round on every node (540MB/round fleet-wide,
    # forced out by this test's own syncs) saturates the shared host NVMe and
    # was the proven but-for cause of the back-to-back-run FAIL (D-503 residual,
    # sess303 null-mxfs repro tests/drc_synth_sync.sh).  tmpfs also can't leak
    # stale snapshots across reboots (the sess14 contamination above).
    dmesg > "/dev/shm/drc_create_r${round}_rank${R}.dmesg" 2>/dev/null || true
    drc_barrier "drc_r${round}_wr"
    echo "mxfs-DRCph r=${round} rank=${R} PHASE=wrbar-done" > /dev/kmsg 2>/dev/null || true

    # Cold reload so reads come coherently from the shared LUN (as a peer sees
    # them), then verify count AND per-entry lookup-ability.  drop_caches is
    # synchronous and mxfs reload-on-acquire is prompt, so no settle sleep is
    # needed (budget: a masking delay is debt — removed sess18 after the
    # reliable-handoff + release-fast-path fixes made coherency immediate).
    #
    # sess14(a9a03929): r4/test7 and r6/test5 both died SILENTLY here —
    # drop_caches' inode eviction (800 per round) interlocks with a peer's
    # concurrent rm-storm DLM releases in an INTERRUPTIBLE wait (no hung-task
    # warning, no P73), the node stops participating, and every subsequent
    # barrier times out 120s — the "whole-blob 700/800 miss" + 62s/round
    # death spiral (the victim's blob is missing because it never CREATED
    # it).  Run drop_caches bounded in a subshell: on a hang, capture the
    # hung task's kernel stack (the instrument for the eviction interlock)
    # and the node's blocked tasks, and PROCEED with the round's checks so
    # the cluster stays in lockstep instead of cascading timeouts.  The
    # round is graded hung (DRC_DC_BOUND_S above): its reads were warm, so
    # it is never a pass, and the row ends DROPCACHES_HUNG.
    sync
    echo "mxfs-DRCph r=${round} rank=${R} PHASE=presync-done" > /dev/kmsg 2>/dev/null || true
    # The marker names its round: an earlier round's overrun drop that ends now touches its own
    # round's marker, never this one (one name for every round let a late drop pass for this
    # round's own, with this round's drop still running).
    drc_dc_mk="/tmp/.drc_dc_done.$$.r${round}"
    rm -f "$drc_dc_mk" "$drc_dc_mk.tmp"
    drc_dc_stall=0
    [ "$DRC_TEST_DC_STALL_ROUND" = "$round" ] && drc_dc_stall=$DRC_TEST_DC_STALL_S
    drc_dc_t0=$(date +%s%3N)
    # mxfs-drc-SHELLS: the regular-file reclaimable shells this drop left in the
    # cache, read from the module's census (shells/dirty/pinned/flushing/pubob/
    # live) where the loaded module has it.  A file shell must outlive this drop
    # for the verify lookups below to recycle it (the round-7 record's R3 route);
    # the read only counts, it changes nothing.
    # Its output goes nowhere but kmsg and the marker: a drop still running when the script ends
    # must not hold the ssh session's stdout open past the row's record.  The marker holds the
    # drop's end time (written then renamed, so a reader never sees it half written).
    ( if [ "$drc_dc_stall" -gt 0 ]; then
          echo "mxfs-drc-DCSTALL-INJECT r=${round} rank=${R} stall_s=${drc_dc_stall}" > /dev/kmsg 2>/dev/null
          sleep "$drc_dc_stall"
      fi
      echo 3 > /proc/sys/vm/drop_caches 2>/dev/null; echo "mxfs-DRCph r=${round} rank=${R} PHASE=dc-real-done" > /dev/kmsg 2>/dev/null
      [ -r /sys/module/mxfs/parameters/census_r3_shells ] && echo "mxfs-drc-SHELLS r=${round} rank=${R} reg=$(cat /sys/module/mxfs/parameters/census_r3_shells 2>/dev/null)" > /dev/kmsg 2>/dev/null
      date +%s%3N > "$drc_dc_mk.tmp" && mv -f "$drc_dc_mk.tmp" "$drc_dc_mk" ) > /dev/null 2>&1 &
    dc_pid=$!
    dc_st=$(suite_proc_starttime "$dc_pid")
    dc_ok=0
    # sess1 (ccloop 0220f43f) instrumented: TRIED a 0.05s poll granularity here
    # (matching the coord_check_abort fix's reasoning) -- REVERTED, not a
    # proven win: live A/B on 32/disk/caw/pass showed verify-phase time went UP
    # (~7.3s avg with only the coord.sh fix -> ~8.7s avg with this added),
    # consistent with 32 concurrent VMs' 20Hz busy-poll adding real CPU/
    # scheduling contention on constrained vCPU allocations rather than
    # saving wall-clock.  Back to the original 1s granularity pending a
    # proper measurement of what's actually dominating verify-phase time.
    for _dci in $(seq 1 "$DRC_DC_BOUND_S"); do
        [ -e "$drc_dc_mk" ] && { dc_ok=1; break; }
        # sess37: while dc is in flight, sample the dc writer's kernel wait
        # site — the 5-9s "dc" phase is the round-dominant cost and the
        # blocking stack names the mechanism directly (bounded: <=8 lines/s).
        while IFS= read -r dcln; do
            echo "mxfs-drc-DCSTK r=${round} rank=${R} i=${_dci} $dcln" > /dev/kmsg 2>/dev/null
        done < <(head -14 "/proc/$dc_pid/stack" 2>/dev/null)
        sleep 1
    done
    # the last second's sleep is inside the bound too
    [ "$dc_ok" != 1 ] && [ -e "$drc_dc_mk" ] && dc_ok=1
    drc_dc_ms=$(( $(date +%s%3N) - drc_dc_t0 ))
    drc_dc_why=""
    if [ -n "$drc_dc_prior" ]; then
        # this round started with round ${drc_dc_prior}'s overrun drop still running
        drc_dc_why="prior_r${drc_dc_prior}_running"
        echo "mxfs-drc-DROPCACHES-HUNG round=$round rank=$R why=prior_drop_running prior_round=$drc_dc_prior prior_pid=$drc_dc_prev_pid own_drop_ok=$dc_ok own_ms=$drc_dc_ms" > /dev/kmsg 2>/dev/null
        echo "drc-DROPCACHES-HUNG round=$round rank=$R why=prior_drop_running prior_round=$drc_dc_prior own_drop_ok=$dc_ok own_ms=$drc_dc_ms" >&2
        drc_dc_stack "$drc_dc_prev_pid" > "/root/drc_dchang_r${round}_rank${R}.stack" 2>/dev/null
    fi
    if [ "$dc_ok" != 1 ]; then
        drc_dc_why="${drc_dc_why:+$drc_dc_why+}overran_${DRC_DC_BOUND_S}s"
        echo "mxfs-drc-DROPCACHES-HUNG round=$round rank=$R why=overran bound_s=$DRC_DC_BOUND_S ms=$drc_dc_ms pid=$dc_pid wchan=[$(cat /proc/$dc_pid/wchan 2>/dev/null)] comm=[$(cat /proc/$dc_pid/comm 2>/dev/null)]" > /dev/kmsg 2>/dev/null
        echo "drc-DROPCACHES-HUNG round=$round rank=$R why=overran bound_s=$DRC_DC_BOUND_S ms=$drc_dc_ms pid=$dc_pid" >&2
        # what the drop is blocked on at the moment the bound expires: the writer's stack (and its
        # children's), to kmsg and to the row's evidence, then every blocked task on the node
        # (sysrq w on this guest) and the ring that now holds them
        drc_dc_stack "$dc_pid" >> "/root/drc_dchang_r${round}_rank${R}.stack" 2>/dev/null
        while IFS= read -r dcln; do
            echo "mxfs-drc-DCSTACK r=$round rank=$R $dcln" > /dev/kmsg 2>/dev/null
        done < "/root/drc_dchang_r${round}_rank${R}.stack"
        echo w > /proc/sysrq-trigger 2>/dev/null || true
        dmesg > "/root/drc_dchang_r${round}_rank${R}.dmesg" 2>/dev/null || true
        # it may still be running when the next round starts, and its marker lands when it ends
        drc_dc_prev_pid=$dc_pid; drc_dc_prev_st=$dc_st; drc_dc_prev_round=$round
        drc_dc_late="$drc_dc_late ${round}:${drc_dc_t0}"
    else
        rm -f "$drc_dc_mk"
    fi
    if [ -n "$drc_dc_why" ]; then
        DRC_DC_HUNG=$((DRC_DC_HUNG + 1))
        DRC_DC_HUNG_ROUNDS="${DRC_DC_HUNG_ROUNDS}${DRC_DC_HUNG_ROUNDS:+,}r${round}:${drc_dc_why}"
    fi
    echo "mxfs-DRCph r=${round} rank=${R} PHASE=dc-done" > /dev/kmsg 2>/dev/null || true

    # sess63 DECISIVE (zero-kernel-build): log the dir INODE NUMBER this node
    # resolves "$D" to, every round.  If on a readdir-miss the failing peers'
    # dirino DIFFERS from rank1's, the dir path resolves to a DIFFERENT inode
    # incarnation (dentry/iget reuse-coherence bug); if it MATCHES, the loss is
    # an intra-inode dir-block lost-update.  Settles the ambiguity.
    drc_dirino=$(stat -c '%i' "$D" 2>/dev/null)
    echo "mxfs-drc-DIRID round=$round rank=$R dirino=$drc_dirino" > /dev/kmsg 2>/dev/null || true
    # DRC_DIR_BMAP=1 (D-MPATH-ABANDONED-PATH-WRITE-EXECUTES-AFTER-ITS-RETRY-AND-LOSES-ENTRIES; default 0 = as before):
    # rank 1 logs the round's directory block map (xfs_io bmap -v: block ranges in 512-byte units from the XFS data
    # start), so a round that loses entries names the blocks a late write could have overwritten
    # (tests/iotrace_late_writes.py's HAZARD sectors are LUN sectors: add the envelope's xfs_data_offset / 512).
    if [ "${DRC_DIR_BMAP:-0}" = 1 ] && [ "$R" = 1 ]; then
        xfs_io -r -c 'bmap -v' "$D" 2>&1 | head -40 | while IFS= read -r drc_bl; do
            echo "mxfs-drc-DIRBMAP round=$round dirino=$drc_dirino $drc_bl" > /dev/kmsg 2>/dev/null || true
        done
    fi

    # sess6(ccloop): capture the FIRST readdir view to a file — the transient
    # rank1 shortfall heals before the diagnostic re-ls below, erasing the
    # victim names (run82: RDMISS printed missing=[] with count 764/800).
    ls "$D" 2>/dev/null | sort > "/tmp/drc_ls1.$$"
    readdir_cnt=$(grep -c . "/tmp/drc_ls1.$$")
    echo "mxfs-DRCph r=${round} rank=${R} PHASE=ls-done" > /dev/kmsg 2>/dev/null || true
    lookup_fail=0
    missing=""
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        if [ ! -e "$D/$name" ]; then
            lookup_fail=$((lookup_fail + 1))
            [ "${#missing}" -lt 200 ] && missing="$missing $name"
        fi
    done < "/tmp/drc_ls1.$$"
    echo "mxfs-DRCph r=${round} rank=${R} PHASE=lookups-done" > /dev/kmsg 2>/dev/null || true

    # (a) every expected entry present in readdir
    ckeq "drc r${round} r${R} readdir count" "$EXP" "$readdir_cnt"
    # (b) no leaf-hash hole: every listed name is lookup-able
    ckeq "drc r${round} r${R} leaf-hash lookup_fail" "0" "$lookup_fail"
    # (c) content spot-check: own first file + one peer file per node, read
    # cold and compared against the deterministic pattern (no md5 forks).
    content_bad=0
    content_err=0
    content_why=""
    drc_wr_round=0
    for nm in "node${R}_f1" "node$(( (R % T) + 1 ))_f1"; do
        if [ -e "$D/$nm" ]; then
            # the reader's stat of the file it is about to read cold, against the writer's (above):
            # a size, block count or inode number that differs names R2 (unpublished size or
            # data) or a wrong incarnation, whether or not the bytes then compare.  Counting only.
            drc_rst=$(stat -c '%s %b %i' "$D/$nm" 2>/dev/null)
            drc_wn=${nm#node}; drc_wn=${drc_wn%%_*}
            drc_wv=$(coord_get "drc_wst_r${round}_n${drc_wn}" 2 2>/dev/null) || drc_wv=""
            drc_wv=${drc_wv%%$'\n'*}
            if [ -z "$drc_wv" ] || [ "$drc_wv" = none ] || [ -z "$drc_rst" ]; then
                DRC_WR_UNKNOWN=$((DRC_WR_UNKNOWN + 1))
            else
                DRC_WR_CHECKS=$((DRC_WR_CHECKS + 1))
                if [ "$drc_wv" != "$drc_rst" ]; then
                    DRC_WR_DIFF=$((DRC_WR_DIFF + 1)); drc_wr_round=$((drc_wr_round + 1))
                    echo "mxfs-drc-WRDIFF round=$round rank=$R name=$nm writer=[$drc_wv] reader=[$drc_rst] (size blocks ino)" > /dev/kmsg 2>/dev/null
                fi
            fi
            # The cold read happens ONCE, into tmpfs, and that one read is what is compared and, on a
            # failure, kept: a re-read after the fact can return other bytes (a healed cache, a
            # rewritten block) and must never stand in for the failing read.  cmp_rc keeps cmp's
            # meaning: 1 = the bytes differ, 2 = the open or read failed (its error text is the
            # failing read's own stderr).
            drc_rd="/dev/shm/drc_rd.$$"
            if cat "$D/$nm" > "$drc_rd" 2> "$drc_rd.err"; then
                cmp -s <(drc_pat "$nm" "$round") "$drc_rd"
                cmp_rc=$?
            else
                cmp_rc=2
            fi
            if [ "$cmp_rc" != 0 ]; then
                content_bad=$((content_bad + 1))
                # D-32CAWMPATH-DIR-REUSE-ROUND7-RANK9-FAILED-WITH-READDIR-AND-LOOKUPS-WHOLE: the only
                # record of the original content failure said content_bad, which counts wrong bytes
                # (cmp 1) and an open/read error (cmp 2: ESTALE, EIO) alike.  Say which, and what was
                # read: the error text, the size and inode stat now reports, and the first line
                # (round 6 vs 7 content and a 28 vs 32 KiB size tell a stale incarnation, a stale
                # size and stale data apart).  Logging only; the verdict is unchanged.
                drc_cerr=$(head -1 "$drc_rd.err" 2>/dev/null | tr -c '[:print:]' ' ' | cut -c1-120)
                drc_csz=$(stat -c '%s ino=%i' "$D/$nm" 2>&1 | head -1 | cut -c1-80)
                drc_chead=$(head -c 40 "$drc_rd" 2>/dev/null | tr -c '[:print:]' '.')
                [ "$cmp_rc" = 2 ] && content_err=$((content_err + 1))
                # the first failing read's kind rides the ROUND_FAIL reason: the board keeps only that
                # reason, cut at 400 characters, and the original record lost everything else
                [ -z "$content_why" ] && content_why="${nm}:cmp_rc=${cmp_rc}:size=${drc_csz%% *}:err=$(printf %s "$drc_cerr" | cut -c1-40 | tr ' ' '_')"
                echo "mxfs-drc-CONTENT round=$round rank=$R name=$nm MISMATCH cmp_rc=$cmp_rc want_size=$(( ((round % 8) + 1) * 4096 )) size=[$drc_csz] head=[$drc_chead] err=[$drc_cerr]" > /dev/kmsg 2>/dev/null
                echo "drc-CONTENT round=$round rank=$R name=$nm MISMATCH cmp_rc=$cmp_rc size=[$drc_csz] head=[$drc_chead] err=[$drc_cerr]" >&2
                drc_content_forensics "$nm"
            fi
            rm -f "$drc_rd" "$drc_rd.err"
        fi
    done
    ckeq "drc r${round} r${R} content sample" "0" "$content_bad"
    # every file this rank wrote, read from the LUN outside the filesystem (drc_platter_check above);
    # in the background while the round's other checks run, collected before the verify barrier
    if [ -n "$DRC_PDEV" ]; then
        drc_platter_check &
        drc_pl_pid=$!
    fi

    # Block exclusivity, every round, rank 1 only (counting only; no verdict reads it): after the
    # cold reload, the extent maps of every file in the round must claim disjoint physical blocks.
    # Two live files sharing a block is an allocator or extent-ownership fault that wrong content
    # needs no other cause for, and it is visible here even in a round whose sampled reads matched.
    # It runs in the background while the peers verify, and rank 1 collects it before its rm, so
    # the files are all still live and the round's pace (a 100 s time box) is not charged for it.
    drc_xo_pid=""
    if [ "$R" = 1 ]; then
        ( drc_xover_check "round=$round rank=$R view=rank1" "$D"/node*_f*
          echo "$DRC_XO_PAIRS" > "/dev/shm/drc_xo.$$" ) &
        drc_xo_pid=$!
    fi

    # sess28: on a readdir SHORTFALL, log exactly which expected names are
    # absent from readdir (the dir-DATA-block content loss) — distinguishes
    # which node's entries were dropped and the contiguity pattern.
    if [ "$readdir_cnt" != "$EXP" ]; then
        for rr in $(seq 1 "$T"); do for ii in $(seq 1 "$NFILES"); do
            echo "node${rr}_f${ii}"; done; done | sort > "/tmp/drc_exp.$$"
        # sess6: FIRST-view missing set (the transient's true victims), plus
        # a re-ls diff to show whether/what healed in the interim.
        rdmiss0=$(comm -13 "/tmp/drc_ls1.$$" "/tmp/drc_exp.$$" | tr '\n' ' ')
        echo "mxfs-drc-RDMISS0 round=$round rank=$R readdir=$readdir_cnt missing_first_view=[$rdmiss0]" > /dev/kmsg 2>/dev/null
        # sess10(a9a03929): P10-DIRDUMP — magic-name lookup makes the kernel
        # dump every data block of $D (in-core cached image vs coherent
        # platter read, active counts + buffer/DLM state) WITHOUT touching
        # the dir's coherency state.  Fired at the miss, before the re-ls.
        [ -e "$D/.mxfs_dirdump1" ] 2>/dev/null || true
        # sess12(a9a03929): raw platter capture of every data block the dump
        # just enumerated (P10-DIRDUMP-BLK prints lba= = envelope-adjusted
        # device sector).  The r7 node1_f17.md5 loss proved the final durable
        # image is INTERNALLY inconsistent (walk misses the entry, exact-offset
        # lookup finds it) — only the raw bytes name which prior entry/unused
        # header swallowed it.  O_DIRECT so we read the platter, not the cache.
        drc_dino=$(stat -c %i "$D" 2>/dev/null)
        drc_bd="/root/drc_blkdump_r${round}_rank${R}"
        mkdir -p "$drc_bd" 2>/dev/null
        dmesg | grep "P10-DIRDUMP-BLK ino=${drc_dino} " | tail -32 | \
          grep -oE "daddr=[0-9]+ lba=[0-9]+" | sort -u | while read -r dl; do
            dd_daddr=${dl%% *}; dd_daddr=${dd_daddr#daddr=}
            dd_lba=${dl##* }; dd_lba=${dd_lba#lba=}
            dd if="${MXFS_DEV:-/dev/sda}" of="$drc_bd/blk_${dd_daddr}.bin" \
               bs=512 skip="$dd_lba" count=8 iflag=direct 2>/dev/null || true
        done
        # sess13: journald rotates in ~85s under probe volume, losing the
        # P10-DIRDUMP / DLMTR ring output for early rounds by the time the
        # host pulls kernlogs.  Snapshot the ring buffer NOW, at the miss,
        # into the blkdump dir (pulled into the artifact by run.sh).
        dmesg | tail -n 6000 > "$drc_bd/dmesg_at_rdmiss.txt" 2>/dev/null || true
        ls "$D" 2>/dev/null | sort > "/tmp/drc_got.$$"
        rdmiss=$(comm -13 "/tmp/drc_got.$$" "/tmp/drc_exp.$$" | tr '\n' ' ')
        echo "mxfs-drc-RDMISS round=$round rank=$R readdir=$readdir_cnt missing_from_readdir=[$rdmiss]" > /dev/kmsg 2>/dev/null
        echo "drc-RDMISS round=$round rank=$R missing_first_view=[$rdmiss0] missing_from_readdir=[$rdmiss]" >&2
        # sess60 DIAGNOSTIC (does NOT change pass/fail): classify each
        # readdir-missing name — is it directly lookup-able (leaf-hash present =
        # enumeration miss / leaf-data divergence) or ENOENT (durable data
        # loss)?  And does a 2nd readdir show it (transient stale-block)?
        for nm in $rdmiss0; do
            if [ -e "$D/$nm" ]; then st=LOOKUP_OK; else st=LOOKUP_ENOENT; fi
            if ls "$D" 2>/dev/null | grep -qx "$nm"; then rr=REREAD_SHOWS; else rr=REREAD_MISS; fi
            echo "mxfs-drc-CLASS round=$round rank=$R name=$nm $st $rr" > /dev/kmsg 2>/dev/null
        done
        # sess10(a9a03929): second dump AFTER the lookup classification — the
        # delta vs .mxfs_dirdump1 shows whether the lookups healed the view.
        [ -e "$D/.mxfs_dirdump2" ] 2>/dev/null || true
        rm -f "/tmp/drc_got.$$" "/tmp/drc_exp.$$"
        # sess41: dump the in-kernel dir-landing ring NOW (overhead-free during
        # the run; printed only on this fail) so the failing round's COMPLETE
        # landing order is in the snapshot below.
        echo 1 > /sys/module/mxfs/parameters/dland_dump 2>/dev/null || true
        # sess61: snapshot the kernel ring at the FAILURE MOMENT, before the
        # next round's create wave spams P60-LBMAP et al out of the buffer.
        dmesg > "/root/drc_fail_r${round}_rank${R}.dmesg" 2>/dev/null || true
    fi

    if [ "$readdir_cnt" != "$EXP" ] || [ "$lookup_fail" != 0 ] || [ "$content_bad" != 0 ]; then
        echo "mxfs-drc-FAIL round=$round rank=$R readdir=$readdir_cnt exp=$EXP lookup_fail=$lookup_fail missing=[$missing] dc=${drc_dc_why:-ok}" > /dev/kmsg 2>/dev/null
        echo "drc round=$round rank=$R readdir=$readdir_cnt/$EXP lookup_fail=$lookup_fail missing=[$missing]" >&2
        # sess69: persistent fail-round marker (survives kernel-ring rotation),
        # and snapshot the verify-phase ring NOW for this round regardless of
        # whether it was a readdir shortfall or a leaf-hash lookup_fail.
        echo "round=$round rank=$R readdir=$readdir_cnt/$EXP lookup_fail=$lookup_fail missing=[$missing]" >> /root/drc_failrounds.txt
        dmesg > "/root/drc_failverify_r${round}_rank${R}.dmesg" 2>/dev/null || true
        # sess8 FAIL-FAST: a failed round ends the test NOW.  The old loop
        # ran every remaining round after a failure — a wedged cluster then
        # burned 20+ minutes of cascading barrier timeouts before reporting.
        echo "mxfs-DRCph r=${round} rank=${R} PHASE=verify-done" > /dev/kmsg 2>/dev/null || true
        echo "drc-WRSTAT rank=$R checks=$DRC_WR_CHECKS diff=$DRC_WR_DIFF unknown=$DRC_WR_UNKNOWN round_diff=$drc_wr_round" >&2
        # the failing round's platter reading is the attribution this round needs: finish it first
        drc_platter_collect
        echo "mxfs-drc-PLATSTAT rank=$R checks=$DRC_PL_CHECKS bad=$DRC_PL_BAD unmapped=$DRC_PL_UNM dev=${DRC_PDEV:-none}" > /dev/kmsg 2>/dev/null || true
        # dc= says whether this round's reads were cold: a failure in a round whose drop hung is
        # still a filesystem result, but one read beside an eviction that had not ended
        coord_signal_abort "ROUND_FAIL rank=${R} round=${round} readdir=${readdir_cnt}/${EXP} lookup_fail=${lookup_fail} content_bad=${content_bad} content_err=${content_err} first_bad=[${content_why}] wrdiff=${drc_wr_round} dc=${drc_dc_why:-ok}"
        drc_stall_counts
        coord_done FAIL
        finish
        exit 1
    fi

    drc_platter_collect
    echo "mxfs-DRCph r=${round} rank=${R} PHASE=verify-done" > /dev/kmsg 2>/dev/null || true
    drc_barrier "drc_r${round}_vr"

    # Reuse stressor: rank 1 frees the whole dir (inode + leaf/data daddrs) so
    # the next round reallocs and reuses them.  This is the exact op that has
    # hung D-state cluster-wide in prior runs (rm stuck in xfs_buf_iowait,
    # confirmed live 2026-07-11 run61b) — bounded + hang-detected rather than
    # left to block this node (and, via cascading barrier timeouts, all
    # other peers) for the full per-run timeout with zero RESULT lines
    # anywhere.
    if [ "$R" = 1 ]; then
        if [ -n "$drc_xo_pid" ]; then
            wait "$drc_xo_pid"
            drc_xo_n=$(cat "/dev/shm/drc_xo.$$" 2>/dev/null)
            DRC_XOVER=$((DRC_XOVER + ${drc_xo_n:-0}))
            rm -f "/dev/shm/drc_xo.$$"
        fi
        # sess9: no sync after rm — next round's mkdir/creates re-coordinate
        # through the DLM regardless; same rationale as the mkdir sync drop.
        if run_bounded "drc-rm-r${round}" "$DRC_HANG_THRESHOLD_S" rm -rf "$D"; then
            :
        else
            dmesg > "/root/drc_hang_rm_r${round}_rank${R}.dmesg" 2>/dev/null || true
            coord_signal_abort "SYSCALL_HANG rank=${R} op=rm-rf round=${round}"
            finish_hang rm-rf "round=${round} dir=${D}"
            exit 1
        fi
    fi
    echo "mxfs-DRCph r=${round} rank=${R} PHASE=rm-done" > /dev/kmsg 2>/dev/null || true
    drc_barrier "drc_r${round}_cl"
    rounds_done=$((rounds_done + 1))
done

# Pace assertion (budget): the time box must have fit at least MIN_ROUNDS
# full reuse cycles.  Slower than that IS the failure — reported in seconds,
# not discovered after 24 slow rounds.
drc_elapsed=$(( $(date +%s) - drc_t0 ))
ckeq "drc rounds_done>=${MIN_ROUNDS} (${rounds_done} in ${drc_elapsed}s)" \
     "1" "$(( rounds_done >= MIN_ROUNDS ? 1 : 0 ))"

drc_stall_counts
# the writer-vs-reader stat totals for this rank (counting only; no verdict reads them)
echo "mxfs-drc-WRSTAT rank=$R checks=$DRC_WR_CHECKS diff=$DRC_WR_DIFF unknown=$DRC_WR_UNKNOWN" > /dev/kmsg 2>/dev/null || true
echo "drc-WRSTAT rank=$R checks=$DRC_WR_CHECKS diff=$DRC_WR_DIFF unknown=$DRC_WR_UNKNOWN" >&2
# the out-of-filesystem platter totals for this rank (counting only; no verdict reads them)
echo "mxfs-drc-PLATSTAT rank=$R checks=$DRC_PL_CHECKS bad=$DRC_PL_BAD unmapped=$DRC_PL_UNM dev=${DRC_PDEV:-none}" > /dev/kmsg 2>/dev/null || true
echo "drc-PLATSTAT rank=$R checks=$DRC_PL_CHECKS bad=$DRC_PL_BAD unmapped=$DRC_PL_UNM dev=${DRC_PDEV:-none}" >&2
# an overrun drop that has ended since its round says how long it really took
drc_dc_late_check end
for e in $drc_dc_late; do
    echo "mxfs-drc-DROPCACHES-STILL-RUNNING round=${e%%:*} rank=$R at=end pid=$drc_dc_prev_pid" > /dev/kmsg 2>/dev/null
done
# A round whose drop overran (or began beside an earlier overrun drop) read warm caches: the row
# is DROPCACHES_HUNG, its own state, never PASS and never a coherency FAIL.  A check that failed
# as well (the pace assertion) rides in the reason.
if [ "$DRC_DC_HUNG" -gt 0 ]; then
    coord_done DROPCACHES_HUNG
    finish_state DROPCACHES_HUNG "dc_hung_rounds=${DRC_DC_HUNG} rounds=[${DRC_DC_HUNG_ROUNDS}] bound_s=${DRC_DC_BOUND_S}${FAILED[*]:+ also_failed=[${FAILED[*]}]}"
    exit 1
fi
coord_done "$([ "$FAIL_N" -eq 0 ] && echo PASS || echo FAIL)"
finish
