#!/usr/bin/env python3
"""Status of the comparison benchmark: one table per track, a row per
workload, a column per filesystem (and MeshXFS release), each cell the
outcome at every node count, read from each row's latest driver.log.

    python3 bench/cmpbench/status.py [RESULTS_DIR ...]

Default result sets: results-0.90.134 and results-0.90.135 in the bench's state directory
(harness/state.py, ~/.local/state/mxfs/bench).
A cell reads e.g. "2n ok · 4n 1/3 FAIL · 8n DNF":
  ok        every run of the workload passed
  k/n FAIL  k of the n runs that ran failed (DNF included)
  DNF       every run that ran did not finish within its bound
  running   the row is running this workload now
  queued    in a queue file of a result set, not reached yet
  stopped   the row ended before reaching it
  -         never run at that node count
"""
import glob
import os
import re
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(HERE)), "harness"))
from state import BENCH_STATE  # noqa: E402
DEFAULT_SETS = [os.path.join(BENCH_STATE, 'results-0.90.134'), os.path.join(BENCH_STATE, 'results-0.90.135')]
# a row with no "done" line is live only while files in its run directory
# keep changing; driver.log alone is silent for a whole workload run (an
# integ-powercut run is ~27 min), but the run's own logs move every few
LIVE_S = 900


def newest(top):
    t = 0.0
    for d, _, files in os.walk(top):
        for f in files:
            try:
                t = max(t, os.path.getmtime(os.path.join(d, f)))
            except OSError:
                pass
    return t
HEADER = re.compile(r'^=== cmpbench track=(\S+) row=(\S+) N=(\d+) .*workloads=\[([^\]]*)\]')
RUN = re.compile(r'^--- \S+ (\S+) run (\d+)/(\d+)')
FAILED = re.compile(r'^\s+(\S+) r(\d+) FAILED')
DNF = re.compile(r'^\s+(\S+) r(\d+) did not finish')
DONE = re.compile(r'^--- \S+ done:')


def read_driver(path):
    wls, runs, failed, dnf, done, current = [], {}, {}, {}, False, None
    with open(path, errors='replace') as f:
        for line in f:
            m = HEADER.match(line)
            if m:
                wls = m.group(4).split()
                continue
            m = RUN.match(line)
            if m:
                current = m.group(1)
                runs.setdefault(current, set()).add(int(m.group(2)))
                continue
            m = DNF.match(line)
            if m:
                dnf.setdefault(m.group(1), set()).add(int(m.group(2)))
                continue
            m = FAILED.match(line)
            if m:
                failed.setdefault(m.group(1), set()).add(int(m.group(2)))
                continue
            if DONE.match(line):
                done = True
    return wls, runs, failed, dnf, done, current


def cell(wl, info, live):
    wls, runs, failed, dnf, done, current = info
    if wl not in wls:
        return None
    ran = runs.get(wl, set())
    if not ran:
        return 'queued' if live else 'stopped'
    if live and wl == current:
        bad = failed.get(wl, set()) | dnf.get(wl, set())
        return f'running ({len(bad)}/{len(ran)} FAIL so far)' if bad else 'running'
    bad = failed.get(wl, set()) | dnf.get(wl, set())
    if not bad:
        return 'ok'
    if dnf.get(wl) and dnf[wl] >= ran:
        return 'DNF'
    return f'{len(bad)}/{len(ran)} FAIL'


def queued_rows(rset):
    """Rows named in a result set's queue file but with no run directory yet."""
    out = []
    qdir = os.path.join(HERE, 'queues')
    tag = os.path.basename(rset).replace('results-', '')
    for q in sorted(os.listdir(qdir)) if os.path.isdir(qdir) else []:
        if tag not in q:
            continue
        for line in open(os.path.join(qdir, q), errors='replace'):
            m = re.search(r'\b([pv]-[a-z]+) (\S+) (\d+)((?: [a-z0-9-]+)*)\s*$', line)
            if m and not line.lstrip().startswith('#') and 'CMPBENCH' in line:
                out.append((m.group(1), m.group(2), int(m.group(3)), m.group(4).split()))
    return out


