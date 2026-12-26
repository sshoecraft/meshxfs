#!/bin/bash
# tests/suite/coord.sh — agnostic multi-node coordination primitive.
#
# Sourced by coordinated FS tests (coord-class barrier/ordered/fault).  Backed
# by MQTT (an external broker), so coordination NEVER touches the filesystem
# under test — the old on-FS .mxfs_barriers/ scheme coordinated the test of the
# FS *using* the FS, which masks/poisons coherency bugs.  A test still references
# only its mount point + these opaque coord_* calls; the harness owns broker
# address, per-run topic namespace, and this node's identity (passed via env).
#
# Harness-provided environment (run.sh sets these before launching the test):
#   MXFS_COORD_BROKER  MQTT broker host           (default 192.168.120.1, clyde on the guests' bridge)
#   MXFS_COORD_PREFIX  per-run+test topic prefix  (unique; harness clears it)
#   MXFS_RANK          this node's rank, 1..N
#   MXFS_NODES         participating node count N
#   COORD_TIMEOUT      max wait for any rendezvous (default 120s)
#   COORD_PERSIST      1 (default): one held subscription per node, below;
#                      0: a broker connection per read, as before (the control)
#
# All state lives in RETAINED topics under $MXFS_COORD_PREFIX, so the protocol
# is director-free and race-free: a late subscriber still receives every prior
# publish.  The harness clears the prefix (mosquitto_sub --remove-retained)
# before and after the run, so retained messages never leak across runs.
#
# ONE SUBSCRIPTION PER NODE (D-32CAWMPATH-DRC-ROUND11-GO-SEEN-BY-4-OF-32-BARRIER-
# TIMEOUT-AT-THE-TIME-BOX-EDGE).  Every read used to be a new broker connection:
# each barrier's fast path, each 1 s re-poll, each coord_get, and the abort watch
# (one every 0.3 s while a node waited, until it became one held subscription).
# The broker host tracks each connection 120 s after it closes and has room for
# 7,680: a 32-node dir_reuse_coherency made 7,673 connections in its busiest
# 120 s on 2026-11-08 and the host dropped new ones (seven ranks' barrier markers
# never arrived; 'nf_conntrack: table full' at 16:48:07Z), and with the held
# abort watch still 5,167 (lapq_drc1, 2026-11-09).  Now the node subscribes ONCE,
# when this file is sourced in the test's main shell, to the whole prefix; the
# broker hands it every retained message on subscribe and every later publish
# live, and mosquitto_sub writes each as a line (topic payload) to a node-local
# mirror file, flushed per message (measured).  Barriers, coord_get, coord_wait
# and the abort check read the mirror; only publishes (a barrier's marker, a put,
# a signal) still open a connection, so connections scale with publishes, not
# with waiting.  A watcher ends the subscription when the test's shell exits.  A
# read that finds the subscription gone falls back to the per-read path
# (coord_*_net, unchanged), so a dead mirror costs connections, never a verdict.

: "${MXFS_COORD_BROKER:=192.168.120.1}"
: "${MXFS_COORD_PREFIX:=mxfs/coord/default}"
: "${MXFS_RANK:=1}"
: "${MXFS_NODES:=1}"
: "${COORD_TIMEOUT:=120}"
: "${COORD_POLL:=2}"           # per-poll subscribe window (seconds)
: "${COORD_PERSIST:=1}"

COORD_B="$MXFS_COORD_BROKER"

# coord_enabled — true when real multi-node coordination is in play.
coord_enabled() { [ "${MXFS_NODES:-1}" -ge 2 ]; }

# coord_eff_timeout [requested] — the rendezvous cap this node may actually
# use, = min(requested, time left until the REPORTING deadline).
#
# D-374 (sess384): COORD_TIMEOUT defaulted to 120s while run.sh SIGKILLs the
# ssh at the criterion's derived time budget (30-90s for most of the board).  So a
# genuine barrier stall was killed before the timeout that would have REPORTED
# it — every node produced NO_TERMINAL_RECORD and the board said nothing about
# what stalled.  run.sh had the correct clamp, but only for dir_reuse_coherency.
# The clamp is now universal and derived from the deadline lib.sh computed.
#
# Returns 0 with a positive cap, or 1 with "0" when no reporting time is left
# (callers must treat that as an immediate rendezvous failure, not a wait).
coord_eff_timeout() {
    local eff="${1:-$COORD_TIMEOUT}" rem
    if [ -n "${SUITE_REPORT_S:-}" ] && [ -n "${SUITE_T0_S:-}" ]; then
        rem=$(( SUITE_REPORT_S - ( $(date +%s) - SUITE_T0_S ) ))
        [ "$rem" -lt "$eff" ] && eff="$rem"
    fi
    if [ "$eff" -lt 1 ]; then printf '0'; return 1; fi
    printf '%s' "$eff"
    return 0
}

