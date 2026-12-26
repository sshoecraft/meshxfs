#!/bin/bash
# prledger_crc_test.sh — build tests/prledger_crc_test.c against the tree's
# dlm/prledger.c and the user-mode PAL, and run it.
#
# The ledger entry CRC must stay bit-identical to the one every ledger on disk
# was sealed with; the test's header says what it checks.  It is user-mode
# only and touches nothing in the build tree: the binary goes to a fresh
# directory under ${TMPDIR:-/tmp} (a build product, rebuilt every run).
#
# Usage: tests/prledger_crc_test.sh [N]     (N random entries, default 200000)
# Budget: the build ~3 s, 200000 samples ~2 s on clyde.
set -u
cd "$(dirname "$0")/.." || exit 2
out=$(mktemp -d "${TMPDIR:-/tmp}/prledger_crc.XXXXXX") || exit 2
gcc -I. -Iinclude -Ipal -O2 -g -std=gnu11 -Wall -Wextra -Werror \
    -o "$out/prledger_crc_test" tests/prledger_crc_test.c dlm/prledger.c \
    pal/linux/user.c -lpthread || { echo "RESULT: BUILD-FAIL"; exit 2; }
"$out/prledger_crc_test" "${1:-200000}"
