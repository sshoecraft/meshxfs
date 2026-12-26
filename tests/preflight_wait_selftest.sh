#!/bin/bash
# tests/preflight_wait_selftest.sh -- prove tests/lib/preflight_gate.sh (run.sh's preflight call) off the rig, the way
# tests/host_load_lock_selftest.sh proves its lock: the gate is a stand-in command that prints what
# scripts/clyde_preflight.sh prints ('  FAIL  ...' lines, 'clyde_preflight: FAIL ...', rc 3 / 0) on a script of
# answers, so the real script and its thresholds are untouched and no VM or host state is read.
#
# Exits 0 only if every one of these is observed (each prints PASS or FAIL with its numbers):
#   busy_clears      a busy-host refusal (the D-state count) that clears on the third attempt is retried and the
#                    gate returns 0; three attempts; the wait file records the wait
#   busy_never       a busy-host refusal that never clears returns the gate's rc 3 after the bound, printing the
#                    gate's reason and 'did not clear'
#   halt_not_waited  a refusal carrying the HALTED line (beside a busy line) returns rc 3 at once, one attempt
#   taint_not_waited a tainted-kernel refusal returns at once, one attempt
#   kmsg_is_busy     the log-rate refusal (with its continuation line) is waited on like the D-state count
#   turns_hard       a busy refusal that becomes a halt on the second attempt stops waiting there
#   no_optin         without MXFS_PREFLIGHT_BUSY_WAIT=1 a busy refusal returns at once, one attempt, no busy-wait line
#   bound_default    the default bound is scripts/lab_power.sh's BOOT_S
# BUDGET: polls of 1 s; the longest case waits its 4 s bound; ~15 s in all; every case under its own timeout (20 s).
set -u
cd "$(dirname "$0")/.." || exit 2
TMP=$(mktemp -d "${TMPDIR:-/tmp}/pfg_selftest.XXXXXX") || exit 2
fails=0
ok()  { echo "PASS $*"; }
bad() { echo "FAIL $*"; fails=$((fails + 1)); }
BUSY='  FAIL  115 tasks already in uninterruptible sleep (max 20) — a wedge is in progress'
KMSG1='  FAIL  kernel log is producing ~48 lines/s (max 40) over 3s'
KMSG2='  FAIL    something is flooding dmesg; find it before starting a fleet run'
HALT='  FAIL  the rig is HALTED (/src/mxfs/.rig_halt):'
TAINT='  FAIL  kernel is tainted: D (tainted=128) — this host needs a reboot'

# a stand-in gate: answer N (1-based, one per call) is a file of lines; 'PASS' passes
mkgate() {  # <name> <answer>...: the answers, one per call; the last repeats
    local name=$1 i=0 a
    shift
    mkdir -p "$TMP/$name"
    for a in "$@"; do i=$((i + 1)); printf '%b\n' "$a" > "$TMP/$name/ans$i"; done
    echo "$i" > "$TMP/$name/n"; echo 0 > "$TMP/$name/calls"
    cat > "$TMP/$name/gate" <<EOF
#!/bin/bash
c=\$(( \$(cat $TMP/$name/calls) + 1 )); echo \$c > $TMP/$name/calls
n=\$(cat $TMP/$name/n); [ \$c -gt \$n ] && c=\$n
if grep -qx PASS $TMP/$name/ans\$c; then echo "clyde_preflight: PASS (0 warning)"; exit 0; fi
echo "-- stand-in gate"; cat $TMP/$name/ans\$c; echo "clyde_preflight: FAIL (1 blocking, 0 warning) — DO NOT START A FLEET RUN"; exit 3
EOF
    chmod +x "$TMP/$name/gate"
}
run() {  # <name> [env...]: preflight_gate on the stand-in; output in $TMP/<name>.out, rc in $TMP/<name>.rc
    local name=$1
    shift
    env MXFS_PREFLIGHT_BUSY_POLL_S=1 "$@" timeout 20 bash -c ". tests/lib/preflight_gate.sh; preflight_gate $TMP/$name/gate" > "$TMP/$name.out" 2>&1
    echo $? > "$TMP/$name.rc"
}
calls() { cat "$TMP/$1/calls"; }

mkgate c1 "$BUSY" "$BUSY" PASS
run c1 MXFS_PREFLIGHT_BUSY_WAIT=1 MXFS_PREFLIGHT_BUSY_WAIT_S=10 MXFS_LAP_WAIT_FILE=$TMP/c1.waits
. tests/lib/lap_wait_bound.sh
w=$(lap_wait_total "$TMP/c1.waits")
if [ "$(cat $TMP/c1.rc)" = 0 ] && [ "$(calls c1)" = 3 ] && grep -q 'passed on attempt 3' "$TMP/c1.out" && [ "$w" -ge 1 ] && grep -q '^end ' "$TMP/c1.waits"; then
    ok "busy_clears: rc 0 after $(calls c1) attempts, '$(grep -o 'the gate passed on attempt [^-]*' "$TMP/c1.out")', wait recorded ${w} s"
