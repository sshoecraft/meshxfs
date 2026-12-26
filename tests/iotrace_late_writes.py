#!/usr/bin/env python3
"""iotrace_late_writes.py <flap evidence dir> [<late_after_s>] -- follow each write a muted path abandoned
(tests/dir_reuse_path_flap.sh FLAP_MODE=zombie IOTRACE=1; record
D-MPATH-ABANDONED-PATH-WRITE-EXECUTES-AFTER-ITS-RETRY-AND-LOSES-ENTRIES).

Inputs in <dir>:
  cuts.txt                '... epoch=<s> node=<n> net=<a|b> act=<mode>-on ... ip=<guest ip on the cut NIC> ...', '-off'
  scst_sess.txt           host sampler: 'W <epoch> <session dir> <write_cmd_count>', 'IP <epoch> <session dir> <ip>'
  iotrace_<node>.txt      the node's tracefs block events (trace_clock tai), writes only, with
                          'tracing_mark_write: IOTRACE-SYNC start|end realtime=<s>' lines
  iotrace_<node>_paths.txt 'PATHDEV sdX maj:min' and tests/mpath/pathstate.sh 'PATH sd=sdX portal=<ip> ...' lines
  iotrace_clock.txt       'CLOCK <node> host_before=<s> node=<s> host_after=<s>'

For each '-on' cut: the muted device is the node's path whose portal shares the cut NIC's /24.  An ABANDONED write is
one issued on the muted device inside [t0 - 2 s, t_off] that completed there with an error, was requeued there, or
never completed there.  Its RETRY is the first later issue on another device overlapping its sectors; NEWER writes are
later issues overlapping its sectors (after the retry's issue) that completed without error.  LATE FINISHES are the
muted session's write_cmd_count increments at the target after t0 + late_after_s and before t_off (host clock,
converted to the node's clock with the CLOCK offset).  A HAZARD is an abandoned write with a newer write of the same
sectors completed before the last late execution of its cut: the original could have landed over it.

WHAT THE TARGET'S COUNT IS, AND WHY IT IS NOT YET AN EXECUTION.  SCST counts a command in write_cmd_count when it
FINISHES with its parsed direction still WRITE (scst_targ.c scst_finish_cmd: io_stats[cmd->data_direction]).  A command
that ends with a status the target set -- RESERVATION CONFLICT, a CHECK CONDITION -- has its direction set to NONE first
(scst_lib.c scst_set_cmd_error_status) and is NOT counted: a late write the abandoned-write fence had refused never
shows here.  But a write that is still waiting for its Data-Out when its connection closes is aborted by the nexus-loss
task management function the close sends (iscsi-scst nthread.c close_conn, iscsi.c conn_abort /
iscsi_fail_data_waiting_cmnd) with no status set, and IS counted, although it never had its data and never executed.
With a 15 s delay on the cut NIC that close reaches the target one delay after the initiator's own connection error
(~4 s after the cut): a rise ~19 s after the cut, in control and fence arms alike, where the delayed burst's executions
are at ~15 s.  lapq_mzl9 (2026-11-27): 49 rises in the control arm's laps at +14.9..+15.1 s and none there in ten fence
laps; three rises at +18.9..+19.0 s (one control cut, two fence cuts), each beside the target's own lines 'TM fn
NEXUS_LOSS_SESS ... initiator <the muted session's>' and 'Aborted cmd ... finished' in the same 50 ms.

So when <dir>/host_scst.txt exists (the host's kernel log for the row, 'journalctl -k -o short-unix', the scst lines:
tests/dir_reuse_path_flap.sh writes it), each rise is set against it:
  late_aborted   rises that came with a NEXUS_LOSS_SESS for that session's initiator and target within
                 [rise - 1.0 s, rise + 0.5 s] and an 'Aborted cmd ... finished' line of that instant that no other rise
                 has been set against (one line excuses one command): finished by the close, never executed;
  late_execs     the rises left: executions;
  late_finished  both;
  late_rejected  the target's 'Reservation conflict (... initiator <it> ...)' lines from the cut to t_off: late writes
                 that arrived whole and were refused (the fence's own positive sign; with no fence there are none).
Without the file every rise is counted an execution, as before, and the summary says hostlog=0.

Prints CUT, ABANDONED, HAZARD lines and 'IOTRACE cuts=<n> traced=<m> abandoned=<a> with_retry=<r> with_newer=<w>
hazards=<h> late_execs=<l> late_after_s=<s> late_finished=<f> late_aborted=<a> late_rejected=<r> hostlog=<0|1>'.
Times are node wall clock (seconds, 3 decimals).
"""
import collections
import datetime
import glob
import os
import re
import sys

