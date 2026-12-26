#!/bin/bash
# stampio_selftest.sh — does bench/cmpbench/node/stampio.py catch what it is
# there to catch?  Runs on any Linux box against a local directory (it must
# support O_DIRECT: not tmpfs).  Each check plants one kind of damage and
# requires the verifier to count it, and requires a clean run to count none.
#
#   tests/stampio_selftest.sh [dir]
set -u
S="$(cd "$(dirname "$0")/.." && pwd)/integrity/node/stampio.py"
D=${1:-$HOME/.cache/stampio_selftest}
D=$D/$(date +%s%N); mkdir -p "$D" || exit 2
fails=0
ck() { if [ "$2" = "$3" ]; then echo "  PASS $1"; else echo "  FAIL $1: got [$2] want [$3]"; fails=$((fails+1)); fi; }
cnt() { sed -n "s/.* $2=\([0-9]*\).*/\1/p" <<<"$1" | head -1; }
blk() { echo $(( $2 * 4096 )); }

# 1. ledger + verify, clean
python3 "$S" ledger --dir "$D/l" --node 1 --run t1 --files 3 --blocks 8 --gens 3 > "$D/led.1"
python3 "$S" ledger --dir "$D/l" --node 2 --run t1 --files 3 --blocks 8 --gens 3 > "$D/led.2"
r=$(python3 "$S" verify --dir "$D/l" --run t1 --blocks 8 "$D/led.1" "$D/led.2"); rc=$?
ck "clean ledger verifies (rc 0, 48 ok)" "$rc $(cnt "$r" ok)" "0 48"

# 2. torn: flip one byte in a block of an acked file
f=$D/l/f1000000.dat
printf 'X' | dd of="$f" bs=1 seek=$(( $(blk x 2) + 100 )) conv=notrunc status=none
r=$(python3 "$S" verify --dir "$D/l" --run t1 --blocks 8 "$D/led.1" "$D/led.2")
ck "a flipped byte is torn" "$(cnt "$r" torn)" "1"

# 3. torn but in flight (attempted > acked): allowed
echo "W 1000000 4" >> "$D/led.1"
r=$(python3 "$S" verify --dir "$D/l" --run t1 --blocks 8 "$D/led.1" "$D/led.2"); rc=$?
ck "a torn block of an unacknowledged overwrite is inflight, not a failure" "$rc $(cnt "$r" inflight) $(cnt "$r" torn)" "0 1 0"

# 4. foreign: another file's block copied in
dd if="$D/l/f1000001.dat" of="$D/l/f1000002.dat" bs=4096 skip=1 seek=1 count=1 conv=notrunc status=none
r=$(python3 "$S" verify --dir "$D/l" --run t1 --blocks 8 "$D/led.1" "$D/led.2")
ck "another file's block is foreign" "$(cnt "$r" foreign)" "1"

# 5. stale: a file whose acked generation is newer than what it holds
echo "ACK 2000000 9 8" >> "$D/led.2"; echo "W 2000000 9" >> "$D/led.2"
r=$(python3 "$S" verify --dir "$D/l" --run t1 --blocks 8 "$D/led.1" "$D/led.2")
ck "a file holding an older generation than acked is stale on every block" "$(cnt "$r" stale)" "8"

# 6. missing: zeros where an acked write was
dd if=/dev/zero of="$D/l/f2000001.dat" bs=4096 seek=5 count=1 conv=notrunc status=none
r=$(python3 "$S" verify --dir "$D/l" --run t1 --blocks 8 "$D/led.1" "$D/led.2")
ck "zeros in an acked block are missing" "$(cnt "$r" missing)" "1"

