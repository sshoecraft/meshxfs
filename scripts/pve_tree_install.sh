#!/bin/bash
# pve_tree_install.sh — build and install this working tree on Proxmox VE hosts
# that have no MXFS yet, the way a user does from a clone (`make && make
# install`), and load the module: what a shared-LUN (SAN) cluster needs before
# scripts/pve_mxfs_san_disk.sh can format and mount it.  No DRBD, no units:
# the DRBD pair is set up by scripts/pve_pair_from_guide.sh instead, and an
# installed pair is updated by scripts/pve_pair_update.sh.
#
# Packs the sources `make install` reads (no build products, as
# pve_pair_from_guide.sh FROM_TREE=1 does), copies the pack to every host,
# installs the build dependencies, builds and installs on every host at once,
# then `modprobe mxfs` and reads back the loaded version and srcversion, which
# must be the same on every host.
#
# Usage: scripts/pve_tree_install.sh
# Env:   PVE_HOSTS     "<addr> ..." (else the pool nodes of a lap queue, MXFS_NODE_LIST)
#        HEADERS_PKG   the kernel headers package before -<release> (default
#                      proxmox-headers; linux-headers on a Debian or Ubuntu node)
#        BUILD_BUDGET  seconds for one host's apt + build + install (default
#                      900: the nested pair's install of the same tree with the
#                      same packages, measured under 7 min, about twice that)
#        REMOVE_PACKAGED  1 = a host that already carries a packaged MXFS (the
#                      mxfs .deb, purged with its configuration, the rpm, or a
#                      DKMS registration left without either) has it removed
#                      first, each removal printed as a REMOVED_PACKAGED line;
#                      0 (default) leaves it, and `make install` then refuses
#                      the host (packaging/install_source.sh).  For lab platform
#                      VMs a release round installed a package on (lapq_wtp2:
#                      both Ubuntu 26.04 nodes refused), never a user's host.
# Evidence: /mxfs/evidence/pve_tree_install/<UTC stamp>/ (each host's log)
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SSHP="$REPO/tools/mxfs_sshpass.sh"
# the hosts named in PVE_HOSTS, else the VMs a lap queue took from the pool ('#@pool <n> <role>',
# MXFS_NODE_LIST), each by its address from the lab file
if [ -z "${PVE_HOSTS:-}" ] && [ -n "${MXFS_NODE_LIST:-}" ]; then
    for v in ${MXFS_NODE_LIST//,/ }; do
        a=$("$REPO/tools/mxfs_lab.sh" addr "$v") && [ -n "$a" ] || { echo "no address for pool node $v" >&2; exit 2; }
        PVE_HOSTS="${PVE_HOSTS:+$PVE_HOSTS }$a"
    done
fi
read -r -a HOSTS <<<"${PVE_HOSTS:?PVE_HOSTS must name the hosts, or run it from a lap queue with a '#@pool' line}"
BUILD_BUDGET=${BUILD_BUDGET:-900}
# the kernel headers' package, before -<running kernel release>: Proxmox VE's own by default;
# HEADERS_PKG=linux-headers installs the same tree on a Debian or Ubuntu platform node
HEADERS_PKG=${HEADERS_PKG:-proxmox-headers}
case $HEADERS_PKG in ''|*[!a-z0-9.+-]*) echo "HEADERS_PKG is a package name prefix: [$HEADERS_PKG]" >&2; exit 2 ;; esac
REMOVE_PACKAGED=${REMOVE_PACKAGED:-0}
case $REMOVE_PACKAGED in 0|1) ;; *) echo "REMOVE_PACKAGED is 0 or 1: [$REMOVE_PACKAGED]" >&2; exit 2 ;; esac
EVID="/mxfs/evidence/pve_tree_install/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$EVID" || exit 1
say() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$EVID/log"; }
die() { say "FAIL: $*"; exit 1; }

tar -C "$REPO" -czf "$EVID/mxfs-tree.tar.gz" \
    --exclude='*.o' --exclude='*.ko' --exclude='*.mod' --exclude='*.mod.c' \
    --exclude='.*.cmd' --exclude='*.a' --exclude='modules.order' \
    --exclude='Module.symvers' --exclude='.tmp_versions' --exclude='__pycache__' \
    --exclude='tools/mkfs_mxfs' --exclude='tools/chk_mxfs' \
    --exclude='tools/resize_mxfs' --exclude='tools/mxfs_admin' \
    --exclude='tools/fua_verify' \
    Kbuild Makefile VERSION compat include xfs dlm pal mxfs_clayer packaging \
    tools docs/drbd-setup.md docs/man \
    || die "could not pack the working tree"
say "packed $(cat "$REPO/VERSION") ($(du -h "$EVID/mxfs-tree.tar.gz" | cut -f1)) for ${HOSTS[*]}"
for h in "${HOSTS[@]}"; do
    timeout 120 "$SSHP" "$h" SCP "$EVID/mxfs-tree.tar.gz" /root/mxfs-tree.tar.gz </dev/null >/dev/null 2>&1 \
        || die "$h: could not copy the pack"
done

