#!/bin/bash
# tests/rrd_hoff_grade.sh <lap console> <rig_depart_wall evidence dir> [extra regex]
#
# Prints the lines a page hand-off A/B's READ clause quotes for ONE lap of
# tests/rig_depart_wall.sh (lapq_rrd4 and the queues after it): the console's
# validity and remount lines, the eleven dl_hoff_* counter reads, and from the
# three remount-window kernel logs the asked page P (the joiner's
# P-ACQ-NOQUEUE-LEDGER-NOTREADY for AG 0), its asks, answers and FREEZE_REQ
# exits, the survivor's stale FROZEN activations, and the integrity count.
# Read-only: it writes nothing but its standard output.  Every list is capped
# and its total printed first.  Lines are cut to 460 characters (a lap console
# line runs to 40 KB).
#
# [extra regex]: one more pattern counted (and its first three lines printed)
# in each of the three remount-window logs, for a fix arm's own instrument line.
set -u

con="${1:?usage: rrd_hoff_grade.sh <lap console> <evidence dir> [extra regex]}"
dir="${2:?usage: rrd_hoff_grade.sh <lap console> <evidence dir> [extra regex]}"
extra="${3:-}"
W=460

echo "== console $con"
grep -a -n -E "builds:|SURVIVOR_HOLD_PARAMS|relall=\[|umount_rc=|hoff_counters|hoff_params|remount began|remount=\[|RESULT:|FAIL:" "$con" | cut -c1-$W

joiner=""
survivor=""
late=""
unmount_survivor=""
for f in "$dir"/kmsg-*.txt; do
	case "$f" in
	*-remount-survivor-late-*) late="$f" ;;
	*-remount-survivor-*) survivor="$f" ;;
	*-remount-*) joiner="$f" ;;
	*-survivor.txt) unmount_survivor="$f" ;;
	esac
done
echo "== files joiner=[$joiner] survivor=[$survivor] late=[$late] unmount_survivor=[$unmount_survivor]"
if [ -z "$joiner" ] || [ -z "$survivor" ]; then
	echo "== NO REMOUNT LOGS in $dir: nothing to grade"
	exit 2
fi

echo "== joiner: AG 0 master and deadline lines"
P=$(grep -a -m1 -o -E "P-ACQ-NOQUEUE-LEDGER-NOTREADY type=3 ino=0 ag=0 page=[0-9]+" "$joiner" | grep -o -E "[0-9]+$")
grep -a -n -m2 -E "P-ACQ-NOQUEUE-LEDGER-NOTREADY type=3 ino=0 ag=0" "$joiner" | cut -c1-$W
echo "total P-ACQ-NOQUEUE-LEDGER-NOTREADY (any resource): $(grep -a -c "P-ACQ-NOQUEUE-LEDGER-NOTREADY" "$joiner")"
echo "total 'type=3 ino=0 ag=0' lines naming master=: $(grep -a -E "type=3 ino=0 ag=0|ag=0 " "$joiner" | grep -a -c "master=")"
grep -a -n -E "type=3 ino=0 ag=0|ag=0 " "$joiner" | grep -a -m2 "master=" | cut -c1-$W
grep -a -n -E "P-MOUNT-ROOT-DEADLINE|P-ACQ-DEADLINE|Failed to read root inode|P-IMAP-UNTRUSTED-AGLOCK" "$joiner" | cut -c1-$W | head -n 6
echo "joiner P-HOFF-ASK total (any page): $(grep -a -c "P-HOFF-ASK " "$joiner")"
echo "joiner P-HOFF-ANSWER total (any page): $(grep -a -c "P-HOFF-ANSWER " "$joiner")"
echo "joiner P-HOFF-FROZEN-RX total (any page): $(grep -a -c "P-HOFF-FROZEN-RX " "$joiner")"

if [ -z "$P" ]; then
	echo "== NOT EXPOSED: no 'P-ACQ-NOQUEUE-LEDGER-NOTREADY type=3 ino=0 ag=0' on the joiner"
	echo "joiner pages asked for (P-HOFF-ASK, by page, total then first 6):"
	grep -a -o -E "P-HOFF-ASK page=[0-9]+" "$joiner" | sort | uniq -c | sort -rn | head -n 6
