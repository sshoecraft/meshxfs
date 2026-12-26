#!/bin/bash
# vmsnap.sh — every row of a VM track starts from one saved guest: its memory and disk, saved right
# after the row's kernel modules were loaded, so every run executes the kernel's and the
# filesystem's code from the same physical pages.
#
# With KASLR off and the modules loaded one at a time in a fixed order (node/kaslr.sh,
# node/modload.sh), xfs.ko sat at the same virtual address in every boot, but on whatever physical
# pages the allocator had free when it loaded, and the L2 cache is indexed by physical address
# (node/vmpfn.py).  XFS md-private's CPU-bound phases moved with those pages: four fresh boots
# spread create 3.0%, stat 3.2% and unlink 4.7%; five reloads of xfs.ko inside one boot spread
# create 3.2%; five runs inside one boot with no reload agreed to 1.1%, 2.1% and 0.9%.  The stock
# 6.8 guest kernel cannot put a module's code on chosen pages: loading it from the initramfs,
# binding the load to a memory-only NUMA node and booting on one vCPU each gave other pages at
# every boot.  A guest restored from a saved state is the same guest every time instead: the same
# kernel and module pages, slab, free page lists and page cache.
#
# The saved guest is quiet: no iSCSI session or node record (the row logs in after the restore;
# a session saved in the guest's memory would be stale against the target), /src not mounted (an
# NFSv4 client's session state would be too), and its periodic jobs stopped for the life of the
# saved state only (every systemd timer, cron): on a restored guest whose clock is set forward,
# every timer that fell due in between would fire at once, and in a fresh boot they fired
# wherever they fell due (sysstat every 10 minutes, apt-daily-upgrade, man-db, fstrim).  Nothing on
# the guest's disk is changed for that; a normal boot runs them again.
#
#   harness/vmsnap.sh make <row> <node>...    boot each node fresh, load the row's modules
#                                                    (node/fs.sh clean, then modload), quiet it,
#                                                    and save it as snapshot cmpbench-<row>,
#                                                    replacing an older one; the node is left off
#   harness/vmsnap.sh prepare <row> <node>...  make each node ready for the row's saved guest, when
#                                                    it is not: its record missing, made with other
#                                                    node/kaslr.sh + node/modload.sh than the tree's,
#                                                    or (a MeshXFS row given CMPBENCH_MXFS_DEB=<.deb>)
#                                                    made without that very file installed; then the
#                                                    package installed (bench/cmpbench/vm_package.sh),
#                                                    node/kaslr.sh off, and make, the record noting the
#                                                    package.  VMSNAP_READY or VMSNAP_PREPARED per node.
#   make and prepare take the bench lock and the nodes, unless a row that holds them calls with
#   VMSNAP_ROW_PID=<its pid> (harness/row.sh): then each must be held by that pid, and taking them
#   again would only refuse against the row itself.
#   bench/cmpbench/vmsnap.sh revert <row> <node>...  power each node off and start it from its
#                                                    snapshot, its clock set to the host's
#   bench/cmpbench/vmsnap.sh check <row> <node>...   each running node's modules against its
#                                                    snapshot's record: the same addresses and
#                                                    the same physical frames, or it fails
#   bench/cmpbench/vmsnap.sh show [<node>...]        the records
#   bench/cmpbench/vmsnap.sh drop <row> <node>...    delete the snapshots and their records
#
# The restored guest holds the addresses and DHCP leases it had when it was saved and asks for
# none, while the lab's DHCP server (dnsmasq, /etc/dnsmasq.d/lab.conf, 3 h leases) forgets a lease
# once it runs out, and the lab's DNS answers for a guest only while it holds one.  A guest restored
# more than 3 h after its save then had no name: tools/mxfs_lab.sh lab_addr fell back to the host's
# ARP table, which in the seconds after the revert gave the guest's lab address, then its storage
# address, then nothing (tests/vmsnap_revert_probe.sh), and 3 of 4 reverts failed their next ssh.
# Its restored lease timers would also have renewed, mid-row, leases the servers no longer held.
# So revert reaches the guest by the lab address it was saved with, has it renew every lease (the
# servers grant the same addresses again), and goes on only once its name resolves to that address
# and every address is the one it was saved with.
#
# make takes the bench lock and the nodes itself; revert and check are cmpbench.sh's, which holds
# them.  A record (vmsnap/<node>.<row>.txt, and the snapshot's description) is one line
#   VMSNAP <node> row=<row> made=<utc> kernel=<release> setup=<node/kaslr.sh id> stopped=<n units>
#          addr=<lab address> addrs=<link:address/len,... every IPv4 address but loopback>
#          mods=<module@text,...> pfn=<digest over every module's VMPFN line>
# then one VMPFN line per module (node/vmpfn.py), every module loaded when it was saved: the AES
# chain the kernel loads itself, what the initramfs and udev loaded, and the row's own.
#
# Each line printed is VMSNAP_<WHAT> ...; a failure prints VMSNAP_FAIL <why> and exits 1.
set -u
CB="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
REPO="$(cd "$CB/.." && pwd)"
SSH="$REPO/tools/mxfs_sshpass.sh"
V="virsh -c qemu:///system"
REC="$CB/vmsnap"
NODE_CB=/src/mxfs/harness
FS="CMPBENCH_PHYS=0 CMPBENCH_DRBD=0 CMPBENCH_REPO=/src/mxfs CMPBENCH_MXFS_RELEASE='${CMPBENCH_MXFS_RELEASE:-0.90.134}' bash $NODE_CB/node/fs.sh"
SRC_MOUNT="mountpoint -q /src || { mkdir -p /src && mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }"

