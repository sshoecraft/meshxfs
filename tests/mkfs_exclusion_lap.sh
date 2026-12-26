#!/bin/bash
# tests/mkfs_exclusion_lap.sh <label> -- mkfs_mxfs -f against a volume something still holds, on two pool nodes A, B.
#
# WHY.  mkfs_mxfs -f formatted after only a node-local O_EXCL open, reading neither the heartbeat table, the PR keys
# nor the offline mark (D-MKFS-MXFS-F-FORMATS-A-VOLUME-WITH-NO-OFFLINE-RUN-EXCLUSION).  MKFS_MXFS_RUN_EXCLUSION=1 makes
# it prove, before its first write, that nothing can be writing the device, and take the offline claim over a readable
# volume (tools/mkfs_mxfs.c mkfs_run_exclusion).  RX=1 is the fix arm, RX=0 the control (today's order).
# ARM:
#   mount  B keeps the volume mounted and writes a file (tests/fill_verify.py) while A runs mkfs_mxfs -f on its LUN.
#          Fix: mkfs refuses (rc != 0) naming the beating slot or the registered key, the regions mkfs writes first
#          unchanged, B's file verifies, B unmounts, chk_mxfs -n clean, no fault line in B's kernel log.  Control: what
#          mkfs does under B (rc 0 = formatted under it) and what B then reports.
#   mark   both unmounted; mxfs_admin on A holds its claim (the mark and its reservation, MXFS_OFF_TEST_HOLD=claimed)
#          while B runs mkfs_mxfs -f.  Fix: refused naming the mark or the run's key, the regions unchanged; once the
#          admin run ends, B's format passes.  Control: B formats under the held run.
#   blank  a LUN whose first 8 MiB were zeroed (no MXFS volume): mkfs_mxfs -f passes ('no MXFS volume'), chk clean.
#   clean  both unmounted cleanly: the control format and the fix format on the same LUN both pass, chk clean; the
#          two walls are printed (the proof's cost).
#   stale  B powered off while mounted (its slot ACTIVE and its PR key left): the fix refuses naming the key (a
#          dead node's key still lets its initiator write); after the keys are cleared (sg_persist, as prep does) the
#          stale slot does not refuse and the format passes.
#   mountreg  as mount, but A's initiator holds a registration first (a key this host left: a mount that ended without
#          its teardown, lapq_ocr1), so the target's Write Exclusive - Registrants Only reservation, which refuses an
#          unregistered A's writes (the mount control's first write fails RESERVATION CONFLICT), lets A write.  Control:
#          mkfs formats under B.  Fix: refused naming the keys (A's own among them) and the beating slot.
#   wiped  (fix only) both unmounted; A's format is killed (SIGKILL) at its 'wiped' hold (MXFS_OFF_TEST_HOLD): the old
#          envelope invalidated, this format's primary superblock sector marked, its MXOR run key and reservation
#          held -- a run stopped where only its mark can be found again (code review of the exclusion, second pass,
#          B3).  B's format refuses (the owner is on another host: 'cannot be shown stopped'), nothing changed; A's
#          rerun takes the run over (its owner dead on A), preempts the stopped run's key, formats; no key left,
#          chk_mxfs -n clean.
# The regions mkfs writes first: the envelope (byte 0), the journal header and the journal's last slot head (the
# journal region is mkfs's first write), read raw on A and hashed before and after.
# RESULT: PASS (every check) | FAIL <checks> | ABORT (an instrument failed).  A control lap's RESULT says EXPOSED=1
#   when mkfs formatted under the holder (the defect shown).
# Env: ARM, RX (1|0), MXFS_CONFIG (default 2/disk/caw/direct), MXFS_NODE_LIST / MXFS_POOL_NODES (2 nodes).
# Bound (derived): power-up 102 s (+ the host power lock 240 s) + prep 300 + arm: two formats with the proof (10 s
#   window + ~20 s of a 128 GiB LUN's format, measured lapq on 2026-11-25: add the measured value here once run)
#   bounded at 90 s each, a 256 MiB fill (~2 s) and verify bounded at 120 s, two unmounts 110 s, a mount 200 s, chk
#   130 s, the admin hold 90 s, captures 60 s: <= 1300 s; line bound 1450 s.
set -u
LABEL=${1:?label}
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
TREE=$(basename "$PWD")
ARM=${ARM:?ARM (mount, mark, blank, clean, stale, mountreg or wiped)}
case $ARM in mount|mark|blank|clean|stale|mountreg|wiped) ;; *) echo "RESULT: ABORT label=$LABEL stage=args ARM $ARM"; exit 2 ;; esac
RX=${RX:-1}
[ "$ARM" = wiped ] && [ "$RX" = 0 ] && { echo "RESULT: ABORT label=$LABEL stage=args the wiped arm has no control"; exit 2; }
# the tools as the lap runs them (a frozen copy for a proof, scripts/freeze_tools.sh; node-visible paths)
MKFS=${MKFS_BIN:-/src/$TREE/tools/mkfs_mxfs}
CHK=${CHK_BIN:-/src/$TREE/tools/chk_mxfs}
export MXFS_NODE_LIST=${MXFS_NODE_LIST:-${MXFS_POOL_NODES:-}}
IFS=, read -r -a ALL <<<"$MXFS_NODE_LIST"
[ "${#ALL[@]}" = 2 ] || { echo "RESULT: ABORT label=$LABEL stage=nodes MXFS_NODE_LIST names ${#ALL[@]} nodes, the lap needs 2"; exit 2; }
A=${ALL[0]}; B=${ALL[1]}
export MXFS_CONFIG=${MXFS_CONFIG:-2/disk/caw/direct}
case "$MXFS_CONFIG" in */disk/*) TRANSPORT=caw ;; *) TRANSPORT=tcp ;; esac
MNT=/mnt/shared
FV="python3 /src/$TREE/tests/fill_verify.py"
OUT=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_mkfsexcl_${ARM}_$LABEL
mkdir -p "$OUT"
fails=0
. "$HERE/tests/lib/rig.sh"
. "$HERE/tests/lib/lap_wait_bound.sh"
s0=$(date +%s); el() { echo $(( $(date +%s) - s0 )); }
field() { grep -aoE "(^| )$2=[^ ]*" "$1" | head -1 | cut -d= -f2; }
abort() { echo "ABORT: $2"; echo "RESULT: ABORT label=$LABEL arm=$ARM rx=$RX stage=$1 evidence=$OUT"; exit 2; }
ck() {  # <what> <got> <want>
    if [ "$2" = "$3" ]; then echo "CHECK PASS $1 ($2)"; else echo "CHECK FAIL $1 got=$2 want=$3"; fails=$((fails + 1)); fi
}
KO=/src/$TREE/mxfs.ko; KO_MD5=$(md5sum mxfs.ko | awk '{print $1}')
if [ -n "${MXFS_KO:-}" ] && [ -r "$MXFS_KO" ]; then KO=$MXFS_KO; KO_MD5=$(md5sum "$MXFS_KO" | awk '{print $1}'); fi
FAULTRX='shutting down filesystem|Shutting down filesystem|BUG:|Oops|WARNING:|[Cc]orruption|Metadata CRC error|I/O error|Structure needs cleaning'
MARK="MKX-$LABEL-$$"
echo "=== mkfs_exclusion_lap label=$LABEL arm=$ARM rx=$RX mkfs=$MKFS ($(md5sum "$MKFS" 2>/dev/null | cut -c1-12)) config=$MXFS_CONFIG A=$A B=$B ko_md5=$KO_MD5 $(date -u +%FT%TZ) ==="

# the other offline run: the tree's mxfs_admin built from source into the lap's evidence directory (node-visible; the
# tools/ binary may predate the claim's test hold, and rebuilding it in place would change it under every other lane)
ADMIN=${ADMIN_BIN:-$OUT/mxfs_admin}
if [ "$ARM" = mark ] && [ -z "${ADMIN_BIN:-}" ]; then
    IFS=. read -r vma vmi vpa < VERSION
    cc -Wall -Wextra -O2 -I"$HERE/include" -DMXFS_VERSION_MAJOR="$vma" -DMXFS_VERSION_MINOR="$vmi" \
        -DMXFS_VERSION_PATCH="$vpa" -o "$ADMIN" tools/mxfs_admin.c 2> "$OUT/admin_build.txt" || abort build "mxfs_admin did not build"
fi

lap_wait_bounded 102 $((102 + 240)) "$OUT/power.waits" scripts/lab_power.sh up "$A" "$B" < /dev/null > "$OUT/power.log" 2>&1 || abort power "power-up of $A $B"
for n in "$A" "$B"; do ensure_src_or_abort "$n"; done
MXFS_FORCE_PREP=1 ./run.sh "$MXFS_CONFIG" --pool prep_cluster < /dev/null > "$OUT/prep.log" 2>&1 || abort prep "prep_cluster failed"
for n in "$A" "$B"; do
    l=$(rs 15 "$n" "awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1" | tr -d '\r\n')
    [ -n "$l" ] || abort device "$n has no mxfs mount after the prep"
    printf -v "LUN_$n" '%s' "$l"
done
lun_of() { local v="LUN_$1"; echo "${!v}"; }
for n in "$A" "$B"; do rs 15 "$n" "echo '$MARK' > /dev/kmsg" > /dev/null; done
umount_node() {  # <node> <tag>: UM_RC
    local u
    value_now_into u "$1" 110 "$OUT/umount_$2.txt" '^UMOUNT_RC=[0-9]+$' "the unmount ($2) on $1" "timeout 90 umount $MNT; echo UMOUNT_RC=\$?"
    printf -v UM_RC '%s' "${u#UMOUNT_RC=}"
}
# the regions mkfs writes first, hashed on A: the envelope, the journal header, the journal's last slot head
head_sum() {  # <tag>
    rsx 40 "$A" "timeout 30 python3 - $(lun_of "$A") <<'EOF'
import os, struct, sys, mmap, hashlib
fd = os.open(sys.argv[1], os.O_RDONLY | os.O_DIRECT)
b = mmap.mmap(-1, 4096)
os.preadv(fd, [b], 0)
h = hashlib.sha256(bytes(b))
jo, js = struct.unpack_from('<QQ', b, 48)
for off in (jo, jo + js - 4096):
    s = mmap.mmap(-1, 4096)
    os.preadv(fd, [s], off - off % 4096)
    h.update(bytes(s))
print('HEAD %s uuid=%s' % (h.hexdigest()[:24], bytes(b[16:32]).hex()[:12]))
EOF" > "$OUT/head_$1.txt" 2>&1
    sed -n 's/^HEAD \([0-9a-f]*\).*/\1/p' "$OUT/head_$1.txt" | head -1
}
mkfs_on() {  # <node> <tag> [env...]: the format, its rc and wall into $OUT/mkfs_<tag>.txt
    local n=$1 tag=$2
    shift 2
    # RX=default: no switch argument at all (the tool's own default), graded as the fix
    local rxenv="MKFS_MXFS_RUN_EXCLUSION=$RX"
    [ "$RX" = default ] && rxenv=""
    # the whole output: the refusal is printed first (stderr), ahead of the key list and the geometry, so a
    # tail cut it off once the key list grew (lapq_mkx4 laps 5, 9, 13 refused correctly and graded FAIL)
    rsx 100 "$n" "t0=\$(date +%s%N); timeout 90 env $rxenv $* $MKFS -f -n 32 $(lun_of "$n") 2>&1 | head -300; echo MKFS_RC=\${PIPESTATUS[0]} wall_ms=\$(( (\$(date +%s%N) - t0) / 1000000 ))" > "$OUT/mkfs_$tag.txt" 2>&1
    capture_require "$OUT/mkfs_$tag.txt" '^MKFS_RC=' "mkfs ($tag) on $n"
}
chk_on() {  # <tag>: chk_mxfs -n on A
    rsx 130 "$A" "timeout 120 $CHK -n $(lun_of "$A") 2>&1 | tail -6; echo CHK_RC=\${PIPESTATUS[0]}" > "$OUT/chk_$1.txt" 2>&1
    capture_require "$OUT/chk_$1.txt" '^CHK_RC=' "chk_mxfs ($1)"
}
names_holder() {  # <file>: 1 when the refusal names a slot, a key or a mark
    grep -qaE 'LIVE: heartbeat slot|REGISTERED|registered PR key|marked in progress|holds the LUN.s reservation|reservation is held by|heartbeating into it' "$1" && echo 1 || echo 0
}
EXPOSED=0
mount_node() {  # <node> <tag> [module args]: 0 when mounted (tests/setup/prep_node.sh on the node's LUN)
    rsx 200 "$1" "MXFS_DEV='$(lun_of "$1")' MXFS_KO='$KO' MXFS_KO_MD5='$KO_MD5' MXFS_REPO='/src/$TREE' MXFS_RETIRE_CONTRACT='' MXFS_EXTRA_MODARGS='${3:-}' timeout 180 bash /src/$TREE/tests/setup/prep_node.sh $TRANSPORT 2>&1; echo PREP_RC=\$?" > "$OUT/mount_$2.txt"
    capture_require "$OUT/mount_$2.txt" '^NODE_PREP_(OK|FAIL)' "the mount ($2) on $1"
    grep -qa '^NODE_PREP_OK' "$OUT/mount_$2.txt"
}
ARM_BODY=$ARM
[ "$ARM" = mountreg ] && ARM_BODY=mount

