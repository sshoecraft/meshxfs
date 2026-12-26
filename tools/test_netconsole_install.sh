#!/bin/bash
# tools/test_netconsole_install.sh [--from <ref-node>] <node>[,<node>...] -- give rig nodes the netconsole target
# the working nodes have, by the same mechanism, persistently.
#
# WHY.  D-RIG-TEST19-24-HAVE-NO-NETCONSOLE-TARGET: a guest panic on a node with no netconsole leaves no text.
# tests/netconsole_target_survey.sh (lapq_ncs1, 2026-11-10) read where the target comes from: nothing on the kernel
# command line, in grub, modprobe or modules-load; test3 and test11 run a systemd unit,
# /etc/systemd/system/mxfs-netconsole.service, that loads netconsole at boot, and test19 and test25 have no such
# unit.  The unit is not built by osimager and was installed by hand on the older nodes, so this copies the working
# node's unit byte for byte (and any local helper its ExecStart names) to every listed node, enables it, starts it,
# and checks the result.  A re-imaged node gets it back by running this; lab/mxfs-netconsole.service keeps a copy of
# the unit in the tree for when the reference node itself is re-imaged (install that one with --unit <file>).
#
# Options: --from <node> (default test3) reads the unit from that node; --unit <file> installs a unit file from
# clyde instead.  The listed nodes are held through the pool for this script's life (tests/lib/runlock.sh
# vmhold_take: a node a lap queue holds is refused, unless this runs inside that queue) and started with
# tools/vm_pool.sh up.
# Per node it prints: same (unit already identical and running), installed, or FAILED with the reason; then the
# loaded module and the target dmesg reports.  RESULT: PASS when every node ends with the unit enabled and active,
# netconsole loaded and dmesg naming remote IPv4 192.168.120.1; FAIL otherwise; ABORT when the reference unit is
# missing or does not name 192.168.120.1.  Evidence: /mxfs/evidence/netconsole_install/<stamp>/.
# Bound, derived: vm_pool up 240 s (scripts/lab_power.sh BOOT_S) + reading the reference 20 s + one ssh per node in
# parallel (install + start + check, 40 s) = ~300 s; a queue line bounds it at 330 s.
set -u
REPO=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO" || exit 2
REF=test3; UNITFILE=""
while [ $# -gt 1 ]; do
    case "$1" in
        --from) REF=$2; shift 2 ;;
        --unit) UNITFILE=$2; shift 2 ;;
        *) break ;;
    esac
done
NODES=$(tr ',' ' ' <<<"${1:?usage: $0 [--from <node>|--unit <file>] <node>[,<node>...]}")
UNIT=/etc/systemd/system/mxfs-netconsole.service
TARGET=192.168.120.1
SSH=tools/mxfs_sshpass.sh
OUT=/mxfs/evidence/netconsole_install/$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$OUT" || exit 2
. tests/lib/runlock.sh
ALL=$NODES
[ -z "$UNITFILE" ] && case " $NODES " in *" $REF "*) ;; *) ALL="$REF $NODES" ;; esac
vmhold_take "test_netconsole_install" $ALL || { echo "RESULT: ABORT could not hold [$ALL]"; exit 2; }
( setsid tools/vm_pool.sh release --after $$ $ALL </dev/null >/dev/null 2>&1 & )
timeout 260 tools/vm_pool.sh up $ALL > "$OUT/up.txt" 2>&1 || { cat "$OUT/up.txt"; echo "RESULT: ABORT vm_pool up failed"; exit 2; }

# the reference unit, and any local helper its ExecStart lines name
if [ -n "$UNITFILE" ]; then
    cp "$UNITFILE" "$OUT/unit" || { echo "RESULT: ABORT cannot read $UNITFILE"; exit 2; }
else
    timeout 20 "$SSH" "$REF" "cat $UNIT" </dev/null 2>/dev/null > "$OUT/unit"
