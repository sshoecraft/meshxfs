#!/bin/bash
# node_setup.sh <ior-tarball> <sha256-file> — install the comparison-benchmark
# software on one lab node (run as root on the node). Idempotent.
# Kernel must not change; every cluster service is left disabled and stopped.
set -u
TARBALL=${1:?ior tarball}
SHAFILE=${2:?sha256 file}
POLICY=/usr/sbin/policy-rc.d
fail=0

echo "KERNEL_BEFORE=$(uname -r)"
KB=$(uname -r)
MXB=$(sha256sum /root/mxfs.ko.prep 2>&1)
echo "MXFS_PREP_BEFORE=$MXB"

printf '#!/bin/sh\nexit 101\n' > $POLICY && chmod 755 $POLICY
cleanup() { rm -f /usr/sbin/policy-rc.d; }
trap cleanup EXIT

export DEBIAN_FRONTEND=noninteractive
# test5..32 have a 6 GiB root: finish any install a full disk interrupted and
# drop the package cache before adding anything.
apt-get clean
dpkg --configure -a 2>&1 | tail -2
apt-get update >/dev/null 2>&1 || { echo "APT_UPDATE_FAILED"; apt-get update 2>&1 | tail -5; }

# No recommends: fence-agents alone recommends ~1 GiB (cloud SDKs, mesa, llvm)
# that fence_scsi does not use, and it does not fit a 6 GiB root.
inst() {
    echo "== apt-get install $*"
    apt-get install -y --no-upgrade --no-install-recommends "$@" 2>&1 | tail -4
    echo "rc=${PIPESTATUS[0]}"
}
inst fio
# fence_scsi is in fence-agents-base; the fence-agents metapackage also depends
# on fence-agents-extra, which brings ~1.3 GiB of cloud SDKs.
inst gfs2-utils dlm-controld corosync fence-agents-base
inst ocfs2-tools zstd
inst openmpi-bin libopenmpi-dev build-essential autoconf automake pkg-config
inst mosquitto-clients sysstat

need=0
for m in gfs2 ocfs2 ocfs2_stack_user dlm; do modinfo -n $m >/dev/null 2>&1 || need=1; done
if [ $need = 1 ]; then
    echo "modules missing from base package: installing linux-modules-extra-$KB"
    inst "linux-modules-extra-$KB"
else
    echo "gfs2/ocfs2/ocfs2_stack_user/dlm present in base modules; linux-modules-extra not needed"
fi

echo "== ior build"
if [ -x /usr/local/bin/ior ] && [ -x /usr/local/bin/mdtest ] && grep -aq 'IOR-4.0.0' /usr/local/bin/ior; then
    echo "ior already installed"
else
    ( cd /root && echo "$(cut -d' ' -f1 "$SHAFILE")  $TARBALL" | sha256sum -c - ) || { echo "SHA_MISMATCH"; exit 1; }
    mkdir -p /root/ior-build
    tar xzf "$TARBALL" -C /root/ior-build --strip-components=1 || exit 1
    ( cd /root/ior-build && ./configure --prefix=/usr/local >/root/ior-configure.log 2>&1 && make -j2 >/root/ior-make.log 2>&1 && make install >/root/ior-install.log 2>&1 ) \
        && { rm -rf /root/ior-build; echo "ior build ok"; } || { echo "IOR_BUILD_FAILED"; tail -15 /root/ior-configure.log /root/ior-make.log; fail=1; }
fi
for t in ior mdtest; do
    /usr/local/bin/$t --help 2>&1 | head -1; echo "$t --help rc=${PIPESTATUS[0]} (usage exit; ior/mdtest return 1 for --help)"
done
echo "IOR_VERSION=$(grep -a -o -E 'IOR-[0-9][0-9.a-z]*' /usr/local/bin/ior | sort -u | tr '\n' ' ')"
echo "MDTEST_VERSION=$(grep -a -o -E 'IOR-[0-9][0-9.a-z]*' /usr/local/bin/mdtest | sort -u | tr '\n' ' ')"

echo "== services"
# One unit per call: systemctl aborts the whole list on one unit that does not
# exist, and leaves the rest enabled.
# A Proxmox node's corosync is its cluster's: it is never stopped or disabled.
UNITS="corosync dlm o2cb ocfs2"
[ -d /etc/pve ] && UNITS="dlm o2cb ocfs2"
for s in $UNITS; do systemctl disable --now "$s" 2>/dev/null; done
for s in $UNITS; do
    echo "$s enabled=$(systemctl is-enabled $s 2>&1 | tail -1) active=$(systemctl is-active $s 2>&1 | tail -1)"
done

echo "== modules"
modprobe gfs2 && modprobe ocfs2 && modprobe ocfs2_stack_user && modprobe dlm; echo "modprobe rc=$?"
lsmod | grep -E "gfs2|ocfs2|dlm"
modprobe -r ocfs2_stack_user ocfs2 gfs2 dlm; echo "modprobe -r rc=$?"
echo "after unload: [$(lsmod | grep -E 'gfs2|ocfs2|dlm')]"

echo "MXFS_PREP_AFTER=$(sha256sum /root/mxfs.ko.prep 2>&1)"
echo "KERNEL_AFTER=$(uname -r)"
echo "INSTALLED_KERNEL_PKGS=$(dpkg -l 'linux-image-*' 2>/dev/null | awk '/^ii/{print $2"="$3}' | tr '\n' ' ')"
[ "$(uname -r)" = "$KB" ] || { echo "KERNEL_CHANGED"; fail=1; }
exit $fail
