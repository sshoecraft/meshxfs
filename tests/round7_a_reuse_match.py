#!/usr/bin/env python3
"""round7_a_reuse_match.py <flap evidence dir> <row logs dir> <delay_ms> -- did a late abandoned path write land on a
block a NEWER file was using?  (D-32CAWMPATH-DIR-REUSE-ROUND7-RANK9-FAILED-WITH-READDIR-AND-LOOKUPS-WHOLE, item
round7-late-write-shape-and-natural-reach, arm A; tests/dir_reuse_path_flap.sh FLAP_MODE=zombie IOTRACE=1 MAPLOG=1.)

HYPOTHESIS A: a write of file DATA abandoned on a failing path (an earlier round's file, whose block that round's rm
freed and a later round's file reused) executes at the target after the newer file's data was written, so the newer
file reads older bytes while every name stays whole.  This grader shows the LBA match the falsifier asks for.

Inputs:
  <dir>/iotrace_late.txt   tests/iotrace_late_writes.py: 'CUT node= ... late_execs= first_late= last_late=' then that
                           cut's 'ABANDONED node= sector= nr= rwbs= issued= ...' lines (node wall clock)
  <dir>/iotrace_clock.txt  'CLOCK <node> host_before= node= host_after=' (node - host offset per node)
  <logs>/kernlog_<node>.gz the row's kept rings: 'mxfs-drc-MAP r= rank= name= wave= t_wr= t_rd= ok= ext=<sec>+<n>,...'
                           (tests/suite/dir_reuse_coherency.sh DRC_MAPLOG=1; 512-byte LUN sectors, node wall clock),
                           'mxfs-drc-CONTENT ... MISMATCH' and 'mxfs-drc-PLATTER' lines

For each abandoned write W (issued at t on node N): its landing L = t + delay (the guest qdisc holds every frame of the
cut path exactly DELAY_MS; the target executes it on arrival).  LIKELY-LATE: its cut counted late executions at the
target and L falls within [first_late - 1 s, last_late + 1 s].  Every file whose extents overlap W's sectors is set
against L on the host clock: SAME-OR-OLDER (the file's data was durable before W was issued: W is its own write or an
older life's), and for a NEWER file (durable after W was issued): BEFORE-NEWER (W landed first; the newer write covered
it), IN-WINDOW (after the newer file was durable and before the platter check read it back: older bytes the readback
must see), AFTER-READBACK (after the readback, before the round's rm: wrong bytes nobody read).  DATA writes are the
ones with no 'M' in rwbs.

Prints one 'W ...' line per abandoned write with its matches, and
'AREUSE abandoned=<a> data=<d> data_likely_late=<l> data_reused_newer=<r> in_window=<w> in_window_platter_bad=<b>
 in_window_content_bad=<c> meta=<m> meta_reused_by_file=<mr> map_lines=<n> content_lines=<cl> platter_lines=<pl>'.
"""
import collections
import glob
import gzip
import os
import re
import sys

KV = re.compile(r"(\w+)=(\S+)")


