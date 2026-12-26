#!/bin/bash
#
# release_run_watch.sh <board label> <version> [<chain label>] — wait on a release verification
# and exit at the first thing that needs a decision, printing it and where every part stands.
#
# <board label>  the label prefix the board stages were started with: it reads
#                /mxfs/evidence/board_*<label>*s?.log and
#                /mxfs/evidence/boards_stage_<label>*.out
# <version>      reads /mxfs/evidence/drbd_release_verify_<version>.out and
#                /mxfs/evidence/full_verify_<version>.log
# <chain label>  an unattended campaign as well: release_freeze_<label>.out
#                (tests/release_freeze_chain.sh), release_rest_<label>.out
#                (tests/release_rest_chain.sh; every label that starts with <label>) and the lap queues it runs
#                (lapq_<label>pve.log, lapq_<label>cc.log)
# CHAIN_PID=<p>  the campaign's last process: once it is gone there is nothing left to
#                wait for, and the watch says so instead of waiting for ever
#
# Exits on: a board row or a DRBD suite row that is not a PASS; a DRBD step that failed; the
# DRBD verdict; a board stage's or chain's end; an integrity workload that failed, was void or
# ran past its bound; the end of an integrity row or of a campaign step; a packaged round or a
# queued lap that failed; a rig halt; less than LOWMEM_MIB (default 4000) of memory and swap, or
# LOWDISK_GIB (default 25) of the evidence disk, left.  Reads only files, never a node.
#
# Two integrity failures are expected and do not end the watch: integ-reflink where the
# filesystem says it has no reflink, and an integ-soak whose only failure
# integrity/soak_estale_only.py proves to be the recorded ESTALE.  The release gate counts such a
# soak as a failure until that record names its run, so the report lists the runs it does not
# name yet (SOAK_TO_NAME).
#
# What was reported is kept in /mxfs/evidence/release_run_watch_<labels>.seen.  A watch started
# again goes on from there, so nothing that happens between two watches is missed; the first one
# takes what the files already hold as known.
#
set -u
export LC_ALL=C
LABEL="${1:?usage: release_run_watch.sh <board label> <version> [<chain label>]}"
V="${2:?usage: release_run_watch.sh <board label> <version> [<chain label>]}"
CHAIN="${3:-}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
E=${RELEASE_WATCH_DIR:-/mxfs/evidence}      # another directory only to try the script itself
D="drbd_release_verify_$V.out"
SEEN="$E/release_run_watch_$LABEL${CHAIN:+_$CHAIN}.seen"
LOWMEM_MIB=${LOWMEM_MIB:-4000}
LOWDISK_GIB=${LOWDISK_GIB:-25}
BAD='^  (FAIL|ABORT|BLOCK|INCOMPLETE|TIMEOUT)'

cd "$E" || exit 2

