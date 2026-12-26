#!/bin/bash
#
# MeshXFS — build every release package, and optionally publish a GitHub release
#
# Usage: scripts/release.sh [--publish] [--notes-file FILE]
#        scripts/release.sh --publish --version V [--notes-file FILE]
#
# A release is: fix the filesystem defects that block it, run the release
# verification once on the finished tree, and publish if it passed.  --publish
# refuses unless tools/release_status.py --gate passes: every row of the
# release table Ready on this build (its boards PASS, its runs PASS) and no
# filesystem defect rated integrity or stability open on any of its
# configurations or on the default install path.
#
# Builds into dist/<version>/:
#   mxfs_<v>_amd64.deb              Debian / Ubuntu / Proxmox (DKMS + tools)
#   pve-storage-mxfs_<v>_all.deb    Proxmox VE storage plugin
#   mxfs-<v>-1.el9.x86_64.rpm       RHEL / AlmaLinux / Rocky 9 (DKMS + tools)
#   SHA256SUMS                      every published package
#
# Each package is built on a lab VM of the OLDEST distribution it targets,
# built here with mkosimage, never on the host and never in a container
# (scripts/vm_package_build.sh).  The userspace tools are linked against the
# build system's glibc and refuse to start on an older one: built on the
# Ubuntu 24.04 host, mkfs.mxfs and chk_mxfs require GLIBC_2.38, which
# Debian 12 (2.36) and RHEL 9 (2.34) do not have.  The .debs are built on
# the debian12 node (Debian 12+, Ubuntu 24.04+, Proxmox VE 9), the .rpm on
# the rhel9 node.  Until 0.90.130 they were built in docker containers from
# downloaded images (debian:bookworm, almalinux:8).
#
# Before anything else, tools/release_text_check.py must pass: the README, the
# manual pages, the module-options file and the module's parameter text are
# checked against the release data, and a disagreement stops the run.
#
# --publish creates GitHub release v<version> on sshoecraft/meshxfs with the
# packages attached.  If dist/<version>/ already holds a build, --publish
# checks it against its SHA256SUMS and publishes it without rebuilding.  Release notes are this version's CHANGELOG.md section
# unless --notes-file is given.  Commit and push first: the tag is created
# on the remote's main.
#
# --version V publishes the existing build in dist/V/ when the tree has
# already moved on to a later VERSION (work committed after V was verified).
# It never builds: the source that made dist/V/ is no longer the tree's, so a
# build now would be a different, unverified package carrying V's number.
#
# --target COMMIT tags the release on that pushed commit instead of main.
# With --version, name the commit V was built and verified from, so the tag's
# source is the packages' source and not the later work on main.
#

set -e

SRCDIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$SRCDIR/packaging/common.sh"

REPO="sshoecraft/meshxfs"

publish=0
notes=""
version=""
target=main
while [ $# -gt 0 ]; do
    case "$1" in
        --publish) publish=1 ;;
        --notes-file) notes="$2"; shift ;;
        --version) version="$2"; shift ;;
        --target) target="$2"; shift ;;
        *) echo "usage: $0 [--publish] [--notes-file FILE] [--version V] [--target COMMIT]" >&2; exit 2 ;;
    esac
    shift
done

VERSION=${version:-$(mxfs_version)}
OUT="$SRCDIR/dist/$VERSION"
if [ -n "$version" ] && { [ "$publish" = 0 ] || [ ! -f "$OUT/SHA256SUMS" ]; }; then
    echo "ERROR: --version publishes an existing build only: needs --publish and $OUT/SHA256SUMS" >&2
    exit 1
fi

# The release verification must have passed on this build before anything is
# published: the release table's every row Ready and no filesystem defect that
# corrupts data or stops a node open where the release reaches.
if [ "$publish" = 1 ] && [ -z "$version" ]; then
    python3 "$SRCDIR/tools/release_status.py" --gate --details || {
        echo "ERROR: the release verification has not passed on this build (above); nothing published" >&2
        exit 1
    }
fi

