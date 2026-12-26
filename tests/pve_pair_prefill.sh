#!/bin/bash
# tests/pve_pair_prefill.sh — fill an MXFS-on-DRBD Proxmox pair's mount with many empty files
# created from one host, and read the count back from the other, so a later departure or rejoin
# moves many ledger pages (D-REJOINED-NODE-ANSWERED-A-ROOT-INODE-BAST-11S-LATE-HOLDING-ITS-PEERS-UNMOUNT:
# the defect needs the rejoined host's receive thread to be behind its view-change stream when the
# other host's unmount asks it for a lock, so the stream must outlast the rejoin).
#
# The creation runs ON the creating host, detached (nohup setsid), writing its progress and a closing
# line into /root/pve_pair_prefill.<stamp>.out there; this script reads that file until the closing
# line or the budget.  An ssh that drops does not cut the creation short: the 2026-11-05 prefill2 was
# started through a plain ssh from a background task of a session that ended, and its count was never
# known.  Files already present are counted, not recreated, so a second run tops a tree up.
#
# Usage: tests/pve_pair_prefill.sh
# Env:
#   PVE_PAIR   "<addr> <addr>" or <addr>,<addr> (default the physical pair); participant 0 is the
#              lower address
#   FROM       participant that creates (0 or 1, default 0)
#   MNT        the mount (default /mnt/shared)
#   DIR        directory under MNT (default prefill)
#   NDIRS      directories d000.. (default 16)
#   NFILES     empty files f000000.. per directory (default 1000)
#   CREATE_BUDGET_S  seconds for the creation (default: the files at the slowest single-writer create
#              pace recorded on two TCP nodes, 168/s
#              (D-2NETMESH-MDTEST-PRIVATE-CREATE-168-OPS-210X-SLOWER-THAN-XFS-0-90-132), twice over,
#              plus 30 s; native XFS creates 100,000 empty files in a few seconds, so this is a
#              setup step's bound, not a pace grade, and a slower creation is recorded, not hidden)
#   READ_BUDGET_S    seconds for the other host's count (default: 2 ms per file, twice over, plus
#              30 s: a cold find on MXFS lstat()s every entry)
# Prints PREFILL lines and one RESULT: PASS|FAIL files=<expected> created=<n> existed=<n>
# create_s=<s> readback=<n> readback_s=<s>.  Exit 0 PASS, 1 FAIL (a count short, or a budget
# passed), 2 usage or an unreachable host.
set -u
cd "$(dirname "$0")/.." || exit 2
PVE_PAIR=${PVE_PAIR:-"192.168.1.80 192.168.1.81"}
PVE_PAIR=${PVE_PAIR//,/ }
set -- $PVE_PAIR
[ $# = 2 ] || { echo "RESULT: FAIL usage PVE_PAIR needs two addresses: [$PVE_PAIR]"; exit 2; }
P0=$1; P1=$2
if [ "$(printf '%s\n%s\n' "$P0" "$P1" | sort -V | head -1)" != "$P0" ]; then P0=$2; P1=$1; fi
FROM=${FROM:-0}
case $FROM in 0) SRC=$P0; DST=$P1 ;; 1) SRC=$P1; DST=$P0 ;; *) echo "RESULT: FAIL usage FROM=$FROM"; exit 2 ;; esac
MNT=${MNT:-/mnt/shared}
DIR=${DIR:-prefill}
NDIRS=${NDIRS:-16}
NFILES=${NFILES:-1000}
TOTAL=$((NDIRS * NFILES))
CREATE_BUDGET_S=${CREATE_BUDGET_S:-$((TOTAL * 2 / 168 + 30))}
READ_BUDGET_S=${READ_BUDGET_S:-$((TOTAL * 4 / 1000 + 30))}
stamp=$(date -u +%Y%m%dT%H%M%SZ)
HOUT=/root/pve_pair_prefill.$stamp.out
ssh_to() {  # <bound> <addr> <command>
    timeout "$1" tools/mxfs_sshpass.sh "$2" "$3" < /dev/null 2>/dev/null
}
ssh_in() {  # <bound> <addr> <command>, the caller's stdin passed to it
    timeout "$1" tools/mxfs_sshpass.sh "$2" "$3" 2>/dev/null
}
say() { echo "[$(date -u +%T)] $*"; }
say "PREFILL start from=$SRC other=$DST dir=$MNT/$DIR dirs=$NDIRS files_per_dir=$NFILES total=$TOTAL create_budget_s=$CREATE_BUDGET_S read_budget_s=$READ_BUDGET_S"