events() {  # every line that is a decision's, as file:line number:text
    grep -anHE "$BAD" board_*"$LABEL"*s?.log "$D"
    grep -anHE '^=== STEP .* rc=[1-9]|^DRBD_RELEASE_VERIFY' "$D"
    grep -anHE '^STAGE_RC|^BOARDS_STAGES_DONE' boards_stage_"$LABEL"*.out
    grep -anHE '^=== rc=[1-9]|^=== full_verify .* failed:' "full_verify_$V.log"
    [ -n "$CHAIN" ] || return 0
    grep -anHE '^FREEZE_STEP integrity|^FREEZE_DONE|^REST_(ROW|STEP|DONE)|^[A-Z]+_FAIL: |^  [a-z0-9-]+ r[0-9]+ (FAILED \(|VOID|did not finish)' \
        "release_freeze_$CHAIN.out" release_rest_"$CHAIN"*.out
    grep -anHE '^QUEUE lap=[0-9]+ rc=[1-9]|^QUEUE (DONE|ABORT|HALT)' "lapq_${CHAIN}pve.log" "lapq_${CHAIN}cc.log"
}
rundir() {  # <file> <line number>: the suite run that line belongs to
    head -n "$2" "$1" | sed -nE 's/^=== cmpbench track=.* run=([^ ]+) .*/\1/p' | tail -1
}
expected() {    # <event>: an integrity failure that is known and proven to be only that
    local file=${1%%:*} rest=${1#*:} text wl k run
    text=${rest#*:}
    # a board start the host check refused, which tests/board_4node_chain.sh starts again: only the
    # check's own output lies between the line and the notice of the next start
    [[ $file == board_* ]] && tail -n "+${rest%%:*}" "$file" | awk '
        /^=== (run @|rc=)/ {exit} /^--- [^ ]+ the host check refused that start/ {ok = 1; exit} END {exit !ok}' && return 0
    read -r wl k _ <<<"$text"
    [[ $text == *" FAILED ("* ]] || return 1
    case "$wl" in
        integ-reflink) [[ $text == *INTEG_UNSUPPORTED* ]] ;;
        integ-soak)
            run=$(rundir "$file" "${rest%%:*}")
            [ -n "$run" ] && python3 "$HERE/integrity/soak_estale_only.py" "$run/integ-soak/$k" > /dev/null ;;
        *) return 1 ;;
    esac
}
fresh() {   # the events not reported yet; an expected one is noted as reported and not printed
    local ev
    while IFS= read -r ev; do
        if expected "$ev"; then printf '%s\n' "$ev" >> "$SEEN"; else printf '%s\n' "$ev"; fi
    done < <(events 2>/dev/null | grep -aFxv -f "$SEEN")
}
soaks_to_name() {
    local f n run
    for f in "release_freeze_$CHAIN.out" release_rest_"$CHAIN"*.out; do
        while IFS=: read -r n _; do
            run=$(rundir "$f" "$n")
            grep -qF "${run#*/results/}/integ-soak" "$HERE/data/defects.json" ||
                echo "SOAK_TO_NAME $(python3 "$HERE/integrity/soak_estale_only.py" "$run/integ-soak" 2>&1 | tail -1)"
        done < <(grep -anE '^  integ-soak r[0-9]+ FAILED \(' "$f" 2>/dev/null)
    done
}

[ -f "$SEEN" ] || { echo "# watch started $(date +%s)"; events 2>/dev/null; } > "$SEEN"
started=$(sed -n '1s/^# watch started //p' "$SEEN")
why="" new=""
while [ -z "$why" ]; do
    mem=$(awk '/^MemAvailable/{m=$2}/^SwapFree/{s=$2}END{print int((m+s)/1024)}' /proc/meminfo)
    disk=$(df --output=avail -BG . | tail -1 | tr -dc 0-9)
    new=$(fresh)
    if [ -e "$HERE/.rig_halt" ]; then why="rig halt"
    elif [ -n "$new" ]; then
        sleep 20    # what ends together is reported together
        new=$(fresh)
        why="$(grep -c . <<<"$new") new"
    elif [ "$mem" -lt "$LOWMEM_MIB" ]; then why="low memory: $mem MiB of memory and swap left"
    elif [ "$disk" -lt "$LOWDISK_GIB" ]; then why="low disk: $disk GiB left under $E"
    elif [ -n "${CHAIN_PID:-}" ] && [ ! -d "/proc/$CHAIN_PID" ]; then why="the campaign's process $CHAIN_PID is gone"
    else sleep 15; fi
done
echo "WATCH $(date -u +%FT%TZ) $why (memory+swap $mem MiB, disk $disk GiB left)"
[ -z "$new" ] || { printf '%s\n' "$new" >> "$SEEN"; cut -c1-1100 <<<"$new"; }
echo "--- where it stands"
for f in board_*"$LABEL"*s?.log; do
    [ -f "$f" ] && echo "$(basename "$f" .log) pass=$(grep -acE '^  PASS ' "$f") $(grep -aE "$BAD" "$f" | awk '{print $1, $2}' | tr '\n' ';')"
done
if [ -f "$D" ] && [ "$(stat -c %Y "$D")" -gt "${started:-0}" ]; then
    grep -ahE "^=== STEP .* rc=|^DRBD_RELEASE" "$D" | cut -c1-300 | tail -30
fi
grep -ah '^STAGE_RC\|^=== .*stage' boards_stage_"$LABEL"*.out 2>/dev/null | tail -6
if [ -n "$CHAIN" ]; then
    for f in "release_freeze_$CHAIN.out" release_rest_"$CHAIN"*.out; do
        grep -ahE '^FREEZE_(STEP|DONE)|^REST(_ROW|_STEP|_DONE)? |^=== cmpbench track|^--- [0-9:]+ .* run [0-9]+/' "$f" 2>/dev/null |
            sed -E 's/ nodes=.*//' | cut -c1-200 | tail -4
    done
    soaks_to_name
fi
