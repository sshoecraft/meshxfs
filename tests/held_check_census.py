#!/usr/bin/env python3
"""Count phantom-grant lines in the kernel logs run.sh kept for its rows.

A phantom grant is a cached directory lock this node no longer holds on the wire.
The module names each one it detects (xfs/xfs_mxfs_ilock.c, xfs/xfs_mxfs_authority.c):

  P106-STALE-EX           a served cached directory EX whose backing record is gone
  P106-STALE-EX-BAIL      that serve undone, the grant demoted, the slow path taken
  P-TCPEX-REACQ           the idle cached-EX check found the same (first 800 only)
  P108-REACQUIRE          the idle 1 s check found the node holds less than it cached
  P42-STALEEX-SERVE       the same on a low-numbered directory (ino <= 256)
  P247-AUTH-PHANTOM-LOSS  any of the three unwinds while the authority certificate
                          was proving (pr_warn, printed without dynamic debug)
  P6-DIRPHANTOM           the serve and phantom totals, when a harness asked for them

All but P247 are dynamic-debug probes: they print only on a module loaded with
dyndbg=+p (tests/setup/prep_node.sh loads it so).  The file a row keeps is the
node's ring at the row's end (run.sh pull_row_artifacts: dmesg -T), and a busy
node's ring wraps inside a 32-node row, so each file is reported as COVERED (the
row's own start mark, 'mxfs-rowmark <run id>', is still in it) or PARTIAL (it is
not: the ring begins after the row began, and the file says nothing of the part
that scrolled out).  A zero from this script is a zero over the covered spans
only.  How many checks ran is in the ring only for a row whose suite wrote the
module's counters there at its end (mxfs-drc-HELDCHK, dir_reuse_coherency since
2026-11-18: p106_check_n, verify_site_*_n and what they found); for such a row
the HELDCHK line is the count, and it does not depend on the ring's reach.

Usage: tests/held_check_census.py [-j N] <run dir>...
  each <run dir> holds kernlog_<node>.gz files.  -j: files read at once (default 4;
  the evidence store shares the rig's drive, so keep it small beside running laps).
  Prints one line per run, every matching line with its node, and the totals.
"""
import glob
import os
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

TAGS = ("P106-STALE-EX-BAIL", "P106-STALE-EX", "P106-INJECT-CONSUMED", "P-TCPEX-REACQ",
        "P108-REACQUIRE", "P42-STALEEX-SERVE", "P247-AUTH-PHANTOM-LOSS", "P6-DIRPHANTOM",
        "P-RECYCLE-PHANTOM", "P303-VERIFY-BREAKER")
# P-RECYCLE-PHANTOM (xfs_mxfs_dir_data.c mxfs_dlm_recycle_grant_check) is the one check
# that covers a regular file: a recycled inode whose cached grant the DLM no longer
# records (first 64 lines per load).  P303-VERIFY-BREAKER carries the node's count of
# completed held-check samples (sampled=), the only denominator a ring can hold.
# WITNESS: P-DIRFAST-REFRESH-WHY is a probe of the same file and macro as the P106
# lines; a file that shows it had dynamic debug on for that file's probes.
WITNESS = "P-DIRFAST-REFRESH-WHY"
PAT = r"mxfs: (P106-|P-TCPEX-REACQ|P108-REACQUIRE|P42-STALEEX-SERVE|P247-AUTH-PHANTOM-LOSS|P6-DIRPHANTOM" \
      r"|P-RECYCLE-PHANTOM|P303-VERIFY-BREAKER|P-DIRFAST-REFRESH-WHY)" \
      r"|mxfs-rowmark |P-HOSTID-LOAD|PHASE=ls-done|mxfs-drc-HELDCHK "
# mxfs-drc-HELDCHK: the row's own end-of-run read of the module's check counters
# (tests/suite/dir_reuse_coherency.sh drc_stall_counts), cumulative since the node's
# module load.  A row's share is its line less the line of the row before it in the
# same load, when the ring still holds that one.
HELD = ("p106_check_n", "p106_stale_n", "p106_bail_n", "verify_site_s6_n", "verify_site_s7_n",
        "verify_site_direx_n", "direx_reacq_n", "verify_site_p108_n", "p108_reacq_n",
        "recycle_grant_cached", "recycle_grant_phantom", "recycle_grant_unsampled",
        "verify_sampled", "verify_timeout", "verify_skip_breaker", "verify_skip_inflight")
TAGRE = re.compile(r"mxfs: (P[0-9A-Za-z]*-[A-Za-z0-9-]+)")


