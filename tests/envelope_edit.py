#!/usr/bin/env python3
"""envelope_edit.py -- TEST ONLY: damage one field of an MXFS envelope super on a lab LUN, the way a bad write or a
buggy tool could, for D-ENVELOPE-SUPER-UNCHECKED-CAN-ZERO-SLIFE-OFFSET-AND-SKIP-THE-READY-GATE's directed laps
(tests/envelope_region_lap.sh).  Never on a volume anyone keeps.

  show              DEV   print flags, proto_gen, bootstrap and slice-lifecycle fields, and whether the CRC matches
  clear-slife       DEV   clear MXFS_FORMAT_F_SLIFE, CRC rewritten (a well-formed envelope that names no region)
  zero-slife-offset DEV   set slife_offset to 0, CRC rewritten (the region named at offset 0)
  break-crc         DEV   clear MXFS_FORMAT_F_SLIFE and leave the old CRC (a damaged envelope)

For D-ENVELOPE-4K-WRITE-CAN-TEAR-ON-POWER-LOSS-AT-512-BYTE-LUNS's torn-image lap (tests/envelope_torn_mix_lap.sh):
  set-gen           DEV N stamp cluster_proto_gen N, CRC rewritten (a volume an older release gated, for chk_mxfs -U)
  bad-crc           DEV   the stored CRC xor 1, nothing else (only bytes 12..15 change: the input of chk_mxfs's repair)
  set-flag          DEV HEX   or the flag bit(s) HEX into flags, CRC rewritten (a format this module may not know)
  set-version       DEV N the envelope version N, nothing else, CRC rewritten (a version this tool may not know,
                          or a version found apart from its flag)
  poke-reserved     DEV   byte 2048 (reserved, sector 4) xor 0x5A, CRC rewritten: the lap's positive control, a
                          writer whose change spans two sectors
  dump              DEV FILE   the 4096-byte envelope, read O_DIRECT, into FILE
  info              FILE  'ENVINFO crc_ok=.. flags=.. proto_gen=.. name=.. device_size=.. xfs_data_size=.. sha=..'
  diff              PRE POST   'ENVDIFF bytes=<lo-hi,...> sectors=<s,...>': every byte offset the two images differ at
  mix               PRE POST K FILE    write to FILE the image whose 512-byte sector i is POST's when bit i of K is
                    set and PRE's otherwise (K 0..255): what a target that persists any subset of the eight sector
                    writes of one 4 KiB envelope write can leave

The CRC is CRC32C, seed ~0, over the 4096-byte super with its crc field zero, not complemented: what mkfs_mxfs,
resize_mxfs, mxfs_admin and chk_mxfs write.  Before any edit the tool recomputes the stored CRC and refuses to touch
a super whose CRC it cannot reproduce (its own convention would then be wrong).  Read and written O_DIRECT, fsynced,
read back.  Prints 'ENVEDIT <mode> ok ...' or 'ENVEDIT <mode> FAIL <why>' (exit 1).
"""
import hashlib, mmap, os, struct, sys

SUPER = 4096
SECTOR = 512
MAGIC = 0x5346584D
F_BOOTSTRAP = 0x10
F_SLIFE = 0x40
OFF_FLAGS, OFF_CRC, OFF_GEN = 8, 12, 104
OFF_DEVSZ, OFF_DATASZ, OFF_NAME = 32, 40, 192
OFF_XOFF = 88                   # xfs_data_offset: where the primary XFS superblock is
POKE_OFF = 2048                 # reserved[], sector 4
OFF_VERSION = 4
OFF_BOOT, OFF_BOOTSZ, OFF_SLIFE, OFF_SLIFESZ = 160, 168, 176, 184

_T = []
for i in range(256):
    c = i
    for _ in range(8):
        c = (c >> 1) ^ 0x82F63B78 if c & 1 else c >> 1
    _T.append(c)


def crc32c(seed, data):
    c = seed
    for b in data:
        c = _T[(c ^ b) & 0xFF] ^ (c >> 8)
    return c & 0xFFFFFFFF


def calc(buf):
    b = bytearray(buf)
    b[OFF_CRC:OFF_CRC + 4] = b'\0\0\0\0'
    return crc32c(0xFFFFFFFF, bytes(b))