case $ARM_BODY in
mount)
    umount_node "$A" a_prep
    if [ "$ARM" = mountreg ]; then
        # A's initiator registered (a key this host left), so the reservation B's mount holds lets A write
        rs 40 "$A" "sg_persist --out --register-ignore --param-sark=0xa11ce5eed $(lun_of "$A") >/dev/null 2>&1; sg_persist --in --read-keys $(lun_of "$A") 2>&1 | tail -4" > "$OUT/areg.txt" 2>&1
        ck "mountreg: A's initiator holds the registration (exposure)" "$(grep -ac 'a11ce5eed' "$OUT/areg.txt")" 1
    fi
    rs 15 "$B" "mkdir -p $MNT/mkx" > /dev/null
    rsx 130 "$B" "cd $MNT && timeout 120 $FV fill mkx b0 268435456; echo FV_RC=\$?" > "$OUT/fv_fill.txt" 2>&1
    capture_require "$OUT/fv_fill.txt" '^FV_RC=' "fill on $B"
    ck "B's fill before the format: no error" "$(field "$OUT/fv_fill.txt" errors)" 0
    rs 60 "$B" "sync -f $MNT/mkx" > /dev/null
    h0=$(head_sum before)
    mkfs_on "$A" mount
    h1=$(head_sum after)
    rc=$(field "$OUT/mkfs_mount.txt" MKFS_RC)
    echo "STAGE mkfs under B's mount: rc=$rc wall_ms=$(field "$OUT/mkfs_mount.txt" wall_ms) head ${h0:-?} -> ${h1:-?} ($(grep -aE 'LIVE|REGISTERED|refused|formatted' "$OUT/mkfs_mount.txt" | head -3 | tr '\n' '|' | cut -c1-300))"
    rsx 130 "$B" "cd $MNT && timeout 120 $FV verify mkx; echo FV_RC=\$?" > "$OUT/fv_verify.txt" 2>&1
    echo "STAGE B's verify after: rc=$(field "$OUT/fv_verify.txt" FV_RC) errors=$(field "$OUT/fv_verify.txt" errors) $(tail -1 "$OUT/fv_verify.txt" | cut -c1-160)"
    umount_node "$B" b_after
    window_into "$OUT/win_b.txt" "$B" 40 "$MARK"
    bfault=$(grep -acE "$FAULTRX" "$OUT/win_b.txt")
    chk_on after
    echo "STAGE after: B umount rc=$UM_RC, B kernel fault lines=$bfault ($(grep -aE "$FAULTRX" "$OUT/win_b.txt" | head -2 | cut -c1-160 | tr '\n' '|')), chk -n rc=$(field "$OUT/chk_after.txt" CHK_RC)"
    if [ "$RX" != 0 ]; then
        ck "fix: mkfs refused with B mounted (rc != 0)" "$( [ "$rc" != 0 ] && echo 1 || echo 0)" 1
        ck "fix: the refusal names what holds the volume" "$(names_holder "$OUT/mkfs_mount.txt")" 1
        ck "fix: the regions mkfs writes first unchanged" "$( [ -n "$h0" ] && [ "$h0" = "$h1" ] && echo 1 || echo 0)" 1
        ck "fix: B's file verifies" "$(field "$OUT/fv_verify.txt" FV_RC)" 0
        ck "fix: B unmounts" "$UM_RC" 0
        ck "fix: no fault line in B's kernel log" "$bfault" 0
        ck "fix: chk_mxfs -n clean after" "$(field "$OUT/chk_after.txt" CHK_RC)" 0
        [ "$ARM" = mountreg ] && ck "mountreg fix: A's own key named in the refusal" "$( grep -qa 'a11ce5eed' "$OUT/mkfs_mount.txt" && echo 1 || echo 0)" 1
    else
        [ "$rc" = 0 ] && EXPOSED=1
    fi
    # no registration of the lap's own left on the pool LUN
    [ "$ARM" = mountreg ] && rs 40 "$A" "sg_persist --out --register --param-rk=0xa11ce5eed --param-sark=0 $(lun_of "$A") >/dev/null 2>&1; echo UNREG" > "$OUT/aunreg.txt" 2>&1 ;;