# 7. overlap: two writers, then verify; then tear one block
python3 "$S" overlap --file "$D/ov.dat" --node 1 --run t2 --blocks 32 --seconds 2 > "$D/ov.1" &
python3 "$S" overlap --file "$D/ov.dat" --node 2 --run t2 --blocks 32 --seconds 2 > "$D/ov.2" &
wait
r=$(python3 "$S" verify-overlap --file "$D/ov.dat" --run t2 --blocks 32 "$D/ov.1" "$D/ov.2"); rc=$?
ck "two overlapping writers verify clean" "$rc $(cnt "$r" torn) $(cnt "$r" foreign)" "0 0 0"
printf 'X' | dd of="$D/ov.dat" bs=1 seek=$(( $(blk x 3) + 200 )) conv=notrunc status=none
r=$(python3 "$S" verify-overlap --file "$D/ov.dat" --run t2 --blocks 32 "$D/ov.1" "$D/ov.2")
ck "a flipped byte in the shared file is torn or missing" "$(( $(cnt "$r" torn) + $(cnt "$r" missing) ))" "1"

# 8. churn: two nodes, then verify; then resurrect a deleted file
python3 "$S" churn --dir "$D/c" --node 1 --run t3 --seconds 2 > "$D/ch.1" &
python3 "$S" churn --dir "$D/c" --node 2 --run t3 --seconds 2 > "$D/ch.2" &
wait
r=$(python3 "$S" verify-churn --dir "$D/c" --run t3 "$D/ch.1" "$D/ch.2"); rc=$?
ck "churn verifies clean" "$rc $(grep -c '^CHURN_DONE' "$D/ch.1" "$D/ch.2" | awk -F: '{s+=$2} END{print s}')" "0 2"
del=$(awk '$1=="DEL"{print $2; exit}' "$D/ch.1")
[ -n "$del" ] && cp "$D/c/$(ls "$D/c" | head -1)" "$D/c/f$del.dat"
r=$(python3 "$S" verify-churn --dir "$D/c" --run t3 "$D/ch.1" "$D/ch.2")
ck "a deleted file that reappears is stale" "$(cnt "$r" stale)" "1"

# 9. raw: read-after-write over a socket
python3 "$S" raw-read --file "$D/raw.dat" --run t4 --port 19750 --seconds 2 > "$D/rr" &
sleep 0.5
python3 "$S" raw-write --file "$D/raw.dat" --node 1 --run t4 --peer 127.0.0.1:19750 --seconds 2 > "$D/rw"
wait
ck "read-after-write: no stale or bad reads" "$(sed -n 's/^INTEG_RAW_READ ok=[0-9]* stale=\([0-9]*\) bad=\([0-9]*\)/\1 \2/p' "$D/rr")" "0 0"
echo "  raw: $(cat "$D/rw") / $(cat "$D/rr")"

# 10. samefile: two "nodes" (processes), each writing its file while mutating the other's, in each
#     mode; clean, then damage the names they leave
for m in replace truncate rename; do
    python3 "$S" samefile --mode $m --dir "$D/sf$m" --node 1 --target 2 --run t5$m --blocks 8 --seconds 6 > "$D/sf$m.1" &
    python3 "$S" samefile --mode $m --dir "$D/sf$m" --node 2 --target 1 --run t5$m --blocks 8 --seconds 6 > "$D/sf$m.2" &
    wait
    live=$(grep -h '^INTEG_SAMEFILE_' "$D/sf$m.1" "$D/sf$m.2" | awk '{for (i = 2; i <= NF; i++) { split($i, kv, "="); if (kv[1] ~ /^(missing|torn|stale|foreign|future|gone|error)$/) s += kv[2] } } END {print s + 0}')
    r=$(python3 "$S" verify-samefile --dir "$D/sf$m" --run t5$m --blocks 8 "$D/sf$m.1" "$D/sf$m.2"); rc=$?
    ck "samefile $m: live checks and final verify clean (16 ok)" "$live $rc $(cnt "$r" ok)" "0 0 16"
