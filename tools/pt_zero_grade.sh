#!/bin/bash
# tools/pt_zero_grade.sh <queue-label> <lap> -- the per-node counts the lapq_bvf1 / lapq_bif1 READs grade a
# path-cut row on (D-BMBT-LEAF-IMAGE-ZEROED-IN-MEMORY-THEN-WRITTEN-BY-PASSTHROUGH-FALLBACK,
# D-MPATH-INODE-INIT-WRITE-FAILURE-SHUTS-DOWN-THE-CREATOR), read from the row's kept kernel logs.
#
# Prints, per node: failed passthrough writes by site (bmbt = mxfs_buf_write_fua, init = xfs_ialloc_inode_init),
# the private copy zeroed (P-PT-WRITE-BOUNCE-ZEROED), a caller's source changed (P-PT-WRITE-SRC-CHANGED, split by
# site), image changed in the bmbt write, zeroed leaf writes (P63-LEAFWR owner=0), zero bmbt lookups, the init
# write's bio fallback (ok / failed) and carve failures, dialloc dirty cancels, shutdowns and corruption lines;
# then the row's RESULT and the next lap's volume-check RESULT.  Counts only: the READ is applied by the reader.
# Every zgrep is bounded (60 s).  The log read for a node is the row's followed kernel log, kmsg_<node>.txt.gz in the
# harness's out= directory (tests/dir_reuse_path_flap.sh KEEP_KMSG), when the row kept one, else run.sh's
# kernlog_<node>.gz, which is only the 16 MiB ring read at the row's end.  Each node's line says which (src=) and
# whether that log reaches back to the row's first cut (from=<its first line's time> first_cut=<cuts.txt's first
# act=zombie-on/delay-on> covers=yes|no|?): covers=no means a cut's evidence was lost and the row cannot be graded
# from this log.
# Every count is windowed to the row: only lines stamped at or after the row's start (the UTC time in the out=
# directory's name, else the run directory's) are counted, and each node's line prints that start as row_start=.
# The followed log begins with a dump of the node's whole ring, which still holds the PREVIOUS row's lines when the
# node was not rebooted between rows: lapq_bvf2 lap 2 (bvf2f1) counted bif1 lap 50's 02:41:21 refusal of daddr 11832
# (P-PT-WRITE-SRC-CHANGED, a zero leaf, the intended shutdown) as its own, 16 minutes before its first cut.
# Unstamped continuation lines go with the stamped line before them.
set -u
L=${1:?queue label}; N=${2:?lap number}
EVD=${LAPQ_EVIDENCE_DIR:-/mxfs/evidence}
con=$EVD/lapq_${L}_$N.console
[ -r "$con" ] || { echo "no console $con" >&2; exit 2; }
d=$(grep -a -o "$EVD/run_dir_reuse_coherency_[0-9TZ]*-pool-[a-z0-9-]*" "$con" | sort -u | head -1)
[ -n "$d" ] && [ -d "$d" ] || { echo "no run directory named in $con" >&2; exit 2; }
out=$(grep -a -o "out=$EVD/[0-9TZ]*_drcflap_[A-Za-z0-9_.-]*" "$con" | head -1); out=${out#out=}
echo "lap=$N run=$d out=${out:-?}"
stamp=$(basename "${out:-$d}" | grep -o '[0-9]\{8\}T[0-9]\{6\}Z' | head -1)
[ -n "$stamp" ] || { echo "no start time in ${out:-$d}" >&2; exit 2; }
rs=$(date -u -d "${stamp:0:4}-${stamp:4:2}-${stamp:6:2} ${stamp:9:2}:${stamp:11:2}:${stamp:13:2}" +%s) || exit 2
win=$(mktemp -d) || exit 2
trap 'rm -rf -- "$win"' EXIT
c() { local v; v=$(grep -a -c -E -- "$1" "$2" 2>/dev/null); echo "${v:-0}"; }
window() {  # <log.gz> <out>: the log's lines stamped at or after the row's start (rs, epoch UTC)
    timeout 60 zcat "$1" 2>/dev/null | TZ=UTC awk -v rs="$rs" '
        BEGIN { split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", mn, " "); for (i = 1; i <= 12; i++) mi[mn[i]] = i; keep = 0 }
        match($0, /^\[[A-Z][a-z][a-z] ([A-Z][a-z][a-z]) +([0-9]+) ([0-9]+):([0-9]+):([0-9]+) ([0-9]+)\]/, m) {
            keep = (mktime(m[6] " " mi[m[1]] " " m[2] " " m[3] " " m[4] " " m[5]) >= rs)
        }
        keep' > "$2"
}
cut1=""
[ -n "$out" ] && [ -r "$out/cuts.txt" ] &&
    cut1=$(grep -a -m1 -E 'act=(zombie|delay)-on|act=down' "$out/cuts.txt" | grep -o '^[0-9T:.-]*Z')
for k in "$d"/kernlog_*.gz; do
    n=${k##*/kernlog_}; n=${n%.gz}
    src=kernlog
    [ -n "$out" ] && [ -s "$out/kmsg_$n.txt.gz" ] && { k=$out/kmsg_$n.txt.gz; src=followed; }
    from=$(timeout 60 zcat "$k" 2>/dev/null | grep -a -m1 -o '^\[[A-Z][a-z][a-z] [A-Z][a-z][a-z] [ 0-9]* [0-9:]* [0-9]*\]' | tr -d '[]')
    cov='?'
    if [ -n "$from" ] && [ -n "$cut1" ]; then
        fe=$(date -u -d "$from" +%s 2>/dev/null); ce=$(date -u -d "$cut1" +%s 2>/dev/null)
        [ -n "$fe" ] && [ -n "$ce" ] && { if [ "$fe" -le "$ce" ]; then cov=yes; else cov=no; fi; }
    fi
    echo "$n src=$src from=[${from:-?}] first_cut=${cut1:-none} covers=$cov row_start=$stamp"
    window "$k" "$win/$n.txt"
    k=$win/$n.txt
    printf '%s ptfail_bmbt=%s ptfail_init=%s bounce_zeroed=%s src_changed_bmbt=%s src_changed_init=%s img_changed=%s leaf_zero=%s lookup_zero=%s init_bio_ok=%s init_bio_fail=%s carve_fail=%s dialloc_cancel=%s shutdown=%s corruption=%s\n' "$n" \
        "$(c 'P-PT-WRITE-FAILED.*site=mxfs_buf_write_fua' "$k")" \
        "$(c 'P-PT-WRITE-FAILED.*site=xfs_ialloc_inode_init' "$k")" \
        "$(c 'P-PT-WRITE-BOUNCE-ZEROED' "$k")" \
        "$(c 'P-PT-WRITE-SRC-CHANGED.*site=mxfs_buf_write_fua' "$k")" \
        "$(c 'P-PT-WRITE-SRC-CHANGED.*site=xfs_ialloc_inode_init' "$k")" \
        "$(c 'P-BMBT-IMAGE-CHANGED-IN-WRITE' "$k")" \
        "$(c 'P63-LEAFWR owner=0 ' "$k")" \
        "$(c 'P975-BMBT-LOOKUP-BAD.*cached_magic=0x00000000' "$k")" \
        "$(c 'P133-ICLUSTER-SYNCINIT-BIO-FALLBACK.*bio_rc=0 ' "$k")" \
        "$(c 'P133-ICLUSTER-SYNCINIT-BIO-FALLBACK.*bio_rc=-' "$k")" \
        "$(c 'P133-ICLUSTER-SYNCINIT-FAIL' "$k")" \
        "$(c 'P-CREATE-DIRTY-CANCEL site=dialloc' "$k")" \
        "$(c 'Shutting down filesystem' "$k")" \
        "$(c 'Corruption|Metadata corruption|CRC error' "$k")"
done
grep -a '^RESULT' "$con" | tail -1 | cut -c1-200
vc=$EVD/lapq_${L}_$((N + 1)).console
[ -r "$vc" ] && grep -a '^RESULT' "$vc" | tail -1 | cut -c1-200
exit 0