INSTALL="set -o pipefail
    export DEBIAN_FRONTEND=noninteractive
    apt-get install -y git build-essential $HEADERS_PKG-\$(uname -r) open-iscsi sg3-utils > /root/mxfs-apt.log 2>&1 || { echo APT_FAIL; tail -3 /root/mxfs-apt.log; exit 1; }
    rm -rf /root/mxfs-tree && mkdir /root/mxfs-tree && tar -xzf /root/mxfs-tree.tar.gz -C /root/mxfs-tree && cd /root/mxfs-tree || exit 1
    # REMOVE_PACKAGED=1: a packaged MXFS goes before the install that would
    # refuse it.  The .deb is purged, so its /etc/modprobe.d/mxfs.conf does not
    # stay behind to set the tree's module parameters (a source install keeps
    # an existing one).  Never with a mounted MXFS.
    if [ $REMOVE_PACKAGED = 1 ]; then
        grep -q ' mxfs ' /proc/mounts && { echo STILL_MOUNTED; exit 1; }
        if command -v dpkg-query >/dev/null 2>&1 && dpkg-query -W -f='\${Status}' mxfs 2>/dev/null | grep -q 'install ok installed'; then
            echo REMOVED_PACKAGED deb mxfs \$(dpkg-query -W -f='\${Version}' mxfs)
            apt-get purge -y mxfs > /root/mxfs-remove.log 2>&1 || { echo REMOVE_FAIL; tail -3 /root/mxfs-remove.log; exit 1; }
        elif command -v rpm >/dev/null 2>&1 && rpm -q mxfs >/dev/null 2>&1; then
            echo REMOVED_PACKAGED rpm \$(rpm -q mxfs)
            dnf remove -y mxfs > /root/mxfs-remove.log 2>&1 || { echo REMOVE_FAIL; tail -3 /root/mxfs-remove.log; exit 1; }
        fi
        if command -v dkms >/dev/null 2>&1 && [ -n \"\$(dkms status mxfs 2>/dev/null)\" ]; then
            echo REMOVED_PACKAGED dkms \$(dkms status mxfs | head -1)
            dkms remove \"\$(dkms status mxfs | head -1 | cut -d, -f1)\" --all > /root/mxfs-dkms-remove.log 2>&1 || { echo REMOVE_FAIL; tail -3 /root/mxfs-dkms-remove.log; exit 1; }
        fi
    fi
    # on a failure the compiler's own error lines come back with the tail:
    # make's last lines name only the Makefile that gave up, and the full
    # log stays on the host, which may be powered off before anyone reads it
    make > /root/mxfs-make.log 2>&1 && make install >> /root/mxfs-make.log 2>&1 || { echo MAKE_FAIL; grep -a -m 20 -E ': (fatal )?error:' /root/mxfs-make.log; tail -5 /root/mxfs-make.log; exit 1; }
    # the compiler's warnings on this host's kernel, each with its function:
    # a Proxmox kernel's gcc can warn where the rig's does not (gcc 14's
    # 1024-byte frame limit on 6.17), and nothing else reads this log
    echo WARNINGS \$(grep -c 'warning:' /root/mxfs-make.log)
    grep -a -E 'In function|warning:' /root/mxfs-make.log | head -60 | sed 's/^/WARNING /'
    # a module already loaded from an earlier install stays loaded through
    # modprobe: unload it first, which only an unmounted host allows
    if [ -d /sys/module/mxfs ]; then
        grep -q ' mxfs ' /proc/mounts && { echo STILL_MOUNTED; exit 1; }
        rmmod mxfs || { echo RMMOD_FAIL; exit 1; }
    fi
    modprobe mxfs || { echo MODPROBE_FAIL; exit 1; }
    echo INSTALLED version=\$(cat /sys/module/mxfs/version) srcversion=\$(cat /sys/module/mxfs/srcversion) tools=\$(ls /usr/sbin | grep -c mxfs)"
for h in "${HOSTS[@]}"; do
    ( timeout "$BUILD_BUDGET" "$SSHP" "$h" "$INSTALL" </dev/null 2>&1 | grep -av '^Warning:' > "$EVID/host-$h.log"
      echo "${PIPESTATUS[0]}" > "$EVID/host-$h.rc" ) &
done
wait
want=""; bad=""
for h in "${HOSTS[@]}"; do
    line=$(grep -a '^INSTALLED' "$EVID/host-$h.log" | tail -1)
    say "$h rc=$(cat "$EVID/host-$h.rc"): ${line:-$(tail -2 "$EVID/host-$h.log" | tr '\n' ' ')}"
    grep -a '^REMOVED_PACKAGED' "$EVID/host-$h.log" | sed "s/^/    $h /" | tee -a "$EVID/log"
    nw=$(sed -n 's/^WARNINGS //p' "$EVID/host-$h.log" | tail -1)
    [ -n "$nw" ] && say "$h compiler warnings: $nw"
    grep -a '^WARNING ' "$EVID/host-$h.log" | sed 's/^WARNING /    /' | tee -a "$EVID/log"
    [ -n "$line" ] || { bad+=" $h"; continue; }
    sv=$(sed -n 's/.*srcversion=\([^ ]*\).*/\1/p' <<<"$line")
    [ -z "$want" ] && want=$sv
    [ "$sv" = "$want" ] || bad+=" $h(srcversion $sv)"
done
[ -z "$bad" ] || die "not installed alike on:$bad"
say "PVE_TREE_INSTALL_OK $(cat "$REPO/VERSION") srcversion=$want on ${HOSTS[*]}"