def short_reason(text):
    """One or two words for why a run failed, from its driver.log line."""
    t = text or ''
    for pat, word in (('No space left', 'ENOSPC'), ('ENOSPC', 'ENOSPC'),
                      ('cannot create', "can't create"),
                      ('not a mount point', 'guest harness'), ('expected to be a mount point', 'guest harness'),
                      ('did not answer ssh', 'guest harness'),
                      ('COUNT tree=', 'count DNF'), ('TREE op=rm', 'walk DNF'),
                      ('did not finish', 'DNF'), ('rc=124', 'DNF'),
                      ('DNF', 'DNF'), ('TimeoutError', 'timeout'), ('unwritten=', 'data unwritten'),
                      ('ok=0', 'data mismatch'), ('copy failed', 'copy failed'),
                      ('gate rc=1', 'kernel errors'), ('held open', 'check blocked'),
                      ('journal slice', 'fs check'), ('check rc=', 'fs check')):
        if pat in t:
            return word
    return ' '.join(t.split()[:2]) or 'failed'


UNITS = {'seq_write': 'MiB/s', 'seq_read': 'MiB/s', 'create': 'ops/s', 'stat': 'ops/s',
         'unlink': 'ops/s', 'ops': 'ops/s', 'copy': 's', 'verify': 's', 'untar': 's',
         'rm': 's', 'walk': 's', 'find': 's', 'ls': 's', 'result': ''}
TRACKS = {'v-nvme': "VMs on clyde's NVMe LUN", 'p-qnap': 'two physical Proxmox hosts on the QNAP LUN',
          'p-drbd': 'the physical pair on DRBD'}
FS_ORDER = ['gfs2', 'ocfs2', 'cetrafs']


