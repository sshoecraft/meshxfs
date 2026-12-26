#!/bin/bash
#
# release_tail_chain.sh <label> <board stage out> <stages> <full verify out> —
# the release runs that must wait for others, started by themselves:
#
#   1. tests/queues/pve_release_suites.queue once the platform rounds are done
#      (both use the host's memory for guests of their own)
#   2. tests/queues/chk_clean_16_tcp_direct.queue once every board stage and the
#      Proxmox suites are done: it has to run with nothing else loading the pool
#      disk
#
# Each waits for a line its predecessor prints when it ends, whatever its
# verdict: "FULL_VERIFY_RC=" in <full verify out>, "STAGE_RC <stages> " in
# <board stage out>.  If a predecessor's process is gone without that line, the
# wait ends and says so: waiting on a dead run would hold the rest for good.
#
# Env: BOARD_PID, VERIFY_PID  the predecessors' processes
#      SKIP_PVE=1             step 2 only
#      PVE_LOG=<lapq log>     with SKIP_PVE=1: the Proxmox suites were started by
#                             something else, as this queue; step 2 waits for its
#                             "QUEUE DONE" too (PVE_PID: its process)
#
# Output: /mxfs/evidence/release_tail_<label>.out, and each queue's own
# lapq_<label>pve / lapq_<label>cc files.
#
set -u
LABEL=${1:?label} BOARD=${2:?board stage out} STAGES=${3:?number of board stages} VERIFY=${4:?full verify out}
cd "$(dirname "$0")/.." || exit 2
E=/mxfs/evidence

say() { echo "TAIL $(date -u +%FT%TZ) $*"; }
wait_line() {	# <what> <file> <pattern> <pid>
    until grep -aqE "$3" "$2" 2>/dev/null; do
        if [ -n "$4" ] && [ ! -d "/proc/$4" ]; then
            sleep 5
            grep -aqE "$3" "$2" 2>/dev/null && break
            say "$1: pid $4 is gone and $2 has no line matching [$3]"
            return 1
        fi
        sleep 20
    done
    say "$1: ended"
}

if [ "${SKIP_PVE:-0}" != 1 ]; then
    wait_line "platform rounds" "$VERIFY" '^FULL_VERIFY_RC=' "${VERIFY_PID:-}"
    tests/lap_queue.sh "${LABEL}pve" tests/queues/pve_release_suites.queue > "$E/lapq_${LABEL}pve.out" 2>&1
    say "Proxmox suites: $(grep -a 'QUEUE DONE' "$E/lapq_${LABEL}pve.log" | tail -1)"
fi
[ -z "${PVE_LOG:-}" ] || wait_line "Proxmox suites" "$PVE_LOG" '^QUEUE DONE' "${PVE_PID:-}"
wait_line "boards" "$BOARD" "^STAGE_RC $STAGES " "${BOARD_PID:-}"
tests/lap_queue.sh "${LABEL}cc" tests/queues/chk_clean_16_tcp_direct.queue > "$E/lapq_${LABEL}cc.out" 2>&1
say "16-node unmount laps: $(grep -a 'QUEUE DONE' "$E/lapq_${LABEL}cc.log" | tail -1)"
say DONE