mark)
    umount_node "$B" b_prep; umount_node "$A" a_prep
    rsx 20 "$A" "nohup setsid timeout 150 env MXFS_OFF_TEST_HOLD=claimed:90 $ADMIN -L mkxlbl $(lun_of "$A") > /root/mkx_admin.txt 2>&1 < /dev/null & echo ADMIN_STARTED" > "$OUT/admin_start.txt" 2>&1
    held=0
    for i in $(seq 1 30); do
        rs 15 "$A" "grep -c 'TEST HOLD at claimed for' /root/mkx_admin.txt" 2>/dev/null | grep -q '^1' && { held=1; break; }
        sleep 2
    done
    ck "mxfs_admin on A holds its claim (exposure)" "$held" 1
    h0=$(head_sum before)
    mkfs_on "$B" mark
    h1=$(head_sum after)
    rc=$(field "$OUT/mkfs_mark.txt" MKFS_RC)
    echo "STAGE mkfs on B while A's mxfs_admin holds: rc=$rc ($(grep -aE 'marked|REGISTERED|reservation|refused|formatted' "$OUT/mkfs_mark.txt" | head -3 | tr '\n' '|' | cut -c1-300))"
    for i in $(seq 1 60); do rs 15 "$A" "grep -c 'TEST HOLD at claimed over' /root/mkx_admin.txt" 2>/dev/null | grep -q '^1' && break; sleep 2; done
    sleep 5
    rs 20 "$A" "cat /root/mkx_admin.txt" > "$OUT/admin.txt" 2>&1
    echo "STAGE A's mxfs_admin after its hold: $(grep -aE 'label|refused|failed|no longer|stopping' "$OUT/admin.txt" | tail -2 | tr '\n' '|' | cut -c1-200)"
    if [ "$RX" != 0 ]; then
        mkfs_on "$B" after
        ck "fix: mkfs refused while the run held (rc != 0)" "$( [ "$rc" != 0 ] && echo 1 || echo 0)" 1
        ck "fix: the refusal names the mark or the run's key" "$(names_holder "$OUT/mkfs_mark.txt")" 1
        ck "fix: the regions mkfs writes first unchanged" "$( [ -n "$h0" ] && [ "$h0" = "$h1" ] && echo 1 || echo 0)" 1
        ck "fix: A's run finished its label" "$(grep -ac 'new label = "mkxlbl"' "$OUT/admin.txt")" 1
        ck "fix: once the run ended B's format passes" "$(field "$OUT/mkfs_after.txt" MKFS_RC)" 0
    else
        [ "$rc" = 0 ] && EXPOSED=1
    fi ;;
