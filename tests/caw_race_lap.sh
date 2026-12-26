#!/bin/bash
# tests/caw_race_lap.sh <configuration> <label> -- is COMPARE AND WRITE one atomic step at the lab target across
# hosts and multipath paths, and ordered against PERSISTENT RESERVE OUT PREEMPT AND ABORT?
# (D-2TCP-BOTH-NODES-SELF-FENCE-ON-LEASE-EXPIRY-WHEN-HB-IO-HELD-11S-UNDER-STORM: the measurement M3 of
# /mxfs/evidence/design_review_lease_close_1128.txt.  The shape it reviews arbitrates "a stalled node resumes" against
# "a peer fences it" by two CAWs of one heartbeat record; that is sound only if the target executes each CAW whole,
# whatever path or host it came from, and executes none from a nexus a completed PREEMPT AND ABORT removed.)
#
# SHAPE (no filesystem: MXFS is unmounted on both nodes first; the test block is the device's LAST logical block, its
# original bytes saved and put back at the end; the keys are test keys 0x7e57...):
#   V = the first pool node, W = the second.  Each node's two path devices (sd under the map) are resolved by portal.
#   0. Registrations: W registers KW and V registers KV on both their paths; W reserves Write Exclusive - Registrants
#      Only (type 5) under KW.  The block is zeroed (a CAW expecting its saved bytes).
#   1. CAW RACE: four racers at once (tools/caw_verify race), V path a, V path b, W path a, W path b, ROUNDS each, every
#      round a FUA read and a CAW expecting exactly what it read.  tests/caw_race_chain.py merges the four logs:
#      PASS = the successes form one chain (no two CAWs replaced the same record), no racer read a torn block.
#   2. CAW vs PREEMPT: the block zeroed again; V's two racers run P_ROUNDS; PREEMPT_AFTER_S seconds in, W sends
#      PREEMPT AND ABORT of KV (type 5) and then FUA-reads the block (X); after V's racers end W reads it again (Y).
#      PASS = Y equals X (nothing of V's landed after the PREEMPT returned), V's successes form one chain whose end is
#      X, and V had successes on both sides (some before, conflicts after: the race happened).
#   3. Cleanup: the original block bytes back (CAW expecting the last read), W releases and every test key goes;
#      READ KEYS shows no 0x7e57 key.
#
# RESULT: PASS|FAIL|INVALID label= race=<chain verdict> race_successes= race_dup_from= race_torn= preempt=<verdict>
#   v_ok= v_conflict= x= y= head= restored= test_keys_left= out=<dir>.  INVALID when a phase measured nothing (one
#   racer won everything, or V never got a conflict).  ABORT stage=<s> when the lap could not set itself up.
#   Raw outputs under /mxfs/evidence/<ts>_cawrace_<label>/.
#
# BOUNDS: unmount 2 x 60 s worst; setup ~20 s; phase 1 ROUNDS=4000 x (read + CAW) ~2 ms each on this rig, with four
#   racers contending (cawrace1: 4 x 4000 rounds in 2.2 s, ~0.5 ms a round); each racer bounded ROUNDS x 2 ms + 30 s
#   (38 s at 4000); phase 2 P_ROUNDS x 2 ms + 30 s (90 s at 30000, long enough that the PREEMPT at +3 s falls inside);
#   cleanup ~20 s.  300 s whole at the defaults.
#
# Env: ROUNDS (4000), P_ROUNDS (30000), PREEMPT_AFTER_S (3), MXFS_NODE_LIST (from the lap queue's #@pool line),
#      MXFS_DEV (/dev/mapper/mpatha), CAWV (the caw_verify binary as the NODES see it; a static build frozen under
#      /src/mxfs/tests/evidence/tools/, see the queue file).
set -u
cd "$(dirname "$0")/.." || exit 2
CONFIG=${1:?usage: caw_race_lap.sh <configuration> <label>}
LABEL=${2:?usage: caw_race_lap.sh <configuration> <label>}
case "$CONFIG" in */mpath*) ;; *) echo "RESULT: ABORT label=$LABEL stage=args ($CONFIG is not a multipath configuration)"; exit 2 ;; esac
ROUNDS=${ROUNDS:-4000}
P_ROUNDS=${P_ROUNDS:-30000}
PREEMPT_AFTER_S=${PREEMPT_AFTER_S:-3}
DEV=${MXFS_DEV:-/dev/mapper/mpatha}
CAWV=${CAWV:-}
[ -n "$CAWV" ] && [ -x "$CAWV" ] || { echo "RESULT: ABORT label=$LABEL stage=args (CAWV=$CAWV is not an executable caw_verify)"; exit 2; }
KV=0x7e57000000000011
KW=0x7e57000000000012
NODES_CSV=${MXFS_NODE_LIST:-}
[ -n "$NODES_CSV" ] || { echo "RESULT: ABORT label=$LABEL stage=pool (no MXFS_NODE_LIST: run it from a lap queue with a '#@pool' line)"; exit 2; }
read -r V W rest <<< "${NODES_CSV//,/ }"
[ -n "${W:-}" ] || { echo "RESULT: ABORT label=$LABEL stage=pool (two nodes needed, got [$NODES_CSV])"; exit 2; }
. tools/mxfs_lab.sh
PORTAL_A="$(lab_need san a | cut -d, -f2).1"; PORTAL_B="$(lab_need san b | cut -d, -f2).1"
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_cawrace_$LABEL
mkdir -p "$OUT" || exit 2
# the racers' logs are written on the nodes, so they go where the nodes can write: the tree's evidence dir over NFS
NOUT=/src/mxfs/tests/evidence/cawrace_${LABEL}_$(basename "$OUT" | cut -d_ -f1)
mkdir -p "$NOUT" || exit 2
TAG="label=$LABEL config=$CONFIG V=$V W=$W"
say() { echo "$(date -u +%FT%T.%3NZ) $*" | tee -a "$OUT/log"; }
on() {  # <node> <timeout s> <command>: the command on the node, its output only
    timeout "$2" tools/mxfs_sshpass.sh "$1" "$3" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you'
}
abort() { say "RESULT: ABORT $TAG stage=$1 ($2) out=$OUT"; exit 2; }
say "START $TAG dev=$DEV rounds=$ROUNDS p_rounds=$P_ROUNDS preempt_after_s=$PREEMPT_AFTER_S cawv=$CAWV nout=$NOUT"

