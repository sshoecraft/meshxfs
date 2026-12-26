#!/bin/bash
# tests/splice_iolock_lap.sh <platform> install <dist-dir>
# tests/splice_iolock_lap.sh <platform> lap <0|1>
#
# D-PRE65-SPLICE-READ-TAKES-THE-IOLOCK-AGAIN-INSIDE-THE-GENERIC-READ-IT-CALLS on a platform's own
# kernel.  The rig runs 6.8, where filemap_splice_read exists and the path is not compiled, so the
# record can only be measured on a platform VM: one node of the platform's verification set,
# taken from the VM pool by the lap queue that runs this ('#@pool 1 <platform>': the set is a
# pool role of its own name) and handed over in MXFS_POOL_NODES.  The queue holds and starts it
# for its whole life, so the install and the laps meet the same node.  A lap formats a LUN of the
# LUN pool allocated to that node alone, and may power-cycle the node.
#
#   install <dist-dir>  the package(s) in <dist-dir> (scripts/vm_package_build.sh's output for
#                       the platform's family) installed as a user installs them: the old module
#                       unloaded, the DKMS registration of the version removed, a forced reinstall,
#                       DKMS compiling it on the node's kernel, modprobe; the loaded module must be
#                       that DKMS build (srcversion), as tests/packaged_round.sh checks.  Then what
#                       the build's own kcompat probe chose, read from the module it produced: a
#                       build with filemap_splice_read imports it, one without imports
#                       generic_file_splice_read in its place (xfs/xfs_platform.h), and the probe's
#                       generated header does not outlive DKMS's clean.  And whether the module has
#                       splice_read_iolock_once (a build without it cannot run a lap).
#   lap default         the same lap with splice_read_iolock_once left as the module loads it (the
#                       shipped default, read back and printed as once=): verifies what ships
#   lap <0|1>           one reproducer lap with splice_read_iolock_once=<0|1>: a LUN allocated to the
#                       node alone by tools/lun_pool.sh (which logs it in and unloads the module),
#                       the DKMS module loaded again and checked, stale PR keys cleared, mkfs.mxfs -f
#                       and a mount with no options (the node alone), the switch written and read
#                       back (and RECHECK=0|1, when set, written to withdraw_read_recheck and read
#                       back: with it at 1, the default since 0.90.138, a clustered mount sends
#                       every splice through ->read_iter before splice_read_iolock_once is read, so
#                       an A/B of that switch must set RECHECK=0, as lapq_spl1 did not), then
#                       tests/splice_iolock_repro.py (SPLR_SECONDS=120, 4 splicers, 4 writers, a
#                       worker stuck SPLR_STALL_S=20 s is a hang), started detached on the node and
#                       followed through its own output file, never through a session a wedged task
#                       could hold.  CLEAN: the mount is taken off.  HANG: the stuck tasks' stacks
#                       (the reproducer prints them), the kernel log since the lap's mark, and the
#                       node power-cycled (tools/node_power.sh destroy, start, its boot waited for),
#                       since a task wedged on a lock in the kernel cannot be killed; the next lap
#                       then starts on a clean boot.
#
# Prints:
#   SPLI_NODE platform= node= addr= kernel=
#   SPLI_INSTALL version= srcversion= dkms=[...] splice_probe=<set|absent|both|neither> param=<v|->
#   SPLI_LAP once= recheck= wrapper_delta= read_iter_delta= verdict= elapsed_s= splice_calls= write_calls=
#       hang_worker= stuck=[...] cycled= evidence=
#     (wrapper_delta and read_iter_delta: the module's splice_wrapper_lock_n and splice_read_iter_n
#     across the reproducer, which way its splices went; '-' on a module without them)
#   RESULT: PASS install ... | RESULT: CLEAN|HANG|ERROR ... | RESULT: INVALID <why>
# Exit: 0 a reading (PASS install, CLEAN, HANG), 1 FAIL/ERROR, 2 usage, 4 INVALID.
#
# Bounds (each step's own, derived): install = the packages' copy 60 s + INSTALL_S 660 (DKMS
# compiling the whole module on a lab guest, tests/packaged_round.sh) + load and checks 60 s + the
# node's boot from off, at most REBOOT_S 420 s = 1200 s.  lap = the boot from off 420 s + the LUN
# pool's allocation 180 s + module load 30 s + PR clear 30 s + mkfs 120 s + mount 60 s + switch 10 s
# + the reproducer SPLR_SECONDS + 30 s + kernel log 20 s + the larger of the unmount 40 s and a
# power-cycle (destroy 10 s, start 60 s, boot 420 s) = 1510 s at SPLR_SECONDS=120.  The node's
# start belongs to the queue (tools/lap_queue.sh starts its pool VMs before the first line).
set -u
PLAT=${1:-}; STEP=${2:-}; ARG=${3:-}
case "$STEP" in
    install) [ -n "$ARG" ] || { echo "RESULT: INVALID usage: $0 <platform> install <dist-dir>"; exit 2; } ;;
    lap)     case "$ARG" in 0|1|default) ;; *) echo "RESULT: INVALID usage: $0 <platform> lap <0|1|default>"; exit 2 ;; esac ;;
    *)       echo "RESULT: INVALID usage: $0 <platform> install <dist-dir> | lap <0|1|default>"; exit 2 ;;