done
f=$D/sfreplace/f2000007.dat
printf 'X' | dd of="$f" bs=1 seek=$(( $(blk x 3) + 300 )) conv=notrunc status=none
r=$(python3 "$S" verify-samefile --dir "$D/sfreplace" --run t5replace --blocks 8 "$D/sfreplace.1" "$D/sfreplace.2")
ck "samefile: a flipped byte in the replacement under a name is torn" "$(cnt "$r" torn)" "1"
dd if="$D/sftruncate/f1000007.dat" of="$D/sftruncate/f2000007.dat" bs=4096 skip=2 seek=2 count=1 conv=notrunc status=none
r=$(python3 "$S" verify-samefile --dir "$D/sftruncate" --run t5truncate --blocks 8 "$D/sftruncate.1" "$D/sftruncate.2")
ck "samefile: the other file's block under a name is foreign" "$(cnt "$r" foreign)" "1"
truncate -s $(blk x 5) "$D/sftruncate/f1000007.dat"
r=$(python3 "$S" verify-samefile --dir "$D/sftruncate" --run t5truncate --blocks 8 "$D/sftruncate.1" "$D/sftruncate.2")
ck "samefile: a file shorter than its last acked write is missing" "$(cnt "$r" missing)" "1"
cp "$D/sfrename/f1000007.dat" "$D/sfrename/sub/r1000007.999.dat"
r=$(python3 "$S" verify-samefile --dir "$D/sfrename" --run t5rename --blocks 8 "$D/sfrename.1" "$D/sfrename.2")
ck "samefile: a renamed-away copy left behind is stale" "$(cnt "$r" stale)" "1"
python3 "$S" samefile --mode truncate --dir "$D/sfstall" --node 1 --target 1 --run t6 --blocks 8 --seconds 6 --stall-s 0.000001 > "$D/sfstall.1"; rc=$?
st=$(sed -n 's/^INTEG_SAMEFILE_WRITER .* stall=\([0-9]*\).*/\1/p' "$D/sfstall.1")
ck "samefile: an operation over the stall limit is a stall and fails the run" "$rc $([ "${st:-0}" -gt 0 ] && echo counted)" "1 counted"
echo "ACK 1000007 999999 8" >> "$D/sfrename.1"; echo "W 1000007 999999" >> "$D/sfrename.1"
r=$(python3 "$S" verify-samefile --dir "$D/sfrename" --run t5rename --blocks 8 "$D/sfrename.1" "$D/sfrename.2")
ck "samefile: a name holding an older generation than acked is stale on every block (+1 leftover)" "$(cnt "$r" stale)" "9"

# 12. soak: two nodes' namespace churn and lock ping-pong; then a lost update, a stray temp file and
#     a counter behind its highest write
python3 "$S" soak-init --dir "$D/sk" --node 1 --run t8 > /dev/null
python3 "$S" soak --dir "$D/sk" --node 1 --run t8 --seconds 4 > "$D/sk.1" &
python3 "$S" soak --dir "$D/sk" --node 2 --run t8 --seconds 4 > "$D/sk.2" &
wait
live=$(grep -h '^INTEG_SOAK_' "$D/sk.1" "$D/sk.2" | grep -cE ' (missing|torn|stale|foreign|future|gone|error|stall)=[1-9]')
r=$(python3 "$S" verify-soak --dir "$D/sk" --run t8 "$D/sk.1" "$D/sk.2"); rc=$?
ck "soak: live checks and verify clean" "$live $rc $(cnt "$r" stale)" "0 0 0"
v=$(awk '$1=="INC" {print $2; exit}' "$D/sk.1"); echo "INC $v" >> "$D/sk.2"
r=$(python3 "$S" verify-soak --dir "$D/sk" --run t8 "$D/sk.1" "$D/sk.2")
ck "soak: a counter value written twice is a lost update (stale)" "$(cnt "$r" stale)" "1"
sed -i '$d' "$D/sk.2"
cp "$D/sk/counter.dat" "$D/sk/ns/t9.1.dat"
r=$(python3 "$S" verify-soak --dir "$D/sk" --run t8 "$D/sk.1" "$D/sk.2")
ck "soak: a temp file left in the shared directory is stale" "$(cnt "$r" stale)" "1"
rm "$D/sk/ns/t9.1.dat"
echo "INC 999999999" >> "$D/sk.1"
r=$(python3 "$S" verify-soak --dir "$D/sk" --run t8 "$D/sk.1" "$D/sk.2")
ck "soak: a counter holding less than the highest value written is stale, and the gap missing" "$(cnt "$r" stale) $([ "$(cnt "$r" missing)" -gt 0 ] && echo gap)" "1 gap"

