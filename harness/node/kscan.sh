#!/bin/bash
# kscan.sh — the kernel-log lines that fail a run, read from the run's mark (harness/row.sh gate).
#
#   kscan.sh <mark> <pattern> <info pattern> <fenced> [<saved log>]
#
# Prints every line from <mark> on that matches <pattern> and not <info pattern>; reads dmesg, or a
# saved log when one is named.  The last line is always 'KSCAN_END <count>': a caller that does not
# see it has no verdict, so a scan that could not run never reads as a clean log.
#
# <fenced> is 1 for a node the workload meant to lose the filesystem (integ-stall's stalled node,
# integ-partition's cut-off side) and 0 for every other node.  With 1, MeshXFS's own report of that
# loss is not a failure: from the line that says this node was fenced to the node's next mount, the
# withdrawal, the shutdown it names and I/O errors the fenced log or device returns are dropped.
# Everything else the pattern matches still prints (a BUG, an Oops, a hung task, corruption), and so
# does a second loss after the node is back: one storage stall loses a node's mount once.
set -u
MARK=${1:?mark} PAT=${2:?pattern} INFO=${3:?info pattern} FENCED=${4:?0 or 1} LOG=${5:-}
if [ -n "$LOG" ]; then cat "$LOG"; else dmesg; fi \
    | sed -n "/$MARK/,\$p" \
    | awk -v fenced="$FENCED" '
        # the first line of the loss: the lease the stalled storage let run out, or the fence.
        # A reservation conflict is the fence as the node meets it when its storage comes back:
        # its first write bounces off the reservation the survivors hold (the SCSI layer says so
        # first, then MeshXFS: P277-RESV-CONFLICT on CAW), and the log I/O error (-52), the
        # shutdown and the withdrawal it starts follow, before P131-SELF-FENCE names the fence
        # (integ-stall on both lock managers, 0.90.138 release run).
        # On the TCP lock manager a node cut off from the lock network of three or more nodes finds
        # itself in the minority (P-TCP-MINORITY-SEEN) and withdraws on that, before any fence.
        fenced && !done && !lost && /P290-AUTH-WITHDRAW|P131-SELF-FENCE|P277-FENCED-SELF-WITHDRAW|P277-RESV-CONFLICT|P-TCP-MINORITY-SEEN|P-TCP-MINORITY-WITHDRAW|reservation conflict|Fenced by the cluster/ { lost = 1 }
        lost && /: Mounting V5 Filesystem/ { lost = 0; done = 1 }
        lost && /withdraw|Fenced by the cluster|I\/O error/ && !/BUG:|Oops|Internal error|Corruption|corruption detected|blocked for more than|hung_task|soft lockup|WARNING: CPU/ { next }
        { print }' \
    | grep -E "$PAT" | grep -v -E "$INFO" | awk '{ print } END { print "KSCAN_END " NR }'
