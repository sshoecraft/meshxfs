#!/bin/bash
# tests/mpath/lib.sh — what every path-fault row of docs/mpath-verification.md
# shares: the starting-state gate, the load on every node, the judgement of a
# fault window, and the end-of-row audit.  Sourced by the host-coordinated rows
# in this directory after they set:
#   ROW   the row's name (its evidence directory and RESULT line carry it)
# and with the environment run.sh hands a host row (MXFS_NODES, MXFS_NODE_LIST,
# MXFS_RUN_ID, MXFS_MNT).  A row then reads as its fault schedule and nothing
# else.
#
# Every measurement that feeds a verdict is taken with rsx and validated with
# capture_require (tests/lib/rig.sh): a node that did not answer aborts the
# row, it does not read as zero.  What is asked of every node is asked of all
# of them at once, so a row's wall does not grow with the node count.
N=${MXFS_NODES:?}
RUN=${MXFS_RUN_ID:-local$(date -u +%H%M%S)}
MNT=${MXFS_MNT:-/mnt/shared}
cd /src/mxfs || { echo "RESULT: FAIL src=test | measured=setup | reason=not-on-clyde"; exit 1; }
NODES_CSV=${MXFS_NODE_LIST:-$(seq -f 'test%g' 1 "$N" | paste -sd,)}
NODES=${NODES_CSV//,/ }
V=${NODES_CSV##*,}
W=${NODES_CSV%%,*}
OUT=/mxfs/evidence/board_${RUN}_$ROW
# the nodes mount /mxfs/evidence at the same path (tools/node_evidence_mount.sh), so a path under
# OUT names the same file on clyde and on every node; never prefix it with the tree
LABEL="${ROW}_$RUN"
mkdir -p "$OUT"
# shellcheck source=tests/lib/rig.sh
. tests/lib/rig.sh
. tools/mxfs_lab.sh
BOUND_MS=$(( $(tools/mpath_settings.sh stall-bound) * 1000 ))
DEV=${MXFS_DEV:-/dev/mapper/mpatha}
# MXFS_MOUNT_OPTS: what a remount or rejoin mounts with, as the cluster was
# mounted (a Proxmox host's packaged module forms clusters on TCP, so its SAN
# volume is mounted with transport=caw); empty on the rig
MOPT=${MXFS_MOUNT_OPTS:+-o $MXFS_MOUNT_OPTS}
VIRSH="virsh -c qemu:///system"
# The release stall limit (data/release_policy.json stall_limit_s): no file operation may stall
# longer, death or not.  A stall past it also keeps the row's kernel logs (pf_window, and the end
# of the row), so the run can be attributed.
STALL_LIMIT_MS=$(python3 -c 'import json; print(int(json.load(open("data/release_policy.json"))["stall_limit_s"]) * 1000)' 2>/dev/null)
case "$STALL_LIMIT_MS" in
    ''|*[!0-9]*) echo "RESULT: ABORT label=$LABEL stage=setup (data/release_policy.json stall_limit_s unreadable) evidence=$OUT"; exit 2 ;;
esac
over_limit=""
# A row in which a node dies: what the others may wait for it, which is the release stall limit.
# It was 120 s, sized for a 62 s silent-death window; detection now takes 12-15 s (threshold 6), and
# a death row that passed an operation stalled past 30 s contradicted the release bar: lapq_spm6
# lap 15 passed one at 33331 ms that the board failed
# (D-MPATH-DEATH-ROWS-PASS-A-STALL-OVER-30S-UNDER-A-120S-BOUND-AND-DROPPED-ITS-LOGS).
DEATH_BOUND_MS=$STALL_LIMIT_MS
# The stop file is LOCAL to each node: a file made on the shared tree reaches a
# node's NFS client only when its cached negative lookup expires, up to a
# minute later, and the load ran on past the row that had stopped it.
STOP=/run/mxfs_pathload.$RUN.$ROW.stop
# LOAD_NODES: the nodes that run the load.  Every node, unless the row takes
# one out of the cluster and says so before pf_load_start.
LOAD_NODES=$NODES
stop_loads() { local n; for n in ${1:-$LOAD_NODES}; do ( rs 15 "$n" "touch $STOP" >/dev/null 2>&1 ) & done; wait; }
T_START=$(date +%s)
T_START_ISO=$(date '+%Y-%m-%d %H:%M:%S')
fails=0
why=""
acked=0

ck() {  # <what> <got> <want>
    if [ "$2" = "$3" ]; then echo "  PASS $1"; else echo "  FAIL $1 got=$2 want=$3"; fails=$((fails + 1)); why="${why}${why:+; }$1 (got $2)"; fi
}
cklt() {  # <what> <got> <bound>: got < bound
    if [ "${2:-x}" -lt "$3" ] 2>/dev/null; then echo "  PASS $1 ($2 < $3)"; else echo "  FAIL $1 got=$2 bound=$3"; fails=$((fails + 1)); why="${why}${why:+; }$1 (got $2)"; fi
}
# The worst operation stall any load measured in any window goes on the board as
# max_stall_ms: tools/criteria.py records a stall longer than the release policy's
# stall_limit_s (data/release_policy.json) as a stability FAIL, whatever this row's
# own bound for that window was.
finish() {
    local worst
    worst=$(sed -n 's/.*max_ms=\([0-9]*\).*/\1/p' "$OUT/stalls.txt" 2>/dev/null | sort -n | tail -1)
    echo "RESULT: $1 src=test | measured=$2${worst:+ max_stall_ms=$worst} | reason=${why} (evidence $OUT)"
}
now_ms() { date +%s%3N; }
# Every time a row hands to the helpers below is on THIS host's clock; a load's
# log is stamped on its node's clock, and they translate with clock_off
# (tests/lib/rig.sh), measured for each node as its load starts.
portal_of() { local v; v=$(lab_need san "$1") || exit 2; echo "${v##*,}.1"; }
link() {  # <node> <a|b> <up|down>: the cable, logged with its time
    scripts/san_net.sh link "$1" "$2" "$3" >> "$OUT/links.log" \
        || { why="could not set $1's path $2 $3"; finish FAIL "stage=link"; exit 1; }
}
links() {  # <a|b> <up|down> [<nodes>]: that network's cable on every node at once
    local n p pids=() bad=0
    for n in ${3:-$NODES}; do
        scripts/san_net.sh link "$n" "$1" "$2" >> "$OUT/links.log" &
        pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p" || bad=1; done
    [ "$bad" = 0 ] || { why="could not set network $1 $2 on every node"; finish FAIL "stage=link"; exit 1; }
}
links_all_up() { local n k; for n in $NODES; do for k in a b; do scripts/san_net.sh link "$n" "$k" up >/dev/null 2>&1; [ -z "${PF_MUTED:-}" ] || scripts/san_net.sh mute "$n" "$k" off >/dev/null 2>&1; done; done; }

# state <node> <tag>: that node's paths into $OUT/state_<node>_<tag>.txt
state() {
    rsx 25 "$1" "sh /src/mxfs/tests/mpath/pathstate.sh $DEV" > "$OUT/state_$1_$2.txt"
    capture_require "$OUT/state_$1_$2.txt" '^PATHS map=dm-[0-9]+ ' "the path state of $1 ($2)"
}
# states <tag> [<nodes>]: the same, from every node at once
states() {
    local tag=$1 n pids=()
    for n in ${2:-$NODES}; do
        rsx 25 "$n" "sh /src/mxfs/tests/mpath/pathstate.sh $DEV" > "$OUT/state_${n}_$tag.txt" &
        pids+=($!)
    done
    wait "${pids[@]}"
    for n in ${2:-$NODES}; do
        capture_require "$OUT/state_${n}_$tag.txt" '^PATHS map=dm-[0-9]+ ' "the path state of $n ($tag)"
    done
}
pfield() {  # <file> <portal> <field> -> the field of the path on that portal
    grep -a "^PATH .* portal=$2 " "$1" | head -1 | sed -n "s/.* $3=\([^ ]*\).*/\1/p"
}
usable() { sed -n 's/^PATHS .* usable=\([0-9]*\).*/\1/p' "$1" | tail -1; }
keys() {  # <tag>: the reservation keys the target holds, sorted, into $OUT/keys_<tag>.txt
    rsx 30 "${2:-$W}" "sg_persist -n -k \$(awk '\$2 == \"$MNT\" && \$3 == \"mxfs\" {print \$1}' /proc/mounts | head -1) 2>&1" | grep -aoE '^ +0x[0-9a-f]+' | tr -d ' ' | sort > "$OUT/keys_$1.txt"
}
wait_usable() {  # <node> <tag> [<bound_s>] -> seconds until 2 usable paths, or 999
    local s=$SECONDS u b=${3:-60}
    while [ $((SECONDS - s)) -lt "$b" ]; do
        state "$1" "$2"
        u=$(usable "$OUT/state_$1_$2.txt")
        [ "${u:-0}" -ge 2 ] && { echo $((SECONDS - s)); return 0; }
        sleep 2
    done
    echo 999
}
wait_usable_all() {  # <tag> [<bound_s>] [<nodes>] -> seconds until every node has 2 usable paths, or 999
    local tag=$1 b=${2:-60} s=$SECONDS n ok
    while [ $((SECONDS - s)) -lt "$b" ]; do
        states "$tag" "${3:-$NODES}"
        ok=1
        for n in ${3:-$NODES}; do [ "$(usable "$OUT/state_${n}_$tag.txt")" -ge 2 ] 2>/dev/null || ok=0; done
        [ "$ok" = 1 ] && { echo $((SECONDS - s)); return 0; }
        sleep 2
    done
    echo 999
}

# pf_param_readback <tag>: PF_PARAM_READBACK="name ..." names module parameters
# whose value every node of the row is asked for, all at once.  Each node's
# answer is $OUT/params_<tag>_<node>.txt; $OUT/params_<tag>.txt is the row's
# record of them: one MODARGS line (MXFS_EXTRA_MODARGS and the knob variables
# as this row's shell holds them) and one PARAM line a node (the loaded
# module's srcversion, then name=value for each name; a parameter the module
# does not have reads UNREADABLE).  Called at the end of pf_start_gate (tag
# start, after any knob was written) and after a victim's rejoin (pf_remount
# and pf_boot_rejoin, tag after_<their tag>), and only when the variable is
# set: a row without it asks nothing and writes nothing.
# WHY: a switch handed to the prep as a module argument left no trace in a
# passing row.  lapq_rxk3's four rows with
# MXFS_EXTRA_MODARGS=excl_recheck_victim_key=1 could not be shown to have run
# with it: the name is in none of the 16 kept kernel logs and none of the 8
# consoles (the module prints nothing for an argument it accepts, and a
# recovery's exclusion recheck that passes prints nothing in either setting),
# so by their own READ the rows were invalid.
# A node that does not answer aborts the row (capture_require), as for every
# measurement a verdict rests on; so does a name that is not a parameter name.
pf_param_readback() {
    local tag=$1 n p names="" pids=()
    for p in ${PF_PARAM_READBACK:-}; do
        case $p in
            *[!a-z0-9_]*) echo "RESULT: ABORT label=$LABEL stage=param-readback (PF_PARAM_READBACK names '$p', which is no module parameter name) evidence=$OUT"; exit 2 ;;
        esac
        names="$names $p"
    done
    [ -n "$names" ] || return 0
    for n in $NODES; do
        rsx 15 "$n" "printf 'PARAM srcversion=%s' \"\$(cat /sys/module/mxfs/srcversion 2>/dev/null)\"; for p in$names; do printf ' %s=%s' \$p \"\$(cat /sys/module/mxfs/parameters/\$p 2>/dev/null || echo UNREADABLE)\"; done; echo" > "$OUT/params_${tag}_$n.txt" &
        pids+=($!)
    done
    wait "${pids[@]}"
    echo "MODARGS tag=$tag row=$ROW config=${MXFS_CONFIG:-?} MXFS_EXTRA_MODARGS=[${MXFS_EXTRA_MODARGS:-}] PF_KNOBS=[${PF_KNOBS:-}] PF_NODE_KNOBS=[${PF_NODE_KNOBS:-}] PF_FREEZE_KNOBS=[${PF_FREEZE_KNOBS:-}] at=$(date -u +%FT%TZ)" > "$OUT/params_$tag.txt"
    for n in $NODES; do
        capture_require "$OUT/params_${tag}_$n.txt" '^PARAM srcversion=[0-9A-F]+ ' "the module parameters of $n ($tag)"
        grep -a '^PARAM ' "$OUT/params_${tag}_$n.txt" | head -1 | sed "s/^PARAM /PARAM tag=$tag node=$n /" >> "$OUT/params_$tag.txt"
    done
    sed 's/^/  INFO params: /' "$OUT/params_$tag.txt"
}

