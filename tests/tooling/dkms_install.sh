#!/bin/bash
# dkms_install — DKMS add/build/install/remove of mxfs on this host (per-host
# infra). Stages the module source exactly as the shipped package does
# (packaging/common.sh mxfs_stage_kmod_source: the Kbuild's source directories,
# Kbuild, Makefile, VERSION) into /usr/src/mxfs-$VER, substitutes __VERSION__ in
# dkms.conf, then add/build/install, verify, remove.  It used to rsync the whole
# repository (~330 MB with tests/forensics) and filled the node's root
# (ENOSPC), voiding the 1-node row.
SUITE_TEST_NAME=dkms_install
NODES="${MXFS_NODES:-1}"
REPO_SRC="${MXFS_REPO_SRC:-/src/mxfs}"
VER="$(cat "$REPO_SRC/VERSION" 2>/dev/null)"
DKMS_DIR="/usr/src/mxfs-$VER"
LOG="/tmp/dkms_install.$$"
emit(){ echo "RESULT: $1 | test=$SUITE_TEST_NAME | nodes=$NODES | measured=$2 | reason=${3:-}"; }
[ -n "$VER" ] || { emit FAIL setup "no VERSION file"; exit 1; }
command -v dkms >/dev/null 2>&1 || { emit SKIP dkms-absent "dkms not installed"; exit 0; }
KR=$(uname -r)
[ -d "/lib/modules/$KR/build" ] || { emit SKIP no-headers "linux-headers-$KR absent"; exit 0; }

dkms remove -m mxfs -v "$VER" --all >/dev/null 2>&1
rm -rf "$DKMS_DIR"; mkdir -p "$DKMS_DIR"
# common.sh sets SRCDIR to its own repository and 'set -e': a subshell keeps both
# out of this script, whose every step must reach its RESULT line
( . "$REPO_SRC/packaging/common.sh" && mxfs_stage_kmod_source "$DKMS_DIR" ) >/dev/null 2>&1 ||
    { emit FAIL stage "source staging (mxfs_stage_kmod_source) failed: $(df -h "$DKMS_DIR" 2>/dev/null | tail -1)"; rm -rf "$DKMS_DIR"; exit 1; }
sed "s/__VERSION__/$VER/" "$REPO_SRC/packaging/dkms.conf" > "$DKMS_DIR/dkms.conf"

dkms add     -m mxfs -v "$VER" >"$LOG" 2>&1;  add=$?
dkms build   -m mxfs -v "$VER" >>"$LOG" 2>&1; build=$?
dkms install -m mxfs -v "$VER" >>"$LOG" 2>&1; install=$?
dkms status -m mxfs -v "$VER" 2>/dev/null | grep -qi installed && installed=yes || installed=no
dkms remove  -m mxfs -v "$VER" --all >>"$LOG" 2>&1; remove=$?
[ -z "$(dkms status -m mxfs -v "$VER" 2>/dev/null)" ] && clean=yes || clean=no
rm -rf "$DKMS_DIR"

measured="add=$add build=$build install=$install installed=$installed remove=$remove clean=$clean"
if [ "$add" = 0 ] && [ "$build" = 0 ] && [ "$install" = 0 ] && [ "$installed" = yes ] && [ "$remove" = 0 ] && [ "$clean" = yes ]; then
  emit PASS "$measured"
else
  emit FAIL "$measured" "$(grep -iE 'error|Error|cannot|failed' "$LOG" | tail -3 | tr '\n' ';')"
fi
rm -f "$LOG"
