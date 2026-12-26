#!/usr/bin/env python3
"""zombie_late_writes.py <flap evidence dir> [<late_after_s>] -- writes the target executed on a muted path after its
initiator had failed that path over (tests/dir_reuse_path_flap.sh FLAP_MODE=zombie; record
D-32CAWMPATH-DIR-REUSE-ROUND7-RANK9-FAILED-WITH-READDIR-AND-LOOKUPS-WHOLE, class 3).

Reads <dir>/cuts.txt ('... epoch=<s> node=<n> net=<a|b> act=<zombie|delay>-on ... ip=<guest ip on that NIC> ...') and
<dir>/scst_sess.txt (the host sampler: 'W <epoch> <session dir> <write_cmd_count>' every 0.2 s, 'IP <epoch> <session dir>
<connection ip>' every second).  For each '-on' event at t0, the target session whose connection address is the node's
address on the cut NIC is followed: c0 its write_cmd_count at t0, cl at the first sample at or after t0 + late_after_s
(default 7: tools/mpath_settings.sh T=2 bounds detection at 4 s and the session's recovery at 2 s, so by then the
initiator has failed the path and retried its I/O on the other one), clast its last value before the session vanished
or its counter went back (a new login reusing the name).  late = clast - cl: writes the target executed on that session
after the initiator had given it up.  A cut whose session is never found is reported unmapped (not a zero).

Prints one 'CUT ...' line per event and 'ZOMBIE cuts=<n> mapped=<m> late_writes=<sum> cuts_with_late=<k>'.

--natural <row logs dir> (item round7-late-write-shape-and-natural-reach, part B2: a row with NO injection, the
sampler running passively): the events are the initiator's own path failures in the row's kept rings
(kernlog_<node>.gz: 'detected conn error', 'session recovery timed out', 'Failing path'; 'dmesg -T', UTC, 1 s), not
cuts.  For each, the node's target sessions (SCST names them after the initiator: '...:<node>-mxfs-node', '..._1') that
VANISH from the samples within 120 s are the failed ones, and late = the writes the target executed on such a session
more than late_after s after the failure.  Independently of the guests' lines, every session that was sampled and then
vanished before the sampler ended is counted (a session the target lost during the row).  Prints 'NEV ...' per event,
'GONE ...' per vanished session and 'NATURAL events=<e> nodes=<k> sessions_sampled=<s> sessions_vanished=<v>
failed_sessions=<f> late_writes=<w>'.
"""
import collections
import datetime
import glob
import gzip
import re
import sys


def open_maybe_gz(path):
    """the file, or its .gz (tests/lib/queue_compress.sh gzips a queue's large text files at QUEUE DONE)"""
    import os
    if not os.path.exists(path) and os.path.exists(path + ".gz"):
        return gzip.open(path + ".gz", "rt", errors="replace")
    return open(path, errors="replace")


def natural(d, logs, late_after):
    w = collections.defaultdict(list)
    try:
        with open_maybe_gz(d + "/scst_sess.txt") as f:
            for line in f:
                p = line.split()
                if len(p) == 4 and p[0] == "W" and p[3].isdigit():
                    w[p[2]].append((float(p[1]), int(p[3])))
    except FileNotFoundError:
        print("NATURAL events=? (no scst_sess.txt: the sampler did not run)")
        return 0
    t_end = max((s[-1][0] for s in w.values() if s), default=0.0)
    # each session name's samples split into lives: a sampler pass it is missing from (the session was gone from
    # sysfs while others were sampled) or its counter going back (a new login under the same name) starts a new
    # life; a life that ends before the sampler's last pass is a session the target lost (or a logout) during the
    # row.  Passes, not seconds: at 32 nodes one pass of 64 sessions takes up to 1.13 s (lapq_cr3b1), and a 1 s gap
    # rule split every life there.
    import bisect
    passes = sorted({t for series in w.values() for t, _ in series})
    lives = collections.defaultdict(list)          # name -> [[(t, c), ...], ...]
    for s, series in w.items():
        cur = []
        for t, c in series:
            missed = False
            if cur:
                i = bisect.bisect_right(passes, cur[-1][0])
                missed = i < len(passes) and passes[i] < t
            if cur and (missed or c < cur[-1][1]):
                lives[s].append(cur)
                cur = []
            cur.append((t, c))
        if cur:
            lives[s].append(cur)
    gone = []                                      # (name, life end, life)
    last_pass = passes[-1] if passes else 0.0
    for s, ls in lives.items():
        for life in ls:
            if life[-1][0] < last_pass:
                gone.append((s, life[-1][0], life))
                print("GONE session=%s life_start=%.3f life_end=%.3f samples=%d last_count=%d" %
                      (s.split("/")[-1], life[0][0], life[-1][0], len(life), life[-1][1]))
    ts = re.compile(r"^\[(\w{3} \w{3} +\d+ \d\d:\d\d:\d\d \d{4})\]")
    pat = re.compile(r"detected conn error|session recovery timed out|multipath: [0-9]+:[0-9]+: Failing path")
    t0 = min((s[0][0] for s in w.values() if s), default=0.0)
    events = []
    for path in sorted(glob.glob(logs + "/kernlog_*.gz")):
        node = path.split("/")[-1][len("kernlog_"):-len(".gz")]
        with gzip.open(path, "rt", errors="replace") as fh:
            for line in fh:
                if not pat.search(line):
                    continue
                m = ts.match(line)
                if not m:
                    continue
                t = datetime.datetime.strptime(" ".join(m.group(1).split()), "%a %b %d %H:%M:%S %Y").replace(
                    tzinfo=datetime.timezone.utc).timestamp()
                if t0 - 1.0 <= t <= t_end + 1.0:
                    events.append((t, node, line.rstrip()[:160]))
    failed, late_sum = set(), 0
    for t, node, txt in events:
        rx = re.compile(r":%s-mxfs-node(_\d+)?$" % re.escape(node))
        # the failed life: one of this node's session lives that was alive at the failure (within the 1 s stamp
        # resolution) and ended within 30 s after it (the target frees a session once its connection closes: seconds
        # after a real failure, up to a qdisc's delay later when the closing frames are held).  The kept rings do
        # not say which path a 'connectionN:0' or 'Failing path M:m' line belongs to, so where both of a node's
        # sessions end inside that window both are counted, and a NEV line with two failed lives is read by hand.
        fs = [(s, end, life) for s, end, life in gone if rx.search(s) and life[0][0] <= t + 1.0 and t - 1.0 <= end <= t + 30.0]
        late = 0
        for s, end, life in fs:
            key = (s, life[0][0])
            if key in failed:
                continue
            failed.add(key)
            seg = [c for tt, c in life if tt >= t + late_after]
            if len(seg) > 1:
                late += seg[-1] - seg[0]
        late_sum += late
        print("NEV t=%.0f node=%s failed_lives=%s late=%d line=[%s]" %
              (t, node, ",".join("%s@%.0f" % (s.split(":")[-1], e) for s, e, _ in fs) or "-", late, txt))
    print("NATURAL events=%d nodes=%d sessions_sampled=%d session_lives_ended=%d failed_lives=%d late_writes=%d "
          "late_after_s=%g" % (len(events), len({e[1] for e in events}), len(w), len(gone), len(failed), late_sum,
                               late_after))
    return 0


