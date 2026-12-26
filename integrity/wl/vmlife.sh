#!/bin/bash
# integ-vmlife: a VM's life on the row's filesystem on the Proxmox pair, with the filesystem
# mounted the way its administrators run it (integrity/README.md).  Runs on clyde; every Proxmox
# and guest command runs on the pair or in the guests.
#
#   wl/vmlife.sh integ-vmlife <outdir> <mnt> <node>...
#
# The driver (harness/row.sh) formed the filesystem and mounted it at <mnt> (/mnt/pve/<storage>)
# with its own commands.  This takes that mount down and mounts it again as an administrator
# does, so a host's own boot path is what mounts it:
#   mxfs-caw, mxfs-tcp  the MeshXFS Proxmox plugin (frontend/proxmox/MXFSPlugin.pm): a storage of
#                       type mxfs naming the LUN by its WWN (DRBD, which has none, by its kernel
#                       name /dev/drbdN, fixed by the resource's minor); the transport in
#                       /etc/modprobe.d/mxfs.conf (force_transport=0 for CAW, the shipped 1 for
#                       TCP), where a boot's module load reads it
#   gfs2                an fstab entry (_netdev) with dlm.service enabled, dlm.conf as the row
#                       wrote it (fence_scsi on the LUN, Proxmox's corosync)
#   ocfs2               an fstab entry (_netdev,x-systemd.requires=o2cb.service, as ocfs2-tools'
#                       README gives it for systemd hosts) with o2cb and ocfs2 enabled,
#                       cluster.conf and /etc/default/o2cb as the row wrote them
#   xfs                 an fstab entry, one node
# every other fstab entry also carries nofail, so a device that is missing at boot can never hold
# the host's boot.  OCFS2's cannot: mount.ocfs2 hands nofail to the kernel, which refuses the mount
# ("ocfs2: Unknown parameter 'nofail'", p-drbd 2026-11-06), and neither its README nor
# mount.ocfs2(8) puts it in an fstab entry.  On p-qnap the QNAP's iSCSI node record is set to log in at boot.  Every one of
# these is put back as it was found when the workload ends, however it ends.
#
# Then, on a directory storage over the mount (the plugin's own storage for MeshXFS), two guests,
# full clones of the source VM, one per host:
#   stamps     stampio.py ledger inside each guest writes stamped files and logs what was
#              acknowledged back here (integrity/node/stampio.py, the ledger rule)
#   snapshot   guest 1: stamped generations 1-3, qm snapshot, generations 4-6, qm rollback, start:
#              its files must hold generation 3 exactly (verified against the ledger up to the
#              snapshot: anything later is "future", anything older "stale")
#   migrate    guest 1 live-migrated to the other host and back while its ledger writer runs;
#              every acknowledged write verifies afterwards
#   devtree    the development trees pushed into both guests and checked (wl/guest_devtree.sh),
#              checked again after the migration
#   reboot     only with INTEG_VMLIFE_REBOOT=1: every guest moved off one host, that host rebooted
#              cleanly (systemctl reboot) while the guests write, then: it answers within twice
#              its own last boot time (systemd-analyze), its boot path mounted the filesystem
#              again, the storage is active, and every acknowledged write verifies.  Then the
#              other host.  A host that does not come back is a failure and the run stops: a
#              session never resets a pve host, that is the owner's call alone.  Off by default:
#              the owner's standing rule is that sessions do not reboot the pair.
#
# Env:
#   CMPBENCH_GUEST_SRC=100    the source VM (as guests-*)
#   INTEG_VMLIFE_REBOOT=1     run the host-reboot step
#   CMPBENCH_GUEST_AIO=<mode> the guests' disk aio mode (native, threads, io_uring), as guests-*