# ---- the node's one subscription ---------------------------------------------
COORD_MIRROR=""; COORD_MIRROR_PID=""
coord_mirror_start() {  # main shell only: subshells see the variables it sets
    coord_enabled || return 1
    [ "$COORD_PERSIST" = 1 ] || return 1
    command -v mosquitto_sub >/dev/null 2>&1 || return 1
    COORD_MIRROR=$(mktemp "/tmp/.coord_mirror.XXXXXX") || { COORD_MIRROR=""; return 1; }
    # Both processes are started DETACHED (a subshell forks them and exits),
    # never as children of the test's shell: a test's bare `wait` waits for
    # every child of its shell, and a subscription that lives as long as the
    # test would make that wait last forever (it did, in the barrier selftest's
    # abort case, the first time this was tried).
    local pf owner=$$ mf=$COORD_MIRROR sub
    pf=$(mktemp "/tmp/.coord_mirror_pid.XXXXXX") || { rm -f "$mf"; COORD_MIRROR=""; return 1; }
    ( mosquitto_sub -h "$COORD_B" -t "$MXFS_COORD_PREFIX/#" -v -q 1 \
          >> "$mf" 2>/dev/null < /dev/null &
      echo $! > "$pf" )
    sub=$(cat "$pf" 2>/dev/null); rm -f "$pf"
    case $sub in ''|*[!0-9]*) rm -f "$mf"; COORD_MIRROR=""; return 1 ;; esac
    COORD_MIRROR_PID=$sub
    # the watcher: no connection of its own; ends the subscription and removes
    # the mirror once the test's shell ($$, this file's sourcing shell) is gone
    ( ( while kill -0 "$owner" 2>/dev/null && kill -0 "$sub" 2>/dev/null; do sleep 1; done
        kill "$sub" 2>/dev/null; rm -f "$mf" ) > /dev/null 2>&1 < /dev/null & )
    return 0
}
coord_mirror_live() { [ -n "$COORD_MIRROR_PID" ] && [ -n "$COORD_MIRROR" ] && kill -0 "$COORD_MIRROR_PID" 2>/dev/null; }

# coord_mirror_val <topic>: the topic's latest payload; empty (status 1) when it
# has none or its latest message is a removal (an empty retained payload)
coord_mirror_val() {
    local v
    v=$(awk -v t="$1" '$1 == t { v = (length($0) > length(t)) ? substr($0, length(t) + 2) : "" } END { printf "%s", v }' "$COORD_MIRROR" 2>/dev/null)
    [ -n "$v" ] || return 1
    printf '%s\n' "$v"
}
# coord_mirror_ranks <barrier base>: how many distinct ranks have a marker there
coord_mirror_ranks() {
    awk -v p="$1/r/" 'index($1, p) == 1 { if (length($0) > length($1)) s[$1] = 1; else delete s[$1] }
        END { n = 0; for (k in s) n++; print n }' "$COORD_MIRROR" 2>/dev/null
}

