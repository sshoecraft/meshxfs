#!/usr/bin/env python3
"""Lane step seconds by command class for lanes ending in the 0.90.134 window (read-only)."""
import re,glob,collections
from datetime import datetime,timezone
ts=lambda s:datetime.strptime(s,"%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp()
lo=ts("2026-10-21T21:27:20Z");hi=ts("2026-10-25T02:07:53Z")
pat=re.compile(r'^(\S+Z) step (\d+) end rc=(-?\d+) (\d+)s: (.*)$')
def strip(c):
    while True:
        n=re.sub(r'^(\S+=("[^"]*"|\S*)\s+|timeout(\s+--foreground)?(\s+-k\s+\d+)?\s+\d+\s+|env\s+)','',c)
        if n==c:return c
        c=n
def klass(c):
    s=strip(c)
    if 'lane_after.sh' in s or re.match(r'(sleep|until|for|while)\b',s): return 'WAIT: '+(s.split()[0] if 'lane_after' not in s else 'lane_after.sh')
    w=s.split()
    if not w:return '?'
    if w[0].endswith('run.sh'):return 'run.sh '+w[1] if len(w)>1 else 'run.sh'
    if w[0] in('python3','bash') and len(w)>1:return w[0]+' '+w[1]
    return w[0]
n=0;steps=0;tot=0;cat=collections.Counter();cn=collections.Counter();lanes=[]
for d in glob.glob('/mxfs/evidence/lanes/*/summary.log'):
    E=[m for m in (pat.match(l.strip()) for l in open(d,errors='replace')) if m]
    if not E:continue
    t=ts(E[-1].group(1))
    if not lo<=t<=hi+7200:continue
    n+=1;lanes.append(d)
    for m in E:
        s=int(m.group(4));steps+=1;tot+=s;k=klass(m.group(5));cat[k]+=s;cn[k]+=1
print("lanes",n,"steps",steps,"total_step_s",tot)
w=sum(v for k,v in cat.items() if k.startswith('WAIT'))
print("WAIT steps total s",w,"steps",sum(v for k,v in cn.items() if k.startswith('WAIT')))
rs=sum(v for k,v in cat.items() if k.startswith('run.sh'));print("run.sh total s",rs,"steps",sum(v for k,v in cn.items() if k.startswith('run.sh')))
print("classes total",len(cat),"top 30:")
for k,v in cat.most_common(30):print(f"  {k} | {cn[k]} steps | {v} s")