# unmount MXFS on both nodes (bounded), resolve the path devices
for n in $V $W; do
    on "$n" 60 "for m in \$(awk '\$3 == \"mxfs\" { print \$2 }' /proc/mounts); do timeout 50 umount \$m; echo UMOUNT \$m rc=\$?; done; echo MXFS_LEFT=\$(awk '\$3 == \"mxfs\"' /proc/mounts | wc -l)" > "$OUT/umount_$n.txt"
    grep -q '^MXFS_LEFT=0$' "$OUT/umount_$n.txt" || abort umount "$n still has an MXFS mount: $(tr '\n' ' ' < "$OUT/umount_$n.txt" | cut -c1-200)"
    on "$n" 20 "sh /src/mxfs/tests/mpath/pathstate.sh $DEV" > "$OUT/paths_$n.txt"
done
path_field() {  # <node> <portal> <field>
    awk -v p="$2" -v f="$3" '/^PATH / { v = ""; q = ""; for (i = 2; i <= NF; i++) { split($i, kv, "="); if (kv[1] == f) v = kv[2]; if (kv[1] == "portal") q = kv[2] } if (q == p) print v }' "$OUT/paths_$1.txt" | head -1
}
VSD_A=$(path_field "$V" "$PORTAL_A" sd); VSD_B=$(path_field "$V" "$PORTAL_B" sd)
WSD_A=$(path_field "$W" "$PORTAL_A" sd); WSD_B=$(path_field "$W" "$PORTAL_B" sd)
say "paths V a=$VSD_A b=$VSD_B; W a=$WSD_A b=$WSD_B"
[ -n "$VSD_A" ] && [ -n "$VSD_B" ] && [ -n "$WSD_A" ] && [ -n "$WSD_B" ] || abort paths "a path device is missing (paths_*.txt)"
VSD_A=/dev/$VSD_A; VSD_B=/dev/$VSD_B; WSD_A=/dev/$WSD_A; WSD_B=/dev/$WSD_B

# the test block: the device's last logical block; save it
on "$W" 20 "echo LBS=\$(blockdev --getss $WSD_B) BYTES=\$(blockdev --getsize64 $WSD_B)" > "$OUT/geom.txt"
LBS=$(sed -n 's/^LBS=\([0-9]*\) .*/\1/p' "$OUT/geom.txt"); BYTES=$(sed -n 's/.* BYTES=\([0-9]*\)$/\1/p' "$OUT/geom.txt")
[ -n "$LBS" ] && [ -n "$BYTES" ] && [ "$LBS" -gt 0 ] || abort geometry "$(tr '\n' ' ' < "$OUT/geom.txt")"
LBA=$(( BYTES / LBS - 1 ))
say "test block lba=$LBA lbs=$LBS"
on "$W" 20 "dd if=$WSD_B bs=$LBS skip=$LBA count=1 iflag=direct status=none of=$NOUT/orig.bin && echo SAVED" > "$OUT/save.txt"
grep -q SAVED "$OUT/save.txt" || abort save "$(tr '\n' ' ' < "$OUT/save.txt" | cut -c1-200)"