EV = re.compile(r"\s(\d+\.\d+): (block_rq_\w+): (\d+),(\d+) (\S+) (?:\d+ )?\(\S*\) (\d+) \+ (\d+)(?: \[([^\]]*)\])?")
MARK = re.compile(r"\s(\d+\.\d+): tracing_mark_write: IOTRACE-SYNC (\w+) realtime=(\d+\.\d+)")
# the host's kernel log, 'journalctl -k -o short-unix': '<epoch.usec> <host> kernel: ...'
H_LOSS = re.compile(r"^(\d+\.\d+) .*TM fn NEXUS_LOSS_SESS/\d+ \(mcmd \S+ initiator (\S+), target ([^\s)]+)\)")
H_ABORTED = re.compile(r"^(\d+\.\d+) .*Aborted cmd \S+ finished")
H_CONFLICT = re.compile(r"^(\d+\.\d+) .*Reservation conflict \(dev \S+ initiator ([^\s,]+),")
SESS_DIR = re.compile(r"/targets/iscsi/([^/]+)/sessions/(.+?)(?:_\d+)?$")


def load_hostlog(path):
    """-> (losses {(initiator, target): [t]}, aborted [t], conflicts {initiator: [t]}), or None without the file"""
    losses, aborted, conflicts = collections.defaultdict(list), [], collections.defaultdict(list)
    try:
        f = open(path, errors="replace")
    except FileNotFoundError:
        return None
    with f:
        for line in f:
            m = H_LOSS.match(line)
            if m:
                losses[(m.group(2), m.group(3))].append(float(m.group(1)))
                continue
            m = H_ABORTED.match(line)
            if m:
                aborted.append(float(m.group(1)))
                continue
            m = H_CONFLICT.match(line)
            if m:
                conflicts[m.group(2)].append(float(m.group(1)))
    return losses, aborted, conflicts


def iso_epoch(ts):
    return datetime.datetime.fromisoformat(ts.rstrip("Z")).replace(tzinfo=datetime.timezone.utc).timestamp()


def load_trace(path):
    """-> (events [(wall, kind, dev, rwbs, sector, nr, extra)], tai->wall offset or None)"""
    evs, marks = [], []
    with open(path, errors="replace") as f:
        for line in f:
            m = MARK.search(line)
            if m:
                marks.append(float(m.group(3)) - float(m.group(1)))
                continue
            m = EV.search(line)
            if m:
                evs.append((float(m.group(1)), m.group(2), "%s:%s" % (m.group(3), m.group(4)), m.group(5),
                            int(m.group(6)), int(m.group(7)), m.group(8) or ""))
    if not marks:
        return [], None
    off = sum(marks) / len(marks)
    return [(e[0] + off,) + e[1:] for e in evs], off


def overlaps(a_sec, a_nr, b_sec, b_nr):
    return a_sec < b_sec + b_nr and b_sec < a_sec + a_nr


