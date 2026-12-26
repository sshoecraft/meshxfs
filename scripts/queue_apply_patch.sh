#!/bin/bash
# queue_apply_patch.sh -- apply a held module patch to the tree as a lap-queue step.
#
# WHY IT IS A QUEUE STEP.  A queue that builds the tree describes, in its
# header's READ, what that build contains.  A module change written while such
# a queue is waiting must not reach its build, so it is held as a patch (under
# /mxfs/evidence/, named for the queue that tests it) and applied by this step,
# placed in the chain right after the last queue that must not see it and
# ahead of the first that must.  Nothing else changes the tree between queues,
# so the patch lands exactly where the chain puts it, whoever is watching.
#
# Steps: a dry run (patch --dry-run) refuses unless every file the patch names
# still has the content it was written against; the patch is applied; every
# module .c file it changes is compiled for syntax and type errors with the
# flags of its kbuild record (tools/kbuild_syntax_check.sh: no object, no
# mxfs.ko, nothing under a running lap); TESTS names user-mode test programs
# under tests/tauth to build there and run.  A failure after the apply reverts
# it (patch -R), so the tree the next queue builds is either the patched one,
# checked, or exactly the one before.
#
# Usage: [TESTS="stale_image_release_test ..."] scripts/queue_apply_patch.sh <patch>
# Prints PATCH_APPLIED / PATCH_REVERTED lines and RESULT: PASS|FAIL.
# Exit: 0 applied and checked, 1 not applied (the tree as before), 2 usage.
# Bound (derived): dry run and apply 2 s; the syntax checks run together, the
# slowest a whole compile of dlm/v5_mount.c (30,000 lines; the five files of
# /mxfs/evidence/rcb1.patch together took under 60 s on clyde); a tauth
# program's build from the tree ~40 s and stale_image_release_test's run 27 s.
# 300 s covers the patch's own check; a queue line adds its TESTS' runs.
set -u
PATCH=${1:?usage: scripts/queue_apply_patch.sh <patch>}
cd "$(dirname "$0")/.." || exit 2
[ -r "$PATCH" ] || { echo "RESULT: FAIL no patch $PATCH"; exit 2; }
psum=$(sha256sum "$PATCH" | cut -c1-16)
files=$(grep -a '^+++ b/' "$PATCH" | sed 's#^+++ b/##; s#[[:space:]].*##')
[ -n "$files" ] || { echo "RESULT: FAIL $PATCH names no file"; exit 2; }
echo "PATCH $PATCH sha256=$psum files: $(echo $files)"
if ! out=$(patch -p1 --dry-run --forward < "$PATCH" 2>&1); then
    echo "$out" | tail -5
    echo "RESULT: FAIL the patch does not apply to the tree as it is (dry run); nothing changed"
    exit 1
fi
if ! out=$(patch -p1 --forward < "$PATCH" 2>&1); then
    echo "$out" | tail -5
    patch -p1 -R --forward < "$PATCH" > /dev/null 2>&1
    echo "RESULT: FAIL the patch failed to apply after a clean dry run; reverted"
    exit 1
fi
echo "PATCH_APPLIED $(date -u +%FT%TZ)"
revert() {
    if patch -p1 -R --forward < "$PATCH" > /dev/null 2>&1; then
        echo "PATCH_REVERTED $(date -u +%FT%TZ): $1"
    else
        echo "PATCH_REVERT_FAILED $(date -u +%FT%TZ): $1 -- the tree holds the patch, unchecked"
    fi
    echo "RESULT: FAIL $1"
    exit 1
}
d=$(mktemp -d "${TMPDIR:-/tmp}/queue_apply_patch.XXXXXX") || revert "no scratch directory"
pids=""
for f in $files; do
    case "$f" in
        dlm/*.c|xfs/*.c|xfs/libxfs/*.c|pal/*.c|pal/linux/*.c|mxfs_clayer/*.c|*.c)
            case "$f" in tests/*|tools/*) continue ;; esac
            ( tools/kbuild_syntax_check.sh "$f" > "$d/$(echo "$f" | tr / _).syn" 2>&1; echo $? > "$d/$(echo "$f" | tr / _).rc" ) &
            pids="$pids $!" ;;
    esac
done
for p in $pids; do wait "$p"; done
bad=""
for r in "$d"/*.rc; do
    [ -e "$r" ] || continue
    f=$(basename "$r" .rc)
    rc=$(cat "$r"); n=$(wc -l < "$d/$f.syn")
    echo "SYNTAX $f rc=$rc diagnostics=$n"
    [ "$rc" = 0 ] && [ "$n" = 0 ] || { bad="$bad $f"; head -5 "$d/$f.syn"; }
done
[ -z "$bad" ] || revert "syntax check failed:$bad"
for t in ${TESTS:-}; do
    if ! make -C tests/tauth "$t" > "$d/$t.make" 2>&1; then
        tail -5 "$d/$t.make"
        revert "tests/tauth $t did not build"
    fi
    out=$(cd tests/tauth && timeout 120 "./$t" 2>&1 | tail -1)
    echo "TEST $t: $out"
    case "$out" in *"RESULT PASS"*) ;; *) revert "tests/tauth $t did not pass" ;; esac
done
for f in $files; do echo "FILE $f sha256=$(sha256sum "$f" | cut -c1-16)"; done
echo "RESULT: PASS $PATCH applied and checked ($(echo $files | wc -w) files)"
exit 0