def rd(dev):
    fd = os.open(dev, os.O_RDONLY | os.O_DIRECT)
    try:
        m = mmap.mmap(-1, SUPER)
        if os.preadv(fd, [m], 0) != SUPER:
            raise IOError("short read")
        return bytearray(m.read(SUPER))
    finally:
        os.close(fd)


def wr(dev, buf):
    fd = os.open(dev, os.O_WRONLY | os.O_DIRECT)
    try:
        m = mmap.mmap(-1, SUPER)
        m.write(bytes(buf))
        with memoryview(m) as mv:
            if os.pwritev(fd, [mv], 0) != SUPER:
                raise IOError("short write")
        os.fsync(fd)
        m.close()
    finally:
        os.close(fd)


def u32(b, o):
    return struct.unpack_from('<I', b, o)[0]


def u64(b, o):
    return struct.unpack_from('<Q', b, o)[0]


def desc(b):
    return ("version=%u flags=0x%x proto_gen=%u bootstrap=%u+%u slife=%u+%u crc=0x%08x computed=0x%08x"
            % (u32(b, OFF_VERSION), u32(b, OFF_FLAGS), u32(b, OFF_GEN), u64(b, OFF_BOOT), u64(b, OFF_BOOTSZ), u64(b, OFF_SLIFE),
               u64(b, OFF_SLIFESZ), u32(b, OFF_CRC), calc(b)))


def readfile(path):
    with open(path, 'rb') as f:
        b = bytearray(f.read())
    if len(b) != SUPER:
        raise IOError("%s holds %d bytes, not %d" % (path, len(b), SUPER))
    return b


def info(b):
    name = bytes(b[OFF_NAME:OFF_NAME + 64]).split(b'\0', 1)[0].decode('ascii', 'replace') or '-'
    return ("crc_ok=%d version=%u flags=0x%x proto_gen=%u name=%s device_size=%u xfs_data_size=%u xfs_data_offset=%u "
            "sha=%s magic=%s"
            % (1 if calc(b) == u32(b, OFF_CRC) else 0, u32(b, OFF_VERSION), u32(b, OFF_FLAGS), u32(b, OFF_GEN), name,
               u64(b, OFF_DEVSZ), u64(b, OFF_DATASZ), u64(b, OFF_XOFF), hashlib.sha256(bytes(b)).hexdigest()[:16],
               bytes(b[0:4]).decode('ascii', 'replace')))