esac
if [ -n "${RECHECK+x}" ]; then
    case "$RECHECK" in 0|1) ;; *) echo "RESULT: INVALID RECHECK must be 0 or 1: $RECHECK"; exit 2 ;; esac
fi
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE" || exit 2
. tools/mxfs_lab.sh
SSH="$HERE/tools/mxfs_sshpass.sh"
INSTALL_S=660
REBOOT_S=420
SPLR_SECONDS=${SPLR_SECONDS:-120}
SPLR_STALL_S=${SPLR_STALL_S:-20}
SPLICERS=4
WRITERS=4
MNT=/mnt/mxfs
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/splice_iolock/${stamp}_${PLAT}_${STEP}${ARG:+_$(basename "$ARG")}"
mkdir -p "$EV" || { echo "RESULT: INVALID cannot make $EV"; exit 2; }
exec > >(tee -a "$EV/run.log") 2>&1
say() { echo "[$(date -u +%T)] $*"; }
invalid() { say "RESULT: INVALID $*"; echo "RESULT: INVALID $*"; exit 4; }

# The node is the pool's: a lap queue with '#@pool 1 <platform>' takes one VM of the platform's
# set (a platform set is a pool role of its own name, tests/lib/vmpool.sh), holds it for the
# queue's life, starts it and hands it over in MXFS_POOL_NODES.  The install and every lap of one
# queue therefore run on the same node, the one DKMS built the module on.
[ -n "${MXFS_POOL_NODES:-}" ] || invalid "no pool node: run it from a lap queue with '#@pool 1 $PLAT' (tests/lap_queue.sh)"
case $MXFS_POOL_NODES in *,*) invalid "the pool handed [$MXFS_POOL_NODES], not one node" ;; esac
A=$MXFS_POOL_NODES
NODES=$(lab_nodes "$PLAT") || invalid "no verification set for platform '$PLAT' in the lab file"
case " $NODES " in *" $A "*) ;; *) invalid "the pool node $A is not in $PLAT's set [$NODES]: the queue's #@pool role is not this platform" ;; esac
H=$(lab_addr "$A") || invalid "no address for $A"

# on SECONDS CMD -- the node's output (ssh's own noise and pam_nologin's banner dropped), the
# remote command's rc (124 = over its bound)
on() {
    local t=$1; shift
    timeout "$t" "$SSH" "$H" "$@" 2>&1 | grep --line-buffered -v -E "^Warning: Permanently|^$|Unauthorized access|authorized user, disconnect|System is booting up\. Unprivileged users"
    return "${PIPESTATUS[0]}"
}
wait_boot() {  # the node answering and done booting (/run/nologin gone), within REBOOT_S
    local t0=$SECONDS
    while [ $((SECONDS - t0)) -lt $REBOOT_S ]; do
        on 10 "test ! -e /run/nologin" >/dev/null 2>&1 && return 0
        sleep 3
    done
    return 1
}
wait_boot || invalid "$A is not answering, or did not finish booting within ${REBOOT_S} s"
KREL=$(on 15 "uname -r" | tail -1)
say "SPLI_NODE platform=$PLAT node=$A addr=$H kernel=$KREL evidence=$EV"