# registrations and the reservation (every sg_persist with -n: no INQUIRY first; TURs consume unit attentions)
on "$W" 30 "for d in $WSD_A $WSD_B; do sg_turs \$d; sg_turs \$d; done > /dev/null 2>&1; for d in $WSD_A $WSD_B; do sg_persist -n --out --register-ignore --param-sark=$KW \$d; echo R=\$?; done; sg_persist -n --out --reserve --prout-type=5 --param-rk=$KW $WSD_B; echo RES=\$?" > "$OUT/reg_W.txt"
on "$V" 30 "for d in $VSD_A $VSD_B; do sg_turs \$d; sg_turs \$d; done > /dev/null 2>&1; for d in $VSD_A $VSD_B; do sg_persist -n --out --register-ignore --param-sark=$KV \$d; echo R=\$?; done" > "$OUT/reg_V.txt"
[ "$(grep -c '^R=0$' "$OUT/reg_W.txt")" = 2 ] && grep -q '^RES=0$' "$OUT/reg_W.txt" || abort register "W: $(tr '\n' ' ' < "$OUT/reg_W.txt" | cut -c1-200)"
[ "$(grep -c '^R=0$' "$OUT/reg_V.txt")" = 2 ] || abort register "V: $(tr '\n' ' ' < "$OUT/reg_V.txt" | cut -c1-200)"
on "$W" 30 "sg_persist -n --in --read-full-status $WSD_B" > "$OUT/status_before.txt"

zero_block() {  # <tag>: W writes zeros over the block with a plain direct write (no racer runs now)
    on "$W" 20 "dd if=/dev/zero of=$WSD_B bs=$LBS seek=$LBA count=1 oflag=direct,dsync status=none && echo ZEROED" > "$OUT/zero_$1.txt"
    grep -q ZEROED "$OUT/zero_$1.txt" || abort zero "$1: $(tr '\n' ' ' < "$OUT/zero_$1.txt" | cut -c1-200)"
}
read_stamp() {  # <node> <dev> <file>: the block's first 8 bytes as an unsigned LE integer
    on "$1" 20 "dd if=$2 bs=$LBS skip=$LBA count=1 iflag=direct status=none | od -A n -t u8 -N 8 | tr -d ' '" > "$OUT/$3"
    tr -d '\n' < "$OUT/$3"
}

# 1. CAW race, four racers
zero_block race
say "PHASE 1 race: 4 racers x $ROUNDS"
for r in "V:$VSD_A:1" "V:$VSD_B:2" "W:$WSD_A:3" "W:$WSD_B:4"; do
    IFS=: read -r who dev id <<< "$r"; n=$V; [ "$who" = W ] && n=$W
    on "$n" $(( ROUNDS * 2 / 1000 + 30 )) "$CAWV --retry-ua race $dev $LBA $ROUNDS $id $NOUT/race_$id.log; echo RC=\$?" > "$OUT/race_$id.out" &
done
wait
timeout 60 python3 tests/caw_race_chain.py "$NOUT"/race_[1-4].log > "$OUT/race_chain.txt" 2>&1
RACE=$(sed -n 's/^RESULT: \([A-Z]*\).*/\1/p' "$OUT/race_chain.txt"); RACE=${RACE:-NONE}
CHAIN=$(grep '^CHAIN:' "$OUT/race_chain.txt")
say "phase 1: $RACE $CHAIN"

# 2. CAW vs PREEMPT AND ABORT
zero_block preempt
say "PHASE 2 preempt: V racers x $P_ROUNDS, PREEMPT AND ABORT of KV at +${PREEMPT_AFTER_S}s"
for r in "$VSD_A:5" "$VSD_B:6"; do
    IFS=: read -r dev id <<< "$r"
    # --stop-on-conflict: each racer ends at its first RESERVATION CONFLICT.  Without it a fenced racer keeps
    # conflicting until its rounds run out, and the target logs every conflict (cawrace2: ~41k kernel lines in 70 s,
    # a log flood that halted the rig).
    on "$V" $(( P_ROUNDS * 2 / 1000 + 30 )) "$CAWV --retry-ua --stop-on-conflict race $dev $LBA $P_ROUNDS $id $NOUT/pre_$id.log; echo RC=\$?" > "$OUT/pre_$id.out" &
