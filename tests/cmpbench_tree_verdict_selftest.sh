#!/bin/bash
# tests/cmpbench_tree_verdict_selftest.sh -- does the benchmark's tree-untar-rm tell a run that did not
# finish from one that failed?  Needs no rig: it runs the real bench/cmpbench/wl/tree.sh and
# harness/wl/remount.sh with a stand-in for the ssh command that answers as the nodes would.
#
# tree-untar-rm counts each node's tree from the other node, each count under a 90 s bound.  The exit
# code it ends with is what the results page says of the run (harness/row.sh, report_page.py):
#   0    every file was there: the numbers are shown
#   124  a count was stopped by its bound and had met no error: DNF
#   1    a count ended short, met an error or said nothing: failed
# The one that must never happen is a count that did not finish ending in 0.
#
# Usage: tests/cmpbench_tree_verdict_selftest.sh        exit 0 when every case ends as it should
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W=$(mktemp -d) || exit 2
trap 'rm -rf -- "$W"' EXIT

mkdir "$W/tree" "$W/bin"
for i in 1 2 3 4 5; do echo "$i" > "$W/tree/f$i"; done
tar --zstd -C "$W" -cf "$W/tree.tar.zst" tree || exit 2
md5sum "$W/tree.tar.zst" | cut -c1-32 > "$W/md5"

# <node> <command>: the answer of one node.  $W/count.<owner> and $W/rm hold this case's answers.
cat > "$W/bin/ssh" <<EOF
#!/bin/bash
n="\$1"; shift
case "\$*" in
*"md5sum "*)            cat "$W/md5" ;;
*"/tree.sh untar "*)    echo "TREE op=untar host=\$n s=1.0 t0=1 t1=2"; echo STEP_RC=0 ;;
*"/tree.sh count "*)    o="\${*##*/tree.sh count }"; o="\${o%%;*}"; cat "$W/count.\${o##*/}" ;;
*"/tree.sh rm "*)       cat "$W/rm" ;;
*" umount "*)           echo UMOUNT_OK ;;
*" mount "*)            echo MOUNT_OK ;;
esac
EOF
chmod +x "$W/bin/ssh"

whole='TREE op=count host=x s=20.000 files=5 errors=0
STEP_RC=0'
cut='TREE op=count host=x s=90.000 files=2 errors=0 killed=1
STEP_RC=124'
cut_err='TREE op=count host=x s=90.000 files=2 errors=3 killed=1
COUNT_ERROR find: a: Stale file handle
STEP_RC=124'
short='TREE op=count host=x s=20.000 files=4 errors=0
STEP_RC=0'
rm_ok='TREE op=rm host=x s=1.0 t0=1 t1=2
STEP_RC=0'
rm_cut='STEP_RC=124'

bad=0 k=0
# one <what> <exit it must end with> <answer for a's tree> <answer for b's tree> <answer of rm>
one() {
    local out rc
    k=$((k + 1)); out="$W/out/case$k/r1"; mkdir -p "$out"
    printf '%s\n' "$3" > "$W/count.a"; printf '%s\n' "$4" > "$W/count.b"; printf '%s\n' "$5" > "$W/rm"
    CB_SSH="$W/bin/ssh" CB_NODE_CB=/cb CB_FS=/cb/fs.sh CB_ROW=x CB_DEV=x CB_FSID= CB_WWID= CB_KOMD5=x CB_BOUND=900 \
        CMPBENCH_TREE_TAR="$W/tree.tar.zst" timeout 60 "$ROOT/bench/cmpbench/wl/tree.sh" tree-untar-rm "$out" /mnt/x a b > "$out/log" 2>&1
    rc=$?
    if [ "$rc" = "$2" ]; then echo "ok    exit $rc  $1"
    else echo "WRONG exit $rc, not $2  $1"; sed 's/^/      /' "$out/log" | tail -8; bad=1; fi
}
one "both counts found every file"                               0   "$whole"   "$whole" "$rm_ok"
one "both counts stopped by their bound, no error"               124 "$cut"     "$cut"   "$rm_ok"
one "one count stopped by its bound, the other whole"            124 "$cut"     "$whole" "$rm_ok"
one "a count stopped by its bound after errors"                  1   "$cut_err" "$whole" "$rm_ok"
one "a count that ended short"                                   1   "$short"   "$whole" "$rm_ok"
one "one count stopped by its bound, the other short"            1   "$cut"     "$short" "$rm_ok"
one "a count that said nothing"                                  1   ""         "$whole" "$rm_ok"
one "a count stopped by its bound before it could say anything"  1   "STEP_RC=124" "$whole" "$rm_ok"
one "rm stopped by its bound"                                    124 "$whole"   "$whole" "$rm_cut"
[ "$bad" = 0 ] && echo "TREE_VERDICT_SELFTEST PASS $k cases" || echo "TREE_VERDICT_SELFTEST FAIL"
exit $bad
