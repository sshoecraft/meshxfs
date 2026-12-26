#!/bin/bash
# Node side of the integrity workload's copy (wl/integrity.sh): extract one source tree from its
# uncompressed tar in the node's RAM into the filesystem under test, from a shared start time, and
# make it durable.  One process does the timed work: wl/integrity.sh decompressed the tar before
# (with zstd in the span its pipe to tar made the guest scheduler's placement of the pair the
# result).  One line:
#
#   COPY tree=<t> host=<h> rc=<tar rc> t0= tar_end= dirty_wb_kib=<dirty>/<writeback> t1= s=<t1-t0>
#        ext_cpu=user=<cs>,sys=<cs> ext_vcpu=<cpuN=busy%(u,s,si) ...> ext_psi=cpu=<us>,mem=<us>,io=<us>
#        ext_vm=<counter>=<delta>,...
#
# s, t0, tar_end and t1 are what the copy has always reported: tar_end splits its time into the
# extraction and the syncfs that makes it durable.  The ext_* fields describe the extraction alone
# (t0 to tar_end), and say why one run's extraction took longer than another's: ext_cpu is tar's
# own CPU (the shell's waited-for children, /proc/<pid>/stat fields 16 and 17), ext_vcpu
# each vCPU's busy share split into user, system and softirq, ext_psi the time some task stalled
# on CPU, memory or I/O (/proc/pressure, microseconds), ext_vm the page allocator's and
# writeback's counters.  More CPU for the same work is a costlier path; the same CPU over a longer
# time is waiting, and the vCPU shares and pressure say for what.  The counters are taken with
# shell builtins only (mapfile, read), so nothing is forked inside the timed span beyond what the
# copy always ran.
#
#   copy.sh <tar> <dir> <start-epoch> <tree> <bound-s>
set -u
TAR="$1"; DIR="$2"; START="$3"; TREE="$4"; SB="$5"
H=$(hostname -s)
mkdir -p "$DIR" || { echo "COPY_FAIL mkdir $DIR"; exit 1; }
VM_KEYS=" pgalloc_normal pgalloc_dma32 pgfault allocstall_normal allocstall_dma32 pgscan_kswapd pgscan_direct compact_stall nr_dirtied nr_written thp_fault_alloc workingset_refault_file "

# snap <prefix>: the counters into arrays <prefix>_stat, <prefix>_vm, <prefix>_psi, <prefix>_kid
snap() {
    local -n st="$1_stat" vm="$1_vm" ps="$1_psi" kid="$1_kid"
    local f line
    mapfile -t st < /proc/stat
    mapfile -t vm < /proc/vmstat
    ps=()
    for f in cpu memory io; do
        read -r line < "/proc/pressure/$f" 2>/dev/null || line=""
        ps+=("${line##*total=}")
    done
    read -r -a kid < /proc/$$/stat
}

sleep "$(awk -v s="$START" -v n="$(date +%s.%N)" 'BEGIN{d=s-n; print (d>0?d:0)}')"
snap a
t0=$(date +%s.%N)
timeout -k 10 "$SB" tar -xf "$TAR" -C "$DIR"
rc=$?
tt=$(date +%s.%N)
snap b
mapfile -t mem < /proc/meminfo
sync -f "$DIR"
t1=$(date +%s.%N)

dirty=0; wb=0
for line in "${mem[@]}"; do
    set -- $line
    case "$1" in Dirty:) dirty=$2 ;; Writeback:) wb=$2 ;; esac
done
hz=$(getconf CLK_TCK)
ext_cpu="user=$(( (b_kid[15] - a_kid[15]) * 100 / hz )),sys=$(( (b_kid[16] - a_kid[16]) * 100 / hz ))"
ext_vcpu=$(paste -d' ' <(printf '%s\n' "${a_stat[@]}" | grep '^cpu[0-9]') <(printf '%s\n' "${b_stat[@]}" | grep '^cpu[0-9]') | awk '{
    tot = 0; for (i = 2; i <= 9; i++) tot += $(i + 11) - $i
    idle = ($16 - $5) + ($17 - $6)
    if (tot > 0) printf "%s=%.0f%%(%.0f,%.0f,%.0f) ", $1, 100 * (tot - idle) / tot, 100 * ($13 - $2) / tot, 100 * ($15 - $4) / tot, 100 * ($19 - $8) / tot }')
psi=""
for i in 0 1 2; do
    k=$(echo cpu mem io | cut -d' ' -f$((i + 1)))
    psi="$psi${psi:+,}$k=$(( ${b_psi[$i]:-0} - ${a_psi[$i]:-0} ))"
done
vmd=$(paste -d' ' <(printf '%s\n' "${a_vm[@]}") <(printf '%s\n' "${b_vm[@]}") | awk -v keys="$VM_KEYS" '
    index(keys, " " $1 " ") && $1 == $3 { d = $4 - $2; if (d) printf "%s%s=%d", (n++ ? "," : ""), $1, d }')
echo "COPY tree=$TREE host=$H rc=$rc t0=$t0 tar_end=$tt dirty_wb_kib=$dirty/$wb t1=$t1 s=$(awk -v a="$t1" -v b="$t0" 'BEGIN{printf "%.3f", a-b}') ext_cpu=$ext_cpu ext_vcpu=${ext_vcpu% } ext_psi=$psi ext_vm=${vmd:-none}"
