#!/bin/bash
# Selftest for drc_platter_check in tests/suite/dir_reuse_coherency.sh, runnable on any host as any
# user: a regular file stands in for the LUN and a fake filefrag prints the extent map, so the
# parse (including filefrag's joined wide-number fields), the sector arithmetic, the compare and the
# mismatch classes are exercised without a cluster.  Exit 0 only if every case reads as expected.
set -u
here=$(cd "$(dirname "$0")" && pwd)
suite="$here/suite/dir_reuse_coherency.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# the functions under test, taken from the suite itself so the test cannot drift from it
awk '/^drc_pat_str\(\) \{/,/^}/' "$suite" > "$work/fns.sh"
awk '/^drc_pat\(\) \{/,/^}/' "$suite" >> "$work/fns.sh"
awk '/^drc_platter_check\(\) \{/,/^}/' "$suite" >> "$work/fns.sh"
awk '/^drc_platter_collect\(\) \{/,/^}/' "$suite" >> "$work/fns.sh"
for fn in drc_pat_str drc_pat drc_platter_check drc_platter_collect; do
    grep -q "^$fn() {" "$work/fns.sh" || { echo "FAIL: $fn not found in $suite"; exit 1; }
done
# shellcheck disable=SC1091
. "$work/fns.sh"

mkdir -p "$work/bin" "$work/mnt/.d"
cat > "$work/bin/filefrag" <<'EOF'
#!/bin/bash
cat "$FAKE_MAP"
EOF
chmod +x "$work/bin/filefrag"
export PATH="$work/bin:$PATH"

D="$work/mnt/.d"; R=1; NFILES=1; round=3      # round 3 -> 16384 bytes = 32 sectors
: > "$D/node1_f1"
DRC_PDEV="$work/lun"
export FAKE_MAP="$work/map"
pass=0; fail=0

lun_put() {  # sector name round -> write that file's pattern into the fake LUN at sector
    drc_pat "$2" "$3" | dd of="$DRC_PDEV" bs=512 seek="$1" conv=notrunc status=none
}
map_one() {  # logical physical length [flags]  (512-byte units, filefrag -b512 layout)
    {
        echo "Filesystem type is: 4d584653"
        echo "File size of $D/node1_f1 is 16384 (32 blocks of 512 bytes)"
        echo " ext:     logical_offset:        physical_offset: length:   expected: flags:"
        printf "   0:        %d..      %d: %d..%d:     %d:             %s\n" "$1" $(( $1 + $3 - 1 )) "$2" $(( $2 + $3 - 1 )) "$3" "${4:-last,eof}"
    } > "$FAKE_MAP"
}
check() {  # label want_bad want_unmapped want_class_or_-
    local out c b u
    rm -f "/dev/shm/drc_pl.$$"
    out=$(drc_platter_check 2>&1 >/dev/null | grep '^drc-PLATTER' )
    read -r c b u < "/dev/shm/drc_pl.$$"
    rm -f "/dev/shm/drc_pl.$$"
    if [ "$b" = "$2" ] && [ "$u" = "$3" ] && { [ "$4" = - ] || printf '%s' "$out" | grep -q "class=$4"; }; then
        pass=$((pass + 1)); echo "ok   $1 (checks=$c bad=$b unmapped=$u) ${out:+[$out]}"
    else
        fail=$((fail + 1)); echo "FAIL $1: want bad=$2 unmapped=$3 class=$4, got checks=$c bad=$b unmapped=$u [$out]"
    fi
}

# 1. the right bytes at a 10-digit sector (filefrag joins "N..M:" into one field there)
truncate -s 0 "$DRC_PDEV"; lun_put 2716988600 node1_f1 3
map_one 0 2716988600 32; check "right bytes, wide sector" 0 0 -
# 2. the right bytes at a small sector (padded, split fields)
truncate -s 0 "$DRC_PDEV"; lun_put 1000 node1_f1 3
map_one 0 1000 32; check "right bytes, narrow sector" 0 0 -
# 3. two extents, out of physical order
truncate -s 0 "$DRC_PDEV"
drc_pat node1_f1 3 > "$work/pat"
dd if="$work/pat" of="$DRC_PDEV" bs=512 skip=0 count=16 seek=9000 conv=notrunc status=none
dd if="$work/pat" of="$DRC_PDEV" bs=512 skip=16 count=16 seek=5000 conv=notrunc status=none
{
    echo "File size of $D/node1_f1 is 16384 (32 blocks of 512 bytes)"
    echo " ext:     logical_offset:        physical_offset: length:   expected: flags:"
    echo "   0:        0..      15:       9000..      9015:     16:"
    echo "   1:       16..      31:       5000..      5015:     16:       9016: last,eof"
} > "$FAKE_MAP"
check "two extents" 0 0 -
# 4. another file's earlier round on the platter
truncate -s 0 "$DRC_PDEV"; lun_put 1000 node2_f1 2
map_one 0 1000 32; check "foreign pattern" 1 0 foreign-drc
# 5. nothing written (zeros)
truncate -s 0 "$DRC_PDEV"; truncate -s 2M "$DRC_PDEV"
map_one 0 1000 32; check "zeros" 1 0 zero
# 6. bytes no DRC writer makes
truncate -s 0 "$DRC_PDEV"; head -c 16384 /dev/urandom | tr -d 'D' > "$work/junk"
dd if="$work/junk" of="$DRC_PDEV" bs=512 seek=1000 conv=notrunc status=none
map_one 0 1000 32; check "other bytes" 1 0 other
# 7. an unwritten extent after the writer's sync
truncate -s 0 "$DRC_PDEV"; lun_put 1000 node1_f1 3
map_one 0 1000 32 "last,unwritten,eof"; check "unwritten extent" 1 1 -
# 8. the right head but a short map (the tail never mapped)
truncate -s 0 "$DRC_PDEV"; lun_put 1000 node1_f1 3
map_one 0 1000 16; check "short map" 1 0 own-head
# 9. collect adds the round to the totals
DRC_PL_CHECKS=0; DRC_PL_BAD=0; DRC_PL_UNM=0
drc_platter_check 2>/dev/null & drc_pl_pid=$!
drc_platter_collect
if [ "$DRC_PL_CHECKS" = 1 ] && [ "$DRC_PL_BAD" = 1 ]; then
    pass=$((pass + 1)); echo "ok   collect (checks=$DRC_PL_CHECKS bad=$DRC_PL_BAD)"
else
    fail=$((fail + 1)); echo "FAIL collect: checks=$DRC_PL_CHECKS bad=$DRC_PL_BAD"
fi

echo "RESULT: $([ "$fail" = 0 ] && echo PASS || echo FAIL) drc_platter_check selftest pass=$pass fail=$fail"
[ "$fail" = 0 ]
