#!/bin/bash
# vmpool_selftest.sh — tests/lib/vmpool.sh against a lab of its own: a private lock directory, a
# private lab file and a fake virsh, so it never takes a lock a real run could meet.
#
#   tests/vmpool_selftest.sh            run every check; exit 0 iff all pass
#   tests/vmpool_selftest.sh fake-virsh list --all --name   (what VMPOOL_VIRSH runs here)
set -u
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
if [ "${1:-}" = fake-virsh ]; then
    # the domains libvirt "has": the lab's, one it does not name (other1), and one the lab names
    # that libvirt does not have (vmZ is in the lab file only)
    case "${2:-}" in
        list) printf '%s\n' vmA vmB vmC vmD vmE test9 other1 ;;
        domstate) echo "shut off" ;;
    esac
    exit 0
fi

W=$(mktemp -d) || exit 1
export VMPOOL_LOCKDIR="$W" MXFS_LAB="$W/lab" VMPOOL_VIRSH="$HERE/vmpool_selftest.sh fake-virsh"
cat > "$MXFS_LAB" <<'EOF'
group ga=vmA,vmB gb=vmC,vmD
group gz=vmE,vmZ,test9
role bench=vmB,vmC,vmD
nodes plat=vmA,vmE
EOF
. "$HERE/lib/vmpool.sh"
pass=0; fail=0
ok()  { echo "PASS $*"; pass=$((pass + 1)); }
bad() { echo "FAIL $*"; fail=$((fail + 1)); }
eq()  { [ "$2" = "$3" ] && ok "$1" || bad "$1: got [$2], want [$3]"; }
# other <cmd>: the same library in another process, as a second run would be
other() { bash -c ". '$HERE/lib/vmpool.sh'; $*"; }

eq "pool is the lab's domains libvirt has" "$(vmpool_vms | tr '\n' ' ')" "vmA vmB vmC vmD vmE test9 "
eq "role bench" "$(vmpool_role bench | tr '\n' ' ')" "vmB vmC vmD "
vmpool_role nosuch > /dev/null 2>&1 && bad "an unknown role is refused" || ok "an unknown role is refused"
eq "a platform set (nodes line) is a role of its name" "$(vmpool_role plat | tr '\n' ' ')" "vmA vmE "

out=$(vmpool_take "t-mine" 2 --role bench 2>&1); rc=$?
# $(...) above is a subshell: its locks died with it, which is exactly what the header warns of
eq "a take inside \$(...) holds nothing after it returns" "$(vmpool_holder vmB)" ""
vmpool_take "t-mine" 2 --role bench > "$W/take1" 2>&1; rc=$?
eq "take 2 of role bench succeeds" "$rc" 0
eq "it takes the role's first two" "${VMPOOL_NODES[*]}" "vmB vmC"
case "$(vmpool_holder vmB)" in "run: $$ "*"t-mine") ok "its node lock names this process and what" ;;
    *) bad "holder of vmB: [$(vmpool_holder vmB)]" ;; esac
eq "free of role bench is the one left" "$(vmpool_free --role bench | tr '\n' ' ')" "vmD "

out=$(other 'vmpool_take t-other 2 --role bench; echo rc=$?' 2>&1)
case "$out" in *VMPOOL_SHORT*"rc=1"*) ok "another run asking for 2 when 1 is free is refused" ;;
    *) bad "short take: $out" ;; esac
eq "the refused run let go of what it had taken" "$(vmpool_holder vmD)" ""

other 'vmpool_take t-other 1 --role bench > /dev/null && sleep 4' &
bg=$!; sleep 1
case "$(vmpool_holder vmD)" in "run: "*"t-other") ok "another run's take holds vmD while it lives" ;;
    *) bad "vmD while the other run lives: [$(vmpool_holder vmD)]" ;; esac
out=$(other 'vmpool_take t-wait 1 --role bench --wait 12 && echo "GOT ${VMPOOL_NODES[*]}"' 2>&1)
case "$out" in *"GOT vmD"*) ok "--wait gets the VM once its holder exits" ;; *) bad "--wait: $out" ;; esac
wait "$bg"

eq "--from narrows the candidates" "$(vmpool_free --from vmA,vmE,other1 | tr '\n' ' ')" "vmA vmE "

(exec {f}>>"$VMPOOL_LOCKDIR/mxfs_run.lock"; flock -x "$f"; echo "999 now whole-rig" > "$VMPOOL_LOCKDIR/mxfs_run.lock"; sleep 3) &
bg=$!; sleep 1
case "$(vmpool_holder test9)" in "whole-rig run: "*) ok "a whole-rig run holds every test* VM" ;;
    *) bad "test9 under a whole-rig run: [$(vmpool_holder test9)]" ;; esac