fi
[ -s "$OUT/unit" ] || { echo "RESULT: ABORT no $UNIT on $REF"; exit 2; }
echo "== reference unit ($([ -n "$UNITFILE" ] && echo "$UNITFILE" || echo "$REF:$UNIT"))"; sed 's/^/  | /' "$OUT/unit"
HELPERS=$(sed -n 's/^ExecStart[A-Za-z]*=[-@!+:]*//p' "$OUT/unit" | awk '{print $1}' | grep -E '^/(usr/local|etc|opt|root)/' | sort -u)
: > "$OUT/helpers.list"
for hp in $HELPERS; do
    [ -n "$UNITFILE" ] && { echo "RESULT: ABORT --unit names a local helper $hp, which only a reference node can supply"; exit 2; }
    f="$OUT/helper_$(echo "$hp" | tr '/' '_')"
    timeout 20 "$SSH" "$REF" "cat $hp" </dev/null 2>/dev/null > "$f"
    [ -s "$f" ] || { echo "RESULT: ABORT the unit's helper $hp is missing on $REF"; exit 2; }
    echo "$hp $f" >> "$OUT/helpers.list"
    echo "== helper $hp"; sed 's/^/  | /' "$f"
done
cat "$OUT/unit" $(awk '{print $2}' "$OUT/helpers.list") | grep -q "$TARGET" || { echo "RESULT: ABORT neither the unit nor its helpers name $TARGET"; exit 2; }
UNIT_B64=$(base64 -w0 < "$OUT/unit")

for h in $NODES; do
    (
        cmd="set -u; want=\$(echo $UNIT_B64 | base64 -d); have=\$(cat $UNIT 2>/dev/null); changed=0;"
        while read -r hp f; do
            b=$(base64 -w0 < "$f")
            cmd="$cmd want_h=\$(echo $b | base64 -d); if [ \"\$(cat $hp 2>/dev/null)\" != \"\$want_h\" ]; then mkdir -p \$(dirname $hp) && echo $b | base64 -d > $hp && chmod 0755 $hp && changed=1; fi;"
        done < "$OUT/helpers.list"
        cmd="$cmd if [ \"\$have\" != \"\$want\" ]; then echo $UNIT_B64 | base64 -d > $UNIT && chmod 0644 $UNIT && changed=1; fi;"
        cmd="$cmd systemctl daemon-reload; systemctl enable mxfs-netconsole.service >/dev/null 2>&1;"
        cmd="$cmd if [ \$changed = 1 ] || ! systemctl is-active -q mxfs-netconsole.service; then systemctl restart mxfs-netconsole.service; fi; sleep 1;"
        # the address is the 5th field of 'netconsole: remote IPv4 address <ip>': cut, not awk '{print $NF}', whose
        # dollar reached awk escaped through this command's quoting layers ('backslash not last character on
        # line', lapq_ncf1 2026-11-10: target= read empty on all 32 nodes whose unit was installed and active)
        cmd="$cmd echo \"STATE changed=\$changed enabled=\$(systemctl is-enabled mxfs-netconsole.service 2>/dev/null) active=\$(systemctl is-active mxfs-netconsole.service 2>/dev/null) lsmod=\$(lsmod | grep -c '^netconsole') target=\$(dmesg | grep -o 'netconsole: remote IPv4 address [0-9.]*' | tail -1 | cut -d' ' -f5)\""
        timeout 40 "$SSH" "$h" "$cmd" </dev/null 2>"$OUT/$h.err" > "$OUT/$h.txt"
        echo "SSH_RC=$?" >> "$OUT/$h.txt"
    ) &
done
wait
fails=0
for h in $NODES; do
    st=$(grep -a '^STATE ' "$OUT/$h.txt" | tail -1)
    if [[ "$st" == *"enabled=enabled active=active lsmod=1 target=$TARGET"* ]]; then
        [[ "$st" == *"changed=1"* ]] && v=installed || v=same
    else
        v=FAILED; fails=$((fails + 1))
    fi
    echo "  $h $v ${st:-no STATE line ($(grep -a SSH_RC "$OUT/$h.txt"))}"
done
echo "RESULT: $([ "$fails" = 0 ] && echo PASS || echo FAIL) nodes=$(wc -w <<<"$NODES") failed=$fails ref=${UNITFILE:-$REF} evidence=$OUT"
[ "$fails" = 0 ]
