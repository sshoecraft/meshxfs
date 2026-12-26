#!/usr/bin/env python3
"""envelope_field_damage.py -- TEST ONLY: damage ONE field of an MXFS envelope super and leave its stored CRC as it
was, the way a stray write from outside MXFS's writers would, for tests/envelope_crc_repair_check.sh
(D-CHK-MXFS-REPAIR-RESTAMPS-THE-ENVELOPE-CRC-OVER-DAMAGED-CONTENT).  Never on a volume anyone keeps.

  stale DEV FIELD     damage FIELD (below), the stored CRC untouched; prints 'ENVDMG ok field=.. old=.. new=.. crc_ok=0'
  state DEV           'ENVSTATE crc_ok=.. sha=.. disklock=<off>+<size> tauth_size=.. nodes=.. uuid=.. xoff=..'
  restore DEV FILE    write FILE (the 4096-byte envelope tests/envelope_edit.py dump saved) back, fsynced, read back
  sbmark DEV OFFSET   the sb_inprogress byte (126) of the sector at byte OFFSET: 'SBMARK <n>'

FIELDs, each a damage the envelope's own range and overlap checks do not see on a fresh volume:
  disklock_offset     one logical block lower (into the gap mkfs leaves before the region): a region's offset
  disklock_size       one logical block smaller: a region's size, which the format fixes
  tauth_size          two ledger pages larger: a region's size, which that region's own header carries
  node_count          xfs_log_node_count one lower: the number of log slices (and of live lifecycle records)
  uuid                the first byte of fs_uuid inverted
  reserved            byte 1024 (reserved[], sector 2) xor 0x5A
  crc                 the stored CRC xor 1 and nothing else: content intact, only the CRC wrong

The envelope is read and written O_DIRECT through tests/envelope_edit.py's own rd/wr (one 4096-byte I/O, fsynced);
its CRC convention is that module's calc().  'stale' refuses an envelope whose CRC does not reproduce first.
"""
import hashlib
import struct
import sys

import envelope_edit as ee

OFF_UUID = 16
OFF_DL, OFF_DLSZ = 64, 72
OFF_NODES = 96
OFF_TAUTHSZ = 136
OFF_LBS = 256
F_LBS = 0x100
TAUTH_PAGE = 4096


def lbs_of(b):
    v = ee.u32(b, OFF_LBS)
    return v if (ee.u32(b, ee.OFF_FLAGS) & F_LBS) and v else 512


def state(b):
    return ("crc_ok=%d sha=%s disklock=%u+%u tauth_size=%u nodes=%u uuid=%s xoff=%u"
            % (1 if ee.calc(b) == ee.u32(b, ee.OFF_CRC) else 0, hashlib.sha256(bytes(b)).hexdigest()[:16],
               ee.u64(b, OFF_DL), ee.u64(b, OFF_DLSZ), ee.u64(b, OFF_TAUTHSZ), ee.u32(b, OFF_NODES),
               bytes(b[OFF_UUID:OFF_UUID + 16]).hex(), ee.u64(b, ee.OFF_XOFF)))


def damage(b, field):
    """Apply the damage in place; returns (old, new) as printed values, or None for an unknown field."""
    lbs = lbs_of(b)
    if field == 'disklock_offset':
        old = ee.u64(b, OFF_DL)
        struct.pack_into('<Q', b, OFF_DL, old - lbs)
        return old, old - lbs
    if field == 'disklock_size':
        old = ee.u64(b, OFF_DLSZ)
        struct.pack_into('<Q', b, OFF_DLSZ, old - lbs)
        return old, old - lbs
    if field == 'tauth_size':
        old = ee.u64(b, OFF_TAUTHSZ)
        struct.pack_into('<Q', b, OFF_TAUTHSZ, old + 2 * TAUTH_PAGE)
        return old, old + 2 * TAUTH_PAGE
    if field == 'node_count':
        old = ee.u32(b, OFF_NODES)
        if old < 2:
            raise ValueError("xfs_log_node_count %u cannot go one lower: format with -n 2 or more" % old)
        struct.pack_into('<I', b, OFF_NODES, old - 1)
        return old, old - 1
    if field == 'uuid':
        old = b[OFF_UUID]
        b[OFF_UUID] ^= 0xFF
        return old, b[OFF_UUID]
    if field == 'reserved':
        old = b[ee.POKE_OFF]
        b[ee.POKE_OFF] ^= 0x5A
        return old, b[ee.POKE_OFF]
    if field == 'crc':
        old = ee.u32(b, ee.OFF_CRC)
        struct.pack_into('<I', b, ee.OFF_CRC, old ^ 1)
        return old, old ^ 1
    return None


def main():
    a = sys.argv
    if len(a) == 3 and a[1] == 'state':
        print("ENVSTATE %s" % state(ee.rd(a[2])))
        return 0
    if len(a) == 4 and a[1] == 'restore':
        img = ee.readfile(a[3])
        ee.wr(a[2], img)
        if ee.rd(a[2]) != img:
            print("ENVRESTORE FAIL the read-back differs from the image")
            return 1
        print("ENVRESTORE ok %s" % state(img))
        return 0
    if len(a) == 4 and a[1] == 'sbmark':
        import mmap
        import os
        fd = os.open(a[2], os.O_RDONLY | os.O_DIRECT)
        try:
            m = mmap.mmap(-1, 4096)
            if os.preadv(fd, [m], int(a[3])) != 4096:
                print("SBMARK FAIL short read")
                return 1
            print("SBMARK %d magic=%s" % (m[126], bytes(m[0:4]).decode('latin-1')))
        finally:
            os.close(fd)
        return 0
    if len(a) == 4 and a[1] == 'stale':
        b = ee.rd(a[2])
        if ee.u32(b, 0) not in (ee.MAGIC,):
            print("ENVDMG FAIL no MXFS envelope magic on %s" % a[2])
            return 1
        if ee.calc(b) != ee.u32(b, ee.OFF_CRC):
            print("ENVDMG FAIL the stored CRC does not reproduce before the damage: refusing")
            return 1
        try:
            r = damage(b, a[3])
        except ValueError as e:
            print("ENVDMG FAIL %s" % e)
            return 1
        if r is None:
            print("ENVDMG FAIL unknown field %s" % a[3])
            return 2
        ee.wr(a[2], b)
        if ee.rd(a[2]) != b:
            print("ENVDMG FAIL the read-back differs from what was written")
            return 1
        print("ENVDMG ok field=%s old=%u new=%u %s" % (a[3], r[0], r[1], state(b)))
        return 0
    print(__doc__)
    return 2


if __name__ == '__main__':
    sys.exit(main())
