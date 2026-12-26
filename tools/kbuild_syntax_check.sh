#!/bin/bash
# kbuild_syntax_check.sh — compile one source file of the module for syntax
# and type errors only, with the exact flags its last kbuild compile used,
# writing nothing: no object, no dependency file, no objtool pass.  For
# checking an edit while rig lanes are running on the tree's mxfs.ko, where
# `make modules` would replace the module under them.
#
# The flags come from the file's kbuild record (<dir>/.<name>.o.cmd, line 1,
# "savedcmd_<obj> := <gcc ...> ; <objtool ...>").  Only the compiler command
# is taken: the record continues past the first ';' with objtool on the old
# object, and running that rewrote the object and froze the build.  The
# dependency-file option and the -o target are removed and -fsyntax-only
# added.  The paths in it are relative to the kernel build directory.
#
# Usage: tools/kbuild_syntax_check.sh [--obj <out.o>] <file.c> [kernel build dir]
#   default kernel build dir: /lib/modules/$(uname -r)/build
#   --obj  compile the whole way into <out.o>, a path outside the tree, instead
#          of syntax only: the warnings only the compiler's back end gives
#          (-Wframe-larger-than, which the module build treats as a failure)
#          appear too.  The tree's object, dependency file and mxfs.ko are
#          still untouched, and objtool still does not run.
#   --define NAME[=V]  (repeatable) compile as if NAME were defined: a
#          kcompat probe added since the tree's pal/linux/mxfs_kcompat.h was
#          generated reads absent until the next build runs it, so the code it
#          guards is compiled here only with the define given by hand.
#   --stack-usage  (with --obj) also write every function's stack use, in
#          bytes, to <out>.su beside the object (gcc -fstack-usage).  It counts
#          the arguments pushed for calls as well ("dynamic,bounded"), so it is
#          larger than the frame the kernel's limit is checked against.
#   --frame-warn N  (with --obj) warn for every function whose frame is over
#          N bytes (-Wframe-larger-than=N after the kernel's own): the number
#          the kernel's limit compares, printed below the limit, so a frame can
#          be followed across an edit on a compiler that does not yet warn.
#   --mask NAME  (repeatable) compile as if the probe NAME were absent although
#          this kernel's generated header defines it: the code a kernel without
#          the API compiles (its #else) is checked here.  The header is included
#          by path (xfs/xfs_platform.h), so no include path can hide it, and a
#          define cannot be taken back from the command line.  So a copy of
#          <file.c> is compiled instead, outside the tree, with every NAME in it
#          renamed NAME_MASKED; its quoted includes resolve from <file.c>'s own
#          directory (-iquote), as the original's do.  NAME must appear in
#          <file.c>.  The copy is removed afterwards.
#   --source <copy.c>  compile <copy.c>, an edited copy of <file.c> kept
#          outside the tree (a held patch's version of it), with <file.c>'s
#          flags; its quoted includes resolve from <file.c>'s directory, as
#          the original's do.  <file.c> names the kbuild record and is not read.
#          Not with --mask.
# Exit status is the compiler's; its diagnostics go to stderr.
set -u
OBJ=
DEFS=
SU=
FW=
MASKS=
COPY=
while :; do
    case "${1:-}" in
        --source)
            COPY=${2:?usage: kbuild_syntax_check.sh --source <copy.c> <file.c> [kernel build dir]}
            [ -r "$COPY" ] || { echo "kbuild_syntax_check: --source $COPY: not readable" >&2; exit 2; }
            COPY=$(cd -- "$(dirname -- "$COPY")" && pwd)/$(basename -- "$COPY")
            shift 2 ;;
        --obj)
            OBJ=${2:?usage: kbuild_syntax_check.sh [--obj <out.o>] [--stack-usage] [--define NAME[=V]] <file.c> [kernel build dir]}
            shift 2
            case "$OBJ" in /*) ;; *) OBJ=$(pwd)/$OBJ ;; esac ;;
        --stack-usage)
            SU=" -fstack-usage"
            shift ;;
        --frame-warn)
            case "${2:-}" in
                ''|*[!0-9]*) echo "kbuild_syntax_check: --frame-warn needs a byte count" >&2; exit 2 ;;
            esac
            FW=" -Wframe-larger-than=$2"
            shift 2 ;;
        --define)
            case "${2:-}" in
                [A-Za-z_]*) ;;
                *) echo "kbuild_syntax_check: --define needs NAME[=V]" >&2; exit 2 ;;
            esac
            case "$2" in *[!A-Za-z0-9_=]*) echo "kbuild_syntax_check: --define $2: letters, digits, _ and = only" >&2; exit 2 ;; esac
            DEFS="$DEFS -D$2"
            shift 2 ;;
        --mask)
            case "${2:-}" in
                [A-Za-z_]*) ;;
                *) echo "kbuild_syntax_check: --mask needs NAME" >&2; exit 2 ;;
            esac
            case "$2" in *[!A-Za-z0-9_]*) echo "kbuild_syntax_check: --mask $2: letters, digits and _ only" >&2; exit 2 ;; esac
            MASKS="$MASKS $2"
            shift 2 ;;
        *) break ;;
    esac
done
SRC=${1:?usage: kbuild_syntax_check.sh [--obj <out.o>] <file.c> [kernel build dir]}
KDIR=${2:-/lib/modules/$(uname -r)/build}
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SRC=$(cd -- "$(dirname -- "$SRC")" && pwd)/$(basename -- "$SRC")
CMD="$(dirname -- "$SRC")/.$(basename -- "${SRC%.c}").o.cmd"
[ -r "$CMD" ] || { echo "kbuild_syntax_check: no kbuild record $CMD (build the module once first)" >&2; exit 2; }
[ -d "$KDIR" ] || { echo "kbuild_syntax_check: no kernel build directory $KDIR" >&2; exit 2; }
line=$(head -1 "$CMD")
line=${line#*:= }
line=${line%%;*}
case "$line" in
    *" $SRC"*|*" ${SRC#$REPO/}"*) ;;
    *) echo "kbuild_syntax_check: $CMD does not compile $SRC" >&2; exit 2 ;;
esac
# shellcheck disable=SC2001  # sed handles the option's comma-joined argument
line=$(echo "$line" | sed -e 's/ -Wp,-MMD,[^ ]*//' -e 's/ -o [^ ]*//')
if [ -n "$OBJ" ]; then
    case "$OBJ" in
        "$REPO"/*) echo "kbuild_syntax_check: --obj $OBJ is inside the tree; name a path outside it" >&2; exit 2 ;;
    esac
elif [ -n "$SU$FW" ]; then
    echo "kbuild_syntax_check: --stack-usage and --frame-warn need --obj: a syntax-only pass lays out no frame" >&2
    exit 2
fi
if [ -n "$COPY" ]; then
    [ -z "$MASKS" ] || { echo "kbuild_syntax_check: --source and --mask together are not supported" >&2; exit 2; }
    case "$COPY" in
        "$REPO"/*) echo "kbuild_syntax_check: --source $COPY is inside the tree; the tree's own file is checked without --source" >&2; exit 2 ;;
    esac
    echo "kbuild_syntax_check: compiling $COPY with the flags of $SRC" >&2
    # the copy in the original's place on the command line, after the
    # original's directory for its quoted includes
    case "$line" in
        *" $SRC"*) line=${line/ $SRC/ -iquote $(dirname -- "$SRC") $COPY} ;;
        *) line=${line/ ${SRC#$REPO/}/ -iquote $(dirname -- "$SRC") $COPY} ;;
    esac
fi
MDIR=
if [ -n "$MASKS" ]; then
    MDIR=$(mktemp -d "${TMPDIR:-/tmp}/kbuild_mask.XXXXXX") || exit 2
    MSRC="$MDIR/$(basename -- "$SRC")"
    sedargs=()
    for m in $MASKS; do
        grep -q -w -- "$m" "$SRC" || { echo "kbuild_syntax_check: --mask $m: not in $SRC" >&2; rmdir -- "$MDIR"; exit 2; }
        sedargs+=(-e "s/\\<$m\\>/${m}_MASKED/g")
    done
    sed "${sedargs[@]}" "$SRC" > "$MSRC" || { rmdir -- "$MDIR"; exit 2; }
    echo "kbuild_syntax_check: compiling a copy of $SRC with$MASKS masked: $MSRC" >&2
    # the copy in the original's place on the command line, after the
    # original's directory for its quoted includes
    case "$line" in
        *" $SRC"*) line=${line/ $SRC/ -iquote $(dirname -- "$SRC") $MSRC} ;;
        *) line=${line/ ${SRC#$REPO/}/ -iquote $(dirname -- "$SRC") $MSRC} ;;
    esac
fi
cd "$KDIR" || exit 2
if [ -n "$OBJ" ]; then
    eval "$line $DEFS$SU$FW -o \"\$OBJ\""
else
    eval "$line $DEFS -fsyntax-only"
fi
rc=$?
if [ -n "$MDIR" ]; then
    rm -f -- "$MSRC"
    rmdir -- "$MDIR"
fi
exit $rc