built=0
if [ -f "$OUT/SHA256SUMS" ]; then
    if [ "$publish" = 0 ]; then
        echo "ERROR: $OUT already holds a build; remove it to rebuild $VERSION" >&2
        exit 1
    fi
    # Publish what was built and inspected, never a silent rebuild of it.
    (cd "$OUT" && sha256sum -c SHA256SUMS) || {
        echo "ERROR: $OUT does not match its SHA256SUMS" >&2
        exit 1
    }
    # The checksums say the packages are the ones built, not that they were
    # built from this tree: the release gate graded this tree's build, so a
    # dist left from an earlier tree of the same version would ship code the
    # gate never saw (a dist/0.90.134 of 2026-10-21 was 45 module sources
    # behind its tree four days later).  --version publishes a build the tree
    # has since moved past, by design, and is not checked.
    if [ -z "$version" ]; then
        "$SRCDIR/tools/dist_tree_check.sh" "$VERSION" || {
            echo "ERROR: $OUT was not built from this tree (above); move it aside and build again" >&2
            exit 1
        }
    fi
    built=1
fi
mkdir -p "$OUT"


# The text a user reads must say what the release data says, before anything is
# built from it and again before it is published: the README, the manual pages
# and the installed module-options file go into the packages.  Two releases
# shipped describing released configurations as unreleased or unverified.
python3 "$SRCDIR/tools/release_text_check.py" || {
    echo "ERROR: the public text disagrees with the release data (lines above); fix the text, then run this again" >&2
    exit 1
}

# The benchmark results page, bench/RESULTS.md, is rebuilt from this host's raw benchmark runs
# (bench/cmpbench/report_page.py).  A build rewrites it for the commit that follows; a publish
# refuses while the committed page differs from what the runs say, so every release's tag carries
# the results as they stand.  The release does not run the benchmark: it reports the newest runs.
if [ "$publish" = 1 ]; then
    python3 "$SRCDIR/bench/cmpbench/report_page.py" --check || {
        echo "ERROR: bench/RESULTS.md was out of date and is rewritten now; commit and push it, then run this again" >&2
        exit 1
    }
else
    python3 "$SRCDIR/bench/cmpbench/report_page.py" --write || {
        echo "ERROR: bench/RESULTS.md could not be rebuilt (above)" >&2
        exit 1
    }
fi

if [ "$built" = 0 ]; then
    # Every platform a release claims (data/platforms.json, status released)
    # must compile the module before any package is built: the rig's kernel
    # is not the product's, and 0.89.77 shipped a .deb that failed on Proxmox.
    # A check's stdin is /dev/null: the checks run ssh, which would otherwise
    # read the rest of the list from the loop's here-string and end the loop
    # after the first platform without a word.
    checks=$(python3 "$SRCDIR/tools/platforms.py" build-checks) || exit 1
    # Side by side: each stages its own copy of the source and compiles on a VM of its own platform set
    # (one after another the seven took 18 of a build's 24 minutes, 2026-12-23).  Each keeps its own log,
    # printed whole in the list's order once all have ended.
    LOGS=$(mktemp -d) || exit 1
    trap 'rm -rf -- "$LOGS"' EXIT
    n=0 pids=() names=()
    while IFS= read -r check; do
        [ -n "$check" ] || continue
        (cd "$SRCDIR" && eval "$check") < /dev/null > "$LOGS/check.$n" 2>&1 &
        pids+=($!); names+=("$check"); n=$((n + 1))
    done <<< "$checks"
    bad=0
    for i in "${!pids[@]}"; do
        rc=0; wait "${pids[$i]}" || rc=$?
        echo "=== MeshXFS $VERSION — platform build check: ${names[$i]} ==="
        cat "$LOGS/check.$i"
        [ "$rc" = 0 ] || { echo "ERROR: '${names[$i]}' failed (rc=$rc)" >&2; bad=1; }
    done
    [ "$bad" = 0 ] || { echo "ERROR: no packages built" >&2; exit 1; }

    # the .deb on the debian12 lab node and the .rpm on the rhel9 one, side by side too
    "$SRCDIR/scripts/vm_package_build.sh" deb "$OUT" > "$LOGS/deb" 2>&1 & deb=$!
    "$SRCDIR/scripts/vm_package_build.sh" rpm "$OUT" > "$LOGS/rpm" 2>&1 & rpm=$!
    debrc=0 rpmrc=0; wait "$deb" || debrc=$?; wait "$rpm" || rpmrc=$?
    echo "=== MeshXFS $VERSION — .deb packages on the debian12 lab node ==="; cat "$LOGS/deb"
    echo "=== MeshXFS $VERSION — .rpm package on the rhel9 lab node ==="; cat "$LOGS/rpm"
    [ "$debrc" = 0 ] || { echo "ERROR: the .deb build failed; no release" >&2; exit 1; }
    [ "$rpmrc" = 0 ] || { echo "ERROR: the .rpm build failed; no release" >&2; exit 1; }

    (cd "$OUT" && sha256sum *.deb *.rpm > SHA256SUMS)

    echo ""
    echo "=== Built in $OUT ==="
    ls -l "$OUT"
