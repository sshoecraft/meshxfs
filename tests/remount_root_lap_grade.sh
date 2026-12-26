#!/bin/bash
# Grade the remounts of REMOUNT=1 pool_volume_check runs for D-2TCP-REMOUNT-ROOT-INODE-EIO-AT-25S-DEADLINE.
#
# Usage: tests/remount_root_lap_grade.sh LABEL_GLOB [EVIDENCE_DIR]
#   LABEL_GLOB  matches the volume check's directory suffix, e.g. 'rmt1_*' or 'ldc1_v*'
#
# One line per remounting node of each check: its mount wall and rc, whether the root lookup ran trusted
# (P-MOUNT-ROOT-TRUSTED), how many untrusted-iget AG lock lines it printed, the master/local of its first
# AG 0 acquire by the mount (local=1: this node masters AG 0's page), the root inode acquire's master/local,
# its P-HOFF-ASK count and its settle-gate refusals.  Reads only the named check directories, never the
# evidence tree recursively.
set -u
glob=${1:?usage: $0 LABEL_GLOB [EVIDENCE_DIR]}
ev=${2:-/mxfs/evidence}
shopt -s nullglob
dirs=( "$ev"/*_volcheck_$glob )
if [ ${#dirs[@]} -eq 0 ]; then
	echo "no volume check directories match $ev/*_volcheck_$glob"
	exit 2
fi
for d in "${dirs[@]}"; do
	for f in "$d"/mount_*.txt; do
		n=$(basename "$f" .txt); n=${n#mount_}
		k="$d/kmsg_$n.txt"
		w=$(grep -o 'us=[0-9]*' "$f" | head -1); w=${w#us=}
		rc=$(grep -o 'rc=[0-9-]*' "$f" | head -1)
		[ -n "$w" ] && ws=$(awk -v u="$w" 'BEGIN{printf "%.1f", u/1e6}') || ws=NA
		trusted=$(grep -c 'P-MOUNT-ROOT-TRUSTED' "$k" 2>/dev/null)
		untr=$(grep -c 'P-IMAP-UNTRUSTED-AGLOCK' "$k" 2>/dev/null)
		ag0=$(grep -m1 -E 'P-ACQ-ATTEMPT-SLOW type=3 ino=0 ag=0 .*comm=mount' "$k" 2>/dev/null | grep -oE 'local=[01]')
		root=$(grep -m1 -E 'P-ACQ-ATTEMPT-SLOW type=1 ino=128 .*comm=mount' "$k" 2>/dev/null | grep -oE 'att_ms=[0-9]+ master=[0-9]+ local=[01]')
		hoff=$(grep -c 'P-HOFF-ASK ' "$k" 2>/dev/null)
		gate=$(grep -c 'P-SETTLE-GATE-REFUSED.*comm=mount' "$k" 2>/dev/null)
		echo "$(basename "$d") $n mount_s=$ws $rc trusted=$trusted untrusted_aglock=$untr ag0[${ag0:-none}] root[${root:-none}] hoffask=$hoff gate=$gate"
	done
done
