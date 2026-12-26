#!/bin/bash
# lio_bench_target.sh — a RESTARTABLE iSCSI target on a bench VM, for the
# laps whose subject is the target's own behaviour across a restart of its
# service or a crash of its host (tests/target_restart_pr.sh, the fence-matrix
# ruling's target-restart tranche).  The 2/net/mesh/direct rig's target is never restarted
# for tests, so those laps run against this one, declared in data/rigs.json
# under its own tag.
#
# The target is LIO (targetcli-fb) on a libvirt VM on this host, exporting one
# block backstore over a whole virtio disk as one iSCSI LUN with explicit ACLs
# for the cluster's node initiators.  Everything is driven from this host over
# the lab ssh chokepoint (tools/mxfs_sshpass.sh); nothing runs on this host's
# own kernel, so the host's SCST/LIO state is untouched.
#
# WHY THE UNIT SERIAL IS FIXED: LIO derives the LUN's NAA identifier from the
# backstore's VPD unit serial, and targetcli generates a random one per create.
# data/rigs.json declares the LUN by that identifier (lun_wwid) and every
# harness refuses a device that does not carry it, so a teardown and re-setup
# must produce the SAME identifier or the declaration goes stale.  The serial
# is set on the storage object before it is exported (the kernel refuses the
# write once a LUN maps it), and it is the one thing this script insists on.
#
# WHY THE DATABASE DIRECTORIES ARE CREATED HERE: LIO honours the APTPL bit an
# initiator sets on PERSISTENT RESERVE OUT by writing the whole PR table to
# <dbroot>/pr/aptpl_<unit serial> on the target host, from which
# target.service restores it at start.  The kernel opens that file with
# O_CREAT but never creates the directory, and the dbroot targetcli-fb
# configures on this distribution (/etc/rtslib-fb-target, read from
# /sys/kernel/config/target/dbroot) ships with neither pr/ nor alua/.  With
# the directory absent every REGISTER that carries APTPL adds the registration
# and THEN fails on the metadata write ("Could not update APTPL" in the
# target's log), so the initiator sees an error, PTPL_A stays 0, the key is
# left in the table, and MXFS's next mount refuses on a predecessor key it
# never owned (measured 2026-09-22, /mxfs/evidence/20260922T181531Z_aptpl_s160a).
# So setup creates both directories under the dbroot the target reports, and
# refuses to continue if it cannot.  tests/pr_aptpl_probe.sh measures that
# persistence is then both capable and active; this script only provides the
# target.
#
# Usage:
#   tools/lio_bench_target.sh setup             # backstore, target, ACLs, portal, service enabled
#   tools/lio_bench_target.sh status            # targetcli ls and the service state
#   tools/lio_bench_target.sh teardown          # remove the target and backstore (the disk is left)
#   tools/lio_bench_target.sh login  <node>...  # discover, log in, node.startup automatic
#   tools/lio_bench_target.sh logout <node>...  # log out and forget the node record
#   tools/lio_bench_target.sh wwid   <node>     # the LUN's identifier as that node reads it
#   tools/lio_bench_target.sh login-mpath <node>  # one session per storage iface: a two-path map
#   tools/lio_bench_target.sh delay-up <name> <MiB>       # a delayed device on the target VM
#   tools/lio_bench_target.sh delay-split <name> <sector> # writes from <sector> on pass the delay
#   tools/lio_bench_target.sh delay-hold <name> <ms>      # their write delay (0 releases)
#   tools/lio_bench_target.sh delay-stat <name>           # one line: the delayed part's writes
#   tools/lio_bench_target.sh delay-down <name>           # remove it and its image
#
# A DELAYED DEVICE (tests/offline_takeover_latewrite.sh).  A lap that needs one
# command held inside the target, while later commands of the same LUN run, gets
# a device built on the target VM: an image file on its own disk, a loop device
# over it, <name>_d (dm-delay over the whole loop device) and <name> (the device
# the backstore exports: at first all linear over the loop device; delay-split
# routes the sectors from <sector> on through <name>_d at the same offsets).
# delay-hold sets <name>_d's write delay (reads and flushes are never delayed); a
# reload suspends <name>_d, and dm-delay sends every write it is holding down at
# once on that suspend, in the order they arrived, so delay-hold 0 is also the
# release.  Two devices because dm-delay has no per-region delay and every write
# behind a held one waits its own full delay: the lap holds only the region the
# held write is in, and releases by hand instead of waiting the delay out.
# delay-stat prints the writes dm-delay holds (its status line), so a lap can
# see a write held and see it sent down at the release.
#
# Env: MXFS_BENCH_TARGET (test32)   the VM that is the target host
#      MXFS_BENCH_DEV    (/dev/vdb) the whole disk exported, ON that VM
#      MXFS_BENCH_BSNAME (mxfsbench)
#      MXFS_BENCH_IQN    (iqn.2026-09.mxfs.bench:lun0)
#      MXFS_BENCH_SERIAL (a fixed uuid, below)
#      MXFS_BENCH_PORT   (3260)
#      MXFS_BENCH_INITIATORS  space-separated IQNs; default: read from
#                             /etc/iscsi/initiatorname.iscsi on MXFS_NODE_LIST
#                             (test1,test2)
#      MXFS_BENCH_IDENT  'VENDOR:PRODUCT:COMPANY_ID' (unset: the unit as LIO
#                        ships it -- vendor LIO-ORG, the backstore's name as the
#                        product, LIO's OUI 0x001405 in the NAA designator)
#
# THE UNIT'S IDENTITY.  An appliance built on LIO can rename all three, so a lap
# that asks whether a renamed LIO is still known for what it is
# (tests/lio_fence_refusal.sh LFR_IDENT) sets MXFS_BENCH_IDENT.  LIO refuses the
# three writes while a LUN maps the unit, so setup makes them before the
# mapping, and refuses a backstore that is already mapped under another
# identity, as it refuses another serial: tear it down and set up again.  The
# company identifier is part of the NAA designator, so a renamed unit carries
# another identifier than data/rigs.json declares, and its laps bind it by the
# identifier both nodes read (MXFS_LUN_WWID).
#
# Every remote step is bounded: the target VM answers in well under a second
# when it is up, and a bound of 40 s on a whole targetcli batch is a failure of
# the VM, not slack.
set -u
cd "$(dirname "$0")/.." || exit 2
SSH=tools/mxfs_sshpass.sh
T=${MXFS_BENCH_TARGET:-test32}
DEV=${MXFS_BENCH_DEV:-/dev/vdb}
BS=${MXFS_BENCH_BSNAME:-mxfsbench}
IQN=${MXFS_BENCH_IQN:-iqn.2026-09.mxfs.bench:lun0}
SERIAL=${MXFS_BENCH_SERIAL:-4d584653-4245-4e43-482d-4c554e303030}
PORT=${MXFS_BENCH_PORT:-3260}
NODES=${MXFS_NODE_LIST:-test1,test2}