set -u
WL="$1"; OUT="$2"; MNT="$3"; shift 3
NODES=("$@"); N=${#NODES[@]}
: "${CB_SSH:?}" "${CB_STORE:?}" "${CB_ROW:?}" "${CB_DEV:?}"
CB="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
REPO="$(cd "$CB/.." && pwd)"
STORE=$CB_STORE; ROW=$CB_ROW
SRC_VM="${CMPBENCH_GUEST_SRC:-100}"
ID0=9200                    # guests are ID0+1, ID0+2 (guests-* uses 9100+)
SLOT0=40                    # their MAC/UUID slots, 41 and 42 (guests-* uses 1-99 from 1)
BOOT_S=180
RUNID="$(basename "$(dirname "$(dirname "$OUT")")")-$WL-$(basename "$OUT")"
ST="python3 /root/stampio.py"
[ "${CB_PHYS:-0}" = 1 ] || { echo "INTEG_VMLIFE_FAIL: integ-vmlife runs on the Proxmox pair tracks only"; exit 2; }
[ "$N" = 2 ] || [ "$ROW" = xfs ] || { echo "INTEG_VMLIFE_FAIL: two hosts needed (xfs runs on one)"; exit 2; }
mkdir -p "$OUT" || exit 2
H1=${NODES[0]}

on() { local t="$1" h="$2"; shift 2; timeout "$t" "$CB_SSH" "$h" "$*" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you'; return "${PIPESTATUS[0]}"; }
fail() { echo "INTEG_VMLIFE_FAIL: $*"; exit 1; }
now() { date +%s.%N; }
since() { echo "$(now) $1" | awk '{printf "%.1f", $1 - $2}'; }
bad=0
trap 'exit 143' TERM

PNAME=()
for n in "${NODES[@]}"; do
    nm=$(on 30 "$n" "hostname -s" | tail -1); [ -n "$nm" ] || fail "no hostname from $n"
    PNAME+=("$nm")
done

# --- what this changes on the hosts, recorded first and put back by restore_hosts -----------------
FSTAB_TAG="# cmpbench integ-vmlife $STORE"
units() { case "$ROW" in gfs2) echo dlm ;; ocfs2) echo "o2cb ocfs2" ;; esac; }
for n in "${NODES[@]}"; do
    on 30 "$n" "for u in $(units); do echo \"UNIT \$u \$(systemctl is-enabled \$u 2>/dev/null || echo disabled)\"; done
                cp -a /etc/fstab /root/fstab.before-vmlife
                [ -f /etc/modprobe.d/mxfs.conf ] && cp -a /etc/modprobe.d/mxfs.conf /root/mxfs.conf.before-vmlife
                iscsiadm -m node 2>/dev/null | awk '{print \$2}' | sort -u | while read -r t; do echo \"ISCSI \$t \$(iscsiadm -m node -T \$t 2>/dev/null | awk '\$1==\"node.startup\" {print \$3; exit}')\"; done
                echo STATE_OK" > "$OUT/hoststate.before.$n"
    grep -q STATE_OK "$OUT/hoststate.before.$n" || fail "cannot record $n's state: $(tail -2 "$OUT/hoststate.before.$n" | tr '\n' ' ')"
done