die() { echo "VMSNAP_FAIL $*"; exit 1; }
on() {
    local t="$1" h="$2"; shift 2
    timeout "$t" "$SSH" "$h" "$*" < /dev/null 2>&1 | grep -vE '^Warning:|^Unauthorized|^If you'
    return "${PIPESTATUS[0]}"
}
state() { timeout 30 $V domstate "$1" 2>/dev/null | head -1; }
row_ok() { case "$1" in xfs|mxfs-caw|mxfs-tcp|gfs2|ocfs2) ;; *) die "unknown row $1" ;; esac; }
field() { grep -oE "(^| )$1=[^ ]*" | head -1 | sed "s/^ *$1=//"; }
# pfn_of <VMPFN lines>: one digest over them all, in the order given
pfn_of() { grep '^VMPFN ' | md5sum | cut -c1-12; }

# every IPv4 address of the guest but loopback, as link:address/len,... sorted (run on the guest)
ADDRS_CMD="ip -4 -o addr show | awk '\$2 != \"lo\" {print \$2\":\"\$4}' | sort | paste -sd,"

# take_locks <node>...: the bench lock and the nodes for a make or prepare (header)
take_locks() {
    local n h
    . "$REPO/tests/lib/runlock.sh"
    if [ -n "${VMSNAP_ROW_PID:-}" ]; then
        . "$REPO/tests/lib/vmpool.sh"
        h=$(runlock_holder /tmp/mxfs_res.clyde.lock)
        vmpool_lock_held /tmp/mxfs_res.clyde.lock exclusive && [ "${h%% *}" = "$VMSNAP_ROW_PID" ] \
            || die "VMSNAP_ROW_PID=$VMSNAP_ROW_PID does not hold the bench lock (its holder: $h)"
        for n in "$@"; do
            h=$(runlock_holder "/tmp/mxfs_node.$n.lock")
            vmpool_lock_held "/tmp/mxfs_node.$n.lock" exclusive && [ "${h%% *}" = "$VMSNAP_ROW_PID" ] \
                || die "VMSNAP_ROW_PID=$VMSNAP_ROW_PID does not hold $n (its holder: $h)"
        done
        echo "VMSNAP_LOCKS held by row $VMSNAP_ROW_PID: bench, $*"
        return 0
    fi
    runlock_take /tmp/mxfs_res.clyde.lock exclusive "vmsnap $ACTION $ROW" 0 \
        || die "a bench is running: $(runlock_holder /tmp/mxfs_res.clyde.lock)"
    runlock_nodes "vmsnap $ACTION $ROW" "$@" || die "a node is held by another run"
    vmhold_take "vmsnap $ACTION $ROW" "$@" || die "cannot hold the VMs"
}

