#!/bin/bash
# tests/lib/iscsi_outage.sh <reject|drop> <seconds> <device> <out>
#
# Runs ON a rig node (from /src/mxfs over NFS), started detached by tests/idle_session_reset_lap.sh.  Cuts this
# node's iSCSI traffic to its portal(s) for <seconds> with one iptables rule per portal on the OUTPUT chain
# (tcp, the portal's address and port only: ssh and NFS go to the same host on the direct attachment and must
# not be touched), then removes the rule and measures how long the LUN was away:
#   reject  -j REJECT --reject-with tcp-reset: the node's next segment to the portal is answered with a RST by
#           its own stack, so the initiator sees the connection closed at once (a forced SESSION RESET) and every
#           reconnect is refused until the rule is gone.
#   drop    -j DROP: segments vanish, the connection stays up and only the initiator's own timers can reset it
#           (a pure STALL).
# It never writes the device.  Lines, all in <out>:
#   ISO_BEFORE epoch_ms=<t> portals=<ip:port ...> sessions=<n> states=<...> recovery_tmo=<...>
#   ISO_RULE   rc=<iptables rc> present=<rules read back>          (ISO_ABORT ... and exit 3 when it did not take)
#   ISO_MID    ms=<since the rule> states=<session states one second in>
#   ISO_END    ms=<since the rule> left=<rules still present, must be 0>
#   ISO_RELOGIN ms_after_end=<n|never> states=<...>               (every session LOGGED_IN again; polled 90 s)
#   ISO_DD     ms=<n> rc=<rc>     one 4 KiB O_DIRECT read issued 100 ms after the rule: its wall is the outage the
#                                 block layer saw, its rc whether the read was failed or only held
#   ISO_DONE
# The kernel log gets ISR-OUTAGE-BEGIN and ISR-OUTAGE-END marks, so the node's own lines can be placed against
# the window.  The EXIT trap removes the rule whatever ends this script.
set -u
METHOD=${1:?reject or drop}
SECS=${2:?seconds}
DEV=${3:?device}
OUT=${4:?output file}
case $METHOD in reject) TARGET="-j REJECT --reject-with tcp-reset" ;; drop) TARGET="-j DROP" ;; *) echo "ISO_ABORT method=$METHOD" > "$OUT"; exit 2 ;; esac
case $SECS in ''|*[!0-9]*|0) echo "ISO_ABORT seconds=$SECS" > "$OUT"; exit 2 ;; esac
: > "$OUT"
now_ms() { date +%s%3N; }
states() { cat /sys/class/iscsi_session/session*/state 2>/dev/null | sort | uniq -c | tr -s ' \n' ' ' | sed 's/^ //; s/ $//'; }
not_logged_in() { cat /sys/class/iscsi_session/session*/state 2>/dev/null | grep -vc '^LOGGED_IN$'; }
PORTALS=$(iscsiadm -m session 2>/dev/null | awk '{print $3}' | cut -d, -f1 | sort -u | tr '\n' ' ')
NSESS=$(iscsiadm -m session 2>/dev/null | grep -c .)
[ -n "${PORTALS// /}" ] || { echo "ISO_ABORT no iSCSI session on this node" >> "$OUT"; exit 3; }
echo "ISO_BEFORE epoch_ms=$(now_ms) portals=$PORTALS sessions=$NSESS states=[$(states)] recovery_tmo=[$(cat /sys/class/iscsi_session/session*/recovery_tmo 2>/dev/null | tr '\n' ' ')]" >> "$OUT"
rules_present() { iptables -S OUTPUT 2>/dev/null | grep -c -- '--dport 3260\|--dport 326[0-9]'; }
rules_remove() {
    local p
    for p in $PORTALS; do
        # shellcheck disable=SC2086
        while iptables -D OUTPUT -p tcp -d "${p%:*}" --dport "${p##*:}" $TARGET 2>/dev/null; do :; done
    done
}
trap rules_remove EXIT
rc=0
for p in $PORTALS; do
    # shellcheck disable=SC2086
    iptables -I OUTPUT -p tcp -d "${p%:*}" --dport "${p##*:}" $TARGET || rc=$?
done
t0=$(now_ms)
echo "ISR-OUTAGE-BEGIN method=$METHOD secs=$SECS" > /dev/kmsg
present=$(rules_present)
echo "ISO_RULE rc=$rc present=$present" >> "$OUT"
if [ "$rc" != 0 ] || [ "$present" -lt 1 ]; then
    echo "ISO_ABORT the rule did not take (rc=$rc present=$present)" >> "$OUT"
    exit 3
fi
(
    sleep 0.1
    s=$(now_ms)
    timeout 150 dd if="$DEV" of=/dev/null bs=4096 count=1 iflag=direct 2>/dev/null
    drc=$?
    echo "ISO_DD ms=$(( $(now_ms) - s )) rc=$drc" >> "$OUT.dd"
) &
ddpid=$!
sleep 1
echo "ISO_MID ms=$(( $(now_ms) - t0 )) states=[$(states)]" >> "$OUT"
[ "$SECS" -gt 1 ] && sleep $(( SECS - 1 ))
rules_remove
t1=$(now_ms)
echo "ISR-OUTAGE-END method=$METHOD secs=$SECS" > /dev/kmsg
echo "ISO_END ms=$(( t1 - t0 )) left=$(rules_present)" >> "$OUT"
relog=never
i=0
while [ "$i" -lt 450 ]; do
    if [ "$(not_logged_in)" = 0 ]; then relog=$(( $(now_ms) - t1 )); break; fi
    sleep 0.2
    i=$((i + 1))
done
echo "ISO_RELOGIN ms_after_end=$relog states=[$(states)]" >> "$OUT"
wait "$ddpid"
cat "$OUT.dd" >> "$OUT" 2>/dev/null
rm -f "$OUT.dd"
echo "ISO_DONE" >> "$OUT"
