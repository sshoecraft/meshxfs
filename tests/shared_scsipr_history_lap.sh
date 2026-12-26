#!/bin/bash
# tests/shared_scsipr_history_lap.sh <configuration> <group> <pr_read 0|1> <keys cleared|kept>
#
# For D-SHARED-ATTACHMENT-MOUNT-FAILS-ON-A-VOLUME-LAST-MOUNTED-UNDER-SCSIPR-FENCING: a mount on the
# shared attachment (a non-DRBD device mounted with fence=manual, peers=A/B) of a volume whose last
# mounts ran under fence=scsipr and released cleanly.  Each scsipr clean release leaves its slot
# RETIRE_PENDING until its key is shown no longer registered.  Before the fix a shared mount, which
# holds no PR context, could never show it, so its admission held to the barrier's 30 s bound and the
# mount failed EBUSY (lapq_sqr1, both nodes, all three laps).  With shared_retire_pr_read=1 the
# shared mount reads the device's registrations for that settlement (dlm/v5_mount.c
# v5_shared_retire_settle, dlm/scsipr.c mxfs_scsipr_settle_released) and publishes the slot EMPTY
# when the key is in neither read of one coherent bracket; a key still registered holds as before.
#
# A fresh prep of <group> (formats the LUN and mounts both nodes under the rig's default fencing,
# scsipr), the LUN's registered keys read while both scsipr mounts are live, both nodes unmounted
# cleanly at once (each leaves its slot RETIRE_PENDING), the keys left on the LUN read back, then:
#   keys=cleared  the LUN's registrations cleared from A (REGISTER AND IGNORE + CLEAR) and read back:
#                 none may be left (as lapq_sqr1 did before its shared mounts)
#   keys=kept     the prep's keys registered: if the unmounts left any, nothing is touched; if they
#                 left none (a clean scsipr unmount's unregister completes before umount returns:
#                 lapq_ssh1 lap 9 read no keys after both unmounts), each key read before the
#                 unmounts is registered again, the first from A and the second from B (one key per
#                 I_T nexus), and read back.  The lap is INVALID unless every key the shared mount's
#                 reads name is one of them, so the reads measured the departed incarnations' keys.
# then shared_retire_pr_read set to <pr_read> on both nodes and read back, and A, then B, mounts
# -o fence=manual,peers=A/B (one bounded attempt each, its wall measured on the node).  If both mount,
# a file written and fsynced on each must read back with the same md5 on the other.  Both unmount,
# and the LUN's registrations are cleared again so the next prep of the group meets none.
#
# Each node's kernel log from the lap's mark is kept, and the lap counts in it: the slots the two
# scsipr unmounts released (P304-RETIRE-PENDING-RELEASED between the lap's mark and a second mark
# written once both unmounts returned; the shared mounts' own unmounts at the end release their slots
# too, publish them EMPTY themselves (P304-RETIRE-COMPLETED-SELF) and are not the history under
# test: lapq_ssh1 counted them and graded three correct laps NOT-AS-PREDICTED), the shared mount's reads
# (P-SHARED-RETIRE-PR-READ result=EMPTY|REGISTERED|UNKNOWN|CHANGED|DEFERRED), the scsipr layer's proof
# (P-PR-SETTLE-RELEASED-ABSENT), slots published EMPTY (P304-RETIRE-COMPLETED-BY-PEER slot=),
# admission holds (P-ADMIT-RETIRE-PENDING-HELD), P304-RETIRE-UNKNOWN-STALLED, and the barrier's
# results (P-BARRIER-CLOCK result=).
# Prints SSH lines per step and
#   SSH_LAP config= group= pr_read= keys= keys_after_umount= released_slots= mount_a=<rc>/<mounted>/<ms>
#           mount_b=... read_empty= read_registered= read_unknown= proof= emptied= held= stalled=
#           bound= crossread=<OK|FAIL|-> verdict=<AS-PREDICTED|NOT-AS-PREDICTED|INVALID> evidence= <utc>
# AS-PREDICTED, by arm (written before any lap ran; the batch header restates them):
#   pr_read=1 keys=cleared  both mount (rc=0, mounted), every released slot published EMPTY, at least
#                           one read result=EMPTY, no result=REGISTERED, no admission hold, no barrier
#                           at result=bound, the cross reads match
#   pr_read=0 keys=cleared  A's mount fails (rc!=0, not mounted) with its barrier at result=bound and an
#                           admission hold or P304-RETIRE-UNKNOWN-STALLED, and no P-SHARED-RETIRE-PR-READ
#                           line on either node (the switch issued no read): lapq_sqr1's failure
#   pr_read=1 keys=kept     A's mount fails as the control does, with at least one read
#                           result=REGISTERED and none result=EMPTY
# REFUSE_MS=<ms> (D-SHARED-MOUNT-REFUSING-A-REGISTERED-LEGACY-KEY-BLOCKS-31S-BEFORE-EBUSY): also set
# shared_registered_refuse_ms to <ms> on both nodes beside shared_retire_pr_read and read it back;
# the lap counts the early refusals (P-ADMIT-SHARED-KEY-REGISTERED, P-BARRIER-CLOCK result=refused)
# and these rules replace the two pr_read=1 rules above (unset, nothing about the switch is
# touched and the rules above stand):
#   keys=kept,    ms > 0  both mounts fail (rc!=0, not mounted), each in under <ms> + 5000 ms
#                         (~1.8 s before the barrier, one 1 s poll, margin), at least one early
#                         refusal and no barrier at result=bound, at least one read
#                         result=REGISTERED and none result=EMPTY
#   keys=kept,    ms = 0  A's mount fails at the bound (result=bound), no early refusal, at least
#                         one read result=REGISTERED and none result=EMPTY: the control
#   keys=cleared, ms > 0  the pr_read=1 keys=cleared rule above, and no early refusal
# REFUSE_MS unset with pr_read=1: the module's own shared_registered_refuse_ms is read on both nodes
# (never written; INVALID if the two differ or it cannot be read) and graded as if the line had set
# it, by the ms rules above: a build whose default is 5000 must refuse early, a build whose default
# is 0 must wait to the bound.  SSH_LAP says which with refuse_src=set|module.  Without that read
# a kept lap on either build passed the same pr_read=1 rule, so it could not tell the default.
# INVALID: the setup did not take (prep, the unmounts, the key clear, nothing kept to test, the
# switch missing from the module or not read back); it says which.
# Evidence: /mxfs/evidence/shared_scsipr_history/<stamp>_<config>_<group>_r<pr_read>_<keys>/.
# Exit: 0 AS-PREDICTED; 1 NOT-AS-PREDICTED; 3 prep failed; 4 INVALID; 2 usage.
#
# Bound for a lap queue line (derived): prep 300 s (run.sh prep_cluster's budget) + two unmounts in
# parallel 60 s + the key read and clear 30 s + the switch set and read back on two nodes 20 s + two
# mounts 2 x 70 s (a mount takes ~5 s, D-MOUNT-HAS-A-FIXED-FIVE-SECOND-FLOOR-ON-ANY-LUN; the failing
# arms wait the admission barrier's 30 s bound; 60 s is a hang, plus the ssh) + two writes 2 x 30 s +
# two cross reads 2 x 30 s + two unmounts in parallel 60 s + two log pulls 2 x 20 s + the closing key
# clear 30 s = 800 s.
set -u
CONFIG=${1:-}
GROUP=${2:-}
ARM=${3:-}
KEYS=${4:-}
case "$ARM:$KEYS" in 0:cleared|1:cleared|1:kept|0:kept) ;; *) echo "SSH_FAIL usage: $0 <configuration> <group> <pr_read 0|1> <keys cleared|kept>"; exit 2 ;; esac
[ -n "$CONFIG" ] && [ -n "$GROUP" ] || { echo "SSH_FAIL usage: $0 <configuration> <group> <pr_read 0|1> <keys cleared|kept>"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
nodes=$(tools/mxfs_lab.sh group "$GROUP") || { echo "SSH_FAIL group $GROUP has no nodes"; exit 2; }
set -- $nodes
[ $# = 2 ] || { echo "SSH_FAIL group $GROUP has $# nodes; the shared attachment is a two-node cluster"; exit 2; }
A=$1; B=$2
AIP=$(tools/mxfs_lab.sh addr "$A"); BIP=$(tools/mxfs_lab.sh addr "$B")
MNT=${MXFS_MNT:-/mnt/shared}
PARAM=/sys/module/mxfs/parameters/shared_retire_pr_read
PARAM_RF=/sys/module/mxfs/parameters/shared_registered_refuse_ms
REFUSE_MS=${REFUSE_MS:-}
case "$REFUSE_MS" in '') ;; *[!0-9]*) echo "SSH_FAIL REFUSE_MS must be a number of ms: $REFUSE_MS"; exit 2 ;; esac
[ -n "$REFUSE_MS" ] && [ "$ARM" != 1 ] && { echo "SSH_FAIL REFUSE_MS needs pr_read=1"; exit 2; }
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/shared_scsipr_history/${stamp}_${CONFIG//\//-}_${GROUP}_r${ARM}_${KEYS}"
mkdir -p "$EV" || { echo "SSH_FAIL cannot make $EV"; exit 2; }
MARK="SSH-MARK-$stamp"
OPTS_M="fence=manual,peers=$AIP/$BIP"
on() { timeout "$1" tools/mxfs_sshpass.sh "$2" "$3" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'; return "${PIPESTATUS[0]}"; }
say() { echo "[$(date -u +%T)] $*" | tee -a "$EV/summary.txt"; }
lap() {
    say "SSH_LAP config=$CONFIG group=$GROUP pr_read=$ARM keys=$KEYS refuse_ms=${RF:--} refuse_src=${RF_SRC:--} keys_after_umount=${kau:--} released_slots=${rel:--} mount_a=${ma:--} mount_b=${mb:--} read_empty=${r_empty:--} read_registered=${r_reg:--} read_unknown=${r_unk:--} proof=${proof:--} emptied=${emptied:--} held=${held:--} stalled=${stalled:--} bound=${bound:--} refused=${refused:--} crossread=${cr:--} verdict=$1 ${2:-} evidence=$EV $(date -u +%FT%TZ)"
}
# clear_keys: REGISTER AND IGNORE a scratch key from A, CLEAR, read back; prints the read
clear_keys() {
    on 30 "$AIP" "sg_persist --out --register-ignore --param-sark=0x5eed ${DEV[$A]} >/dev/null 2>&1; echo reg_rc=\$?; sg_persist --out --clear --param-rk=0x5eed ${DEV[$A]} >/dev/null 2>&1; echo clear_rc=\$?; sg_persist --in --read-keys ${DEV[$A]} 2>&1 | tail -4"
}
say "SSH_LAP_START config=$CONFIG group=$GROUP pr_read=$ARM keys=$KEYS A=$A($AIP) B=$B($BIP) evidence=$EV"

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --group "$GROUP" prep_cluster < /dev/null > "$EV/prep.log" 2>&1
prep_rc=$?
[ "$prep_rc" = 0 ] || { say "PREP rc=$prep_rc"; lap PREP-FAILED; exit 3; }

declare -A DEV
for n in "$A" "$B"; do
    a=$(tools/mxfs_lab.sh addr "$n")
    DEV[$n]=$(on 15 "$a" "findmnt -n -o SOURCE $MNT" | tail -1)
    on 10 "$a" "echo '$MARK' > /dev/kmsg" > /dev/null
    say "DEV $n ${DEV[$n]:--} srcversion=$(on 10 "$a" "cat /sys/module/mxfs/srcversion" | tail -1) switch=$(on 10 "$a" "cat $PARAM 2>/dev/null || echo missing" | tail -1)"
done
case "${DEV[$A]}${DEV[$B]}" in */dev/*/dev/*) ;; *) lap INVALID "why=no-live-mount-after-prep"; exit 4 ;; esac

# the keys the live scsipr mounts registered, read before they release
r=$(on 30 "$AIP" "sg_persist --in --read-keys ${DEV[$A]} 2>&1 | tail -12")
echo "$r" > "$EV/keys_before_umount.txt"
keys_live=$(grep -o -E '^[[:space:]]*0x[0-9a-fA-F]+' <<<"$r" | tr -d ' \t' | tr 'A-F' 'a-f' | sort -u | tr '\n' ' ')
say "KEYS_BEFORE_UMOUNT keys=${keys_live:-none} $(echo "$r" | tr '\n' ' ' | cut -c1-300)"

# both unmounted cleanly at once: each scsipr release leaves its slot RETIRE_PENDING
for n in "$A" "$B"; do
    ( on 60 "$(tools/mxfs_lab.sh addr "$n")" "timeout 55 umount $MNT; echo umount_rc=\$?" > "$EV/umount0_$n.out" ) &
done
wait
for n in "$A" "$B"; do say "UMOUNT0 $n $(tr '\n' ' ' < "$EV/umount0_$n.out")"; grep -q '^umount_rc=0$' "$EV/umount0_$n.out" || { lap INVALID "why=unmount-before-the-test"; exit 4; }; done
# the second mark: the releases above it are the scsipr history; everything below is the shared arm
MARK2="$MARK-UMOUNTED"
for n in "$A" "$B"; do on 10 "$(tools/mxfs_lab.sh addr "$n")" "echo '$MARK2' > /dev/kmsg" > /dev/null; done
r=$(on 30 "$AIP" "sg_persist --in --read-keys ${DEV[$A]} 2>&1 | tail -12")
echo "$r" > "$EV/keys_after_umount.txt"
kau=$(grep -c -E '^[[:space:]]*0x[0-9a-fA-F]+' <<<"$r")
say "KEYS_AFTER_UMOUNT n=$kau $(echo "$r" | tr '\n' ' ' | cut -c1-300)"

if [ "$KEYS" = cleared ]; then
    r=$(clear_keys)
    echo "$r" > "$EV/pr_clear.txt"
    say "PRCLEAR $(echo "$r" | tr '\n' ' ')"
    grep -q -i 'no registered reservation keys' <<<"$r" || { lap INVALID "why=reservation-keys-left-after-the-clear"; exit 4; }
elif [ "$kau" -ge 1 ]; then
    say "KEPT left-by-the-unmounts n=$kau"
else
    set -- $keys_live
    [ $# = 2 ] || { lap INVALID "why=expected-two-live-keys-before-the-unmounts-read-$#"; exit 4; }
    i=0
    for n in "$A" "$B"; do
        i=$((i + 1)); k=${!i}
        o=$(on 30 "$(tools/mxfs_lab.sh addr "$n")" "sg_persist --out --register --param-sark=$k ${DEV[$n]} >/dev/null 2>&1; echo reg_rc=\$?")
        say "KEPT reregister $n key=$k $(echo "$o" | tr '\n' ' ')"
    done
    r=$(on 30 "$AIP" "sg_persist --in --read-keys ${DEV[$A]} 2>&1 | tail -12")
    echo "$r" > "$EV/keys_reregistered.txt"
    keys_now=$(grep -o -E '^[[:space:]]*0x[0-9a-fA-F]+' <<<"$r" | tr -d ' \t' | tr 'A-F' 'a-f' | sort -u | tr '\n' ' ')
    say "KEPT read-back keys=${keys_now:-none}"
    [ "$keys_now" = "$keys_live" ] || { lap INVALID "why=reregistered-keys-read-back-differ"; exit 4; }
fi

# the switch, on both nodes, read back
DEF_MS=
for n in "$A" "$B"; do
    s=$(on 10 "$(tools/mxfs_lab.sh addr "$n")" "echo $ARM > $PARAM 2>/dev/null; cat $PARAM 2>/dev/null || echo missing" | tail -1)
    say "SWITCH $n shared_retire_pr_read=$s"
    [ "$s" = "$ARM" ] || { lap INVALID "why=switch-not-set-on-$n"; exit 4; }
    if [ -n "$REFUSE_MS" ]; then
        s=$(on 10 "$(tools/mxfs_lab.sh addr "$n")" "echo $REFUSE_MS > $PARAM_RF 2>/dev/null; cat $PARAM_RF 2>/dev/null || echo missing" | tail -1)
        say "SWITCH $n shared_registered_refuse_ms=$s"
        [ "$s" = "$REFUSE_MS" ] || { lap INVALID "why=refuse-switch-not-set-on-$n"; exit 4; }
    elif [ "$ARM" = 1 ]; then
        # unset: the module's own value, read and not written, is the one graded
        s=$(on 10 "$(tools/mxfs_lab.sh addr "$n")" "cat $PARAM_RF 2>/dev/null || echo missing" | tail -1)
        say "SWITCH $n shared_registered_refuse_ms=$s (the module's own value, not set)"
        case $s in
            missing) ;;
            ''|*[!0-9]*) lap INVALID "why=refuse-switch-unreadable-on-$n-read-$s"; exit 4 ;;
        esac
        if [ "$n" = "$A" ]; then DEF_A=$s; else DEF_B=$s; fi
    fi
done
# the refusal window graded: the line's REFUSE_MS, else (pr_read=1) the module's own value; a
# module without the switch ('missing' on both) keeps the pr_read=1 rule it always had
if [ -z "$REFUSE_MS" ] && [ "$ARM" = 1 ]; then
    [ "${DEF_A:-}" = "${DEF_B:-}" ] || { lap INVALID "why=refuse-switch-differs-between-nodes-${DEF_A:-}-${DEF_B:-}"; exit 4; }
    [ "${DEF_A:-missing}" = missing ] || DEF_MS=$DEF_A
fi
RF=$REFUSE_MS; RF_SRC=${REFUSE_MS:+set}
if [ -z "$RF" ] && [ -n "$DEF_MS" ]; then RF=$DEF_MS; RF_SRC=module; fi

# mount <node> <tag>: one bounded attempt, its wall on the node
try_mount() {
    local n=$1 tag=$2
    on 70 "$(tools/mxfs_lab.sh addr "$n")" "t0=\$(date +%s%N); timeout 60 mount -t mxfs -o $OPTS_M ${DEV[$n]} $MNT; rc=\$?; t1=\$(date +%s%N); echo mount_rc=\$rc; echo mount_ms=\$(( (t1 - t0) / 1000000 )); findmnt -n $MNT > /dev/null && echo mounted=1 || echo mounted=0" > "$EV/${tag}_$n.out"
    say "MOUNT $tag $n $(tr '\n' ' ' < "$EV/${tag}_$n.out" | cut -c1-300)"
}
mres() { echo "$(sed -n 's/^mount_rc=//p' "$1" | head -1)/$(sed -n 's/^mounted=//p' "$1" | head -1)/$(sed -n 's/^mount_ms=//p' "$1" | head -1)"; }
try_mount "$A" mount; ma=$(mres "$EV/mount_$A.out")
try_mount "$B" mount; mb=$(mres "$EV/mount_$B.out")
both_up=0
grep -q '^mount_rc=0$' "$EV/mount_$A.out" && grep -q '^mounted=1$' "$EV/mount_$A.out" &&
    grep -q '^mount_rc=0$' "$EV/mount_$B.out" && grep -q '^mounted=1$' "$EV/mount_$B.out" && both_up=1

cr=-
if [ "$both_up" = 1 ]; then
    cr=OK
    for n in "$A" "$B"; do
        on 30 "$(tools/mxfs_lab.sh addr "$n")" "head -c 1048576 /dev/urandom > $MNT/ssh_$n.dat && sync -f $MNT/ssh_$n.dat && md5sum $MNT/ssh_$n.dat" > "$EV/write_$n.out"
    done
    for pair in "$A:$B" "$B:$A"; do
        w=${pair%%:*}; rdr=${pair#*:}
        m1=$(awk '{print $1}' "$EV/write_$w.out" | grep -E '^[0-9a-f]{32}$' | head -1)
        m2=$(on 30 "$(tools/mxfs_lab.sh addr "$rdr")" "md5sum $MNT/ssh_$w.dat" | awk '{print $1}' | grep -E '^[0-9a-f]{32}$' | head -1)
        say "CROSSREAD written_on=$w read_on=$rdr md5_w=${m1:--} md5_r=${m2:--}"
        [ -n "$m1" ] && [ "$m1" = "$m2" ] || cr=FAIL
    done
fi
for n in "$A" "$B"; do
    ( on 60 "$(tools/mxfs_lab.sh addr "$n")" "rm -f $MNT/ssh_$n.dat; findmnt -n $MNT > /dev/null && { timeout 55 umount $MNT; echo umount_rc=\$?; } || echo umount_rc=not-mounted" > "$EV/umount1_$n.out" ) &
done
wait
for n in "$A" "$B"; do say "UMOUNT1 $n $(tr '\n' ' ' < "$EV/umount1_$n.out")"; done
for n in "$A" "$B"; do
    on 20 "$(tools/mxfs_lab.sh addr "$n")" "dmesg | sed -n '/$MARK/,\$p'" > "$EV/kmsg_$n.txt"
done
r=$(clear_keys)
echo "$r" > "$EV/pr_clear_after.txt"
say "PRCLEAR_AFTER $(echo "$r" | tr '\n' ' ')"

# what the kernel logs say, both nodes together
K=("$EV/kmsg_$A.txt" "$EV/kmsg_$B.txt")
cnt() { cat "${K[@]}" | grep -a -c -E "$1"; }
for n in "$A" "$B"; do grep -a -q -F "$MARK2" "$EV/kmsg_$n.txt" || { lap INVALID "why=second-mark-missing-from-the-kernel-log-of-$n"; exit 4; }; done
rel=$(for n in "$A" "$B"; do sed -n "1,/$MARK2/p" "$EV/kmsg_$n.txt"; done | grep -a -o -E 'P304-RETIRE-PENDING-RELEASED heartbeat slot [0-9]+' | awk '{print $NF}' | sort -un | tr '\n' ',' | sed 's/,$//')
r_empty=$(cnt 'P-SHARED-RETIRE-PR-READ .*result=EMPTY')
r_reg=$(cnt 'P-SHARED-RETIRE-PR-READ .*result=REGISTERED')
r_unk=$(cnt 'P-SHARED-RETIRE-PR-READ .*result=UNKNOWN')
r_all=$(cnt 'P-SHARED-RETIRE-PR-READ ')
proof=$(cnt 'P-PR-SETTLE-RELEASED-ABSENT ')
emptied_slots=$(cat "${K[@]}" | grep -a -o -E 'P304-RETIRE-COMPLETED-BY-PEER slot=[0-9]+' | sed 's/.*slot=//' | sort -un | tr '\n' ',' | sed 's/,$//')
emptied=${emptied_slots:-none}
held=$(cnt 'P-ADMIT-RETIRE-PENDING-HELD ')
stalled=$(cnt 'P304-RETIRE-UNKNOWN-STALLED ')
bound=$(cnt 'P-BARRIER-CLOCK result=bound')
refused=$(cnt 'P-ADMIT-SHARED-KEY-REGISTERED ')
rclock=$(cnt 'P-BARRIER-CLOCK result=refused')
say "KMSG released=${rel:-none} reads=$r_all empty=$r_empty registered=$r_reg unknown=$r_unk proof=$proof emptied=$emptied held=$held stalled=$stalled bound=$bound refused=$refused refused_clock=$rclock"
[ -n "$rel" ] || { lap INVALID "why=no-released-slot-in-the-unmounts-log"; exit 4; }
if [ "$KEYS" = kept ]; then
    read_keys=$(cat "${K[@]}" | grep -a -o -E 'P-SHARED-RETIRE-PR-READ slot=[0-9]+ node=[0-9]+ inc=[0-9]+ key=0x[0-9a-fA-F]+' | sed 's/.*key=//' | tr 'A-F' 'a-f' | sort -u | tr '\n' ' ')
    say "KEPT read keys=${read_keys:-none} live_before_umount=${keys_live:-none}"
    for k in $read_keys; do
        case " $keys_live " in *" $k "*) ;; *) lap INVALID "why=a-read-named-key-$k-not-registered-before-the-unmounts"; exit 4 ;; esac
    done
fi

a_failed=0
grep -q '^mount_rc=0$' "$EV/mount_$A.out" || a_failed=1
grep -q '^mounted=1$' "$EV/mount_$A.out" || a_failed=1
b_failed=0
grep -q '^mount_rc=0$' "$EV/mount_$B.out" || b_failed=1
grep -q '^mounted=1$' "$EV/mount_$B.out" || b_failed=1
ms_a=$(sed -n 's/^mount_ms=//p' "$EV/mount_$A.out" | head -1)
ms_b=$(sed -n 's/^mount_ms=//p' "$EV/mount_$B.out" | head -1)
v=NOT-AS-PREDICTED
case "${RF:+set}:$ARM:$KEYS" in
    set:1:kept)
        if [ "$RF" -gt 0 ]; then
            lim=$(( RF + 5000 ))
            [ "$a_failed" = 1 ] && [ "$b_failed" = 1 ] && [ "${ms_a:-999999}" -lt "$lim" ] &&
                [ "${ms_b:-999999}" -lt "$lim" ] && [ "$refused" -ge 1 ] && [ "$bound" = 0 ] &&
                [ "$r_reg" -ge 1 ] && [ "$r_empty" = 0 ] && v=AS-PREDICTED
        else
            [ "$a_failed" = 1 ] && [ "$bound" -ge 1 ] && [ "$refused" = 0 ] && [ "$r_reg" -ge 1 ] &&
                [ "$r_empty" = 0 ] && v=AS-PREDICTED
        fi
        lap "$v"
        [ "$v" = AS-PREDICTED ] && exit 0
        exit 1 ;;
    set:1:cleared)
        [ "$refused" = 0 ] || { lap "$v"; exit 1; } ;;
esac
case "$ARM:$KEYS" in
    1:cleared)
        all_emptied=1
        for s in ${rel//,/ }; do echo ",$emptied_slots," | grep -q ",$s," || all_emptied=0; done
        [ "$both_up" = 1 ] && [ "$all_emptied" = 1 ] && [ "$r_empty" -ge 1 ] && [ "$r_reg" = 0 ] &&
            [ "$held" = 0 ] && [ "$bound" = 0 ] && [ "$cr" = OK ] && v=AS-PREDICTED ;;
    0:cleared)
        [ "$a_failed" = 1 ] && [ "$bound" -ge 1 ] && { [ "$held" -ge 1 ] || [ "$stalled" -ge 1 ]; } &&
            [ "$r_all" = 0 ] && v=AS-PREDICTED ;;
    1:kept)
        [ "$a_failed" = 1 ] && [ "$r_reg" -ge 1 ] && [ "$r_empty" = 0 ] && v=AS-PREDICTED ;;
    0:kept)
        [ "$a_failed" = 1 ] && [ "$r_all" = 0 ] && v=AS-PREDICTED ;;
esac
lap "$v"
[ "$v" = AS-PREDICTED ] && exit 0
exit 1