def file_modes(argv):
    """The modes that work on saved images (and dump, which makes one).  None when argv is not one of them."""
    mode = argv[1]
    if mode == 'dump' and len(argv) == 4:
        b = rd(argv[2])
        with open(argv[3], 'wb') as f:
            f.write(bytes(b))
        print("ENVDUMP ok %s %s" % (argv[3], info(b)))
        return 0
    if mode == 'info' and len(argv) == 3:
        print("ENVINFO %s" % info(readfile(argv[2])))
        return 0
    if mode == 'diff' and len(argv) == 4:
        a, b = readfile(argv[2]), readfile(argv[3])
        offs = [i for i in range(SUPER) if a[i] != b[i]]
        runs, start = [], None
        for i, o in enumerate(offs):
            if start is None:
                start = o
            if i + 1 == len(offs) or offs[i + 1] != o + 1:
                runs.append("%d-%d" % (start, o))
                start = None
        secs = sorted({o // SECTOR for o in offs})
        print("ENVDIFF bytes=%s sectors=%s nbytes=%d" % (','.join(runs) or '-', ','.join(map(str, secs)) or '-',
                                                       len(offs)))
        return 0
    if mode == 'subsets' and len(argv) == 4:
        # every one of the 256 subsets of the eight sector writes, classed by its bytes: identical to PRE, identical
        # to POST, or a third image (and how many of those have a valid CRC)
        a, b = readfile(argv[2]), readfile(argv[3])
        n = {'pre': 0, 'post': 0, 'other': 0, 'other_crc_ok': 0}
        for k in range(256):
            m = bytearray(SUPER)
            for s in range(SUPER // SECTOR):
                src = b if k & (1 << s) else a
                m[s * SECTOR:(s + 1) * SECTOR] = src[s * SECTOR:(s + 1) * SECTOR]
            if m == a:
                n['pre'] += 1
            elif m == b:
                n['post'] += 1
            else:
                n['other'] += 1
                n['other_crc_ok'] += 1 if calc(m) == u32(m, OFF_CRC) else 0
        print("ENVSUBSETS pre=%(pre)d post=%(post)d other=%(other)d other_crc_ok=%(other_crc_ok)d" % n)
        return 0
    if mode == 'mix' and len(argv) == 6:
        a, b, k = readfile(argv[2]), readfile(argv[3]), int(argv[4], 0)
        if not 0 <= k <= 255:
            print("ENVMIX FAIL K %d is not 0..255" % k)
            return 2
        m = bytearray(SUPER)
        for s in range(SUPER // SECTOR):
            src = b if k & (1 << s) else a
            m[s * SECTOR:(s + 1) * SECTOR] = src[s * SECTOR:(s + 1) * SECTOR]
        with open(argv[5], 'wb') as f:
            f.write(bytes(m))
        print("ENVMIX ok k=0x%02x %s" % (k, info(m)))
        return 0
    return None


def main():
    if len(sys.argv) >= 3:
        r = file_modes(sys.argv)
        if r is not None:
            return r
    if len(sys.argv) == 4 and sys.argv[1] in ('set-gen', 'set-flag', 'set-version'):
        mode, dev = sys.argv[1], sys.argv[2]
    elif len(sys.argv) != 3:
        print(__doc__)
        return 2
    else:
        mode, dev = sys.argv[1], sys.argv[2]
    b = rd(dev)
    if u32(b, 0) != MAGIC:
        print("ENVEDIT %s FAIL no MXFS envelope magic on %s" % (mode, dev))
        return 1
    if mode == 'show':
        print("ENVEDIT show ok %s crc_ok=%d" % (desc(b), 1 if calc(b) == u32(b, OFF_CRC) else 0))
        return 0
    if calc(b) != u32(b, OFF_CRC):
        print("ENVEDIT %s FAIL the stored CRC does not reproduce (%s): refusing to edit" % (mode, desc(b)))
        return 1
    before = desc(b)
    if mode == 'clear-slife':
        struct.pack_into('<I', b, OFF_FLAGS, u32(b, OFF_FLAGS) & ~F_SLIFE)
        struct.pack_into('<I', b, OFF_CRC, calc(b))
    elif mode == 'zero-slife-offset':
        struct.pack_into('<Q', b, OFF_SLIFE, 0)
        struct.pack_into('<I', b, OFF_CRC, calc(b))
    elif mode == 'break-crc':
        struct.pack_into('<I', b, OFF_FLAGS, u32(b, OFF_FLAGS) & ~F_SLIFE)
    elif mode == 'set-gen':
        struct.pack_into('<I', b, OFF_GEN, int(sys.argv[3]))
        struct.pack_into('<I', b, OFF_CRC, calc(b))
    elif mode == 'bad-crc':
        struct.pack_into('<I', b, OFF_CRC, u32(b, OFF_CRC) ^ 1)
    elif mode == 'set-flag':
        # a flag bit (hex) or'd in, CRC rewritten: a format a module may not know (the unknown-flag refusal arm)
        struct.pack_into('<I', b, OFF_FLAGS, u32(b, OFF_FLAGS) | int(sys.argv[3], 16))
        struct.pack_into('<I', b, OFF_CRC, calc(b))
    elif mode == 'set-version':
        struct.pack_into('<I', b, OFF_VERSION, int(sys.argv[3]))
        struct.pack_into('<I', b, OFF_CRC, calc(b))
    elif mode == 'poke-reserved':
        # the torn-image lap's positive control: a writer that changes a byte in sector 2 (reserved, which no MXFS
        # writer touches) as well as the CRC in sector 0, so its mixes can be third images
        b[POKE_OFF] ^= 0x5A
        struct.pack_into('<I', b, OFF_CRC, calc(b))
    else:
        print("ENVEDIT %s FAIL unknown mode" % mode)
        return 2
    wr(dev, b)
    a = rd(dev)
    if a != b:
        print("ENVEDIT %s FAIL the read-back differs from what was written" % mode)
        return 1
    print("ENVEDIT %s ok before=[%s] after=[%s]" % (mode, before, desc(a)))
    return 0


if __name__ == '__main__':
    sys.exit(main())
