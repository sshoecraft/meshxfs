#!/bin/bash
# tests/shared_manual_own_boot_lap.sh <arm 0|1> <label> [config]
#
# For D-FENCE-MANUAL-CERTIFIES-OWN-EARLIER-BOOT-BY-RUNNING-WARM-REBOOT: on the shared attachment
# with fence=manual, a node's own earlier boot that ended uncleanly is ended only by an operator's
# confirmation of THAT boot (dlm/v5_mount.c v5_shared_boot_ended, switch manual_own_boot_confirm;
# 0 = the old rule, this boot running certifies it: the control).  The shared attachment is any
# non-DRBD device mounted with a fence method other than scsipr, so the rig's own LUN reaches it
# with -o fence=manual,peers=A/B (as tests/shared_quorum_refusal_lap.sh does).
#
# Run from a lap queue with '#@pool 2' (A = MXFS_POOL_NODES[0], B = [1]).  Steps:
#   prep <config> (default 2/net/mesh/direct) on the pool; both unmount; the LUN's reservations
#   cleared; the LUN formatted again from A (a volume no scsipr mount has used); A and B mount
#   fence=manual; B unmounts cleanly (so A alone must judge its own earlier boot); A writes 16 x
#   1 MiB files, each fsynced (the ACKED set, md5s kept on the lab host), starts an unsynced writer,
#   and its VM is destroyed mid-write and started again (tools/node_power.sh); A loads the SAME
#   module it ran (its node-local /root/mxfs.ko.prep, srcversion checked) with
#   manual_own_boot_confirm=<arm>, and mounts fence=manual alone.
#   arm 0 (control): the mount certifies the earlier boot with no operator: a certificate with
#     obs=host-booted-again, no P-FENCE-OWN-BOOT-CONFIRM-NEEDED.
#   arm 1 (fix): no obs=host-booted-again certificate; P-FENCE-OWN-BOOT-CONFIRM-NEEDED names the
#     request id, the confirm command and THAT boot (boot= is A's boot id before the crash); the
#     mount does not certify the boot before the confirmation and returns within its bound
#     (mounted or refused, never hung).  The lap then confirms that id in
#     /proc/fs/mxfs/fence_confirm; a refused mount is tried again and must mount; a certificate
#     with obs=operator-confirmed must follow.
#   The first mount after the restart is a lone mount after a total outage: the bootstrap's two
#   frozen-table windows (64 s each, measured: tests/vsphere_shared_fence.sh), one slice replay
#   (~7 s) and prep + arm (~9 s) = ~144 s, bound 170 s (as that harness's); the fix arm adds the
#   fence series' BLOCKED wait (fence_blocked_after_ms 120 s) before the bootstrap refuses = ~267 s,
#   bound 300 s.  The mount after the confirmation resumes without scanning (~21 s), bound 70 s.
#   Both arms: every ACKED file reads back with its md5 after the final mount.
#   VALID only with P-SHARED-OWN-EARLIER-BOOT on A after the restart (the own branch was judged);
#   otherwise VACUOUS (ABORT).
# The VM destroy is a COLD reset, so this lap proves the confirmation gate, not the warm-reboot
# loss itself (a kexec'd boot's queued writes); the gate is what the record's fix changes.
#
# Bound (derived; the prep's config-lock wait is recorded and not counted, tests/lap_queue.sh):
# prep 300 + unmounts 60 + PR clear 30 + reformat 180 + two mounts 2 x 70 + B's unmount 60 + the
# acked writes 60 + the destroy 60 + start 60 + ssh 240 + insmod 30 + the first mount (control 180,
# fix 310 with its ssh) + md5 reads 60 + unmount 60 + logs 30 = control 1550 s; the fix adds
# confirm 20 + second mount 80 + certificate wait 60 and the longer first mount = 1840 s.
# Exit: 0 PASS; 1 FAIL; 2 ABORT (usage, setup, VACUOUS).
set -u
ARM=${1:-}; LABEL=${2:-}; CONFIG=${3:-2/net/mesh/direct}
case "$ARM" in 0|1) ;; *) echo "RESULT: ABORT usage: $0 <arm 0|1> <label> [config]"; exit 2 ;; esac
[ -n "$LABEL" ] || { echo "RESULT: ABORT usage: no label"; exit 2; }
[ -n "${MXFS_POOL_NODES:-}" ] || { echo "RESULT: ABORT label=$LABEL no pool nodes: run it from a lap queue with '#@pool 2'"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
IFS=, read -r -a NODES <<<"$MXFS_POOL_NODES"
[ "${#NODES[@]}" -eq 2 ] || { echo "RESULT: ABORT label=$LABEL needs exactly two pool nodes ($MXFS_POOL_NODES)"; exit 2; }
A=${NODES[0]}; B=${NODES[1]}
AIP=$(tools/mxfs_lab.sh addr "$A"); BIP=$(tools/mxfs_lab.sh addr "$B")
MNT=${MXFS_MNT:-/mnt/shared}
EV=/mxfs/evidence/$(date -u +%Y%m%dT%H%M%SZ)_smob_$LABEL
mkdir -p "$EV" || exit 2
MARK="SMOB-$LABEL-$$"
OPTS_M="fence=manual,peers=$AIP/$BIP"
P=/sys/module/mxfs/parameters
on() { timeout "$1" tools/mxfs_sshpass.sh "$2" "$3" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'; return "${PIPESTATUS[0]}"; }
say() { echo "[$(date -u +%T)] $*" | tee -a "$EV/summary.txt"; }
abort() { say "RESULT: ABORT label=$LABEL arm=$ARM $* evidence=$EV"; exit 2; }
failed=""
say "SMOB start label=$LABEL arm=$ARM config=$CONFIG A=$A($AIP) B=$B($BIP) evidence=$EV"

# 1. prep, both unmounted, reservations cleared, a fresh format from A
MXFS_FORCE_PREP=1 MXFS_CONFIG_LOCK_WAIT_S=${MXFS_CONFIG_LOCK_WAIT_S:-300} ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1 \
    || abort "the prep failed (rc=$?)"
declare -A DEV
for n in "$A" "$B"; do
    a=$(tools/mxfs_lab.sh addr "$n")
    DEV[$n]=$(on 15 "$a" "findmnt -n -o SOURCE $MNT" | tail -1)
done
case "${DEV[$A]}${DEV[$B]}" in */dev/*/dev/*) ;; *) abort "no live mount after the prep";; esac
SV0=$(on 10 "$AIP" "cat /sys/module/mxfs/srcversion" | tail -1)
say "DEV A=${DEV[$A]} B=${DEV[$B]} srcversion=$SV0"
for n in "$AIP" "$BIP"; do
    ( on 60 "$n" "timeout 55 umount $MNT; echo umount_rc=\$?" > "$EV/umount0_$n.out" ) &
done
wait
for n in "$AIP" "$BIP"; do grep -q '^umount_rc=0$' "$EV/umount0_$n.out" || abort "the unmount before the test on $n: $(tr '\n' ' ' < "$EV/umount0_$n.out")"; done
r=$(on 30 "$AIP" "sg_persist --out --register-ignore --param-sark=0x5eed ${DEV[$A]} >/dev/null 2>&1; sg_persist --out --clear --param-rk=0x5eed ${DEV[$A]} >/dev/null 2>&1; sg_persist --in --read-keys ${DEV[$A]} 2>&1 | tail -3")
echo "$r" > "$EV/pr_clear.txt"
echo "$r" | grep -qi 'no registered reservation keys' || abort "reservation keys left after the clear"
slices=$(sed -n 's/.*, \([0-9][0-9]*\) log slices) for .*/\1/p' "$EV/prep.log" | head -1)
[ -n "$slices" ] || abort "no slice count in the prep log"
r=$(on 180 "$AIP" "MXFS_DEV='${DEV[$A]}' MXFS_LOG_SLICES=$slices MXFS_MKFS_OPTS='${MXFS_MKFS_OPTS:-}' bash /src/mxfs/tests/setup/prep_fs.sh 2>&1 | tail -4")
echo "$r" > "$EV/reformat.txt"
grep -q 'FS_PREP_OK' <<<"$r" || abort "the reformat failed"

# 2. both mount fence=manual; B leaves cleanly
for n in "$AIP" "$BIP"; do
    on 10 "$n" "echo '$MARK' > /dev/kmsg" > /dev/null
done
for n in "$A" "$B"; do
    a=$(tools/mxfs_lab.sh addr "$n")
    on 70 "$a" "timeout 60 mount -t mxfs -o $OPTS_M ${DEV[$n]} $MNT; echo mount_rc=\$?; dmesg | sed -n '/$MARK/,\$p' | grep -ac 'P-SHARED-ARM-MANUAL'" > "$EV/mount_m_$n.out"
    grep -q '^mount_rc=0$' "$EV/mount_m_$n.out" || abort "the fence=manual mount on $n: $(tr '\n' ' ' < "$EV/mount_m_$n.out")"
done
on 60 "$BIP" "timeout 55 umount $MNT; echo umount_rc=\$?" > "$EV/umount_b.out"
grep -q '^umount_rc=0$' "$EV/umount_b.out" || abort "B's clean unmount: $(tr '\n' ' ' < "$EV/umount_b.out")"

# 3. A: the acked set (each fsynced), an unsynced writer, then its VM destroyed mid-write
on 60 "$AIP" "mkdir -p $MNT/smob && for i in \$(seq 1 16); do head -c 1048576 /dev/urandom > $MNT/smob/acked_\$i.dat && sync -f $MNT/smob/acked_\$i.dat && md5sum $MNT/smob/acked_\$i.dat || echo WRITE_FAIL \$i; done" > "$EV/acked.txt"
grep -q WRITE_FAIL "$EV/acked.txt" && abort "an acked write failed"
nack=$(grep -cE '^[0-9a-f]{32} ' "$EV/acked.txt")
[ "$nack" = 16 ] || abort "only $nack acked files recorded"
BOOT0=$(on 10 "$AIP" "cat /proc/sys/kernel/random/boot_id" | tail -1)
on 15 "$AIP" "nohup setsid sh -c 'i=0; while :; do head -c 1048576 /dev/urandom > $MNT/smob/inflight_\$i.dat; i=\$((i+1)); done' > /dev/null 2>&1 < /dev/null & echo WRITER_STARTED" > "$EV/writer.txt"
sleep 3
say "CRASH $A boot=$BOOT0 acked=$nack"
timeout 60 tools/node_power.sh destroy "$A" > "$EV/destroy.txt" 2>&1 || abort "could not destroy $A"
timeout 60 tools/node_power.sh start "$A" > "$EV/start.txt" 2>&1 || abort "could not start $A"
t0=$(date +%s); up=no
while [ $(( $(date +%s) - t0 )) -lt 240 ]; do
    on 10 "$AIP" "echo NODE_UP" | grep -q NODE_UP && { up=yes; break; }
    sleep 5
done
[ "$up" = yes ] || abort "$A did not answer ssh within 240 s of its start"
BOOT1=$(on 10 "$AIP" "cat /proc/sys/kernel/random/boot_id" | tail -1)
[ -n "$BOOT1" ] && [ "$BOOT1" != "$BOOT0" ] || abort "A's boot id did not change ($BOOT0 -> $BOOT1)"

# 4. the same module, the arm's switch, a mark, one bounded mount attempt
r=$(on 30 "$AIP" "insmod /root/mxfs.ko.prep force_transport=1 target_cache_protected=1 log_repeat_limit=0 manual_own_boot_confirm=$ARM; echo insmod_rc=\$?; echo srcversion=\$(cat /sys/module/mxfs/srcversion); echo param=\$(cat $P/manual_own_boot_confirm); echo '$MARK-R' > /dev/kmsg")
echo "$r" > "$EV/insmod.txt"
grep -q '^insmod_rc=0$' <<<"$r" || abort "insmod on $A after the restart: $(tr '\n' ' ' <<<"$r")"
grep -qx "srcversion=$SV0" <<<"$r" || abort "A loaded a different module after the restart (want srcversion $SV0)"
grep -qx "param=$ARM" <<<"$r" || abort "manual_own_boot_confirm reads [$(sed -n 's/^param=//p' <<<"$r")], not $ARM"
# mnt1 <bound s>: one mount attempt under that bound (the ssh gets 10 s more)
mnt1() { on $(( $1 + 10 )) "$AIP" "s=\$(date +%s%N); timeout $1 mount -t mxfs -o $OPTS_M ${DEV[$A]} $MNT; echo mount_rc=\$? ms=\$(( (\$(date +%s%N) - s) / 1000000 )); findmnt -n $MNT > /dev/null && echo mounted=1 || echo mounted=0"; }
[ "$ARM" = 0 ] && M1B=170 || M1B=300
mnt1 $M1B > "$EV/mount1.out"
say "MOUNT1 $(tr '\n' ' ' < "$EV/mount1.out")"
on 20 "$AIP" "dmesg | sed -n '/$MARK-R/,\$p'" > "$EV/kmsg_after_mount1.txt"
K1="$EV/kmsg_after_mount1.txt"
grep -q "$MARK-R" "$K1" || abort "the kernel log window after the restart has no mark"
own=$(grep -ac 'P-SHARED-OWN-EARLIER-BOOT' "$K1")
hba1=$(grep -aE 'P238-SHARED-FENCE-ENDED|P-BOOT-TAKEOVER-FENCE-SHARED ' "$K1" | grep -ac 'host-booted-again')
need=$(grep -ac 'P-FENCE-OWN-BOOT-CONFIRM-NEEDED' "$K1")
ended1=$(grep -acE 'P238-SHARED-FENCE-ENDED|P-BOOT-TAKEOVER-FENCE-SHARED .*its boot has ended' "$K1")
m1rc=$(sed -n 's/^mount_rc=\([0-9]*\).*/\1/p' "$EV/mount1.out" | tail -1)
m1=$(grep -c '^mounted=1$' "$EV/mount1.out")
say "SMOB after mount1: own_branch=$own host_booted_again_certs=$hba1 confirm_needed=$need certs=$ended1 mount_rc=${m1rc:-?} mounted=$m1"
[ "$own" -ge 1 ] || abort "VACUOUS: no P-SHARED-OWN-EARLIER-BOOT on $A -- its own earlier boot was never judged"
[ "${m1rc:-124}" != 124 ] || failed="$failed the mount after the restart ran past its $M1B s bound;"

if [ "$ARM" = 0 ]; then
    [ "$hba1" -ge 1 ] || failed="$failed CONTROL did not reproduce: no obs=host-booted-again certificate;"
    [ "$need" = 0 ] || failed="$failed CONTROL did not reproduce: an operator confirmation was asked for;"
    [ "$m1" = 1 ] || failed="$failed CONTROL: the mount after the restart did not mount;"
else
    [ "$hba1" = 0 ] || failed="$failed $hba1 obs=host-booted-again certificate(s) with the fix on;"
    [ "$need" -ge 1 ] || failed="$failed no P-FENCE-OWN-BOOT-CONFIRM-NEEDED;"
    [ "$ended1" = 0 ] || failed="$failed a certificate before any confirmation ($ended1);"
    id=$(sed -n 's/.*P-FENCE-OWN-BOOT-CONFIRM-NEEDED id=\([0-9a-f]*\) .*/\1/p' "$K1" | grep -v '^0$' | tail -1)
    # the request must name THAT boot: A's boot id before the crash
    nb=$(grep -a 'P-FENCE-OWN-BOOT-CONFIRM-NEEDED' "$K1" | grep -aic "boot=$BOOT0")
    [ "$nb" -ge 1 ] || failed="$failed the confirmation request does not name A's boot before the crash ($BOOT0);"
    if [ -z "$id" ]; then
        failed="$failed no request id in P-FENCE-OWN-BOOT-CONFIRM-NEEDED;"
    else
        on 20 "$AIP" "echo 'confirm $id' > /proc/fs/mxfs/fence_confirm; echo confirm_rc=\$?; cat /proc/fs/mxfs/fence_confirm" > "$EV/confirm.txt"
        say "CONFIRM id=$id $(tr '\n' ' ' < "$EV/confirm.txt" | cut -c1-400)"
        grep -q '^confirm_rc=0$' "$EV/confirm.txt" || failed="$failed the confirmation of $id was not accepted;"
        if [ "$m1" != 1 ]; then
            mnt1 70 > "$EV/mount2.out"
            say "MOUNT2 $(tr '\n' ' ' < "$EV/mount2.out")"
            grep -q '^mounted=1$' "$EV/mount2.out" || failed="$failed the mount after the confirmation did not mount;"
            # the refused mount left the term for a resume: the next one must re-drive
            # its own standing attempt (P-BOOT-FENCE-RESUME-OWN), never refuse the
            # volume (P-BOOT-REFUSING), as lapq_smob1 lap 4 measured.  Counted past
            # mount 1's window so only this mount's lines are graded.
            on 20 "$AIP" "dmesg | sed -n '/$MARK-R/,\$p'" > "$EV/kmsg_after_mount2.txt"
            K2="$EV/kmsg_after_mount2.txt"
            ro2=$(( $(grep -ac 'P-BOOT-FENCE-RESUME-OWN' "$K2") - $(grep -ac 'P-BOOT-FENCE-RESUME-OWN' "$K1") ))
            rf2=$(( $(grep -ac 'P-BOOT-REFUSING' "$K2") - $(grep -ac 'P-BOOT-REFUSING' "$K1") ))
            say "SMOB after mount2: resume_own=$ro2 boot_refusing=$rf2"
            [ "$ro2" -ge 1 ] || failed="$failed the mount after the confirmation did not re-drive its own standing attempt (no P-BOOT-FENCE-RESUME-OWN);"
            [ "$rf2" = 0 ] || failed="$failed the mount after the confirmation refused the volume (P-BOOT-REFUSING);"
        fi
        t0=$(date +%s); okc=0
        while [ $(( $(date +%s) - t0 )) -lt 60 ]; do
            okc=$(on 15 "$AIP" "dmesg | sed -n '/$MARK-R/,\$p' | grep -aE 'P238-SHARED-FENCE-ENDED|P-BOOT-TAKEOVER-FENCE-SHARED ' | grep -ac 'operator-confirmed'" | tr -dc '0-9')
            [ "${okc:-0}" -ge 1 ] && break
            sleep 3
        done
        [ "${okc:-0}" -ge 1 ] || failed="$failed no obs=operator-confirmed certificate within 60 s of the confirmation;"
    fi
fi

# 5. every acked file reads back (both arms), then A leaves
mounted=$(on 10 "$AIP" "findmnt -n $MNT > /dev/null && echo 1 || echo 0" | tail -1)
if [ "$mounted" = 1 ]; then
    on 60 "$AIP" "sync; echo 3 > /proc/sys/vm/drop_caches; md5sum $MNT/smob/acked_*.dat" > "$EV/readback.txt"
    bad=0
    while read -r sum f; do
        g=$(grep -aF " $f" "$EV/readback.txt" | awk '{print $1}' | head -1)
        [ "$g" = "$sum" ] || { bad=$((bad + 1)); echo "MISMATCH $f want=$sum got=${g:-missing}" >> "$EV/readback_bad.txt"; }
    done < <(grep -E '^[0-9a-f]{32} ' "$EV/acked.txt")
    say "READBACK acked=$nack bad=$bad"
    [ "$bad" = 0 ] || failed="$failed $bad of $nack acked files did not read back;"
    on 60 "$AIP" "rm -rf $MNT/smob; timeout 55 umount $MNT; echo umount_rc=\$?" > "$EV/umount_end.out"
else
    failed="$failed A was not mounted for the read-back (acked files unverified);"
fi
on 20 "$AIP" "dmesg | sed -n '/$MARK-R/,\$p'" > "$EV/kmsg_$A.txt"
on 20 "$AIP" "echo 1 > $P/manual_own_boot_confirm" > /dev/null   # the default back for whatever runs next
fault=$(grep -acE 'BUG:|Oops|hutting down filesystem|Corruption' "$EV/kmsg_$A.txt")
[ "$fault" = 0 ] || failed="$failed $fault fault line(s) on $A;"
if [ -n "$failed" ]; then say "RESULT: FAIL label=$LABEL arm=$ARM:$failed evidence=$EV"; exit 1; fi
say "RESULT: PASS label=$LABEL arm=$ARM evidence=$EV"
exit 0
