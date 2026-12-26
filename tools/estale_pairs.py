#!/usr/bin/env python3
"""estale_pairs.py -- how a node's ESTALE refusals of namespace operations pair up in time.

D-2NODE-SHARED-DIR-RENAME-UNLINK-CONTENTION-RETURNS-EIO-CAW-ESTALE-TCP: when MXFS refuses a rename or an
unlink with -ESTALE, the VFS retries the whole operation once, re-walking both names with LOOKUP_REVAL
(retry_estale, include/linux/namei.h); the application sees ESTALE only when that retry is refused too.  An
attempt is refused at most once, at the first predicate that fires, and each refusal prints one line:

  P240-QUAR-NSOP-REFUSE op=<op> ino=<ino> ... comm=<comm>   the entry gate (op=rename, unlink, ...) or the
                                                            transaction backstop (op=trans_alloc_dir); its
                                                            pr_warn_ratelimited drops lines in bursts
  P240-RBLK-NSOP-REFUSE op=<op> ino=<ino> ... comm=<comm>   the DLM denied the inode's acquire
  P217-RENAME-TGT-PREFLIGHT target_dp= vfs_tgt= name= cur_ino=   the rename target, re-read under held
                                                            locks, is not the one the VFS resolved; no comm,
                                                            at most 2000 per module load
  P-OPEN-ESTALE site=<site> ino=<ino> ... comm=<comm>      an open (or a read gate) answered -ESTALE
                                                            (pal/linux/xfs_file.c, a debug probe: present
                                                            only with dynamic debug on, at most 4000)

The retry starts as soon as the first attempt returns, so its refusal follows the first one within the time a
re-walk takes, while the task's next operation comes only after that operation's own I/O.  This tool prints,
per log: the refusal counts; the gap from each refusal to the previous one, in decades; the pairs that gaps of
at most --pair-us make (a pair is read as one operation refused on both attempts, a single as one refused
once and recovered); for each pair whether both lines name the same inode; and, when the log carries
P-DREVAL-REVAL (the LOOKUP_REVAL verdicts of mxfs_drevalidate_traced, pal/linux/xfs_super.c), how many such
lines of the same comm fall between the two refusals of a pair and after a single.  Lines a ratelimit
dropped ('<function>: N callbacks suppressed') and a P217 count at its 2000 cap are printed, since either makes
the pairing undercount.

Pairing by time is exact only when one task makes all the refusals of that comm (integ-soak: each node's
names thread does every create, rename, unlink, read and listdir; its counter thread walks no path).
P217 lines carry no comm and are kept whatever --comm says.

Input: kernel logs, one node per file, in dmesg format, '[ <seconds>.<micro>] <text>', or as /dev/kmsg
gives them, '<level>,<seq>,<usec>,<flags>;<text>' (what a lap's kernel-log follower keeps, e.g.
tests/noino_reclaim_lap.sh's kmsg_<node>.txt).  A shown pair also lists the P-DREVAL-REVAL verdicts between
its two refusals (name:ret:ino:own_affine:d_time): the revalidations of the VFS's retry.
Usage: tools/estale_pairs.py [--comm python3] [--pair-us 2000] [--show N] <kernel_log> [...]
Exit: 0 when every file was read, 2 on a usage or file error.
"""

import argparse
import re
import sys

TS = re.compile(r"^\[\s*(\d+)\.(\d+)\]\s(.*)$")
KMSG = re.compile(r"^\d+,\d+,(\d+),[^;]*;(.*)$")
KV = re.compile(r"(\w+)=(\"[^\"]*\"|\S+)")
SUPPRESSED = re.compile(r"(\S+): (\d+) callbacks suppressed")
P217_CAP = 2000
DECADES = ((100, "<100us"), (1000, "<1ms"), (10000, "<10ms"), (100000, "<100ms"),
           (1000000, "<1s"), (None, ">=1s"))


