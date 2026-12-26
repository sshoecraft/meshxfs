#!/bin/bash
# tests/caw_claim_kill_lap.sh <configuration>
#
# D-CAW-TWO-NODES-CLAIM-ONE-INODE-IN-TWO-LOCK-SLOTS-AND-BOTH-KEEP-IT, the death half: a node dies between landing
# an unconfirmed claim (struct mxfs_caw_lock_slot.claim_pending) and confirming it.  dbg_caw_claim_settle_ms parks
# two claims of V there: an exclusive one, of an inode number it creates again after its journal logged it (the
# recovery manifest must leave it out), and one of the directory S stands in.  S asks for that directory's lock, so
# it is waiting for the unconfirmed claim itself when V is destroyed.  S must recover V and go on.
#
# RESULT: PASS     both claims were parked, S waited, its creates all finished and read back, S logged no shutdown and
#                  no P-RMAN alert, S unmounted, and chk_mxfs is clean
# RESULT: FAIL     S's part did not hold; the parts are named
# RESULT: VACUOUS  a claim was not parked when V was destroyed, or S never waited for one
# RESULT: INVALID  prep or mount
#
# Bound for a queue line: prep 300 + churn 40 + arming 30 + recovery and creates 100 + unmount 40 + chk 60 = 570 s.
set -u
CONFIG=${1:?usage: caw_claim_kill_lap.sh <configuration>}
cd "$(dirname "$0")/.." || exit 2
IFS=, read -r S V extra <<<"${MXFS_POOL_NODES:-}"
[ -n "$S" ] && [ -n "${V:-}" ] && [ -z "${extra:-}" ] || { echo "RESULT: INVALID needs two pool nodes (a lap queue with '#@pool 2')"; exit 2; }
SA=$(tools/mxfs_lab.sh addr "$S") && VA=$(tools/mxfs_lab.sh addr "$V") || { echo "RESULT: INVALID no address"; exit 2; }
MNT=${MXFS_MNT:-/mnt/shared} SSH=tools/mxfs_sshpass.sh P=/sys/module/mxfs/parameters
EV=/mxfs/evidence/caw_claim_dup/$(date -u +%Y%m%dT%H%M%SZ)_kill_${CONFIG//\//-}
mkdir -p "$EV" || { echo "RESULT: INVALID cannot make $EV"; exit 2; }
echo "CCK_START config=$CONFIG S=$S V=$V modargs=[${MXFS_EXTRA_MODARGS:-}] evidence=$EV"
on() { timeout "$2" "$SSH" "$1" "$3" < /dev/null; }     # <addr> <seconds> <command>
MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1 || { tail -3 "$EV/prep.log"; echo "RESULT: INVALID prep failed"; exit 3; }
DEV=$(on "$SA" 15 "findmnt -n -o SOURCE $MNT; echo CCK > /dev/kmsg" | head -1)
case "$DEV" in /*) ;; *) echo "RESULT: INVALID no mount on $S"; exit 4 ;; esac

# S's writer stands in the directory from the start, so that all it needs after V's death is the directory's own lock
on "$VA" 20 "mkdir -p $MNT/k $MNT/k2; sync -f $MNT/k; echo KINO=\$(stat -c %i $MNT/k)" > "$EV/mkdir.txt" 2>&1
on "$SA" 20 "rm -f /tmp/cck_*; cat > /tmp/cck_w.sh <<'W'
cd $MNT/k || exit 1
touch /tmp/cck_in
# the clock is read without a command: starting one here looks at the directory, and waits for its lock
until [ -e /tmp/cck_go ]; do sleep 0.1; read -r up x < /proc/uptime; done
t0=\${up/./}; ok=0; same=0
for i in \$(seq 1 40); do echo s\$i > s\$i && ok=\$((ok+1)); [ \$i = 1 ] && read -r t1 x < /proc/uptime; done; sync -f .
for i in \$(seq 1 40); do [ \"\$(cat s\$i)\" = s\$i ] && same=\$((same+1)); done
read -r t2 x < /proc/uptime; echo CREATED=\$ok READ=\$same FIRST_MS=\$(( (\${t1/./} - t0) * 10 )) ALL_MS=\$(( (\${t2/./} - t0) * 10 )) > /tmp/cck_out
W
(setsid nohup bash /tmp/cck_w.sh > /tmp/cck_err 2>&1 < /dev/null &); sleep 2; ls /tmp/cck_in" > "$EV/enter.txt" 2>&1
grep -q '^/tmp/cck_in' "$EV/enter.txt" || { echo "RESULT: INVALID $S did not enter the directory"; exit 4; }
KINO=$(sed -n 's/^KINO=//p' "$EV/mkdir.txt")
# each round takes the directory's lock from S and gives it back, and logs, frees and lets go of twenty inodes
on "$VA" 40 "echo 1 > $P/dbg_caw_claim_skew
for r in 1 2 3 4 5 6; do echo v > $MNT/k/v\$r; for i in \$(seq 1 20); do echo r\$r > $MNT/k2/f\$i; done; sync -f $MNT/k2; rm -f $MNT/k2/f*; sync -f $MNT/k2; for q in 1 2 3 4; do echo 2 > /proc/sys/vm/drop_caches; done; sleep 0.3; done; echo CHURN_DONE" > "$EV/churn.txt" 2>&1
grep -q CHURN_DONE "$EV/churn.txt" || { echo "RESULT: INVALID churn: $(tail -1 "$EV/churn.txt")"; exit 4; }
# park V's two claims, let S ask for the directory, then destroy V
on "$VA" 30 "ls $MNT/k2 > /dev/null; echo 60000 > $P/dbg_caw_claim_settle_ms; for c in 'stat $MNT/k' 'touch $MNT/k2/new'; do (setsid nohup \$c > /dev/null 2>&1 < /dev/null &); done
for t in \$(seq 1 25); do [ \$(dmesg | grep -c P-CAW-CLAIM-HOLD) -ge 2 ] && break; sleep 0.2; done; dmesg | grep P-CAW-CLAIM-HOLD; echo ARMED" > "$EV/armed.txt" 2>&1
held=$(grep -c 'P-CAW-CLAIM-HOLD.* mode=5 ' "$EV/armed.txt") heldk=$(grep -c "P-CAW-CLAIM-HOLD ino=$KINO " "$EV/armed.txt")
on "$SA" 15 "touch /tmp/cck_go; sleep 1; echo GO" > "$EV/go.txt" 2>&1
timeout 20 virsh -c qemu:///system destroy "$V" > "$EV/destroy.txt" 2>&1
[ "$(timeout 15 virsh -c qemu:///system domstate "$V" 2>/dev/null | head -1)" = "shut off" ] || { echo "RESULT: INVALID $V did not shut off"; exit 4; }
echo "CCK_KILLED $V exclusive_held=$held directory_held=$heldk $(grep -o 'P-CAW-CLAIM-HOLD.*ms=[0-9]*' "$EV/armed.txt" | head -2 | tr '\n' ' ')"

on "$SA" 100 "for t in \$(seq 1 450); do [ -s /tmp/cck_out ] && break; sleep 0.2; done; cat /tmp/cck_out /tmp/cck_err" > "$EV/survivor.txt" 2>&1
on "$SA" 40 "cd /; timeout 35 umount $MNT; echo UMOUNT_RC=\$?; echo VOIDS=\$(cat $P/caw_claim_voids); echo PEND_WAITS=\$(cat $P/caw_claim_pend_waits); dmesg | sed -n '/ CCK\$/,\$p'; echo KMSG_END" > "$EV/kmsg_S.txt" 2>&1
on "$SA" 60 "timeout 55 /src/mxfs/tools/chk_mxfs -n $DEV; echo CHK_RC=\$?" > "$EV/chk.txt" 2>&1
chk=$(sed -n 's/^CHK_RC=//p' "$EV/chk.txt") line=$(grep '^CREATED' "$EV/survivor.txt")
c() { grep -ac "$1" "$EV/kmsg_S.txt"; }
waits=$(sed -n 's/^PEND_WAITS=//p' "$EV/kmsg_S.txt")
why=""
case "$line" in 'CREATED=40 READ=40 '*) ;; *) why="$why survivor[${line:-did not finish}]" ;; esac
grep -q KMSG_END "$EV/kmsg_S.txt" || why="$why log-missing"
[ "$(c 'Shutting down')" = 0 ] || why="$why shutdown"
[ "$(c 'P-RMAN-\(POSTSEAL\|INVALID\|LIVECHECK\)')" = 0 ] || why="$why manifest"
grep -q 'UMOUNT_RC=0' "$EV/kmsg_S.txt" || why="$why unmount"
[ "${chk:-none}" = 0 ] || why="$why chk=${chk:-none}"
T="exclusive_held=$held directory_held=$heldk $line voids=$(sed -n 's/^VOIDS=//p' "$EV/kmsg_S.txt") pend_waits=$waits chk=${chk:-none} evidence=$EV"
[ -z "$why" ] || { echo "RESULT: FAIL$why $T"; exit 1; }
[ "$held" -gt 0 ] && [ "$heldk" -gt 0 ] && [ "${waits:-0}" -gt 0 ] || { echo "RESULT: VACUOUS $T"; exit 3; }
echo "RESULT: PASS $T"
