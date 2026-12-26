#!/usr/bin/env python3
"""tests/scst_atomic_block_analyze.py -- how long SCST held commands back on the
SCSI-atomic overlap rule (scst/src/scst_targ.c scst_check_scsi_atomicity: a
command waits for every earlier-admitted command whose LBA range overlaps it
when either one is a COMPARE AND WRITE), read from the host kernel log taken
with SCST's 'block' trace flag on (hypothesis H-SIO5 of
D-2NETMESH-BOTH-NODES-WITHDRAW-HB-LEASE-EXPIRED-UNDER-SEQ-WRITE-0-90-132).

  tests/scst_atomic_block_analyze.py <host_kmsg.txt> [--hb-lba LBA --hb-len SECTORS]

The input is `dmesg -W` output ([seconds.micros] stamps).  Two TRACE_BLOCK lines
are used:
  Delaying cmd X (op OP, lba L, len N, blockers K) due to overlap with cmd Y
      (op OP2, lba L2, len N2, blocked cmds M)       -- one per blocker
  Unblocking blocked acmd X (blocker cmd Y)           -- when the last blocker ends
A command's blocked time is from its first Delaying line to its Unblocking line
(SCST hashes %p consistently within a boot, so X pairs the two; a pointer reused
after a free starts a new wait at its next Delaying line).  The heartbeat region
is lba [hb-lba, hb-lba + hb-len) in 512-byte sectors (default: the disklock
table at byte offset 67117056 of the LUN, 64 records = sectors 131088..131151);
a command is classed by op and whether its range touches that region.  Prints
per class: waits, blocked ms min/median/p90/max, blockers per wait, and what
blocked it; and how many waits never saw their Unblocking line (open at the end).
Nothing here decides the hypothesis: H-SIO5 predicts the heartbeat commands'
blocked times are a large part of their 2.0-3.0 s P-HB-IO-LATE latencies, which
the caller reads beside the nodes' logs.
"""
import re
import sys

DELAY = re.compile(r'^\[\s*(\d+\.\d+)\].*Delaying cmd (\S+) \(op ([^,]+), lba (-?\d+), len (\d+), '
                   r'blockers (\d+)\) due to overlap with cmd (\S+) \(op ([^,]+), lba (-?\d+), len (\d+)')
UNBLOCK = re.compile(r'^\[\s*(\d+\.\d+)\].*Unblocking blocked acmd (\S+) \(blocker cmd (\S+)\)')


def region(lba, nbytes, hb_lba, hb_len):
    if lba < 0:
        return 'nolba'
    end = lba + max(1, nbytes // 512)
    return 'hb' if lba < hb_lba + hb_len and end > hb_lba else 'data'


def pct(v, p):
    if not v:
        return 0
    return v[min(len(v) - 1, int(p * len(v)))]


def main():
    args = sys.argv[1:]
    hb_lba, hb_len = 67117056 // 512, 64
    if '--hb-lba' in args:
        i = args.index('--hb-lba'); hb_lba = int(args[i + 1]); del args[i:i + 2]
    if '--hb-len' in args:
        i = args.index('--hb-len'); hb_len = int(args[i + 1]); del args[i:i + 2]
    if len(args) != 1:
        sys.stderr.write(__doc__)
        return 2
    open_waits = {}      # cmd -> [t0, op, lba, len, nblockers, set(blocker classes)]
    done = []            # (class, ms, nblockers, blocker classes)
    ndelay = nunblock = 0
    with open(args[0], errors='replace', newline='\n') as f:
        for line in f:
            m = DELAY.search(line)
            if m:
                ndelay += 1
                t, cmd, op, lba, ln = float(m.group(1)), m.group(2), m.group(3).strip(), int(m.group(4)), int(m.group(5))
                bop, blba, bln = m.group(8).strip(), int(m.group(9)), int(m.group(10))
                bcls = '%s/%s' % (bop, region(blba, bln, hb_lba, hb_len))
                w = open_waits.get(cmd)
                if w is None:
                    open_waits[cmd] = [t, op, lba, ln, 1, {bcls}]
                else:
                    w[4] += 1
                    w[5].add(bcls)
                continue
            m = UNBLOCK.search(line)
            if m:
                nunblock += 1
                t, cmd = float(m.group(1)), m.group(2)
                w = open_waits.pop(cmd, None)
                if w is None:
                    continue
                cls = '%s/%s' % (w[1], region(w[2], w[3], hb_lba, hb_len))
                done.append((cls, (t - w[0]) * 1000.0, w[4], w[5]))
    print('lines: Delaying=%d Unblocking=%d; waits closed=%d open-at-end=%d; heartbeat region lba %d+%d'
          % (ndelay, nunblock, len(done), len(open_waits), hb_lba, hb_len))
    classes = sorted({c for c, _, _, _ in done})
    for c in classes:
        ms = sorted(x for k, x, _, _ in done if k == c)
        nb = sorted(n for k, _, n, _ in done if k == c)
        by = {}
        for k, _, _, bs in done:
            if k == c:
                for b in bs:
                    by[b] = by.get(b, 0) + 1
        print('%-28s waits=%-5d blocked_ms min=%.1f median=%.1f p90=%.1f max=%.1f sum=%.0f | blockers median=%d max=%d | by: %s'
              % (c, len(ms), ms[0], pct(ms, 0.5), pct(ms, 0.9), ms[-1], sum(ms), pct(nb, 0.5), nb[-1],
                 ', '.join('%s=%d' % kv for kv in sorted(by.items(), key=lambda kv: -kv[1]))))
    for cmd, w in sorted(open_waits.items(), key=lambda kv: kv[1][0])[:10]:
        print('open: cmd=%s since=%.6f op=%s lba=%d len=%d blockers_seen=%d' % (cmd, w[0], w[1], w[2], w[3], w[4]))
    return 0


if __name__ == '__main__':
    sys.exit(main())
