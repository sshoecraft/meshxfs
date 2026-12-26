#!/usr/bin/env python3
"""tests/lib/offline_sector_read.py sb|agf <device> <byte offset> <sector size> -- one sector off the platter (O_DIRECT),
as one line a lap can grade.  Read-only.

  sb  <dev> <xfs_data_offset> <ss>   the primary superblock sector and the offline run's mark on it:
        SB ip=<sb_inprogress> pid=<owner record's pid, 0 none> host=<its hostname, - none> tool=<its tool code, 0 none>
           gen=<run generation, 0 none> fdb=<sb_fdblocks> sum=<sha1 of the sector, 12 hex>
  agf <dev> <the AGF sector's byte offset> <ss>   an AGF and whether its CRC holds (crc32c over the sector with the
        field at byte 216 zeroed, stored little-endian, as XFS v5 stores it):
        AGF magic=<4 chars> crc_ok=<0|1> sum=<sha1 of the sector, 12 hex>
  ledger <dev> <the envelope's byte offset, 0> <ss>   the PR registrant ledger region the envelope names (prkey_offset
        and prkey_size, its u64s at bytes 144 and 152) and every entry in it that carries the ledger magic 'MXPK'
        (dlm/prledger.h struct mxfs_prledger_entry: state u16 at 6, node_id u32 at 12, pr_key u64 at 16, seq u64 at
        80), scanned at 512-byte steps so a 4K volume's stride needs no knowing:
        LEDGER off=<prkey_offset> size=<prkey_size> sum=<sha1 of the region, 12 hex> entries=<n> registered=<n>
           list=[<index>:<state>:<node_id>:<pr_key hex>:<seq>,...]

Two reads that print the same sum read the same bytes.  Used by tests/chk_takeover_two_node_lap.sh,
tests/chk_restore_under_mount_lap.sh and tests/prledger_under_run_lap.sh, which run it on a node from the tree's share.
"""
import hashlib
import mmap
import os
import struct
import sys


def crc32c(data):
    tab = []
    for i in range(256):
        c = i
        for _ in range(8):
            c = (c >> 1) ^ 0x82F63B78 if c & 1 else c >> 1
        tab.append(c)
    crc = 0xFFFFFFFF
    for b in data:
        crc = tab[(crc ^ b) & 0xFF] ^ (crc >> 8)
    return (~crc) & 0xFFFFFFFF


def read_direct(dev, off, length):
    """length bytes at off, O_DIRECT; off and length multiples of 4096 (every sector size here divides it)"""
    fd = os.open(dev, os.O_RDONLY | os.O_DIRECT)
    try:
        m = mmap.mmap(-1, length)
        got = os.preadv(fd, [m], off)
        return bytes(m[:got])
    finally:
        os.close(fd)


def ledger(dev, env_off):
    env = read_direct(dev, env_off, 4096)
    magic = struct.unpack_from("<I", env, 0)[0]
    if magic not in (0x5346584D,):
        print("no MXFS envelope at %d (magic 0x%08x)" % (env_off, magic), file=sys.stderr)
        return 1
    poff, psize = struct.unpack_from("<QQ", env, 144)
    if poff == 0 or psize == 0 or poff % 4096 or psize > (64 << 20):
        print("the envelope names no usable ledger region (prkey_offset=%d prkey_size=%d)" % (poff, psize),
              file=sys.stderr)
        return 1
    span = (psize + 4095) // 4096 * 4096
    r = read_direct(dev, poff, span)[:psize]
    if len(r) < psize:
        print("short read of the ledger region at %d" % poff, file=sys.stderr)
        return 1
    found, reg = [], 0
    for i in range(0, psize - 511, 512):
        if r[i:i + 4] != b"MXPK":
            continue
        state = struct.unpack_from("<H", r, i + 6)[0]
        node = struct.unpack_from("<I", r, i + 12)[0]
        key = struct.unpack_from("<Q", r, i + 16)[0]
        seq = struct.unpack_from("<Q", r, i + 80)[0]
        reg += state == 2
        found.append("%d:%d:%d:%x:%d" % (i // 512, state, node, key, seq))
    print("LEDGER off=%d size=%d sum=%s entries=%d registered=%d list=[%s]" %
          (poff, psize, hashlib.sha1(r).hexdigest()[:12], len(found), reg, ",".join(found)))
    return 0


def main():
    if len(sys.argv) != 5 or sys.argv[1] not in ("sb", "agf", "ledger"):
        print(__doc__.splitlines()[0], file=sys.stderr)
        return 2
    what, dev, off, ss = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
    if ss not in (512, 4096) or off % ss:
        print("the sector size must be 512 or 4096 and the offset a multiple of it", file=sys.stderr)
        return 2
    if what == "ledger":
        return ledger(dev, off)
    fd = os.open(dev, os.O_RDONLY | os.O_DIRECT)
    try:
        m = mmap.mmap(-1, 4096)
        if os.preadv(fd, [m], off) < ss:
            print("short read at %d" % off, file=sys.stderr)
            return 1
        s = bytes(m[:ss])
    finally:
        os.close(fd)
    digest = hashlib.sha1(s).hexdigest()[:12]
    if what == "sb":
        if s[0:4] != b"MXSB":
            print("no primary superblock at %d" % off, file=sys.stderr)
            return 1
        o = s[384:496]
        has = o[0:8] == b"MXOFFRUN"
        pid = struct.unpack_from("<I", o, 12)[0] if has else 0
        toolw = struct.unpack_from("<I", o, 8)[0] if has else 0
        tool = toolw & 0xFF
        host = o[24:64].split(b"\0")[0].decode("ascii", "replace") if has else ""
        gen = struct.unpack_from("<Q", s, 504)[0] if s[496:504] == b"MXOFFGEN" else 0
        # toolflags: the tool word's flag bits (resize_mxfs sets 0x100 once its second look
        # passes, by COMPARE AND WRITE of this sector), which tool= masks off
        print("SB ip=%d pid=%d host=%s tool=%d gen=%d fdb=%d sum=%s toolflags=0x%x" %
              (s[126], pid, host or "-", tool, gen, struct.unpack_from(">Q", s, 144)[0], digest,
               toolw & ~0xFF))
        return 0
    stored = struct.unpack_from("<I", s, 216)[0]
    body = s[:216] + b"\0\0\0\0" + s[220:]
    print("AGF magic=%s crc_ok=%d sum=%s" %
          (s[0:4].decode("ascii", "replace"), 1 if crc32c(body) == stored else 0, digest))
    return 0


if __name__ == "__main__":
    sys.exit(main())