else
	echo "== EXPOSED: P=$P"
	echo "joiner P-HOFF-ASK page=$P: $(grep -a -c "P-HOFF-ASK page=$P " "$joiner") (first and last)"
	grep -a -n "P-HOFF-ASK page=$P " "$joiner" | head -n 1 | cut -c1-$W
	grep -a -n "P-HOFF-ASK page=$P " "$joiner" | tail -n 1 | cut -c1-$W
	echo "joiner P-HOFF-ANSWER page=$P: $(grep -a "P-HOFF-ANSWER " "$joiner" | grep -a -c "page=$P ")"
	grep -a -n "P-HOFF-ANSWER " "$joiner" | grep -a "page=$P " | head -n 3 | cut -c1-$W
	echo "joiner P-HOFF-FROZEN-RX page=$P: $(grep -a -c "P-HOFF-FROZEN-RX page=$P " "$joiner")"
	grep -a -n "P-HOFF-FROZEN-RX page=$P " "$joiner" | head -n 3 | cut -c1-$W
	echo "survivor remount window P-HOFF-FREQ-EXIT page=$P: $(grep -a -c "P-HOFF-FREQ-EXIT page=$P " "$survivor") (first 3)"
	grep -a -n "P-HOFF-FREQ-EXIT page=$P " "$survivor" | head -n 3 | cut -c1-$W
	if [ -n "$late" ]; then
		echo "survivor late P-HOFF-FREQ-EXIT page=$P: $(grep -a -c "P-HOFF-FREQ-EXIT page=$P " "$late") by exit=:"
		grep -a "P-HOFF-FREQ-EXIT page=$P " "$late" | grep -a -o -E "exit=[a-z-]+" | sort | uniq -c
		grep -a -n "P-HOFF-FREQ-EXIT page=$P " "$late" | head -n 1 | cut -c1-$W
		echo "survivor late P-HRX-ASK-WAIT page=$P: $(grep -a -c "P-HRX-ASK-WAIT page=$P " "$late") (first)"
		grep -a -n "P-HRX-ASK-WAIT page=$P " "$late" | head -n 1 | cut -c1-$W
	fi
	echo "survivor FROZEN for page=$P in any window (its own hand-off from the departed stream):"
	grep -a -n "P-HOFF-FROZEN-RX page=$P " "$survivor" ${late:+"$late"} | head -n 2 | cut -c1-$W
fi

echo "== survivor remount window"
echo "P-HOFF-FREQ-EXIT total (any page): $(grep -a -c "P-HOFF-FREQ-EXIT " "$survivor") by exit=:"
grep -a "P-HOFF-FREQ-EXIT " "$survivor" | grep -a -o -E "exit=[a-z-]+" | sort | uniq -c
echo "P-HOFF-FROZEN-RX total: $(grep -a -c "P-HOFF-FROZEN-RX " "$survivor"); departing=1 stale_view=1: $(grep -a "P-HOFF-FROZEN-RX " "$survivor" | grep -a -c "departing=1 stale_view=1") (first and last)"
grep -a -n "P-HOFF-FROZEN-RX " "$survivor" | grep -a "departing=1 stale_view=1" | head -n 1 | cut -c1-$W
grep -a -n "P-HOFF-FROZEN-RX " "$survivor" | grep -a "departing=1 stale_view=1" | tail -n 1 | cut -c1-$W
grep -a -n -E "P-JOIN-INSTALLED|P-DEPART-ROUTE-DONE|P-TAUTH-DEPARTING-RX|P-TAUTH-RELAY-ON-ASK|P-HRX-ASK-WAIT|P-GOODBYE-DRAIN" "$survivor" | head -n 8 | cut -c1-$W
if [ -n "$late" ]; then
	echo "== survivor late window"
	grep -a -n -E "P-GOODBYE-DRAIN|P-TAUTH-RELAY-ON-ASK" "$late" | head -n 4 | cut -c1-$W
fi
if [ -n "$unmount_survivor" ]; then
	echo "== instrument live: P-HOFF-FROZEN-RX in the survivor's unmount-window log: $(grep -a -c "P-HOFF-FROZEN-RX " "$unmount_survivor")"
fi

if [ -n "$extra" ]; then
	echo "== extra pattern [$extra]"
	for f in "$joiner" "$survivor" ${late:+"$late"}; do
		echo "$f: $(grep -a -c -E "$extra" "$f") (first 3)"
		grep -a -n -E "$extra" "$f" | head -n 3 | cut -c1-$W
	done
fi

echo "== integrity (all kmsg files of the lap): BUG:/Oops/hung task/MX-DOUBLEGRANT/P-TAUTH-RELEASE-STUCK lines"
bad_lines=0
for f in "$dir"/kmsg-*.txt; do
	n=$(grep -a -c -E "BUG:|Oops|hung task|blocked for more than|MX-DOUBLEGRANT|P-TAUTH-RELEASE-STUCK" "$f")
	echo "$f: $n"
	bad_lines=$((bad_lines + n))