def html_page(vals, why, fmt, out):
    """The numbers as one HTML page: a table per track and node count, a row
    per benchmark, a column per filesystem, single-node XFS as the baseline."""
    import html as h
    import statistics
    # One MeshXFS column: the newest release that ran a cell, older ones
    # only where the newer has no result yet (tagged with their release).
    allrels = sorted({c for d in (vals, why) for k in d for c in d[k] if c.startswith('mxfs-tcp ')})
    newest_all = allrels[-1] if allrels else None
    older = {}
    for k in set(vals) | set(why):
        v, w = vals.get(k, {}), why.get(k, {})
        rels = sorted({c for c in list(v) + list(w) if c.startswith('mxfs-tcp ')})
        if not rels:
            continue
        use = rels[-1]
        if use in v:
            v['MeshXFS'] = v[use]
        if use in w:
            w['MeshXFS'] = w[use]
        if use != newest_all:
            older[k] = use.split()[1]
        for c in rels:
            v.pop(c, None)
            w.pop(c, None)
    tag = lambda k: older.get(k)
    keys = set(vals) | set(why)
    groups = sorted({(k[0], k[3]) for k in keys if k[3] > 1},
                    key=lambda g: (list(TRACKS).index(g[0]) if g[0] in TRACKS else 9, g[1]))
    body = []
    for track, n in groups:
        gk = sorted({(k[1], k[2]) for k in keys if k[0] == track and k[3] == n},
                    key=lambda b: (b[0].startswith('integ'), b[0], b[1]))
        cols = sorted({c for k in keys if k[0] == track and k[3] == n
                       for c in list(vals.get(k, {})) + list(why.get(k, {}))},
                      key=lambda c: (c.startswith('mxfs'), FS_ORDER.index(c) if c in FS_ORDER else 9, c))
        base = any((track, b, m, 1) in keys for b, m in gk)
        head = (['benchmark', 'unit'] + (['xfs, 1 node'] if base else []) +
                [c.replace('mxfs-tcp ', 'MeshXFS ').replace('mxfs-caw ', 'MeshXFS CAW ') for c in cols])
        rows = []
        for b, m in gk:
            k = (track, b, m, n)
            # the clear winner: the best filesystem beats the best of the
            # others by 10% or more (both MeshXFS releases are one filesystem;
            # single-node XFS is the baseline, not a contender)
            med = {c: statistics.median([x for x in vals[k][c] if x is not None])
                   for c in cols if c not in why.get(k, {}) and any(x is not None for x in vals.get(k, {}).get(c, []))}
            lower = UNITS.get(m, 'IOPS') == 's'
            win = None
            if len(med) > 1:
                ranked = sorted(med, key=lambda c: med[c], reverse=not lower)
                fam = lambda c: c.split()[0]
                other = [c for c in ranked[1:] if fam(c) != fam(ranked[0])]
                if other:
                    a, r = med[ranked[0]], med[other[0]]
                    if (r and a / r >= 1.10) if not lower else (a and r / a >= 1.10):
                        win = ranked[0]

            def td(k, c):
                rel = f' <span class="rel">.{tag(k).rsplit(".", 1)[1]}</span>' if c == 'MeshXFS' and tag(k) else ''
                if why.get(k, {}).get(c) == 'running':
                    return '<td class="run">running</td>'
                if c in why.get(k, {}):
                    return f'<td class="bad"><span class="x">&#x2716;</span> {h.escape(why[k][c])}{rel}</td>'
                v = [x for x in vals.get(k, {}).get(c, []) if x is not None]
                if v:
                    cls = 'num win' if c == win and k[3] > 1 else 'num'
                    return f'<td class="{cls}">{fmt(statistics.median(v))}{rel}</td>'
                if c in vals.get(k, {}):
                    return f'<td class="ok">pass{rel}</td>'
                return '<td class="none"></td>'
            cells = [td((track, b, m, 1), 'xfs')] if base else []
            cells += [td(k, c) for c in cols]
            label = b if m == 'result' else f'{b} <span class="metric">{m}</span>'
            rows.append(f'<tr><th scope="row">{label}</th><td class="unit">{UNITS.get(m, "IOPS")}</td>{"".join(cells)}</tr>')
        body.append(f'<section><h2>{h.escape(track)} <span class="nodes">{n} nodes</span></h2>'
                    f'<p class="sub">{h.escape(TRACKS.get(track, ""))}</p><div class="scroll"><table>'
                    f'<thead><tr>{"".join(f"<th>{h.escape(x)}</th>" for x in head)}</tr></thead>'
                    f'<tbody>{"".join(rows)}</tbody></table></div></section>')
    stamp = time.strftime('%Y-%m-%d %H:%M UTC', time.gmtime())
    page = f'''<title>Cluster FS Bench</title>
<meta name="claude:viewport-fit-sides" content="cover">
<link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=IBM+Plex+Sans:wght@400;600&family=IBM+Plex+Mono:wght@400;500&display=swap">
<style>
/* layout: one column of tables, a table per track and node count, sticky first column */
:root {{ --bg:#f6f7f9; --panel:#ffffff; --fg:#1b2230; --muted:#5b6578; --line:#dde2ea;
  --bad:#c62828; --badbg:#fdecec; --ok:#2e7d32; --run:#9a6700; --accent:#2f5d9f;
  --sans:"IBM Plex Sans",system-ui,sans-serif; --mono:"IBM Plex Mono",ui-monospace,monospace; }}
@media (prefers-color-scheme: dark) {{ :root:not([data-theme="light"]) {{ --bg:#11151c; --panel:#171c25; --fg:#e4e8ef;
  --muted:#98a2b3; --line:#2a3240; --bad:#ff6b6b; --badbg:#3a1d20; --ok:#7bc67e; --run:#e0b84c; --accent:#7aa7e8; color-scheme:dark }} }}
:root[data-theme="dark"] {{ --bg:#11151c; --panel:#171c25; --fg:#e4e8ef; --muted:#98a2b3; --line:#2a3240;
  --bad:#ff6b6b; --badbg:#3a1d20; --ok:#7bc67e; --run:#e0b84c; --accent:#7aa7e8; color-scheme:dark }}
body {{ background:var(--bg); color:var(--fg); font-family:var(--sans); padding-block:24px;
  padding-left:max(16px, env(safe-area-inset-left, 0px)); padding-right:max(16px, env(safe-area-inset-right, 0px)); }}
main {{ max-width:1200px; margin:0 auto; display:flex; flex-direction:column; gap:28px; }}
h1 {{ font-size:1.5rem; margin:0; text-wrap:balance; }}
.lede {{ color:var(--muted); margin:6px 0 0; max-width:70ch; line-height:1.5; }}
h2 {{ font-size:1.1rem; margin:0; display:flex; gap:10px; align-items:baseline; }}
.nodes {{ font-family:var(--mono); font-size:.85rem; color:var(--accent); font-weight:500; }}
.sub {{ color:var(--muted); margin:2px 0 10px; font-size:.85rem; }}
.scroll {{ overflow-x:auto; background:var(--panel); border:1px solid var(--line); border-radius:6px; }}
table {{ border-collapse:collapse; width:100%; font-size:.85rem; }}
th, td {{ padding:6px 10px; border-bottom:1px solid var(--line); white-space:nowrap; text-align:right; }}
thead th {{ font-size:.75rem; text-transform:uppercase; letter-spacing:.04em; color:var(--muted); background:var(--panel); }}
thead th:first-child, tbody th {{ text-align:left; position:sticky; left:0; background:var(--panel); }}
tbody th {{ font-weight:600; }}
.metric {{ font-weight:400; color:var(--muted); }}
td.unit {{ color:var(--muted); text-align:left; font-size:.75rem; }}
td.num {{ font-family:var(--mono); font-variant-numeric:tabular-nums; }}
td.win {{ font-weight:700; color:var(--accent); }}
.rel {{ font-size:.7em; color:var(--muted); font-weight:400; vertical-align:super; }}
td.bad {{ color:var(--bad); background:var(--badbg); font-weight:500; }}
.x {{ font-size:.8em; }}
td.ok {{ color:var(--ok); }}
td.run {{ color:var(--run); font-style:italic; }}
tbody tr:last-child th, tbody tr:last-child td {{ border-bottom:0; }}
.key {{ display:flex; flex-wrap:wrap; gap:14px; font-size:.8rem; color:var(--muted); }}
</style>
<main>
<header><h1>Cluster filesystem benchmark</h1>
<p class="lede">MeshXFS against GFS2, OCFS2 and single-node XFS. Each number is the median of the runs that passed (3 per benchmark).
A red cell is a failed run with its reason. Generated {stamp} by bench/cmpbench/status.py from results-0.90.134 and the 0.90.135 re-run in progress.</p></header>
<div class="key"><span style="color:var(--accent);font-weight:700">bold = clear winner (beats the next filesystem by 10% or more)</span><span>MeshXFS = 0.90.135; a small .134 marks a cell 0.90.135 has not run yet</span><span>s = seconds, lower is better</span><span>IOPS, MiB/s, ops/s: higher is better</span>
<span style="color:var(--ok)">pass = pass/fail check passed</span><span style="color:var(--run)">running = in progress</span><span>blank = not run</span></div>
{"".join(body)}
</main>
'''
    with open(out, 'w') as f:
        f.write(page)
    print(out)