def fields(text):
    return {k: v.strip('"') for k, v in KV.findall(text)}


def read_log(path, comm):
    refusals, revals, suppressed = [], [], {}
    p217 = 0
    with open(path, errors="replace") as f:
        for line in f:
            m = TS.match(line.rstrip("\n"))
            if m:
                t_us = int(m.group(1)) * 1000000 + int(m.group(2).ljust(6, "0")[:6])
                text = m.group(3)
            else:
                m = KMSG.match(line.rstrip("\n"))
                if not m:
                    continue
                t_us = int(m.group(1))
                text = m.group(2)
            s = SUPPRESSED.search(text)
            if s:
                suppressed[s.group(1)] = suppressed.get(s.group(1), 0) + int(s.group(2))
                continue
            if "P240-QUAR-NSOP-REFUSE " in text or "P240-RBLK-NSOP-REFUSE " in text:
                kv = fields(text)
                if comm and kv.get("comm") != comm:
                    continue
                tag = "P240Q" if "P240-QUAR-NSOP-REFUSE " in text else "P240R"
                refusals.append((t_us, "%s/%s" % (tag, kv.get("op", "?")), kv.get("ino", "?"), kv))
            elif "P217-RENAME-TGT-PREFLIGHT " in text:
                kv = fields(text)
                p217 += 1
                refusals.append((t_us, "P217/rename", kv.get("vfs_tgt", "?"), kv))
            elif "P-OPEN-ESTALE " in text:
                kv = fields(text)
                if comm and kv.get("comm") != comm:
                    continue
                refusals.append((t_us, "OPEN/%s" % kv.get("site", "?"), kv.get("ino", "?"), kv))
            elif "P-DREVAL-REVAL " in text:
                kv = fields(text)
                if comm and kv.get("comm") != comm:
                    continue
                revals.append((t_us, kv.get("ret", "?"), kv.get("ino", "?"), kv.get("name", "?"),
                               kv.get("own_affine", "?"), kv.get("d_time", "?")))
    return refusals, revals, suppressed, p217


def inode_keys(r):
    """Every inode number a refusal line names: P240's ino; P217's vfs_tgt and cur_ino."""
    kv = r[3]
    if r[1].startswith("P217"):
        return {kv.get("vfs_tgt", "?"), kv.get("cur_ino", "?")} - {"0", "?"}
    return {kv.get("ino", "?")} - {"?"}


def decade(dt):
    for lim, name in DECADES:
        if lim is None or dt < lim:
            return name
    return DECADES[-1][1]


def revals_between(revals, t0, t1):
    """P-DREVAL-REVAL lines with t0 <= t <= t1 (revals sorted by time)."""
    return [x for x in revals if t0 <= x[0] <= t1]


