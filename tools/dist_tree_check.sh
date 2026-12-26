#!/bin/bash
# tools/dist_tree_check.sh — is dist/<version> a build of THIS tree?
#
# dist/<version> holds the release packages scripts/release.sh built, and a
# SHA256SUMS only proves the packages are the ones release.sh wrote, not which
# source it wrote them from.  tests/full_verify.sh reused a dist/0.90.134 built
# on 2026-10-21 for the platform rounds of 2026-10-25: the DKMS source in its
# .deb had MXFS_DISKLOCK_SCSI_DEAD_THRESHOLD 17 where the tree had 6, and 30+
# module sources differed, so every packaged round and hung-node test of that
# run verified four-day-old code, and release.sh --publish would have shipped
# it (D-FULL-VERIFY-REUSES-A-DIST-BUILT-FROM-ANOTHER-TREE-FOR-THE-PLATFORM-ROUNDS).
#
# The check: the module source the .deb installs under /usr/src/mxfs-<version>
# against the tree, both ways: every packaged file that has a tree counterpart
# is byte-identical to it, and every .c/.h the tree has in a directory the
# package ships is in the package.  Files the build generates (dkms.conf) have
# no tree counterpart and are counted, not compared.
#
# Usage: tools/dist_tree_check.sh <version>
# Exit: 0 the package is this tree's source; 1 it is not (the differences are
# listed); 2 no package to check.
set -u
V=${1:?usage: $0 <version>}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
DEB="$HERE/dist/$V/mxfs_${V}_amd64.deb"
[ -f "$DEB" ] || { echo "dist_tree_check: no $DEB"; exit 2; }
X=$(mktemp -d) || exit 2
trap 'rm -rf -- "$X"' EXIT
timeout 120 dpkg-deb -x "$DEB" "$X" || { echo "dist_tree_check: cannot extract $DEB"; exit 2; }
S="$X/usr/src/mxfs-$V"
[ -d "$S" ] || { echo "dist_tree_check: $DEB installs no /usr/src/mxfs-$V"; exit 2; }
differ=() missing=() generated=0 same=0
while IFS= read -r f; do
    if [ ! -e "$HERE/$f" ]; then
        generated=$((generated + 1))
    elif cmp -s "$S/$f" "$HERE/$f"; then
        same=$((same + 1))
    else
        differ+=("$f")
    fi
done < <(cd "$S" && find . -type f | sed 's|^\./||' | sort)
while IFS= read -r d; do
    for f in "$HERE/$d"/*.c "$HERE/$d"/*.h; do
        [ -f "$f" ] || continue
        r=${f#"$HERE"/}
        [ -e "$S/$r" ] || missing+=("$r")
    done
done < <(cd "$S" && find . -mindepth 1 -type d | sed 's|^\./||' | sort)
echo "dist_tree_check $V: $same identical, ${#differ[@]} differ, ${#missing[@]} in the tree but not the package, $generated generated (no tree counterpart)"
for f in "${differ[@]:0:20}"; do echo "  differs: $f"; done
[ "${#differ[@]}" -gt 20 ] && echo "  ... and $(( ${#differ[@]} - 20 )) more"
for f in "${missing[@]:0:20}"; do echo "  not packaged: $f"; done
[ "${#missing[@]}" -gt 20 ] && echo "  ... and $(( ${#missing[@]} - 20 )) more"
[ "${#differ[@]}" = 0 ] && [ "${#missing[@]}" = 0 ]