cleanup_guests() {
    local g n
    for ((g = 1; g <= 2; g++)); do
        for n in "${NODES[@]}"; do
            on 120 "$n" "qm status $((ID0 + g)) >/dev/null 2>&1 && { qm stop $((ID0 + g)) --skiplock 1 >/dev/null 2>&1; qm destroy $((ID0 + g)) --purge 1 --skiplock 1; }" >> "$OUT/pve.log"
        done
    done
}
restore_hosts() {
    local n u st t ss
    cleanup_guests
    on 60 "$H1" "pvesm status --storage $STORE >/dev/null 2>&1 && pvesm remove $STORE" >> "$OUT/pve.log"
    for n in "${NODES[@]}"; do
        on 60 "$n" "cp -a /root/fstab.before-vmlife /etc/fstab && systemctl daemon-reload
                    [ -f /root/mxfs.conf.before-vmlife ] && cp -a /root/mxfs.conf.before-vmlife /etc/modprobe.d/mxfs.conf
                    echo RESTORED_FILES" >> "$OUT/restore.$n"
        while read -r _ u st; do
            [ "$st" = enabled ] || on 30 "$n" "systemctl disable $u" >> "$OUT/restore.$n"
        done < <(grep '^UNIT ' "$OUT/hoststate.before.$n")
        while read -r _ t ss; do
            [ -n "$ss" ] && on 30 "$n" "iscsiadm -m node -T $t -o update -n node.startup -v $ss" >> "$OUT/restore.$n"
        done < <(grep '^ISCSI ' "$OUT/hoststate.before.$n")
        # The driver unmounts and checks the filesystem after the workload: it finds it mounted at
        # <mnt> by the admin path as it left it with its own.
        echo "RESTORE $n: $(grep -c RESTORED_FILES "$OUT/restore.$n") file set(s) back"
    done
}
trap restore_hosts EXIT

# --- 1. the admin's mount -------------------------------------------------------------------------
for n in "${NODES[@]}"; do
    out=$(on 60 "$n" "$CB_FS umount $MNT"); grep -q UMOUNT_OK <<<"$out" || fail "harness unmount on $n: $(tail -1 <<<"$out")"
done
shared=0; [ "$N" -gt 1 ] && shared=1
nodelist=$(IFS=,; echo "${PNAME[*]}")
case "$ROW" in
mxfs-caw|mxfs-tcp)
    t=1; [ "$ROW" = mxfs-caw ] && t=0
    # the device by its WWN where it has one (an iSCSI LUN), else its kernel name (DRBD's
    # /dev/drbdN, fixed by its resource's minor), as the fstab rows below name it
    wwn=$(on 30 "$H1" "udevadm info -q symlink \$(readlink -f $CB_DEV) | tr ' ' '\n' | grep '^disk/by-id/wwn-' | head -1")
    if [ -n "$wwn" ]; then bdev=/dev/$wwn; else bdev=$(on 30 "$H1" "readlink -f $CB_DEV" | tail -1); fi
    on 30 "$H1" "[ -b '$bdev' ]" || fail "no block device for $CB_DEV on $H1 (by WWN or kernel name: '$bdev')"
    for n in "${NODES[@]}"; do
        on 30 "$n" "sed -i 's/^options mxfs force_transport=.*/options mxfs force_transport=$t/' /etc/modprobe.d/mxfs.conf && grep -q 'force_transport=$t' /etc/modprobe.d/mxfs.conf && echo $t > /sys/module/mxfs/parameters/force_transport && echo MODCONF_OK" \
            | grep -q MODCONF_OK || fail "force_transport=$t in $n's /etc/modprobe.d/mxfs.conf"
    done
    on 60 "$H1" "pvesm add mxfs $STORE --blockdevice $bdev --path $MNT --content images --shared $shared --nodes $nodelist" >> "$OUT/pve.log" \
        || fail "pvesm add mxfs $STORE: $(tail -2 "$OUT/pve.log" | tr '\n' ' ')"
    echo "ADMIN_MOUNT $ROW: Proxmox storage $STORE type mxfs blockdevice $bdev force_transport=$t (modprobe.d)" ;;