say()  { echo "$@"; }
fail() { echo "LIO_BENCH_FAIL: $*" >&2; exit 1; }

IDENT=${MXFS_BENCH_IDENT:-}
if [ -n "$IDENT" ]; then
    IV=${IDENT%%:*}; irest=${IDENT#*:}; IM=${irest%%:*}; IC=${irest#*:}
    { [ -n "$IV" ] && [ -n "$IM" ] && [ -n "$IC" ] && [ "$IM" != "$irest" ] && [ "$IV" != "$IDENT" ]; } \
        || fail "MXFS_BENCH_IDENT=$IDENT: expected VENDOR:PRODUCT:COMPANY_ID"
    printf '%d' "$IC" > /dev/null 2>&1 || fail "MXFS_BENCH_IDENT=$IDENT: the company identifier $IC is not a number"
else
    IV=LIO-ORG; IM=$BS; IC=0x001405
fi
tgt()  { timeout "$1" $SSH "$T" "$2" 2>&1; }   # <bound> <command> on the target VM

target_addr() {   # the address the nodes reach the target VM on: its first global IPv4
    tgt 15 "ip -4 -o addr show scope global | awk '{print \$4}' | cut -d/ -f1 | head -1" | grep -a '^[0-9]' | head -1
}

target_addrs() {   # every global IPv4 of the target VM, one a line
    tgt 15 "ip -4 -o addr show scope global | awk '{print \$4}' | cut -d/ -f1" | grep -a '^[0-9]'
}

dbroot() {   # the directory LIO writes its APTPL and ALUA metadata under, as the kernel reports it
    tgt 15 "cat /sys/kernel/config/target/dbroot" | grep -a '^/' | head -1
}

dbroot_dirs() {
    local root
    root=$(dbroot); [ -n "$root" ] || fail "no dbroot in /sys/kernel/config/target on $T (is target_core_mod loaded?)"
    tgt 20 "mkdir -p '$root/pr' '$root/alua' && test -d '$root/pr' && test -d '$root/alua' && echo DBROOT_OK" \
        | grep -aq '^DBROOT_OK' || fail "could not create $root/pr and $root/alua on $T; APTPL cannot activate without them"
    say "dbroot $root: pr/ and alua/ present"
}

initiators() {
    if [ -n "${MXFS_BENCH_INITIATORS:-}" ]; then echo "$MXFS_BENCH_INITIATORS"; return 0; fi
    local n out=""
    for n in ${NODES//,/ }; do
        local i
        i=$(timeout 15 $SSH "$n" "sed -n 's/^InitiatorName=//p' /etc/iscsi/initiatorname.iscsi" 2>/dev/null | grep -a '^iqn\.' | head -1)
        [ -n "$i" ] || fail "no initiator name from $n"
        out="$out $i"
    done
    echo "${out# }"
}

setup() {
    local addr inits i
    addr=$(target_addr); [ -n "$addr" ] || fail "no address on $T"
    inits=$(initiators)
    say "target host $T at $addr, disk $DEV, backstore $BS, iqn $IQN, initiators: $inits"
    tgt 20 "test -b $DEV && echo DEV_OK" | grep -aq '^DEV_OK' || fail "$DEV is not a block device on $T"
    # the persistent-reservation database directory under the kernel's dbroot,
    # which nothing else creates and without which APTPL never activates
    dbroot_dirs
    # the backstore, with the fixed serial written before anything exports it
    if ! tgt 40 "targetcli /backstores/block ls" | grep -aq "o- $BS "; then
        tgt 40 "targetcli /backstores/block create name=$BS dev=$DEV" | grep -aq 'Created block storage object' \
            || fail "backstore create failed"
        tgt 20 "echo -n '$SERIAL' > /sys/kernel/config/target/core/iblock_*/$BS/wwn/vpd_unit_serial && echo SERIAL_OK" \
            | grep -aq '^SERIAL_OK' || fail "could not set the unit serial"
        say "backstore created: block/$BS -> $DEV, unit serial $SERIAL"
    else
        say "backstore already present: block/$BS"
    fi
    local have
    have=$(tgt 20 "cat /sys/kernel/config/target/core/iblock_*/$BS/wwn/vpd_unit_serial" | grep -ao "$SERIAL" | head -1)
    [ "$have" = "$SERIAL" ] || fail "backstore $BS carries a different unit serial than the declared one ($SERIAL); tear it down and set up again"
    # the target, its TPG, the LUN, explicit ACLs, one portal
    if ! tgt 40 "targetcli /iscsi ls" | grep -aq "o- $IQN "; then
        tgt 40 "targetcli /iscsi create $IQN" | grep -aq 'Created target' || fail "target create failed"
        say "target created: $IQN"
    fi
    local tpg="/iscsi/$IQN/tpg1"
    # the unit's identity, before the LUN maps it (the kernel refuses the
    # writes once it does)
    local wwn="/sys/kernel/config/target/core/iblock_*/$BS/wwn" cur cv cm cc
    cur=$(tgt 20 "printf 'IDENT|%s|%s|%s\n' \"\$(cat $wwn/vendor_id)\" \"\$(cat $wwn/product_id)\" \"\$(cat $wwn/company_id)\"" | grep -a '^IDENT|' | head -1)
    cv=$(echo "$cur" | cut -d'|' -f2); cm=$(echo "$cur" | cut -d'|' -f3); cc=$(echo "$cur" | cut -d'|' -f4)
    [ -n "$cc" ] || fail "could not read the identity of backstore $BS ($cur)"
    if [ "$cv" != "$IV" ] || [ "$cm" != "$IM" ] || [ "$(printf '%d' "$cc")" != "$(printf '%d' "$IC")" ]; then
        tgt 40 "targetcli $tpg/luns ls" | grep -aq "block/$BS" \
            && fail "backstore $BS is mapped as vendor '$cv' product '$cm' company $cc, not '$IV' '$IM' $IC; tear it down and set up again"
        tgt 20 "echo -n '$IV' > $wwn/vendor_id && echo -n '$IM' > $wwn/product_id && echo '$IC' > $wwn/company_id && echo IDENT_SET" \
            | grep -aq '^IDENT_SET' || fail "could not set the identity '$IV' '$IM' $IC on backstore $BS"
        say "backstore identity set: vendor '$IV' product '$IM' company $IC (was '$cv' '$cm' $cc)"
    fi
    tgt 40 "targetcli $tpg/luns ls" | grep -aq "block/$BS" \
        || { tgt 40 "targetcli $tpg/luns create /backstores/block/$BS" | grep -aq 'Created LUN' || fail "LUN mapping failed"; }
    tgt 40 "targetcli $tpg set attribute authentication=0 generate_node_acls=0 cache_dynamic_acls=0 demo_mode_write_protect=0" >/dev/null
    for i in $inits; do
        tgt 40 "targetcli $tpg/acls ls" | grep -aq "o- $i " \
            || { tgt 40 "targetcli $tpg/acls create $i" | grep -aq 'Created Node ACL' || fail "ACL for $i failed"; }
    done
    # Every declared initiator's ACL must map the backstore's LUN.  An ACL that
    # already exists is not created again above, so a mapping lost before stays
    # lost: when the boot-time restore (target.service) cannot recreate the
    # backstore it skips every mapped LUN ('Could not find matching TPG LUN 0 for
    # MappedLUN 0, skipped'), and on 2026-12-04 the LUN created again here was
    # mapped for test29 and test31 but not test30, whose iSCSI login then found no
    # disk (lapq_snc1 laps 1-3, test32 booted 10:09Z).
    local lun
    lun=$(tgt 40 "targetcli $tpg/luns ls" | grep -aoE "o- lun[0-9]+ .*block/$BS" | grep -aoE 'lun[0-9]+' | head -1)
    [ -n "$lun" ] || fail "no TPG LUN maps block/$BS"
    for i in $inits; do
        tgt 40 "targetcli $tpg/acls/$i ls" | grep -aq "block/$BS" && continue
        tgt 40 "targetcli $tpg/acls/$i create mapped_lun=${lun#lun} tpg_lun_or_backstore=${lun#lun}" \
            | grep -aq 'Created Mapped LUN' || fail "could not map $lun into the ACL of $i"
        say "mapped $lun into the ACL of $i, which held no mapping of block/$BS"
    done
    # targetcli's portal default is the wildcard address on 3260; delete it so the
    # portal is the one address the nodes reach and the service binds nothing else
    tgt 40 "targetcli $tpg/portals ls" | grep -aq "0.0.0.0:$PORT" && tgt 40 "targetcli $tpg/portals delete 0.0.0.0 $PORT" >/dev/null
    tgt 40 "targetcli $tpg/portals ls" | grep -aq "$addr:$PORT" \
        || { tgt 40 "targetcli $tpg/portals create $addr $PORT" | grep -aq 'Created network portal' || fail "portal create failed"; }
    # MXFS_BENCH_MPATH=1: a portal on every other address of the target VM too, one
    # per storage network, for login-mpath's one session per storage iface
    if [ "${MXFS_BENCH_MPATH:-0}" = 1 ]; then
        local a
        for a in $(target_addrs); do
            [ "$a" = "$addr" ] && continue
            tgt 40 "targetcli $tpg/portals ls" | grep -aq "$a:$PORT" \
                || { tgt 40 "targetcli $tpg/portals create $a $PORT" | grep -aq 'Created network portal' || fail "portal create on $a failed"; }
        done
    fi
    tgt 40 "targetcli saveconfig" | grep -aq 'Configuration saved' || fail "saveconfig failed"
    tgt 40 "systemctl enable target >/dev/null 2>&1; systemctl start target; systemctl is-active target" | grep -aq '^active' \
        || fail "target.service is not active on $T"
    # The restart lap runs the target host's own commands, named in the lab
    # secrets store as restart_cmd= and reboot_cmd= under this rig's tag; that
    # store holds one token per field, so a command with arguments is a script
    # on the target host.  These are those scripts.
    tgt 30 "printf '#!/bin/sh\nexec systemctl restart target\n' > /usr/local/sbin/mxfs-target-restart
            printf '#!/bin/sh\nexec systemctl reboot\n' > /usr/local/sbin/mxfs-target-reboot
            chmod 755 /usr/local/sbin/mxfs-target-restart /usr/local/sbin/mxfs-target-reboot && echo HELPERS_OK" \
        | grep -aq '^HELPERS_OK' || fail "could not install the restart helpers on $T"
    say "LIO_BENCH_OK target=$T portal=$addr:$PORT iqn=$IQN backstore=$BS serial=$SERIAL vendor=$IV product=$IM company=$IC"
}

status() {
    local root
    root=$(dbroot)
    tgt 40 "systemctl is-enabled target; systemctl is-active target; targetcli ls; echo dbroot=${root:-unknown}; ls -la '${root:-/var/target}/pr' 2>&1"
}

teardown() {
    tgt 40 "targetcli /iscsi delete $IQN" | grep -a 'Deleted' || true
    tgt 40 "targetcli /backstores/block delete $BS" | grep -a 'Deleted' || true
    tgt 40 "targetcli saveconfig" | grep -a 'saved' || true
    say "LIO_BENCH_TEARDOWN_OK ($DEV on $T left intact)"
}

# ONE SESSION A NODE, THROUGH THE DEFAULT IFACE.  The lab's nodes carry an
# open-iscsi iface per storage NIC (mxfs-eth1, mxfs-eth2) for the multipath
# rig, and a portal discovered and logged in without -I gets one record and one
# session per iface: two paths to this single-path LUN with no multipath map
# over them (lapq_lfr1 lap 1, 2026-12-04: 'LOGIN_DONE sessions=2' on test30 and
# test31).  Discovery and login name the default iface, so a node holds one
# nexus to this target.
login() {
    local addr n
    addr=$(target_addr); [ -n "$addr" ] || fail "no address on $T"
    for n in "$@"; do
        timeout 60 $SSH "$n" "iscsiadm -m discovery -t sendtargets -p $addr:$PORT -I default | grep -a '$IQN' || exit 3
            iscsiadm -m node -T $IQN -p $addr:$PORT -I default -o update -n node.startup -v automatic
            iscsiadm -m session 2>/dev/null | grep -aq ' $IQN ' || iscsiadm -m node -T $IQN -p $addr:$PORT -I default --login
            for i in 1 2 3 4 5 6 7 8 9 10; do cat /sys/block/sd*/device/model 2>/dev/null | tr -d ' ' | grep -aqxF '$IM' && break; sleep 1; done
            echo LOGIN_DONE sessions=\$(iscsiadm -m session 2>/dev/null | grep -ac ' $IQN ')" 2>&1 | grep -a 'LOGIN_DONE\|rror\|fail' | sed "s/^/$n: /"
    done
}

logout() {
    local addr n
    addr=$(target_addr); [ -n "$addr" ] || fail "no address on $T"
    for n in "$@"; do
        timeout 60 $SSH "$n" "iscsiadm -m node -T $IQN -p $addr:$PORT --logout; iscsiadm -m node -T $IQN -p $addr:$PORT -o delete; echo LOGOUT_DONE" 2>&1 | tail -1 | sed "s/^/$n: /"
    done
}

# The SCSI disk of a session just logged in may not exist yet: lapq_rel1 lap 1,
# the first login after the host's power loss, read nothing on test28 right
# after LOGIN_DONE while the three other nodes and every later lap read the LUN.
# So settle udev and wait for a disk with the target's model, at most 10 s,
# before reading (a found disk returns at once).
wwid() {
    local n=${1:?node}
    timeout 30 $SSH "$n" "udevadm settle -t 10 2>/dev/null; i=0; while [ \$i -lt 20 ]; do [ -n \"\$(for b in /sys/block/sd*; do [ \"\$(tr -d ' ' < \$b/device/model 2>/dev/null)\" = '$IM' ] && echo y; done)\" ] && break; i=\$((i+1)); sleep 0.5; done; for b in /sys/block/sd*; do m=\$(cat \$b/device/model 2>/dev/null | tr -d ' '); [ \"\$m\" = '$IM' ] || continue; echo \"\$(basename \$b) wwid=\$(cat \$b/device/wwid) vendor=\$(cat \$b/device/vendor | tr -d ' ') model=\$m rev=\$(cat \$b/device/rev | tr -d ' ') cache=\$(cat \$b/device/scsi_disk/*/cache_type 2>/dev/null)\"; done" 2>&1 | grep -a wwid=
}

# TWO SESSIONS A NODE, ONE PER STORAGE IFACE (mxfs-eth1, mxfs-eth2), each to the
# target's portal on that iface's own network (setup with MXFS_BENCH_MPATH=1
# makes them: the storage NICs are on separate /24s, as on the SCST multipath
# rig), and the LUN's identifier added to multipathd's known list, so the node
# holds the LUN as one multipath map over two paths.  Prints LOGIN_MPATH
# sessions=<n> map=<name> paths=<n> for the map carrying the target's model.
login_mpath() {
    local addrs n=${1:?node}
    addrs=$(target_addrs | tr '\n' ' '); [ -n "$addrs" ] || fail "no address on $T"
    timeout 90 $SSH "$n" "for i in mxfs-eth1 mxfs-eth2; do
                nic=\${i#mxfs-}; me=\$(ip -4 -o addr show dev \$nic | awk '{print \$4}' | cut -d/ -f1 | head -1)
                p=''; for a in $addrs; do [ \"\${a%.*}\" = \"\${me%.*}\" ] && p=\$a; done
                [ -n \"\$p\" ] || { echo DISCOVERY_FAIL iface=\$i no target address on \$nic\'s network \$me; exit 3; }
                iscsiadm -m discovery -t sendtargets -p \$p:$PORT -I \$i | grep -aq '$IQN' || { echo DISCOVERY_FAIL iface=\$i portal=\$p; exit 3; }
                # sendtargets lists every portal of the target, and each becomes a
                # record of this iface that boot logs in too (otl4c: 6 paths after a
                # reboot); keep only the one on this iface's own network
                for a in $addrs; do [ \"\$a\" = \"\$p\" ] || iscsiadm -m node -T $IQN -p \$a:$PORT -I \$i -o delete > /dev/null 2>&1; done
                iscsiadm -m node -T $IQN -p \$p:$PORT -I \$i -o update -n node.startup -v automatic
                iscsiadm -m session -P1 2>/dev/null | grep -a -A3 \"Target: $IQN \" | grep -aq \"Current Portal: \$p:\" \
                    || iscsiadm -m node -T $IQN -p \$p:$PORT -I \$i --login > /dev/null
            done
            udevadm settle -t 10 2>/dev/null
            for i in \$(seq 20); do [ \$(for b in /sys/block/sd*; do [ \"\$(tr -d ' ' < \$b/device/model 2>/dev/null)\" = '$IM' ] && echo y; done | wc -l) -ge 2 ] && break; sleep 0.5; done
            for b in /sys/block/sd*; do [ \"\$(tr -d ' ' < \$b/device/model 2>/dev/null)\" = '$IM' ] && multipath -a /dev/\$(basename \$b) > /dev/null 2>&1; done
            multipath -r > /dev/null 2>&1; udevadm settle -t 10 2>/dev/null
            m=''; np=0
            for i in \$(seq 20); do
                for d in /sys/block/dm-*; do
                    [ \"\$(cat \$d/dm/uuid 2>/dev/null | cut -c1-6)\" = mpath- ] || continue
                    s=\$(ls \$d/slaves | head -1); [ -n \"\$s\" ] || continue
                    [ \"\$(tr -d ' ' < /sys/block/\$s/device/model 2>/dev/null)\" = '$IM' ] || continue
                    m=\$(cat \$d/dm/name); np=\$(ls \$d/slaves | wc -l)
                done
                [ \"\$np\" -ge 2 ] && break; sleep 0.5
            done
            echo LOGIN_MPATH sessions=\$(iscsiadm -m session 2>/dev/null | grep -ac ' $IQN ') map=\${m:-none} paths=\$np" 2>&1 \
        | grep -a 'LOGIN_MPATH\|DISCOVERY_FAIL\|rror' | sed "s/^/$n: /"
}

logout_mpath() {
    local n=${1:?node}
    timeout 90 $SSH "$n" "for d in /sys/block/dm-*; do
                [ \"\$(cat \$d/dm/uuid 2>/dev/null | cut -c1-6)\" = mpath- ] || continue
                s=\$(ls \$d/slaves | head -1); [ -n \"\$s\" ] || continue
                [ \"\$(tr -d ' ' < /sys/block/\$s/device/model 2>/dev/null)\" = '$IM' ] && timeout 20 multipath -f \$(cat \$d/dm/name)
            done
            iscsiadm -m node -T $IQN --logout > /dev/null 2>&1
            iscsiadm -m node -T $IQN -o delete > /dev/null 2>&1
            echo LOGOUT_MPATH sessions=\$(iscsiadm -m session 2>/dev/null | grep -ac ' $IQN ')" 2>&1 | grep -a LOGOUT_MPATH | sed "s/^/$n: /"
}

# the delayed device (header: A DELAYED DEVICE).  Every dmsetup call is bounded:
# the target VM's own devices, not this host's, but an unbounded suspend is still
# never typed.
delay_up() {
    local name=${1:?name} mib=${2:?MiB}
    tgt 60 "img=/var/tmp/mxfs_$name.img
        dmsetup info $name > /dev/null 2>&1 && { echo DELAY_FAIL $name already exists; exit 3; }
        [ -z \"\$(losetup -j \$img 2>/dev/null)\" ] || { echo DELAY_FAIL a loop device still holds \$img: \$(losetup -j \$img); exit 3; }
        rm -f \$img; fallocate -l ${mib}M \$img || { rm -f \$img; echo DELAY_FAIL fallocate ${mib}M: \$(df -h /var/tmp | tail -1); exit 3; }
        loop=\$(losetup --direct-io=on --find --show \$img) || { rm -f \$img; echo DELAY_FAIL losetup; exit 3; }
        s=\$(blockdev --getsz \$loop)
        timeout 20 dmsetup create ${name}_d --table \"0 \$s delay \$loop 0 0\" || { losetup -d \$loop; rm -f \$img; echo DELAY_FAIL dmsetup create ${name}_d; exit 3; }
        timeout 20 dmsetup create $name --table \"0 \$s linear \$loop 0\" || { timeout 20 dmsetup remove ${name}_d; losetup -d \$loop; rm -f \$img; echo DELAY_FAIL dmsetup create $name; exit 3; }
        echo DELAY_UP name=$name loop=\$loop sectors=\$s dio=\$(cat /sys/block/\$(basename \$loop)/loop/dio)" \
        | grep -a 'DELAY_UP\|DELAY_FAIL'
}

delay_split() {
    local name=${1:?name} at=${2:?sector}
    tgt 60 "set -e; loop=\$(dmsetup table ${name}_d | awk '{print \$4}' | head -1); s=\$(dmsetup table ${name}_d | awk '{print \$2}' | head -1)
        [ $at -gt 0 ] && [ $at -lt \$s ]
        printf '0 %s linear %s 0\n%s %s linear /dev/mapper/${name}_d %s\n' $at \$loop $at \$(( s - $at )) $at > /var/tmp/mxfs_$name.table
        timeout 20 dmsetup load $name /var/tmp/mxfs_$name.table
        timeout 20 dmsetup suspend $name; timeout 20 dmsetup resume $name
        echo DELAY_SPLIT name=$name at=$at table=\$(dmsetup table $name | tr '\n' '|')" | grep -a 'DELAY_SPLIT\|rror'
}

delay_hold() {
    local name=${1:?name} ms=${2:?ms}
    tgt 60 "set -e; loop=\$(dmsetup table ${name}_d | awk '{print \$4}' | head -1); s=\$(dmsetup table ${name}_d | awk '{print \$2}' | head -1)
        timeout 20 dmsetup load ${name}_d --table \"0 \$s delay \$loop 0 0 \$loop 0 $ms \$loop 0 0\"
        timeout 30 dmsetup suspend ${name}_d; timeout 20 dmsetup resume ${name}_d
        echo DELAY_HOLD name=$name ms=$ms at=\$(date +%s.%N) table=\$(dmsetup table ${name}_d)" | grep -a 'DELAY_HOLD\|rror'
}

delay_stat() {
    local name=${1:?name}
    # held_w is dm-delay's own count of the writes it is holding (its status
    # line, '<reads> <writes> <flushes>' held: drivers/md/dm-delay.c, the count
    # falls as each is sent down).  /sys/block/dm-N/inflight did not count a
    # held write (otl3c: LIO held task 127 for 12 s while inflight read 0).
    tgt 15 "set -- \$(dmsetup status ${name}_d | head -1)
        echo DELAY_STAT name=$name at=\$(date +%s.%N) held_r=\$4 held_w=\$5 held_f=\$6" | grep -a DELAY_STAT
}

delay_down() {
    local name=${1:?name}
    # every loop device still holding the image is detached and checked gone: a
    # detach raced by udev's probe left one holding the deleted image, which kept
    # its space and failed the next delay-up's fallocate (otl1c, 2026-12-04)
    tgt 60 "img=/var/tmp/mxfs_$name.img
        timeout 20 dmsetup remove $name 2>/dev/null; timeout 20 dmsetup remove ${name}_d 2>/dev/null
        for i in 1 2 3 4 5; do
            l=\$(losetup -j \$img 2>/dev/null | cut -d: -f1); [ -z \"\$l\" ] && break
            udevadm settle -t 5 2>/dev/null; for x in \$l; do losetup -d \$x 2>/dev/null; done; sleep 1
        done
        rm -f \$img /var/tmp/mxfs_$name.table
        if dmsetup info $name > /dev/null 2>&1 || dmsetup info ${name}_d > /dev/null 2>&1; then echo DELAY_FAIL a device-mapper device remains
        elif [ -n \"\$(losetup -a | grep -a \$img)\" ]; then echo DELAY_FAIL a loop device still holds \$img
        else echo DELAY_DOWN name=$name; fi" | grep -a 'DELAY_DOWN\|DELAY_FAIL'
}

case "${1:-}" in
    setup)    setup ;;
    login-mpath)  shift; login_mpath "$@" ;;
    logout-mpath) shift; logout_mpath "$@" ;;
    delay-up)     shift; delay_up "$@" ;;
    delay-split)  shift; delay_split "$@" ;;
    delay-hold)   shift; delay_hold "$@" ;;
    delay-stat)   shift; delay_stat "$@" ;;
    delay-down)   shift; delay_down "$@" ;;
    status)   status ;;
    teardown) teardown ;;
    login)    shift; login "$@" ;;
    logout)   shift; logout "$@" ;;
    wwid)     shift; wwid "$@" ;;
    *) echo "usage: $0 {setup|status|teardown|login <node>...|logout <node>...|wwid <node>|login-mpath <node>|logout-mpath <node>|delay-up <name> <MiB>|delay-split <name> <sector>|delay-hold <name> <ms>|delay-stat <name>|delay-down <name>}" >&2; exit 2 ;;
esac
