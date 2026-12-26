#!/bin/bash
# release_module_build.sh — build a RELEASED mxfs package's own kernel module for the
# rig's kernel, and keep that package's own userspace tools beside it, so a lap can run
# an old release exactly as a user who installed it would have it.
#
# WHY.  A question of the form "did release X already have this behaviour?" (an
# old-build reproduction, the first step of a bisection over releases) needs the old
# release's module AND its own mkfs/chk: today's mkfs may write a format the old module
# never knew.  A released .deb carries both: prebuilt tools in usr/sbin and the module's
# source for DKMS in usr/src/mxfs-<v>.  This script does what DKMS does on install
# (dkms.conf: make -C <kernel build dir> M=<source> modules), nothing more.
#
# NOT A COPY OF THE TREE.  No checkout, clone or sibling of the source tree is made:
# the package's files are unpacked into a fresh mktemp directory under /tmp, the
# module is built there, and the directory is deleted on exit whatever happens.  Only
# the built .ko and the package's prebuilt tools persist, under
# /mxfs/evidence/releases/<v>/ (the path the rig nodes read alike, as for
# /mxfs/evidence/modules).  No edit can be staged in it.
#
# Usage: scripts/release_module_build.sh <version> [<kernel release>]
#   <version>          a directory dist/<version>/ holding mxfs_<version>_amd64.deb
#   <kernel release>   default: this host's (clyde builds the rig's modules; the rig
#                      guests run the same kernel, which run.sh checks by vermagic)
# Output: /mxfs/evidence/releases/<v>/mxfs.ko, /mxfs/evidence/releases/<v>/sbin/*,
#         /mxfs/evidence/releases/<v>/build.log, and one line:
#   RESULT: PASS build version=<v> srcversion=<s> sha256=<16> vermagic=<k> warnings=<n> ko=<path> tools=<dir>
# (the 'RESULT: PASS build ... ko=' shape tests/lap_queue.sh pins as MXFS_KO.)
# Budget: the tree's full module build measured 33 s at -j16 on clyde; unpacking
# ~3.5 MB is under a second.  Bound a caller at 300 s.
set -u
cd "$(dirname "$0")/.." || exit 2
V=${1:?usage: scripts/release_module_build.sh <version> [<kernel release>]}
KREL=${2:-$(uname -r)}
DEB="dist/$V/mxfs_${V}_amd64.deb"
KDIR="/lib/modules/$KREL/build"
OUT="/mxfs/evidence/releases/$V"
[ -f "$DEB" ] || { echo "RESULT: FAIL build version=$V: no package $DEB"; exit 1; }
[ -d "$KDIR" ] || { echo "RESULT: FAIL build version=$V: no kernel build dir $KDIR"; exit 1; }
work=$(mktemp -d /tmp/mxfs_relbuild.XXXXXX) || { echo "RESULT: FAIL build version=$V: mktemp"; exit 1; }
cleanup() { rm -rf -- "$work"; }
trap cleanup EXIT
dpkg-deb -x "$DEB" "$work/pkg" || { echo "RESULT: FAIL build version=$V: dpkg-deb -x $DEB"; exit 1; }
src="$work/pkg/usr/src/mxfs-$V"
[ -f "$src/dkms.conf" ] || { echo "RESULT: FAIL build version=$V: package has no usr/src/mxfs-$V/dkms.conf"; exit 1; }
pv=$(sed -n 's/^PACKAGE_VERSION="\(.*\)"/\1/p' "$src/dkms.conf")
[ "$pv" = "$V" ] || { echo "RESULT: FAIL build version=$V: dkms.conf names PACKAGE_VERSION=$pv"; exit 1; }
mkdir -p "$OUT/sbin" || { echo "RESULT: FAIL build version=$V: cannot create $OUT"; exit 1; }
blog="$OUT/build.log"
make -C "$KDIR" M="$src" -j"$(nproc)" modules > "$blog" 2>&1
rc=$?
warn=$(grep 'warning:' "$blog" | grep -vc 'compiler differs\|Clock skew')
grep -E 'warning:|error:' "$blog" | grep -v 'compiler differs\|Clock skew' | head -20
[ "$rc" = 0 ] && [ -f "$src/mxfs.ko" ] || { echo "RESULT: FAIL build version=$V rc=$rc (log $blog)"; exit 1; }
cp -f "$src/mxfs.ko" "$OUT/mxfs.ko" && chmod 0644 "$OUT/mxfs.ko" || { echo "RESULT: FAIL build version=$V: cannot copy the module to $OUT"; exit 1; }
for t in "$work"/pkg/usr/sbin/*; do
    [ -f "$t" ] && [ ! -L "$t" ] && cp -f "$t" "$OUT/sbin/" && chmod 0755 "$OUT/sbin/$(basename "$t")"
done
# the tree's scripts call tools/mkfs_mxfs; the package installs it as mkfs.mxfs
[ -f "$OUT/sbin/mkfs.mxfs" ] && ln -sf mkfs.mxfs "$OUT/sbin/mkfs_mxfs"
mv=$(modinfo -F version "$OUT/mxfs.ko" 2>/dev/null)
sv=$(modinfo -F srcversion "$OUT/mxfs.ko" 2>/dev/null)
vm=$(modinfo -F vermagic "$OUT/mxfs.ko" 2>/dev/null | awk '{print $1}')
sha=$(sha256sum "$OUT/mxfs.ko" | cut -c1-16)
# Releases before MODULE_VERSION was added (0.89.77 has none) carry no version in the
# module: the package's own VERSION file, checked above against dkms.conf, names it, and
# the srcversion and sha256 identify the file.  Warnings are counted, not refused: an old
# source on today's compiler warns where its release build did too (0.89.77: 339, every
# one 'declaration does not declare anything' at xfs_inode.h:392 or an unused variable).
pver=$(cat "$src/VERSION" 2>/dev/null)
vsrc=module
if [ -z "$mv" ] && [ "$pver" = "$V" ]; then mv="$V"; vsrc=package-VERSION; fi
{ echo "package=$DEB sha256=$(sha256sum "$DEB" | awk '{print $1}')"
  echo "built=$(date -u +%FT%TZ) kernel=$KREL version=$mv (from $vsrc) srcversion=$sv sha256=$sha warnings=$warn"
  ( cd "$OUT/sbin" && sha256sum -- * 2>/dev/null ); } > "$OUT/BUILD"
if [ "$mv" = "$V" ] && [ "$vm" = "$KREL" ] && [ -n "$sv" ]; then
    echo "RESULT: PASS build version=$mv srcversion=$sv sha256=$sha vermagic=$vm warnings=$warn ko=$OUT/mxfs.ko tools=$OUT/sbin"
    exit 0
fi
echo "RESULT: FAIL build version=$mv (want $V) vermagic=$vm (want $KREL) srcversion=$sv"
exit 1
