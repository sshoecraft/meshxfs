#!/usr/bin/python3 -I
"""mxfs-drbd-fence-self: the DRBD pair's built-in fence authority.

The default for an MXFS DRBD pair when /etc/mxfs/drbd-fence.conf names no
node fence (or does not exist): two hosts, no IPMI/PDU, no third vote.  The
design and the consult behind it are in
docs/rulings/drbd-two-node-self-exclusion.md; in short:

  * ONE fixed tie-break decides every uncoordinated split: participant 0, the
    endpoint with the lower DRBD IPv4 address (the same rule the module uses
    for its compare-and-swap enrollment, and corosync's auto_tie_breaker /
    OCFS2's even-split rule).  It never mixes in a second rule, so the two
    sides can never both win.
  * The WINNER, inside DRBD's fence-peer handler and before DRBD resumes I/O:
    isolates the peer from this host (nftables drops the DRBD port and the
    MXFS ports to and from the peer's address), writes a durable inhibit and
    an EXCLUDED receipt, exits 7, and then takes DRBD StandAlone.  The module
    certifies the peer's slice for replay (fence kind 26) only once the
    witness sees all of it.  The inhibit survives reboot: `guard` re-applies
    the isolation at boot, before DRBD comes up.
  * The LOSER exits 1: DRBD keeps its I/O frozen, so nothing it does reaches
    a disk.  It says why in the kernel log and restarts the host so it can
    rejoin cleanly, whatever is on the device (with loser_restart=mxfs in the
    config, only when MXFS is on it).  After that restart nothing promotes or
    mounts it until it is Connected and resynced.
  * RELEASE happens only on positive evidence, never on elapsed time: over
    the root ssh trust a Proxmox cluster already has, the peer must report no
    live MXFS superblock (no mount, module refcount 0) and DRBD not Primary.
    That evidence only ever lets the excluded peer back in to resync; it
    never makes participant 1 a winner.  A peer that looks idle is a
    snapshot, not a promise: its own handler may already be running.
  * When participant 0 is the one that died, participant 1 cannot tell that
    from a cut link.  It does not take over; it logs that a two-node pair
    without a third vote or a node fence cannot recover automatically.  A
    planned restart of participant 0 is a graceful DRBD disconnect, for which
    DRBD runs no handler, so participant 1 simply carries on.
  * Participant 0, restarting while participant 1 is still away, keeps its
    standing from DRBD's own record, released or not: attaching
    UpToDate/Outdated, it holds the newest replica, so when the peer does not
    connect within ALONE_GRACE_S `boot` excludes it again and mounts alone.
    Participant 1 never takes the pair alone, at boot or on a lost link.
  * DRBD also runs the handler to promote a disconnected Secondary.  A node
    that was Secondary when the link failed cannot know what its peer did
    since, so a promotion is granted only under this node's own standing
    exclusion of the peer, never on the tie-break.
  * authority=quorum in the config (docs/quorum-takeover.md): corosync's vote
    with a QDevice decides a lost link instead of the tie-break.  The node
    quorate without its peer wins, whichever participant it is; a node that
    is not quorate loses; only a peer that stays in the quorate membership
    (the replication link alone failed) leaves it to the tie-break.  Under
    the vote nobody takes the pair alone on DRBD's Outdated record at boot,
    and either participant may hold an exclusion it won.

Subcommands:
  fence-peer                      DRBD's handler action (DRBD_RESOURCE,
                                  DRBD_PEER_ADDRESS in the environment)
  fence <target> <requester>      the authority verb (startup fencing): refused
  status <target> [<resource>]    STATE <target> excluded|unfenced|... inhibit=<ep>|none
                                  (of that resource's exclusion, when named)
  release <target> <ep> <req>     release now if the evidence holds
  guard                           daemon: keep isolation in place, release on evidence,
                                  rejoin a mount that has shut down
  boot <resource> <mountpoint>    bring the resource up and mount it when safe
  stop <resource> <mountpoint>    unmount, step down and take the resource down
  rejoin <resource>               bring a shut-down MXFS mount back: stop what
                                  holds it, unmount it, restart its unit
"""

import json
import os
import re
import secrets
import shutil
import socket
import subprocess
import sys
import time
import xml.etree.ElementTree as ET

STATE_DIR = "/var/lib/mxfs"
RECORD_FMT = os.path.join(STATE_DIR, "drbd-fence.%s")      # shared with the handler
INHIBIT_FMT = os.path.join(STATE_DIR, "drbd-inhibit.%s.json")
# What `boot` is doing, one line "<state> pid=<pid> boot=<boot id>", read by
# the peer's `boot` over ssh.  /run is emptied at every boot, so the file never
# describes an earlier one.
BOOT_STATE_FMT = "/run/mxfs/drbd-boot.%s"
# A refused mount is retried after stepping down, so the peer can recover
# first; the backoff doubles from the first value up to the second, and the
# attempts stop after the third.
MOUNT_RETRY_FIRST_S = 15
MOUNT_RETRY_MAX_S = 120
MOUNT_ATTEMPTS = 6
# One mount attempt.  The module bounds each of its own waits and says why it
# refused: after both nodes crashed, the bootstrap scan waits out the dead
# heartbeat window (62 s), the DRBD startup fence waits at most 120 s more, and
# then the old incarnations' journals are replayed (13 s on the rig).  A bound
# below that sum kills a mount just before the module would have refused it:
# measured on the rig at 180 s, killed 3 s short of the module's own refusal.
MOUNT_TIMEOUT_S = 300
# Participant 1 starts without participant 0 only once participant 0's boot
# program has been seen not running for this long: systemd starts it within
# seconds of the boot, and DRBD may be Connected before it starts.
NOT_STARTING_GRACE_S = 30
# A node whose DRBD record holds its peer Outdated (it attaches
# UpToDate/Outdated) has the newest replica, and DRBD will not promote the
# peer until it has resynced from it.  At boot the peer gets this long to
# connect -- connected, the pair takes its ordinary path -- and then this node
# excludes it as the fence-peer winner does and mounts alone.  DRBD's own
# init script waits the same way (outdated-wfc-timeout).
ALONE_GRACE_S = 30
# How long a connected node stays Secondary, before it promotes, while its
# mounted peer still owes the recovery of this node's previous incarnation
# (Boot.wait_peer_recovered).  The peer proves that incarnation ended at its
# next fence retry (at most ~6 s apart) and then replays its journal slice: up
# to 162 s measured on the physical pair for both journals after a pair outage.
# Past this the mount goes ahead and the module decides.
PEER_RECOVERY_WAIT_S = 180
# DRBD 8.4 connection states with no peer attached.
DISCONNECTED = ("StandAlone", "Disconnecting", "Unconnected", "Timeout", "BrokenPipe",
                "NetworkFailure", "ProtocolError", "TearDown", "WFConnection")
NFT_TABLE_FMT = "mxfs_fence_%s"
# MXFS's ports: 7600/tcp carries the network lock manager, 7601-7603/udp
# discovery, lock hints and heartbeat (README "firewall-cmd" line).
MXFS_TCP_PORTS = "7600"
MXFS_UDP_PORTS = "7601-7603"
RESTART_DELAY_S = 10
# The longest the winner waits for its own `drbdadm resume-io` before it
# answers DRBD anyway (resume_frozen_io).  The command is one state change on
# a device whose I/O is frozen: milliseconds.
RESUME_IO_WAIT_S = 10
GUARD_INTERVAL_S = 5
# A shut-down MXFS mount never serves again: its authority lease expired, a
# heartbeat detector or a peer fenced it, or it was forced down for another
# cause, and every access to it fails with EIO.  The module says so per mount
# in SHUTDOWN_ATTR_FMT.  `guard` sees it and starts `rejoin`, which brings the
# mount back the way a restart of the host would, without restarting the
# host: it stops the guests holding the mount, unmounts it, and restarts the
# resource's unit, whose boot program mounts it again once DRBD and the peer
# allow; the on-boot guests then start.  At most REJOIN_MAX rejoins in
# REJOIN_WINDOW_S (a mount that keeps shutting down is left down and says
# so).  An unmount still refused after REJOIN_UMOUNT_TRIES rounds, or that
# does not finish within REJOIN_UMOUNT_S, restarts the host: nothing else is
# left that can release the old mount.
SHUTDOWN_ATTR_FMT = "/sys/fs/mxfs/%s/shutdown"
REJOIN_RECORD_FMT = os.path.join(STATE_DIR, "drbd-rejoin.%s")
REJOIN_UNIT_FMT = "mxfs-drbd-rejoin-%s"
REJOIN_MAX = 3
REJOIN_WINDOW_S = 3600
REJOIN_UMOUNT_S = 170
REJOIN_UMOUNT_TRIES = 3
# A holder killed by the rejoin exits once its operation in flight returns,
# and on a shut-down mount every one fails at once.  Each round waits this
# long for the holders to be gone before it unmounts; one still there makes
# the unmount refuse, and the next round kills it again.
REJOIN_HOLDER_EXIT_S = 30
# With rejoin_unmount_all=1 (see rejoin_unmount_all()), how long the rejoin
# waits, once every mount of the device in this namespace is gone, for mounts
# in other namespaces (a Proxmox container's mount point is one) to let the
# shut-down filesystem go before it takes its last resort, a host restart.
REJOIN_HOLD_WAIT_S = 600
# A clean stop whose umount is refused busy tries again once a second for this
# long, inside its 170 s bound: on a Proxmox host a content scan of the storage
# or a shell can hold the mountpoint for a moment.  Measured on the physical
# pair (0.90.111): one stop in 32 failed on a single busy umount 2.1 s in, the
# unit failed with DRBD Primary under the mount, and nothing said who held it.
# Each refusal names the holders; a refusal with no holder in /proc is a
# reference inside the kernel, not a process, and is said to be one.
STOP_BUSY_RETRY_S = 30
UMOUNT_BUSY_RC = 32
QEMU_PID_DIR = "/var/run/qemu-server"
# Tells the MXFS mount on a resource that its peer is excluded: the module
# then asks its own witness at once instead of declaring the death after its
# lock link's timeout and grace.  A cue, never evidence -- the module judges
# the exclusion itself.  Without the module (or an older one) it does nothing.
EXCLUSION_NOTICE = ("m=$(drbdadm sh-minor %s 2>/dev/null) && "
                    "[ -w /proc/fs/mxfs/drbd_excluded ] && "
                    "echo \"$m\" > /proc/fs/mxfs/drbd_excluded")
FENCE_CONF = "/etc/mxfs/drbd-fence.conf"
# The resource's unit configuration (packaging/mxfs-drbd@.service's
# EnvironmentFile): MOUNTPOINT= is where the unit's boot program mounts the
# resource's device.
UNIT_CONF_FMT = "/etc/mxfs/drbd-%s.conf"
# Pacemaker's configuration on disk, read when its daemons are not running yet
# (this unit starts before or beside pacemaker.service at boot).
PCMK_CIB = "/var/lib/pacemaker/cib/cib.xml"
# authority=quorum (docs/quorum-takeover.md): corosync's votequorum with a
# QDevice decides a lost link instead of the fixed tie-break.  Asked through
# the quorum reporter's one-shot `vote` report.
QUORUMD = "/usr/sbin/mxfs_quorumd"
QUORUM_POLL_S = 0.5
# A verdict counts once it has held this long, so one report taken in the
# middle of a membership change decides nothing.
QUORUM_STABLE_S = 2.0
# How long the peer must stay in this node's quorate membership after the
# link loss before the fixed tie-break decides (the replication link failed,
# corosync's did not).  A node keeps a membership its peer has already left
# for at most D_inq; this is the takeover bound the shared attachment uses
# for the same quantity (quorum_takeover_ms), well past the D_inq measured.
QUORUM_SETTLE_S = 45
# With no stable verdict by then (reports flapping), this node loses.
QUORUM_GIVE_UP_S = QUORUM_SETTLE_S + 30


def log(msg, crit=False):
    """To the journal and the kernel log, so a frozen node says why."""
    line = "mxfs-drbd-fence-self: " + msg
    try:
        subprocess.run(["logger", "-p", "daemon.crit" if crit else "daemon.notice",
                        "-t", "mxfs-drbd-fence", msg], timeout=5,
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL)
    except (OSError, subprocess.SubprocessError):
        pass
    try:
        with open("/dev/kmsg", "w") as k:
            k.write(("<2>" if crit else "<5>") + line + "\n")
    except OSError:
        pass
    print(line, file=sys.stderr)


def run(argv, timeout=15, check=False):
    p = subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, timeout=timeout)
    if check and p.returncode != 0:
        raise RuntimeError("%s rc=%d %s" % (" ".join(argv), p.returncode,
                                            p.stderr.decode(errors="replace").strip()))
    return p.returncode, p.stdout.decode(errors="replace")


