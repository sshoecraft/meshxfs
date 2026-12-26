#!/usr/bin/env python3
"""Where wall-clock time of the 0.90.134 verification window went (read-only)."""
import json,collections,sys,re,glob,os
from datetime import datetime,timezone
def ts(s):
    if len(s)==10: return datetime.fromisoformat(s).replace(tzinfo=timezone.utc).timestamp()
    return datetime.strptime(s,"%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp()
recs=[json.loads(l) for l in open('data/criteria.runs.jsonl')]
cand=[r for r in recs if r.get('candidate')=='0.90.134']
lo=min(r['iso'] for r in cand); hi=max(r['iso'] for r in cand)
cb=sorted({r['build'] for r in cand})
print("candidate=0.90.134 records:",len(cand),"builds:",len(cb),"first",lo,"last",hi,"wall_h",(ts(hi)-ts(lo))/3600)
W=[r for r in recs if r.get('build') and len(r['iso'])>10 and lo<=r['iso']<=hi and r.get('kind')=='run']
print("all build!=null runs in window:",len(W),"of",len(recs),"total records; with elapsed_s:",sum('elapsed_s' in r for r in W))
def rep(S,label):
    print("\n=====",label,len(S))
    cfg=collections.defaultdict(list)
    for r in S: cfg[r['config']].append(r)
    print("config | runs | sum_elapsed_s | first | last | nonPASS | repeats(runs beyond first per build,config,row) | distinct(build,row)")
    for c,L in sorted(cfg.items(),key=lambda t:-sum(r.get('elapsed_s',0) for r in t[1])):
        k=collections.Counter((r['build'],r['row']) for r in L)
        rp=sum(v-1 for v in k.values())
        print(c,len(L),sum(r.get('elapsed_s',0) for r in L),min(r['iso'] for r in L),max(r['iso'] for r in L),sum(r['outcome']!='PASS' for r in L),rp,len(k),sep=' | ')
    tot=sum(r.get('elapsed_s',0) for r in S)
    wall=ts(max(r['iso'] for r in S))-ts(min(r['iso'] for r in S))
    print("TOTAL row sum_s",tot,"window wall_s",wall,"ratio",tot/wall)
    print("outcomes",collections.Counter(r['outcome'] for r in S))
    # gaps
    T=sorted(ts(r['iso']) for r in S)
    g=[(T[i+1]-T[i],T[i],T[i+1]) for i in range(len(T)-1) if T[i+1]-T[i]>1800]
    g.sort(reverse=True)
    f=lambda x:datetime.fromtimestamp(x,timezone.utc).strftime("%FT%TZ")
    print("gaps>30min:",len(g),"sum_s",sum(x[0] for x in g))
    for x in g[:10]:print("  gap_s",int(x[0]),f(x[1]),"->",f(x[2]))
    rows=collections.defaultdict(lambda:[0,0])
    for r in S:
        a=rows[(r['config'],r['row'])];a[0]+=r.get('elapsed_s',0);a[1]+=1
    print("distinct (config,row):",len(rows),"top15 by summed elapsed:")
    for k,v in sorted(rows.items(),key=lambda t:-t[1][0])[:15]:print("  ",k,v[0],"s in",v[1],"runs")
rep(cand,"A: candidate==0.90.134 records")
rep(W,"B: all build!=null runs in A's window")
# lanes
print("\n===== lanes")
start=lo;end=hi
pat=re.compile(r'^(\S+Z) step (\d+) end rc=(-?\d+) (\d+)s: (.*)$')
nl=0;ns=0;tot=0;cat=collections.Counter();catn=collections.Counter()
def klass(c):
    c=re.sub(r'^(\w+=\S+\s+|timeout( -k \d+)? \d+\s+)+','',c)
    c=re.sub(r'^(timeout( --foreground)?( -k \d+)? \d+\s+)','',c)
    if 'lane_after' in c: return 'scripts/lane_after.sh'
    if c.startswith('sleep'): return 'sleep'
    m=re.match(r'(\S+(?:\s+\S+)?)',c)
    w=c.split()
    if w and w[0].endswith('run.sh'): return w[0]+' '+(w[1] if len(w)>1 else '')
    return w[0] if w else '?'
for d in glob.glob('/mxfs/evidence/lanes/*/summary.log'):
    ends=[];firstts=None
    for l in open(d,errors='replace'):
        m=pat.match(l.strip())
        if m: ends.append(m)
    if not ends: continue
    t0=ts(ends[-1].group(1))
    if not(ts(lo)-0<=t0<=ts(hi)+7200): continue
    nl+=1
    for m in ends:
        ns+=1;s=int(m.group(4));tot+=s;k=klass(m.group(5));cat[k]+=s;catn[k]+=1
print("lanes with step-end lines whose last step ended in [lo,hi+2h]:",nl,"steps:",ns,"total step s:",tot)
for k,v in cat.most_common(25):print("  ",k,catn[k],"steps",v,"s")