blank)
    umount_node "$B" b_prep; umount_node "$A" a_prep
    rs 40 "$A" "timeout 30 dd if=/dev/zero of=$(lun_of "$A") bs=1M count=8 oflag=direct 2>&1 | tail -1" > "$OUT/zero.txt" 2>&1
    mkfs_on "$A" blank
    chk_on blank
    ck "blank: the format passes" "$(field "$OUT/mkfs_blank.txt" MKFS_RC)" 0
    [ "$RX" != 0 ] && ck "blank: the device proof ran ('no MXFS volume')" "$(grep -ac 'no MXFS volume' "$OUT/mkfs_blank.txt")" 1
    ck "blank: chk_mxfs -n clean" "$(field "$OUT/chk_blank.txt" CHK_RC)" 0 ;;
clean)
    umount_node "$B" b_prep; umount_node "$A" a_prep
    RX=0 mkfs_on "$A" ctl
    mkfs_on "$A" clean
    chk_on clean
    echo "STAGE clean: control wall_ms=$(field "$OUT/mkfs_ctl.txt" wall_ms), with the proof wall_ms=$(field "$OUT/mkfs_clean.txt" wall_ms)"
    ck "clean: the control format passes" "$(field "$OUT/mkfs_ctl.txt" MKFS_RC)" 0
    ck "clean: the format passes" "$(field "$OUT/mkfs_clean.txt" MKFS_RC)" 0
    [ "$RX" != 0 ] && ck "clean: the proof and the claim ran" "$(grep -ac 'an MXFS volume; proving' "$OUT/mkfs_clean.txt")" 1
    ck "clean: chk_mxfs -n clean" "$(field "$OUT/chk_clean.txt" CHK_RC)" 0 ;;