def main(argv):
    if "--natural" in argv:
        i = argv.index("--natural")
        logs = argv[i + 1]
        rest = argv[:i] + argv[i + 2:]
        return natural(rest[1], logs, float(rest[2]) if len(rest) > 2 else 7.0)
    d = argv[1]
    late_after = float(argv[2]) if len(argv) > 2 else 7.0
    import datetime
    events = []
    offs = collections.defaultdict(list)   # node -> [epoch of each '-off']
    with open(d + "/cuts.txt", errors="replace") as f:
        for line in f:
            kv = dict(re.findall(r"(\w+)=(\S+)", line))
            act = kv.get("act", "")
            if act.endswith("-off"):
                ts = line.split()[0].rstrip("Z")
                try:
                    offs[kv.get("node", "?")].append(
                        datetime.datetime.fromisoformat(ts).replace(tzinfo=datetime.timezone.utc).timestamp())
                except ValueError:
                    pass
                continue
            if not act.endswith("-on") or "epoch" not in kv:
                continue
            events.append((float(kv["epoch"]), kv.get("node", "?"), kv.get("net", "?"), kv.get("ip", "?"), act))
    w = collections.defaultdict(list)      # session dir -> [(t, count)]
    ips = collections.defaultdict(set)     # ip -> {session dir}
    try:
        with open_maybe_gz(d + "/scst_sess.txt") as f:
            for line in f:
                p = line.split()
                if len(p) == 4 and p[0] == "W" and p[3].isdigit():
                    w[p[2]].append((float(p[1]), int(p[3])))
                elif len(p) == 4 and p[0] == "IP":
                    ips[p[3]].add(p[2])
    except FileNotFoundError:
        print("ZOMBIE cuts=%d mapped=0 late_writes=0 cuts_with_late=0 (no scst_sess.txt)" % len(events))
        return 0
    mapped = late_sum = with_late = late_off_sum = 0
    for t0, node, net, ip, act in events:
        sess = sorted(ips.get(ip, ()))
        if not sess:
            print("CUT node=%s net=%s ip=%s act=%s t0=%.3f session=UNMAPPED" % (node, net, ip, act, t0))
            continue
        mapped += 1
        # the window ends when the mute is lifted: after that the path's session can log in again and carry new I/O
        t_off = min([t for t in offs.get(node, []) if t > t0] or [t0 + 3600.0])
        for s in sess:
            series = [x for x in w[s] if t0 - 1.0 <= x[0] <= t_off]
            if not series:
                print("CUT node=%s net=%s ip=%s act=%s t0=%.3f session=%s samples=0" % (node, net, ip, act, t0, s))
                continue
            c0 = None
            cl = None
            clast = None
            prev = None
            for t, c in series:
                if prev is not None and c < prev:
                    break                  # the counter went back: another login reusing the session's name
                prev = c
                if t <= t0:
                    c0 = c
                if t >= t0 + late_after and cl is None:
                    cl = c
                clast = c
            late = (clast - cl) if (cl is not None and clast is not None) else 0
            late_sum += late
            if late > 0:
                with_late += 1
            # after the restore: what the old session executed in the 3 s after the mute and the qdisc were lifted (a
            # segment the guest's closed socket still held could go out once the target's ACKs get through; measured 0
            # on lapq_cr3a3 laps z1, z2, y1).  The path's new login comes seconds later and restarts the counter (the
            # loop stops on that).
            aoff = 0
            if clast is not None:
                prev = clast
                for t, c in [x for x in w[s] if t_off < x[0] <= t_off + 3.0]:
                    if c < prev:
                        break
                    aoff += c - prev
                    prev = c
            late_off_sum += aoff
            print("CUT node=%s net=%s ip=%s act=%s t0=%.3f t_off=%.3f session=%s c_t0=%s c_late=%s c_last=%s late=%d "
                  "late_after_off=%d" % (node, net, ip, act, t0, t_off, s.split("/")[-1], c0, cl, clast, late, aoff))
    print("ZOMBIE cuts=%d mapped=%d late_writes=%d cuts_with_late=%d late_after_s=%g late_after_off=%d" %
          (len(events), mapped, late_sum, with_late, late_after, late_off_sum))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