# ---- barrier -------------------------------------------------------------------
# coord_barrier <tag> — rendezvous: every node must reach <tag> before any
# proceeds.  Publishes its own rank (retained), then waits until all N ranks'
# markers are present.  No-op (success) on a single node.  Returns 1 on timeout.
# The two failure strings are the ONLY thing that separates "my own reporting
# budget was already spent, so I never waited at all" from "I waited the whole
# window and my peer never arrived"; coord_barrier_or_abort forwards them.
coord_barrier() {
    local tag="$1"
    coord_enabled || return 0
    coord_mirror_live || { coord_barrier_net "$tag"; return $?; }
    local base="$MXFS_COORD_PREFIX/bar/$tag" eff bar_t0=$(date +%s) n=0
    if ! eff=$(coord_eff_timeout); then
        echo "coord_barrier '$tag' NO_REPORTING_TIME (rank $MXFS_RANK) eff=0" \
             "elapsed=$(( bar_t0 - ${SUITE_T0_S:-bar_t0} ))s report_s=${SUITE_REPORT_S:-unset}" >&2
        return 1
    fi
    mosquitto_pub -h "$COORD_B" -t "$base/r/$MXFS_RANK" -m 1 -r -q 1 2>/dev/null
    local deadline=$(( bar_t0 + eff ))
    while :; do
        n=$(coord_mirror_ranks "$base")
        [ "${n:-0}" -ge "$MXFS_NODES" ] && return 0
        [ "$(date +%s)" -ge "$deadline" ] && break
        coord_mirror_live || { coord_barrier_net "$tag"; return $?; }
        sleep 0.1
    done
    echo "coord_barrier '$tag' TIMEOUT (saw ${n:-0}/$MXFS_NODES on rank $MXFS_RANK, mirror)" \
         "eff=${eff}s waited=$(( $(date +%s) - bar_t0 ))s" \
         "elapsed=$(( bar_t0 - ${SUITE_T0_S:-bar_t0} ))s report_s=${SUITE_REPORT_S:-unset}" >&2
    return 1
}

# coord_barrier_net <tag> — the per-read barrier, unchanged (COORD_PERSIST=0,
# or the mirror gone).  sess14/sess2: -C counts MESSAGES, not DISTINCT RANKS, so
# a duplicate delivery could release one arrival early (run58); the fast path
# verifies DISTINCT topics and on a shortfall re-polls the retained set.
coord_barrier_net() {
    local tag="$1"
    coord_enabled || return 0
    local base="$MXFS_COORD_PREFIX/bar/$tag"
    mosquitto_pub -h "$COORD_B" -t "$base/r/$MXFS_RANK" -m 1 -r -q 1 2>/dev/null
    local eff bar_t0=$(date +%s)
    if ! eff=$(coord_eff_timeout); then
        echo "coord_barrier '$tag' NO_REPORTING_TIME (rank $MXFS_RANK) eff=0" \
             "elapsed=$(( bar_t0 - ${SUITE_T0_S:-bar_t0} ))s report_s=${SUITE_REPORT_S:-unset}" >&2
        return 1
    fi
    local deadline=$(( bar_t0 + eff ))
    local uniq cnt
    cnt=$(timeout $(( eff + 3 )) mosquitto_sub -h "$COORD_B" \
            -t "$base/r/+" -C "$MXFS_NODES" -W "$eff" -v -q 1 2>/dev/null \
          | awk '{print $1}' | sort -u | grep -c .)
    [ "$cnt" -ge "$MXFS_NODES" ] && return 0
    echo "coord_barrier '$tag' dup-shortfall (uniq $cnt/$MXFS_NODES) — re-polling" >&2
    while :; do
        uniq=$(timeout 5 mosquitto_sub -h "$COORD_B" -t "$base/r/+" \
                -W 1 -v -q 1 2>/dev/null | awk '{print $1}' | sort -u | grep -c .)
        [ "$uniq" -ge "$MXFS_NODES" ] && return 0
        [ "$(date +%s)" -ge "$deadline" ] && break
    done
    echo "coord_barrier '$tag' TIMEOUT (saw ${uniq:-0}/$MXFS_NODES on rank $MXFS_RANK)" \
         "eff=${eff}s waited=$(( $(date +%s) - bar_t0 ))s" \
         "elapsed=$(( bar_t0 - ${SUITE_T0_S:-bar_t0} ))s report_s=${SUITE_REPORT_S:-unset}" >&2
    return 1
}

# ---- key/value, signals ----------------------------------------------------------
# coord_put <key> <value> — publish a value (retained) for peers to read.
coord_put() {
    mosquitto_pub -h "$COORD_B" -t "$MXFS_COORD_PREFIX/kv/$1" -m "$2" -r -q 1 2>/dev/null
}