# prepare_one <row> <node> (header).  Bounds, measured 2026-11-06 on test11/test12: power-up,
# kaslr off and power-down took 21-35 s together and boot to ssh 48 s for six guests
# (vm_package.sh): up 96 s, kaslr off 70 s; power-down is ACPI's 90 s then destroy
# (scripts/lab_power.sh): 200 s.  vm_package.sh bounds its own steps, make_one its own.
prepare_one() {
    local row="$1" n="$2" rec cur want="" why out rel="${CMPBENCH_MXFS_RELEASE:-0.90.134}"
    cur=$(cat "$CB/node/kaslr.sh" "$CB/node/modload.sh" | md5sum | cut -c1-12)
    case "$row" in mxfs-caw|mxfs-tcp)
        if [ -n "${CMPBENCH_MXFS_DEB:-}" ]; then
            [ -f "$CMPBENCH_MXFS_DEB" ] || die "CMPBENCH_MXFS_DEB=$CMPBENCH_MXFS_DEB is not a file"
            want=$(sha256sum < "$CMPBENCH_MXFS_DEB" | cut -c1-16)
        fi ;;
    esac
    rec="$REC/$n.$row.txt"; why=""
    if [ ! -f "$rec" ]; then why="no saved guest for $row"
    elif ! grep -q "setup=$cur" "$rec"; then why="its saved guest has another boot setup than $cur"
    elif [ -n "$want" ] && ! grep -q "^PREP pkg=$want " "$rec"; then why="its saved guest was not made with package $want"
    fi
    if [ -z "$why" ]; then echo "VMSNAP_READY $n row=$row setup=$cur${want:+ pkg=$want}"; return 0; fi
    echo "VMSNAP_PREPARE $n row=$row: $why"
    if [ -n "$want" ]; then
        out=$("$REPO/bench/cmpbench/vm_package.sh" "$CMPBENCH_MXFS_DEB" "$rel" "$n" 2>&1) \
            || die "$n: package $CMPBENCH_MXFS_DEB: $(tail -2 <<<"$out" | tr '\n' ' ')"
        echo "VMSNAP_PACKAGE $n $(grep -E "^  $n: ok|^vm_package: " <<<"$out" | tr -s ' ' | paste -sd' ')"
    fi
    out=$(timeout 96 "$REPO/scripts/lab_power.sh" up "$n" 2>&1) || die "$n: power up: $(tail -1 <<<"$out")"
    out=$(on 70 "$n" "$SRC_MOUNT; bash $NODE_CB/node/kaslr.sh off && echo KASLR_OFF_OK")
    grep -q KASLR_OFF_OK <<<"$out" || die "$n: kaslr.sh off: $(tail -2 <<<"$out" | tr '\n' ' ')"
    timeout 200 "$REPO/scripts/lab_power.sh" down "$n" > /dev/null 2>&1 || die "$n: power down after kaslr.sh off"
    make_one "$row" "$n"
    [ -z "$want" ] || echo "PREP pkg=$want deb=$CMPBENCH_MXFS_DEB $(date -u +%FT%TZ)" >> "$rec"
    echo "VMSNAP_PREPARED $n row=$row setup=$cur${want:+ pkg=$want}"
}

