#!/bin/bash
# tests/mpath/link_blip_grade.sh <evidence dir> [...] — what a path-fault row did to the paths a
# collapse took the node's key from (D-MPATH-LINK-BLIP-COLLAPSE-LEAVES-KEYLESS-PATH-IN-SERVICE),
# read from the kernel logs the row kept (PF_KEEP_KMSG=1: kmsg_<node>_fromnode.gz).
#
# One line per node:
#   collapsed   P-MPF-ROUND verdict=COLLAPSED: the key removed from every nexus but one
#   gated       P-MPF-LOST-PATH-GATED: a path so treated, taken out of service
#   returned    P-PR-LOST-PATH-RETURNED: registered again and back in service
#   paused      P-PR-LOST-GATE-PAUSED: not registered again within 3 s (the outage was longer); said once per loss
#   filled      P-PR-PATH-FILLED: late registrations in all
#   sd_conf     writes or probes a path refused with RESERVATION CONFLICT (the fill's own probe of
#               a keyless path is one, so this is not zero on a good run)
#   dm_conf     conflicts that came out of the multipath map: the filesystem's own writes failed.
#               This is the defect; a good run has 0
#   unproven    P-PR-PATH-FILL-UNPROVEN: registered, and the path did not answer with the key yet
#   unrecog     P-PR-KNOWN-PATH-UNRECOGNISED: a registered path refused, its registration still listed
#   fenced      P-MPF-ROUND verdict=FENCED: the node took a refusal for a peer's fence
#   shut        the filesystem shut down or withdrew
# Counted from the row's own mark (PF-MARK-, written before its load); a log without it is marked, and
# its counts are lower bounds that may hold an earlier lap's.  A node that shut down and mounted
# again inside the row is counted through both mounts.
set -u
[ $# -ge 1 ] || { echo "usage: $0 <evidence dir> [...]" >&2; exit 2; }
for d in "$@"; do
    found=0
    for f in "$d"/kmsg_*_fromnode.gz; do
        [ -r "$f" ] || continue
        found=1
        n=$(basename "$f" _fromnode.gz); n=${n#kmsg_}
        zcat "$f" | awk -v d="$(basename "$d")" -v n="$n" '
            # the ring outlives the module: laps before this one on the same boot are in it
            /PF-MARK-/ {c=g=r=e=f=s=m=u=q=x=w=0; start=1}
            /P-MPF-ROUND .*verdict=COLLAPSED/ {c++}
            /P-MPF-LOST-PATH-GATED/ {g++}
            /P-PR-LOST-PATH-RETURNED/ {r++}
            /P-PR-LOST-GATE-PAUSED/ {e++}
            /P-PR-PATH-FILLED/ {f++}
            /P-PR-PATH-FILL-UNPROVEN/ {u++}
            /P-PR-KNOWN-PATH-UNRECOGNISED/ {q++}
            /P-MPF-ROUND .*verdict=FENCED/ {x++}
            /sd [0-9:]+: .*reservation conflict/ {s++}
            /reservation conflict error, dev dm-/ {m++}
            /P-WITHDRAW|shut down due to log error|Filesystem has been shut down/ {w++}
            END {printf "%s %s collapsed=%d gated=%d returned=%d paused=%d filled=%d sd_conf=%d dm_conf=%d unproven=%d unrecog=%d fenced=%d shut=%d%s\n",
                 d, n, c, g, r, e, f, s, m, u, q, x, w, start ? "" : " RING-START-LOST"}'
    done
    [ "$found" = 1 ] || echo "$(basename "$d") NO-KMSG (the row kept no kernel log)"
done