def scan(path):
    """One pass of the whole file through grep; the first stamped line through head."""
    r = {"path": path, "counts": {t: 0 for t in TAGS}, "lines": [], "marks": [], "loads": 0,
         "ls_done": 0, "first": "", "err": "", "witness": 0}
    try:
        head = subprocess.run("zcat -f -- '%s' 2>/dev/null | head -n 5" % path, shell=True,
                              capture_output=True, timeout=120)
        for l in head.stdout.decode("utf-8", "replace").splitlines():
            if l.startswith("["):
                r["first"] = l[1:l.index("]")] if "]" in l else ""
                break
        # the witness lines are counted in the pipe (thousands per file), never carried here
        p = subprocess.run("zcat -f -- '%s' 2>/dev/null | LC_ALL=C /usr/bin/grep -a -E '%s' | "
                           "LC_ALL=C awk '/%s/ { w++; next } { print } END { print \"WITNESS-COUNT \" w + 0 }'"
                           % (path, PAT, WITNESS), shell=True, capture_output=True, timeout=900)
    except subprocess.TimeoutExpired:
        r["err"] = "timeout"
        return r
    # A kept ring is the node's whole boot: in a board run it holds the rows before
    # this one too.  'own' counts only what follows this row's own start mark;
    # 'since_load' is what the current module load has printed (P-RECYCLE-PHANTOM stops
    # at 64 lines per load, so a load already at 64 can show no more for a later row).
    base = os.path.basename(os.path.dirname(path))
    r["own"] = {t: 0 for t in TAGS}
    r["since_load"] = {t: 0 for t in TAGS}
    r["events"] = []
    r["held_own"] = None
    r["held_prev"] = None
    # Every row of one board run carries the same run id in its mark, and the ring
    # at this row's end holds the marks of the rows before it too: this row's own
    # mark is the LAST one with its run id.
    out = p.stdout.decode("utf-8", "replace").splitlines()
    last_own = -1
    for i, l in enumerate(out):
        if "mxfs-rowmark " in l and base.endswith(l.split("mxfs-rowmark ", 1)[1].strip().rsplit("-", 1)[0]):
            last_own = i
    # A ring with no row mark of any run and no module load began after this row
    # did (it wrapped inside the row; the file is taken at the row's end): every
    # line it holds is the row's own.  A ring that holds another run's mark or a
    # load but not this row's is left unattributed.
    wrapped_inside = last_own < 0 and not any("mxfs-rowmark " in l or "P-HOSTID-LOAD" in l for l in out)
    r["wrapped_inside"] = wrapped_inside
    for i, l in enumerate(out):
        in_own = wrapped_inside or 0 <= last_own < i
        if l.startswith("WITNESS-COUNT "):
            r["witness"] = int(l.split()[1])
            continue
        if "mxfs-rowmark " in l:
            r["marks"].append(l.split("mxfs-rowmark ", 1)[1].strip())
            continue
        if "P-HOSTID-LOAD" in l:
            r["loads"] += 1
            r["since_load"] = {t: 0 for t in TAGS}
            r["held_prev"] = None
            continue
        if "mxfs-drc-HELDCHK " in l:
            kv = {}
            for w in l.split("mxfs-drc-HELDCHK ", 1)[1].split():
                k, _, v = w.partition("=")
                if k in HELD and v.isdigit():
                    kv[k] = int(v)
            if in_own:
                r["held_own"] = kv
            else:
                r["held_prev"] = kv
            continue
        if "PHASE=ls-done" in l:
            r["ls_done"] += 1
            continue
        m = TAGRE.search(l)
        if m and m.group(1) in r["counts"]:
            t = m.group(1)
            r["counts"][t] += 1
            r["since_load"][t] += 1
            im = re.search(r"imode=0(\d\d)", l)
            ino = re.search(r"ino=(\d+)", l)
            r["events"].append((t, l[1:l.index("]")] if l.startswith("[") and "]" in l else "",
                                ino.group(1) if ino else "", im.group(1) if im else "", in_own))
            if in_own:
                r["own"][t] += 1
                r["lines"].append(l[:300])
    return r