case "$PLAT" in
    rhel*)           FAM=rpm ;;
    debian*|ubuntu*) FAM=deb ;;
    *) invalid "platform '$PLAT' has no package family here (deb or rpm)" ;;
esac
V=$(cat VERSION)
MODID="echo srcversion=\$(cat /sys/module/mxfs/srcversion 2>/dev/null)
    echo modinfo_srcversion=\$(modinfo -F srcversion mxfs 2>/dev/null)
    echo dkms_srcversion=\$(modinfo -F srcversion /var/lib/dkms/mxfs/$V/\$(uname -r)/\$(uname -m)/module/mxfs.ko* 2>/dev/null)
    echo dkms=\$(dkms status mxfs/$V -k \$(uname -r) 2>&1)
    echo param=\$(cat /sys/module/mxfs/parameters/splice_read_iolock_once 2>/dev/null || echo -)"
is_dkms_build() {  # <log>: the loaded module is the DKMS build of $V
    local s1 s2 s3
    s1=$(sed -n 's/^srcversion=//p' "$1"); s2=$(sed -n 's/^modinfo_srcversion=//p' "$1")
    s3=$(sed -n 's/^dkms_srcversion=//p' "$1")
    [ -n "$s1" ] && [ "$s1" = "$s2" ] && [ "$s1" = "$s3" ] && grep -q "^dkms=.*: installed" "$1"
}

