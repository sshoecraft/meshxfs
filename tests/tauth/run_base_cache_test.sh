#!/bin/bash
# tests/tauth/run_base_cache_test.sh -- build and run base_cache_test (the TCP
# ledger store's base cache, tauth_base_cache) with the same flags and objects
# tests/tauth/Makefile builds its store tests from: the Makefile makes the
# store and PAL objects, this script compiles and links the test against them.
# Exit status is the test's.
set -u
cd "$(dirname "$0")" || exit 2
make obj/tauth_store.o obj/pal_user.o > /dev/null || { echo "RESULT FAIL build: make of the store objects"; exit 2; }
TOP=$(cd ../.. && pwd)
cc -I"$TOP" -I"$TOP/include" -O2 -g -std=gnu11 -Wall -Wextra -Werror -c -o obj/base_cache_test.o base_cache_test.c \
    || { echo "RESULT FAIL build: base_cache_test.c"; exit 2; }
cc -O2 -g -o base_cache_test obj/base_cache_test.o obj/tauth_store.o obj/pal_user.o -lpthread \
    || { echo "RESULT FAIL build: link"; exit 2; }
./base_cache_test