# The gate every row starts at: 2 usable paths on 2 different bound NICs on
# every node, and the target holding each node's key on both paths.
pf_start_gate() {
    local n i pids=() stray
    # No load may be running when a row starts.  A chain stopped from
    # outside never touches its stop file, and its load keeps looping (it
    # counts errors and goes on) through the next prep — on a node whose
    # mount released cleanly it is not rebooted, resumes on the new mount,
    # adds its traffic to the next rows and holds the mount open: on
    # 4/net/mesh/mpath one ran 7.3M operations into the next lap and that
    # lap's first unmount answered busy.  Matched by its own command line
    # (tools/mxfs_pgrep.sh skips tasks in D state, so this cannot wedge).
    # A node restarted outside the rig's own prep (a Proxmox host, whose /src
    # is no fstab entry) comes back without /src, and everything a row runs
    # there lives on it: mount it first, as the rejoin does after a reboot.
    # Every node at once, each answer in a file of its own: one node after another this took ~4 s a node
    # (a 60 s-bounded ssh, the /src check, a 1 s settle), 128 s of path_answer_lost's 300 s at 32 nodes, which
    # the row then overran with its own work done in 181 s and every check passed (lapq_cng8,
    # board_20261119T043941Z-pool32-3479985841_path_answer_lost).  The verdicts below are the same, node by node.
    for n in $NODES; do
        ( rs 60 "$n" "mountpoint -q /src || { mkdir -p /src; timeout 40 mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }; p=\$(/src/mxfs/tools/mxfs_pgrep.sh '^python3 /src/mxfs/tests/mpath/pathload[.]py run '); [ -n \"\$p\" ] && kill \$p 2>/dev/null; sleep 1; echo STRAY killed=\$(echo \$p | wc -w) left=\$(/src/mxfs/tools/mxfs_pgrep.sh '^python3 /src/mxfs/tests/mpath/pathload[.]py run ' | wc -l)" 2>/dev/null | grep -a '^STRAY ' | tail -1 > "$OUT/stray_$n.txt" ) &
        pids+=($!)
    done
    wait "${pids[@]}"
    pids=()
    for n in $NODES; do
        stray=$(cat "$OUT/stray_$n.txt" 2>/dev/null)
        [ "${stray:-}" = "STRAY killed=0 left=0" ] || echo "  INFO $n: load left running by an earlier run: ${stray:-unread}"
        case "$stray" in
            *" left=0") ;;
            *) echo "RESULT: ABORT label=$LABEL stage=stray-load node=$n ${stray:-unread} evidence=$OUT"; exit 2 ;;
        esac
    done
    states start
    for n in $NODES; do
        ck "$n starts on 2 usable paths" "$(usable "$OUT/state_${n}_start.txt")" 2
        ck "$n's paths are bound to 2 different NICs (a session that is not bound reconnects over any route)" "$(grep -a '^PATH ' "$OUT/state_${n}_start.txt" | sed -n 's/.* nic=\([^ ]*\).*/\1/p' | grep -v '^unbound$' | sort -u | grep -c .)" 2
    done
    keys start
    ck "the target holds every node's key on both paths at the start ($(( 2 * N )) registrations)" "$(grep -c . "$OUT/keys_start.txt")" "$(( 2 * N ))"
    [ "$fails" = 0 ] || { finish FAIL "stage=start"; exit 1; }
    # Each node's kernel log is followed into a file on the node from here on.
    # Asking the journal for the row's window at the end took over a minute on
    # a node whose journal had grown, and the ring holds about a second of this
    # module's output under load.  A follower that cannot show its mark aborts
    # the row (kmsg_follow_start), here as in the subshell it ran in.
    # A failed row leaves its followed log on the node (tens of MB, in /run,
    # which is memory): four of them filled test1's /run and the next row's
    # follower could not start.  Each is copied into its row's evidence when
    # the row ends, so one older than half an hour is a duplicate.
    for n in $NODES; do ( rs 15 "$n" "find /run -maxdepth 1 -name 'mxfs_pf_kmsg.*' -mmin +30 -delete" >/dev/null 2>&1 ) & done; wait
    for n in $NODES; do
        ( kmsg_follow_start "$n" "$PFMARK" "$KFILE" ) > "$OUT/follow_$n.txt" 2>&1 &
        pids+=($!)
    done
    i=0
    for n in $NODES; do
        if ! wait "${pids[$i]}"; then
            cat "$OUT/follow_$n.txt"
            echo "RESULT: ABORT label=$LABEL stage=follow evidence=$OUT"; exit 2
        fi
        i=$((i + 1))
    done
    trap 'kmsg_keep; kmsg_stop' EXIT
    # PF_KNOBS="name=value ...": test-only module parameters written on every
    # node once its log is being followed, so the row runs a path that its
    # natural faults reach only rarely.  Each node's read-back goes to
    # $OUT/knobs.txt; a parameter a node does not have fails the row, since
    # a row that ran without its knob measured something else.
    if [ -n "${PF_KNOBS:-}" ]; then
        local kv
        for n in $NODES; do
            for kv in $PF_KNOBS; do
                echo "$n ${kv%%=*} want=${kv#*=} got=$(rs 15 "$n" "echo ${kv#*=} > /sys/module/mxfs/parameters/${kv%%=*} && cat /sys/module/mxfs/parameters/${kv%%=*}" 2>/dev/null | tr -d '\r\n')" >> "$OUT/knobs.txt"
            done
        done
        ck "every node took PF_KNOBS ($PF_KNOBS)" "$(awk '{w=$3; g=$4; sub(/^want=/,"",w); sub(/^got=/,"",g); if (w != g) bad++} END {print bad+0}' "$OUT/knobs.txt")" 0
        [ "$fails" = 0 ] || { finish FAIL "stage=knobs"; exit 1; }
    fi
    # PF_NODE_KNOBS="node:name=value ...": the same, written after PF_KNOBS on
    # the one node each entry names, so a row can give one node a setting the
    # others do not have (the elected replayer delaying its own fencing intent
    # while every other survivor parks after it certifies).  An entry naming a
    # node outside the row fails the row, as a missing parameter does.
    if [ -n "${PF_NODE_KNOBS:-}" ]; then
        local nkv nn nv
        for nkv in $PF_NODE_KNOBS; do
            nn=${nkv%%:*}; nv=${nkv#*:}
            case " $NODES " in
            *" $nn "*) echo "$nn ${nv%%=*} want=${nv#*=} got=$(rs 15 "$nn" "echo ${nv#*=} > /sys/module/mxfs/parameters/${nv%%=*} && cat /sys/module/mxfs/parameters/${nv%%=*}" 2>/dev/null | tr -d '\r\n')" >> "$OUT/knobs.txt" ;;
            *) echo "$nn ${nv%%=*} want=${nv#*=} got=not-a-node-of-this-row" >> "$OUT/knobs.txt" ;;
            esac
        done
        ck "every named node took PF_NODE_KNOBS ($PF_NODE_KNOBS)" "$(awk '{w=$3; g=$4; sub(/^want=/,"",w); sub(/^got=/,"",g); if (w != g) bad++} END {print bad+0}' "$OUT/knobs.txt")" 0
        [ "$fails" = 0 ] || { finish FAIL "stage=knobs"; exit 1; }
    fi
    # PF_PARAM_READBACK: what every node's module holds as the row starts
    [ -z "${PF_PARAM_READBACK:-}" ] || pf_param_readback start
}
PFMARK="PF-MARK-$ROW-$RUN"
KFILE=/run/mxfs_pf_kmsg.$RUN.$ROW
kmsg_stop() { local n; for n in $NODES; do ( rs 15 "$n" "kill \$(cat $KFILE.pid 2>/dev/null) 2>/dev/null; rm -f $KFILE.pid" >/dev/null 2>&1 ) & done; wait; pf_rejoin_release; }
# pf_rejoin_hold <node>: the rejoin service off on the row's fenced victim until the row ends.
# The fenced-victim rows (path_fenced_return, path_all_lost, path_late_fenced, path_queued_fence)
# grade the FENCED incarnation (its key gone from the target, no write it started after the fence
# acknowledged, a probe write refused) and then remount the victim themselves (pf_remount).  Every
# node also runs mxfs-rejoin (packaging/61-mxfs-rejoin.rules -> tools/mxfs_rejoin.sh), which mounts
# a NEW incarnation within seconds of the fence: on 0.90.138's Proxmox suite pve9-7 self-fenced at
# 96.1 s and a new incarnation (another node id) registered the host's key at 98.4 s and mounted at
# 102.7 s, so the rows counted that mount's registrations and acknowledged writes as the fenced
# node's (D-PATH-FENCED-ROWS-GRADE-THE-REJOIN-SERVICES-NEW-INCARNATION-AS-THE-FENCED-NODE).  The
# service's own switch, MXFS_REJOIN=0 in /etc/mxfs/rejoin.conf, gives these rows the victim they
# were written for; the file is put back by pf_rejoin_release, which kmsg_stop runs on every exit.
pf_rejoin_hold() {
    local n=$1
    rs 15 "$n" "mkdir -p /etc/mxfs && if [ -e /etc/mxfs/rejoin.conf.pfrow ] || [ -e /etc/mxfs/rejoin.conf.pfrow-absent ]; then :; elif [ -f /etc/mxfs/rejoin.conf ]; then cp -p /etc/mxfs/rejoin.conf /etc/mxfs/rejoin.conf.pfrow; else touch /etc/mxfs/rejoin.conf.pfrow-absent; fi && echo MXFS_REJOIN=0 >> /etc/mxfs/rejoin.conf && grep -c '^MXFS_REJOIN=0\$' /etc/mxfs/rejoin.conf" > "$OUT/rejoin_hold_$n.txt" 2>&1
    PF_REJOIN_HELD=$n
    ck "the rejoin service is off on $n for this row (MXFS_REJOIN=0 in /etc/mxfs/rejoin.conf)" \
        "$(grep -aqE '^[1-9][0-9]*$' "$OUT/rejoin_hold_$n.txt" && echo yes || echo no)" yes
}
# pf_rejoin_release: /etc/mxfs/rejoin.conf on the held node as it was before pf_rejoin_hold
pf_rejoin_release() {
    [ -n "${PF_REJOIN_HELD:-}" ] || return 0
    rs 15 "$PF_REJOIN_HELD" "if [ -e /etc/mxfs/rejoin.conf.pfrow-absent ]; then rm -f /etc/mxfs/rejoin.conf /etc/mxfs/rejoin.conf.pfrow-absent; elif [ -e /etc/mxfs/rejoin.conf.pfrow ]; then mv -f /etc/mxfs/rejoin.conf.pfrow /etc/mxfs/rejoin.conf; fi; echo REJOIN_RELEASED" > "$OUT/rejoin_release_$PF_REJOIN_HELD.txt" 2>&1
    grep -aq '^REJOIN_RELEASED$' "$OUT/rejoin_release_$PF_REJOIN_HELD.txt" \
        || echo "  WARN /etc/mxfs/rejoin.conf on $PF_REJOIN_HELD was not put back (see $OUT/rejoin_release_$PF_REJOIN_HELD.txt)"
    PF_REJOIN_HELD=""
}
# kmsg_keep: a failed row's followed kernel logs into its evidence, once,
# whichever exit the row takes.  Run by the EXIT trap as well as at the end:
# a row that failed at a stage (`finish FAIL "stage=rejoin"; exit 1`) used to
# leave without the copy, and the only kernel log of 4/ and 8/net/mesh/mpath
# path_all_lost failing on 0.90.129 (a post-seal ledger mutation and a whole-
# filesystem quarantine) stayed in /run on nodes the VM pool then shut off.
# A node whose copy did not arrive is named, never passed over.
# Every exit but a pass keeps them: pf_done clears this trap before a passing
# row's end, so the trap runs only for a row that did not pass.  An ABORT
# (capture_require's exit 2) counts no failure, and keying the copy on $fails
# kept nothing for a rejoin remount that hung in D state on 16/net/mesh/mpath
# path_all_lost; the power-down that followed destroyed the only copy
# (D-PATH-ROW-ABORT-KEEPS-NO-KERNEL-LOG-SO-A-HUNG-REJOIN-LEAVES-NO-EVIDENCE).
# PF_KEEP_ON_ABORT=0 keeps them only for a counted failure, as before: the
# same-build control.
kmsg_keep() {
    local n
    if [ "${PF_KEEP_ON_ABORT:-1}" = 0 ]; then [ "${fails:-0}" != 0 ] || return 0; fi
    [ -z "${kmsg_kept:-}" ] || return 0
    kmsg_kept=1
    for n in $NODES; do ( rs 90 "$n" "gzip -c $KFILE > $OUT/kmsg_${n}_fromnode.gz" >/dev/null 2>&1 ) & done; wait
    for n in $NODES; do
        [ -s "$OUT/kmsg_${n}_fromnode.gz" ] || echo "  WARN the kernel log of $n was not copied into $OUT (it may still be on the node: $KFILE)"
    done
    echo "  INFO each node's kernel log of this row is in $OUT/kmsg_<node>_fromnode.gz and kept on the node: $KFILE"
}