def main():
    args = sys.argv[1:]
    jobs = 4
    if args and args[0] == "-j":
        jobs = int(args[1])
        args = args[2:]
    if not args:
        print(__doc__)
        return 2
    grand = {t: 0 for t in TAGS}
    g_files = g_cov = g_runs = g_silent = g_capped = 0
    seen = set()     # (node, stamp, ino, tag): one event, however many later rows' rings repeat it
    seen_own = set()
    uniq = {}        # (tag, reg|dir) -> distinct events
    uniq_own = {}    # (tag, reg|dir, test) -> distinct events inside that test's own row
    uniq_day = {}    # (tag, day) -> distinct events
    with ThreadPoolExecutor(max_workers=jobs) as ex:
        for d in args:
            d = d.rstrip("/")
            files = sorted(glob.glob(os.path.join(d, "kernlog_*.gz")),
                           key=lambda p: int(re.sub(r"\D", "", os.path.basename(p)) or 0))
            if not files:
                print("RUN %s NO kernlog_*.gz" % d)
                continue
            base = os.path.basename(d)
            res = list(ex.map(scan, files))
            tot = {t: 0 for t in TAGS}
            whole = {t: 0 for t in TAGS}
            capped = 0
            cov = 0
            partial = []
            lsd = []
            errs = 0
            silent = [os.path.basename(r["path"])[len("kernlog_"):-len(".gz")] for r in res if not r["witness"]]
            g_silent += len(silent)
            for r in res:
                node = os.path.basename(r["path"])[len("kernlog_"):-len(".gz")]
                # the row's own mark: 'mxfs-rowmark <RUN_ID>-<ns>', RUN_ID the tail of the dir's name
                own = any(base.endswith(mk.rsplit("-", 1)[0]) for mk in r["marks"])
                cov += own
                if not own:
                    partial.append("%s(from %s%s)" % (node, r["first"][4:19] if r["first"] else "?",
                                                      "" if r.get("wrapped_inside") else ", NOT ATTRIBUTED"))
                lsd.append(r["ls_done"])
                errs += bool(r["err"])
                if r["err"]:
                    continue
                capped += r["since_load"]["P-RECYCLE-PHANTOM"] >= 64
                for t in TAGS:
                    tot[t] += r["own"][t]
                    whole[t] += r["counts"][t]
                    grand[t] += r["own"][t]
                test = re.sub(r"^run_(.*?)_2026.*$", r"\1", base)
                for t, stamp, ino, im, own in r["events"]:
                    key = (node, stamp, ino, t)
                    kind = "reg" if im == "10" else "dir" if im == "40" else "other" if im else "-"
                    # an event is inside exactly one row's window; the rows after it
                    # in the same boot hold it as an earlier line, and the run dirs
                    # are not read in time order, so the two sets are kept apart
                    if own and key not in seen_own:
                        seen_own.add(key)
                        k2 = (t, kind, test)
                        uniq_own[k2] = uniq_own.get(k2, 0) + 1
                    if key in seen:
                        continue
                    seen.add(key)
                    uniq[(t, kind)] = uniq.get((t, kind), 0) + 1
                    day = "".join(stamp.split()[1:3]) + stamp[-4:] if stamp else "?"
                    uniq_day[(t, day)] = uniq_day.get((t, day), 0) + 1
            g_files += len(res)
            g_cov += cov
            g_runs += 1
            g_capped += capped
            print("RUN %s files=%d covered=%d partial=%d probe_silent=%d recycle_cap_reached=%d ls_done=%d..%d "
                  "read_errors=%d OWN-ROW %s | WHOLE-RING %s"
                  % (base, len(res), cov, len(res) - cov, len(silent), capped, min(lsd), max(lsd), errs,
                     " ".join("%s=%d" % (t, tot[t]) for t in TAGS),
                     " ".join("%s=%d" % (t, whole[t]) for t in TAGS if whole[t])))
            hsum = {k: 0 for k in HELD}
            hnodes = hchecked = hsince = 0
            for r in res:
                if r["err"] or not r["held_own"]:
                    continue
                hnodes += 1
                prev = r["held_prev"] or {}
                hsince += not r["held_prev"]
                d = {k: r["held_own"].get(k, 0) - prev.get(k, 0) for k in HELD}
                hchecked += (d["p106_check_n"] + d["verify_site_direx_n"] + d["verify_site_p108_n"]) > 0
                for k in HELD:
                    hsum[k] += d[k]
            if hnodes:
                print("  HELDCHK nodes_reporting=%d of %d, nodes_with_a_check=%d, counted_since_load_on=%d (no earlier "
                      "row's line in the ring): %s"
                      % (hnodes, len(res), hchecked, hsince, " ".join("%s=%d" % (k, hsum[k]) for k in HELD)))
            else:
                print("  HELDCHK none: this row's suite did not read the check counters")
            if partial:
                print("  PARTIAL %s" % " ".join(partial))
            if silent:
                print("  PROBE-SILENT (no %s line: dynamic debug off, or the ring holds none) %s"
                      % (WITNESS, " ".join(silent)))
            shown = 0
            for r in res:
                node = os.path.basename(r["path"])[len("kernlog_"):-len(".gz")]
                for l in r["lines"]:
                    if shown < 4:
                        print("  %s %s" % (node, l))
                    shown += 1
            if shown > 4:
                print("  ... %d more own-row lines not printed" % (shown - 4))
    print("TOTAL runs=%d files=%d covered=%d partial=%d probe_silent=%d files_at_recycle_cap=%d OWN-ROW %s"
          % (g_runs, g_files, g_cov, g_files - g_cov, g_silent, g_capped,
             " ".join("%s=%d" % (t, grand[t]) for t in TAGS)))
    print("DISTINCT EVENTS (node, second, inode; a board run's later rows repeat an earlier row's lines):")
    for k in sorted(uniq):
        print("  %s %s: %d" % (k[0], k[1], uniq[k]))
    print("DISTINCT EVENTS INSIDE A ROW'S OWN WINDOW, by the row's test:")
    for k in sorted(uniq_own, key=lambda k: (-uniq_own[k], k)):
        print("  %s %s in %s: %d" % (k[0], k[1], k[2], uniq_own[k]))
    print("DISTINCT EVENTS BY DAY:")
    for k in sorted(uniq_day, key=lambda k: (k[0], k[1][-4:], k[1])):
        print("  %s %s: %d" % (k[0], k[1], uniq_day[k]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
