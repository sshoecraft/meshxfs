#!/bin/bash
# tools/compile_check_obj.sh — compile-check named objects of the module after a
# source edit, WITHOUT touching the build tree.
#
# Building mxfs.ko in place while a lap queue or lane can deploy the tree's
# module swaps the build under it (a relink mid-queue splits a sweep across two
# srcversions).  This replays each named object's OWN recorded compile command
# from its .cmd file, exactly as tools/warn_sweep.sh does, with the output sent
# to /dev/null: only the first clause of the recorded command (the compile; the
# objtool tail would rewrite the real object), -Wp,-MMD dropped.  The tree's
# objects, mxfs.ko and the dependency files are left exactly as they were.
#
# Usage:  tools/compile_check_obj.sh dlm/dlm_caw.o dlm/v5_mount.o ...
# Prints each object's compiler diagnostics and 'RC <rc> <obj>'; exits 1 if any
# object failed to compile.
ROOT=$(cd "$(dirname "$0")/.." && pwd)
KDIR=/lib/modules/$(uname -r)/build
[ $# -gt 0 ] || { echo "usage: $0 <obj.o> [<obj.o> ...]" >&2; exit 2; }
fail=0
for obj in "$@"; do
    obj=${obj#./}
    cmdfile=$ROOT/$(dirname "$obj")/.$(basename "$obj").cmd
    [ -r "$cmdfile" ] || { echo "no recorded command for $obj ($cmdfile): build first" >&2; fail=1; continue; }
    line=$(sed -n '1s/^savedcmd_[^ ]* := //p' "$cmdfile")
    [ -n "$line" ] || { echo "no savedcmd line in $cmdfile" >&2; fail=1; continue; }
    line=${line%%;*}
    case " $line " in *" -c "*) ;; *) echo "$obj: recorded command is not a compile" >&2; fail=1; continue ;; esac
    line=$(printf '%s\n' "$line" | sed 's#-Wp,-MMD,[^ ]* ##')
    line=${line//-o $ROOT\/$obj/-o /dev/null}
    line=${line//-o $obj/-o /dev/null}
    case " $line " in *" -o /dev/null "*) ;; *) echo "$obj: could not redirect the output to /dev/null; refusing to run" >&2; fail=1; continue ;; esac
    ( cd "$KDIR" && eval "$line" ) 2>&1
    rc=$?
    echo "RC $rc $obj"
    [ "$rc" = 0 ] || fail=1
done
exit $fail