# The load on every node (or on the nodes named), and a trap that stops it and
# restores every link however the row ends.  pf_load_stop and pf_verify take
# the same optional list.  PF_VERIFY_ON names one node to read every manifest
# from (the first node reads that node's own).
pf_load_start() {
    local n warm=${PF_WARM_S:-20} on=${1:-$LOAD_NODES} pids=()
    for n in $on; do
        mkdir -p "$OUT/load_$n"
        # PATHLOAD_VERIFY=1: every churn file is checked against the inode its
        # create was handed before it is unlinked.  Without it a name whose
        # inode was freed under it is seen only if it is a row's last churn
        # file, which is how the one 8/net/mesh/mpath case was found.
        rs 20 "$n" "rm -f $STOP; PATHLOAD_VERIFY=1 nohup setsid python3 /src/mxfs/tests/mpath/pathload.py run $n $MNT $OUT/load_$n $STOP > $OUT/load_$n/run.out 2>&1 < /dev/null &" >/dev/null &
        pids+=($!)
    done
    wait "${pids[@]}"
    trap 'stop_loads "$NODES"; links_all_up; kmsg_keep; kmsg_stop' EXIT
    pids=()
    for n in $on; do ( clock_measure "$n" ) & pids+=($!); done
    wait "${pids[@]}"
    for n in $on; do
        [ -s "$OUT/clock_$n" ] || { echo "RESULT: ABORT label=$LABEL stage=clock node=$n (its clock could not be read, so no stall can be measured) evidence=$OUT"; exit 2; }
    done
    sleep "$warm"
    for n in $on; do
        # A load that has not created its ops.log yet (python not started, or its
        # first write not visible) is not one whose first operation is in flight:
        # the bare count read an absent file as an empty string, so the test said
        # 'integer expression expected' and the check 'no' for both
        # (D-4CAWMPATH-PATH-FAILOVER-THREE-NODES-COMPLETED-NO-OP-BEFORE-THE-FAULT).
        # 'absent' and 'no' now say which; the verdict is unchanged.
        if [ -e "$OUT/load_$n/ops.log" ]; then
            okn=$(grep -ac ' ok$' "$OUT/load_$n/ops.log" 2>/dev/null)
            okv=$([ "${okn:-0}" -gt 0 ] && echo yes || echo "no(ops_ok=${okn:-0})")
        else
            okv="absent(no ops.log after ${warm}s)"
        fi
        ck "$n's load is running before the first fault (completed operations > 0)" "$okv" yes
    done
    [ "$fails" = 0 ] || { finish FAIL "stage=load"; exit 1; }
}