done

# One line for a per-lap table.  Every field is read from a line printed above;
# '?' = the line or the counter is not there (an older module has no
# dl_hoff_ask_* counters).
sur=$(grep -a -m1 -o -E "SURVIVOR_HOLD_PARAMS [a-z_]+=[0-9]+ on [a-z0-9]+" "$con" | grep -o -E "[a-z0-9]+$")
dep=$(grep -a -m1 -o -E "nodes A=[a-z0-9]+" "$con" | cut -d= -f2)
cval() {  # <when> <node> <counter>
	local v
	v=$(grep -a -m1 "hoff_counters $1 $2:" "$con" | grep -o -E "$3:-?[0-9]+" | head -n 1 | cut -d: -f2)
	echo "${v:-?}"
}
delta() {  # <node> <counter>: after-remount minus before-remount
	local a b
	a=$(cval after-remount "$1" "$2")
	b=$(cval before-remount "$1" "$2")
	case "$a$b" in *\?*) echo "?" ;; *) echo $((a - b)) ;; esac
}
arm=$(grep -a -m1 -o -E "handoff_rx_ask_pass_departed=[0-9]+" "$con" | cut -d= -f2)
rdl=$(grep -a -m1 -o -E "root_deadline=\[[^]]*\]" "$con")
fz=0
fz_first="-"
jf_first="-"
pst="-"
if [ -n "$P" ]; then
	fz=$(grep -a "P-HOFF-FREQ-EXIT page=$P " "$survivor" | grep -a -c -E "exit=frozen-")
	fz_first=$(grep -a "P-HOFF-FREQ-EXIT page=$P " "$survivor" | grep -a -m1 -E "exit=frozen-" | grep -o -E "^[0-9.]+ |exit=[a-z-]+|ms=[0-9]+" | tr -d '\n' | tr ' ' ',')
	jf_first=$(grep -a -m1 "P-HOFF-FROZEN-RX page=$P " "$joiner" | grep -o -E "^[0-9.]+ |rc=-?[0-9]+" | tr -d '\n' | tr ' ' ',')
	pst=$(grep -a -m1 "P-HOFF-ASK page=$P " "$joiner" | grep -o -E "st=[0-9]+ auth=[0-9]+|to=[0-9]+" | tr '\n' ',')
fi
echo "SUMMARY arm=${arm:-?} builds=[$(grep -a -m1 -o -E "builds: [0-9A-F]+ [0-9A-F]+" "$con" | cut -d' ' -f2-)] $(grep -a -m1 -o -E "MOUNT_RC=[0-9]+ MOUNT_MS=[0-9]+" "$con") ${rdl:-root_deadline=?} P=${P:-none} P_image=[${pst:-?}] pages=$(grep -a -m1 -o -E " pages=[0-9]+ survivor_takeover" "$con" | grep -o -E "[0-9]+") began=$(grep -a -m1 -o -E "[0-9]+s after the unmount returned" "$con" | grep -o -E "^[0-9]+")s sur_stale_before=$(cval before-remount "$sur" dl_hoff_frozen_stale_n) joiner_ask_tx_d=$(delta "$dep" dl_hoff_ask_tx_n) joiner_ans_frozen_d=$(delta "$dep" dl_hoff_ans_frozen_n) sur_freq_rx_d=$(delta "$sur" dl_hoff_freq_rx_n) sur_freq_frozen_d=$(delta "$sur" dl_hoff_freq_frozen_n) sur_freq_defer_d=$(delta "$sur" dl_hoff_freq_defer_n) sur_freq_notowner_d=$(delta "$sur" dl_hoff_freq_notowner_n) sur_held_mark_d=$(delta "$sur" dl_hoff_ask_held_mark_n) sur_held_page_d=$(delta "$sur" dl_hoff_ask_held_page_n) sur_pass_d=$(delta "$sur" dl_hoff_ask_pass_n) sur_pull_d=$(delta "$sur" dl_hoff_ask_pull_n) sur_stale_d=$(delta "$sur" dl_hoff_frozen_stale_n) P_frozen_exits=$fz first=[$fz_first] joiner_P_frozen_rx=[$jf_first] ask_pass_lines=$(grep -a -c "P-HOFF-ASK-PASS " "$survivor") bad_lines=$bad_lines $(grep -a -m1 -o -E "RESULT: [A-Z]+" "$con")"
exit 0
