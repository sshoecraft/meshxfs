#!/bin/bash
# queue_build_module.sh — build mxfs.ko in the tree as a lap-queue step.
#
# WHY IT IS A QUEUE STEP.  Every rig lap's prep insmods the tree's mxfs.ko, so
# the module may only be rebuilt while no lap queue is running.  A new build
# that must follow a running queue therefore goes at the head of the next
# queue (chained with tests/lap_queue_chain.sh): nothing can start the laps
# on the old module, and nothing can rebuild under a lap.
#
# Prints the version and srcversion it built and a RESULT line the queue log
# carries, ending 'ko=<path>': the saved copy of this build, which
# tests/lap_queue.sh then exports as MXFS_KO to the queue's later laps, so they
# deploy this build whatever another worker's build does to the tree's file.
# Budget: a full rebuild measured 33 s at -j16 on clyde; bound 300.
#
# ONE BUILD AT A TIME.  Queues that start together (several chained on the same
# log) each run this as line 1, in the same tree.  Two concurrent 'make modules'
# can link or copy a half-built mxfs.ko and pin it as MXFS_KO.  So the make, the
# warning scan and the copy run under an exclusive flock on
# /mxfs/evidence/.queue_build_module.lock, and each invocation writes its own build
# log (/mxfs/evidence/queue_build_module.<random>.log, named on the BUILDLOG
# line; /mxfs/evidence/queue_build_module.log is then a copy of the newest one).
# The lock wait is printed (LOCKWAIT s=<n>).  It is bounded at 240 s: the queue
# line's own bound is 300 s and the build itself takes ~33 s, so a wait past that
# could not finish inside the line anyway; a refused lock prints RESULT: FAIL.
#
# MXFS_KCFLAGS (default none) is handed to the kernel build as KCFLAGS, for a
# control build that compiles a test switch in
# (MXFS_KCFLAGS=-DMXFS_TEST_NO_THREAD_REAP).  The flags are not part of the
# srcversion, so a control build and the build it is compared with carry the
# same one: the RESULT line names the flags and the file's sha256, which is
# what tells two such builds apart.  A change of flags rebuilds every object,
# so the build after a control build is a whole one again.
#
# Usage: [MXFS_KCFLAGS=...] scripts/queue_build_module.sh
set -u
cd "$(dirname "$0")/.." || exit 2
LOCK=/mxfs/evidence/.queue_build_module.lock
LOCK_WAIT_S=240
blog=$(mktemp /mxfs/evidence/queue_build_module.XXXXXX.log) || { echo "RESULT: FAIL build cannot create a build log under /mxfs/evidence"; exit 1; }
echo "BUILDLOG $blog"
exec 9> "$LOCK" || { echo "RESULT: FAIL build cannot open the build lock $LOCK"; exit 1; }
t0=$(date +%s)
if ! flock -w "$LOCK_WAIT_S" 9; then
    echo "LOCKWAIT s=$(( $(date +%s) - t0 )) refused"
    echo "RESULT: FAIL build lock $LOCK not taken within ${LOCK_WAIT_S} s (another build held it)"
    exit 1
fi
echo "LOCKWAIT s=$(( $(date +%s) - t0 ))"
make modules -j"$(nproc)" ${MXFS_KCFLAGS:+KCFLAGS="$MXFS_KCFLAGS"} > "$blog" 2>&1
rc=$?
warn=$(grep 'warning:' "$blog" | grep -vc 'compiler differs\|Clock skew')
grep -E 'warning:|error:' "$blog" | grep -v 'compiler differs\|Clock skew' | head -20
cp -f "$blog" /mxfs/evidence/queue_build_module.log 2>/dev/null
# every module a queue builds is kept: the next build overwrites the tree's
# file and the next prep overwrites the copy on the nodes, and the return
# addresses of a guest's panic can only be read against the file that ran.
# The copy is taken at once, still under the lock, and every identity below is
# read from the COPY: a build by hand outside this script can still replace the
# tree's mxfs.ko at any moment, and the queue deploys this copy
# (tests/lap_queue.sh pins it as MXFS_KO for its later laps), so the RESULT must
# describe exactly the file it names.
mkdir -p /mxfs/evidence/modules
ko=""
# the copy's name ends in .ko: modinfo takes a path without that suffix for a
# module name and reads nothing ("Module ... not found"), which left version and
# srcversion empty, failed the RESULT and pinned no copy (lapq_phr1 line 1)
tmpko=$(mktemp --suffix=.ko /mxfs/evidence/modules/.build.XXXXXX) && cp mxfs.ko "$tmpko" 2>/dev/null || tmpko=""
flock -u 9
exec 9>&-
v=$(modinfo -F version "${tmpko:-mxfs.ko}" 2>/dev/null)
sv=$(modinfo -F srcversion "${tmpko:-mxfs.ko}" 2>/dev/null)
sha=$(sha256sum "${tmpko:-mxfs.ko}" 2>/dev/null | cut -c1-16)
# an object that lost objtool's rewrite links cleanly (rc 0, no warning) and panics
# every node that loads it with dyndbg=+p
if [ "$rc" = 0 ] && ! tools/ko_jump_label_check.py "${tmpko:-mxfs.ko}"; then
    echo "BAD MODULE: static-branch sites were not rewritten (above); remove the objects they are in and build again"
    rc=99
fi
if [ "$rc" = 0 ] && [ -n "$sha" ] && [ -n "$tmpko" ]; then
    ko="/mxfs/evidence/modules/mxfs_${v}_${sha}.ko"
    mv -f "$tmpko" "$ko" && chmod 0644 "$ko"
else
    rm -f "${tmpko:-/nonexistent}"
fi
if [ "$rc" = 0 ] && [ "$warn" = 0 ] && [ "$v" = "$(cat VERSION)" ] && [ -n "$ko" ]; then
    echo "RESULT: PASS build version=$v srcversion=$sv sha256=$sha kcflags=[${MXFS_KCFLAGS:-}] warnings=0 ko=$ko"
    exit 0
fi
echo "RESULT: FAIL build rc=$rc version=$v (VERSION $(cat VERSION)) srcversion=$sv sha256=$sha kcflags=[${MXFS_KCFLAGS:-}] warnings=$warn"
exit 1