def main(argv):
    if len(argv) < 4:
        sys.exit(__doc__)
    d, logs, delay = argv[1], argv[2], float(argv[3]) / 1000.0
    off = collections.defaultdict(list)
    try:
        with open(os.path.join(d, "iotrace_clock.txt"), errors="replace") as f:
            for line in f:
                kv = dict(KV.findall(line))
                p = line.split()
                if len(p) > 1 and kv.get("node", "none") != "none":
                    off[p[1]].append(float(kv["node"]) - (float(kv["host_before"]) + float(kv["host_after"])) / 2.0)
    except FileNotFoundError:
        pass
    o = {n: sum(v) / len(v) for n, v in off.items() if v}

    def host(node, t):
        return t - o.get(node, 0.0)

    maps = []          # (node, round, rank, name, wave, t_wr_host, t_rd_host, ok, [(sec, n)])
    content, platter = set(), set()
    n_map = n_cl = n_pl = 0
    for path in sorted(glob.glob(os.path.join(logs, "kernlog_*.gz"))):
        node = os.path.basename(path)[len("kernlog_"):-len(".gz")]
        with gzip.open(path, "rt", errors="replace") as fh:
            for line in fh:
                if "mxfs-drc-MAP " in line:
                    kv = dict(KV.findall(line[line.index("mxfs-drc-MAP "):]))
                    try:
                        ext = [(int(a), int(b)) for a, b in (x.split("+") for x in kv.get("ext", "").split(",") if "+" in x)]
                        maps.append((node, int(kv["r"]), kv["rank"], kv["name"], kv.get("wave", "?"),
                                     host(node, float(kv["t_wr"])), host(node, float(kv["t_rd"])), kv.get("ok", "?"), ext))
                        n_map += 1
                    except (KeyError, ValueError):
                        pass
                elif "mxfs-drc-CONTENT " in line and "MISMATCH" in line:
                    kv = dict(KV.findall(line[line.index("mxfs-drc-CONTENT "):]))
                    content.add((kv.get("round", "?"), kv.get("name", "?")))
                    n_cl += 1
                elif "mxfs-drc-PLATTER " in line:
                    kv = dict(KV.findall(line[line.index("mxfs-drc-PLATTER "):]))
                    platter.add((kv.get("round", "?"), kv.get("name", "?")))
                    n_pl += 1
    cut = None
    n_ab = n_data = n_dlate = n_dnew = n_win = n_wbad = n_wcbad = n_meta = n_mfile = n_lvr = n_lvr_likely = 0
    try:
        lines = open(os.path.join(d, "iotrace_late.txt"), errors="replace").read().splitlines()
    except FileNotFoundError:
        lines = []
    for line in lines:
        if line.startswith("CUT "):
            kv = dict(KV.findall(line))
            cut = kv
            continue
        if not line.startswith("ABANDONED "):
            continue
        kv = dict(KV.findall(line))
        n_ab += 1
        node = kv["node"]
        sec, nr, rwbs = int(kv["sector"]), int(kv["nr"]), kv.get("rwbs", "")
        t_iss = host(node, float(kv["issued"]))
        land = t_iss + delay
        # the landing is an INTERVAL: from issue + delay (a segment that left with the delay) to the cut's restore + 3 s.
        # Part of a write can leave the guest's socket seconds after the cut: lapq_cr3a3 lap cr3a3z1's round-5 write
        # executed ~18.6 s after its issue (the target's counter rose at ~232.0 for a write issued at 213.2 with a 15 s
        # delay), during the hold, over round 6's file
        land_hi = land
        if cut is not None and cut.get("node") == node:
            try:
                land_hi = max(land, host(node, float(cut["t_off"])) + 3.0)
            except (KeyError, ValueError):
                pass
        late_ok = False
        if cut is not None and cut.get("node") == node and cut.get("late_execs", "0") not in ("0", ""):
            try:
                fl, ll = host(node, float(cut["first_late"])), host(node, float(cut["last_late"]))
                late_ok = fl - 1.0 <= land <= ll + 1.0
            except (KeyError, ValueError):
                pass
        data = "M" not in rwbs
        # late vs retry: the original lands after its retry was issued on another path (the definition of a late
        # execution for one write; a frame the qdisc held is delivered at issue + delay)
        lvr = False
        rm = re.search(r"retry=\S+@(\d+\.\d+)", line)
        if rm:
            lvr = land > host(node, float(rm.group(1)))
        n_lvr += lvr
        n_lvr_likely += lvr and late_ok
        rel = []
        newer_hit = win = wbad = wcbad = False
        for (mn, rnd, rank, name, wave, twr, trd, ok, ext) in maps:
            if not any(a < sec + nr and sec < a + b for a, b in ext):
                continue
            if twr <= t_iss:
                kind = "SAME-OR-OLDER"
            else:
                newer_hit = True
                bad = ok == "0" or (str(rnd), name) in platter
                if land_hi < twr:
                    kind = "BEFORE-NEWER"
                elif land > trd:
                    kind = "AFTER-READBACK"
                else:
                    # the landing interval overlaps the newer file's (durable, readback) window
                    kind = "IN-WINDOW-OLDER-BYTES" if bad else "IN-WINDOW"
                    win = True
                    if bad:
                        wbad = True
                    if (str(rnd), name) in content:
                        wcbad = True
            rel.append("%s:r%d:%s(%s,wr%+.2f,rd%+.2f,ok=%s)" % (kind, rnd, name, mn, twr - land, trd - land, ok))
        if data:
            n_data += 1
            n_dlate += late_ok
            n_dnew += newer_hit
            # in_window counts a possible landing (an interval overlap); the platter's older bytes on the newer file make
            # it a measured one (in_window_platter_bad)
            n_win += win
            n_wbad += wbad
            n_wcbad += wcbad
        else:
            n_meta += 1
            n_mfile += bool(rel)
        print("W node=%s sector=%d nr=%d rwbs=%s %s issued_h=%.3f land_h=%.3f likely_late=%d late_vs_retry=%d "
              "matches=%d %s" % (node, sec, nr, rwbs, "DATA" if data else "META", t_iss, land, late_ok, lvr, len(rel),
                                 " ".join(rel[:8])))
    print("AREUSE abandoned=%d late_vs_retry=%d late_vs_retry_likely=%d data=%d data_likely_late=%d data_reused_newer=%d "
          "in_window=%d in_window_platter_bad=%d in_window_content_bad=%d meta=%d meta_reused_by_file=%d map_lines=%d "
          "content_lines=%d platter_lines=%d delay_s=%g" % (n_ab, n_lvr, n_lvr_likely, n_data, n_dlate, n_dnew, n_win,
                                                            n_wbad, n_wcbad, n_meta, n_mfile, n_map, n_cl, n_pl, delay))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