# coord_get <key> [timeout] — read a value a peer published.  Blocks (up to
# timeout) until the value exists; echoes it.  Returns 1 on timeout.
coord_get() {
    local key="$1" to="${2:-$COORD_TIMEOUT}" val t0
    to=$(coord_eff_timeout "$to") || { echo "coord_get '$key' NO_REPORTING_TIME" >&2; return 1; }
    if coord_mirror_live; then
        t0=$(date +%s)
        while :; do
            val=$(coord_mirror_val "$MXFS_COORD_PREFIX/kv/$key") && { printf '%s\n' "$val"; return 0; }
            [ $(( $(date +%s) - t0 )) -ge "$to" ] && break
            coord_mirror_live || break
            sleep 0.1
        done
        coord_mirror_live && { echo "coord_get '$key' TIMEOUT (mirror)" >&2; return 1; }
        to=$(coord_eff_timeout "$to") || { echo "coord_get '$key' NO_REPORTING_TIME" >&2; return 1; }
    fi
    val=$(timeout $(( to + 3 )) mosquitto_sub -h "$COORD_B" \
            -t "$MXFS_COORD_PREFIX/kv/$key" -C 1 -W "$to" -q 1 2>/dev/null)
    [ -n "$val" ] || { echo "coord_get '$key' TIMEOUT" >&2; return 1; }
    printf '%s\n' "$val"
}

# coord_signal <event> [value] — fire a one-shot event (retained).
coord_signal() {
    mosquitto_pub -h "$COORD_B" -t "$MXFS_COORD_PREFIX/sig/$1" -m "${2:-1}" -r -q 1 2>/dev/null
}

# coord_wait <event> [timeout] — block until <event> fired.  Returns 1 on timeout.
coord_wait() {
    local evt="$1" to="${2:-$COORD_TIMEOUT}" v t0
    to=$(coord_eff_timeout "$to") || { echo "coord_wait '$evt' NO_REPORTING_TIME" >&2; return 1; }
    if coord_mirror_live; then
        t0=$(date +%s)
        while :; do
            coord_mirror_val "$MXFS_COORD_PREFIX/sig/$evt" > /dev/null && return 0
            [ $(( $(date +%s) - t0 )) -ge "$to" ] && break
            coord_mirror_live || break
            sleep 0.1
        done
        coord_mirror_live && { echo "coord_wait '$evt' TIMEOUT (mirror)" >&2; return 1; }
        to=$(coord_eff_timeout "$to") || { echo "coord_wait '$evt' NO_REPORTING_TIME" >&2; return 1; }
    fi
    v=$(timeout $(( to + 3 )) mosquitto_sub -h "$COORD_B" \
            -t "$MXFS_COORD_PREFIX/sig/$evt" -C 1 -W "$to" -q 1 2>/dev/null)
    [ -n "$v" ] || { echo "coord_wait '$evt' TIMEOUT" >&2; return 1; }
    return 0
}

# coord_done <status> — report this node's final status (retained) for the
# harness to aggregate.  (The harness primarily aggregates the parsed RESULT
# line; this is a belt-and-suspenders channel.)
coord_done() {
    mosquitto_pub -h "$COORD_B" -t "$MXFS_COORD_PREFIX/done/$MXFS_RANK" -m "${1:-UNKNOWN}" -r -q 1 2>/dev/null
}

# coord_check_abort — non-blocking check for a peer-broadcast fatal abort (a
# kernel-level hang, forced shutdown, etc.).  On success echoes the
# broadcaster's reason string and returns 0; otherwise returns 1 with no
# output.  With the node's subscription it reads the mirror (no connection);
# without it, a bounded (~0.3 s) poll of the retained sig/ channel.
#
# sess1 (ccloop 0220f43f) PROVEN BY INSTRUMENT: mosquitto_sub's -W only accepts
# INTEGER seconds (a fractional value like "0.3" silently truncates to 0); -W 0
# returns near-instantly but UNRELIABLY misses even an already-retained message,
# so the poll is bounded by an outer `timeout` instead (10/10 delivered, ~50ms).
coord_check_abort() {
    coord_enabled || return 1
    local v
    if coord_mirror_live; then
        v=$(coord_mirror_val "$MXFS_COORD_PREFIX/sig/abort") || return 1
        printf '%s\n' "$v"
        return 0
    fi
    v=$(timeout 0.3 mosquitto_sub -h "$COORD_B" \
            -t "$MXFS_COORD_PREFIX/sig/abort" -C 1 -q 1 2>/dev/null)
    [ -n "$v" ] || return 1
    printf '%s\n' "$v"
}

