#!/bin/bash
# scripts/freeze_tools.sh <label> -- build a frozen copy of the offline tools for rig laps.
#
# WHY.  A lap runs the tools from a copy that nothing changes under it: other workers edit
# and rebuild tools/ in the same tree while a queue runs, and a lap must say exactly which
# binaries it measured.  Laps take the copy as MXFS_TOOLS_DIR.
#
# Builds chk_mxfs, mxfs_admin, resize_mxfs, mkfs_mxfs and fua_verify from tools/ with the
# flags tools/Makefile uses, into /mxfs/evidence/tools/<label>.
# Each binary's compiler output goes to <name>.build.log; sources.md5 records what was
# built from.  A label that already exists is refused (a frozen copy is never rebuilt).
# Prints FREEZE_OK dir=<dir> or FREEZE_FAIL <why>; exit 0 / 1.
set -u
LABEL=${1:?label}
cd "$(dirname "$0")/.." || exit 2
OUT=/mxfs/evidence/tools/$LABEL
[ -e "$OUT" ] && { echo "FREEZE_FAIL $OUT exists: a frozen copy is never rebuilt"; exit 1; }
mkdir -p "$OUT" || { echo "FREEZE_FAIL cannot create $OUT"; exit 1; }
VER=$(cat VERSION)
IFS=. read -r MA MI PA <<< "$VER"
CFLAGS="-Wall -Wextra -O2 -Iinclude -DMXFS_VERSION_MAJOR=$MA -DMXFS_VERSION_MINOR=$MI -DMXFS_VERSION_PATCH=$PA"
for t in chk_mxfs mxfs_admin resize_mxfs mkfs_mxfs fua_verify; do
    # shellcheck disable=SC2086
    if ! cc $CFLAGS -o "$OUT/$t" "tools/$t.c" > "$OUT/$t.build.log" 2>&1; then
        echo "FREEZE_FAIL $t did not build: $(tail -3 "$OUT/$t.build.log" | tr '\n' ' ')"
        exit 1
    fi
done
md5sum tools/chk_mxfs.c tools/mxfs_admin.c tools/resize_mxfs.c tools/mkfs_mxfs.c tools/fua_verify.c \
    tools/mxfs_offline.h include/mxfs/mxfs_super.h > "$OUT/sources.md5"
echo "version $VER" >> "$OUT/sources.md5"
warn=$(cat "$OUT"/*.build.log | grep -c 'warning:')
echo "FREEZE_OK dir=$OUT version=$VER warnings=$warn"
