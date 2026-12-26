#!/usr/bin/env python3
"""tests/node_lock_timeline.py <kmsg file> <arm> <next arm> <start, e.g. 2026-12-24T03:44:43.251Z> <seconds>

One node's lock waits and releases in time order through one slow operation, from the kernel log of a
tests/samefile_rename_lap.sh lap run with PROBES=P138-ACQ,P138-BAST,P139-LOCKTOTAL.  The start is the one the
workload's SLOWEST line prints.  ACQ: an acquire that ended there (wait in ms, mode 3 shared, 5 exclusive);
REL: a release that ended there; total: a whole acquire over 0.8 s, with the swaps it lost.
"""
import re,sys,calendar,time
f,a,b,t0s,dur=sys.argv[1],sys.argv[2],sys.argv[3],sys.argv[4],float(sys.argv[5])
hms,fr=t0s.rstrip('Z').split('.')
t0=calendar.timegm(time.strptime(hms,'%Y-%m-%dT%H:%M:%S'))+float('0.'+fr)
L=open(f,errors='replace').read().split('\n')
s=[i for i,l in enumerate(L) if l.endswith('SRL-'+a)][-1]
off=None; rows=[]
for l in L[s:]:
    if l.endswith('SRL-'+b): break
    m=re.match(r'\[\s*([\d.]+)\] (?:\[(\d+)\] )?mxfs: (P138-ACQ|P138-BAST|P139-LOCKTOTAL) (.*)',l)
    if not m: continue
    d=dict(re.findall(r'(\w+)=(-?\w+)',m[4])); t=float(m[1])
    if 'realms' in d: off=int(d['realms'])/1000-t
    rows.append((t,m[2],m[3],d))
for t,tid,k,d in rows:
    r=t+off-t0
    if not (-1<=r<=dur): continue
    if k=='P138-ACQ': x='ACQ ino=%s mode=%s wait=%s rc=%s'%(d['ino'],d['mode'],d['elapsed_ms'],d['rc'])
    elif k=='P138-BAST': x='    REL ino=%s dur=%d ms unlock=%d ms held %s ms (pid %s sys %s)'%(d['ino'],int(d['dur_us'])//1000,int(d['sx'])//1000,d['gage_ms'],d['gpid'],d['gsys'])
    else: x='  total ino=%s mode=%s %s ms retries=%s compat=%s register=%s yield=%s'%(d['ino'],d['req'],d['total_ms'],d['retries'],d['ea_compat'],d['ea_regwait'],d['yield_bo'])
    print('%7.3f %-6s %s'%(r,tid,x))
