#!/usr/bin/env python3
"""tests/offline_mark_write.py <device> <tool> <host> [wipe] [edit] [key=value ...] -- TEST ONLY: mark an MXFS volume's primary superblock the way an
offline run on another host leaves it when it stops (tools/mxfs_offline.h: sb_inprogress set, an owner record).

The mark a run on ANOTHER host leaves cannot be made on this host by running the tool here (the tool would hold the
device O_EXCL, and its owner record would name this host), so this writes it: sb_inprogress (byte 126) = 1, the owner
record at byte 384 (magic MXOFFRUN, tool code <tool>: 1 resize_mxfs, 2 chk_mxfs, 3 mxfs_admin, 4 mkfs_mxfs, pid 4242,
hostname <host>, a random host identity and boot id, so no host proves it alive or dead), and the superblock CRC
(crc32c over the sector with the field zeroed, stored little-endian at byte 224).  The sector is read and written
directly (O_DIRECT) at its own size (sb_sectsize).  Prints 'MARK_OK off=<byte offset> tool=<n> host=<host> ...'.
With a fourth argument 'wipe' the envelope (the first 4 KiB) is then zeroed: what a mkfs_mxfs run on another host leaves
when it stops after invalidating the old envelope (tools/mkfs_mxfs.c step 1b) -- the mark alone, at the sector the
format puts its primary superblock.
Used by tests/mkfs_run_exclusion_check.sh to grade mkfs_mxfs's refusal of another host's mark and its takeover with -R.

The owner proof's cases need records no run of this host can be made to leave (a clone's boot under this machine's
identity, another PID namespace of this boot, a pid since given to another process, a machine that shares this one's
machine-id under another hardware UUID), so each field can be named:
  pid=<n>             the owner's pid (default 4242)
  machine=this|random|<32 hex>   the machine-id the host identity is made from (default random; this: /etc/machine-id)
  hw=this|none|<uuid> the hardware UUID folded into the host identity, as tools/mxfs_offline.h THE HOST IDENTITY A
                      MARK CARRIES does (machine-id XOR a fixed one-to-one scramble of the UUID's 16 bytes):
                        this    this machine's (/sys/class/dmi/id/product_uuid; refused when it cannot be read)
                        none    none: the identity is the machine-id alone (what a tool that cannot read a hardware
                                UUID writes, and what every tool writes under MXFS_OFF_HOST_HARDWARE=0)
                        <uuid>  that one (36 characters, or its 32 hex digits): another machine's
                      Default: with machine=this, this machine's when this process can read it and none when it cannot
                      -- the identity a tool run here by this user writes; otherwise none.  Needs machine=.
  boot=this|random|<32 hex>      the boot id (default random; this: /proc/sys/kernel/random/boot_id)
  pidns=this|<n>      the PID namespace inode (default 0; this: /proc/self/ns/pid)
  token=<n>           the invocation token (default 0)
  start=<n>           the owner's start time in clock ticks since boot (default 0, none recorded), stored at host[32..39]
                      as tools/mxfs_offline.h THE OWNER'S START TIME does; refused for a <host> longer than 31 bytes
With 'edit' the volume's EXISTING owner record is kept and only the named fields are changed (<tool> or <host> given as
'-' are kept too; sb_inprogress is left as it is): a real stopped run's mark -- its token the one its repair journal
names -- made to read as another boot's, or as another machine's.  Used by tests/offline_writers_check.sh and
tests/chk_quarantine_repair_unit.sh.
"""
import mmap
import os
import struct
import sys
import time

OWNER_FMT = "<8sIIQ40s16sQQ16s"
HW_UUID_PATH = "/sys/class/dmi/id/product_uuid"
M64 = (1 << 64) - 1


def crc32c(data, crc=0xFFFFFFFF):
    tab = []
    for i in range(256):
        c = i
        for _ in range(8):
            c = (c >> 1) ^ 0x82F63B78 if c & 1 else c >> 1
        tab.append(c)
    for b in data:
        crc = tab[(crc ^ b) & 0xFF] ^ (crc >> 8)
    return crc


def hex16(path):
    """the 32 hex digits of a one-line identity file (dashes dropped), as 16 bytes"""
    with open(path) as f:
        return bytes.fromhex(f.read().strip().replace("-", ""))


def ident(value, this_path):
    if value == "this":
        return hex16(this_path)
    if value == "random":
        return os.urandom(16)
    b = bytes.fromhex(value)
    if len(b) != 16:
        raise ValueError("an identity is 32 hex digits")
    return b


def mix64(x):
    """tools/mxfs_offline.h mxfs_off_mix64"""
    x ^= x >> 30
    x = (x * 0xBF58476D1CE4E5B9) & M64
    x ^= x >> 27
    x = (x * 0x94D049BB133111EB) & M64
    x ^= x >> 31
    return x


def hw_scramble(hw):
    """tools/mxfs_offline.h mxfs_off_hw_scramble: 16 bytes in, 16 out, most significant byte first"""
    a = int.from_bytes(hw[:8], "big")
    b = int.from_bytes(hw[8:], "big")
    a = mix64(a)
    b = mix64(b ^ a)
    a = mix64(a ^ b)
    b = mix64(b ^ a)
    return a.to_bytes(8, "big") + b.to_bytes(8, "big")


def hw_bytes(text):
    """a hardware UUID's 16 bytes, or None for one the tools do not use (unreadable shape, all zeros, all f)"""
    digits = text.strip().lower().replace("-", "")
    if len(digits) != 32 or any(c not in "0123456789abcdef" for c in digits):
        return None
    if digits == "0" * 32 or digits == "f" * 32:
        return None
    return bytes.fromhex(digits)