if [ "$STEP" = install ]; then
    DIST=$ARG
    case $FAM in
        deb) PKGS=$(cd "$DIST" 2>/dev/null && ls "mxfs_${V}_amd64.deb" 2>/dev/null) ;;
        rpm) PKGS=$(cd "$DIST" 2>/dev/null && ls mxfs-"${V}"-1.el*.x86_64.rpm 2>/dev/null | head -1) ;;
    esac
    [ -n "$PKGS" ] || invalid "no $FAM package of $V in $DIST"
    for p in $PKGS; do
        timeout 60 "$SSH" "$H" SCP "$DIST/$p" /root/ > /dev/null 2>&1 || invalid "copying $p to $A"
    done
    case $FAM in
        rpm) inst="dnf reinstall -y /root/$PKGS 2>/dev/null || dnf install -y /root/$PKGS" ;;
        *)   inst="DEBIAN_FRONTEND=noninteractive apt-get install -y --reinstall --allow-downgrades /root/$PKGS" ;;
    esac
    UNLOAD="for i in 1 2 3 4 5 6 7 8 9 10; do lsmod | grep -q '^mxfs ' || break; { modprobe -r mxfs || rmmod mxfs; } 2>/dev/null && break; sleep 1; done
        lsmod | grep -q '^mxfs ' && { echo \"UNLOAD_FAILED refcnt=\$(cat /sys/module/mxfs/refcnt) mounts=\$(grep -c ' mxfs ' /proc/mounts)\"; exit 1; }; echo UNLOADED"
    on $INSTALL_S "for m in \$(awk '\$3 == \"mxfs\" {print \$2}' /proc/mounts); do timeout 30 umount \$m; done; $UNLOAD; dkms remove mxfs/$V --all >/dev/null 2>&1; $inst" > "$EV/install.log" 2>&1
    rc=$?
    [ $rc = 0 ] || { say "RESULT: FAIL install rc=$rc (124 = over ${INSTALL_S} s; install.log)"; echo "RESULT: FAIL install rc=$rc"; exit 1; }
    on 30 "modprobe mxfs; $MODID" > "$EV/modload.log" 2>&1
    is_dkms_build "$EV/modload.log" || { say "RESULT: FAIL the loaded module is not the DKMS build of $V ($(tr '\n' ' ' < "$EV/modload.log"))"; echo "RESULT: FAIL not the DKMS build"; exit 1; }
    # what the build's probe chose, from the module DKMS installed (compressed or not)
    # The module's undefined symbols are its imports.  A count of lines holding either name in the
    # file also counts string literals, and read 'both' on Debian 12 (lapq_spl1: F=1 G=2), whose
    # kernel has no filemap_splice_read (lapq_kbc1's probe list for 6.1.0-53-amd64).  DKMS needs
    # binutils, so nm is there; the count is the fallback, named on the line.
    on 30 "ko=\$(modinfo -n mxfs); case \$ko in *.xz) xz -dc \$ko ;; *.zst) zstd -dc \$ko ;; *.gz) gzip -dc \$ko ;; *) cat \$ko ;; esac > /root/spli_mxfs.ko && if command -v nm >/dev/null; then echo KO=\$ko F=\$(nm -u /root/spli_mxfs.ko | grep -c -w filemap_splice_read) G=\$(nm -u /root/spli_mxfs.ko | grep -c -w generic_file_splice_read) tool=nm; else echo KO=\$ko F=\$(grep -a -c filemap_splice_read /root/spli_mxfs.ko) G=\$(grep -a -c generic_file_splice_read /root/spli_mxfs.ko) tool=grep; fi; rm -f /root/spli_mxfs.ko" > "$EV/probe.log" 2>&1
    f=$(sed -n 's/.* F=\([0-9]*\) .*/\1/p' "$EV/probe.log" | tail -1)
    g=$(sed -n 's/.* G=\([0-9]*\).*/\1/p' "$EV/probe.log" | tail -1)
    probe=neither
    [ "${f:-0}" -gt 0 ] && [ "${g:-0}" = 0 ] && probe=set
    [ "${f:-0}" = 0 ] && [ "${g:-0}" -gt 0 ] && probe=absent
    [ "${f:-0}" -gt 0 ] && [ "${g:-0}" -gt 0 ] && probe=both
    sv=$(sed -n 's/^srcversion=//p' "$EV/modload.log")
    pv=$(sed -n 's/^param=//p' "$EV/modload.log")
    say "SPLI_INSTALL version=$V srcversion=$sv dkms=[$(sed -n 's/^dkms=//p' "$EV/modload.log")] splice_probe=$probe probe_tool=$(sed -n 's/.* tool=\([a-z]*\).*/\1/p' "$EV/probe.log") param=$pv ko=[$(sed -n 's/^KO=\([^ ]*\).*/\1/p' "$EV/probe.log")]"
    echo "RESULT: PASS install platform=$PLAT kernel=$KREL version=$V srcversion=$sv splice_probe=$probe param=$pv"
    exit 0
fi

# ---- lap <0|1>
ONCE=$ARG
# The LUN is the LUN pool's (tools/lun_pool.sh), allocated to this node alone: SCST shows LUN 0
# only to the nodes it is allocated to, so nothing else can hold the volume this lap reformats.
# The allocation logs the node in to its target (node.startup=automatic, so a power-cycle logs it
# back in), unmounts any mxfs there and unloads the module; it stays bound when this exits, and
# the next lap on the node adopts it.  Bound: the pool lock's 60 s wait + a bind's logout, login,
# module unload and WWID check, measured in seconds on the rig, 60 s + 60 s margin = 180 s.
timeout 180 tools/lun_pool.sh alloc --owner $$ --what "splice_iolock_lap $PLAT lap $ONCE" --paths 1 "$A" > "$EV/lun_alloc.txt" 2>&1 \
    || invalid "the LUN pool allocated no LUN to $A (lun_alloc.txt)"
LUN=$(sed -n 's/^POOL_LUN .* dev=\([^ ]*\).*/\1/p' "$EV/lun_alloc.txt" | tail -1)
[ -n "$LUN" ] || invalid "no POOL_LUN line in lun_alloc.txt"
# the allocation unloaded the module: load the DKMS build again and check it is that build
on 30 "modprobe mxfs; $MODID" > "$EV/modid.log" 2>&1
is_dkms_build "$EV/modid.log" || invalid "the loaded module is not the DKMS build of $V: run the install step first ($(tr '\n' ' ' < "$EV/modid.log"))"
[ "$(sed -n 's/^param=//p' "$EV/modid.log")" != - ] || invalid "the loaded module has no splice_read_iolock_once"
SV=$(sed -n 's/^srcversion=//p' "$EV/modid.log")
on 30 "for i in \$(seq 1 10); do [ -b $LUN ] && break; sleep 1; done
    [ -b $LUN ] && echo LUN_OK; mkdir -p $MNT; echo MXFS_MOUNTS=\$(grep -c ' mxfs ' /proc/mounts)" > "$EV/lun.txt" 2>&1
grep -q '^LUN_OK' "$EV/lun.txt" || invalid "the allocated LUN $LUN is not present on $A (lun.txt)"
grep -q '^MXFS_MOUNTS=0' "$EV/lun.txt" || invalid "$A still has an MXFS mount it could not take off (lun.txt)"
# REGISTER AND IGNORE EXISTING KEY, then CLEAR: a key a wedged earlier lap left on this nexus
on 30 "sg_persist --out --register-ignore --param-sark=0x4d58465352455431 $LUN >/dev/null 2>&1; sg_persist --out --clear --param-rk=0x4d58465352455431 $LUN >/dev/null 2>&1; sg_persist --in --read-keys $LUN" > "$EV/pr_clear.txt" 2>&1
grep -q "NO registered reservation keys" "$EV/pr_clear.txt" || invalid "stale PR keys remain on the LUN (pr_clear.txt)"
on 120 "mkfs.mxfs -f $LUN > /root/spli_mkfs.txt 2>&1; echo MKFS_RC=\$?" > "$EV/mkfs.txt" 2>&1
grep -q '^MKFS_RC=0' "$EV/mkfs.txt" || invalid "mkfs.mxfs failed (mkfs.txt)"
on 60 "mount -t mxfs $LUN $MNT; echo MOUNT_RC=\$?; grep -c ' $MNT mxfs ' /proc/mounts | sed 's/^/MOUNTED=/'" > "$EV/mount.txt" 2>&1
grep -q '^MOUNT_RC=0' "$EV/mount.txt" && grep -q '^MOUNTED=1' "$EV/mount.txt" || invalid "the mount on $A failed (mount.txt)"
if [ "$ONCE" = default ]; then
    # nothing written: the module's own default, read back and carried as once=
    on 10 "echo SW=\$(cat /sys/module/mxfs/parameters/splice_read_iolock_once)" > "$EV/switch.txt" 2>&1
    ONCE=$(sed -n 's/^SW=\([0-9]*\).*/\1/p' "$EV/switch.txt" | tail -1)
    [ -n "$ONCE" ] || invalid "splice_read_iolock_once unreadable (switch.txt)"
    echo "  splice_read_iolock_once left at the module's default: $ONCE"
else
    on 10 "echo $ONCE > /sys/module/mxfs/parameters/splice_read_iolock_once; echo SW=\$(cat /sys/module/mxfs/parameters/splice_read_iolock_once)" > "$EV/switch.txt" 2>&1
    [ "$(sed -n 's/^SW=\([0-9]*\).*/\1/p' "$EV/switch.txt" | tail -1)" = "$ONCE" ] || invalid "splice_read_iolock_once read back $(sed -n 's/^SW=//p' "$EV/switch.txt"), not $ONCE"
fi
if [ -n "${RECHECK+x}" ]; then
    on 10 "echo $RECHECK > /sys/module/mxfs/parameters/withdraw_read_recheck; echo RC=\$(cat /sys/module/mxfs/parameters/withdraw_read_recheck)" > "$EV/recheck.txt" 2>&1
    [ "$(sed -n 's/^RC=\([0-9]*\).*/\1/p' "$EV/recheck.txt" | tail -1)" = "$RECHECK" ] || invalid "withdraw_read_recheck read back $(sed -n 's/^RC=//p' "$EV/recheck.txt"), not $RECHECK"
fi
# which way the splices go: the module's two counters, before and after the reproducer
spl_cnt() {
    on 10 "echo SPLC \$(cat /sys/module/mxfs/parameters/splice_wrapper_lock_n 2>/dev/null || echo -) \$(cat /sys/module/mxfs/parameters/splice_read_iter_n 2>/dev/null || echo -) \$(cat /sys/module/mxfs/parameters/withdraw_read_recheck 2>/dev/null || echo -)" | sed -n 's/^SPLC //p' | tail -1
}
spl_d() {  # <before> <after>: their difference, '-' when either is not a number
    case "$1$2" in *[!0-9]*|'') echo - ;; *) echo $(( $2 - $1 )) ;; esac
}
read -r wl0 ri0 rc_now <<< "$(spl_cnt)"
MARK="SPLI-$stamp-$$"
timeout 60 "$SSH" "$H" SCP "$HERE/tests/splice_iolock_repro.py" /root/splice_iolock_repro.py > /dev/null 2>&1 || invalid "copying the reproducer to $A"
on 15 "echo $MARK > /dev/kmsg; mkdir -p $MNT/spl; rm -f /root/splr.out; setsid nohup python3 /root/splice_iolock_repro.py $MNT/spl $SPLR_SECONDS $SPLICERS $WRITERS $SPLR_STALL_S > /root/splr.out 2>&1 < /dev/null & echo STARTED" > "$EV/repro_start.txt" 2>&1
grep -q '^STARTED' "$EV/repro_start.txt" || invalid "the reproducer did not start on $A"
done_line=""
t0=$SECONDS
while [ $((SECONDS - t0)) -lt $((SPLR_SECONDS + 30)) ]; do
    sleep 5
    on 15 "cat /root/splr.out" > "$EV/splr.out" 2>&1
    done_line=$(grep '^SPLR_DONE' "$EV/splr.out" | tail -1)
    [ -n "$done_line" ] && break