make_one() {
    local row="$1" n="$2" snap="cmpbench-$1" out k mline mods vm setup krel stopped settle rec addr addrs
    "$REPO/scripts/lab_power.sh" down "$n" > /dev/null 2>&1 || die "$n: power down failed"
    if $V snapshot-info "$n" "$snap" > /dev/null 2>&1; then
        timeout 300 $V snapshot-delete "$n" "$snap" > /dev/null 2>&1 || die "$n: cannot delete its old $snap"
    fi
    rm -f "$REC/$n.$row.txt"
    out=$("$REPO/scripts/lab_power.sh" up "$n" 2>&1) || die "$n: power up: $(tail -1 <<<"$out")"
    # the boot must have its code where every boot puts it (node/kaslr.sh)
    out=$(on 120 "$n" "$SRC_MOUNT; bash $NODE_CB/node/kaslr.sh show; echo SETUP \$(awk '\$1 == \"MODLOAD_SETUP\" {print \$2}' /run/cmpbench_modules_first.log) KREL \$(uname -r)")
    k=$(grep '^KASLR ' <<<"$out" | tail -1)
    case " $k " in
        *" running=off aslr=0 next_boot=off modules_first=yes boot_current=yes boot_load=ok "*) ;;
        *) die "$n's code does not sit at the same addresses every boot (node/kaslr.sh off on it, then make again): ${k:-no KASLR line}" ;;
    esac
    setup=$(grep '^SETUP ' <<<"$out" | awk '{print $2}'); krel=$(grep -o 'KREL .*' <<<"$out" | awk '{print $2}')
    # the address the lab reaches it by, from its fresh lease: what revert reaches it by first
    addr=$(bash "$REPO/tools/mxfs_lab.sh" addr "$n")
    [[ "$addr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "$n: the lab does not resolve it to an address (${addr:-nothing})"
    out=$(on 240 "$n" "$FS clean /mnt/cmpbench && $FS modload $row")
    mline=$(grep '^MODLOAD_OK ' <<<"$out" | tail -1)
    [ -n "$mline" ] || die "$n: modload $row: $(grep -h FAIL <<<"$out" | tail -2 | tr '\n' ' ')"
    echo "VMSNAP_MODLOAD $n $mline"
    # Quiet, then read every module's frames: no boot job left, no iSCSI session or record, every
    # timer and cron stopped (runtime only), then a minute of uptime behind it so what the boot
    # set going in the background has finished (systemd reports the boot done at ~8 s), caches
    # dropped.
    settle="systemctl is-system-running --wait > /dev/null 2>&1
        iscsiadm -m node -u > /dev/null 2>&1; iscsiadm -m node -o delete > /dev/null 2>&1
        t=\$(systemctl list-units --type=timer --state=active --no-legend --plain | awk '{print \$1}')
        [ -z \"\$t\" ] || systemctl stop \$t
        for s in cron anacron; do systemctl is-active -q \$s 2>/dev/null && systemctl stop \$s && t=\"\$t \$s\"; done
        echo VMSNAP_STOPPED \$(echo \$t | wc -w) \$(echo \$t | tr ' ' ',')
        up=\$(cut -d. -f1 /proc/uptime); [ \"\$up\" -ge 60 ] || sleep \$((60 - up))
        echo VMSNAP_QUIET state=\$(systemctl is-system-running) jobs=\$(systemctl list-jobs --no-legend | wc -l) timers=\$(systemctl list-units --type=timer --state=active --no-legend | wc -l) iscsi=\$(iscsiadm -m session 2>/dev/null | grep -c '^tcp') load=\$(cut -d' ' -f1 /proc/loadavg) uptime=\$(cut -d' ' -f1 /proc/uptime)
        echo VMSNAP_ADDRS \$($ADDRS_CMD)
        sync; echo 3 > /proc/sys/vm/drop_caches
        python3 -B $NODE_CB/node/vmpfn.py \$(sort -k6 /proc/modules | awk '{print \$1}')
        echo VMSNAP_MODS \$(sort -k6 /proc/modules | awk '{printf \"%s%s@%s\", s, \$1, \$6; s = \",\"}')
        cd /; umount /src && ! mountpoint -q /src && echo VMSNAP_SRC_OFF"
    out=$(on 360 "$n" "$settle")
    grep -E '^VMSNAP_(STOPPED|QUIET)' <<<"$out" | sed "s/^VMSNAP_\([A-Z]*\)/VMSNAP_\1 $n/"
    grep -q '^VMSNAP_SRC_OFF' <<<"$out" || die "$n: /src did not unmount: $(tail -2 <<<"$out" | tr '\n' ' ')"
    grep -q '^VMSNAP_QUIET .* jobs=0 timers=0 iscsi=0 ' <<<"$out" || die "$n is not quiet: $(grep '^VMSNAP_QUIET' <<<"$out")"
    vm=$(grep '^VMPFN ' <<<"$out")
    mods=$(grep '^VMSNAP_MODS ' <<<"$out" | awk '{print $2}')
    [ "$(wc -l <<<"$vm")" = "$(tr ',' '\n' <<<"$mods" | grep -c .)" ] || die "$n: vmpfn.py read $(wc -l <<<"$vm") of the modules [$mods]: $(grep VMPFN_FAIL <<<"$out" | head -1)"
    stopped=$(grep '^VMSNAP_STOPPED ' <<<"$out" | awk '{print $2}')
    addrs=$(grep '^VMSNAP_ADDRS ' <<<"$out" | awk '{print $2}')
    case ",$addrs," in *":$addr/"*) ;; *) die "$n: the lab reaches it at $addr, which is none of its addresses [$addrs]" ;; esac
    rec="VMSNAP $n row=$row made=$(date -u +%Y%m%dT%H%M%SZ) kernel=$krel setup=$setup stopped=$stopped addr=$addr addrs=$addrs mods=$mods pfn=$(pfn_of <<<"$vm")"
    out=$(timeout 600 $V snapshot-create-as "$n" "$snap" "$rec" --atomic 2>&1) || die "$n: snapshot-create-as: $(tail -2 <<<"$out" | tr '\n' ' ')"
    mkdir -p "$REC"
    { echo "$rec"; echo "$vm"; } > "$REC/$n.$row.txt"
    "$REPO/scripts/lab_power.sh" down "$n" > /dev/null 2>&1 || die "$n: power down after the save failed"
    echo "VMSNAP_MADE $(head -1 "$REC/$n.$row.txt" | cut -d' ' -f2- | sed 's/ mods=[^ ]*//')"
}

revert_one() {
    local row="$1" n="$2" snap="cmpbench-$1" rec out t0 i g h addr addrs dom now
    rec="$REC/$n.$row.txt"
    [ -f "$rec" ] || die "$n has no record of $snap ($rec): harness/vmsnap.sh make $row $n"
    $V snapshot-info "$n" "$snap" > /dev/null 2>&1 || die "$n has no snapshot $snap: harness/vmsnap.sh make $row $n"
    addr=$(head -1 "$rec" | field addr); addrs=$(head -1 "$rec" | field addrs)
    [ -n "$addr" ] && [ -n "$addrs" ] || die "$n's record of $snap names no address (it was saved before vmsnap.sh recorded them): harness/vmsnap.sh make $row $n"
    [ "$(state "$n")" = "shut off" ] || "$REPO/scripts/lab_power.sh" down "$n" > /dev/null 2>&1 || die "$n: power down failed"
    t0=$SECONDS
    out=$(timeout 300 $V snapshot-revert "$n" "$snap" --running 2>&1) || die "$n: snapshot-revert: $(tail -2 <<<"$out" | tr '\n' ' ')"
    # the saved guest was idle with sshd up: it answers at once, at the address it was saved with
    # (its name may resolve to nothing until its leases are renewed below: the header)
    for i in $(seq 30); do
        on 10 "$addr" "echo SSH_UP" | grep -q SSH_UP && break
        sleep 2
    done
    on 10 "$addr" "echo SSH_UP" | grep -q SSH_UP || die "$n does not answer ssh at $addr after its revert"
    # Its clock is the save's: set it to the host's (the guest has no NTP source and no hwclock;
    # mdtest times its phases with gettimeofday, so nothing may move the clock once runs start).
    h=$(date +%s.%N)
    g=$(on 30 "$addr" "date -s @$h > /dev/null && date +%s.%N")
    awk -v g="$g" -v h="$(date +%s.%N)" 'BEGIN {exit !(g + 0 > 0 && g - h < 2 && h - g < 2)}' \
        || die "$n: its clock did not take the host's time (guest ${g:-?}, host $(date +%s.%N))"
    # Every lease renewed, so the servers hold them again and the lab's DNS has its name (header);
    # then its name must resolve to the address it was saved with, and no address may have moved.
    out=$(on 60 "$addr" "l=\$(networkctl list --no-legend | awk '\$5 == \"configured\" {print \$2}'); networkctl renew \$l && echo VMSNAP_RENEWED \$l")
    grep -q '^VMSNAP_RENEWED ' <<<"$out" || die "$n: renewing its leases failed: $(tail -2 <<<"$out" | tr '\n' ' ')"
    dom=$(bash "$REPO/tools/mxfs_lab.sh" get dns domain 2>/dev/null)
    for i in $(seq 30); do
        now=$(getent ahostsv4 "$n${dom:+.$dom}" | awk 'NR == 1 {print $1}')
        [ "$now" = "$addr" ] && break
        sleep 0.5
    done
    [ "$now" = "$addr" ] || die "$n: with its leases renewed its name resolves to ${now:-nothing}, not $addr, the address it was saved with"
    now=$(on 30 "$addr" "$ADDRS_CMD" | tail -1)
    [ "$now" = "$addrs" ] || die "$n: its addresses moved when it renewed its leases: [$now], saved with [$addrs]"
    on 10 "$n" "echo SSH_UP" | grep -q SSH_UP || die "$n does not answer ssh by its name after its revert"
    echo "VMSNAP_REVERTED $n name=$snap revert_s=$((SECONDS - t0)) addr=$addr $(head -1 "$rec" | grep -oE ' (made|pfn)=[^ ]*' | tr -d '\n')"
}

check_one() {
    local row="$1" n="$2" rec mods out want got
    rec="$REC/$n.$row.txt"
    [ -f "$rec" ] || die "$n has no record of cmpbench-$row"
    want=$(head -1 "$rec" | field pfn)
    mods=$(head -1 "$rec" | field mods | tr ',' '\n' | sed 's/@.*//' | tr '\n' ' ')
    out=$(on 120 "$n" "python3 -B $NODE_CB/node/vmpfn.py $mods")
    got=$(pfn_of <<<"$out")
    if [ "$got" != "$want" ]; then
        diff <(grep '^VMPFN ' "$rec") <(grep '^VMPFN ' <<<"$out") | grep '^[<>]' | head -6 | sed 's/^/  /'
        die "$n's modules are not on the pages cmpbench-$row recorded (pfn $got, recorded $want)"
    fi
    echo "VMSNAP_CHECK_OK $n row=$row pfn=$got modules=$(grep -c '^VMPFN ' <<<"$out")"
}

ACTION="${1:-}"; shift 2>/dev/null
case "$ACTION" in
make|prepare|revert|check|drop)
    ROW="${1:-}"; shift 2>/dev/null
    [ -n "$ROW" ] && [ $# -ge 1 ] || { sed -n '2,50p' "$0"; exit 2; }
    row_ok "$ROW" ;;
show) ;;
*) sed -n '2,50p' "$0"; exit 2 ;;
esac
case "$ACTION" in
make)
    take_locks "$@"
    for n in "$@"; do make_one "$ROW" "$n"; done ;;
prepare)
    take_locks "$@"
    for n in "$@"; do prepare_one "$ROW" "$n"; done ;;
revert) for n in "$@"; do revert_one "$ROW" "$n"; done ;;
check)  for n in "$@"; do check_one "$ROW" "$n"; done ;;
show)
    for f in "$REC"/*.txt; do
        [ -e "$f" ] || continue
        n=$(basename "$f" | cut -d. -f1)
        [ $# -eq 0 ] || case " $* " in *" $n "*) ;; *) continue ;; esac
        head -1 "$f" | sed 's/ mods=[^ ]*//'
    done ;;
drop)
    for n in "$@"; do
        if $V snapshot-info "$n" "cmpbench-$ROW" > /dev/null 2>&1; then
            timeout 300 $V snapshot-delete "$n" "cmpbench-$ROW" > /dev/null 2>&1 || die "$n: cannot delete cmpbench-$ROW"
        fi
        rm -f "$REC/$n.$ROW.txt"
        echo "VMSNAP_DROPPED $n cmpbench-$ROW"
    done ;;
esac