def this_hw():
    try:
        with open(HW_UUID_PATH) as f:
            return hw_bytes(f.read())
    except OSError:
        return None


def host_identity(machine, hw):
    """the host identity an owner record carries: the machine-id, the hardware UUID folded in when there is one"""
    if hw is None:
        return machine
    return bytes(x ^ y for x, y in zip(machine, hw_scramble(hw)))


def main():
    args = sys.argv[1:]
    if len(args) < 3:
        print(__doc__.splitlines()[0], file=sys.stderr)
        return 2
    dev, tool_s, host_s = args[0], args[1], args[2]
    wipe = edit = False
    kv = {}
    for a in args[3:]:
        if a == "wipe":
            wipe = True
        elif a == "edit":
            edit = True
        elif "=" in a and a.split("=", 1)[0] in ("pid", "machine", "hw", "boot", "pidns", "token", "start"):
            k, v = a.split("=", 1)
            kv[k] = v
        else:
            print(__doc__.splitlines()[0], file=sys.stderr)
            return 2
    if "hw" in kv and "machine" not in kv:
        print("hw=: needs machine= (the identity is made from both)", file=sys.stderr)
        return 2
    fd = os.open(dev, os.O_RDWR | os.O_DIRECT)
    try:
        env = mmap.mmap(-1, 4096)
        os.preadv(fd, [env], 0)
        if struct.unpack_from("<I", env, 0)[0] not in (0x5346584D,):
            print("no MXFS envelope at byte 0", file=sys.stderr)
            return 1
        off = struct.unpack_from("<Q", env, 88)[0]          # xfs_data_offset
        sec = mmap.mmap(-1, 4096)
        os.preadv(fd, [sec], off)
        if sec[0:4] != b"MXSB":
            print("no primary superblock at %d" % off, file=sys.stderr)
            return 1
        ss = struct.unpack_from(">H", sec, 102)[0]
        if edit:
            magic, tool, pid, when, host, machine, pidns, token, boot = struct.unpack_from(OWNER_FMT, sec, 384)
            if magic != b"MXOFFRUN":
                print("edit: no owner record on the volume", file=sys.stderr)
                return 1
            if tool_s != "-":
                tool = int(tool_s)
            if host_s != "-":
                host = host_s.encode()[:39].ljust(40, b"\0")
        else:
            tool, pid, when = int(tool_s), 4242, int(time.time())
            host = host_s.encode()[:39].ljust(40, b"\0")
            machine, pidns, token, boot = os.urandom(16), 0, 0, os.urandom(16)
            sec[126] = 1
        hw_note = "kept" if edit else "none"
        if "pid" in kv:
            pid = int(kv["pid"])
        if "machine" in kv:
            machine = ident(kv["machine"], "/etc/machine-id")
            hw_s = kv.get("hw", "default")
            if hw_s == "none":
                hw = None
            elif hw_s == "default":
                hw = this_hw() if kv["machine"] == "this" else None
            elif hw_s == "this":
                hw = this_hw()
                if hw is None:
                    print("hw=this: %s cannot be read here, or is a placeholder" % HW_UUID_PATH, file=sys.stderr)
                    return 1
            else:
                hw = hw_bytes(hw_s)
                if hw is None:
                    print("hw=: not a hardware UUID the tools use (32 hex digits, not all zeros, not all f)",
                          file=sys.stderr)
                    return 1
            machine = host_identity(machine, hw)
            hw_note = hw.hex() if hw is not None else "none"
        if "boot" in kv:
            boot = ident(kv["boot"], "/proc/sys/kernel/random/boot_id")
        if "pidns" in kv:
            pidns = os.stat("/proc/self/ns/pid").st_ino if kv["pidns"] == "this" else int(kv["pidns"])
        if "token" in kv:
            token = int(kv["token"])
        if "start" in kv:
            # the start time rides behind the hostname's NUL, which must fall inside host[0..31]
            if b"\0" not in host[:32]:
                print("start=: the hostname leaves no room behind its NUL (32 bytes or more)", file=sys.stderr)
                return 1
            host = host[:32] + struct.pack("<Q", int(kv["start"]))
        owner = struct.pack(OWNER_FMT, b"MXOFFRUN", tool, pid, when, host, machine, pidns, token, boot)
        sec[384:384 + len(owner)] = owner
        sec[224:228] = b"\0\0\0\0"
        c = (~crc32c(bytes(sec[:ss]))) & 0xFFFFFFFF
        sec[224:228] = struct.pack("<I", c)
        w = mmap.mmap(-1, ss)
        w[:] = sec[:ss]
        if os.pwritev(fd, [w], off) != ss:
            print("short write of the superblock sector", file=sys.stderr)
            return 1
        if wipe and os.pwritev(fd, [mmap.mmap(-1, 4096)], 0) != 4096:
            print("short write of the zeroed envelope", file=sys.stderr)
            return 1
        os.fsync(fd)
    finally:
        os.close(fd)
    # machine= is the host identity as written (the machine-id with hw folded in); hw= the UUID folded, none, or
    # kept (an edit that did not name machine=)
    print("MARK_OK off=%d tool=%d host=%s pid=%d boot=%s machine=%s pidns=%d hw=%s" %
          (off, tool & 0xFF, host.split(b"\0")[0].decode(), pid, boot.hex(), machine.hex(), pidns, hw_note))
    return 0


if __name__ == "__main__":
    sys.exit(main())