else bad "busy_clears: rc=$(cat $TMP/c1.rc) calls=$(calls c1) wait=$w out: $(tr '\n' ' ' < "$TMP/c1.out" | cut -c1-300)"; fi

mkgate c2 "$BUSY"
t0=$(date +%s); run c2 MXFS_PREFLIGHT_BUSY_WAIT=1 MXFS_PREFLIGHT_BUSY_WAIT_S=4; el=$(( $(date +%s) - t0 ))
if [ "$(cat $TMP/c2.rc)" = 3 ] && grep -q 'did not clear within 4 s' "$TMP/c2.out" && grep -q 'tasks already in uninterruptible sleep' "$TMP/c2.out" && [ "$el" -le 6 ] && [ "$(calls c2)" -ge 3 ]; then
    ok "busy_never: rc 3 after ${el} s and $(calls c2) attempts, the gate's reason printed and 'did not clear within 4 s'"
else bad "busy_never: rc=$(cat $TMP/c2.rc) el=$el calls=$(calls c2) out: $(tr '\n' ' ' < "$TMP/c2.out" | cut -c1-300)"; fi

mkgate c3 "$HALT\n$BUSY" PASS
run c3 MXFS_PREFLIGHT_BUSY_WAIT=1 MXFS_PREFLIGHT_BUSY_WAIT_S=10
if [ "$(cat $TMP/c3.rc)" = 3 ] && [ "$(calls c3)" = 1 ] && grep -q 'not a busy host; not waited on' "$TMP/c3.out"; then
    ok "halt_not_waited: rc 3 at once, 1 attempt, though a busy line was beside it and the next answer would have passed"
else bad "halt_not_waited: rc=$(cat $TMP/c3.rc) calls=$(calls c3) out: $(tr '\n' ' ' < "$TMP/c3.out" | cut -c1-300)"; fi

mkgate c4 "$TAINT" PASS
run c4 MXFS_PREFLIGHT_BUSY_WAIT=1 MXFS_PREFLIGHT_BUSY_WAIT_S=10
if [ "$(cat $TMP/c4.rc)" = 3 ] && [ "$(calls c4)" = 1 ]; then ok "taint_not_waited: rc 3 at once, 1 attempt"
else bad "taint_not_waited: rc=$(cat $TMP/c4.rc) calls=$(calls c4)"; fi

mkgate c5 "$KMSG1\n$KMSG2" PASS
run c5 MXFS_PREFLIGHT_BUSY_WAIT=1 MXFS_PREFLIGHT_BUSY_WAIT_S=10
if [ "$(cat $TMP/c5.rc)" = 0 ] && [ "$(calls c5)" = 2 ]; then ok "kmsg_is_busy: the log-rate refusal was waited on and passed on attempt 2"
else bad "kmsg_is_busy: rc=$(cat $TMP/c5.rc) calls=$(calls c5) out: $(tr '\n' ' ' < "$TMP/c5.out" | cut -c1-300)"; fi

mkgate c6 "$BUSY" "$HALT" PASS
run c6 MXFS_PREFLIGHT_BUSY_WAIT=1 MXFS_PREFLIGHT_BUSY_WAIT_S=10
if [ "$(cat $TMP/c6.rc)" = 3 ] && [ "$(calls c6)" = 2 ] && grep -q 'attempt 2 refused for a cause that is not a busy host' "$TMP/c6.out"; then
    ok "turns_hard: the wait stopped at the halt on attempt 2 (rc 3)"
else bad "turns_hard: rc=$(cat $TMP/c6.rc) calls=$(calls c6) out: $(tr '\n' ' ' < "$TMP/c6.out" | cut -c1-300)"; fi

mkgate c7 "$BUSY" PASS
run c7 MXFS_PREFLIGHT_BUSY_WAIT_S=10
if [ "$(cat $TMP/c7.rc)" = 3 ] && [ "$(calls c7)" = 1 ] && ! grep -q 'busy-wait' "$TMP/c7.out"; then
    ok "no_optin: without MXFS_PREFLIGHT_BUSY_WAIT=1 the busy refusal returned rc 3 at once, as before"
else bad "no_optin: rc=$(cat $TMP/c7.rc) calls=$(calls c7) out: $(tr '\n' ' ' < "$TMP/c7.out" | cut -c1-300)"; fi

bd=$(bash -c '. tests/lib/preflight_gate.sh; pfg_bound'); bs=$(sed -n 's/^BOOT_S=\([0-9]*\).*/\1/p' scripts/lab_power.sh | head -1)
if [ -n "$bd" ] && [ "$bd" = "$bs" ]; then ok "bound_default: ${bd} s = scripts/lab_power.sh BOOT_S"
else bad "bound_default: pfg_bound=[$bd] BOOT_S=[$bs]"; fi

if [ "$fails" = 0 ]; then echo "RESULT: PASS preflight_gate selftest (8 cases)"; rm -rf -- "$TMP"; exit 0; fi
echo "RESULT: FAIL preflight_gate selftest: $fails case(s) failed; evidence kept in $TMP"
exit 1