# pf_window <tag> <T0 ms> <T1 ms> [<nodes>]: for each node, the longest stall
# overlapping the window (T1 the last completion before it, T2 the first
# after, from the load's own log), that operations kept completing, and that
# none returned an error.  Every value goes to $OUT/stalls.txt.
pf_window() {
    local tag=$1 T0=$2 T1=$3 n line off pids=()
    sleep 2     # the load pushes its log to the server twice a second
    for n in ${4:-$LOAD_NODES}; do
        : > "$OUT/clock_$n.recheck"     # empty unless this reading succeeds
        ( clock_measure "$n" "$OUT/clock_$n.recheck" >/dev/null ) & pids+=($!)
    done
    wait "${pids[@]}"
    for n in ${4:-$LOAD_NODES}; do
        clock_steady "$n" || { echo "RESULT: ABORT label=$LABEL stage=clock-step node=$n window=$tag (its operations cannot be placed against this window) evidence=$OUT"; exit 2; }
        off=$(clock_off "$n")
        line=$(python3 tests/mpath/pathload.py stall "$OUT/load_$n/ops.log" "$((T0 + off))" "$((T1 + off))")
        echo "  INFO $tag: $n $line clock_off_ms=$off"
        echo "$tag $n t0_ms=$T0 $line" >> "$OUT/stalls.txt"
        cklt "$tag: $n's longest stall, ms" "$(sed -n 's/.*max_ms=\([0-9]*\).*/\1/p' <<<"$line")" "${PF_BOUND_MS:-$BOUND_MS}"
        # A stall past the release stall limit is a stability finding even where the row's own
        # bound lets it pass: keep every node's kernel log for it (see the end of the row).
        if [ "$(sed -n 's/.*max_ms=\([0-9]*\).*/\1/p' <<<"$line")" -gt "$STALL_LIMIT_MS" ] 2>/dev/null; then
            over_limit="${over_limit}${over_limit:+ }$tag:$n"
            echo "  INFO $tag: $n's longest stall is over the release stall limit (${STALL_LIMIT_MS} ms): every node's kernel log of this row is kept"
        fi
        ck "$tag: $n's load kept completing operations through the window" "$([ "$(sed -n 's/.*completed_in_window=\([0-9]*\).*/\1/p' <<<"$line")" -gt 0 ] && echo yes || echo no)" yes
        ck "$tag: no operation on $n returned an error" "$(sed -n 's/.*errors_in_window=\([0-9]*\).*/\1/p' <<<"$line")" 0
    done
}
stall_of() { awk -v t="$1" -v n="$2" '$1 == t && $2 == n' "$OUT/stalls.txt" 2>/dev/null | sed -n 's/.*max_ms=\([0-9]*\).*/\1/p' | tail -1; }

