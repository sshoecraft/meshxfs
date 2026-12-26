#!/bin/bash
# One identity for a whole directory tree: the reference on clyde and the
# check on a node run this same script, so both compute it the same way.
#
#   treehash.sh <dir>
#
# Prints: TREEHASH hash=<sha256> entries=<n> files=<n> links=<n>
#   hash: sha256 over every regular file's content and relative path, and
#   every symlink's path and target, in byte order of the paths; entries is
#   every name under <dir>, itself included (find | wc -l).

set -u
cd "$1" || { echo "TREEHASH_FAIL no directory $1"; exit 1; }
export LC_ALL=C
h=$( { find . -type f -print0 | sort -z | xargs -0 -r sha256sum;
       find . -type l -printf 'LINK %p -> %l\n' | sort; } | sha256sum | cut -c1-64 )
echo "TREEHASH hash=$h entries=$(find . | wc -l) files=$(find . -type f | wc -l) links=$(find . -type l | wc -l)"
