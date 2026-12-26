#!/bin/bash
# tests/drc_recycle_grade.sh <lap-queue-log> -- per dir_reuse_coherency lap of a tests/lap_queue.sh queue: the run's
# verdict line and artifact directory (from the lap console's 'logs:' line), the module arguments the lap ran with
# (its QUEUE starting cmd=[...]), and, summed over every node's kernel ring in the artifact (kernlog_<node>.gz,
# MXFS_KEEP_ARTIFACTS=1), the lines that say whether a cold read could have gone through a dead incarnation:
#   content    mxfs-drc-CONTENT ... MISMATCH (the row's content_bad, tests/suite/dir_reuse_coherency.sh:364)
#   drcfail    mxfs-drc-FAIL (any failed round)
#   rp_<out>   P-RECYCLE-POISONED by outcome= (kept = a poisoned shell handed out as the dead life), and how many
#              printed reread=0 / reread=1 (the switch the node ran with)
#   forced     P-DBG-RECYCLE-FORCE-POISON (dbg_recycle_force_poison's shots: a stale-marked file shell recycled as
#              poisoned and unmarked, the revocation worker's shape)
#   unmarked   P-RECYCLE-POISONED with stale_in=0 -- the branch the three switches guard -- with its outcomes
#              (unmarked_kept = the dead life handed out under the live number: the control's hazard)
#   sideread   P-RECYCLE-SIDEREAD (a stale recycle whose kept cluster buffer and platter disagree)
#   skipdbl    P3-SKIP-DBLFREE (a free of an already-free block: a stale-map free's victim-side trace)
#   efreeq     P3-EFREE-Q (AG 0 frees only; xfs/libxfs/xfs_bmap.c gates it on AG 0)
#   fault      BUG: / Oops / 'blocked for more than'
#   unretired  P34H-POISON-UNRETIRED (a poisoned shell the retire loop gave up on: its ops return -ESTALE),
#   estale     P-LKERR err=-116, drainwait P566-POISON-DRAINWAIT, retire P-POISON-RETIRE -- the D-0941 path, for
#              poison_retire_wait=0 (the pre-fix loop) against the default (lapq_dpq1w4)
#   content lines print mxfs-drc-CONTENT's cmp_rc/size/head/err fields (1 = bytes differ, 2 = open/read error)
# For D-32CAWMPATH-DIR-REUSE-ROUND7-RANK9-FAILED-WITH-READDIR-AND-LOOKUPS-WHOLE (lapq_drm*).  Reads files only;
# awk throughout (this host's grep is ugrep, whose exit status misleads watcher loops).
set -u
LOG=${1:?usage: tests/drc_recycle_grade.sh <lap-queue-log>}
[ -r "$LOG" ] || { echo "drc_recycle_grade: cannot read $LOG"; exit 2; }
awk '/QUEUE lap=[0-9]+ starting/ { n=$2; sub("lap=","",n); c=$0; sub(/.*cmd=\[/,"",c); sub(/\] [0-9T:-]+Z$/,"",c); print n "\t" c }' "$LOG" |
while IFS=$'\t' read -r lap cmd; do
    case $cmd in *dir_reuse_coherency*) ;; *) continue ;; esac
    con=${LOG%.log}_${lap}.console
    mod=$(printf '%s' "$cmd" | awk 'match($0,/MXFS_EXTRA_MODARGS="[^"]*"/) { print substr($0,RSTART+20,RLENGTH-21); exit }')
    echo "== lap $lap modargs=[${mod:-default}]"
    [ -r "$con" ] || { echo "  no console ($con)"; continue; }
    awk '/(PASS|FAIL|INCOMPLETE|SKIP)  +dir_reuse_coherency/ { sub(/^ +/,""); print "  " substr($0,1,330) }' "$con"
    ev=$(awk '/^ +logs: / { print $2; exit }' "$con")
    if [ -z "$ev" ] || [ ! -d "$ev" ]; then echo "  no artifact directory (logs: '${ev:-}')"; continue; fi
    # The ring holds the whole guest boot, earlier runs and module loads included (measured: a 32-node run's
    # kernlog_test10.gz began 90 min before it, with another load's P-RECYCLE-POISONED reread=0 lines).  Count
    # only the run's own window: from the artifact's UTC start stamp to the lap's end.  The ring's
    # '[Sun Nov  8 16:38:18 2026]' stamps are the guest's UTC clock.
    st=$(printf '%s' "${ev##*/}" | awk 'match($0,/[0-9]{8}T[0-9]{6}Z/) { s=substr($0,RSTART,15); sub("T","",s); print s }')
    wall=$(awk -v l="$lap" '$0 ~ ("QUEUE lap=" l " rc=") { if (match($0,/wall=[0-9]+/)) print substr($0,RSTART+5,RLENGTH-5) }' "$LOG")
    en=""
    if [ -n "$st" ] && [ -n "$wall" ]; then
        en=$(date -u -d "${st:0:8} ${st:8:2}:${st:10:2}:${st:12:2} UTC + $wall seconds" +%Y%m%d%H%M%S 2>/dev/null)
    fi
    [ -n "$st" ] && [ -n "$en" ] || { echo "  no run window (start '${st:-}', wall '${wall:-}'): counts would mix runs, skipped"; continue; }
    echo "  artifact $ev window ${st}..${en} UTC"
    for k in "$ev"/kernlog_*.gz; do
        [ -e "$k" ] || continue
        node=${k##*/kernlog_}; node=${node%.gz}
        zcat -f "$k" 2>/dev/null | awk -v node="$node" -v st="$st" -v en="$en" '
            BEGIN { split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", m, " "); for (i = 1; i <= 12; i++) mon[m[i]] = i }
            /^\[/ { s = substr($0, 2, index($0, "]") - 2); n = split(s, f, /[ :]+/)
                    if (n >= 7 && (f[2] in mon)) key = sprintf("%04d%02d%02d%02d%02d%02d", f[7], mon[f[2]], f[3], f[4], f[5], f[6]) }
            key == "" || key < st || key > en { next }
            { win++ }
            /mxfs-drc-CONTENT/ && /MISMATCH/ { content++; if (cl < 3) cline[++cl] = substr($0, index($0, "mxfs-drc"), 330) }
            /P34H-POISON-UNRETIRED/ { unret++ }
            /P-LKERR/ && /err=-116/ { estale++ }
            /P566-POISON-DRAINWAIT/ { drainw++ }
            /P-POISON-RETIRE/ { retire++ }
            /mxfs-drc-FAIL/ { drcfail++ }
            /P-RECYCLE-POISONED/ { o = "?"; if (match($0, /outcome=[a-z_-]+/)) o = substr($0, RSTART+8, RLENGTH-8); rp[o]++
                                   if ($0 ~ /reread=0/) r0++; if ($0 ~ /reread=1/) r1++
                                   if ($0 ~ /stale_in=0/) { st0++; st0o[o]++ } }
            /P-DBG-RECYCLE-FORCE-POISON/ { forced++ }
            /P-RECYCLE-SIDEREAD/ { side++ }
            /P3-SKIP-DBLFREE/ { skip++ }
            /P3-EFREE-Q/ { efq++ }
            /BUG:|Oops|blocked for more than/ { fault++ }
            END {
                s = ""; for (o in rp) s = s " rp_" o "=" rp[o]
                u = ""; for (o in st0o) u = u " unmarked_" o "=" st0o[o]
                printf "  %-8s lines=%d content=%d drcfail=%d%s reread0=%d reread1=%d forced=%d unmarked=%d%s sideread=%d skipdbl=%d efreeq=%d fault=%d unretired=%d estale=%d drainwait=%d retire=%d\n",
                    node, win, content, drcfail, s, r0, r1, forced, st0, u, side, skip, efq, fault, unret, estale, drainw, retire
                for (i = 1; i <= cl; i++) print "    " cline[i]
            }'
    done
done
