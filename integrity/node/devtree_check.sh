#!/bin/bash
# What an administrator checks after copying a development tree: every file's
# content and every name's metadata.  The reference at the source and the
# check of a copy run this same script, so both sides are computed the same
# way (wl/devtree.sh, wl/guests.sh).
#
#   devtree_check.sh <dir> <out-prefix>
#
# Writes <out-prefix>.sha256  sha256sum of every regular file, by path
#        <out-prefix>.meta    one line per name: type, mode, numeric owner,
#                             size and mtime (files), mtime and target
#                             (symlinks); directories by mode and owner only
# Prints DEVTREE files=<n> dirs=<n> links=<n> sha=<sha256 of .sha256>
#        meta=<sha256 of .meta>
# Both lists are sorted in byte order (LC_ALL=C), paths relative to <dir>.

set -u
export LC_ALL=C
# The output path is made absolute BEFORE entering the tree: a relative one
# would otherwise be written inside the tree being measured (it was, into a
# source share's trees), and the tree is never written to, under any path.
dir=$(realpath -e "$1" 2>/dev/null) || { echo "DEVTREE_FAIL no directory $1"; exit 1; }
out=$(realpath -m "$2")
case "$out/" in "$dir"/*) echo "DEVTREE_FAIL refusing to write $out inside the tree $dir"; exit 1 ;; esac
mkdir -p "$(dirname "$out")" || { echo "DEVTREE_FAIL cannot write $out"; exit 1; }
cd "$dir" || { echo "DEVTREE_FAIL no directory $dir"; exit 1; }

find . -type f -print0 | sort -z | xargs -0 -r sha256sum > "$out.sha256" || { echo "DEVTREE_FAIL sha256sum"; exit 1; }
{ find . -type d -printf 'd %m %U:%G %p\n'
  find . -type l -printf 'l %U:%G %Ts %p -> %l\n'
  find . -type f -printf 'f %m %U:%G %s %Ts %p\n'; } | sort > "$out.meta"

echo "DEVTREE files=$(wc -l < "$out.sha256") dirs=$(grep -c '^d ' "$out.meta") links=$(grep -c '^l ' "$out.meta")" \
     "sha=$(sha256sum < "$out.sha256" | cut -c1-64) meta=$(sha256sum < "$out.meta" | cut -c1-64)"