fi

[ "$publish" = 1 ] || exit 0

# A release may only claim platforms this exact version was verified on.
python3 "$SRCDIR/tools/platforms.py" check --version "$VERSION" || {
    echo "ERROR: record each verification with tools/platforms.py verify, then publish" >&2
    exit 1
}

# A configuration verified by a rig of its own (data/configurations.json,
# released_by_own_rig) is claimed only with that rig's verdict for this exact
# version: no board column goes red when its run is left out.
python3 - "$SRCDIR" "$VERSION" <<'PYEOF' || { echo "ERROR: run the named verification for $VERSION, then publish" >&2; exit 1; }
import json, sys
from pathlib import Path
root, version = Path(sys.argv[1]), sys.argv[2]
own = json.loads((root / "data/configurations.json").read_text()).get("released_by_own_rig", {})
bad = 0
for cfg, rec in own.items():
    if cfg == "_":
        continue
    ev = root / rec["evidence"].replace("<version>", version)
    last = ev.read_text(errors="replace").strip().splitlines()[-1] if ev.exists() and ev.stat().st_size else ""
    if not last.startswith("DRBD_RELEASE_VERIFY PASS version=%s " % version) and \
       not (" PASS version=%s " % version) in last:
        print("ERROR: %s is claimed but %s does not end in a PASS for %s (%s; run %s %s)"
              % (cfg, ev.relative_to(root), version, last[:120] or "no verdict line",
                 rec["verified_by"], version), file=sys.stderr)
        bad = 1
    else:
        print("%s: %s" % (cfg, last))
sys.exit(bad)
PYEOF

if [ -z "$notes" ]; then
    notes="$OUT/CHANGELOG_NOTES.md"
    awk -v v="$VERSION" '
        /^## / { if (found) exit; if (index($0, "— " v " —")) found = 1 }
        found' "$SRCDIR/CHANGELOG.md" > "$notes"
    if [ ! -s "$notes" ]; then
        echo "ERROR: no CHANGELOG.md section for $VERSION; pass --notes-file" >&2
        exit 1
    fi
    # GitHub refuses release notes over 125000 characters (0.90.138's section is ten times that).  A longer
    # section is published up to its "### <version> in detail" heading: what someone upgrading reads.
    if [ "$(wc -c < "$notes")" -gt 125000 ]; then
        sed -i "/^### $VERSION in detail\$/,\$d" "$notes"
        printf 'Every change and what was measured for it is in the %s section of `CHANGELOG.md`, in the source of this release.\n' "$VERSION" >> "$notes"
        if [ "$(wc -c < "$notes")" -gt 125000 ]; then
            echo "ERROR: $notes is over GitHub's 125000 characters; pass --notes-file" >&2
            exit 1
        fi
    fi
fi

# The title carries the version's banner, the third field of its CHANGELOG.md
# heading ("## <date> — <version> — <banner>"), which GPT writes from that section.
banner=$(awk -v v="$VERSION" '/^## / && index($0, "— " v " —") { sub(/^## [^—]*— [^—]*— /, ""); print; exit }' "$SRCDIR/CHANGELOG.md")
[ -n "$banner" ] || { echo "ERROR: CHANGELOG.md's heading for $VERSION has no banner" >&2; exit 1; }
gh release create "v$VERSION" -R "$REPO" --target "$target" \
    --title "MeshXFS $VERSION — $banner" --notes-file "$notes" \
    "$OUT"/*.deb "$OUT"/*.rpm "$OUT/SHA256SUMS"