gfs2|ocfs2|xfs)
    case "$ROW" in
        ocfs2) opts="_netdev,x-systemd.requires=o2cb.service" ;;
        *)     opts="_netdev,nofail" ;;
    esac
    for n in "${NODES[@]}"; do
        for u in $(units); do on 30 "$n" "systemctl enable $u" >> "$OUT/pve.log" || fail "systemctl enable $u on $n"; done
        if [ "${CB_PORTAL:-none}" != none ]; then
            on 30 "$n" "iscsiadm -m node -T $CB_TGT -p $CB_PORTAL -o update -n node.startup -v automatic" >> "$OUT/pve.log" || fail "iSCSI login at boot on $n"
        fi
        # the device by its WWN where it has one (an iSCSI LUN), else its kernel name (DRBD's
        # /dev/drbdN, fixed by its resource's minor)
        dev=$(on 30 "$n" "l=\$(udevadm info -q symlink \$(readlink -f $CB_DEV) | tr ' ' '\n' | grep -m1 '^disk/by-id/wwn-'); if [ -n \"\$l\" ]; then echo /dev/\$l; else readlink -f $CB_DEV; fi" | tail -1)
        [ -b "$(on 10 "$n" "readlink -f $dev" | tail -1)" ] || [ -n "$dev" ] || fail "no device name for $CB_DEV on $n"
        on 30 "$n" "printf '%s\n%s %s %s %s 0 0\n' '$FSTAB_TAG' $dev $MNT $ROW $opts >> /etc/fstab && systemctl daemon-reload && mount $MNT && findmnt -no FSTYPE $MNT" \
            | tail -1 | grep -qx "$ROW" || fail "fstab mount of $MNT on $n: $(tail -3 "$OUT/pve.log" | tr '\n' ' ')"
    done
    on 60 "$H1" "pvesm add dir $STORE --path $MNT --content images --is_mountpoint yes --shared $shared --nodes $nodelist" >> "$OUT/pve.log" \
        || fail "pvesm add dir $STORE: $(tail -2 "$OUT/pve.log" | tr '\n' ' ')"
    u=$(units); echo "ADMIN_MOUNT $ROW: /etc/fstab ($opts)${u:+ with ${u// /,} enabled}; Proxmox dir storage $STORE" ;;
*) fail "integ-vmlife has no admin mount for $ROW" ;;
esac
for n in "${NODES[@]}"; do
    # what the check below reads, kept whole: the storage's status line as Proxmox reports it on
    # this host, every mxfs entry in its mount table and what findmnt resolves at the path (the
    # check's own output is one word or nothing, which cannot say which half refused)
    on 60 "$n" "date -u +%FT%T.%NZ; echo '--- pvesm status'; pvesm status --storage $STORE 2>&1; echo \"rc=\$?\"; echo '--- /proc/mounts mxfs'; grep ' mxfs ' /proc/mounts; echo '--- findmnt $MNT'; findmnt -n -o SOURCE,TARGET,FSTYPE $MNT; echo \"rc=\$?\"" > "$OUT/active-why.$n"
    on 60 "$n" "pvesm status --storage $STORE | grep -q ' active ' && findmnt -no FSTYPE $MNT" > "$OUT/active.$n"
    grep -q . "$OUT/active.$n" || fail "storage $STORE not active on $n"
    echo "ACTIVE $n $STORE fstype=$(tail -1 "$OUT/active.$n")"
done

# --- 2. two guests, full clones, one per host -------------------------------------------------------
cleanup_guests
declare -A GIP
GN=2                        # on one host (xfs) both guests run there
for ((g = 1; g <= GN; g++)); do
    mac=$(printf 'BC:24:11:CB:00:%02X' $((SLOT0 + g))); uuid=$(printf '6d78f5b1-0000-4000-8000-0000000000%02d' $((SLOT0 + g)))
    t0=$(now)
    on 900 "$H1" "qm clone $SRC_VM $((ID0 + g)) --full 1 --storage $STORE --format qcow2 --name vmlife-g$g && qm set $((ID0 + g)) --net0 virtio=$mac,bridge=vmbr0 --smbios1 uuid=$uuid" >> "$OUT/pve.log" \
        || fail "clone g$g: $(tail -2 "$OUT/pve.log" | tr '\n' ' ')"
    echo "CLONE g$g $(since "$t0")s"
    # the guest disk's QEMU aio mode, set exactly as guests-* sets it (bench/cmpbench/wl/guests.sh):
    # OCFS2 guests on the pair get EIO under Proxmox 9's default io_uring and pass with native, so
    # its rows run with what the benchmark's OCFS2 rows ran.  Unset, the default stands.
    if [ -n "${CMPBENCH_GUEST_AIO:-}" ]; then
        on 60 "$H1" "v=\$(qm config $((ID0 + g)) | sed -n 's/^virtio0: //p'); qm set $((ID0 + g)) --virtio0 \"\${v},aio=$CMPBENCH_GUEST_AIO\" && qm config $((ID0 + g)) | grep '^virtio0:'" >> "$OUT/pve.log" \
            || fail "set aio=$CMPBENCH_GUEST_AIO on g$g's disk"
        echo "GUEST_AIO g$g $CMPBENCH_GUEST_AIO"
    fi
    h=$(( (g - 1) % N ))
    [ "$h" = 0 ] || on 300 "$H1" "qm migrate $((ID0 + g)) ${PNAME[$h]}" >> "$OUT/pve.log" || fail "place g$g on ${PNAME[$h]}"
    on 120 "${NODES[$h]}" "qm start $((ID0 + g))" >> "$OUT/pve.log" || fail "start g$g"
