#!/usr/bin/env python3
"""Condense tests/depart_ask_sweep.py output to one line per node. Usage: depart_ask_compact.py sweep.out"""
import re, sys
def g(l, k):
    m = re.search(k + r"=(\S+)", l); return m.group(1) if m else "-"
lap = None; node = None; rec = {}
def flush():
    if not rec: return
    b = rec.get("b", ""); s = rec.get("s", ""); t = rec.get("t", "")
    print(f" {rec['node']:7s} bar[{g(b,'phase')} us={g(b,'unacked_start')} u3={g(b,'unacked_at_3s')} ue={g(b,'unacked_end')} left={g(b,'unacked_left')} ms={g(b,'ms')} stall={g(b,'stall')}] "
          f"decl={rec.get('decl','-')} ask={rec.get('ask','-')} srv[asks={g(s,'asks')} rel={g(s,'released')} amax={g(s,'ask_max_ms')} sa={g(s,'since_announce_ms')}] "
          f"held={rec.get('held','-')} tauth[pl={g(t,'pages_left')} ms={g(t,'ms')} pg={g(t,'pages')} fit={g(t,'fit_est_ms')}] "
          f"ann={rec.get('ann','-')} want={rec.get('want','-')} unc={rec.get('unc','-')}")
for l in open(sys.argv[1]):
    l = l.rstrip("\n")
    if l.startswith("### rfg8b_8 page"): flush(); rec = {}; break
    if l.startswith("### "):
        flush(); rec = {}; print(l[:60] if "skipped" in l else l.split(" rundir=")[0]); continue
    m = re.match(r"  == (\S+)", l)
    if m: flush(); rec = {"node": m.group(1)}; rec["mark"] = "ABSENT" if "ABSENT" in l else ""; continue
    if not rec: continue
    if "P-RELALL-ACK-BARRIER" in l: rec["b"] = rec.get("b", "") + l
    elif "P-DEPART-ROUTE-SERVED" in l: rec["s"] = l
    elif "P-TAUTH-DEPART node=" in l: rec["t"] = l
    elif "announce_ts=" in l: rec["ann"] = l.split("announce_ts=")[1][11:19]
    elif l.startswith("   2."): rec["decl"] = re.sub(r".*n=(\d+) est_ms (.*) left_ms (.*)", r"\1 est(\2) left(\3)", l).replace("min=","").replace(" max=","-")
    elif l.startswith("   3."): rec["ask"] = re.search(r"ROUTE-ASK n=(\d+)", l).group(1)
    elif l.startswith("   4."): rec["held"] = re.search(r"n=(\d+)", l).group(1)
    elif l.startswith("   6."): rec["want"] = re.sub(r".*n=(\d+) distinct_pages=(\d+).*", r"\1/\2d", l)
    elif l.startswith("   7."): rec["unc"] = re.sub(r".*UNCLEAN n=(\d+) UNACKED-NO-SURVIVOR n=(\d+)", r"\1/\2", l)
flush()
