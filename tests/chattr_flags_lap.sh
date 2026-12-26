#!/bin/bash
# chattr_flags_lap.sh -- the inode flags of chattr/lsattr (FS_IOC_GETFLAGS/SETFLAGS) on a 2-node
# pair, set on one node and honoured on the other
# (D-CHATTR-IMMUTABLE-FAILS-ON-MESHXFS-SO-PROXMOX-CANNOT-PROTECT-A-TEMPLATE-DISK: Proxmox's
# 'qm template' runs chattr +i on a template's base disk, and MeshXFS answered EOPNOTSUPP).
#
#   1. A writes f and g; A: chattr +i f, chattr +a g (each must exit 0);
#   2. lsattr on A and on B shows 'i' on f and 'a' on g;
#   3. on B: appending to f, truncating f, unlinking f and overwriting g must each fail with
#      "Operation not permitted"; appending to g must succeed;
#   4. B: chattr -i f and chattr -a g (exit 0); lsattr on A then shows neither flag, and A can
#      append to f;
#   5. A: chattr +i f again; both nodes unmount; tools/chk_mxfs -n on A exits 0; A mounts again
#      (tests/remount_node.sh) and lsattr still shows 'i' -- the flag is on the platter.
# Each node's kernel log is followed from a start mark to an end mark and graded for faults.
#
#   PASS   every step as above, no fault line
#   FAIL   otherwise, naming the step
#   ABORT  the VMs could not be held or the pair could not be formed
#
# Bound (derived): hold 15 + prep 37-84 s + 20 node commands x 20 s + unmounts 2 x 30 + chk 120 +
# remount 85 + kernel logs 2 x 30 = ~830 s worst case; a healthy lap is ~2 min.
#
# Usage: [GROUP=g2e] [CONFIG=2/net/mesh/direct4k] tests/chattr_flags_lap.sh <label>
# Exit: 0 PASS, 1 FAIL, 2 ABORT.
set -u
LABEL=${1:?label}
GROUP=${GROUP:-g2e}; CONFIG=${CONFIG:-2/net/mesh/direct4k}
cd "$(dirname "$0")/.." || exit 2
REPO=$PWD
SSH=tools/mxfs_sshpass.sh
. tools/mxfs_lab.sh
. tests/lib/rig.sh
. tests/lib/runlock.sh
read -r A B <<<"$(lab_group "$GROUP" | tr ',' ' ')"
[ -n "${A:-}" ] && [ -n "${B:-}" ] || { echo "LAP chattr_flags ABORT: group $GROUP is not two nodes"; exit 2; }
export MXFS_NODE_LIST="$A,$B"
MNT=/mnt/shared
NR=/src/$(basename "$REPO")
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_chattr_$LABEL
mkdir -p "$OUT"
echo "LAP chattr_flags start $(date -u +%FT%TZ) label=$LABEL at=$CONFIG group=$GROUP A=$A B=$B out=$OUT"
vmhold_take "chattr_flags_lap $LABEL" "$A" "$B" || { echo "LAP chattr_flags ABORT: cannot hold $A $B"; exit 2; }
MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --group "$GROUP" prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 \
    || { echo "LAP chattr_flags ABORT: prep_cluster failed: $(tail -2 "$OUT/prep.log" | tr '\n' ' ' | cut -c1-240)"; exit 2; }
MARK="CHATTR-$LABEL-$$"
KL=/root/chattr.$LABEL.$$.kmsg
for n in "$A" "$B"; do
    rs 20 "$n" "rm -f $KL $KL.pid; nohup setsid sh -c 'echo \$\$ > $KL.pid; exec cat /dev/kmsg > $KL' > /dev/null 2>&1 < /dev/null & echo started" > /dev/null
done
sleep 1
for n in "$A" "$B"; do rs 20 "$n" "echo '$MARK' > /dev/kmsg; cat /sys/module/mxfs/srcversion" > "$OUT/${n}_srcversion.txt"; done
echo "  module $(cat "$OUT/${A}_srcversion.txt")"
D=$MNT/chattr.$LABEL.$$
fail=""
step() {   # <what> <node> <command> <expect: ok|eperm>
    local what=$1 n=$2 cmd=$3 want=$4 out rc
    # the command's own stderr carries "Operation not permitted": rs drops ssh's stderr, so the
    # command's is folded into stdout on the node
    out=$(rs 20 "$n" "{ $cmd; } 2>&1; echo RC=\$?")
    rc=$(sed -n 's/^RC=//p' <<<"$out" | tail -1)
    echo "$what on $n: rc=${rc:-none} $(grep -v '^RC=' <<<"$out" | tr '\n' ' ' | cut -c1-160)" >> "$OUT/steps.txt"
    case "$want" in
        ok)    [ "$rc" = 0 ] || fail="$fail $what on $n: rc=${rc:-none} ($(grep -v '^RC=' <<<"$out" | tr '\n' ' ' | cut -c1-120));" ;;
        eperm) { [ -n "$rc" ] && [ "$rc" != 0 ] && grep -q 'Operation not permitted' <<<"$out"; } \
                   || fail="$fail $what on $n should be refused EPERM: rc=${rc:-none} ($(grep -v '^RC=' <<<"$out" | tr '\n' ' ' | cut -c1-120));" ;;
    esac
}
flags() {   # <node> <file> -> the lsattr flag field
    rs 20 "$1" "lsattr -d $2 2>&1" | awk '{print $1}'
}
step "write f,g" "$A" "mkdir -p $D && echo one > $D/f && echo one > $D/g && sync -f $D" ok
step "chattr +i f" "$A" "chattr +i $D/f" ok
step "chattr +a g" "$A" "chattr +a $D/g" ok
for n in "$A" "$B"; do
    fflags=$(flags "$n" "$D/f"); gflags=$(flags "$n" "$D/g")
    echo "lsattr on $n: f=$fflags g=$gflags" >> "$OUT/steps.txt"
    [[ "$fflags" == *i* ]] || fail="$fail lsattr on $n does not show i on f ($fflags);"
    [[ "$gflags" == *a* ]] || fail="$fail lsattr on $n does not show a on g ($gflags);"