stale)
    umount_node "$A" a_prep
    # a hard power-off, not scripts/lab_power.sh down (which unmounts first and would leave nothing stale): B dies
    # mounted, its heartbeat record ACTIVE and its PR key registered
    timeout 60 virsh -c qemu:///system destroy "$B" > "$OUT/destroy.txt" 2>&1 || abort power "virsh destroy $B: $(tail -1 "$OUT/destroy.txt")"
    sleep 5
    mkfs_on "$A" stale
    rc=$(field "$OUT/mkfs_stale.txt" MKFS_RC)
    echo "STAGE mkfs with B's stale slot and key: rc=$rc ($(grep -aE 'REGISTERED|0x[0-9a-f]{16}|LIVE|no heartbeat' "$OUT/mkfs_stale.txt" | head -3 | tr '\n' '|' | cut -c1-300))"
    rs 40 "$A" "sg_persist --out --register-ignore --param-sark=0x5eed $(lun_of "$A") >/dev/null 2>&1; sg_persist --out --clear --param-rk=0x5eed $(lun_of "$A") >/dev/null 2>&1; echo CLEARED" > "$OUT/clear.txt" 2>&1
    mkfs_on "$A" cleared
    chk_on stale
    if [ "$RX" != 0 ]; then
        ck "stale: refused while the dead node's key is registered" "$( [ "$rc" != 0 ] && grep -qa 'REGISTERED' "$OUT/mkfs_stale.txt" && echo 1 || echo 0)" 1
        ck "stale: the stale slot did not refuse (no heartbeat advanced)" "$(grep -ac 'no heartbeat advanced' "$OUT/mkfs_stale.txt")" 1
        ck "stale: the remedy is printed" "$(grep -ac 'sg_persist --out --register --param-rk' "$OUT/mkfs_stale.txt")" 1
    fi
    ck "stale: after the keys are cleared the format passes" "$(field "$OUT/mkfs_cleared.txt" MKFS_RC)" 0
    ck "stale: chk_mxfs -n clean" "$(field "$OUT/chk_stale.txt" CHK_RC)" 0 ;;