# pf_carried <node> <tag> <kept net> <down net>: between the _mid and _end
# states of a window, the kept path completed writes and the removed one none.
pf_carried() {
    local n=$1 tag=$2 pk pd w0 w1 d0 d1
    pk=$(portal_of "$3"); pd=$(portal_of "$4")
    w0=$(pfield "$OUT/state_${n}_${tag}_mid.txt" "$pk" writes); w1=$(pfield "$OUT/state_${n}_${tag}_end.txt" "$pk" writes)
    d0=$(pfield "$OUT/state_${n}_${tag}_mid.txt" "$pd" writes); d1=$(pfield "$OUT/state_${n}_${tag}_end.txt" "$pd" writes)
    ck "$tag: $n's path on $4 is not usable (dm=$(pfield "$OUT/state_${n}_${tag}_end.txt" "$pd" dm) chk=$(pfield "$OUT/state_${n}_${tag}_end.txt" "$pd" chk))" "$(usable "$OUT/state_${n}_${tag}_end.txt")" 1
    ck "$tag: $n's path left standing ($3) completed writes in the second half of the window (${w0:-?} -> ${w1:-?})" "$([ "${w1:-0}" -gt "${w0:-0}" ] && echo yes || echo no)" yes
    ck "$tag: $n's path taken away ($4) completed none (${d0:-?} -> ${d1:-?})" "$([ -n "$d0" ] && [ "${d1:-x}" = "$d0" ] && echo yes || echo no)" yes
}

