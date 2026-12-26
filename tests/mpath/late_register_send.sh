#!/bin/sh
# tests/mpath/late_register_send.sh — run ON A NODE by
# tests/mpath/late_register_probe.sh: one plain PERSISTENT RESERVE OUT REGISTER
# (service action 00h, reservation key 0, service action reservation key <key>:
# the command a mount sends down every path, pal/linux/kern.c
# mxfs_pr_mp_register) down ONE path device, with the time it was sent, the
# time the initiator returned it and what it returned.
#
#   late_register_send.sh <path device> <key> <outfile>
#
# <outfile> is on the evidence share the node mounts at the same path as the
# host; <outfile>.raw is sg_persist's whole output.  sg_persist puts no bound
# of its own under the session's: the command comes back when the initiator's
# session recovery fails it (the rig's verified settings,
# tools/mpath_settings.sh: detection <= 2T, recovery <= T, T = 2 s).
#
# --no-inquiry: without it sg_persist sends an INQUIRY first, and on a path
# whose answers do not arrive THAT is the command that waits out the session:
# the REGISTER is then refused at once with DID_NO_CONNECT and never reaches
# the wire (lapq_rgu1, all three lines that got this far).
# outcome= is read from sg_persist's text, not its exit status, which was 0 for
# a PR OUT that came back with a transport error (same lines):
#   not-sent    DID_NO_CONNECT: the session was already down, nothing was sent
#   given-up    any other host status, transport or sense text, or a non-zero
#               exit: the command was out and the initiator returned it unanswered
#   answered    none of those
dev=$1; key=$2; out=$3
echo "LR-SEND-START dev=$dev key=$key" > /dev/kmsg
s=$(date +%s%3N)
sg_persist --no-inquiry -v --out --register --param-sark="$key" "$dev" > /run/late_register_send.out 2>&1
rc=$?
e=$(date +%s%3N)
if grep -q 'DID_NO_CONNECT' /run/late_register_send.out; then o=not-sent
elif [ "$rc" != 0 ] || grep -qi 'host_status\|transport\|sense\|error\|timeout' /run/late_register_send.out; then o=given-up
else o=answered
fi
echo "LR-SEND-END outcome=$o rc=$rc ms=$((e - s))" > /dev/kmsg
cp /run/late_register_send.out "$out.raw"
echo "VSEND outcome=$o rc=$rc ms=$((e - s)) start_ms=$s end_ms=$e out=[$(tr '\n' ' ' < /run/late_register_send.out | tr -s ' ' | cut -c1-300)]" > "$out"