# coord_signal_abort <reason> — broadcast a fatal, run-ending condition
# discovered by THIS node (a kernel-level hang, a forced shutdown, etc.) so
# every peer stops cooperating and reports its own terminal state at once,
# instead of each independently burning a full COORD_TIMEOUT on every
# remaining barrier.  Proven costly 2026-07-11 (run61b): one node's rm
# hung D-state in the kernel and was never coming back; the other 31 nodes
# had no way to learn that, so they cycled through ~2 hours of repeated
# 120s barrier timeouts before the outer per-run timeout killed everything
# with zero RESULT lines printed by any of the 32 nodes.
coord_signal_abort() {
    coord_signal "abort" "${1:-unspecified}"
}

# coord_barrier_or_abort <tag> — like coord_barrier, but returns at once
# (status 2, printing the abort reason) when a peer's abort appears, instead of
# riding out the barrier timeout.  With the node's subscription it is ONE loop
# over the mirror, the barrier's ranks and the abort topic read together: no
# background process, no connection but the marker's publish.  Without it, the
# barrier runs in the background beside one held abort subscription, as before.
#
# The background path's history: a watcher that polled `kill -0 "$bpid"` hit a
# PID-reuse TOCTOU and hung the cluster (NO_TERMINAL_RECORD=32, reverted); the
# abort watch then became a reconnect every 0.3 s, then one held subscription
# (D-32CAWMPATH-DRC-ROUND11-...), killed as this shell's own unreaped child.
coord_barrier_or_abort() {
    local tag="$1" reason rc abf dgf diag
    coord_enabled || return 0
    if coord_mirror_live; then
        local base="$MXFS_COORD_PREFIX/bar/$tag" eff bar_t0=$(date +%s) n=0
        if ! eff=$(coord_eff_timeout); then
            echo "coord_barrier '$tag' NO_REPORTING_TIME (rank $MXFS_RANK) eff=0" \
                 "elapsed=$(( bar_t0 - ${SUITE_T0_S:-bar_t0} ))s report_s=${SUITE_REPORT_S:-unset}"
            return 1
        fi
        mosquitto_pub -h "$COORD_B" -t "$base/r/$MXFS_RANK" -m 1 -r -q 1 2>/dev/null
        local deadline=$(( bar_t0 + eff ))
        while :; do
            if reason=$(coord_mirror_val "$MXFS_COORD_PREFIX/sig/abort"); then
                printf '%s\n' "$reason"
                return 2
            fi
            n=$(coord_mirror_ranks "$base")
            [ "${n:-0}" -ge "$MXFS_NODES" ] && return 0
            [ "$(date +%s)" -ge "$deadline" ] && break
            coord_mirror_live || break
            sleep 0.1
        done
        if coord_mirror_live; then
            echo "coord_barrier '$tag' TIMEOUT (saw ${n:-0}/$MXFS_NODES on rank $MXFS_RANK, mirror)" \
                 "eff=${eff}s waited=$(( $(date +%s) - bar_t0 ))s" \
                 "elapsed=$(( bar_t0 - ${SUITE_T0_S:-bar_t0} ))s report_s=${SUITE_REPORT_S:-unset}"
            return 1
        fi
        # the subscription died mid-wait: finish on the per-read path below,
        # inside what is left of this barrier's window
    fi
    dgf=$(mktemp "/tmp/.coord_bardiag.XXXXXX")
    coord_barrier_net "$tag" >/dev/null 2>"$dgf" &
    local bpid=$!
    abf=$(mktemp "/tmp/.coord_abort.XXXXXX")
    local awin
    awin=$(coord_eff_timeout) || awin=1
    timeout $(( awin + 5 )) mosquitto_sub -h "$COORD_B" \
        -t "$MXFS_COORD_PREFIX/sig/abort" -C 1 -W $(( awin + 2 )) -q 1 \
        > "$abf" 2>/dev/null &
    local apid=$!
    wait "$bpid" 2>/dev/null; rc=$?
    kill "$apid" 2>/dev/null
    wait "$apid" 2>/dev/null
    diag=$(tr '\n' ' ' < "$dgf" 2>/dev/null)
    rm -f "$dgf"
    if [ -s "$abf" ]; then
        reason=$(cat "$abf")
        rm -f "$abf"
        printf '%s\n' "$reason"
        return 2
    fi
    rm -f "$abf"
    [ "$rc" = 0 ] || [ -z "$diag" ] || printf '%s\n' "$diag"
    return "$rc"
}

# Started when this file is sourced, in the sourcing (test) shell: every
# coord_* call after this reads the node's one subscription.
coord_mirror_start || true