def main(argv):
    d = argv[1]
    late_after = float(argv[2]) if len(argv) > 2 else 7.0
    cuts, offs = [], collections.defaultdict(list)
    with open(os.path.join(d, "cuts.txt"), errors="replace") as f:
        for line in f:
            kv = dict(re.findall(r"(\w+)=(\S+)", line))
            act = kv.get("act", "")
            if act.endswith("-off"):
                try:
                    offs[kv.get("node", "?")].append(iso_epoch(line.split()[0]))
                except ValueError:
                    pass
            elif act.endswith("-on") and "epoch" in kv:
                cuts.append((float(kv["epoch"]), kv.get("node", "?"), kv.get("net", "?"), kv.get("ip", "?")))
    clock = {}
    try:
        with open(os.path.join(d, "iotrace_clock.txt"), errors="replace") as f:
            for line in f:
                kv = dict(re.findall(r"(\w+)=(\S+)", line))
                p = line.split()
                if len(p) > 1 and kv.get("node", "none") != "none":
                    clock.setdefault(p[1], []).append(
                        float(kv["node"]) - (float(kv["host_before"]) + float(kv["host_after"])) / 2.0)
    except FileNotFoundError:
        pass
    w, ips = collections.defaultdict(list), collections.defaultdict(set)
    try:
        with open(os.path.join(d, "scst_sess.txt"), errors="replace") as f:
            for line in f:
                p = line.split()
                if len(p) == 4 and p[0] == "W" and p[3].isdigit():
                    w[p[2]].append((float(p[1]), int(p[3])))
                elif len(p) == 4 and p[0] == "IP":
                    ips[p[3]].add(p[2])
    except FileNotFoundError:
        pass
    traces = {}
    for path in glob.glob(os.path.join(d, "iotrace_*.txt")):
        node = os.path.basename(path)[len("iotrace_"):-len(".txt")]
        if node.endswith("_paths") or node in ("clock",) or node.startswith(("start_", "stop_")):
            continue
        evs, off = load_trace(path)
        devs = {}
        try:
            with open(os.path.join(d, "iotrace_%s_paths.txt" % node), errors="replace") as f:
                pd, portal = {}, {}
                for line in f:
                    p = line.split()
                    if len(p) >= 3 and p[0] == "PATHDEV":
                        pd[p[1]] = p[2]
                    elif p and p[0] == "PATH":
                        kv = dict(re.findall(r"(\w+)=(\S+)", line))
                        portal[kv.get("sd", "?")] = kv.get("portal", "?")
                devs = {sd: (pd.get(sd, "?"), portal.get(sd, "?")) for sd in portal}
        except FileNotFoundError:
            pass
        traces[node] = (evs, off, devs)
    hostlog = load_hostlog(os.path.join(d, "host_scst.txt"))
    used_aborts = set()                               # one 'Aborted cmd' line excuses one counted command
    n_ab = n_retry = n_newer = n_haz = n_late = traced = n_fin = n_closed = n_rej = 0
    for t0, node, net, ip in cuts:
        t_off = min([t for t in offs.get(node, []) if t > t0] or [t0 + 3600.0])
        sess = sorted(ips.get(ip, ()))
        lates, closed, rejected = [], 0, 0
        for s in sess:
            prev = None
            sm = SESS_DIR.search(s)
            for t, c in [x for x in w[s] if t0 - 1.0 <= x[0] <= t_off]:
                if prev is not None and c < prev:
                    break
                if prev is not None and c > prev and t >= t0 + late_after:
                    k = c - prev
                    if hostlog is not None and sm:
                        losses, aborted, _c = hostlog
                        near = [x for x in losses.get((sm.group(2), sm.group(1)), ()) if t - 1.0 <= x <= t + 0.5]
                        for x in near:
                            for ai, at in enumerate(aborted):
                                if k and ai not in used_aborts and abs(at - x) <= 0.5:
                                    used_aborts.add(ai)
                                    k -= 1
                                    closed += 1
                    lates.extend([t] * k)
                prev = c
            if hostlog is not None and sm:
                rejected += sum(1 for x in hostlog[2].get(sm.group(2), ()) if t0 < x <= t_off)
        # two sessions of one initiator share its conflict lines: count them once for the cut
        if hostlog is not None and len(sess) > 1:
            names = {SESS_DIR.search(s).group(2) for s in sess if SESS_DIR.search(s)}
            rejected = sum(1 for nm in names for x in hostlog[2].get(nm, ()) if t0 < x <= t_off)
        coff = sum(clock.get(node, [0.0])) / max(1, len(clock.get(node, [0.0])))
        lates_n = [t + coff for t in lates]          # host clock -> the node's clock
        n_late += len(lates_n)
        n_fin += len(lates_n) + closed
        n_closed += closed
        n_rej += rejected
        if node not in traces or traces[node][1] is None:
            print("CUT node=%s net=%s t0=%.3f traced=0 late_execs=%d late_finished=%d late_aborted=%d late_rejected=%d" %
                  (node, net, t0, len(lates_n), len(lates_n) + closed, closed, rejected))
            continue
        evs, off, devs = traces[node]
        sub = ".".join(ip.split(".")[:3]) + "."
        muted = [mm for sd, (mm, portal) in devs.items() if portal.startswith(sub)]
        if not muted:
            print("CUT node=%s net=%s t0=%.3f traced=1 muted_dev=UNKNOWN devs=%s" % (node, net, t0, devs))
            continue
        traced += 1
        mdev = muted[0]
        t0n, toffn = t0 + coff, t_off + coff
        # the path devices only: the dm map's own events (252:N) are the upper request, not a path's command
        pathdevs = {mm for (mm, _p) in devs.values()}
        evs = [e for e in evs if e[2] in pathdevs]
        issues = [e for e in evs if e[1] == "block_rq_issue"]
        print("CUT node=%s net=%s t0=%.3f t_off=%.3f muted_dev=%s clock_off=%.3f late_execs=%d first_late=%s last_late=%s "
              "late_finished=%d late_aborted=%d late_rejected=%d" %
              (node, net, t0n, toffn, mdev, coff, len(lates_n),
               "%.3f" % min(lates_n) if lates_n else "-", "%.3f" % max(lates_n) if lates_n else "-",
               len(lates_n) + closed, closed, rejected))
        for e in issues:
            t, _, dev, rwbs, sec, nr, _x = e
            if dev != mdev or not (t0n - 2.0 <= t <= toffn):
                continue
            ends = [x for x in evs if x[2] == dev and x[4] == sec and x[5] == nr and x[0] >= t and
                    x[1] in ("block_rq_complete", "block_rq_requeue", "block_rq_error")]
            first = ends[0] if ends else None
            if first is not None and first[1] == "block_rq_complete" and first[6].strip() in ("0", ""):
                continue                              # completed fine on its own path: not abandoned
            n_ab += 1
            how = "never-completed" if first is None else "%s[%s]@%.3f" % (first[1][9:], first[6].strip(), first[0])
            retry = next((x for x in issues if x[2] != mdev and x[0] > t and overlaps(sec, nr, x[4], x[5])), None)
            newer = []
            if retry is not None:
                n_retry += 1
                for x in issues:
                    if x[0] <= retry[0] or not overlaps(sec, nr, x[4], x[5]):
                        continue
                    comp = next((c for c in evs if c[1] == "block_rq_complete" and c[2] == x[2] and c[4] == x[4] and
                                 c[0] >= x[0]), None)
                    if comp is not None and comp[6].strip() in ("0", ""):
                        newer.append((x[0], comp[0], x[2]))
            if newer:
                n_newer += 1
            last_late = max(lates_n) if lates_n else None
            haz = bool(newer) and last_late is not None and min(c for _, c, _ in newer) < last_late
            if haz:
                n_haz += 1
            print("ABANDONED node=%s sector=%d nr=%d rwbs=%s issued=%.3f end=%s retry=%s newer=%d first_newer_done=%s%s" %
                  (node, sec, nr, rwbs, t, how,
                   "%s@%.3f" % (retry[2], retry[0]) if retry else "none", len(newer),
                   "%.3f" % min(c for _, c, _ in newer) if newer else "-", " HAZARD" if haz else ""))
    print("IOTRACE cuts=%d traced=%d abandoned=%d with_retry=%d with_newer=%d hazards=%d late_execs=%d late_after_s=%g "
          "late_finished=%d late_aborted=%d late_rejected=%d hostlog=%d" %
          (len(cuts), traced, n_ab, n_retry, n_newer, n_haz, n_late, late_after, n_fin, n_closed, n_rej,
           0 if hostlog is None else 1))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
