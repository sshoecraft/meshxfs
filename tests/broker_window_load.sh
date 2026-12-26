#!/bin/bash
# tests/broker_window_load.sh <t0> <t1> [label] -- the MQTT coordination broker's load over one run's window.
#
# WHY.  D-32CAWMPATH-DRC-ROUND11-GO-SEEN-BY-4-OF-32-BARRIER-TIMEOUT-AT-THE-TIME-BOX-EDGE: the broker host
# (192.168.1.149) tracks every connection for 120 s after it closes and has room for nf_conntrack_max=7680; a
# 32-node dir_reuse_coherency opened 7,673 connections in 120 s and the broker's kernel dropped packets ('nf_conntrack:
# table full'), which voids a run as a rig fault.  A run's grading needs, for its own window, the busiest 120 s of new
# connections and whether the table filled.  This reads both from the broker; it changes nothing there.
#
# <t0> <t1>: the window, as epoch seconds or anything 'date -d' reads (e.g. 2026-11-09T19:40:00Z).
# Prints one line:
#   BROKER-LOAD label=<l> t0=<iso> t1=<iso> connects=<n in the window> max120=<largest n in any 120 s> at=<iso of
#   that window's start> table_full=<broker kernel 'table full' lines in the window>
# A value the broker would not give is printed as UNREAD, never as 0.
# Bounds: each ssh 60 s.
set -u
B=${MXFS_COORD_BROKER:-192.168.1.149}
SSHB=/src/mxfs/tools/mxfs_sshpass.sh
t0=$(date -u -d "${1:?t0}" +%s 2>/dev/null || echo "$1")
t1=$(date -u -d "${2:?t1}" +%s 2>/dev/null || echo "$2")
case "$t0$t1" in *[!0-9]*) echo "usage: $0 <t0> <t1> [label] (epoch seconds or date -d strings)"; exit 2 ;; esac
L=${3:--}
# mosquitto.log lines begin '<epoch>: '; one count per second, then the busiest sliding 120 s
# the rotated copy too (mosquitto.log.1, or .1.gz): a window from before the rotation read 0 connections from the
# current file alone, beside 42 'table full' lines
per=$(timeout 60 "$SSHB" "$B" "{ for f in /var/log/mosquitto/mosquitto.log.1 /var/log/mosquitto/mosquitto.log.1.gz; do [ -f \$f ] && zcat -f \$f; done; cat /var/log/mosquitto/mosquitto.log; } | awk -F: -v a=$t0 -v b=$t1 '\$1+0>=a && \$1+0<=b && /New client connected/ {n[\$1+0]++} END {for (s in n) print s, n[s]}'" 2>/dev/null)
rc=$?
if [ $rc -ne 0 ]; then
    conn=UNREAD; max=UNREAD; at=UNREAD
else
    read -r conn max at <<< "$(awk -v a="$t0" -v b="$t1" '$1 ~ /^[0-9]+$/ {c[$1] = $2; tot += $2}
        END {best = 0; bs = a; for (s = a; s <= b; s++) {w = 0; for (k = s; k < s + 120; k++) w += c[k]; if (w > best) {best = w; bs = s}}
             print tot + 0, best, bs}' <<< "$per")"
    at=$(date -u -d "@$at" +%FT%TZ)
fi
tf=$(timeout 60 "$SSHB" "$B" "journalctl -k -o short-unix --since @$t0 --until @$((t1 + 1)) 2>/dev/null | awk '/nf_conntrack: table full/ {n++} END {print n+0}'" 2>/dev/null | grep -E '^[0-9]+$' | tail -1)
echo "BROKER-LOAD label=$L t0=$(date -u -d "@$t0" +%FT%TZ) t1=$(date -u -d "@$t1" +%FT%TZ) connects=$conn max120=$max at=$at table_full=${tf:-UNREAD}"