done
sleep "$PREEMPT_AFTER_S"
on "$W" 30 "sg_persist -n --out --preempt-abort --prout-type=5 --param-rk=$KW --param-sark=$KV $WSD_B; echo PA=\$?" > "$OUT/preempt.txt"
X=$(read_stamp "$W" "$WSD_B" stamp_x.txt)
say "PREEMPT AND ABORT: $(grep -a '^PA=' "$OUT/preempt.txt") x=$X"
wait
Y=$(read_stamp "$W" "$WSD_B" stamp_y.txt)
timeout 60 python3 tests/caw_race_chain.py "$NOUT"/pre_[56].log > "$OUT/pre_chain.txt" 2>&1
HEAD=$(timeout 30 python3 - "$NOUT"/pre_5.log "$NOUT"/pre_6.log <<'EOF'
import sys
s = []
for p in sys.argv[1:]:
    for l in open(p):
        w = l.split()
        if w and w[0] == "S":
            s.append((int(w[1]), int(w[2])))
tos = set(t for _, t in s); fr = set(f for f, _ in s)
h = sorted(tos - fr)
print(h[0] if len(h) == 1 else "none" if not h else "many:" + ",".join(map(str, h)))
EOF
)
V_OK=$(cat "$NOUT"/pre_[56].log | grep -c '^S ')
V_CONFLICT=$(cat "$NOUT"/pre_[56].log | grep -c '^E caw')
# from the CHAIN line only: the RACER lines carry torn= too, and reading them made PRE_TORN a multi-line value that
# never equals 0 (cawrace2 graded all three laps FAIL on data that met every condition)
PRE_CHAIN=$(grep -a '^CHAIN:' "$OUT/pre_chain.txt" | head -1)
PRE_DUP=$(sed -n 's/.* dup_from=\([0-9]*\).*/\1/p' <<< "$PRE_CHAIN"); PRE_TORN=$(sed -n 's/.* torn=\([0-9]*\).*/\1/p' <<< "$PRE_CHAIN")
grep -a -h -i -E 'reservation conflict|sense|status' "$OUT"/pre_*.out "$NOUT"/pre_*.log 2>/dev/null | sort | uniq -c | sort -rn | head -5 > "$OUT/pre_errors.txt"
if [ "$V_OK" -lt 1 ] || [ "$V_CONFLICT" -lt 1 ] || ! grep -q '^PA=0$' "$OUT/preempt.txt"; then
    PRE=INVALID
elif [ "$X" = "$Y" ] && [ "$HEAD" = "$X" ] && [ "${PRE_DUP:-1}" = 0 ] && [ "${PRE_TORN:-1}" = 0 ]; then
    PRE=PASS
else
    PRE=FAIL
fi
say "phase 2: $PRE v_ok=$V_OK v_conflict=$V_CONFLICT x=$X y=$Y head=$HEAD dup_from=${PRE_DUP:-?} torn=${PRE_TORN:-?}"

# 3. cleanup: original bytes back, the reservation released, every test key gone
on "$W" 30 "dd if=$NOUT/orig.bin of=$WSD_B bs=$LBS seek=$LBA count=1 oflag=direct,dsync status=none; dd if=$WSD_B bs=$LBS skip=$LBA count=1 iflag=direct status=none | cmp -s - $NOUT/orig.bin && echo RESTORED" > "$OUT/restore.txt"
RESTORED=no; grep -q RESTORED "$OUT/restore.txt" && RESTORED=yes
on "$W" 30 "for d in $WSD_A $WSD_B; do sg_turs \$d; sg_turs \$d; done > /dev/null 2>&1; sg_persist -n --out --release --prout-type=5 --param-rk=$KW $WSD_B; echo REL=\$?; for d in $WSD_A $WSD_B; do sg_turs \$d; sg_turs \$d; done > /dev/null 2>&1; for d in $WSD_A $WSD_B; do sg_persist -n --out --register-ignore --param-sark=0 \$d; echo U=\$?; done" > "$OUT/cleanup_W.txt"
on "$V" 30 "for d in $VSD_A $VSD_B; do sg_turs \$d; sg_turs \$d; done > /dev/null 2>&1; for d in $VSD_A $VSD_B; do sg_persist -n --out --register-ignore --param-sark=0 \$d; echo U=\$?; done" > "$OUT/cleanup_V.txt"
on "$W" 30 "sg_persist -n --in --read-keys $WSD_B; sg_persist -n --in --read-reservation $WSD_B" > "$OUT/keys_end.txt"
LEFT=$(grep -ci ' 0x7e57' "$OUT/keys_end.txt")
cp -a "$NOUT"/. "$OUT/racers/" 2>/dev/null || mkdir -p "$OUT/racers"

V=PASS
case "$RACE:$PRE" in
    PASS:PASS) V=PASS ;;
    *FAIL*) V=FAIL ;;
    *) V=INVALID ;;
esac
say "RESULT: $V $TAG race=$RACE $(echo "$CHAIN" | sed 's/^CHAIN: //; s/\([a-z_]*\)=/race_\1=/g') preempt=$PRE v_ok=$V_OK v_conflict=$V_CONFLICT x=$X y=$Y head=$HEAD restored=$RESTORED test_keys_left=$LEFT lba=$LBA lbs=$LBS out=$OUT"
[ "$V" = PASS ] && exit 0
[ "$V" = FAIL ] && exit 1
exit 3