def numbers(sets, want_track, html=None):
    import statistics
    sys.path.insert(0, HERE)
    import report
    # (track, wl, metric, N) -> {col: [values]} and {col: reason}
    vals, why = {}, {}
    for rset in sets:
        rel = os.path.basename(rset.rstrip('/')).replace('results-', '')
        latest = {}   # (track, row, N, wl) -> invocation dir that last ran wl
        for inv in sorted(glob.glob(os.path.join(rset, '*', '*', '*n', '20*'))):
            track, row, nn = inv.split(os.sep)[-4:-1]
            for wdir in glob.glob(os.path.join(inv, '*', 'r1')):
                latest[(track, row, int(nn[:-1]), wdir.split(os.sep)[-2])] = inv
        for (track, row, n, wl), inv in latest.items():
            if want_track and track != want_track:
                continue
            col = f'{row} {rel}' if row.startswith('mxfs') else row
            fails = {}
            drv = os.path.join(inv, 'driver.log')
            if os.path.exists(drv):
                for line in open(drv, errors='replace'):
                    m = re.match(r'^\s+(\S+) r(\d+) (FAILED|did not finish)(.*)', line)
                    if m and m.group(1) == wl:
                        fails.setdefault(int(m.group(2)), short_reason(line))
            for rundir in sorted(glob.glob(os.path.join(inv, wl, 'r*'))):
                rep = int(rundir.rsplit('r', 1)[1])
                ok, gwhy, bound = report.gate_ok(rundir)
                if not ok and gwhy == 'no gate.txt' and time.time() - newest(rundir) < LIVE_S:
                    gwhy = 'running'
                mets = report.metrics(rundir, wl)
                names = [k for k in mets if not k.endswith('_MiBs')] or ['result']
                for name in names:
                    key = (track, wl, name, n)
                    if ok and rep not in fails and name in mets:
                        vals.setdefault(key, {}).setdefault(col, []).append(mets[name]['agg'])
                    elif not ok or rep in fails:
                        why.setdefault(key, {}).setdefault(col, fails.get(rep) or short_reason(gwhy))
                    elif name == 'result':
                        vals.setdefault(key, {}).setdefault(col, []).append(None)
    if html:
        return html_page(vals, why, report.fmt, html)
    keys = sorted(set(vals) | set(why), key=lambda k: (k[0], k[3], k[1], k[2]))
    cols = sorted({c for d in list(vals.values()) + list(why.values()) for c in d},
                  key=lambda c: (c.startswith('mxfs'), ['xfs', 'gfs2', 'ocfs2'].index(c) if c in ('xfs', 'gfs2', 'ocfs2') else 9, c))
    track = None
    for k in keys:
        if k[0] != track:
            track = k[0]
            print(f'\n### {track}\n')
            print('| benchmark | nodes | unit | ' + ' | '.join(cols) + ' |')
            print('|---|---:|---|' + '---:|' * len(cols))
        unit = ''
        cells = []
        for c in cols:
            v = [x for x in vals.get(k, {}).get(c, []) if x is not None]
            if why.get(k, {}).get(c) == 'running':
                cells.append('⏳ running')
            elif c in why.get(k, {}):
                cells.append(f'❌ {why[k][c]}')
            elif v:
                cells.append(report.fmt(statistics.median(v)))
            elif c in vals.get(k, {}):
                cells.append('✅')
            else:
                cells.append('')
        u = {'seq_write': 'MiB/s', 'seq_read': 'MiB/s', 'create': 'ops/s', 'stat': 'ops/s',
             'unlink': 'ops/s', 'ops': 'ops/s', 'copy': 's', 'verify': 's', 'untar': 's',
             'rm': 's', 'walk': 's', 'find': 's', 'ls': 's', 'result': ''}
        unit = u.get(k[2], 'IOPS')
        name = k[1] if k[2] == 'result' else f'{k[1]} {k[2]}'
        print(f'| {name} | {k[3]} | {unit} | ' + ' | '.join(cells) + ' |')