wiped)
    umount_node "$B" b_prep; umount_node "$A" a_prep
    # A's format, its pid written by the shell it execs from (no timeout wrapper: a SIGKILL to a wrapper would leave
    # the format running); held 120 s at 'wiped', killed well inside that
    rsx 20 "$A" "rm -f /root/mkx_wiped.pid; nohup sh -c 'echo \$\$ > /root/mkx_wiped.pid; exec env MXFS_OFF_TEST_HOLD=wiped:120 $MKFS -f -n 32 $(lun_of "$A")' > /root/mkx_wiped.txt 2>&1 < /dev/null & echo WIPED_STARTED" > "$OUT/wiped_start.txt" 2>&1
    held=0
    for i in $(seq 1 30); do
        rs 15 "$A" "grep -c 'TEST HOLD at wiped for' /root/mkx_wiped.txt" 2>/dev/null | grep -q '^1' && { held=1; break; }
        sleep 2
    done
    rs 20 "$A" "kill -9 \$(cat /root/mkx_wiped.pid) 2>&1; sleep 1; kill -0 \$(cat /root/mkx_wiped.pid) 2>/dev/null && echo STILL_RUNNING || echo KILLED; cat /root/mkx_wiped.txt" > "$OUT/wiped_kill.txt" 2>&1
    ck "wiped: A's format reached its wiped hold" "$held" 1
    ck "wiped: A's format killed there" "$(grep -c '^KILLED$' "$OUT/wiped_kill.txt")" 1
    off=$(sed -n 's/^ *XFS data: *\([0-9]*\) - .*/\1/p' "$OUT/wiped_kill.txt" | head -1)
    # what the stopped run left: the envelope gone, the mark at its primary superblock sector, its run key registered
    left_of() {  # <tag>: 'inprogress=<n> env=<gone|present> magic=<m> head=<hash>' (head: the first 8 MiB + that sector)
        rsx 40 "$A" "timeout 30 python3 - $(lun_of "$A") ${off:-0} <<'EOF'
import os, sys, mmap, hashlib
fd = os.open(sys.argv[1], os.O_RDONLY | os.O_DIRECT)
b = mmap.mmap(-1, 8 << 20)
os.preadv(fd, [b], 0)
env = 'gone' if not any(bytes(b[:4096])) else 'present'
s = mmap.mmap(-1, 4096)
os.preadv(fd, [s], int(sys.argv[2]))
h = hashlib.sha256(bytes(b)); h.update(bytes(s))
print('LEFT inprogress=%d env=%s magic=%s head=%s' % (s[126], env, bytes(s[0:4]).decode('latin-1'), h.hexdigest()[:24]))
EOF
sg_persist --in --read-keys $(lun_of "$A") 2>&1 | grep -E '^ +0x[0-9a-f]+ *$' | sed 's/^ */KEY /'" > "$OUT/left_$1.txt" 2>&1
    }
    left_of killed
    ck "wiped: the envelope is gone" "$(field "$OUT/left_killed.txt" env)" gone
    ck "wiped: the mark stands at the format's primary superblock sector" "$(field "$OUT/left_killed.txt" inprogress)" 1
    ck "wiped: the stopped run's MXOR key is registered" "$(grep -ac '^KEY 0x4d584f52' "$OUT/left_killed.txt")" 1
    h0=$(field "$OUT/left_killed.txt" head)
    mkfs_on "$B" wipedB
    left_of afterB
    echo "STAGE B's format on the stopped run's volume: rc=$(field "$OUT/mkfs_wipedB.txt" MKFS_RC) ($(grep -aE 'cannot be shown|refused|taking it over' "$OUT/mkfs_wipedB.txt" | head -2 | tr '\n' '|' | cut -c1-300))"
    ck "wiped: B's format refused (rc != 0)" "$( [ "$(field "$OUT/mkfs_wipedB.txt" MKFS_RC)" != 0 ] && echo 1 || echo 0)" 1
    ck "wiped: B's refusal names a run it cannot show stopped" "$(grep -ac 'cannot be shown stopped' "$OUT/mkfs_wipedB.txt")" 1
    ck "wiped: nothing changed by B" "$( [ -n "$h0" ] && [ "$h0" = "$(field "$OUT/left_afterB.txt" head)" ] && echo 1 || echo 0)" 1
    mkfs_on "$A" wipedA
    left_of afterA
    chk_on wiped
    echo "STAGE A's rerun: rc=$(field "$OUT/mkfs_wipedA.txt" MKFS_RC) wall_ms=$(field "$OUT/mkfs_wipedA.txt" wall_ms) ($(grep -aE 'taking it over|preempted|refused' "$OUT/mkfs_wipedA.txt" | head -3 | tr '\n' '|' | cut -c1-300))"
    ck "wiped: A's rerun passes" "$(field "$OUT/mkfs_wipedA.txt" MKFS_RC)" 0
    ck "wiped: A's rerun took the stopped run over" "$(grep -ac "a stopped mkfs_mxfs run's mark" "$OUT/mkfs_wipedA.txt")" 1
    # on its own host the stopped run's registration is moved to the new run's key (REGISTER with it as the old key,
    # tools/mxfs_offline.h mxfs_off_resv_take), not preempted: what counts is that no key is left after the release
    ck "wiped: no key left on the LUN (the stopped run's included)" "$(grep -ac '^KEY ' "$OUT/left_afterA.txt")" 0
    ck "wiped: chk_mxfs -n clean" "$(field "$OUT/chk_wiped.txt" CHK_RC)" 0 ;;
esac

if [ "$RX" = 0 ] && { [ "$ARM" = mount ] || [ "$ARM" = mark ] || [ "$ARM" = mountreg ]; }; then
    echo "RESULT: $( [ $EXPOSED = 1 ] && echo PASS || echo FAIL ) label=$LABEL arm=$ARM control EXPOSED=$EXPOSED fails=$fails wall=$(el)s evidence=$OUT"
    [ $EXPOSED = 1 ]; exit $?
fi
echo "RESULT: $( [ $fails = 0 ] && echo PASS || echo FAIL ) label=$LABEL arm=$ARM rx=$RX fails=$fails wall=$(el)s evidence=$OUT"
[ $fails = 0 ]