done
HOST=()   # each guest's current host index
for ((g = 1; g <= GN; g++)); do HOST[$g]=$(( (g - 1) % N )); done
guest_ip() {  # <g>: its address once it answers ssh, within BOOT_S
    local g=$1 t0 ip
    t0=$(date +%s)
    while [ $(( $(date +%s) - t0 )) -lt "$BOOT_S" ]; do
        ip=$(on 15 "${NODES[${HOST[$g]}]}" "qm agent $((ID0 + g)) network-get-interfaces 2>/dev/null" \
             | grep -o '"ip-address" *: *"192\.168\.[0-9.]*"' | head -1 | grep -o '192\.168\.[0-9.]*')
        [ -n "$ip" ] && on 15 "$ip" true > /dev/null 2>&1 && { echo "$ip"; return 0; }
        sleep 2
    done
    return 1
}
for ((g = 1; g <= GN; g++)); do
    GIP[$g]=$(guest_ip "$g") || fail "g$g did not answer ssh within ${BOOT_S}s"
    timeout 60 "$CB_SSH" "${GIP[$g]}" SCP "$CB/node/stampio.py" /root/stampio.py < /dev/null > /dev/null 2>&1 || fail "copy stampio.py into g$g"
    echo "GUEST g$g id=$((ID0 + g)) ip=${GIP[$g]} host=${PNAME[${HOST[$g]}]}"
done
[ "${GIP[1]}" != "${GIP[2]}" ] || fail "the guests share an address (${GIP[1]}): the source VM needs an empty machine-id"

# gverify <tag> <g> <dir> <ledger>...: the ledgers into the guest, caches dropped, one INTEG line
gverify() {
    local tag=$1 g=$2 dir=$3 f line rc; shift 3
    on 30 "${GIP[$g]}" "rm -rf /root/vml_led && mkdir -p /root/vml_led" > /dev/null
    for f in "$@"; do timeout 60 "$CB_SSH" "${GIP[$g]}" SCP "$f" "/root/vml_led/$(basename "$f")" < /dev/null > /dev/null 2>&1; done
    on 300 "${GIP[$g]}" "sync; echo 3 > /proc/sys/vm/drop_caches; $ST verify --dir $dir --run $RUNID-$tag --blocks 64 /root/vml_led/*" > "$OUT/verify.$tag.g$g"; rc=$?
    line=$(grep -a '^INTEG_' "$OUT/verify.$tag.g$g" | head -1)
    if [ "$rc" = 0 ] && [ -n "$line" ]; then echo "INTEG vmlife-$tag guest=g$g ok=1 $line"
    else echo "INTEG vmlife-$tag guest=g$g ok=0 rc=$rc ${line:-no result}"; grep -a '^PROBLEM' "$OUT/verify.$tag.g$g" | head -5 | sed 's/^/    /'; bad=1; fi
}

