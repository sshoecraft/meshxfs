#!/bin/sh
# modload.sh — load kernel modules one at a time, each only after the one before it has given its
# init sections back, so the same list loaded from the same layout puts every module at the same
# address every time.
#
# A module's code and data are separate allocations from the kernel's module area, each placed at
# the lowest free range that fits it.  Its init sections are allocated with them and freed after
# its init function has run, from a workqueue, once an RCU grace period has passed
# (kernel/module/main.c do_free_init).  A module loaded straight after another, as modprobe loads
# a module's dependencies back to back, lands below or above that hole depending on whether the
# free has run yet, and so does everything loaded after it: where a filesystem's code sat moved by
# a few pages from one boot to the next, and a CPU-bound run's rate moved with it (node/kaslr.sh).
#
#   modload.sh <module>...    as root.  The modules and their dependencies in modprobe's order,
#                             each once.  One line per module:
#                               MODLOAD <name> text=<address> loaded=now|before settle_ms=<n>
#                             then MODLOAD_OK, or MODLOAD_FAIL <why> and exit 1.
#
#   MODLOAD_NODE=<n>          take the modules' memory from NUMA node n only.  The pages behind a
#                             module's code are whatever the allocator had free, so the same
#                             module at the same address still sat differently in the
#                             physically indexed L2 at every load; a node nothing else allocates
#                             from hands out the same pages every time.  Needs python3 (the
#                             booted system, not the initramfs).
#
#   MODLOAD_MAP_READS=<n>     how many reads of /proc/vmallocinfo may look for a just-loaded
#                             module's code before the loader gives up on it (default 5; 1 is a
#                             single read, as this loader did before).  A read that misses it and
#                             a later one that finds it print
#                               MODLOAD_REREAD <name> text=<address> reads=<n>
#                             before that module's MODLOAD line.
#
# POSIX sh and busybox only: the initramfs runs it too (node/kaslr.sh).
set -u
MAP_READS=${MODLOAD_MAP_READS:-5}
fail() { echo "MODLOAD_FAIL $*"; exit 1; }
text_of() { awk -v n="$1" '$1 == n {print $6}' /proc/modules; }
# bound <cmd>...: the command under MPOL_BIND to MODLOAD_NODE (vmalloc, and so a module's memory,
# follows the loading task's memory policy), or as it is without MODLOAD_NODE
bound() {
    if [ -z "${MODLOAD_NODE:-}" ]; then "$@"; return; fi
    python3 -c 'import ctypes, os, sys
libc = ctypes.CDLL(None, use_errno=True)
mask = ctypes.c_ulong(1 << int(sys.argv[1]))
if libc.syscall(238, 2, ctypes.byref(mask), ctypes.c_ulong(64)) != 0:  # set_mempolicy(MPOL_BIND)
    sys.exit("set_mempolicy: " + os.strerror(ctypes.get_errno()))
os.execvp(sys.argv[2], sys.argv[2:])' "$MODLOAD_NODE" "$@"
}

# mapped <address>...: true if any of the addresses lies inside an allocation of the vmalloc area
# (compared as strings: both sides print 16 lowercase hex digits).
mapped() {
    echo "$@" | tr ' ' '\n' | awk 'NR == FNR {if ($1 != "") a["x" $1] = 1; next}
        { split($1, r, "-"); s = "x" r[1]; e = "x" r[2]
          for (k in a) if (s <= k && k < e) f = 1 }
        END {exit !f}' - /proc/vmallocinfo
}

# settle <name>: wait until none of the module's init sections is mapped any more.  First the
# module's own code must be found mapped: /proc/vmallocinfo prints hashed pointers while
# kernel.kptr_restrict is 0 (the kernel's default, so in the initramfs), and nothing would ever
# match, so every module would look settled at once.
# One read of the file is not enough to say the code is not there.  The kernels the bench runs
# (6.8) generate /proc/vmallocinfo as a seq_file over the list of vmalloc allocations, one page per
# read(), and each read() walks to its starting entry by count; an allocation freed below that
# point between two of the reader's read() calls moves the entry at the boundary out of every
# page, and module allocations are the highest addresses, the end of the list.  A module's code
# stays mapped from its load to its unload, so the first read that finds it answers the question
# and the reads before it were misses
# (D-BENCH-INITRAMFS-LOADER-STOPS-BEFORE-MXFS-AND-KEEPS-NO-REASON).
settle() {
    t=$(cat /sys/module/"$1"/sections/.text 2>/dev/null)
    r=1
    until mapped "$t"; do
        [ "$r" -lt "$MAP_READS" ] \
            || { echo "MODLOAD_FAIL $1: its code ($t) is not found in /proc/vmallocinfo in $r read(s), which hides real addresses (kernel.kptr_restrict=$(cat /proc/sys/kernel/kptr_restrict))"; exit 1; }
        r=$((r + 1))
    done
    [ "$r" = 1 ] || echo "MODLOAD_REREAD $1 text=$t reads=$r"
    i=0
    while :; do
        a=$(cat /sys/module/"$1"/sections/.init.* 2>/dev/null)
        if [ -z "$a" ] || ! mapped $a; then ms=$((i * 20)); return 0; fi
        i=$((i + 1))
        [ "$i" -lt 500 ] || return 1
        sleep 0.02
    done
}

[ $# -gt 0 ] || fail "usage: modload.sh <module>..."
[ -r /proc/vmallocinfo ] || fail "/proc/vmallocinfo is not readable (needs root)"
# What was loaded before this list: in the initramfs, what the kernel loaded itself during boot.
echo "MODLOAD_BEFORE $(sort -k6 /proc/modules | awk '{printf "%s%s@%s", s, $1, $6; s = ","}')"
order=""
for m in "$@"; do
    deps=$(modprobe --show-depends "$m" 2>&1) || fail "modprobe --show-depends $m: $(echo $deps)"
    for p in $(echo "$deps" | awk '$1 == "insmod" {print $2}'); do
        n=${p##*/}; n=${n%%.ko*}; n=$(echo "$n" | tr - _)
        case " $order " in *" $n "*) ;; *) order="$order $n" ;; esac
    done
done
[ -n "$order" ] || fail "no module to load for: $*"
for n in $order; do
    if [ "$(cat /sys/module/"$n"/initstate 2>/dev/null)" = live ]; then
        echo "MODLOAD $n text=$(text_of "$n") loaded=before settle_ms=0"
        continue
    fi
    # modprobe's own words on a failure: with -q it said nothing, and the loader's log was all
    # there was to read
    err=$(bound modprobe "$n" 2>&1) || fail "modprobe $n${MODLOAD_NODE:+ (bound to node $MODLOAD_NODE)}: $(echo $err)"
    settle "$n" || fail "$n: its init sections were still allocated 10 s after it loaded"
    echo "MODLOAD $n text=$(text_of "$n") loaded=now settle_ms=$ms"
done
echo "MODLOAD_OK"