def main():
    args = sys.argv[1:]
    if args and args[0] == '--numbers':
        track = args[1] if len(args) > 1 else None
        numbers(DEFAULT_SETS, track)
        return
    if args and args[0] == '--html':
        out = args[1] if len(args) > 1 else os.path.join(BENCH_STATE, 'status.html')
        numbers(DEFAULT_SETS, None, out)
        return
    sets = args or DEFAULT_SETS
    table = {}          # track -> {column: {wl: {N: cell}}}
    order = {}          # track -> workload order
    for rset in sets:
        rel = os.path.basename(rset.rstrip('/')).replace('results-', '')
        seen = set()
        for track in sorted(os.listdir(rset)):
            tdir = os.path.join(rset, track)
            if not os.path.isdir(tdir) or track == 'vm_package':
                continue
            for fs in sorted(os.listdir(tdir)):
                for nn in sorted(os.listdir(os.path.join(tdir, fs))):
                    ndir = os.path.join(tdir, fs, nn)
                    stamps = sorted(d for d in os.listdir(ndir) if d.startswith('20'))
                    if not stamps or not nn.endswith('n'):
                        continue
                    col = f'{fs} {rel}' if fs.startswith('mxfs') else fs
                    n = int(nn[:-1])
                    # oldest run first: a later run (often a re-run of the
                    # failed workloads only) overrides what it re-ran
                    for st in stamps:
                        drv = os.path.join(ndir, st, 'driver.log')
                        if not os.path.exists(drv):
                            continue
                        info = read_driver(drv)
                        live = not info[4] and time.time() - newest(os.path.dirname(drv)) < LIVE_S
                        seen.add((track, fs, n))
                        for wl in info[0]:
                            order.setdefault(track, [])
                            if wl not in order[track]:
                                order[track].append(wl)
                            c = cell(wl, info, live)
                            byn = table.setdefault(track, {}).setdefault(col, {}).setdefault(wl, {})
                            if c not in ('stopped', 'queued') or n not in byn:
                                byn[n] = c
        for track, fs, n, wls in queued_rows(rset):
            if (track, fs, n) in seen:
                continue
            col = f'{fs} {rel}' if fs.startswith('mxfs') else fs
            for wl in wls or order.get(track, []):
                order.setdefault(track, [])
                if wl not in order[track]:
                    order[track].append(wl)
                table.setdefault(track, {}).setdefault(col, {}).setdefault(wl, {})[n] = 'queued'

    for track in sorted(table):
        cols = sorted(table[track], key=lambda c: (c.startswith('mxfs'), c))
        print(f'\n### {track}\n')
        print('| workload | ' + ' | '.join(cols) + ' |')
        print('|---|' + '---|' * len(cols))
        for wl in order[track]:
            cells = []
            for c in cols:
                byn = table[track][c].get(wl, {})
                cells.append(' · '.join(f'{n}n {byn[n]}' for n in sorted(byn)) or '-')
            print(f'| {wl} | ' + ' | '.join(cells) + ' |')


if __name__ == '__main__':
    main()