def durable_write(path, text):
    """Write, fsync the file and its directory: the inhibit and the receipt are
    evidence only once they survive a crash.  /var/lib is on the root
    filesystem, never on the MXFS volume being recovered."""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as fh:
        fh.write(text)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, path)
    dfd = os.open(os.path.dirname(path), os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def append_record(res, line):
    path = RECORD_FMT % res
    os.makedirs(STATE_DIR, exist_ok=True)
    with open(path, "a") as fh:
        fh.write(line + "\n")
        fh.flush()
        os.fsync(fh.fileno())
    dfd = os.open(STATE_DIR, os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def boot_id():
    try:
        with open("/proc/sys/kernel/random/boot_id") as fh:
            return fh.read().strip()
    except OSError:
        return "?"


def record_line(res, peer_addr, peer, result, detail):
    return "%.9f res=%s peer_addr=%s peer=%s result=%s boot_id=%s %s" % (
        time.time(), res, peer_addr or "?", peer, result, boot_id(), detail)


# ---------------------------------------------------------------- DRBD facts

def drbd_endpoints(res):
    """(local_host, local_addr, local_port, peer_host, peer_addr, peer_port)
    from `drbdadm dump`, or None when the resource is not exactly two IPv4
    endpoints with this host as one of them."""
    rc, out = run(["drbdadm", "dump", res], timeout=10)
    if rc != 0:
        return None
    me = socket.gethostname()
    hosts = []
    for m in re.finditer(r"\bon\s+(\S+)\s*\{(.*?)\n\s*\}", out, re.S):
        a = re.search(r"address\s+(?:ipv4\s+)?([0-9.]+):(\d+);", m.group(2))
        if a:
            hosts.append((m.group(1), a.group(1), int(a.group(2))))
    if len(hosts) != 2:
        return None
    mine = [h for h in hosts if h[0] == me]
    other = [h for h in hosts if h[0] != me]
    if len(mine) != 1 or len(other) != 1:
        return None
    return mine[0] + other[0]


def ipv4(s):
    parts = s.split(".")
    if len(parts) != 4 or not all(p.isdigit() and 0 <= int(p) <= 255 for p in parts):
        return None
    v = 0
    for p in parts:
        v = (v << 8) | int(p)
    return v


def participant_index(local_addr, peer_addr):
    a, b = ipv4(local_addr), ipv4(peer_addr)
    if a is None or b is None or a == b:
        return None
    return 0 if a < b else 1


def cstate(res):
    rc, out = run(["drbdadm", "cstate", res], timeout=10)
    return out.strip() if rc == 0 else ""


def role(res):
    rc, out = run(["drbdadm", "role", res], timeout=10)
    return out.strip() if rc == 0 else ""


def dstate(res):
    """'<this node's disk>/<the peer's disk>', e.g. UpToDate/Outdated."""
    rc, out = run(["drbdadm", "dstate", res], timeout=10)
    return out.strip() if rc == 0 else ""


def drbd_device(res):
    rc, out = run(["drbdadm", "sh-dev", res], timeout=10)
    return out.strip().splitlines()[0] if rc == 0 and out.strip() else ""


def mxfs_mounted_on(dev):
    try:
        real = os.path.realpath(dev) if dev else ""
        with open("/proc/mounts") as fh:
            for line in fh:
                f = line.split()
                if len(f) >= 3 and f[2] == "mxfs" and (f[0] == dev or os.path.realpath(f[0]) == real):
                    return f[1]
    except OSError:
        pass
    return None


def unit_mountpoint(res):
    """Where the resource's unit mounts its device: MOUNTPOINT= in its
    configuration (UNIT_CONF_FMT), or None when it names none."""
    try:
        with open(UNIT_CONF_FMT % res) as fh:
            for line in fh:
                k, sep, v = line.strip().partition("=")
                if sep and k.strip() == "MOUNTPOINT":
                    v = v.strip().strip("\"'")
                    return os.path.normpath(v) if v else None
    except OSError:
        pass
    return None


def mxfs_mounted_at(dev, mountpoint):
    """True when /proc/mounts holds an MXFS mount of `dev` at `mountpoint`."""
    if not dev or not mountpoint:
        return False
    try:
        real = os.path.realpath(dev)
        want = os.path.normpath(mountpoint)
        with open("/proc/mounts") as fh:
            for line in fh:
                f = line.split()
                if (len(f) >= 3 and f[2] == "mxfs" and
                        (f[0] == dev or os.path.realpath(f[0]) == real) and
                        os.path.normpath(mountinfo_unescape(f[1])) == want):
                    return True
    except OSError:
        pass
    return False


def mxfs_module_refs():
    """The mxfs module's reference count: one per superblock, mounted or
    still being mounted (a mount in progress holds its filesystem type);
    0 when the module is not loaded."""
    try:
        with open("/sys/module/mxfs/refcnt") as fh:
            return int(fh.read().strip() or 0)
    except (OSError, ValueError):
        return 0


def outside_promoters(res):
    """What else is set up to promote the resource or to mount its device, one
    phrase each; empty when nothing is.

    This program has to be the only one.  It keeps a node that comes back
    Secondary until its peer has recovered the node's previous incarnation,
    and after both nodes went down the first mount proves every recorded
    incarnation ended by its peer being Secondary on a Connected link.  A
    second promoter keeps the peer Primary, so that proof never comes and the
    mount is refused at every attempt (GitHub issue #2: Pacemaker's
    promotable DRBD clone had both nodes Primary).  DRBD's own service
    promotes a resource with `become-primary-on` at boot; Pacemaker promotes
    an ocf:linbit:drbd resource and mounts with ocf:heartbeat:Filesystem.
    Pacemaker's configuration is read from the running cluster, or from its
    copy on disk while its daemons are not up yet."""
    found = []
    rc, out = run(["drbdadm", "dump", res], timeout=10)
    if rc == 0 and re.search(r"\bbecome-primary-on\b", out):
        found.append("DRBD's own service, from `become-primary-on` in the resource's "
                     "startup section")
    cib = ""
    if shutil.which("cibadmin"):
        try:
            rc, cib = run(["cibadmin", "--query", "--scope", "resources"], timeout=15)
        except subprocess.SubprocessError:
            rc = 1
        if rc != 0:
            cib = ""
    if not cib and os.path.exists(PCMK_CIB):
        try:
            with open(PCMK_CIB) as fh:
                cib = fh.read()
        except OSError:
            cib = ""
    if not cib:
        return found
    try:
        root = ET.fromstring(cib)
    except ET.ParseError:
        return found
    dev = os.path.realpath(drbd_device(res) or "/nonexistent")
    for p in root.iter("primitive"):
        params = {nv.get("name"): nv.get("value", "")
                  for ia in p.iter("instance_attributes") for nv in ia.iter("nvpair")}
        agent = "%s:%s:%s" % (p.get("class", ""), p.get("provider", ""), p.get("type", ""))
        if p.get("type") == "drbd" and params.get("drbd_resource") == res:
            found.append("Pacemaker, through its resource %s (%s, drbd_resource=%s)"
                         % (p.get("id"), agent, res))
        elif (p.get("type") == "Filesystem" and params.get("device")
              and os.path.realpath(params["device"]) == dev):
            found.append("Pacemaker, which mounts %s through its resource %s (%s)"
                         % (params["device"], p.get("id"), agent))
    return found


# ------------------------------------------------------------ isolation (nft)

def shared_drbd_ports(peer_addr, drbd_port):
    """The DRBD port of every resource this host shares with `peer_addr`.

    The isolation drops every MXFS port to and from the peer, and those ports
    carry every MXFS filesystem the two hosts share, so an exclusion is a
    fence of the whole host whichever resource lost its link.  The DRBD links
    of the other resources must go with it: left Connected, the peer stays
    Primary on them, their MXFS traffic is cut with no exclusion either side
    can prove, and their filesystems can neither reach the peer nor recover
    it.  Dropped, each link fails as a lost link does, so DRBD runs that
    resource's own handler: here it excludes the peer under the resource's
    own episode, which its witness can prove, and on the peer it freezes the
    resource.  Never a graceful disconnect, for which DRBD runs no handler
    and the peer would carry on as Primary alone."""
    ports = {int(drbd_port)}
    rc, out = run(["drbdadm", "sh-resources"], timeout=10)
    if rc == 0:
        for r in out.split():
            ep = drbd_endpoints(r)
            if ep and ep[4] == peer_addr:
                ports.add(ep[5])
    return sorted(ports)


def nft_rules(res, peer_addr, drbd_ports):
    t = NFT_TABLE_FMT % res
    d = "{ %s }" % ", ".join(str(p) for p in drbd_ports)
    return (
        "table inet %(t)s {\n"
        "  chain input {\n"
        "    type filter hook input priority -300; policy accept;\n"
        "    ip saddr %(p)s tcp sport %(d)s drop\n"
        "    ip saddr %(p)s tcp dport %(d)s drop\n"
        "    ip saddr %(p)s tcp sport %(mt)s drop\n"
        "    ip saddr %(p)s tcp dport %(mt)s drop\n"
        "    ip saddr %(p)s udp dport %(mu)s drop\n"
        "    ip saddr %(p)s udp sport %(mu)s drop\n"
        "  }\n"
        "  chain output {\n"
        "    type filter hook output priority -300; policy accept;\n"
        "    ip daddr %(p)s tcp dport %(d)s drop\n"
        "    ip daddr %(p)s tcp sport %(d)s drop\n"
        "    ip daddr %(p)s tcp dport %(mt)s drop\n"
        "    ip daddr %(p)s tcp sport %(mt)s drop\n"
        "    ip daddr %(p)s udp dport %(mu)s drop\n"
        "    ip daddr %(p)s udp sport %(mu)s drop\n"
        "  }\n"
        "}\n" % {"t": t, "p": peer_addr, "d": d,
                 "mt": MXFS_TCP_PORTS, "mu": MXFS_UDP_PORTS})


def nft_present(res):
    rc, _ = run(["nft", "list", "table", "inet", NFT_TABLE_FMT % res], timeout=10)
    return rc == 0


def nft_apply(res, peer_addr, drbd_port):
    if nft_present(res):
        return
    p = subprocess.run(["nft", "-f", "-"],
                       input=nft_rules(res, peer_addr, shared_drbd_ports(peer_addr, drbd_port)).encode(),
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=15)
    if p.returncode != 0 or not nft_present(res):
        raise RuntimeError("nft isolation of %s failed: %s" % (
            peer_addr, p.stderr.decode(errors="replace").strip()))


def nft_remove(res):
    if nft_present(res):
        run(["nft", "delete", "table", "inet", NFT_TABLE_FMT % res], timeout=10, check=True)


# ------------------------------------------------------------------ inhibit

def read_inhibit(res):
    try:
        with open(INHIBIT_FMT % res) as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return None


def all_inhibits():
    out = []
    try:
        names = os.listdir(STATE_DIR)
    except OSError:
        return out
    for n in sorted(names):
        m = re.fullmatch(r"drbd-inhibit\.(.+)\.json", n)
        if m:
            inh = read_inhibit(m.group(1))
            if inh:
                out.append(inh)
    return out


def exclude(res, peer, peer_addr, drbd_port, detail):
    """Exclude the peer in a new episode: isolation first, then the durable
    inhibit, then the EXCLUDED receipt, in that order, so a crash leaves at
    worst an isolation with no claim on it.  Returns the episode; raises when
    any of the three fails."""
    episode = "%d-%s" % (time.time_ns(), secrets.token_hex(4))
    nft_apply(res, peer_addr, drbd_port)
    durable_write(INHIBIT_FMT % res, json.dumps({
        "resource": res, "peer": peer, "peer_addr": peer_addr,
        "drbd_port": drbd_port, "episode": episode,
        "excluded_at": time.time(), "excluded_by_boot": boot_id(),
    }, indent=1) + "\n")
    append_record(res, record_line(res, peer_addr, peer, "EXCLUDED",
                                   "episode=%s %s" % (episode, detail)))
    return episode


# ------------------------------------------------------------------ quorum

def fence_authority():
    """`tiebreak` (the default: no file, no authority= line) or `quorum`.
    Anything else is returned as written, and the callers refuse it."""
    try:
        with open(FENCE_CONF) as f:
            vals = [l.strip()[len("authority="):] for l in f if l.strip().startswith("authority=")]
    except FileNotFoundError:
        return "tiebreak"
    return vals[-1].strip() if vals else "tiebreak"


def loser_restart():
    """Which losing Primary restarts its host, from a `loser_restart=` line.

    `primary` (the default: no line, or anything but `mxfs`): every one.
    `mxfs`: only one with MeshXFS state on it, a mount or a module reference,
    which is all a loser ever restarted for before; it stays as the control a
    verification runs against.  A Primary that loses keeps its I/O frozen, so
    under `mxfs` a Primary carrying something else, another filesystem or a
    raw reader, keeps every task that touches the device waiting until someone
    resumes it by hand: the physical pair's pve2 waited ~11 h that way with
    GFS2 on the resource
    (D-DRBD-PAIR-LOSER-FROZEN-FOR-HOURS-AFTER-A-DRBD-PROTOCOL-ERROR-SPLIT)."""
    try:
        with open(FENCE_CONF) as f:
            vals = [l.strip()[len("loser_restart="):] for l in f
                    if l.strip().startswith("loser_restart=")]
    except OSError:
        return "primary"
    v = vals[-1].strip() if vals else "primary"
    return "mxfs" if v == "mxfs" else "primary"


def rejoin_unmount_all():
    """Whether `rejoin` takes every MXFS mount of the device off before the
    unit mounts it again, from a `rejoin_unmount_all=` line: 1 (the default:
    no line, or anything but 0) does; 0 unmounts only the unit's mount point,
    the program as it was, kept as the control.  Measured on nested PVE pair B
    (lapq_dhr7, 2026-11-08/09): at 1 every lap rejoined with a bind holder and
    with a holder in another mount namespace (4 of 4, writes after, rc 0); at
    0 every lap stayed down -- a holder in another namespace handed the unit's
    mount the shut-down filesystem (reuse_shutdown=5), and two further binds
    kept the device open so DRBD could not step down and the unit never mounted.

    The shut-down filesystem lives as long as any mount of it does, and the
    kernel hands a mount of the device that same filesystem, found by device
    number, not a new incarnation.  A bind mount of one of its directories, or
    a mount in another mount namespace (a Proxmox container's mount point),
    keeps it alive after the unit's mount point is unmounted, so the unit's
    boot program mounts the dead filesystem again (or, with the module's
    mount_refuse_shutdown_sb, is refused), and the node never comes back
    while that holder lives (D-REJOIN-MOUNTS-AGAIN-WHILE-ANOTHER-MOUNT-HOLDS-
    THE-SHUT-DOWN-SUPERBLOCK; tools/mxfs_rejoin.sh had the same flaw)."""
    try:
        with open(FENCE_CONF) as f:
            vals = [l.strip()[len("rejoin_unmount_all="):] for l in f
                    if l.strip().startswith("rejoin_unmount_all=")]
    except OSError:
        return True
    return not (vals and vals[-1].strip() == "0")


def quorum_vote():
    """One `mxfs_quorumd vote` report: a dict of its fields, or None when
    the reporter cannot be run or does not answer in its bound."""
    try:
        p = subprocess.run([QUORUMD, "vote"], stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return None
    rep = {}
    for line in p.stdout.decode(errors="replace").splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            rep[k.strip()] = v.strip()
    return rep if rep.get("END") == "1" else None


def quorum_peer_addr(rep, peer, peer_addr):
    """The peer's address in corosync's nodelist: its DRBD address if the
    nodelist has it, else the address its DRBD host name resolves to."""
    nodes = [a for a in rep.get("NODES", "").split(",") if a]
    if peer_addr in nodes:
        return peer_addr
    try:
        a = socket.gethostbyname(peer)
    except OSError:
        return None
    return a if a in nodes else None


def quorum_decision(res, peer, peer_addr):
    """What the vote says about a lost link: ("win" | "lose" | "tiebreak",
    detail).

    win       this node is quorate in a membership without the peer.  With a
              QDevice under ffsplit at most one side of a split is quorate
              once the membership has changed, so the peer cannot be too.
    lose      this node is not quorate (cut off from the peer and from
              qnetd, or denied by qnetd), or corosync cannot be asked, or
              the configuration cannot give an exclusive vote (two_node, the
              peer not in the nodelist).
    tiebreak  the peer stayed in this node's quorate membership for
              QUORUM_SETTLE_S: only the replication link failed and both
              nodes are alive, so the fixed tie-break decides as without a
              vote.  The peer, in the same membership, reaches the same
              verdict: neither can be quorate without the other while both
              stay members.

    Each verdict must hold through consecutive reports (QUORUM_STABLE_S, or
    QUORUM_SETTLE_S for tiebreak) before it counts.  I/O stays frozen
    meanwhile."""
    t0 = time.monotonic()
    state, since, detail, said = None, t0, "", 0.0
    while True:
        rep = quorum_vote()
        now = time.monotonic()
        if rep is None:
            st, why = "lose", "the quorum reporter (%s vote) gave no report" % QUORUMD
        elif rep.get("TWONODE") == "1":
            st, why = "lose", "corosync has two_node set, so both halves of a split are quorate"
        else:
            pa = quorum_peer_addr(rep, peer, peer_addr)
            members = [a for a in rep.get("MEMBERS", "").split(",") if a]
            if pa is None:
                st, why = "lose", ("%s (%s) is not in corosync's nodelist (%s)"
                                   % (peer, peer_addr, rep.get("NODES", "")))
            elif rep.get("QUORATE") != "1":
                st, why = "lose", "this node is not quorate (votes %s)" % rep.get("VOTES", "?")
            elif pa in members:
                st, why = "tiebreak", ("%s is still in this node's quorate membership (%s)"
                                       % (peer, ",".join(members)))
            else:
                st, why = "win", ("quorate (votes %s, qdevice %s) in a membership without %s (%s)"
                                  % (rep.get("VOTES", "?"), rep.get("QDEVICE", "?"),
                                     peer, ",".join(members)))
        if st != state:
            state, since = st, now
        detail = why
        need = QUORUM_SETTLE_S if st == "tiebreak" else QUORUM_STABLE_S
        if now - since >= need:
            return st, "%s (held %.1f s, %.1f s after the link loss)" % (detail, now - since, now - t0)
        if now - t0 >= QUORUM_GIVE_UP_S:
            return "lose", "no verdict held within %d s; last: %s" % (QUORUM_GIVE_UP_S, detail)
        if now - said >= 10:
            log("fence-peer: DRBD %s: waiting for the vote to settle (%s)" % (res, detail))
            said = now
        time.sleep(QUORUM_POLL_S)


# --------------------------------------------------------------- fence-peer

def resume_frozen_io(res):
    """Resume the resource's frozen I/O ourselves, once the peer is excluded
    and before DRBD has the exit code.

    On an exit of 4 or 7 DRBD 8.4 resumes I/O frozen by fencing in its state
    machine (drbd_state.c, after_conn_state_ch: "the outdate peer handler is
    successful"), and that path writes the new current UUID to the metadata
    inside rcu_read_lock().  The write sleeps, and every exclusion logged a
    kernel WARNING, "Voluntary context switch within RCU read-side critical
    section!", with a stack through drbd_uuid_new_current, on both pairs; a
    sleep there on a slow disk also holds up every RCU grace period of the
    host for as long as the metadata write takes.  `drbdadm resume-io` makes
    the same UUID rotation outside RCU (drbd_nl.c drbd_adm_resume_io), clears
    the freeze and restarts the requests the lost link held, so that when the
    exit code arrives nothing is frozen and DRBD only records the peer
    Outdated.

    Safe here only: DRBD runs this handler for a Primary that lost its link
    from its own drbd_async_h thread, which holds none of the locks the
    command takes.  A promotion runs it inside drbdadm primary, under the
    resource's admin mutex, and is never resumed from here.  Bounded and never
    fatal: a resume-io that fails, or has not returned in RESUME_IO_WAIT_S, is
    logged and left, and DRBD resumes the I/O itself on the exit code as
    before."""
    try:
        p = subprocess.Popen(["drbdadm", "resume-io", res], stdin=subprocess.DEVNULL,
                             stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                             start_new_session=True)
    except OSError as e:
        log("fence-peer: drbdadm resume-io %s could not start (%s); DRBD resumes "
            "the I/O on the exit code" % (res, e), crit=True)
        return False
    t0 = time.time()
    while p.poll() is None and time.time() - t0 < RESUME_IO_WAIT_S:
        time.sleep(0.05)
    if p.returncode is None:
        # not waited on: a command stuck in the kernel cannot be killed, and
        # DRBD's own resume after the exit code releases whatever holds it
        log("fence-peer: drbdadm resume-io %s has not returned after %d s; DRBD "
            "resumes the I/O on the exit code" % (res, RESUME_IO_WAIT_S), crit=True)
        return False
    err = p.stderr.read().decode(errors="replace").strip() if p.stderr else ""
    if p.returncode != 0:
        log("fence-peer: drbdadm resume-io %s exited %d (%s); DRBD resumes the I/O "
            "on the exit code" % (res, p.returncode, err), crit=True)
        return False
    return True


def cmd_fence_peer():
    res = os.environ.get("DRBD_RESOURCE", "")
    ep = drbd_endpoints(res) if res else None
    if not ep:
        log("fence-peer: resource '%s' is not two IPv4 endpoints including this host; "
            "I/O stays frozen" % res, crit=True)
        return 1
    me, my_addr, _, peer, peer_addr, drbd_port = ep
    env_peer = os.environ.get("DRBD_PEER_ADDRESS", "")
    if env_peer and env_peer != peer_addr:
        log("fence-peer: DRBD names peer address %s, the resource %s; I/O stays frozen"
            % (env_peer, peer_addr), crit=True)
        return 1
    idx = participant_index(my_addr, peer_addr)
    if idx is None:
        log("fence-peer: no participant index from %s/%s; I/O stays frozen"
            % (my_addr, peer_addr), crit=True)
        return 1
    if cstate(res) == "Connected":
        # Not a lost link: the module's startup fence after a pair outage
        # runs the handler too.  A connected, live peer is not excluded.
        return cmd_fence(peer, me)
    authority = fence_authority()
    if authority not in ("tiebreak", "quorum"):
        log("fence-peer: %s names authority=%s, which this authority does not know "
            "(tiebreak or quorum); I/O stays frozen" % (FENCE_CONF, authority), crit=True)
        return 1

    # DRBD runs this handler for two requests (drbd_nl.c): a Primary that lost
    # its link, and the promotion of a disconnected Secondary whose peer is
    # unknown (drbd_set_role: SS_PRIMARY_NOP for an UpToDate disk,
    # SS_NO_UP_TO_DATE_DISK for one that is only Consistent).  A node that saw
    # the link fail while it was Secondary cannot know what the peer did
    # since: the peer may be Primary and writing, its replica newer.  So a
    # promotion is granted only under this node's own standing exclusion of
    # the peer (it won, and stopped before DRBD recorded the peer Outdated).
    # Refused, the answer is 1, never DRBD's "peer unreachable" (5): on an
    # UpToDate disk 5 outdates the peer and the promotion goes ahead.  When
    # this node's role or disk cannot be read the answer is 1 as well, which
    # for a Primary leaves I/O frozen.
    mine_role = mine = ""
    for i in range(3):
        mine_role, mine = role(res).split("/")[0], dstate(res).split("/")[0]
        if mine_role and mine:
            break
        time.sleep(1)
    if not mine_role or not mine:
        log("fence-peer: DRBD %s: this node's role or disk state cannot be read (%s, %s); "
            "nothing is granted" % (res, mine_role or "?", mine or "?"), crit=True)
        return 1
    if mine_role != "Primary":
        # Under the tie-break only participant 0 ever excludes; an inhibit on
        # participant 1 can only be an earlier version's, and grants nothing.
        # Under the vote either participant may hold one it won.
        inh = read_inhibit(res) if idx == 0 or authority == "quorum" else None
        if inh and inh.get("peer") == peer:
            try:
                nft_apply(res, peer_addr, drbd_port)
            except Exception as e:
                log("fence-peer: re-isolating %s failed (%s); not promoting" % (peer, e), crit=True)
                return 1
            log("fence-peer: DRBD %s: this node holds %s excluded (episode %s); its %s disk "
                "is promoted under that exclusion" % (res, peer, inh.get("episode"), mine),
                crit=True)
            return 7
        log("DRBD %s: refusing to promote this node (%s) while %s is unreachable: only a "
            "node that holds %s excluded may become Primary alone, and %s may have carried "
            "on without this one (this disk is %s). It is promoted once DRBD is connected "
            "to %s again." % (res, me, peer, peer, peer, mine, peer), crit=True)
        return 1
    if mine != "UpToDate":
        log("fence-peer: DRBD %s: this node is Primary on a %s disk; nothing is granted"
            % (res, mine), crit=True)
        return 1

    # A Primary that lost its link.  The fixed tie-break alone decides:
    # participant 0 carries on, participant 1 freezes.  Participant 1 never
    # carries on because the peer looks idle -- Secondary, unmounted -- since
    # that is a snapshot, not a promise: the peer's own handler may already be
    # running (it lost the link while Primary and demoted since), or it may be
    # promoting.  A peer that leaves on purpose disconnects gracefully (its
    # unit unmounts, steps down and takes DRBD down, outdating its own disk),
    # and DRBD runs no handler for that.
    #
    # Under authority=quorum the vote decides first (quorum_decision): a node
    # quorate without its peer wins whichever participant it is, a node that
    # is not quorate loses, and only a peer that stays in the quorate
    # membership (the replication link alone failed) leaves it to the
    # tie-break.  The two rules are never mixed on one decision: the
    # tie-break applies only where the vote has said both nodes are members.
    verdict, vdetail = "tiebreak", ""
    if authority == "quorum":
        verdict, vdetail = quorum_decision(res, peer, peer_addr)
        append_record(res, record_line(res, peer_addr, peer, "QUORUM_" + verdict.upper(),
                                       "participant=%d %s" % (idx, vdetail)))
    if verdict == "lose" or (verdict == "tiebreak" and idx == 1):
        if verdict == "lose":
            log("DRBD %s lost its peer %s (%s). This node (%s, participant %d) does not "
                "hold the vote: %s. Its I/O stays frozen and nothing it holds reaches a "
                "disk. If %s holds the vote it excludes this node and carries on; if "
                "neither node holds it (qnetd unreachable from both), the pair waits until "
                "one does." % (res, peer, peer_addr, me, idx, vdetail, peer), crit=True)
        else:
            append_record(res, record_line(res, peer_addr, peer, "TIEBREAK_LOST",
                                           "participant=1"))
            log("DRBD %s lost its peer %s (%s). This node (%s, participant 1) loses the "
                "pair's fixed tie-break: its I/O stays frozen and nothing it holds reaches "
                "a disk. If %s is alive it excludes this node and carries on. If %s is "
                "DOWN, this two-node pair cannot recover automatically (no third vote, no "
                "node fence): bring %s back, or configure a node fence (IPMI/PDU) in "
                "/etc/mxfs/drbd-fence.conf." % (res, peer, peer_addr, me, peer, peer, peer),
                crit=True)
        # The survivor fences this whole host (every MXFS port, every shared
        # resource's link), so any MXFS state here is state it is replacing:
        # a mount of this resource, of another one, or one still in progress,
        # which is in no mount table yet and would block for ever on the
        # frozen device.  The module holds a reference for each of them.
        mnt = mxfs_mounted_on(drbd_device(res))
        held = mxfs_module_refs()
        # Without MeshXFS state the host restarts too (loser_restart=primary, the
        # default): left up, this node stays Primary with its I/O frozen, and
        # anything else on the device (another filesystem, a reader) waits until
        # someone resumes it.
        mode = loser_restart()
        if mnt or held or mode == "primary":
            if mnt or held:
                log("restarting %s in %d s: MXFS here (%s) holds state the survivor is "
                    "replacing, and a restart is the only way back in (it rejoins once %s "
                    "releases it)" % (me, RESTART_DELAY_S,
                                      mnt or "%d module reference(s)" % held, peer), crit=True)
            else:
                log("restarting %s in %d s: it is Primary on %s with no MXFS on it and its "
                    "I/O frozen, so whatever else uses the device waits until it restarts "
                    "(loser_restart=primary; it rejoins once %s releases it)"
                    % (me, RESTART_DELAY_S, res, peer), crit=True)
            # detached: DRBD waits for this handler; the restart must not.
            # No sync: the frozen device would hang it.
            subprocess.Popen(["/bin/sh", "-c", "sleep %d; echo b > /proc/sysrq-trigger"
                              % RESTART_DELAY_S], start_new_session=True,
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL)
        else:
            log("not restarting %s: no MXFS mount or module reference here and "
                "loser_restart=mxfs, so it stays Primary on %s with its I/O frozen, and "
                "anything that uses the device waits until that I/O is resumed"
                % (me, res), crit=True)
        return 1

    # The winner (participant 0 on the tie-break, or the node holding the
    # vote).  Isolation first, then the durable inhibit, then the receipt;
    # only then does DRBD get the exit code that resumes I/O.
    try:
        episode = exclude(res, peer, peer_addr, drbd_port,
                          "agent=self participant=%d authority=%s verdict=%s"
                          % (idx, authority, verdict))
    except Exception as e:  # any failure leaves DRBD frozen: never exit 7 half-done
        log("fence-peer: excluding %s failed (%s); I/O stays frozen" % (peer, e), crit=True)
        return 1
    why = ("holds the vote: %s" % vdetail if verdict == "win"
           else "wins the pair's fixed tie-break%s" % (" (%s)" % vdetail if vdetail else ""))
    log("DRBD %s lost its peer %s (%s). This node (%s, participant %d) %s. %s is "
        "isolated from this host (the DRBD port of every resource "
        "the two share, and the MXFS ports, so each shared resource's link fails and is "
        "excluded under its own episode), the "
        "resource goes StandAlone, and %s is held out (episode %s) until it reports no "
        "live MXFS and DRBD not Primary (a restart does that). I/O resumes now."
        % (res, peer, peer_addr, me, idx, why, peer, peer, episode), crit=True)
    resume_frozen_io(res)
    # StandAlone after DRBD has the answer: disconnecting from inside the
    # handler would wait on the state machine the handler is holding.  The
    # isolation already keeps the old peer from reconnecting meanwhile, and
    # the module's fence leg waits until the witness sees StandAlone.  Then
    # the MXFS mount on the resource is told (EXCLUSION_NOTICE), so it asks
    # its witness now instead of after its lock link's timeout and grace.
    subprocess.Popen(["/bin/sh", "-c", "sleep 1; drbdadm disconnect %s; %s"
                      % (res, EXCLUSION_NOTICE % res)],
                     start_new_session=True, stdin=subprocess.DEVNULL,
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return 7


# -------------------------------------------------------- authority verbs

def cmd_status(target, res=None):
    """The target's exclusion, for one resource when `res` is given.  This
    authority excludes a peer per resource, each under its own episode, so a
    host with two resources holds the same peer under two; the witness of
    each asks for its own, or it would compare another resource's episode
    with its receipt and never find the peer excluded.  With no resource the
    answer is the first inhibit naming the target (a node fence's view: one
    inhibit per host)."""
    for inh in all_inhibits():
        if inh.get("peer") == target and res in (None, inh.get("resource")):
            state = "excluded" if nft_present(inh["resource"]) else "isolation-missing"
            print("STATE %s %s inhibit=%s" % (target, state, inh["episode"]))
            return 0
    print("STATE %s unfenced inhibit=none" % target)
    return 0


def cmd_fence(target, requester):
    # Asked outside the handler: startup fencing after a pair outage, which
    # the module asks for only when the peer is neither excluded nor
    # Secondary on a Connected link.  This authority powers nothing off, so
    # it cannot make a live Primary's earlier incarnation provably gone; the
    # mount waits for the peer to step down (its boot program does when its
    # own mount is refused) or for the link to be lost and the tie-break.
    log("startup fence of %s refused: the built-in two-node authority powers nothing "
        "off; recovery after both nodes crashed proceeds once %s is Secondary on a "
        "Connected link (its boot program waits for, or steps down to, that)"
        % (target, target), crit=True)
    print("FENCE_REFUSED %s self authority performs no startup fence" % target)
    return 1


def peer_facts(res, peer, peer_addr):
    """The peer's own answer over ssh, as a dict, or (None, why).  ROLE is
    `drbdadm role`, MOUNTS the number of MXFS mounts of THIS resource's device
    (a host may mount several resources, each its own filesystem), SB 1 while
    a superblock of that device is still alive (its /sys/fs/mxfs/<dev>
    directory, which outlives a lazy unmount until the last reference goes),
    REFCNT the module's reference count, BOOT its boot id, BOOTSTATE what its boot program
    published (BOOT_STATE_FMT; 'none' when there is no such file),
    BOOTLIVE whether that program is still running, RECOVERY its mount's
    /sys/fs/mxfs/<dev>/recovery_pending and OTHERSLOTS its other_slots_held
    ('none' with no such mount or a module without it)."""
    # Authenticate the peer the way Proxmox's own migrations do: its key from
    # the cluster's per-node file under its node name (PVE 9 keeps no cluster
    # host keys in the shared known_hosts).  Elsewhere, the system's known
    # hosts under the same name.
    opts = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5",
            "-o", "StrictHostKeyChecking=yes", "-o", "HostKeyAlias=" + peer]
    pve_keys = "/etc/pve/nodes/%s/ssh_known_hosts" % peer
    if os.path.exists(pve_keys):
        opts += ["-o", "UserKnownHostsFile=" + pve_keys]
    state = BOOT_STATE_FMT % res
    try:
        rc, out = run(["ssh"] + opts + ["root@" + peer_addr,
                       "echo ROLE=$(drbdadm role %s 2>/dev/null || echo Unconfigured); "
                       "d=$(drbdadm sh-dev %s 2>/dev/null); "
                       "rd=$(readlink -f \"$d\" 2>/dev/null); m=0; "
                       "for x in $(awk '$3 == \"mxfs\" {print $1}' /proc/mounts); do "
                       "[ -n \"$rd\" ] && [ \"$(readlink -f $x)\" = \"$rd\" ] && m=$((m + 1)); done; "
                       "echo MOUNTS=$m; "
                       "[ -n \"$d\" ] && [ -d /sys/fs/mxfs/${d##*/} ] && echo SB=1 || echo SB=0; "
                       "echo REFCNT=$(cat /sys/module/mxfs/refcnt 2>/dev/null || echo unloaded); "
                       "echo BOOT=$(cat /proc/sys/kernel/random/boot_id); "
                       "r=$(cat /sys/fs/mxfs/${d##*/}/recovery_pending 2>/dev/null); "
                       "echo RECOVERY=${r:-none}; "
                       "o=$(cat /sys/fs/mxfs/${d##*/}/other_slots_held 2>/dev/null); "
                       "echo OTHERSLOTS=${o:-none}; "
                       "s=$(cat %s 2>/dev/null); echo BOOTSTATE=${s:-none}; "
                       "p=${s##* pid=}; p=${p%%%% *}; "
                       "[ -n \"$s\" ] && kill -0 \"$p\" 2>/dev/null && echo BOOTLIVE=1 || echo BOOTLIVE=0"
                       % (res, res, state)],
                      timeout=20)
    except subprocess.SubprocessError:
        return None, "ssh to %s timed out" % peer
    f = dict(l.split("=", 1) for l in out.splitlines() if "=" in l)
    if rc != 0 or not {"ROLE", "MOUNTS", "SB", "REFCNT", "BOOT", "BOOTSTATE", "BOOTLIVE"} <= f.keys():
        return None, "no answer from %s over ssh (rc=%d)" % (peer, rc)
    return f, ""


def peer_evidence(res, peer, peer_addr):
    """(True, why) when the peer provably holds nothing that can write to this
    resource: no MXFS superblock of this resource's device alive (no mount of
    it, and no /sys/fs/mxfs/<dev>, so a lazily unmounted filesystem still
    counts), and DRBD not Primary.  The peer's mounts of OTHER resources are
    not evidence about this one: a host that mounts two resources is
    released on each one's own account, or the first remounted would hold
    the second excluded for ever.  An MXFS incarnation is a
    live superblock, so this is positive evidence that the old one is gone,
    whether the peer rebooted or only unmounted.  Read over ssh, which a
    Proxmox cluster authenticates with its root key trust; anything short of a
    clean answer is (False, why)."""
    f, why = peer_facts(res, peer, peer_addr)
    if f is None:
        return False, why
    if f["ROLE"].startswith("Primary"):
        return False, "%s is DRBD %s" % (peer, f["ROLE"])
    if f["MOUNTS"] != "0":
        return False, "%s has %s MXFS mount(s) of %s" % (peer, f["MOUNTS"], res)
    if f["SB"] != "0":
        return False, "%s still holds an MXFS superblock of %s" % (peer, res)
    return True, "%s answers: DRBD %s, no MXFS superblock of %s, module refcnt %s, boot %s" % (
        peer, f["ROLE"], res, f["REFCNT"], f["BOOT"][:8])


def peer_primary_without_us(res):
    """After a refused mount: a sentence naming the cause when the peer is DRBD
    Primary with no MXFS of this resource and no boot program of ours running
    there, else "".  Nothing of MeshXFS leaves a node like that for long: the
    boot program steps down after a refused attempt and the stop after the
    unmount.  So either the peer's boot program gave up (its state says
    failed or refused, and its journal says why), or something else promoted
    it -- Pacemaker, `become-primary-on`, a `drbdadm primary` by hand -- and
    this node's mount, which needs the peer Secondary, is refused until it
    steps down."""
    ep = drbd_endpoints(res)
    if not ep:
        return ""
    _, _, _, peer, peer_addr, _ = ep
    f, _ = peer_facts(res, peer, peer_addr)
    if (f is None or not f["ROLE"].startswith("Primary") or f["MOUNTS"] != "0"
            or f["SB"] != "0" or f["BOOTLIVE"] == "1"):
        return ""
    state = f["BOOTSTATE"].split()[0]
    if state in ("failed", "refused"):
        return ("%s is DRBD Primary with nothing mounted, and its mxfs-drbd@%s %s "
                "(`journalctl -u mxfs-drbd@%s` on %s says why). This node mounts once "
                "%s is Secondary: `drbdadm secondary %s` there, or restart mxfs-drbd@%s "
                "there once the cause is fixed." % (peer, res, "gave up" if state == "failed"
                                                    else "refused to start", res, peer, peer,
                                                    res, res))
    return ("%s is DRBD Primary with nothing mounted, and no mxfs-drbd@%s is running "
            "there: something other than MeshXFS promoted it (Pacemaker, "
            "`become-primary-on`, a `drbdadm primary` by hand). This node needs it "
            "Secondary to recover the pair, and mounts once it is: run `drbdadm "
            "secondary %s` on %s, and leave DRBD's roles to mxfs-drbd@%s on both nodes "
            "(docs/drbd-setup.md)." % (peer, res, res, peer, res))


def release(inh, why):
    res = inh["resource"]
    nft_remove(res)
    append_record(res, record_line(res, inh["peer_addr"], inh["peer"], "RELEASED",
                                   "episode=%s %s" % (inh["episode"], why.replace(" ", "_"))))
    os.unlink(INHIBIT_FMT % res)
    dfd = os.open(STATE_DIR, os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)
    run(["drbdadm", "connect", res], timeout=15)
    log("released %s (episode %s): %s; DRBD %s reconnects and %s resyncs from this node"
        % (inh["peer"], inh["episode"], why, res, inh["peer"]), crit=True)


def own_mount_pending(res):
    """Why a release must wait, or "" when it need not: this node's boot
    program is running and has not mounted yet.  It mounts as the survivor on
    the exclusion, and the module's startup fence judges that exclusion until
    the mount completes.  Released under it, with a peer that is up but has no
    DRBD, the fence has neither the exclusion nor a Connected Secondary peer,
    and the mount is refused (pve1, 2026-10-06)."""
    try:
        with open(BOOT_STATE_FMT % res) as fh:
            f = fh.read().split()
    except OSError:
        return ""
    if not f or f[0] in ("mounted", "failed"):
        return ""
    kv = dict(x.split("=", 1) for x in f[1:] if "=" in x)
    try:
        pid = int(kv.get("pid", "0"))
        if kv.get("boot") != boot_id() or pid <= 0:
            return ""
        os.kill(pid, 0)
    except (ValueError, OSError):
        return ""
    return "this node's boot program is %s on the exclusion; released once it has mounted" % f[0]


def cmd_release(target, episode):
    for inh in all_inhibits():
        if inh.get("peer") == target and inh.get("episode") == episode:
            ok, why = peer_evidence(inh["resource"], inh["peer"], inh["peer_addr"])
            if ok and own_mount_pending(inh["resource"]):
                ok, why = False, own_mount_pending(inh["resource"])
            if not ok:
                print("RELEASE_REFUSED %s %s" % (target, why))
                return 1
            release(inh, why)
            print("RELEASED %s episode=%s" % (target, episode))
            return 0
    print("RELEASE_REFUSED %s no inhibit under episode %s" % (target, episode))
    return 1


# ------------------------------------------------------------------- rejoin

def active_resources():
    """The DRBD resources whose mxfs-drbd@ unit is active on this node."""
    rc, out = run(["systemctl", "list-units", "--plain", "--no-legend", "--state=active",
                   "mxfs-drbd@*.service"], timeout=15)
    return [m.group(1) for m in re.finditer(r"^mxfs-drbd@(\S+)\.service\s", out, re.M)]


def mount_shut_down(dev):
    """True once the MXFS mount of `dev` has shut down, False before it has;
    None when the module does not say (a build without the flag)."""
    try:
        with open(SHUTDOWN_ATTR_FMT % os.path.basename(os.path.realpath(dev))) as fh:
            return fh.read().strip() == "1"
    except OSError:
        return None


def mountinfo_unescape(field):
    """A mountinfo field with its octal escapes (\\040 for a space) decoded."""
    return re.sub(r"\\([0-7]{3})", lambda m: chr(int(m.group(1), 8)), field)


def dev_number(dev):
    """`dev`'s 'major:minor' as mountinfo writes it, '' when it is no device."""
    try:
        st = os.stat(os.path.realpath(dev))
    except OSError:
        return ""
    return "%d:%d" % (os.major(st.st_rdev), os.minor(st.st_rdev))


def mxfs_mounts_of(dev, mountinfo="/proc/self/mountinfo"):
    """[(mount point, root)] for every MXFS mount of `dev` in a mount table, in
    the order they were made.  root is the directory of the filesystem the
    mount shows: '/' for a mount of the filesystem itself, a directory for a
    bind mount (mountinfo fields 5 and 4)."""
    num = dev_number(dev)
    found = []
    if not num:
        return found
    try:
        with open(mountinfo) as fh:
            for line in fh:
                f = line.split()
                if len(f) < 10 or f[2] != num:
                    continue
                try:
                    sep = f.index("-", 6)
                except ValueError:
                    continue
                if sep + 1 < len(f) and f[sep + 1] == "mxfs":
                    found.append((mountinfo_unescape(f[4]), mountinfo_unescape(f[3])))
    except OSError:
        pass
    return found


def dev_free(dev):
    """True once no filesystem holds `dev`: an exclusive open of a block device
    fails EBUSY while a mounted filesystem has claimed it, in whichever mount
    namespace that mount is."""
    try:
        os.close(os.open(dev, os.O_RDONLY | os.O_EXCL))
        return True
    except OSError:
        return False


def other_ns_holders(dev):
    """The mount namespaces other than this program's whose mount tables list
    an MXFS mount of `dev`, each as one process in it, its command name and the
    mount point there.  Read from /proc/<pid>/ns/mnt, /proc/<pid>/mountinfo and
    /proc/<pid>/comm only: none of them takes the process's memory lock, which
    a task stuck in the shut-down filesystem can hold."""
    try:
        me = os.readlink("/proc/self/ns/mnt")
    except OSError:
        me = ""
    seen = set()
    named = []
    for p in os.listdir("/proc"):
        if not p.isdigit():
            continue
        try:
            ns = os.readlink("/proc/%s/ns/mnt" % p)
        except OSError:
            continue
        if ns == me or ns in seen:
            continue
        seen.add(ns)
        mounts = mxfs_mounts_of(dev, "/proc/%s/mountinfo" % p)
        if not mounts:
            continue
        try:
            with open("/proc/%s/comm" % p) as fh:
                comm = fh.read().strip()
        except OSError:
            comm = "?"
        named.append("%s: pid %s (%s) at %s" % (ns, p, comm, mounts[0][0]))
    return "; ".join(named) if named else \
        "no mount namespace lists it (a reference held inside the kernel)"


def mount_holders(mnt):
    """{pid: comm} of the processes with an open file, working directory or
    root under `mnt`, from the /proc/<pid>/{fd,cwd,root} links: the kernel
    names those without asking the filesystem, which answers EIO once it is
    withdrawn.  Memory maps are not read (/proc/<pid>/maps takes the process's
    mmap lock, which a task stuck in the filesystem can hold), so a map with
    no open file is missed and the unmount reports it busy."""
    under = mnt.rstrip("/") + "/"
    found = {}
    for p in os.listdir("/proc"):
        if not p.isdigit() or int(p) == os.getpid():
            continue
        links = ["/proc/%s/cwd" % p, "/proc/%s/root" % p]
        try:
            links += ["/proc/%s/fd/%s" % (p, fd) for fd in os.listdir("/proc/%s/fd" % p)]
        except OSError:
            pass
        for link in links:
            try:
                target = os.readlink(link)
            except OSError:
                continue
            if target == mnt or target.startswith(under):
                try:
                    with open("/proc/%s/comm" % p) as fh:
                        found[int(p)] = fh.read().strip()
                except OSError:
                    found[int(p)] = "?"
                break
    return found


def qemu_vmids(pids):
    """{pid: vmid} for the Proxmox VMs whose QEMU process is among `pids`."""
    out = {}
    try:
        names = os.listdir(QEMU_PID_DIR)
    except OSError:
        return out
    for n in names:
        m = re.fullmatch(r"(\d+)\.pid", n)
        if not m:
            continue
        try:
            with open(os.path.join(QEMU_PID_DIR, n)) as fh:
                pid = int(fh.read().split()[0])
        except (OSError, ValueError, IndexError):
            continue
        if pid in pids:
            out[pid] = m.group(1)
    return out


def rejoin_times(res):
    """When this resource's recent rejoins started, oldest first."""
    try:
        with open(REJOIN_RECORD_FMT % res) as fh:
            times = [float(line.split()[0]) for line in fh if line.strip()]
    except (OSError, ValueError, IndexError):
        return []
    return [t for t in times if time.time() - t < REJOIN_WINDOW_S]


def restart_host(why):
    """The last way back in, as the fence-peer loser takes it: a restart in
    RESTART_DELAY_S, with no sync (a stuck filesystem would hang it).

    It waits and restarts in this process, and returns only if the restart
    could not be asked for.  The rejoin that calls it runs as a transient
    unit, and a child started to do it later does not outlive that unit: once
    the rejoin returns, systemd stops the unit and kills every process left in
    its cgroup (KillMode=control-group), a new session or not."""
    log("restarting this host in %d s: %s" % (RESTART_DELAY_S, why), crit=True)
    # sysrq b resets with nothing synced, journald's files included.  The
    # restart's reason must survive it: on both pairs (0.90.75, withdraw-held)
    # the previous boot's journal ended at the first refused unmount, and the
    # two rounds after it and this line were gone.  journalctl --sync returns
    # once journald has written its files out; it touches no other filesystem.
    try:
        run(["journalctl", "--sync"], timeout=RESTART_DELAY_S)
    except subprocess.SubprocessError:
        pass
    time.sleep(RESTART_DELAY_S)
    try:
        with open("/proc/sysrq-trigger", "w") as fh:
            fh.write("b")
    except OSError as e:
        log("the restart could not be asked for (/proc/sysrq-trigger: %s); this host "
            "stays up with its mount shut down until it is restarted" % e, crit=True)


def bounded_umount(mnt, limit):
    """umount's exit code, or None when it has not finished within `limit`
    seconds.  An unmount stuck in the kernel cannot be killed, so it is never
    waited on past the bound (subprocess.run would wait for it forever)."""
    p = subprocess.Popen(["umount", mnt], stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         start_new_session=True)
    until = time.time() + limit
    while time.time() < until:
        rc = p.poll()
        if rc is not None:
            return rc
        time.sleep(1)
    return None


def stop_holders(res, mnt):
    """Stop what holds the shut-down mount, all at once: every holder is
    killed (SIGKILL), then this waits up to REJOIN_HOLDER_EXIT_S for them to
    be gone.  Every one of them has had only EIO from the mount since it shut
    down, and the peer cannot finish recovering this node's old incarnation
    until this node has unmounted and stepped down, so no holder is waited on
    in turn.  A Proxmox VM is killed like any other process: `qm stop` ends
    the same way for the guest (power pulled), and Proxmox's qmeventd cleans
    up a QEMU that exited without a guest shutdown (`qm cleanup`), as after
    a guest crash.  Stopping each VM with `qm stop` in turn, on pve1 with the
    host swapping (0.90.76), took 90, 90 and 74 s for three VMs, and the peer
    failed its own guests' I/O meanwhile.  Returns how many processes were
    found."""
    holders = mount_holders(mnt)
    vms = qemu_vmids(holders)
    t0 = time.time()
    for pid, comm in sorted(holders.items()):
        try:
            os.kill(pid, 9)
        except OSError:
            continue
        if pid in vms:
            log("%s: killed VM %s (QEMU pid %d), whose disk is on the shut-down %s"
                % (res, vms[pid], pid, mnt))
        else:
            log("%s: killed %s (pid %d), which held the shut-down %s open" % (res, comm, pid, mnt))
    if not holders:
        return 0
    left = holders
    while left and time.time() - t0 < REJOIN_HOLDER_EXIT_S:
        time.sleep(0.5)
        left = mount_holders(mnt)
    if left:
        log("%s: %d of the %d processes killed still hold the shut-down %s after %.1f s: %s"
            % (res, len(left), len(holders), mnt, time.time() - t0,
               " ".join("%s(%d)" % (c, p) for p, c in sorted(left.items()))), crit=True)
    else:
        log("%s: the %d processes that held the shut-down %s are gone (%.1f s)"
            % (res, len(holders), mnt, time.time() - t0))
    return len(holders)


def rejoin_take_every_mount_off(res, dev, mnt):
    """rejoin_unmount_all=1: every MXFS mount of `dev` in this namespace, noted
    before any is touched, unmounted the last made first (each in the rounds
    the unit's mount point gets: what holds it stopped, a bounded unmount),
    then the device free (an exclusive open of it), naming every 60 s the
    other mount namespaces that still hold it, for REJOIN_HOLD_WAIT_S.

    Returns (True, the mounts to make again as binds of the remounted
    filesystem once the unit has mounted it: every one but `mnt`, the unit's),
    or (False, []) once the program's last resort, a host restart, was asked
    for."""
    mounts = mxfs_mounts_of(dev)
    t0 = time.time()
    log("%s: every MXFS mount of %s here is unmounted before the unit mounts it again, "
        "and the device must then be free: %s"
        % (res, dev, " ".join("%s(dir=%s)" % m for m in mounts) or "none listed"))
    for mp, _root in reversed(mounts):
        for attempt in range(1, REJOIN_UMOUNT_TRIES + 1):
            if mp not in [m for m, _ in mxfs_mounts_of(dev)]:
                log("%s: %s is no longer mounted from %s (unmounted by someone else)"
                    % (res, mp, dev))
                break
            stop_holders(res, mp)
            rc = bounded_umount(mp, REJOIN_UMOUNT_S)
            if rc is None:
                restart_host("the unmount of the shut-down %s did not finish in %d s"
                             % (mp, REJOIN_UMOUNT_S))
                return False, []
            if rc == 0:
                log("%s: unmounted %s" % (res, mp))
                break
            log("%s: umount of the shut-down %s refused (rc=%d, round %d of %d)"
                % (res, mp, rc, attempt, REJOIN_UMOUNT_TRIES), crit=True)
            time.sleep(5)
        else:
            restart_host("the shut-down %s could not be unmounted in %d rounds (something "
                         "this program cannot stop holds it)" % (mp, REJOIN_UMOUNT_TRIES))
            return False, []
    t1 = time.time()
    said = 0.0
    while not dev_free(dev):
        if time.time() - t1 >= REJOIN_HOLD_WAIT_S:
            restart_host("%s is still held by the shut-down filesystem %d s after every mount "
                         "of it here was gone; held by: %s"
                         % (dev, REJOIN_HOLD_WAIT_S, other_ns_holders(dev)))
            return False, []
        if time.time() - said >= 60:
            log("%s: %s is still held by the shut-down filesystem after every mount of it here "
                "is gone, so a mount now would be handed that filesystem again; waiting for "
                "mounts in other namespaces: %s" % (res, dev, other_ns_holders(dev)), crit=True)
            said = time.time()
        time.sleep(2)
    log("%s: %s is free %.1f s into the rejoin" % (res, dev, time.time() - t0))
    return True, [(mp, root) for mp, root in mounts if mp != mnt]


def remount_binds(res, mnt2, binds):
    """The mounts rejoin_take_every_mount_off took off besides the unit's,
    made again in the order they were made, each as a bind of the remounted
    filesystem's directory it showed (its source names no device a mount of
    its own could use)."""
    for mp, root in binds:
        src = mnt2.rstrip("/") + ("" if root == "/" else root)
        rc, _ = run(["mount", "--bind", src, mp], timeout=30)
        if rc == 0:
            log("%s: bind-mounted %s on %s again" % (res, src, mp))
        else:
            log("%s: bind mount of %s on %s refused (rc=%d)" % (res, src, mp, rc), crit=True)


def cmd_rejoin(res):
    """Bring this node's shut-down MXFS mount of `res` back (see
    SHUTDOWN_ATTR_FMT): stop what holds it, unmount it, restart the unit and,
    once its boot program has mounted it again, start the on-boot guests.
    With rejoin_unmount_all=1 every mount of the device here comes off first
    and the device must be free (rejoin_take_every_mount_off), and the other
    mounts are made again as binds once the unit has mounted it."""
    dev = drbd_device(res)
    mnt = mxfs_mounted_on(dev)
    if not mnt or not mount_shut_down(dev):
        log("%s: rejoin: no shut-down MXFS mount of %s here; nothing to do" % (res, dev or "?"))
        return 0
    # The unit's own mount is the one at its MOUNTPOINT.  /proc/mounts lists
    # every mount of the device, a holder's bind or another tool's mount
    # included, and the first of them is not necessarily the unit's: taken for
    # it, the wait below read a holder that outlived the unmount as the unit's
    # new mount, still shut down, while no new mount had been made (lapq_dhr5
    # lap 11, D-REJOIN-MOUNTS-AGAIN-WHILE-ANOTHER-MOUNT-HOLDS-THE-SHUT-DOWN-
    # SUPERBLOCK).
    unit_mnt = unit_mountpoint(res)
    if unit_mnt and mxfs_mounted_at(dev, unit_mnt):
        mnt = unit_mnt
    want = unit_mnt or mnt
    times = rejoin_times(res)
    if len(times) >= REJOIN_MAX:
        log("%s: %s has shut down again and has been rejoined %d times in the last %d s; "
            "it stays down until an operator restarts mxfs-drbd@%s (the kernel log says why "
            "each shut down)" % (res, mnt, len(times), REJOIN_WINDOW_S, res), crit=True)
        return 1
    durable_write(REJOIN_RECORD_FMT % res, "".join("%.3f\n" % t for t in times + [time.time()]))
    log("%s: the MXFS mount %s on %s has shut down (withdrawn from the cluster; the kernel "
        "log says why) and every access to it fails.  Rejoining (%d of at most %d in %d s): "
        "stopping what holds it, unmounting it, and restarting mxfs-drbd@%s, which mounts it "
        "again once DRBD and the peer allow" % (res, dev, mnt, len(times) + 1, REJOIN_MAX,
                                               REJOIN_WINDOW_S, res), crit=True)
    binds = []
    if rejoin_unmount_all():
        ok, binds = rejoin_take_every_mount_off(res, dev, mnt)
        if not ok:
            return 1
    else:
        for attempt in range(1, REJOIN_UMOUNT_TRIES + 1):
            stop_holders(res, mnt)
            rc = bounded_umount(mnt, REJOIN_UMOUNT_S)
            if rc is None:
                restart_host("the unmount of the shut-down %s did not finish in %d s"
                             % (mnt, REJOIN_UMOUNT_S))
                return 1
            if rc == 0:
                break
            log("%s: umount of the shut-down %s refused (rc=%d, round %d of %d)"
                % (res, mnt, rc, attempt, REJOIN_UMOUNT_TRIES), crit=True)
            time.sleep(5)
        else:
            restart_host("the shut-down %s could not be unmounted in %d rounds (something "
                         "this program cannot stop holds it)" % (mnt, REJOIN_UMOUNT_TRIES))
            return 1
    log("%s: unmounted the shut-down %s; restarting mxfs-drbd@%s" % (res, mnt, res))
    unit = "mxfs-drbd@%s.service" % res
    rc, _ = run(["systemctl", "restart", "--no-block", unit], timeout=30)
    if rc != 0:
        log("%s: systemctl restart %s failed (rc=%d)" % (res, unit, rc), crit=True)
        return 1
    # The boot program bounds each of its own waits; this only follows it.  A
    # restart passes through deactivating, and can read inactive for a moment
    # between its stop and its start, so only failed, or inactive on two
    # passes running, means the unit ended.
    idle = False
    while True:
        time.sleep(GUARD_INTERVAL_S)
        # only a mount at the unit's mount point is the unit's new mount
        if mxfs_mounted_at(dev, want) and mount_shut_down(dev):
            # this run ends, so the guard can start the next one if it may
            log("%s: %s was mounted again and has shut down again" % (res, want), crit=True)
            return 1
        if mxfs_mounted_at(dev, want):
            remount_binds(res, want, binds)
            log("%s: rejoined: %s is mounted again" % (res, want), crit=True)
            start_onboot_guests(res, want)
            return 0
        rc, out = run(["systemctl", "is-active", unit], timeout=10)
        state = out.strip()
        if state == "failed" or (state == "inactive" and idle):
            log("%s: mxfs-drbd@%s ended %s without mounting %s; its journal says why"
                % (res, res, state, want), crit=True)
            return 1
        idle = state == "inactive"


def watch_mounts(said):
    """One guard pass over this node's MXFS-on-DRBD mounts: start a rejoin
    for each that has shut down, unless one is running already or the
    resource has used its rejoins (said once every ten minutes)."""
    for res in active_resources():
        dev = drbd_device(res)
        if not mxfs_mounted_on(dev) or not mount_shut_down(dev):
            continue
        if len(rejoin_times(res)) >= REJOIN_MAX:
            if time.time() - said.get(res, 0) > 600:
                log("%s: the MXFS mount of %s has shut down and its rejoins are used up "
                    "(%d in %d s); it stays down until an operator restarts mxfs-drbd@%s"
                    % (res, dev, REJOIN_MAX, REJOIN_WINDOW_S, res), crit=True)
                said[res] = time.time()
            continue
        # One rejoin at a time: systemd refuses a second unit of that name
        # while the first is loaded.
        unit = REJOIN_UNIT_FMT % res
        rc, out = run(["systemctl", "is-active", unit], timeout=10)
        if out.strip() in ("active", "activating"):
            continue
        rc, _ = run(["systemd-run", "--no-block", "--collect", "--unit=" + unit,
                     os.path.realpath(sys.argv[0]), "rejoin", res], timeout=15)
        log("%s: the MXFS mount of %s has shut down; %s" % (
            res, dev, "rejoining it (unit %s)" % unit if rc == 0 else
            "the rejoin could not be launched (systemd-run rc=%d)" % rc), crit=True)


def cmd_guard():
    """Keep every inhibit's isolation in place (it does not survive a reboot
    on its own), release an inhibit once the peer's evidence holds, and
    rejoin an MXFS mount that has shut down."""
    last = {}
    said = {}
    while True:
        try:
            watch_mounts(said)
        except Exception as e:
            log("guard: rejoin watch: %s" % e, crit=True)
        for inh in all_inhibits():
            res = inh["resource"]
            try:
                rf = runfence(res)
                if rf is not None:
                    # An offline run's fence: no disconnect, no release (which
                    # connects), no isolation change until the record is gone.
                    why = runfence_why(res, rf)
                    if last.get(res) != why:
                        log("guard: %s: %s" % (res, why))
                        last[res] = why
                    continue
                if not nft_present(res):
                    nft_apply(res, inh["peer_addr"], int(inh["drbd_port"]))
                    log("re-applied the isolation of %s for %s (episode %s)"
                        % (inh["peer"], res, inh["episode"]), crit=True)
                if cstate(res) not in ("StandAlone", "Unconfigured", ""):
                    run(["drbdadm", "disconnect", res], timeout=15)
                ok, why = peer_evidence(res, inh["peer"], inh["peer_addr"])
                if ok and own_mount_pending(res):
                    ok, why = False, own_mount_pending(res)
                if ok:
                    release(inh, why)
                elif last.get(res) != why:
                    log("holding %s out (episode %s): %s" % (inh["peer"], inh["episode"], why))
                    last[res] = why
            except Exception as e:
                log("guard: %s: %s" % (res, e), crit=True)
        time.sleep(GUARD_INTERVAL_S)


# ---------------------------------------------------------------------- boot

def sd_notify(state):
    """Report to systemd (the unit is Type=notify); nothing when not run by it."""
    addr = os.environ.get("NOTIFY_SOCKET", "")
    if not addr:
        return
    if addr.startswith("@"):
        addr = "\0" + addr[1:]
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as s:
            s.connect(addr)
            s.sendall(state.encode())
    except OSError:
        pass


def guest_wait_s():
    """How long the guests' start waits for this mount at boot.  The unit
    reports ready when the mount is done, and Proxmox starts its on-boot
    guests (pve-guests) and HA services (pve-ha-lrm) only after that; past
    this bound it reports ready anyway, so guests on local storage are not
    held while the peer is down, and the on-boot guests that need this mount
    are started once it is done (start_onboot_guests)."""
    try:
        return max(0, int(os.environ.get("GUEST_WAIT", "300")))
    except ValueError:
        return 300


def start_onboot_guests(res, mountpoint):
    """The mount came after Proxmox's boot-time start of guests: start the
    on-boot guests now, with the same call that start makes (it skips guests
    already running).  It runs as its own transient unit, so its progress is
    in the journal and the task log, and this step does not wait on it."""
    rc, _ = run(["systemctl", "is-active", "--quiet", "pve-guests.service"], timeout=10)
    if rc != 0 or not os.path.exists("/usr/bin/pvesh"):
        return
    rc, _ = run(["systemd-run", "--no-block", "--collect",
                 "--unit=mxfs-drbd-onboot-%s" % res,
                 "/usr/bin/pvesh", "--nooutput", "create", "/nodes/localhost/startall"],
                timeout=15)
    log("%s: %s was mounted after the boot-time start of guests; %s" % (
        res, mountpoint,
        "starting the on-boot guests that could not start without it "
        "(unit mxfs-drbd-onboot-%s)" % res if rc == 0 else
        "the start of the on-boot guests could not be launched (systemd-run rc=%d)" % rc),
        crit=rc != 0)


def write_boot_state(res, state):
    path = BOOT_STATE_FMT % res
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path + ".tmp", "w") as fh:
            fh.write("%s pid=%d boot=%s\n" % (state, os.getpid(), boot_id()))
        os.replace(path + ".tmp", path)
    except OSError:
        pass


class Boot:
    """One run of `boot`: when it started, and whether systemd has been told
    the guests may start without the mount (GUEST_WAIT)."""

    def __init__(self, res, mountpoint):
        self.res = res
        self.mountpoint = mountpoint
        self.t0 = time.time()
        self.ready = False

    def ready_if_due(self, status):
        if not self.ready and time.time() - self.t0 >= guest_wait_s():
            self.ready = True
            log("%s: the start of guests no longer waits for %s (%d s); on-boot "
                "guests that need it start once it is mounted"
                % (self.res, self.mountpoint, guest_wait_s()))
            sd_notify("READY=1\nSTATUS=%s" % status)

    def exclude_outdated_peer(self):
        """The survivor's standing after a restart, from DRBD's own record.
        A node that excluded its peer and later released it (the peer
        answered with no MXFS, then never connected), or whose peer left
        cleanly (a departing Secondary outdates itself), holds no inhibit;
        DRBD's metadata still says which replica is the newest.  A node that
        attaches UpToDate/Outdated is that replica's holder: the peer's disk
        is Outdated or Inconsistent until it resyncs from this one, DRBD
        refuses to promote it without --force, and the fence-peer handler
        refuses to promote it while it is disconnected.  The flag is set by
        excluding the peer or by the peer departing, and cleared by the next
        connection -- but DRBD writes it to disk only after the state change
        (after_state_ch), so a crash in between can leave it set on a node
        whose peer has since resynced and carried on.  It is therefore acted
        on only by participant 0, the one node the tie-break lets carry on
        alone: participant 1 never continues without participant 0, so
        participant 0's replica holds every write the pair acknowledged
        whenever it is the one restarting.  When no connection comes within
        ALONE_GRACE_S, participant 0 excludes the peer exactly as the
        fence-peer winner excludes it and mounts as the survivor.  Returns
        the inhibit, or None when the ordinary path decides (the peer
        connected, DRBD does not hold it Outdated, or this is participant
        1)."""
        cs, ds = cstate(self.res), dstate(self.res)
        if ds != "UpToDate/Outdated" or cs not in DISCONNECTED:
            return None
        ep = drbd_endpoints(self.res)
        if not ep:
            log("%s: DRBD holds the peer Outdated, but the resource is not two IPv4 "
                "endpoints including this host; waiting for the peer" % self.res, crit=True)
            return None
        me, my_addr, _, peer, peer_addr, drbd_port = ep
        if fence_authority() != "tiebreak":
            # DRBD's record can be stale (set before a crash, the peer
            # resynced and carried on since), and only the tie-break makes it
            # safe to act on: participant 1 never carries on alone.  Under the
            # vote either node may have, so neither takes the pair alone on
            # the record; a node that won holds its own exclusion instead.
            log("%s: DRBD's record holds %s Outdated, but under authority=%s %s may have "
                "carried on alone since that record was written; waiting for it to "
                "connect" % (self.res, peer, fence_authority(), peer))
            return None
        if participant_index(my_addr, peer_addr) != 0:
            log("%s: DRBD's record holds %s Outdated, but this node (%s) is participant 1, "
                "which never takes the pair alone; waiting for %s to connect"
                % (self.res, peer, me, peer))
            return None
        t0 = time.time()
        while True:
            cs, ds = cstate(self.res), dstate(self.res)
            if ds != "UpToDate/Outdated" or cs not in DISCONNECTED:
                return None
            if time.time() - t0 >= ALONE_GRACE_S:
                break
            self.ready_if_due("waiting for DRBD %s's peer (%s, %s)" % (self.res, cs, ds))
            time.sleep(2)
        nft_apply(self.res, peer_addr, drbd_port)
        run(["drbdadm", "disconnect", self.res], timeout=15)
        cs, ds = cstate(self.res), dstate(self.res)
        if cs != "StandAlone" or ds not in ("UpToDate/Outdated", "UpToDate/Inconsistent"):
            # The peer connected as the isolation went in: let it resync.
            nft_remove(self.res)
            run(["drbdadm", "connect", self.res], timeout=15)
            log("%s: DRBD changed while %s was being isolated (%s, %s); waiting for "
                "it instead" % (self.res, peer, cs, ds))
            return None
        episode = exclude(self.res, peer, peer_addr, drbd_port,
                          "agent=self participant=%s reason=peer-outdated-at-boot"
                          % participant_index(my_addr, peer_addr))
        log("DRBD %s: this node (%s) holds the newest replica -- DRBD's record holds %s "
            "Outdated, and DRBD does not promote it until it has resynced from this node "
            "-- and %s did not connect within %d s. %s is excluded (episode %s) and this "
            "node mounts alone; %s rejoins once it reports no live MXFS and DRBD not "
            "Primary." % (self.res, me, peer, peer, ALONE_GRACE_S, peer, episode, peer),
            crit=True)
        return read_inhibit(self.res)

    def wait_connected(self):
        said = 0
        while True:
            # An isolation with no inhibit claims nothing: exclude() puts the
            # isolation in first, so a crash before the inhibit leaves one,
            # and so does dropping an earlier version's inhibit.  It would
            # keep DRBD from ever connecting.
            if read_inhibit(self.res) is None and nft_present(self.res):
                nft_remove(self.res)
                log("%s: removed an isolation of the peer that no exclusion holds" % self.res)
            cs = cstate(self.res)
            rc, ds = run(["drbdadm", "dstate", self.res], timeout=10)
            ds = ds.strip()
            if cs == "Connected" and ds == "UpToDate/UpToDate":
                return
            if time.time() - said > 60:
                log("%s: waiting to mount %s until DRBD is Connected and both disks are "
                    "UpToDate (now %s, %s)" % (self.res, self.mountpoint, cs, ds))
                said = time.time()
            self.ready_if_due("waiting for DRBD %s (%s, %s)" % (self.res, cs, ds))
            time.sleep(2)

    def wait_participant0(self):
        """Participant 1 promotes only once participant 0 has MXFS mounted, or
        once participant 0's boot program has not been running for
        NOT_STARTING_GRACE_S.  After both nodes crashed, the first mount
        recovers both old incarnations, and proving them ended needs the
        other node Secondary (fence kind 27): two nodes promoting at once
        would leave neither able to.  This is ordering for liveness only;
        the module refuses an unsafe mount whatever the order."""
        ep = drbd_endpoints(self.res)
        if not ep:
            return
        me, my_addr, _, peer, peer_addr, _ = ep
        if participant_index(my_addr, peer_addr) != 1:
            return
        said, last, idle_since = 0, None, None
        while True:
            f, why = peer_facts(self.res, peer, peer_addr)
            if f is not None:
                if f["MOUNTS"] != "0":
                    log("%s: %s (participant 0) has MXFS mounted; mounting here"
                        % (self.res, peer))
                    return
                if f["BOOTLIVE"] != "1":
                    idle_since = idle_since or time.time()
                    if time.time() - idle_since >= NOT_STARTING_GRACE_S:
                        log("%s: %s (participant 0) is not starting MXFS (boot program: "
                            "%s); mounting here" % (self.res, peer, f["BOOTSTATE"].split()[0]))
                        return
                else:
                    idle_since = None
                why = "%s is %s, its boot program %s" % (
                    peer, f["ROLE"], f["BOOTSTATE"].split()[0])
            if why != last or time.time() - said > 60:
                log("%s: waiting to mount %s until %s (participant 0) has mounted it or "
                    "is not starting it (%s)" % (self.res, self.mountpoint, peer, why))
                said, last = time.time(), why
            self.ready_if_due("waiting for %s to mount first" % peer)
            time.sleep(5)

    def wait_peer_recovered(self):
        """Promote only once a peer with MXFS mounted owes no recovery.

        When this node's previous incarnation died or withdrew, the mounted
        peer recovers it, and it can prove that incarnation ended only while
        this node is DRBD Secondary on a connected link (fence kind
        DRBD_PEER_SECONDARY_V1).  A node that promotes as soon as both disks
        are UpToDate holds that proof off.  The peer cannot replay the old
        journal slice, and this node's own mount, which waits for that replay,
        is refused at its bound.  On 2026-10-06 the withdraw-p1 rejoin on both
        pairs mounted only after a refused mount had stepped the node down
        (pve9-1 5.5 min, pve2 73 s), and the peer certified in that window.

        Waits while the peer answers that it has MXFS mounted and that its
        mount still counts a slot other than its own (other_slots_held, which
        includes recovery_pending), for at most PEER_RECOVERY_WAIT_S.
        recovery_pending alone was not enough: a node back before its old
        incarnation was declared dead found nothing owed yet and promoted
        (nested pair 2026-10-07: its unmount was stuck in the kernel, its
        heartbeat ran until the reset, it booted again in 15 s, and its first
        mount failed after 2 min).  A clean departure leaves no slot, so the
        count is 0 at once.  No answer, no mount there, or a module without the
        attribute (then recovery_pending as before): the mount goes ahead, and
        the module's own barrier decides."""
        ep = drbd_endpoints(self.res)
        if not ep:
            return
        _, _, _, peer, peer_addr, _ = ep
        t0, said = time.time(), 0
        while True:
            f, why = peer_facts(self.res, peer, peer_addr)
            if f is None:
                if said:
                    log("%s: no answer from %s (%s); promoting" % (self.res, peer, why))
                return
            held = f.get("OTHERSLOTS", "none")
            if held == "none":
                owed = f.get("RECOVERY", "none") == "1"
            else:
                owed = held != "0"
            if f["MOUNTS"] == "0" or not owed:
                if said:
                    log("%s: %s has recovered this node's previous incarnation (%d s); "
                        "promoting" % (self.res, peer, time.time() - t0))
                return
            if time.time() - t0 >= PEER_RECOVERY_WAIT_S:
                log("%s: %s still owes a recovery after %d s; promoting anyway, and the "
                    "module decides whether this mount may proceed"
                    % (self.res, peer, PEER_RECOVERY_WAIT_S), crit=True)
                return
            if not said or time.time() - said > 60:
                log("%s: staying Secondary until %s has recovered this node's previous "
                    "incarnation: it can prove that incarnation ended only while this "
                    "node is Secondary" % (self.res, peer))
                said = time.time()
            self.ready_if_due("waiting for %s to recover this node's previous incarnation"
                              % peer)
            time.sleep(2)


OFFLINE_DIR = "/var/lib/mxfs/offline"


def offline_by_admin(res):
    """The marker `mxfs_admin offline` left for this resource's volume, or
    None.  The admin took it out of service on this node, and only
    `mxfs_admin online` brings it back."""
    try:
        names = os.listdir(OFFLINE_DIR)
    except OSError:
        return None
    for name in names:
        if name.startswith("."):
            continue
        try:
            with open(os.path.join(OFFLINE_DIR, name)) as f:
                mark = dict(l.split("=", 1) for l in f.read().splitlines() if "=" in l)
        except OSError:
            continue
        if mark.get("drbd") == res:
            return mark
    return None


# An offline MeshXFS tool's run fence (tools/mxfs_offline.h, THE DRBD RUN FENCE):
# chk_mxfs -y, mkfs_mxfs, resize_mxfs and mxfs_admin take the resource's link down
# for their run, block the peer's ports, and name the run here.  StandAlone refuses
# only connections that come in: a connect made on this host would let the peer
# resync, be promoted and write onto the replica the run is rewriting -- and this
# script's own boot and guard connect exactly a node that is StandAlone with the
# peer Outdated (fresh-context review of the run fence, F1).  So while the record
# exists the resource is left alone: the run reconnects it when it ends, and a
# takeover of a stopped run (chk_mxfs -y -r, mkfs_mxfs -f, resize_mxfs -r) lifts a
# stopped run's fence and removes the record.
RUNFENCE_FMT = os.path.join(STATE_DIR, "drbd-runfence.%s")


def runfence(res):
    """The run-fence record of `res` as a dict, or None.  A record that cannot be
    read is still a record: the resource is left alone."""
    try:
        with open(RUNFENCE_FMT % res) as fh:
            return dict(l.strip().split("=", 1) for l in fh
                        if "=" in l and not l.startswith("#"))
    except FileNotFoundError:
        return None
    except (OSError, ValueError):
        return {}


def runfence_why(res, rf):
    """What holds `res`, for the log: a run that is running, or a stopped run's
    fence waiting for its takeover."""
    who = "%s on %s (pid %s)" % (rf.get("tool", "an offline tool"), rf.get("device", "?"),
                                 rf.get("pid", "?"))
    live = False
    try:
        pid = int(rf.get("pid", "0"))
        if pid > 0 and rf.get("boot", "") == boot_id().replace("-", ""):
            os.kill(pid, 0)
            live = True
    except (ValueError, OSError):
        live = False
    if live:
        return ("an offline MeshXFS run, %s, holds DRBD %s's link down for its run; it is "
                "left alone until the run reconnects it (%s)" % (who, res, RUNFENCE_FMT % res))
    return ("a stopped offline MeshXFS run's DRBD fence stands on %s (%s, %s): the link is "
            "left alone for the run's takeover on this host -- chk_mxfs -y -r, mkfs_mxfs -f "
            "or resize_mxfs -r on %s, with the resource attached and primary but NOT "
            "connected (after a reboot: 'drbdadm new-resource %s', 'drbdadm new-minor %s', "
            "'drbdadm attach %s' and 'drbdadm primary %s' first; never 'drbdadm up', which "
            "connects, and the peer then resyncs and can be promoted over the stopped run's "
            "volume) -- which lifts the fence and removes the record"
            % (res, who, RUNFENCE_FMT % res, rf.get("device", "the device"), res, res, res,
               res))


def cmd_boot(res, mountpoint):
    """Bring the resource up and mount it, only in a state the module admits:
    connected with both disks UpToDate, or the survivor of an exclusion --
    which participant 0 becomes when its DRBD record holds the peer Outdated
    and the peer does not connect (Boot.exclude_outdated_peer).  Never
    promotes a disconnected node that holds no exclusion of its peer: that is
    how a restarted loser would come back on stale data.  Connected,
    participant 1 waits for participant 0 to mount first, and a refused mount
    steps down to Secondary and is retried, so the other node can recover the
    pair first."""
    b = Boot(res, mountpoint)
    dev = drbd_device(res)
    if mxfs_mounted_on(dev):
        sd_notify("READY=1\nSTATUS=%s mounted" % mountpoint)
        return 0
    mark = offline_by_admin(res)
    if mark:
        log("%s: not bringing it up or mounting %s: taken offline on this node by "
            "mxfs_admin (%s/%s); `mxfs_admin online %s` brings it back"
            % (res, mountpoint, OFFLINE_DIR, mark.get("uuid", "?"), mark.get("device", dev)))
        sd_notify("READY=1\nSTATUS=offline (mxfs_admin)")
        return 0
    rf = runfence(res)
    if rf is not None:
        # Before anything that could connect, exclude or promote: the run's
        # fence holds the peer out only while nothing here touches the link.
        log("%s: not bringing it up, connecting or mounting %s: %s"
            % (res, mountpoint, runfence_why(res, rf)), crit=True)
        sd_notify("READY=1\nSTATUS=held by an offline run's DRBD fence")
        return 0
    promoters = outside_promoters(res)
    if promoters:
        write_boot_state(res, "refused")
        log("%s: not mounting %s: besides MeshXFS, %s %s DRBD %s or its device. MeshXFS "
            "has to be the only thing that promotes it and mounts it: a node that comes "
            "back stays Secondary until its peer has recovered it, and after both nodes "
            "went down the first mount needs its peer Secondary, which another promoter "
            "never allows, so the mount would be refused at every attempt. Take DRBD "
            "and the mount out of that (docs/drbd-setup.md), then `systemctl restart "
            "mxfs-drbd@%s`." % (res, mountpoint, "; and ".join(promoters),
                                "manage" if len(promoters) > 1 else "manages", res, res),
            crit=True)
        sd_notify("STATUS=refused: something besides MeshXFS manages DRBD %s" % res)
        return 1
    write_boot_state(res, "starting")
    inh = read_inhibit(res)
    ep = drbd_endpoints(res)
    if inh and ep and participant_index(ep[1], ep[4]) == 1 and fence_authority() == "tiebreak":
        # Under the tie-break only participant 0 ever excludes; this inhibit
        # is an earlier version's (or a vote's, the pair since switched back
        # to the tie-break) and authorises nothing.  Its isolation would keep DRBD
        # from connecting, and connecting is how this node gets back in:
        # DRBD's handshake decides which replica is the newer.  The inhibit
        # goes first, so the guard stops re-applying the isolation, and
        # wait_connected removes the isolation left without one.
        os.unlink(INHIBIT_FMT % res)
        append_record(res, record_line(res, inh["peer_addr"], inh["peer"], "DROPPED",
                                       "episode=%s participant=1" % inh["episode"]))
        log("%s: dropped this node's exclusion of %s (episode %s): participant 1 never "
            "takes the pair alone; waiting for %s to connect"
            % (res, inh["peer"], inh["episode"], inh["peer"]), crit=True)
        inh = None
    if inh:
        nft_apply(res, inh["peer_addr"], int(inh["drbd_port"]))
    # The module before the link.  Loading it holds the CPU it runs on for
    # most of a second while the kernel patches its code, and DRBD gives up on
    # a link whose PingAck is 0.5 s late from threads pinned to one CPU: a load
    # with links up has cost links, and under this authority a host.  The
    # packages load it at boot (modules-load.d); a unit started later, after
    # an unload, loads it here, before this resource's link comes up.
    if not os.path.isdir("/sys/module/mxfs"):
        rc, _ = run(["modprobe", "mxfs"], timeout=60)
        if rc != 0:
            log("%s: modprobe mxfs failed (rc=%d); the mount loads it, with the link up"
                % (res, rc), crit=True)
    if cstate(res) == "":
        run(["drbdadm", "up", res], timeout=30, check=True)
    if not inh:
        inh = b.exclude_outdated_peer()
    if inh:
        run(["drbdadm", "disconnect", res], timeout=15)
        log("%s: this node holds %s excluded (episode %s); mounting as the survivor"
            % (res, inh["peer"], inh["episode"]))
    os.makedirs(mountpoint, exist_ok=True)
    backoff = MOUNT_RETRY_FIRST_S
    for attempt in range(1, MOUNT_ATTEMPTS + 1):
        if not inh:
            write_boot_state(res, "waiting")
            b.wait_connected()
            b.wait_participant0()
            b.wait_connected()
            if not role(res).startswith("Primary"):
                b.wait_peer_recovered()
        write_boot_state(res, "mounting")
        # The promotion can race the link: lost after the wait above, it goes
        # through the fence-peer handler, which refuses a promotion without
        # an exclusion of the peer.  That is a failed attempt like a refused
        # mount, never the end of the boot.  So is a mount past its bound:
        # raised out of here, it ended the whole boot with this node still
        # Primary, which keeps the peer from recovering.  mount(8)'s own
        # message carries the module's reason for a refusal.
        rc, what = 0, "mount of %s on %s" % (dev, mountpoint)
        if not role(res).startswith("Primary"):
            what = "promotion of %s" % res
            try:
                p = subprocess.run(["drbdadm", "primary", res], stdin=subprocess.DEVNULL,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
                rc, err = p.returncode, " ".join(p.stderr.decode(errors="replace").split())
            except subprocess.TimeoutExpired:
                rc, err = 124, "no answer in 60 s"
        if rc == 0:
            what = "mount of %s on %s" % (dev, mountpoint)
            try:
                p = subprocess.run(["mount", "-t", "mxfs", dev, mountpoint],
                                   stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE, timeout=MOUNT_TIMEOUT_S)
                rc, err = p.returncode, " ".join(p.stderr.decode(errors="replace").split())
            except subprocess.TimeoutExpired:
                rc, err = 124, "no answer in %d s" % MOUNT_TIMEOUT_S
        if rc == 0:
            break
        log("%s: %s failed (rc=%d, attempt %d of %d): %s"
            % (res, what, rc, attempt, MOUNT_ATTEMPTS,
               err or "the reason is in the kernel log (dmesg | grep -E 'mxfs|drbd')"), crit=True)
        cause = peer_primary_without_us(res)
        if cause:
            log("%s: %s" % (res, cause), crit=True)
        if inh or attempt == MOUNT_ATTEMPTS:
            write_boot_state(res, "failed")
            return 1
        # Step down so the peer, if it is starting too, can mount first.
        rc, _ = run(["drbdadm", "secondary", res], timeout=30)
        write_boot_state(res, "retrying")
        log("%s: stepped down to Secondary (rc=%d); mounting again in %d s"
            % (res, rc, backoff))
        until = time.time() + backoff
        while time.time() < until:
            b.ready_if_due("retrying the mount of %s" % mountpoint)
            time.sleep(2)
        backoff = min(backoff * 2, MOUNT_RETRY_MAX_S)
    write_boot_state(res, "mounted")
    log("%s: mounted %s on %s" % (res, dev, mountpoint))
    sd_notify("READY=1\nSTATUS=%s mounted" % mountpoint)
    if b.ready:
        start_onboot_guests(res, mountpoint)
    return 0


def cmd_stop(res, mountpoint):
    """A clean departure: unmount MXFS from the resource's device, then step
    down and take the resource down, so the peer carries on.  Whether MXFS is
    mounted is read from /proc/mounts, never from stat(2) on the mountpoint:
    a withdrawn or recovery-blocked MXFS mount answers stat with ESTALE or
    EIO, and `mountpoint -q` then calls it unmounted.  Measured on pve1: the
    unit's stop skipped the umount of such a mount, `drbdadm secondary` and
    `down` failed under it, and the unit still reported itself stopped."""
    dev = drbd_device(res)
    mnt = mxfs_mounted_on(dev)
    if mnt:
        # Bounded without waiting on the child: subprocess.run kills a timed-out
        # umount and then waits for it, and an unmount stuck in the kernel never
        # dies, so the stop sat there until systemd killed it at its own 180 s
        # and this line was never logged (pve1, 2026-10-07).
        t0 = time.time()
        busy = 0
        while True:
            rc = bounded_umount(mnt, max(1, 170 - int(time.time() - t0)))
            if rc != UMOUNT_BUSY_RC:
                break
            busy += 1
            holders = mount_holders(mnt)
            last = time.time() - t0 >= STOP_BUSY_RETRY_S
            if busy == 1 or last:
                log("%s: umount of %s refused busy (attempt %d, %.1f s): %s" % (
                    res, mnt, busy, time.time() - t0,
                    " ".join("%s(%d)" % (c, p) for p, c in sorted(holders.items()))
                    if holders else "no process holds it (a reference inside the kernel)"),
                    crit=last)
            if last:
                break
            time.sleep(1)
        if busy and rc == 0:
            log("%s: umount of %s succeeded on attempt %d after %.1f s" % (
                res, mnt, busy + 1, time.time() - t0))
        if rc is None:
            log("%s: umount of %s has not returned in 170 s: it is stuck in the kernel; "
                "DRBD stays Primary under it, so the peer will treat this node's departure "
                "as a loss" % (res, mnt), crit=True)
            return 1
        if rc != 0:
            log("%s: umount of %s failed (rc=%d); DRBD stays Primary under it, so the "
                "peer will treat this node's departure as a loss" % (res, mnt, rc), crit=True)
            return 1
        log("%s: unmounted %s" % (res, mnt))
    elif mountpoint and os.path.ismount(mountpoint):
        log("%s: %s is mounted but not from %s; left alone" % (res, mountpoint, dev))
    rc, _ = run(["drbdadm", "secondary", res], timeout=30)
    if rc != 0:
        log("%s: drbdadm secondary failed (rc=%d)" % (res, rc), crit=True)
        return 1
    run(["drbdadm", "down", res], timeout=30)
    return 0


def main():
    a = sys.argv[1:]
    try:
        if a[:1] == ["fence-peer"]:
            return cmd_fence_peer()
        if len(a) in (2, 3) and a[0] == "status":
            return cmd_status(*a[1:])
        if len(a) == 3 and a[0] == "fence":
            return cmd_fence(a[1], a[2])
        if len(a) >= 3 and a[0] == "release":
            return cmd_release(a[1], a[2])
        if a == ["guard"]:
            return cmd_guard()
        if len(a) == 3 and a[0] == "boot":
            return cmd_boot(a[1], a[2])
        if len(a) == 3 and a[0] == "stop":
            return cmd_stop(a[1], a[2])
        if len(a) == 2 and a[0] == "rejoin":
            return cmd_rejoin(a[1])
    except Exception as e:
        log("%s: %s" % (" ".join(a), e), crit=True)
        return 1
    print(__doc__.split("Subcommands:")[1], file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
