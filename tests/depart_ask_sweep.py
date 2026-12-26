#!/usr/bin/env python3
"""Read-only sweep of P-DEPART / P-RELALL-ACK-BARRIER lines in lap kernlogs."""
import glob, gzip, os, re, sys

EV = "/mxfs/evidence"
SEL = ["rfg8a", "rfg8b", "rfh8a", "rfh8b"]
cut = lambda s, n: s[:n]

def arm(tag, n):
    if tag.startswith("rfh"):
        return "F" if ((n + 1) // 2) % 2 == 1 else "C"
    return "n/a"

def lapkey(p):
    m = re.match(r"lapq_(rf[gh]8[ab])_(\d+)\.console", os.path.basename(p))
    return (SEL.index(m.group(1)), int(m.group(2)))

def rundir(console):
    with open(console, errors="replace") as f:
        for line in f:
            m = re.search(r"/mxfs/evidence/run_chk_clean_[^\s]*", line)
            if m:
                return m.group(0)
    return None

def load(rd, node, stamp):
    with gzip.open(f"{rd}/kernlog_{node}.gz", "rt", errors="replace") as f:
        lines = f.read().split("\n")
    for i, l in enumerate(lines):
        if f"mxfs-rowmark {stamp}" in l:
            return lines[i + 1:], True
    return lines, False

def ts(l):
    m = re.match(r"\[([^\]]*)\]", l)
    return m.group(1) if m else "?"

def nums(lines, key):
    v = []
    for l in lines:
        m = re.search(key + r"=(-?\d+)", l)
        if m: v.append(int(m.group(1)))
    return v

def mm(v): return f"min={min(v)} max={max(v)}" if v else "absent"

def main():
    consoles = sorted(
        [c for t in SEL for c in glob.glob(f"{EV}/lapq_{t}_*.console")], key=lapkey)
    wanted8b8 = None
    store = {}
    for c in consoles:
        tag, n = (lambda k: (SEL[k[0]], k[1]))(lapkey(c))
        rd = rundir(c)
        name = f"lapq_{tag}_{n}"
        if not rd:
            print(f"### {name}: NO run_chk_clean match in console; skipped"); continue
        stamp = re.search(r"(\d{8}T\d{6}Z)", os.path.basename(rd)).group(1)
        print(f"### {name} arm={arm(tag,n)} stamp={stamp} rundir={rd}")
        logs = {}
        for g in sorted(glob.glob(f"{rd}/kernlog_*.gz")):
            node = os.path.basename(g)[8:-3]
            try:
                L, found = load(rd, node, stamp)
            except Exception as e:
                print(f"  {node}: READ ERROR {e}"); continue
            logs[node] = L
            def sel(p): return [l for l in L if p in l]
            print(f"  == {node} lines_after_mark={len(L)} mark={'present' if found else 'ABSENT(whole file)'}")
            b = sel("P-RELALL-ACK-BARRIER")
            print(f"   1. BARRIER n={len(b)}")
            for l in b: print("      " + cut(l, 400))
            d = sel("P-DEPART-ASK-DECLINED")
            print(f"   2. ASK-DECLINED n={len(d)} est_ms {mm(nums(d,'est_ms'))} left_ms {mm(nums(d,'left_ms'))}")
            if d: print("      first: " + cut(d[0], 400))
            a = sel("P-DEPART-ROUTE-ASK")
            s = sel("P-DEPART-ROUTE-SERVED")
            print(f"   3. ROUTE-ASK n={len(a)} SERVED n={len(s)}")
            for l in s: print("      " + cut(l, 400))
            h = sel("P-HOFF-FREQ-DRAIN-HELD")
            print(f"   4. FREQ-DRAIN-HELD n={len(h)}")
            if h: print("      first: " + cut(h[0], 400))
            t = [l for l in L if "P-TAUTH-DEPART node=" in l]
            an = sel("P-DEPART-ROUTE-ANNOUNCE")
            print(f"   5. TAUTH-DEPART n={len(t)}; ANNOUNCE n={len(an)}")
            for l in t: print("      " + cut(l, 500))
            for l in an: print("      announce_ts=" + ts(l))
            w = sel("P-RREL-DEPART-WANTED")
            pages = []
            for l in w:
                m = re.search(r"page=(\d+)", l)
                if m and m.group(1) not in pages: pages.append(m.group(1))
            print(f"   6. RREL-DEPART-WANTED n={len(w)} distinct_pages={len(pages)} first10={pages[:10]}")
            print(f"   7. DEPART-UNCLEAN n={len(sel('P-DEPART-UNCLEAN'))} UNACKED-NO-SURVIVOR n={len(sel('P-DEPART-UNACKED-NO-SURVIVOR'))}")
            print(f"   8. ts announce={[ts(l) for l in an]} barrier={[ts(l) for l in b]} tauth={[ts(l) for l in t]}")
            ex = [l for l in L if "um_ms_max" in l or "fit_est_ms=" in l]
            um = nums(L, "um_ms_max"); fe = nums(L, "fit_est_ms")
            print(f"   extra: lines_with_um_ms_max_or_fit_est_ms={len(ex)} um_ms_max {mm(um)} fit_est_ms {mm(fe)}")
            if w: store.setdefault(name, {})[node] = pages
        if name == "lapq_rfg8b_8":
            wanted8b8 = (logs, store.get(name, {}))
    if wanted8b8:
        logs, byn = wanted8b8
        allp = []
        for pg in byn.values():
            for p in pg:
                if p not in allp: allp.append(p)
        print(f"### rfg8b_8 page cross-ref: distinct WANTED pages across nodes={len(allp)}: {allp}")
        keys = ["P-HOFF-ASK","P-DEPART-ROUTE-ASK","P-DEPART-ASK-DECLINED","P-HOFF-FREQ","FROZEN","P-TAUTH-DEPART","P960-STALLED-PAGE"]
        for p in allp:
            hits = []
            for node, L in logs.items():
                for l in L:
                    if f"page={p} " in l and any(k in l for k in keys):
                        hits.append((node, l))
            print(f"## page={p} total_matching={len(hits)} printing={min(25,len(hits))}")
            for node, l in hits[:25]:
                print(f"   {node} [{ts(l)}] " + cut(l, 300))
main()
