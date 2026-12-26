#!/usr/bin/env python3
"""drbd_cas_miscompare_classify.py -- classify a DRBD silence lap's emulated-swap miscompares.

    tests/drbd_cas_miscompare_classify.py <arm evidence dir> [--lines]

For D-2NETMESH-DRBD-NODE-SYNC-WEDGED-AFTER-FIO-PERF-OVERRAN-RECORDED-AS-INFRA's instrument laps (lapq_dsil11/dsil12,
tests/drbd_fio_silence_lap.sh).  Reads the arm's kept kernel logs (kmsg_<node>.txt) and its prep.out:

  * P-DRBD-CAS-STATS (pal/linux/drbd.c): each node's last line per minor -- swaps, miscompares, and the share.
  * P-DRBD-CAS-MISCOMPARE (first 120 per module load): lba (512-byte units, the device's absolute offset / 512), the
    write length, and the first 16 bytes of the image the caller compared (want=) and of the platter under the lock
    (got=).  Each is placed in the volume region its byte offset falls in, from the format's own layout lines in
    prep.out ('  Disklock:   <start> - <end>'), and each image is named by its leading magic: a ledger page copy
    (TAPG) or a ledger ticket (ATTK) -- both carry page_id at offset 8 and fs_gen at 12 -- or another on-disk record's
    magic (bootstrap MXBS, recovery descriptor MRCV, recovery manifest MXRM, clean certificate MLCT, ...), or no known
    magic (lock words, zeros).

The 16 bytes do not reach a page's seq (offset 16) or its writer (offset 40), so this names which structure
miscompared and how (a page against a ticket, two different pages), not which node committed first.
Prints one summary table per node and, with --lines, every miscompare line decoded.  Exit 0; 2 on bad input.
"""
import collections
import os
import re
import struct
import sys

MAGICS = {
    b'TAPG': 'ledger-page', b'ATTK': 'ledger-ticket', b'MXBS': 'bootstrap', b'MRCV': 'recovery-desc',
    b'MXRM': 'recovery-manifest', b'MLCT': 'clean-cert', b'SLFE': 'slice-lifecycle', b'MXOB': 'rman-obligation',
    b'MXOD': 'rman-obl-done', b'MXOP': 'rman-obl-prog', b'MOAK': 'hb-oblack', b'MXPV': 'hb-prov', b'MXID': 'hb-ident',
}
LAYOUT_RE = re.compile(r'^\s*([A-Za-z][A-Za-z ]*?):\s+(\d+)\s+-\s+(\d+)')
MIS_RE = re.compile(r'P-DRBD-CAS-MISCOMPARE minor=(\d+) lba=(\d+) wlen=(\d+) n=(\d+) want=([0-9a-f]{32}) got=([0-9a-f]{32})')
STATS_RE = re.compile(r'P-DRBD-CAS-STATS minor=(\d+) swaps=(\d+) .*?miscompares=(\d+)')


def layout(prep):
    regions = []
    try:
        with open(prep, errors='replace') as f:
            for line in f:
                m = LAYOUT_RE.match(line)
                if m and m.group(1).strip() != 'Device':
                    regions.append((int(m.group(2)), int(m.group(3)), m.group(1).strip()))
    except OSError:
        pass
    return regions


def region_of(regions, off):
    for lo, hi, name in regions:
        if lo <= off <= hi:
            return name
    return 'outside-layout'


def image(hexs):
    b = bytes.fromhex(hexs)
    kind = MAGICS.get(b[:4])
    if kind in ('ledger-page', 'ledger-ticket'):
        page_id, fs_gen = struct.unpack_from('<II', b, 8)
        return '%s(page=%u gen=%#x)' % (kind, page_id, fs_gen), kind
    if kind:
        return kind, kind
    if b == bytes(16):
        return 'zeros', 'zeros'
    return 'no-magic(%s)' % hexs[:16], 'no-magic'


def main():
    args = [a for a in sys.argv[1:] if not a.startswith('--')]
    if len(args) != 1 or not os.path.isdir(args[0]):
        sys.stderr.write(__doc__)
        return 2
    d = args[0]
    regions = layout(os.path.join(d, 'prep.out'))
    print('layout (from prep.out): %s' % (', '.join('%s %d-%d' % (n, lo, hi) for lo, hi, n in regions) or 'NONE FOUND'))
    for kf in sorted(f for f in os.listdir(d) if re.match(r'kmsg_test\d+\.txt$', f)):
        node = kf[5:-4]
        stats = {}
        mis = []
        with open(os.path.join(d, kf), errors='replace') as f:
            for line in f:
                m = STATS_RE.search(line)
                if m:
                    stats[m.group(1)] = (int(m.group(2)), int(m.group(3)))
                m = MIS_RE.search(line)
                if m:
                    mis.append(m.groups())
        print('== %s' % node)
        for minor, (sw, mc) in sorted(stats.items()):
            print('   STATS minor=%s swaps=%d miscompares=%d (%.1f%%)' % (minor, sw, mc, 100.0 * mc / sw if sw else 0))
        if not stats:
            print('   STATS none')
        table = collections.Counter()
        for minor, lba, wlen, n, want, got in mis:
            reg = region_of(regions, int(lba) * 512)
            table[(reg, image(want)[1], image(got)[1])] += 1
        print('   MISCOMPARE lines=%d (the probe prints the first 120 per load)' % len(mis))
        for (reg, wk, gk), c in sorted(table.items(), key=lambda x: -x[1]):
            print('     %5d  region=%-12s want=%-14s got=%s' % (c, reg, wk, gk))
        if '--lines' in sys.argv:
            for minor, lba, wlen, n, want, got in mis:
                print('     n=%s lba=%s off=%d region=%s wlen=%s want=%s got=%s' % (
                    n, lba, int(lba) * 512, region_of(regions, int(lba) * 512), wlen, image(want)[0], image(got)[0]))
    return 0


if __name__ == '__main__':
    sys.exit(main())
