#!/bin/bash
# tests/dio_upgrade_lap.sh <configuration> -- how long does a direct write wait for the file's exclusive lock when both
# nodes keep reading that file, and does it always get it?
#
# A direct write into a hole allocates, so it asks for the inode's cluster lock exclusive while other tasks of its node hold
# it shared for their direct reads.  With the peer holding it shared too, the lock manager refuses the request at once
# (-EDEADLK); the node has to give its shared grant up first, which it can do only between two reads, and the writer asks
# again.  A writer refused 64 times in a row shuts the mount down (xfs_mxfs_ilock.c, MXFS_UPG_LAPS), so what this lap
# watches is upg_laps_max, the longest such row, next to the slowest write.  The shape is a virtual machine's disk image
# that is written on one host and read on both (a backup, a migration check, pvestatd's stat).
#
# One prepared cluster, one run per arm, each on a file of its own (SIZE_MB, sparse).  Node 1: WRITERS synchronous direct
# writers of 64 KiB at random places and READERS synchronous direct readers of 1 MiB (long shared holds); node 2: one
# such reader and a stat every 20 ms.  An arm is a list of module switches set on every node and put back after it:
#   ARMS="rel_late_run=0;rel_late_run=7;rel_late_run=3"          (default: "base")
# Put an arm that may shut the mount down last.
#
# VIA=loop: node 1's load goes through a loop device over the file, as a container's disk image does, so the file's
# own writes are made by a kernel thread; every writer has its own part of the file and reads its writes back (fio
# verify), so a write that is lost counts as an error.  There a refused upgrade is no sign of anything; an arm is
# VACUOUS when the peer's reads and stats never made node 1 give the file back (peer_reads or stats 0).
#
# Per arm: DUL_ARM <n> [<switches>] writes=<ops> write_slowest_ms= write_p99_ms= reads=<node 1> read_slowest_ms=
#            peer_reads= peer_read_slowest_ms= stats=<peer> same=<1: both nodes read the same bytes afterwards>
#          DUL_COUNT <n> refused=<upgrades refused> laps_max=<the longest row of refusals> <counter>=<increase, both nodes>
# RESULT: PASS every arm ran on both nodes without an I/O error, no operation past 30 s, both nodes read the same bytes, no
# shutdown, volume clean; FAIL names what was not; INVALID prep or setup failed.  VACUOUS: an arm had no refused upgrade.
#
# Bound for a queue line: prep 300 + arms x (SECONDS_ARM + 35) + unmount 40 + chk 60.
set -u
CONFIG=${1:?usage: dio_upgrade_lap.sh <configuration>}
cd "$(dirname "$0")/.." || exit 2
IFS=, read -r -a NODES <<<"${MXFS_POOL_NODES:-}"
[ "${#NODES[@]}" = 2 ] || { echo "RESULT: INVALID needs two pool nodes (a lap queue with '#@pool 2')"; exit 2; }
ADDR=(); for n in "${NODES[@]}"; do ADDR+=("$(tools/mxfs_lab.sh addr "$n")") || { echo "RESULT: INVALID no address for $n"; exit 2; }; done
ARMS=${ARMS:-base} SECONDS_ARM=${SECONDS_ARM:-30} SIZE_MB=${SIZE_MB:-1024} WRITERS=${WRITERS:-2} READERS=${READERS:-4}
VIA=${VIA:-file}
case $VIA in file|loop) ;; *) echo "RESULT: INVALID VIA=$VIA: file or loop"; exit 2 ;; esac
COUNTERS=${COUNTERS:-rel_acq_inflight_abort,rel_entry_mode_moved_n,acq_mode_lowered_n}
MNT=${MXFS_MNT:-/mnt/shared} SSH=tools/mxfs_sshpass.sh P=/sys/module/mxfs/parameters
EV=/mxfs/evidence/dio_upgrade/$(date -u +%Y%m%dT%H%M%SZ)_${CONFIG//\//-}
MARK=DUL-START-$(date +%s)-$$          # this lap's own: guests keep their kernel log over several laps
mkdir -p "$EV" || { echo "RESULT: INVALID cannot make $EV"; exit 2; }
echo "DUL_START config=$CONFIG nodes=${NODES[*]} seconds=$SECONDS_ARM size_mb=$SIZE_MB writers=$WRITERS readers=$READERS via=$VIA arms=[$ARMS] evidence=$EV"
on() { timeout "$2" "$SSH" "$1" "$3" < /dev/null; }            # <addr> <seconds> <command>
all() {                                                         # <seconds> <name> <command, K is the node's number>
    local i pids=()
    for i in 0 1; do on "${ADDR[$i]}" "$1" "K=$((i + 1)); $3" > "$EV/$2_$((i + 1)).txt" 2>&1 & pids+=($!); done
    wait "${pids[@]}"
}

MXFS_FORCE_PREP=1 ./run.sh "$CONFIG" --pool prep_cluster < /dev/null > "$EV/prep.log" 2>&1 || { tail -3 "$EV/prep.log"; echo "RESULT: INVALID prep failed"; exit 3; }
all 15 dev "echo DEV=\$(findmnt -n -o SOURCE $MNT); cat /sys/module/mxfs/srcversion; fio --version; [ -r $P/upg_laps_max ] && echo HAS_LAPS; echo $MARK > /dev/kmsg"
DEV=$(sed -n 's/^DEV=//p' "$EV/dev_1.txt")
[ "$(grep -l '^DEV=/' "$EV"/dev_*.txt | wc -l)" = 2 ] || { echo "RESULT: INVALID not mounted everywhere"; exit 4; }
[ "$(grep -l '^HAS_LAPS' "$EV"/dev_*.txt | wc -l)" = 2 ] || { echo "RESULT: INVALID the module has no upg_laps_max"; exit 4; }
[ "$(grep -l '^fio-' "$EV"/dev_*.txt | wc -l)" = 2 ] || { echo "RESULT: INVALID no fio on a node"; exit 4; }

cnt() { echo "for c in upg_refused_n ${COUNTERS//,/ }; do [ -r $P/\$c ] && echo $1 \$c \$(cat $P/\$c); done; "; }  # <CNT0|CNT1>
fioc="fio --direct=1 --ioengine=psync --size=${SIZE_MB}M --fallocate=none --randrepeat=0 --norandommap --time_based --runtime=$SECONDS_ARM --output-format=json"
bad="" vac="" a=0
IFS=';' read -r -a LIST <<<"$ARMS"
for arm in "${LIST[@]}"; do
    a=$((a + 1)) set="" put=""
    if [ "$arm" != base ]; then
        for kv in ${arm//,/ }; do set+="cat $P/${kv%%=*} > /run/dul.${kv%%=*}; echo ${kv#*=} > $P/${kv%%=*} || echo SET_FAILED $kv; "; put+="cat /run/dul.${kv%%=*} > $P/${kv%%=*}; "; done
    fi
    F=$MNT/dul/a$a.raw
    on "${ADDR[0]}" 20 "mkdir -p $MNT/dul && truncate -s ${SIZE_MB}M $F && sync && echo MADE" 2>&1 | grep -q MADE || { echo "RESULT: FAIL$bad arm$a[$arm] file not made evidence=$EV"; exit 1; }
    n1="$fioc --name=w --filename=$F --rw=randwrite --bs=64k --numjobs=$WRITERS --name=r --filename=$F --rw=randread --bs=1M --numjobs=$READERS"
    pre="" post=""
    if [ "$VIA" = loop ]; then
        part=$((SIZE_MB / WRITERS))
        pre="modprobe loop; L=\$(losetup -f --show $F) || echo SET_FAILED loop; " post="; sync; losetup -d \$L || echo SET_FAILED loop-detach"
        n1="$fioc --name=w --filename=\$L --rw=randwrite --bs=64k --numjobs=$WRITERS --size=${part}M --offset_increment=${part}M --verify=crc32c --verify_backlog=32 --verify_fatal=1 --name=r --filename=\$L --rw=randread --bs=1M --numjobs=$READERS"
    fi
    n2="$fioc --name=p --filename=$F --rw=randread --bs=1M"
    all $((SECONDS_ARM + 25)) "a$a.load" "$set echo 0 > $P/upg_laps_max; $(cnt CNT0) echo DUL-$a > /dev/kmsg
        if [ \$K = 1 ]; then $pre$n1 > /dev/shm/dul.json 2> /dev/shm/dul.err; echo FIO_RC=\$?$post
        else (e=\$((\$(date +%s) + $SECONDS_ARM)) n=0 f=0; while [ \$(date +%s) -lt \$e ]; do stat -c %s $F > /dev/null || f=\$((f + 1)); n=\$((n + 1)); sleep 0.02; done; echo STATS=\$n STAT_FAILS=\$f) & $n2 > /dev/shm/dul.json 2> /dev/shm/dul.err; echo FIO_RC=\$?; wait; fi
        $(cnt CNT1) echo LAPS_MAX \$(cat $P/upg_laps_max); $put sync; echo JSON; cat /dev/shm/dul.json; echo; echo JSON_END; tail -3 /dev/shm/dul.err; echo LOAD_END"
    all 30 "a$a.sum" "echo 3 > /proc/sys/vm/drop_caches; dd if=$F iflag=direct bs=4M status=none | md5sum; echo RC=\${PIPESTATUS[0]}"
    same=0; [ "$(grep -hE '^[0-9a-f]{32} ' "$EV/a$a".sum_*.txt | sort -u | wc -l)" = 1 ] && [ "$(grep -l '^RC=0' "$EV/a$a".sum_*.txt | wc -l)" = 2 ] && same=1
    python3 - "$EV" "$a" "$arm" "$same" <<'EOF' | tee "$EV/a$a.arm.txt"
import json, re, sys
ev, a, arm, same = sys.argv[1:5]
text, jobs, fail = {}, {}, []
for k in (1, 2):
    t = text[k] = open(f"{ev}/a{a}.load_{k}.txt", errors="replace").read()
    m = re.search(r"^JSON\n(.*?)^JSON_END", t, re.S | re.M)
    try:
        body = m.group(1)
        jobs[k] = json.loads(body[body.index("{"):body.rindex("}") + 1])["jobs"]
    except (AttributeError, ValueError, KeyError):
        jobs[k] = []
    if "FIO_RC=0" not in t or "LOAD_END" not in t or not jobs[k]:
        fail.append(f"node{k}")
def of(k, name, way):
    js = [j for j in jobs[k] if j["jobname"] == name]
    ios = sum(j[way]["total_ios"] for j in js)
    top = max((j[way]["clat_ns"]["max"] for j in js), default=0) / 1e6
    p99 = max((j[way]["clat_ns"].get("percentile", {}).get("99.000000", 0) for j in js), default=0) / 1e6
    return ios, top, p99, sum(j.get("error", 0) != 0 for j in js)
w, wt, wp, we = of(1, "w", "write")
r, rt, _, re_ = of(1, "r", "read")
p, pt, _, pe = of(2, "p", "read")
stats = re.search(r"STATS=(\d+) STAT_FAILS=(\d+)", text[2])
errs = we + re_ + pe + (int(stats.group(2)) if stats else 1)
laps = max((int(x) for t in text.values() for x in re.findall(r"^LAPS_MAX (\d+)", t, re.M)), default=-1)
delta = {}
for t in text.values():
    for tag, name, v in re.findall(r"^CNT([01]) (\S+) (-?\d+)", t, re.M):
        delta[name] = delta.get(name, 0) + (int(v) if tag == "1" else -int(v))
print(f"DUL_ARM {a} [{arm}] writes={w} write_slowest_ms={wt:.0f} write_p99_ms={wp:.0f} reads={r} read_slowest_ms={rt:.0f} "
      f"peer_reads={p} peer_read_slowest_ms={pt:.0f} stats={stats.group(1) if stats else 'none'} same={same} errors={errs}"
      + (f" NOT_ENDED={','.join(fail)}" if fail else "") + (" SET_FAILED" if any("SET_FAILED" in t for t in text.values()) else ""))
print(f"DUL_COUNT {a} refused={delta.pop('upg_refused_n', -1)} laps_max={laps} " + " ".join(f"{k}={v}" for k, v in delta.items()))
print("DUL_GRADE", "bad" if fail or errs or same != "1" or max(wt, rt, pt) >= 30000 else "ok")
EOF
    grep -q '^DUL_GRADE ok' "$EV/a$a.arm.txt" || bad="$bad arm$a[$arm]"
    if [ "$VIA" = loop ]; then
        grep -qE '^DUL_ARM .* peer_reads=[1-9][0-9]* .* stats=[1-9]' "$EV/a$a.arm.txt" || vac="$vac arm$a[$arm]"
    else
        [ "$(sed -nE 's/^DUL_COUNT .* refused=([0-9]+).*/\1/p' "$EV/a$a.arm.txt")" -gt 0 ] 2> /dev/null || vac="$vac arm$a[$arm]"
    fi
done
all 20 kmsg "dmesg | sed -n '/$MARK\$/,\$p'"
[ "$(grep -l "$MARK" "$EV"/kmsg_*.txt | wc -l)" = 2 ] || bad="$bad kernel_log_does_not_reach_the_start"
faults=$(cat "$EV"/kmsg_*.txt | grep -cE 'BUG:|Oops|blocked for more than|Filesystem has been shut down|Corruption of in-memory|retry livelock')
echo "DUL_KMSG standback=$(cat "$EV"/kmsg_*.txt | grep -c P-UPG-STANDBACK) faults=$faults"
[ "$faults" = 0 ] || bad="$bad kernel_faults=$faults"
all 40 umount "timeout 35 umount $MNT; echo UMOUNT rc=\$?"
[ "$(grep -l 'UMOUNT rc=0' "$EV"/umount_*.txt | wc -l)" = 2 ] || bad="$bad unmount"
on "${ADDR[0]}" 60 "timeout 55 /src/mxfs/tools/chk_mxfs -n $DEV; echo CHK_RC=\$?" > "$EV/chk.txt" 2>&1
grep -q '^CHK_RC=0' "$EV/chk.txt" || bad="$bad chk"
[ -n "$bad" ] && { echo "RESULT: FAIL${bad} evidence=$EV"; exit 1; }
[ -n "$vac" ] && { echo "RESULT: VACUOUS${vac} had no refused upgrade (VIA=loop: no peer load) evidence=$EV"; exit 1; }
echo "RESULT: PASS arms=$a evidence=$EV"