# --- 3. snapshot and rollback (guest 1) ---------------------------------------------------------------
on 300 "${GIP[1]}" "$ST ledger --dir /root/vml/snap --node 1 --run $RUNID-snap --files 4 --blocks 64 --gens 3 && sync" > "$OUT/snap.before"
grep -q '^LEDGER_DONE' "$OUT/snap.before" || fail "g1's pre-snapshot writer: $(tail -2 "$OUT/snap.before" | tr '\n' ' ')"
t0=$(now); on 600 "${NODES[${HOST[1]}]}" "qm snapshot $((ID0 + 1)) vmlife" >> "$OUT/pve.log" || fail "qm snapshot g1"
echo "SNAPSHOT g1 $(since "$t0")s"
on 300 "${GIP[1]}" "$ST ledger --dir /root/vml/snap --node 1 --run $RUNID-snap --files 4 --blocks 64 --gens 3 --gen-base 3 && sync" > "$OUT/snap.after"
grep -q '^LEDGER_DONE' "$OUT/snap.after" || fail "g1's post-snapshot writer"
t0=$(now); on 600 "${NODES[${HOST[1]}]}" "qm rollback $((ID0 + 1)) vmlife && { qm status $((ID0 + 1)) | grep -q running || qm start $((ID0 + 1)); }" >> "$OUT/pve.log" || fail "qm rollback g1"
echo "ROLLBACK g1 $(since "$t0")s"
GIP[1]=$(guest_ip 1) || fail "g1 did not answer ssh within ${BOOT_S}s after the rollback"
# judged against the ledger up to the snapshot alone: generation 3 everywhere, nothing later
gverify snap 1 /root/vml/snap "$OUT/snap.before"
on 120 "${NODES[${HOST[1]}]}" "qm delsnapshot $((ID0 + 1)) vmlife" >> "$OUT/pve.log" || { echo "qm delsnapshot g1 failed"; bad=1; }

# --- 4. devtree into both guests ----------------------------------------------------------------------
"$CB/wl/guest_devtree.sh" push "$OUT" "${GIP[1]}" "${GIP[2]}" > "$OUT/devtree.push.log" 2>&1; rc=$?
grep 'GUEST_DEVTREE' "$OUT/devtree.push.log"
[ "$rc" = 3 ] && { echo "VOID: a tree changed in the source share during the push"; exit 3; }
[ "$rc" = 0 ] || { echo "devtree push rc=$rc"; bad=1; }

# --- 5. live migration under stamped writes (guest 1, there and back) -----------------------------------
if [ "$N" -gt 1 ]; then
    ( on 400 "${GIP[1]}" "$ST ledger --dir /root/vml/mig --node 1 --run $RUNID-mig --files 8 --blocks 64 --seconds 120" > "$OUT/mig.g1" ) &
    wp=$!
    sleep 10
    for leg in there back; do
        to=$(( 1 - HOST[1] ))
        t0=$(now); on 600 "${NODES[${HOST[1]}]}" "qm migrate $((ID0 + 1)) ${PNAME[$to]} --online 1" >> "$OUT/pve.log" || { echo "live migration $leg failed"; bad=1; break; }
        HOST[1]=$to; echo "MIGRATE g1 $leg to ${PNAME[$to]} $(since "$t0")s"
        sleep 20
    done
    wait "$wp"
    grep -q '^LEDGER_DONE' "$OUT/mig.g1" || { echo "g1's writer did not finish across the migrations: $(tail -2 "$OUT/mig.g1" | tr '\n' ' ')"; bad=1; }
    gverify mig 1 /root/vml/mig "$OUT/mig.g1"
    "$CB/wl/guest_devtree.sh" check after_migrate "$OUT" "${GIP[1]}" "${GIP[2]}" > "$OUT/devtree.mig.log" 2>&1; rc=$?
    grep 'GUEST_DEVTREE' "$OUT/devtree.mig.log"
    [ "$rc" = 0 ] || { echo "devtree check after migration rc=$rc"; bad=1; }
