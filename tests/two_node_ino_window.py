#!/usr/bin/env python3
"""tests/two_node_ino_window.py <evidence dir> <from> <to> <inode> [max lines] -- both nodes' kernel lines on one inode, merged.

Reads kmsg_1.txt and kmsg_2.txt of a lap, puts them on one clock (each node's median realns= minus its own timestamp) and
prints the lines naming ino=<inode> between <from> and <to>, given in realns seconds.  A capture can hold an earlier lap of
the same boot: take the times from the last start marker in the file.
"""
import re,sys
d,lo,hi,ino=sys.argv[1],float(sys.argv[2]),float(sys.argv[3]),sys.argv[4]
lim=int(sys.argv[5]) if len(sys.argv)>5 else 120
out=[]
for k in (1,2):
    rows=[]; offs=[]
    for l in open(f'{d}/kmsg_{k}.txt',errors='replace'):
        m=re.match(r'\[\s*(\d+\.\d+)\] (.*)',l)
        if not m: continue
        t=float(m.group(1)); rows.append((t,m.group(2)))
    # offset from the lines near the window (clock slew): use all realns pairs then nearest
    pairs=[(t,int(re.search(r'realns=(\d{19})',x).group(1))/1e9-t) for t,x in rows if 'realns=' in x and re.search(r'realns=(\d{19})',x)]
    import statistics
    o=statistics.median([p[1] for p in pairs[-4000:]])
    for t,x in rows:
        if lo<=t+o<=hi and (re.search(rf'ino={ino}\b',x) or re.search(r'DUL-',x)):
            out.append((t+o,k,x))
out.sort()
print(len(out),'lines')
for t,k,x in out[:lim]:
    print(f'{t-lo:9.6f} n{k} {x[:290]}')