done
[ -n "$done_line" ] || invalid "the reproducer reported no SPLR_DONE within $((SPLR_SECONDS + 30)) s (splr.out)"
verdict=$(sed -n 's/.* verdict=\([A-Z]*\).*/\1/p' <<<"$done_line")
field() { sed -n "s/.* $1=\\([^ ]*\\).*/\\1/p" <<<"$done_line"; }
read -r wl1 ri1 _ <<< "$(spl_cnt)"
wl_d=$(spl_d "${wl0:-}" "${wl1:-}"); ri_d=$(spl_d "${ri0:-}" "${ri1:-}")
hang=$(grep '^SPLR_HANG' "$EV/splr.out" | tail -1)
hw=$(sed -n 's/.* worker=\([^ ]*\).*/\1/p' <<<"$hang")
stuck=$(grep '^SPLR_TASK' "$EV/splr.out" | grep ' state=D ' | sed -n 's/^SPLR_TASK worker=\([^ ]*\) .*stack=\[\([^];]*;[^];]*;[^];]*\).*/\1:\2/p' | paste -sd ' ' -)
on 20 "dmesg --time-format=iso | sed -n '/$MARK/,\$p'" > "$EV/klog.txt" 2>&1
cycled=0
if [ "$verdict" = HANG ]; then
    # its wedged tasks hold the inode's lock for good and ignore SIGKILL: a clean boot for the next lap
    tools/node_power.sh destroy "$A" > "$EV/cycle.txt" 2>&1
    sleep 2
    tools/node_power.sh start "$A" >> "$EV/cycle.txt" 2>&1
    if wait_boot; then cycled=1; else cycled=failed; fi