done
step "append to immutable f" "$B" "echo two >> $D/f" eperm
step "truncate immutable f" "$B" "truncate -s 0 $D/f" eperm
step "unlink immutable f" "$B" "rm -f $D/f" eperm
step "overwrite append-only g" "$B" "echo two > $D/g" eperm
step "append to append-only g" "$B" "echo two >> $D/g" ok
step "chattr -i f" "$B" "chattr -i $D/f" ok
step "chattr -a g" "$B" "chattr -a $D/g" ok
fflags=$(flags "$A" "$D/f"); gflags=$(flags "$A" "$D/g")
echo "lsattr on $A after B cleared: f=$fflags g=$gflags" >> "$OUT/steps.txt"
[[ "$fflags" != *i* ]] || fail="$fail $A still shows i on f after $B cleared it ($fflags);"
[[ "$gflags" != *a* ]] || fail="$fail $A still shows a on g after $B cleared it ($gflags);"
step "append to cleared f" "$A" "echo three >> $D/f && sync -f $D" ok
step "chattr +i f again" "$A" "chattr +i $D/f" ok
for n in "$A" "$B"; do
    rs 20 "$n" "echo '$MARK-END' > /dev/kmsg" > /dev/null
    sleep 1
    rs 30 "$n" "kill \$(cat $KL.pid) 2>/dev/null; awk '/$MARK\$/{f=1} f' $KL; rm -f $KL $KL.pid" > "$OUT/${n}_kmsg.txt"
    grep -aq "$MARK-END" "$OUT/${n}_kmsg.txt" || fail="$fail $n's kernel log read holds not both marks;"
done
fault=$(grep -ah 'BUG:\|Oops\|hung_task\|blocked for more than\|Shutting down filesystem\|Corruption' "$OUT/${A}_kmsg.txt" "$OUT/${B}_kmsg.txt" | head -3)
[ -z "$fault" ] || fail="$fail fault line: $(echo "$fault" | tr '\n' ' ' | cut -c1-200);"
dev=$(rs 20 "$A" "awk '\$3 == \"mxfs\" {print \$1; exit}' /proc/mounts")
rs 30 "$B" "timeout 25 umount $MNT; echo urc=\$?" > "$OUT/umount_$B.txt"
rs 30 "$A" "timeout 25 umount $MNT; echo urc=\$?" > "$OUT/umount_$A.txt"
if [ -n "$dev" ] && grep -q '^urc=0$' "$OUT/umount_$A.txt" && grep -q '^urc=0$' "$OUT/umount_$B.txt"; then
    rs 130 "$A" "timeout 120 $NR/tools/chk_mxfs -n $dev; echo CHKRC=\$?" > "$OUT/chk.txt"
    crc=$(grep -o '^CHKRC=[0-9]*' "$OUT/chk.txt" | cut -d= -f2)
    echo "chk_mxfs -n $dev on $A rc=${crc:-none}" >> "$OUT/steps.txt"
    [ "${crc:-x}" = 0 ] || fail="$fail cold chk_mxfs rc=${crc:-none};"
    MXFS_DEV=$dev tests/remount_node.sh "$LABEL" "$A" > "$OUT/remount.txt" 2>&1
    grep -q '^RESULT: PASS' "$OUT/remount.txt" || fail="$fail remount of $A: $(grep -a '^RESULT' "$OUT/remount.txt" | cut -c1-160);"
    fflags=$(flags "$A" "$D/f")
    echo "lsattr on $A after remount: f=$fflags" >> "$OUT/steps.txt"
    [[ "$fflags" == *i* ]] || fail="$fail the immutable flag did not survive the remount ($fflags);"
    rs 20 "$A" "chattr -i $D/f" > /dev/null
else
    fail="$fail the unmounts did not complete (dev='$dev' $(cat "$OUT/umount_$A.txt" "$OUT/umount_$B.txt" | tr '\n' ' '));"
fi
sed 's/^/  /' "$OUT/steps.txt"
if [ -n "$fail" ]; then echo "LAP chattr_flags FAIL:$fail evidence=$OUT"; exit 1; fi
echo "LAP chattr_flags PASS evidence=$OUT"
exit 0