def report(path, a):
    refusals, revals, suppressed, p217 = read_log(path, a.comm)
    refusals.sort(key=lambda r: r[0])
    revals.sort(key=lambda r: r[0])
    by_kind = {}
    for r in refusals:
        by_kind[r[1]] = by_kind.get(r[1], 0) + 1
    hist = dict.fromkeys([name for _, name in DECADES], 0)
    for i in range(1, len(refusals)):
        hist[decade(refusals[i][0] - refusals[i - 1][0])] += 1
    pairs, singles = [], []
    i = 0
    while i < len(refusals):
        if i + 1 < len(refusals) and refusals[i + 1][0] - refusals[i][0] <= a.pair_us:
            pairs.append((refusals[i], refusals[i + 1]))
            i += 2
        else:
            singles.append(refusals[i])
            i += 1
    same = sum(1 for x, y in pairs if inode_keys(x) & inode_keys(y))
    # a same-inode pair by the retry's verdict on that inode: a revalidation between the two refusals naming one
    # of the pair's inodes, ret=1 (the stale binding blessed) or ret=0 (dropped); neither when none names it
    split = {"ret1": 0, "ret0": 0, "none": 0}
    for x, y in pairs:
        keys = inode_keys(x) & inode_keys(y)
        if not keys:
            continue
        rets = {v[1] for v in revals_between(revals, x[0], y[0]) if v[2] in keys}
        split["ret1" if "1" in rets else "ret0" if "0" in rets else "none"] += 1
    combos = {}
    for x, y in pairs:
        k = "%s>%s" % (x[1], y[1])
        combos[k] = combos.get(k, 0) + 1
    print("ESTALE_PAIRS file=%s comm=%s pair_us=%d refusals=%d pairs=%d singles=%d same_inode_pairs=%d "
          "revals=%d p217=%d%s" % (path, a.comm or "*", a.pair_us, len(refusals), len(pairs), len(singles),
                                   same, len(revals), p217, " (AT ITS CAP)" if p217 >= P217_CAP else ""))
    print("  same_inode_split: reval_ret1=%d reval_ret0=%d no_reval=%d" % (split["ret1"], split["ret0"],
                                                                            split["none"]))
    print("  kinds: " + " ".join("%s=%d" % kv for kv in sorted(by_kind.items(), key=lambda kv: -kv[1])))
    print("  gap_to_previous_refusal: " + " ".join("%s=%d" % (name, hist[name]) for _, name in DECADES))
    print("  pair_kinds: " + (" ".join("%s=%d" % kv for kv in sorted(combos.items(), key=lambda kv: -kv[1]))
                              or "none"))
    if pairs:
        gaps = sorted(y[0] - x[0] for x, y in pairs)
        print("  pair_gap_us: min=%d median=%d p90=%d max=%d" % (
            gaps[0], gaps[len(gaps) // 2], gaps[min(len(gaps) - 1, (len(gaps) * 9) // 10)], gaps[-1]))
    if revals:
        inside = [len(revals_between(revals, x[0], y[0])) for x, y in pairs]
        print("  revals_between_pair: none=%d some=%d total=%d" % (
            sum(1 for n in inside if n == 0), sum(1 for n in inside if n), sum(inside)))
        after = 0
        for r in singles:
            if revals_between(revals, r[0], r[0] + a.pair_us):
                after += 1
        print("  singles_followed_by_a_reval_within_pair_us=%d of %d" % (after, len(singles)))
    if suppressed:
        print("  ratelimit_suppressed: " + " ".join("%s=%d" % kv for kv in sorted(suppressed.items())))
    shown = [(x, y) for x, y in pairs if not a.same_only or inode_keys(x) & inode_keys(y)]
    for x, y in shown[:a.show]:
        between = revals_between(revals, x[0], y[0])
        print("  PAIR +%dus %s ino=%s -> %s ino=%s revals=[%s]" % (
            y[0] - x[0], x[1], ",".join(sorted(inode_keys(x))) or "-",
            y[1], ",".join(sorted(inode_keys(y))) or "-",
            " ".join("%s:%s:%s:%s:%s" % (v[3], v[1], v[2], v[4], v[5]) for v in between)))


def main():
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--comm", default="python3", help="refusals and revalidations of this comm only ('' for all)")
    p.add_argument("--pair-us", type=int, default=2000, help="largest gap read as one operation's two attempts")
    p.add_argument("--show", type=int, default=5, help="pairs printed in full, earliest first")
    p.add_argument("--same-only", action="store_true",
                   help="print only the pairs whose two refusals name the same inode (one operation refused "
                        "on both attempts; on a node refusing several times a second, a pair of different "
                        "inodes is usually two operations)")
    p.add_argument("logs", nargs="+")
    a = p.parse_args()
    rc = 0
    for path in a.logs:
        try:
            report(path, a)
        except OSError as e:
            print("ESTALE_PAIRS file=%s ERROR %s" % (path, e))
            rc = 2
    return rc


if __name__ == "__main__":
    sys.exit(main())