for h in "$SRC" "$DST"; do
    m=$(ssh_to 20 "$h" "grep -c ' $MNT mxfs ' /proc/mounts")
    [ "${m:-0}" -ge 1 ] || { echo "RESULT: FAIL files=$TOTAL why=not_mounted_on_$h"; exit 2; }
done

# the creator, sent as a program on the host's stdin and started there detached
ssh_in 30 "$SRC" "cat > /root/pve_pair_prefill.py" <<'EOF'
import os, sys, time
top, ndirs, nfiles = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
t0 = time.time(); made = have = 0
os.makedirs(top, exist_ok=True)
for d in range(ndirs):
    dd = os.path.join(top, "d%03d" % d)
    os.makedirs(dd, exist_ok=True)
    for f in range(nfiles):
        p = os.path.join(dd, "f%06d" % f)
        try:
            os.close(os.open(p, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644))
            made += 1
        except FileExistsError:
            have += 1
    print("PREFILL_DIR %s made=%d have=%d secs=%.1f" % (dd, made, have, time.time() - t0), flush=True)
os.sync()
print("PREFILL_DONE made=%d have=%d secs=%.1f" % (made, have, time.time() - t0), flush=True)
EOF
ssh_to 30 "$SRC" "test -s /root/pve_pair_prefill.py || exit 1; nohup setsid python3 /root/pve_pair_prefill.py $MNT/$DIR $NDIRS $NFILES > $HOUT 2>&1 < /dev/null & sleep 2; test -e $HOUT && echo STARTED" | grep -q STARTED \
    || { echo "RESULT: FAIL files=$TOTAL why=creator_not_started_on_$SRC"; exit 2; }
say "PREFILL creator started on $SRC, output $SRC:$HOUT"

t0=$(date +%s); last=""; done_line=""
while :; do
    sleep 10
    out=$(ssh_to 20 "$SRC" "tail -n 2 $HOUT")
    done_line=$(echo "$out" | grep '^PREFILL_DONE' | tail -1)
    [ -n "$done_line" ] && break
    if echo "$out" | grep -q 'Traceback\|Error'; then
        say "PREFILL creator failed: $(echo "$out" | tail -1)"
        break
    fi
    cur=$(echo "$out" | grep '^PREFILL_DIR' | tail -1)
    [ -n "$cur" ] && [ "$cur" != "$last" ] && { say "$cur"; last=$cur; }
    [ $(( $(date +%s) - t0 )) -ge "$CREATE_BUDGET_S" ] && break
done
create_s=$(( $(date +%s) - t0 ))
made=$(echo "$done_line" | sed -n 's/.*made=\([0-9]*\).*/\1/p')
have=$(echo "$done_line" | sed -n 's/.*have=\([0-9]*\).*/\1/p')
if [ -z "$done_line" ]; then
    say "PREFILL creation did not finish within ${CREATE_BUDGET_S}s; last: $(ssh_to 20 "$SRC" "tail -n 1 $HOUT")"
    echo "RESULT: FAIL files=$TOTAL created=- existed=- create_s=$create_s readback=- readback_s=- why=create_budget"
    exit 1
fi
say "$done_line"

# the other host's count, cold: every entry looked up and lstat()ed there
r0=$(date +%s%3N)
rb=$(ssh_to "$READ_BUDGET_S" "$DST" "find $MNT/$DIR -type f | wc -l")
rrc=$?
readback_s=$(awk -v a="$r0" -v b="$(date +%s%3N)" 'BEGIN {printf "%.1f", (b - a) / 1000}')
verdict=PASS; why=""
[ "$rrc" = 0 ] || { verdict=FAIL; why=" why=readback_rc_$rrc"; }
[ "${rb:-0}" = "$TOTAL" ] || { verdict=FAIL; why="$why why=readback_${rb:-none}_of_$TOTAL"; }
[ $(( ${made:-0} + ${have:-0} )) = "$TOTAL" ] || { verdict=FAIL; why="$why why=created_$((${made:-0} + ${have:-0}))_of_$TOTAL"; }
echo "RESULT: $verdict files=$TOTAL created=${made:-0} existed=${have:-0} create_s=$create_s readback=${rb:--} readback_s=$readback_s$why"
[ "$verdict" = PASS ] && exit 0
exit 1