else
    on 40 "timeout 35 umount $MNT; echo UMOUNT_RC=\$?" > "$EV/umount.txt" 2>&1
fi
say "SPLI_LAP once=$ONCE recheck=${rc_now:--} wrapper_delta=$wl_d read_iter_delta=$ri_d verdict=${verdict:--} elapsed_s=$(field elapsed_s) splice_calls=$(field splice_calls) write_calls=$(field write_calls) errors=$(field errors) hang_worker=${hw:--} stuck=[${stuck:--}] kernel=$KREL srcversion=$SV cycled=$cycled evidence=$EV"
case "$verdict" in
    CLEAN) echo "RESULT: CLEAN once=$ONCE recheck=${rc_now:--} wrapper_delta=$wl_d read_iter_delta=$ri_d no worker stopped for ${SPLR_STALL_S} s in ${SPLR_SECONDS} s (splice_calls=$(field splice_calls) write_calls=$(field write_calls))"; exit 0 ;;
    HANG)  echo "RESULT: HANG once=$ONCE recheck=${rc_now:--} wrapper_delta=$wl_d read_iter_delta=$ri_d worker ${hw:--} stopped (stuck in D: ${stuck:--}); node power-cycled=$cycled"; exit 0 ;;
    *)     echo "RESULT: ERROR once=$ONCE the reproducer ended ${verdict:-without a verdict} (splr.out)"; exit 1 ;;
esac