# A load that was told to stop and did not report has an operation that never
# returned.  What it is blocked on exists only on that node and only until the
# next row reforms the cluster: path_fenced_return on 2/net/mesh/mpath left a
# write hung for 133 s, the node was rebooted by the row after it, and nothing
# of the hang was kept.  So, at the moment it is noticed: the load's own kernel
# stack, every task in uninterruptible sleep with its stack, and the tail of
# the node's followed kernel log, into the row's evidence.
pf_stuck_capture() {  # <node>
    local n=$1
    rs 40 "$n" "
        p=\$(cat $OUT/load_$n/pid 2>/dev/null)
        echo \"== load pid=\$p state=\$(cut -d' ' -f3 /proc/\$p/stat 2>/dev/null) at \$(date -u +%FT%TZ)\"
        cat /proc/\$p/stack 2>/dev/null
        for d in /proc/[0-9]*; do
            [ \"\$(cut -d' ' -f3 \$d/stat 2>/dev/null)\" = D ] || continue
            echo \"== \$d comm=\$(cat \$d/comm 2>/dev/null) state=D\"; cat \$d/stack 2>/dev/null
        done
    " > "$OUT/stuck_stacks_$n.txt" 2>&1
    rs 60 "$n" "tail -n 60000 $KFILE 2>/dev/null" > "$OUT/stuck_kmsg_$n.txt" 2>/dev/null
    echo "  INFO $n: its load did not report; kernel stacks in $OUT/stuck_stacks_$n.txt, the last 60000 lines of its kernel log in $OUT/stuck_kmsg_$n.txt"
}

# Stop the load; what every node says about its own run.
pf_load_stop() {
    local n i pl on=${1:-$LOAD_NODES}
    stop_loads "$on"
    for n in $on; do
        i=0; while [ $i -lt 45 ] && ! grep -aq '^PATHLOAD ' "$OUT/load_$n/run.out" 2>/dev/null; do sleep 1; i=$((i + 1)); done
        pl=$(grep -a '^PATHLOAD ' "$OUT/load_$n/run.out" 2>/dev/null | tail -1)
        echo "  INFO $n: ${pl:-no PATHLOAD line} $(grep -av '^PATHLOAD ' "$OUT/load_$n/run.out" 2>/dev/null | tail -2 | tr '\n' ' ' | cut -c1-200)"
        [ -n "$pl" ] || pf_stuck_capture "$n"
        ck "$n's load ended by itself and reported" "$([ -n "$pl" ] && echo yes || echo no)" yes
        ck "$n: no operation returned an error in the whole run" "$(sed -n 's/.* err=\([0-9]*\).*/\1/p' <<<"$pl")" 0
        ck "$n: the mutual-exclusion witness saw no double grant" "$(sed -n 's/.*double_grant=\([0-9]*\).*/\1/p' <<<"$pl")" 0
        ck "$n: every churn file still named the inode its create was handed (verify_fail, $OUT/load_$n/verify.log)" "$(sed -n 's/.*verify_fail=\([0-9]*\).*/\1/p' <<<"$pl")" 0
    done
}

# Every acknowledged file, read from another node: each node's manifest by
# the node before it in the list (or all of them by PF_VERIFY_ON), every read
# at once.
pf_verify() {
    local n i prev vl f on=${1:-$LOAD_NODES} pids=() readers=() nf vt
    set -- $on
    prev=${PF_VERIFY_ON:-${!#}}
    for n in $on; do
        [ "$prev" != "$n" ] || [ -z "${PF_VERIFY_ON:-}" ] || prev=$W
        # The bound follows the manifest: a node whose peer is down runs the
        # load several times faster (43209 files in one row against the usual
        # 1000-5000), and reading a file another node wrote costs a lock round
        # trip, measured 330-690 files/s with these 16 readers.  60 s plus the
        # files at 200/s.
        nf=$(grep -ac . "$OUT/load_$n/manifest" 2>/dev/null)
        vt=$(( 60 + ${nf:-0} / 200 ))
        rsx "$vt" "$prev" "python3 /src/mxfs/tests/mpath/pathload.py verify $OUT/load_$n/manifest" > "$OUT/verify_${n}_on_$prev.txt" &
        pids+=($!); readers+=("$prev")
        # One reader for every node's files (PF_VERIFY_ON) is one ssh login
        # per node to the same host, all at once.  sshd stops accepting past
        # ten unauthenticated connections (MaxStartups 10:30:100): at 16 nodes
        # it dropped one ("Connection closed by ... port 22", sshd: "exited
        # MaxStartups throttling ... 1 connections dropped") and three rows
        # of a 16/disk/caw/mpath board ended ABORT at this read-back with
        # every file they had read verified.  Eight at a time.
        if [ -n "${PF_VERIFY_ON:-}" ] && [ $(( ${#pids[@]} % 8 )) -eq 0 ]; then
            wait "${pids[@]}"
        fi
        [ -n "${PF_VERIFY_ON:-}" ] || prev=$n
    done
    wait "${pids[@]}"
    i=0
    for n in $on; do
        prev=${readers[$i]}; i=$((i + 1))
        capture_require "$OUT/verify_${n}_on_$prev.txt" '^VERIFY files=[0-9]+ ' "the read-back of $n's files on $prev"
        vl=$(grep -a '^VERIFY ' "$OUT/verify_${n}_on_$prev.txt" | tail -1)
        echo "  INFO $n's files read on $prev: $vl"
        f=$(sed -n 's/.*files=\([0-9]*\).*/\1/p' <<<"$vl"); acked=$((acked + f))
        ck "$n acknowledged files (> 0) and $prev reads every one with its checksum" "$([ "${f:-0}" -gt 0 ] && echo "$vl" | grep -q " ok=$f bad=0 missing=0" && echo yes || echo no)" yes
    done
}

# Nobody left, nothing broke (PF_LEAVES=1: the row itself unmounts a node, so
# an orderly departure and the smaller membership it leaves are not faults):
# each node's kernel log since the row's mark (the follower pf_start_gate
# started), its paths, and the target's keys.
pf_health() {
    local n pids=()
    for n in $NODES; do
        rsx 60 "$n" "sed -n '/$PFMARK/,\$p' $KFILE 2>/dev/null | grep -aE 'shutting down filesystem|Shutting down filesystem|Corruption of in-memory|P-WITHDRAW|P-SESSION-POISON|declaring dead|is no longer responding|did not reconnect within|has left the cluster|BUG:|Oops|blocked for more than|soft lockup|MXFS-MEMBERSHIP' | cut -c1-240; echo JOURNAL_READ" > "$OUT/kern_$n.txt" &
        pids+=($!)
    done
    wait "${pids[@]}"
    states end
    for n in $NODES; do
        capture_require "$OUT/kern_$n.txt" '^JOURNAL_READ$' "the kernel log of $n"
        if [ "$n" = "${PF_STOPS:-}" ]; then
            echo "  INFO $n is the node this row stops: its kernel log is judged by the row, not here"
        else
            ck "$n logged no shutdown, withdrawal, ${PF_DEATH:+unexpected }death declaration, BUG, oops or hung task" "$(grep -avE "MXFS-MEMBERSHIP|^JOURNAL_READ\$${PF_LEAVES:+|has left the cluster}${PF_DEATH:+|has left the cluster|declaring dead|is no longer responding|did not reconnect within}" "$OUT/kern_$n.txt" | grep -c .)" 0
        fi
        [ -n "${PF_LEAVES:-}${PF_DEATH:-}" ] || ck "$n saw no membership below $N" "$(grep -a 'MXFS-MEMBERSHIP' "$OUT/kern_$n.txt" | grep -aoE 'active_count=[0-9]+' | cut -d= -f2 | awk -v n="$N" '$1 < n' | grep -c .)" 0
        ck "$n ends on 2 usable paths" "$(usable "$OUT/state_${n}_end.txt")" 2
    done
    kmsg_stop
    keys end
    [ -n "${PF_NO_KEYCMP:-}" ] || ck "the target holds the same reservation keys at the end as at the start" "$(cmp -s "$OUT/keys_start.txt" "$OUT/keys_end.txt" && echo same || echo "differ($(grep -c . "$OUT/keys_end.txt"))")" same
}

# ---- rows in which a node is fenced (F5, F6, F7) ----
# pf_wait_keys <count> <bound_s> <tag> [<node>] -> seconds until the target
# holds exactly <count> registrations, or 999.  A fence removes the victim's
# key from every path at once, so the count is what says it happened.  The
# target is asked through <node> (default the first node); a row whose first
# node is the one frozen must name a survivor, or every sample reads empty.
pf_wait_keys() {
    local want=$1 b=$2 tag=$3 on=${4:-} s=$SECONDS
    while [ $((SECONDS - s)) -lt "$b" ]; do
        keys "$tag" "$on"
        [ "$(grep -c . "$OUT/keys_$tag.txt")" = "$want" ] && { echo $((SECONDS - s)); return 0; }
        sleep 3
    done
    echo 999
}
# pf_wait_distinct_keys <count> <bound_s> <tag> [<node>] -> seconds until the
# target holds registrations of exactly <count> distinct keys, or 999.  For a row
# that fences a node while the survivors have lost a path: each survivor's
# abandoned-write fence (mp_abandoned_fence, P-MPF-ROUND verdict=COLLAPSED)
# preempts its own key off every nexus but the one that proved it, so a survivor
# holds one registration or two depending on whether a write was in flight on the
# lost path, and the total says nothing.  Every node registers one key of its
# own, so the distinct keys falling from N to N - 1 is the victim's key leaving.
pf_wait_distinct_keys() {
    local want=$1 b=$2 tag=$3 on=${4:-} s=$SECONDS
    while [ $((SECONDS - s)) -lt "$b" ]; do
        keys "$tag" "$on"
        [ "$(sort -u "$OUT/keys_$tag.txt" | grep -c .)" = "$want" ] && { echo $((SECONDS - s)); return 0; }
        sleep 3
    done
    echo 999
}
# pf_keys_hold <count> <seconds> <tag>: the count stays there, sampled every 5 s
pf_keys_hold() {
    local want=$1 dur=$2 tag=$3 s=$SECONDS i=0 bad=0 c
    while [ $((SECONDS - s)) -lt "$dur" ]; do
        keys "${tag}_$i"; c=$(grep -c . "$OUT/keys_${tag}_$i.txt")
        [ "$c" = "$want" ] || { bad=$((bad + 1)); echo "  INFO $tag sample $i: $c registrations, want $want"; }
        i=$((i + 1)); sleep 5
    done
    ck "$tag: the target held exactly $want registrations at every one of $i samples over ${dur}s" "$bad" 0
}
# pf_resumed <since_ms> <bound_s> <nodes> -> seconds until every one of those
# nodes' loads completed an operation that ended after <since_ms>, or 999
pf_resumed() {
    local since=$1 b=$2 s=$SECONDS n ok
    while [ $((SECONDS - s)) -lt "$b" ]; do
        ok=1
        for n in $3; do
            [ "$(tail -c 4096 "$OUT/load_$n/ops.log" 2>/dev/null | tr -d '\000' | awk -v t="$((since + $(clock_off "$n")))" 'NF >= 4 && $4 == "ok" && $2 ~ /^[0-9]+$/ && $2 > t {f = 1} END {print f + 0}')" = 1 ] || ok=0
        done
        [ "$ok" = 1 ] && { echo $((SECONDS - s)); return 0; }
        sleep 2
    done
    echo 999
}
# pf_last_op_ms <node>: the end time of the last operation in that node's log,
# on this host's clock
pf_last_op_ms() {
    tr -d '\000' < "$OUT/load_$1/ops.log" 2>/dev/null | awk -v off="$(clock_off "$1")" 'NF >= 4 && $2 ~ /^[0-9]+$/ {t = $2} END {print (t ? t - off : 0)}'
}
# pf_acked_after <node> <ms>: fsynced writes of that node's load that STARTED
# after <ms> (on this host's clock) and were acknowledged
pf_acked_after() {
    tr -d '\000' < "$OUT/load_$1/ops.log" 2>/dev/null | awk -v t="$(($2 + $(clock_off "$1")))" 'NF >= 4 && $3 == "write" && $4 == "ok" && $1 ~ /^[0-9]+$/ && $1 >= t' | grep -c .
}
# pf_victim_stopped <tag> <since_ms>: the fenced node stopped by itself and
# nothing it wrote afterwards was acknowledged
pf_victim_stopped() {
    local tag=$1 since=$2 i=0
    rsx 30 "$V" "sed -n '/$PFMARK/,\$p' $KFILE 2>/dev/null | grep -aE 'P290-AUTH-CLOSED|P131-SELF-FENCE|hutting down filesystem|P-WITHDRAW|P277' | cut -c1-220 | tail -40; echo RESERVATION_CONFLICTS=\$(sed -n '/$PFMARK/,\$p' $KFILE 2>/dev/null | grep -ac 'reservation conflict'); echo STOP_READ" > "$OUT/stopped_${V}_$tag.txt"
    capture_require "$OUT/stopped_${V}_$tag.txt" '^STOP_READ$' "the kernel log of $V ($tag)"
    ck "$tag: $V stopped by itself (authority closed, self-fence or shutdown in its kernel log)" "$([ "$(grep -acE 'P290-AUTH-CLOSED|P131-SELF-FENCE|hutting down filesystem|P-WITHDRAW' "$OUT/stopped_${V}_$tag.txt")" -gt 0 ] && echo yes || echo no)" yes
    ck "$tag: no fsynced write that $V started after it was fenced was acknowledged" "$(pf_acked_after "$V" "$since")" 0
    rsx 30 "$V" "timeout 15 sh -c 'echo x > $MNT/pathload/$V/after_fence_$RUN && sync $MNT/pathload/$V/after_fence_$RUN'; echo PROBE_RC=\$?" > "$OUT/probe_${V}_$tag.txt"
    capture_require "$OUT/probe_${V}_$tag.txt" '^PROBE_RC=[0-9]+$' "a write on $V after its fence ($tag)"
    ck "$tag: a write on $V is refused, and returns (it does not hang)" "$(grep -a '^PROBE_RC=' "$OUT/probe_${V}_$tag.txt" | grep -vc 'PROBE_RC=0$')" 1
    # its load ends when told; the operations it could not do are the point
    stop_loads "$V"
    while [ $i -lt 45 ] && ! grep -aq '^PATHLOAD ' "$OUT/load_$V/run.out" 2>/dev/null; do sleep 1; i=$((i + 1)); done
    ck "$tag: $V's load ended when told (no operation of it is hung)" "$(grep -ac '^PATHLOAD ' "$OUT/load_$V/run.out" 2>/dev/null)" 1
    mv "$OUT/load_$V/run.out" "$OUT/load_$V/run_fenced.out" 2>/dev/null
}
# pf_remount <node> <tag>: leave and join again, both bounded
pf_remount() {
    local n=$1 tag=$2
    measure "$n" 100 "$OUT/remount_${n}_$tag.txt" '^REMOUNT umount_rc=[0-9]+ mount_rc=[0-9]+ ms=[0-9]+ mounted=[01]$' "the remount of $n ($tag)" \
        "s=\$(date +%s%3N); timeout 40 umount $MNT; u=\$?; timeout 45 mount -t mxfs $MOPT $DEV $MNT; m=\$?; e=\$(date +%s%3N); grep -q ' $MNT mxfs ' /proc/mounts && k=1 || k=0; echo REMOUNT umount_rc=\$u mount_rc=\$m ms=\$((e-s)) mounted=\$k"
    echo "  INFO $tag: $n $(grep -a '^REMOUNT ' "$OUT/remount_${n}_$tag.txt" | head -1)"
    ck "$tag: $n unmounted and mounted again (rc 0, 0)" "$(grep -a '^REMOUNT ' "$OUT/remount_${n}_$tag.txt" | head -1 | sed 's/ ms=[0-9]*//')" "REMOUNT umount_rc=0 mount_rc=0 mounted=1"
    # PF_PARAM_READBACK: what every node's module holds once the node is back
    [ -z "${PF_PARAM_READBACK:-}" ] || pf_param_readback "after_$tag"
}
# pf_rejoin_modargs <insmod|modprobe>: the arguments a rejoin loads the module
# with, the ones tests/setup/prep_node.sh loaded it with on every other node:
# the configuration's transport, target_cache_protected=1, log_repeat_limit=0,
# dyndbg=+p, the lane's MXFS_EXTRA_MODARGS, then the retirement contract run.sh
# hands the prep (MXFS_RETIRE_CONTRACT verbatim when it is set, even empty;
# the rig's declaration otherwise), in that order, since a later argument
# overrides an earlier one.  A rejoin that loaded mxfs_rig_modargs alone ran
# the victim on the default death window (dead_timeout_ms=0, 34 s) while every
# other node of a lane with MXFS_EXTRA_MODARGS=dead_timeout_ms=12000 ran 12 s,
# and run.sh's marker carried that mixed cluster into every later row
# (D-PATH-ROW-REJOIN-DROPS-THE-LANES-MODARGS-SO-A-LANE-RUNS-MIXED-WINDOWS).
# PF_REJOIN_PREP_ARGS=0 loads what the rejoin loaded before, for the control:
# dyndbg=+p and mxfs_rig_modargs to insmod, nothing to modprobe.
pf_rejoin_modargs() {
    local rig ft c
    rig=$(mxfs_rig_modargs) || return 1
    if [ "${PF_REJOIN_PREP_ARGS:-1}" = 0 ]; then
        [ "$1" = insmod ] && printf '%s\n' "dyndbg=+p $rig" || printf '\n'
        return 0
    fi
    case " $rig " in *" force_transport=0 "*) ft=0 ;; *) ft=1 ;; esac
    if [ "${MXFS_RETIRE_CONTRACT+set}" = set ]; then c=$MXFS_RETIRE_CONTRACT; else c=$(mxfs_rig_retirement_contract); fi
    printf '%s\n' "force_transport=$ft target_cache_protected=1 log_repeat_limit=0 dyndbg=+p${MXFS_EXTRA_MODARGS:+ $MXFS_EXTRA_MODARGS}${c:+ 'target_retire_contract=\"$c\"'}"
}
# pf_boot_rejoin <node> <tag> [<mount bound s>]: start a killed node and bring
# it back into the cluster: it logs in on its paths by itself (node.startup
# automatic), then the module the prep left on it is loaded, with the prep's
# arguments (pf_rejoin_modargs), and the filesystem mounted.  The mount is
# bounded at 60 s unless the row derives another bound (a mount into a cluster
# with no live member runs the total-outage scans first).  A node's boot can
# load the mxfs package installed on it before the rejoin runs; that module
# is another build (on 2026-11-09 it spoke cluster protocol 22 to a volume of
# 23, and the C7 gate refused the mount in 25 ms), so when it is not the prep's
# file it is unloaded first and the REJOIN_UNLOADED line says so.
pf_boot_rejoin() {
    local n=$1 tag=$2 mt=${3:-60} i=0 up=0 args margs
    args=$(pf_rejoin_modargs insmod) && margs=$(pf_rejoin_modargs modprobe) \
        || { why="no module arguments for ${MXFS_CONFIG:-?}"; finish FAIL "stage=rejoin"; exit 1; }
    timeout 60 $VIRSH start "$n" >/dev/null 2>&1
    while [ $i -lt 180 ]; do
        [ "$(rs 8 "$n" "test -e /run/nologin || echo SSH_UP" | tail -1)" = SSH_UP ] && { up=1; break; }
        sleep 4; i=$((i + 4))
    done
    ck "$tag: $n booted and answers (within 180 s)" "$up" 1
    [ "$up" = 1 ] || return 1
    measure "$n" $((mt + 140)) "$OUT/rejoin_${n}_$tag.txt" '^REJOIN dev=[01] insmod_rc=[0-9]+ mount_rc=[0-9]+ ms=[0-9]+ mounted=[01]$' "the rejoin of $n ($tag)" \
        "mountpoint -q /src || { mkdir -p /src; mount -t nfs 192.168.120.1:/src /src -o rw,vers=4.1,hard,timeo=600,retrans=2,tcp; }
         j=0; while [ \$j -lt 90 ] && ! [ -e $DEV ]; do multipath >/dev/null 2>&1; sleep 3; j=\$((j+3)); done
         [ -e $DEV ] && d=1 || d=0
         j=0; while [ \$j -lt 40 ] && [ \"\$(multipathd show paths format '%t %T' 2>/dev/null | grep -c 'active ready')\" -lt 2 ]; do sleep 2; j=\$((j+2)); done
         p=/root/mxfs.ko.prep; b=\$(cat /sys/module/mxfs/srcversion 2>/dev/null)
         if [ -e \$p ] && [ -n \"\$b\" ] && [ \"\$b\" != \"\$(modinfo -F srcversion \$p 2>/dev/null)\" ]; then rmmod mxfs; echo REJOIN_UNLOADED boot_srcversion=\$b rmmod_rc=\$?; fi
         modprobe libcrc32c 2>/dev/null; i=0; if ! lsmod | grep -q '^mxfs '; then if [ -e /root/mxfs.ko.prep ]; then insmod /root/mxfs.ko.prep $args; else modprobe mxfs $margs; fi; i=\$?; fi
         s=\$(date +%s%3N); timeout $mt mount -t mxfs $MOPT $DEV $MNT; m=\$?; e=\$(date +%s%3N)
         grep -q ' $MNT mxfs ' /proc/mounts && k=1 || k=0
         echo REJOIN dev=\$d insmod_rc=\$i mount_rc=\$m ms=\$((e-s)) mounted=\$k"
    echo "  INFO $tag: $n $(grep -a '^REJOIN ' "$OUT/rejoin_${n}_$tag.txt" | head -1)"
    ck "$tag: $n rejoined (map present, module loaded, mount rc 0)" "$(grep -a '^REJOIN ' "$OUT/rejoin_${n}_$tag.txt" | head -1 | sed 's/ ms=[0-9]*//')" "REJOIN dev=1 insmod_rc=0 mount_rc=0 mounted=1"
    # PF_PARAM_READBACK: what every node's module holds once the node is back
    # (this rejoin loaded it again on $n); before the follower, whose status
    # this function returns
    [ -z "${PF_PARAM_READBACK:-}" ] || pf_param_readback "after_$tag"
    ( kmsg_follow_start "$n" "$PFMARK" "$KFILE" ) > "$OUT/follow_${n}_$tag.txt" 2>&1
}

# pf_done <measured>: the RESULT line and the exit status
pf_done() {
    trap - EXIT
    local n c m="$1 acked=$acked elapsed=$(( $(date +%s) - T_START ))s fails=$fails"
    # disk/caw: how often a lock wait found its registration gone and
    # registered again, and how often a handed-over grant was refused under a
    # local clear (the event that takes the registration away).  Counted here
    # because the followed log is removed when the row passes.
    case "${MXFS_CONFIG:-}" in */disk/caw/*)
        for n in $NODES; do
            c=$(rs 20 "$n" "grep -ac 'P-WAIT-REG-LOST' $KFILE; grep -ac 'P250-LREQ-CLR-REFUSE.*arm=adopt' $KFILE" 2>/dev/null | grep -aE '^[0-9]+$' | tr '\n' ' ')
            echo "  INFO $n: lock waits that registered again, adoptions refused under a local clear (rate-limited line): ${c:-unread}"
        done ;;
    esac
    # A lookup whose entry named an inode a peer had freed since: how often it
    # read the parent again, and how often a lookup ended unresolved (ESTALE
    # to the caller).  Any configuration; the same reason to count it here.
    for n in $NODES; do
        c=$(rs 20 "$n" "grep -ac 'P201-RELOOKUP' $KFILE; grep -ac 'P201-TYPEFLIP-UNRESOLVED-FAIL' $KFILE; grep -ac 'P95B-TYPEFLIP-WAIT' $KFILE" 2>/dev/null | grep -aE '^[0-9]+$' | tr '\n' ' ')
        echo "  INFO $n: lookups that read the parent again, lookups left unresolved, type changes waited out: ${c:-unread}"
    done
    # The followed kernel log stays on each node when the row failed (it is the
    # only copy: the journal rotates within minutes under this load) and is
    # removed when it passed, since /run is memory.
    if [ "$fails" = 0 ]; then
        # PF_KEEP_KMSG=1: a passing row's logs are copied into its evidence
        # first (2-4 MB a node, compressed).  A wrong directory entry found by
        # the cold audit at the end of a lap was written rows earlier, in a row
        # that had passed and whose logs were gone (8/net/mesh/mpath, the
        # entry of a file left by the row before the one that tripped on it).
        # A passing row with a stall over the release stall limit keeps them too: lapq_spm6 lap 15
        # (16/disk/caw/mpath path_fence_degraded) passed its 120 s bound with one operation at
        # 33331 ms, the board failed it on the 30 s limit, and the logs that could say what it
        # waited for had been deleted here.
        if [ -n "${PF_KEEP_KMSG:-}" ] || [ -n "${over_limit:-}" ]; then
            for n in $NODES; do ( rs 90 "$n" "gzip -c $KFILE > $OUT/kmsg_${n}_fromnode.gz" >/dev/null 2>&1 ) & done; wait
            echo "  INFO each node's kernel log of this row is in $OUT/kmsg_<node>_fromnode.gz (${PF_KEEP_KMSG:+PF_KEEP_KMSG}${over_limit:+ over the stall limit: $over_limit})"
        fi
        for n in $NODES; do ( rs 15 "$n" "rm -f $KFILE" >/dev/null 2>&1 ) & done; wait
        finish PASS "$m"; exit 0
    fi
    # A failed row's log is copied into its evidence as well: /run is memory,
    # and the rows that follow reboot their victims.  Two failed rows on
    # 0.90.52 (a node's filesystem shut down in path_failover on
    # 4/net/mesh/mpath, a 72 s stall on 2/net/mesh/mpath) lost the only copy
    # to the reboot of the next row's victim before anyone read it.
    kmsg_keep
    finish FAIL "$m"
    exit 1
}
