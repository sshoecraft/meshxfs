# pve_kmsg_bad.sh — sourced: what a Proxmox host's kernel log may not hold after a VM test.
#
#   kmsg_bad <file>    prints every line that fails the host, nothing when the log is clean
#   kmsg_stall <file>  prints one summary of the lease suspensions the host rode out, nothing if none
#
# A host whose shared disk stops answering suspends its lease and resumes it with the next beat that lands: the
# designed response to a storage stall, with no operation failed.  Its log lines are not faults, and matching them
# failed ha_failover for 0.90.138 on kernel 7.0 (2026-12-20): a 16 GiB qm clone at ~700 MB/s left reads of the LUN
# unanswered for 8-10 s, both other hosts were suspended for 2-6 s and resumed, and the scan took two lines for a
# withdrawal and a device error:
#   P-WITHDRAW-TRANSIT        also printed by the suspension's own read stop
#   read_slot N I/O error -62 a lock-slot read past its own time bound, abandoned and asked again
# What does fail a host is the shutdown itself, a suspension that never resumed, and one longer than STALL_LIMIT_MS
# (30000, stall_limit_s in data/release_policy.json).
KMSG_BAD_RE='I/O error|blocked for more than|WARNING:|BUG:|Oops|Shutting down filesystem|has been shut down|P-WITHDRAW --|P-WITHDRAW-QUEUE|P-WITHDRAW-TRANSIT-KILL|P290-AUTH-CLOSED|RECOVERY_BLOCKED|self-fenc|corrupt|Call Trace'

kmsg_bad() {
    grep -aE "$KMSG_BAD_RE" "$1" | grep -avE 'dlm_caw: read_slot [0-9]+ I/O error -62, retry '
    awk -v lim="${STALL_LIMIT_MS:-30000}" '
        /P290-AUTH-SUSPENDED / { open = $0 }
        /P290-AUTH-(DEEP-)?RESUMED / {
            open = ""
            if (match($0, /suspended_ms=[0-9]+/) && substr($0, RSTART + 13, RLENGTH - 13) + 0 > lim)
                print "suspended over " lim " ms: " $0
        }
        END { if (open != "") print "suspended and never resumed: " open }' "$1"
}

kmsg_stall() {
    awk '/P290-AUTH-(DEEP-)?RESUMED / && match($0, /suspended_ms=[0-9]+/) {
             n++; v = substr($0, RSTART + 13, RLENGTH - 13) + 0; if (v > m) m = v }
         END { if (n) printf "rode out %d lease suspension(s) on a storage stall, longest %d ms\n", n, m }' "$1"
}