# 11. reflink: needs a directory with FICLONE (XFS, btrfs); skipped, and said so, without it
R=$D/rl; RA="--dir $R --nodes 2 --run t7 --blocks 16 --copies 2"
python3 "$S" reflink-src $RA --node 1 > "$D/rl.src.1"; python3 "$S" reflink-src $RA --node 2 > "$D/rl.src.2"
python3 "$S" reflink-clone $RA --node 1 > "$D/rl.clone.1"; rc=$?
if [ "$rc" = 3 ] && grep -q '^REFLINK_UNSUPPORTED' "$D/rl.clone.1"; then
    echo "  SKIP reflink: $D has no FICLONE ($(grep '^REFLINK_UNSUPPORTED' "$D/rl.clone.1")); run with a dir on XFS"
else
    python3 "$S" reflink-clone $RA --node 2 > "$D/rl.clone.2"; rc2=$?
    python3 "$S" reflink-cow $RA --node 1 > "$D/rl.cow.1" & python3 "$S" reflink-cow $RA --node 2 > "$D/rl.cow.2" & wait
    r=$(python3 "$S" verify-reflink --dir "$R" --run t7 --blocks 16 "$D"/rl.*); vrc=$?
    ck "reflink: clones, copy-on-write and deletes verify clean (2 sources + 4 kept clones = 96 ok)" "$rc $rc2 $vrc $(cnt "$r" ok)" "0 0 0 96"
    # a source block rewritten in the cow phase, copied into a kept clone at the same offset
    # where the clone kept the source's original: the copy-on-write failing.  The block must be
    # one the source rewrote and the clone did not (a clone-rewritten block holds the clone's
    # own stamp, and a block the source never rewrote holds what the clone expects).
    k=$(awk '$1=="CLONE" && $3==1000009 {print $2}' "$D/rl.clone.2" | while read c; do grep -q "^DEL $c\$" "$D"/rl.cow.* || { echo "$c"; break; }; done)
    rw=$(awk -v c="$k" '$1=="CW" && $2==c {print $3}' "$D/rl.clone.2")
    b=$(awk '$1=="SW" && $2==1000009 {print $4}' "$D/rl.cow.1" | tr ',' '\n' | while read x; do [[ ",$rw," == *",$x,"* ]] || { echo "$x"; break; }; done)
    dd if="$R/f1000009.dat" of="$R/f$k.dat" bs=4096 skip="$b" seek="$b" count=1 conv=notrunc status=none
    r=$(python3 "$S" verify-reflink --dir "$R" --run t7 --blocks 16 "$D"/rl.*)
    ck "reflink: the source's rewrite showing in a clone is caught (future)" "$(cnt "$r" future)" "1"
    del=$(awk '$1=="DEL" {print $2; exit}' "$D/rl.cow.1")
    cp "$R/f1000009.dat" "$R/f$del.dat"
    r=$(python3 "$S" verify-reflink --dir "$R" --run t7 --blocks 16 "$D"/rl.*)
    ck "reflink: a deleted clone that is back is stale" "$(cnt "$r" stale)" "1"
fi

echo "stampio_selftest: fails=$fails dir=$D"
[ "$fails" = 0 ]
