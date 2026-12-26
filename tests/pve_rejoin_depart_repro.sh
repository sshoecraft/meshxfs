#!/bin/bash
# tests/pve_rejoin_depart_repro.sh <host-name> <host-name>
#
# For D-PHYSICAL-PAIR-HOST-LOST-SECONDS-INTO-A-CLEAN-MXFS-UNMOUNT: the incident's own command, on a
# nested MXFS-on-DRBD Proxmox pair (VMs on clyde, which may be lost and are seen from outside), with
# each host's kernel console sent to clyde as it prints.  On the physical pair pve1 stopped answering
# ping, ARP and ssh about 6 s after its clean unmount began, one second after pve2's rejoin had made
# the pair whole again, while pve1 still served that rejoin and held the ~25,000 files its survivor
# workload had created during pve2's departure; nothing of its last seconds was kept.  The command
# that ran then (/mxfs/evidence/pve_depart_wall_hrx2.console): tests/pve_depart_wall.sh with
# KNOB=handoff_rx_worker ARMS="0 1" LAPS=4 ALTERNATE=1 WORKLOAD=1, first departure participant 0.
# With ALTERNATE=1 every departure after the first is that shape: the host that just served its
# peer's rejoin, holding its own workload's grants, stopped as soon as the pair is whole.
#
# Steps: both hosts answer ssh; this working tree installed on both (FROM_TREE=1 REFORMAT=1
# scripts/pve_pair_update.sh: unmount, install, an empty filesystem, the new module, both mounted
# again: the incident's lost departure did not depend on what the volume held before the run, and a
# nested pair's volume can be weeks and many builds old) and its version and srcversion read back;
# the pair whole (mounted, Primary/Primary, Connected, UpToDate); netconsole on both
# (tools/pve_netconsole.sh start, console log level 5, an oops or a panic turns it verbose), sent to
# the address clyde itself reaches the pair from (the tool's default is the physical pair's LAN
# address and NIC; a nested host's frames to that NIC's MAC never reach clyde over the guests'
# bridge), and each host's own announcement line looked for in its log (nc_carry=, recorded: a lap
# whose netconsole carries nothing still reproduces and captures, with less of the last seconds);
# the command above with PVE_PAIR set to this pair; then each host must answer ssh within LOST_S
# (ping is recorded, not taken as alive: a kernel can answer ping with every task stuck), and one
# that does not is captured from the host side (tools/vm_lost_capture.sh: state, every vCPU's
# registers, the screen, the guest's memory) and left as it is; netconsole stopped where it can be.
# Prints HLR lines per step and
#   HLR_LAP pair= names= version= srcversions= departures= dw_rc= dw_result= lost=<none|names>
#           nc_lines=<per host> verdict=<REPRODUCED|NOT-REPRODUCED|FAILED-OTHER|INVALID> evidence= <utc>
# REPRODUCED: a host stopped answering after a departure (the record's failure), or answers again on
# a boot id other than the one it had before the command (the PVE softdog resets a hung kernel within
# seconds, a self-fence restarts its host: its previous boot's last 400 kernel lines are kept as
# prevboot_<name>.txt, beside what netconsole carried); NOT-REPRODUCED: every
# departure ran and both hosts answer (tests/pve_depart_wall.sh RESULT: PASS); FAILED-OTHER: the
# command failed with both hosts answering (its own FAIL line says which check: a departure past
# its budget, a takeover fault, a lock request given up): a failure to read, not this record's;
# INVALID: the setup did not take (a host not up, the install, the pair not whole, netconsole not
# armed), it says which.
# Evidence: /mxfs/evidence/pve_rejoin_depart/<stamp>_<name>_<name>/ (deploy.log, depart_wall.console,
# netconsole_<host>.log, lost_<domain>_*/).
# Exit: 0 NOT-REPRODUCED; 1 REPRODUCED; 3 FAILED-OTHER; 4 INVALID; 2 usage.
#
# Env: LAPS (default 4, as the incident's run), LOST_S (default 60: a live host answers ssh in
# well under a second; the incident's host never answered again), DEPLOY_S (default 1530:
# pve_pair_update.sh's own INSTALL_BUDGET 900 + the units' stop 2 x 30 s (an idle unit's unmount,
# 0.7-5 s in the depart-wall's laps) + the reformat's DRBD up and connect 120 s, mkfs 60 s and
# down 30 s + the module swap 2 x 10 s + its MOUNT_BUDGET 300 s), DW_S (default 6600: each of the
# 2 x LAPS departures at most the depart-wall's own bounds, the unmount's 170 s + 60 s + the
# survivor wait 120 s + the workload stop and two log pulls ~140 s + the rejoin's 300 s = 790 s,
# x 8 = 6320 s, plus its start checks).
# Bound for a lap queue line (derived): the host-safety preflight 240 s (its own power-up wait,
# BOOT_S) + 60 s of ssh checks + DEPLOY_S 1530 + the whole check and boot ids 60 s + netconsole
# start, status and carriage check 125 s + DW_S 6600 + the lost check 2 x LOST_S 120 + two captures
# 2 x 420 s (each virsh call 30 s, the memory dump 300 s) or two previous-boot reads 2 x 60 s +
# netconsole stop 60 s = 9635 s.
set -u
N0=${1:-}
N1=${2:-}
[ -n "$N0" ] && [ -n "$N1" ] || { echo "HLR_FAIL usage: $0 <host-name> <host-name>"; exit 2; }
cd "$(dirname "$0")/.." || exit 2
LAPS=${LAPS:-4}
LOST_S=${LOST_S:-60}
DEPLOY_S=${DEPLOY_S:-1530}
DW_S=${DW_S:-6600}
stamp=$(date -u +%Y%m%dT%H%M%SZ)
EV="/mxfs/evidence/pve_rejoin_depart/${stamp}_${N0}_${N1}"
mkdir -p "$EV" || { echo "HLR_FAIL cannot make $EV"; exit 2; }
on() { timeout "$1" tools/mxfs_sshpass.sh "$2" "$3" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$'; return "${PIPESTATUS[0]}"; }
say() { echo "[$(date -u +%T)] $*" | tee -a "$EV/summary.txt"; }
lap() { say "HLR_LAP pair=${PAIR:--} names=$N0,$N1 version=${ver:--} srcversions=${svs:--} departures=${deps:--} dw_rc=${dw_rc:--} dw_result=${dw_res:--} lost=${lost:--} nc_carry=${ncc:--} nc_lines=${ncl:--} verdict=$1 ${2:-} evidence=$EV $(date -u +%FT%TZ)"; }

# an IPv4 address for each: the depart-wall orders its participants by address, as the fence does
ipv4() {
    local a
    a=$(tools/mxfs_lab.sh addr "$1" 2>/dev/null | tail -1)
    if ! [[ "$a" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        a=$(getent ahostsv4 "$a" 2>/dev/null | awk 'NR == 1 { print $1 }')
    fi
    echo "$a"
}
A0=$(ipv4 "$N0"); A1=$(ipv4 "$N1")
[[ "$A0" =~ ^[0-9.]+$ ]] && [[ "$A1" =~ ^[0-9.]+$ ]] || { lap INVALID "why=no-ipv4-address-for-$N0-or-$N1"; exit 4; }
PAIR="$A0 $A1"
declare -A NAME=( [$A0]=$N0 [$A1]=$N1 )
say "HLR_LAP_START names=$N0,$N1 pair=$PAIR laps=$LAPS evidence=$EV"
# the host-safety gate every fleet run passes first (run.sh runs it; this lap does not use run.sh)
scripts/clyde_preflight.sh < /dev/null > "$EV/preflight.out" 2>&1
pf_rc=$?
say "PREFLIGHT rc=$pf_rc $(tail -1 "$EV/preflight.out" | cut -c1-200)"
[ "$pf_rc" = 0 ] || { lap INVALID "why=host-safety-preflight-refused"; exit 4; }
for a in $PAIR; do
    on 30 "$a" "echo up" | grep -q '^up$' || { lap INVALID "why=${NAME[$a]}-does-not-answer-ssh"; exit 4; }
done

PVE_PAIR="$PAIR" FROM_TREE=1 REFORMAT=1 timeout "$DEPLOY_S" scripts/pve_pair_update.sh < /dev/null > "$EV/deploy.log" 2>&1
dep_rc=$?
say "DEPLOY rc=$dep_rc $(tail -1 "$EV/deploy.log" | cut -c1-200)"
[ "$dep_rc" = 0 ] || { lap INVALID "why=deploy-rc-$dep_rc"; exit 4; }
vers=""; svs=""
for a in $PAIR; do
    v=$(on 15 "$a" "cat /sys/module/mxfs/version 2>/dev/null; cat /sys/module/mxfs/srcversion 2>/dev/null" | tr '\n' ' ')
    say "MODULE ${NAME[$a]} $v"
    vers="$vers ${v%% *}"; svs="${svs:+$svs,}$(echo "$v" | awk '{print $2}')"
done
ver=$(echo $vers | tr ' ' '\n' | sort -u | tr '\n' ',' | sed 's/,$//')
[ "$ver" = "$(cat VERSION)" ] || { lap INVALID "why=loaded-version-$ver-not-the-tree's-$(cat VERSION)"; exit 4; }

for a in $PAIR; do
    w=$(on 20 "$a" "grep -q ' /mnt/shared mxfs ' /proc/mounts && [ \"\$(drbdadm role mxfs)\" = Primary/Primary ] && [ \"\$(drbdadm cstate mxfs)\" = Connected ] && [ \"\$(drbdadm dstate mxfs)\" = UpToDate/UpToDate ] && echo WHOLE")
    grep -q WHOLE <<<"$w" || { lap INVALID "why=${NAME[$a]}-not-whole-after-the-deploy"; exit 4; }
done

# each host's boot before the command: a PVE host's softdog (watchdog-mux) resets a hung kernel within
# seconds, and a self-fence restarts its host, so a host that answers again afterwards may still have
# been lost during the run
declare -A BOOT
for a in $PAIR; do
    BOOT[$a]=$(on 15 "$a" "cat /proc/sys/kernel/random/boot_id" | tail -1)
    say "BOOT ${NAME[$a]} ${BOOT[$a]:--}"
    [ -n "${BOOT[$a]}" ] || { lap INVALID "why=no-boot-id-from-${NAME[$a]}"; exit 4; }
done

# clyde's own address and interface on the way to the pair: the hosts send there, to that
# interface's MAC (a nested pair is reached over the guests' bridge, the physical one over the LAN)
nc_dev=$(ip route get "$A0" 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p')
nc_src=$(ip route get "$A0" 2>/dev/null | sed -n 's/.* src \([^ ]*\).*/\1/p')
[ -n "$nc_dev" ] && [ -n "$nc_src" ] || { lap INVALID "why=no-route-from-clyde-to-$N0"; exit 4; }
ncenv=(PVE_PAIR_ALL="$PAIR" PVE_PAIR="$PAIR" PVE_NETCONSOLE_TO="$nc_src" PVE_NETCONSOLE_IF="$nc_dev")
nc_log() {  # <addr>: that host's netconsole log in this lap's evidence
    ls "$EV"/netconsole_*.log 2>/dev/null | grep -F -e "${NAME[$1]}" -e "$1" | head -1
}
env "${ncenv[@]}" timeout 60 tools/pve_netconsole.sh start "$PWD/$EV" < /dev/null > "$EV/netconsole_start.out" 2>&1
say "NETCONSOLE start to=$nc_src via=$nc_dev rc=$? $(tr '\n' ' ' < "$EV/netconsole_start.out" | cut -c1-300)"
env "${ncenv[@]}" timeout 60 tools/pve_netconsole.sh status < /dev/null > "$EV/netconsole_status.out" 2>&1
say "NETCONSOLE status $(tr '\n' ' ' < "$EV/netconsole_status.out" | cut -c1-300)"
if [ "$(grep -c 'enabled=1' "$EV/netconsole_status.out")" -lt 2 ]; then
    env "${ncenv[@]}" timeout 60 tools/pve_netconsole.sh stop < /dev/null > "$EV/netconsole_stop.out" 2>&1
    lap INVALID "why=netconsole-not-armed-on-both"; exit 4
fi
# the start writes one announcement line per host into its kernel log, at a level the console
# prints: it is in that host's log here once netconsole carries
sleep 5
ncc=""
for a in $PAIR; do
    f=$(nc_log "$a")
    c=no
    [ -n "$f" ] && grep -a -q "mxfs-netconsole: .* -> $nc_src:" "$f" && c=yes
    ncc="${ncc:+$ncc,}${NAME[$a]}:$c"
done
say "NETCONSOLE carries $ncc"

say "DEPART_WALL KNOB=handoff_rx_worker ARMS='0 1' LAPS=$LAPS ALTERNATE=1 WORKLOAD=1 DEPART=0"
PVE_PAIR="$PAIR" KNOB=handoff_rx_worker ARMS="0 1" LAPS="$LAPS" ALTERNATE=1 WORKLOAD=1 DEPART=0 \
    timeout "$DW_S" tests/pve_depart_wall.sh < /dev/null > "$EV/depart_wall.console" 2>&1
dw_rc=$?
deps=$(grep -a -c -E '\] lap[0-9]+-handoff_rx_worker[01]-[0-9.]+ departing=' "$EV/depart_wall.console")
dw_res=$(grep -a -o -E 'RESULT: (PASS|FAIL)' "$EV/depart_wall.console" | tail -1 | tr ' ' '_')
say "DEPART_WALL rc=$dw_rc departures=$deps result=${dw_res:-none} $(grep -a -E 'FAIL' "$EV/depart_wall.console" | tail -2 | tr '\n' ' ' | cut -c1-400)"

lost=""
for a in $PAIR; do
    alive=0 pinged=no t=$(date +%s)
    while [ $(( $(date +%s) - t )) -lt "$LOST_S" ]; do
        if on 8 "$a" "echo up" | grep -q '^up$'; then alive=1; break; fi
        ping -c 1 -W 1 "$a" > /dev/null 2>&1 && pinged=yes
        sleep 2
    done
    b=""
    [ "$alive" = 1 ] && b=$(on 15 "$a" "cat /proc/sys/kernel/random/boot_id" | tail -1)
    say "ALIVE ${NAME[$a]} $a alive=$alive ping_while_silent=$pinged boot=${b:--} (before ${BOOT[$a]})"
    if [ "$alive" = 0 ]; then
        lost="${lost:+$lost,}${NAME[$a]}"
        tools/vm_lost_capture.sh "${NAME[$a]}" "$EV" < /dev/null 2>&1 | tee -a "$EV/summary.txt"
    elif [ -n "$b" ] && [ "$b" != "${BOOT[$a]}" ]; then
        # restarted during the run: what its previous boot printed last, and why it ended
        lost="${lost:+$lost,}${NAME[$a]}(restarted)"
        on 60 "$a" "journalctl --list-boots --no-pager | tail -4; echo ===; journalctl -b -1 -k --no-pager -o short-precise | tail -400" > "$EV/prevboot_${NAME[$a]}.txt"
        say "PREVBOOT ${NAME[$a]} lines=$(wc -l < "$EV/prevboot_${NAME[$a]}.txt") last: $(grep -a -v '^===' "$EV/prevboot_${NAME[$a]}.txt" | tail -2 | tr '\n' ' ' | cut -c1-300)"
    fi
done
env "${ncenv[@]}" timeout 60 tools/pve_netconsole.sh stop < /dev/null > "$EV/netconsole_stop.out" 2>&1
ncl=""
for a in $PAIR; do
    f=$(nc_log "$a")
    ncl="${ncl:+$ncl,}${NAME[$a]}:$( [ -n "$f" ] && wc -l < "$f" || echo none)"
done
lost=${lost:-none}
if [ "$lost" != none ]; then lap REPRODUCED; exit 1; fi
if [ "$dw_rc" = 0 ] && [ "$dw_res" = RESULT:_PASS ]; then lap NOT-REPRODUCED; exit 0; fi
lap FAILED-OTHER
exit 3
