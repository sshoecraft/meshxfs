#!/usr/bin/env python3
"""Grade 2-node unmount-wall A/B arms from pool_volume_check evidence dirs.

For each /mxfs/evidence/*_volcheck_<label> dir whose label starts with the
given prefix, print one block per arm: per node the clean unmount's wall
(umount_<node>.txt 'UMOUNT rc= us='), put_super's phase line
(P-UMOUNT-PHASES), the reclaim stop (P-UMOUNT-RECLAIM-STOP wait_ms), the
lock-worker queue's high-water mark (P-RRQ-STATS max_depth), the departing
sender's gather endings (P-RRQ-GATHER-END why= counts, P-RRQ-GATHER-SKIP
count), the release-all barrier (P-RELALL-ACK-BARRIER phase=post ms with
unacked_start > 0) and the receive thread's GOODBYE drain
(P-GOODBYE-DRAIN hrx_ms); then chk_mxfs's CHK_RC and the hold lap's per-node
answer from <label>_hold.txt.  Raw values only, no verdict.

Usage: tests/unmount_phase_grade.py <label-prefix> [evidence-dir]
"""
import gzip
import os
import re
import sys


def read_text(path):
    for p in (path, path + ".gz"):
        if os.path.exists(p):
            opener = gzip.open if p.endswith(".gz") else open
            with opener(p, "rt", errors="replace") as f:
                return f.read()
    return ""


def first(pattern, text, group=1, default="-"):
    m = re.search(pattern, text)
    return m.group(group) if m else default


def node_block(d, node):
    um = read_text(os.path.join(d, f"umount_{node}.txt"))
    km = read_text(os.path.join(d, f"kmsg_{node}.txt")) + "\n" + \
        read_text(os.path.join(d, f"kmsg_follow_{node}.txt"))
    out = []
    out.append(f"  {node}: umount rc={first(r'UMOUNT rc=(\S+)', um)} "
               f"us={first(r'UMOUNT rc=\S+ us=(\d+)', um)}")
    ph = re.findall(r"P-UMOUNT-PHASES (total_ms=[^-]*?) --", km)
    out.append(f"    phases: {ph[0].strip() if ph else '-'}"
               + (f" (+{len(ph) - 1} more)" if len(ph) > 1 else ""))
    rs = re.findall(r"P-UMOUNT-RECLAIM-STOP (switch=\d+ queued=\d+ running=\d+ "
                    r"cancelled=\d+ wait_ms=\d+)", km)
    out.append(f"    reclaim_stop: {rs[0] if rs else '-'}")
    rq = re.findall(r"P-RRQ-STATS queued=\d+ inline=\d+ max_depth=(\d+) "
                    r"max_wait_ms=(\d+)", km)
    out.append("    rrq: " + (f"max_depth={rq[0][0]} max_wait_ms={rq[0][1]}"
                              if rq else "-"))
    whys = {}
    for w in re.findall(r"P-RRQ-GATHER-END shard=\d+ sender=\d+ why=(\w+)", km):
        whys[w] = whys.get(w, 0) + 1
    skips = len(re.findall(r"P-RRQ-GATHER-SKIP ", km))
    out.append(f"    gather_end: {whys or '-'} gather_skip={skips}")
    bar = re.findall(r"P-RELALL-ACK-BARRIER node=\d+ phase=post barrier=\d+ "
                     r"unacked_start=(\d+) unacked_at_3s=(\d+) unacked_end=(\d+) "
                     r"ms=(\d+) stall=(\d+) ceiling=(\d+)", km)
    bar = [b for b in bar if int(b[0]) > 0]
    out.append("    barrier: " + ("; ".join(
        f"unacked_start={b[0]} at_3s={b[1]} end={b[2]} ms={b[3]} "
        f"stall={b[4]} ceiling={b[5]}" for b in bar) if bar else "-"))
    gd = re.findall(r"P-GOODBYE-DRAIN node=\d+ hrx_queued=(\d+) hrx_from=\d+ "
                    r"hrx_busy=\d hrx_ms=(\d+)", km)
    out.append("    goodbye_drain: " + ("; ".join(
        f"hrx_queued={g[0]} hrx_ms={g[1]}" for g in gd) if gd else "-"))
    sent = first(r"P-GOODBYE-SENT clean departure broadcast \(node \d+\) "
                 r"(.*?since_shutdown_ms=\d+ relall_end_ms=\d+ handoff_ms=\d+)",
                 km)
    out.append(f"    goodbye_sent: {sent}")
    bugs = len(re.findall(r"BUG:|Oops|Kernel panic|WARNING: CPU", km))
    out.append(f"    bug_lines={bugs}")
    return out


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    prefix = sys.argv[1]
    ev = sys.argv[2] if len(sys.argv) > 2 else "/mxfs/evidence"
    dirs = sorted(d for d in os.listdir(ev)
                  if re.search(r"_volcheck_" + re.escape(prefix), d)
                  and os.path.isdir(os.path.join(ev, d)))
    if not dirs:
        print(f"no *_volcheck_{prefix}* dirs under {ev}")
        return 1
    for dn in dirs:
        d = os.path.join(ev, dn)
        label = dn.split("_volcheck_", 1)[1]
        print(f"== {label} ({dn})")
        nodes = sorted(f[len("umount_"):-len(".txt")] for f in os.listdir(d)
                       if f.startswith("umount_") and f.endswith(".txt"))
        for n in nodes:
            for line in node_block(d, n):
                print(line)
        chk = read_text(os.path.join(d, "chk.txt"))
        print(f"  chk: CHK_RC={first(r'CHK_RC=(\S+)', chk)}")
        hold = read_text(os.path.join(ev, f"{label}_hold.txt"))
        for hl in re.findall(r"^(\S+ rc=\S+ HOLD entries=\d+ stat_errors=\S+ "
                             r"ms=\d+)", hold, re.M):
            print(f"  hold: {hl}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