fi

# --- 6. host reboot (INTEG_VMLIFE_REBOOT=1 only) --------------------------------------------------------
if [ "${INTEG_VMLIFE_REBOOT:-0}" = 1 ] && [ "$N" -gt 1 ]; then
    for hi in 1 0; do
        H=${NODES[$hi]}; other=$(( 1 - hi ))
        boot_s=$(on 30 "$H" "systemd-analyze 2>/dev/null | head -1" | grep -o '= [0-9.]*s\|= [0-9]*min [0-9.]*s' | tail -1)
        b=$(awk -v s="$boot_s" 'BEGIN { gsub("= ", "", s); m = 0; if (s ~ /min/) { split(s, a, "min "); m = a[1]; s = a[2] } sub("s", "", s); printf "%d", m * 60 + s }')
        [ "${b:-0}" -gt 0 ] || fail "no last boot time from systemd-analyze on $H: [$boot_s]"
        bound=$(( 2 * b ))
        for ((g = 1; g <= GN; g++)); do
            [ "${HOST[$g]}" = "$hi" ] || continue
            on 600 "$H" "qm migrate $((ID0 + g)) ${PNAME[$other]} --online 1" >> "$OUT/pve.log" || fail "move g$g off $H before its reboot"
            HOST[$g]=$other
        done
        wps=()
        for ((g = 1; g <= GN; g++)); do
            ( on $((bound + 600)) "${GIP[$g]}" "$ST ledger --dir /root/vml/rb$hi --node $g --run $RUNID-rb$hi --files 8 --blocks 64 --seconds $((bound + 120))" > "$OUT/rb$hi.g$g" ) &
            wps+=($!)
        done
        sleep 10
        echo "REBOOT $H (${PNAME[$hi]}): last boot ${b}s, bound ${bound}s $(date -u +%T)"
        on 20 "$H" "systemctl reboot" > /dev/null 2>&1
        t0=$(date +%s); down=0
        while [ $(( $(date +%s) - t0 )) -lt 300 ]; do on 5 "$H" true > /dev/null 2>&1 || { down=1; break; }; sleep 2; done
        [ "$down" = 1 ] || fail "$H did not go down within 300 s of systemctl reboot"
        t1=$(date +%s); up=0
        while [ $(( $(date +%s) - t1 )) -lt "$bound" ]; do on 5 "$H" true > /dev/null 2>&1 && { up=1; break; }; sleep 5; done
        [ "$up" = 1 ] || { echo "VMLIFE_HOST_DOWN: $H did not answer within ${bound}s of going down: the owner decides what happens to it; nothing here resets it"; bad=1; exit 1; }
        echo "REBOOT $H back after $(( $(date +%s) - t1 ))s"
        ok=0
        for i in $(seq 1 60); do
            on 30 "$H" "findmnt -no FSTYPE $MNT; pvesm status --storage $STORE 2>/dev/null | awk 'NR > 1 {print \$3}'" > "$OUT/reboot.$hi.state"
            [ "$(head -1 "$OUT/reboot.$hi.state")" = "$ROW" ] && grep -qx active "$OUT/reboot.$hi.state" && { ok=1; break; }
            sleep 5
        done
        if [ "$ok" = 1 ]; then echo "INTEG vmlife-reboot host=$H ok=1 INTEG_VMLIFE_REBOOT mounted_by_boot=1 storage=active"
        else echo "INTEG vmlife-reboot host=$H ok=0 INTEG_VMLIFE_REBOOT error=1 [$(tr '\n' ' ' < "$OUT/reboot.$hi.state")]"; bad=1; fi
        for p in "${wps[@]}"; do wait "$p"; done
        for ((g = 1; g <= GN; g++)); do gverify "rb$hi" "$g" "/root/vml/rb$hi" "$OUT/rb$hi.g$g"; done
    done
fi

echo "VMLIFE_DONE row=$ROW storage=$STORE bad=$bad"
exit $bad