eq "but not a VM outside the rig's test* names" "$(vmpool_holder vmE)" ""
wait "$bg"

vmpool_give
eq "give lets go" "$(vmpool_holder vmB)" ""

vmpool_take "t-run" 1 --from vmA > /dev/null 2>&1
vmpool_hold_down "t-down" vmA vmE
eq "a shutdown hold skips a VM a run holds and holds the rest" "${VMPOOL_DOWN[*]}" "vmE"
case "$(vmpool_holder vmE)" in "hold: "*"t-down") ok "a VM held for shutdown is in use to the pool" ;;
    *) bad "vmE during its shutdown hold: [$(vmpool_holder vmE)]" ;; esac
out=$(other 'vmpool_take t-late 1 --from vmE; echo rc=$?' 2>&1)
case "$out" in *VMPOOL_SHORT*"rc=1"*) ok "a run cannot take a VM mid-shutdown" ;; *) bad "take mid-shutdown: $out" ;; esac
vmpool_give
other 'vmpool_take t-zero 0' > /dev/null 2>&1 && bad "a count of 0 is refused" || ok "a count of 0 is refused"

# --gather: two holders release one VM each at different times, never both free at one poll
other 'vmpool_take t-h1 1 --from vmB > /dev/null && sleep 6' &
h1=$!
other 'vmpool_take t-h2 1 --from vmD > /dev/null && sleep 18' &
h2=$!
sleep 1
other 'vmpool_take t-gather 3 --role bench --wait 40 --gather && echo "GOT ${VMPOOL_NODES[*]}"' > "$W/gather.out" 2>&1 &
gpid=$!
sleep 13
# t-h1 exited at ~6 s and the gather's ~11 s poll took vmB; it keeps vmB and vmC while t-h2 holds vmD
case "$(vmpool_holder vmB)" in "run: "*"t-gather") ok "--gather keeps a VM it took while it waits for the rest" ;;
    *) bad "vmB during the gather: [$(vmpool_holder vmB)]" ;; esac
out4=$(other 'vmpool_take t-plat 1 --from vmA,vmE > /dev/null; echo "rc=$? ${VMPOOL_NODES[*]}"' 2>&1)
case "$out4" in *"rc=0 vmA"*) ok "a plain take still gets VMs outside a gather's candidates" ;; *) bad "take outside the gather: $out4" ;; esac
out2=$(other 'vmpool_take t-second 1 --role bench --wait 2 --gather; echo rc=$?' 2>&1)
case "$out2" in *"another gather held"*"rc=1"*) ok "a second gatherer waits for the first and gives up at its bound" ;;
    *) bad "second gatherer: $out2" ;; esac
# t-h2 lets go of vmD at ~18 s; the gather's next poll is at ~21 s: vmD is free and reserved between
while [ -n "$(vmpool_holder vmD)" ]; do sleep 0.2; done
out3=$(other 'vmpool_take t-plain 1 --role bench; echo rc=$?' 2>&1)
case "$out3" in *VMPOOL_SHORT*"rc=1"*) ok "a plain take skips a free VM a gather in progress reserves" ;;
    *) bad "plain take during a gather: $out3" ;; esac
wait "$gpid"
case "$(cat "$W/gather.out")" in *"GOT vmB vmC vmD"*) ok "--gather gets all three, in the role's order, though they were never free at once" ;;
    *) bad "--gather: $(cat "$W/gather.out")" ;; esac
wait "$h1" "$h2"
other 'vmpool_take t-h4 1 --from vmD > /dev/null && sleep 9' &
h4=$!; sleep 1
out=$(other 'vmpool_take t-gshort 3 --role bench --wait 3 --gather; echo rc=$?' 2>&1)
case "$out" in *"VMPOOL_SHORT"*"2 gathered"*"rc=1"*) ok "a gather short at its bound reports what it had" ;; *) bad "short gather: $out" ;; esac
eq "and lets go of all of it" "$(vmpool_holder vmB)" ""
wait "$h4"
other 'vmpool_take t-h5 1 --from vmD > /dev/null && sleep 9' &
h5=$!; sleep 1
out=$(VMPOOL_GATHER=1 other 'vmpool_take t-genv 3 --role bench --wait 3; echo "rc=$? env=[${VMPOOL_GATHER:-}]"' 2>&1)
case "$out" in *"VMPOOL_GATHER t-genv"*"2 gathered"*"rc=1 env=[]"*) ok "VMPOOL_GATHER=1 gathers like --gather and is unset once used" ;;
    *) bad "VMPOOL_GATHER: $out" ;; esac
wait "$h5"

# $W holds only this run's lock files and lab file: data, left for the next reboot's /tmp sweep
echo "VMPOOL_SELFTEST pass=$pass fail=$fail dir=$W"
[ "$fail" = 0 ]
