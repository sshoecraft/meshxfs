#!/bin/bash
# Development-tree integrity inside Proxmox guests (wl/guests.sh): a user given
# a VM copies a development tree into it, and the tree must stay exactly what
# was copied through everything that happens to the VM on the shared storage
# (live migration, a cold move to the other host).  Runs on clyde.
#
#   wl/guest_devtree.sh push  <outdir> <guest-ip>...
#   wl/guest_devtree.sh check <tag> <outdir> <guest-ip>...
#
# push   the reference at the source (node/devtree_check.sh on clyde), then every
#        guest at once receives every tree (rsync -a --numeric-ids --delete over
#        ssh, from the share CMPBENCH_DEVTREE_SRC, default /mnt) into its own
#        filesystem at /root/devtree/<tree>, syncs, and is checked as below.
# check  in every guest: caches dropped, node/devtree_check.sh on each copy,
#        and rsync -anci --delete from the source listing nothing.  Every
#        copy's manifests must equal the reference taken at push.
# Prints GUEST_DEVTREE <tag> g<k> tree=<t> ok=<0|1> ... per guest and tree;
# exits 1 if any copy differs, 124 if a step passed its bound, and 3 if a tree
# changed in the share since the push (SOURCE_CHANGED: the run is void).

set -u
CMD="$1"; shift
TAG=push; [ "$CMD" = check ] && { TAG="$1"; shift; }
OUT="$1"; shift
IPS=("$@"); G=${#IPS[@]}
: "${CB_SSH:?}"
CB="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
SRC="${CMPBENCH_DEVTREE_SRC:-/mnt}"
read -r -a TREES <<< "${CMPBENCH_DEVTREES:-TensorRT OrcaSlicer ccenv}"
CHECK="$CB/node/devtree_check.sh"
STEP_S=${CMPBENCH_GUEST_DEVTREE_S:-900}

on() { local t="$1" h="$2"; shift 2; timeout "$t" "$CB_SSH" "$h" "$*" < /dev/null 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you'; return "${PIPESTATUS[0]}"; }
field() { sed -n "s/.* $1=\([^ ]*\).*/\1/p" <<< "$2"; }
now() { date +%s.%N; }
since() { echo "$(now) $1" | awk '{printf "%.2f", $1 - $2}'; }
D="$OUT/devtree"
mkdir -p "$D/ref" || exit 2

if [ "$CMD" = push ]; then
    for t in "${TREES[@]}"; do
        bash "$CHECK" "$SRC/$t" "$D/ref/$t" > "$D/ref.$t" 2>&1
        grep -q '^DEVTREE files=' "$D/ref.$t" || { echo "GUEST_DEVTREE_FAIL reference of $t: $(tail -1 "$D/ref.$t")"; exit 1; }
    done
    pids=()
    for ((g = 1; g <= G; g++)); do
        ip=${IPS[$((g - 1))]}
        ( timeout 60 "$CB_SSH" "$ip" SCP "$CHECK" /root/devtree_check.sh < /dev/null > /dev/null 2>&1 || echo "SCP_FAIL"
          for t in "${TREES[@]}"; do
              t0=$(now)
              timeout -k 10 "$STEP_S" rsync -a --numeric-ids --delete --mkpath -e "$CB_SSH" "$SRC/$t/" "$ip:/root/devtree/$t/" > "$D/push.g$g.$t.log" 2>&1
              echo "PUSH g$g tree=$t rc=$? s=$(since "$t0")"
          done
          on 300 "$ip" "sync" > /dev/null ) > "$D/push.g$g" &
        pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p"; done
    rc=0
    for ((g = 1; g <= G; g++)); do
        if grep -q 'SCP_FAIL' "$D/push.g$g"; then echo "GUEST_DEVTREE_FAIL g$g: cannot copy the checker"; rc=1
        elif grep -q ' rc=124 ' "$D/push.g$g"; then echo "GUEST_DEVTREE_DNF g$g push within ${STEP_S}s"; rc=124
        elif grep -qv ' rc=0 ' "$D/push.g$g"; then echo "GUEST_DEVTREE_FAIL g$g push: $(grep -v ' rc=0 ' "$D/push.g$g" | tr '\n' ' ')"; rc=1
        else sed 's/^/  /' "$D/push.g$g"; fi
    done
    [ "$rc" = 0 ] || exit "$rc"
fi

# check: every guest at once, each tree against the reference
pids=()
for ((g = 1; g <= G; g++)); do
    ip=${IPS[$((g - 1))]}
    ( on 120 "$ip" "sync; echo 3 > /proc/sys/vm/drop_caches" > /dev/null
      for t in "${TREES[@]}"; do
          t0=$(now)
          got=$(on "$STEP_S" "$ip" "bash /root/devtree_check.sh /root/devtree/$t /dev/shm/devtree.$t" | grep '^DEVTREE' | tail -1)
          diffs=$(timeout -k 10 "$STEP_S" rsync -anci --numeric-ids --delete -e "$CB_SSH" "$SRC/$t/" "$ip:/root/devtree/$t/" 2>&1 | grep -avE '^Warning:|^Unauthorized|^If you|^$')
          echo "CHECK g$g tree=$t $got rsync_diffs=$(grep -c . <<< "$diffs") s=$(since "$t0")"
          [ -n "$diffs" ] && head -50 <<< "$diffs" | sed "s/^/RSYNC_DIFF g$g $t: /"
      done ) > "$D/$TAG.g$g" &
    pids+=($!)
done
for p in "${pids[@]}"; do wait "$p"; done
bad=0
for ((g = 1; g <= G; g++)); do
    ip=${IPS[$((g - 1))]}
    for t in "${TREES[@]}"; do
        line=$(grep "^CHECK g$g tree=$t " "$D/$TAG.g$g"); ref=$(cat "$D/ref.$t")
        if ! grep -q 'DEVTREE files=' <<< "$line"; then
            echo "GUEST_DEVTREE $TAG g$g tree=$t ok=0 no check result: $line"; bad=1; continue
        fi
        if [ "$(field sha "$line")" = "$(field sha "$ref")" ] && [ "$(field meta "$line")" = "$(field meta "$ref")" ] \
           && [ "$(field rsync_diffs "$line")" = 0 ]; then
            echo "GUEST_DEVTREE $TAG g$g tree=$t ok=1 files=$(field files "$line") s=$(field s "$line")"
        else
            echo "GUEST_DEVTREE $TAG g$g tree=$t ok=0 $line"
            for k in sha256 meta; do
                on 120 "$ip" "cat /dev/shm/devtree.$t.$k" > "$D/$TAG.g$g.$t.$k"
                diff "$D/ref/$t.$k" "$D/$TAG.g$g.$t.$k" | head -100 > "$D/$TAG.g$g.$t.$k.diff"
                echo "  $k differences: $(grep -c '^[<>]' "$D/$TAG.g$g.$t.$k.diff")"
            done
            bad=1
        fi
    done
done
# The source again, as wl/devtree.sh reads it at the end of its run: rsync compared every copy
# with the share as it is now, and the reference is the share as it was at the push, so a tree
# changed in the share since then would fail copies that hold exactly what was pushed.  Such a
# run measured the share, not the guests' storage: void (exit 3), never a filesystem result.
mkdir -p "$D/src"
for t in "${TREES[@]}"; do
    bash "$CHECK" "$SRC/$t" "$D/src/$TAG.$t" > "$D/src.$TAG.$t" 2>&1
    now=$(grep '^DEVTREE files=' "$D/src.$TAG.$t" | tail -1); ref=$(grep '^DEVTREE files=' "$D/ref.$t" | tail -1)
    if [ -z "$now" ] || [ "$(field sha "$now")" != "$(field sha "$ref")" ] || [ "$(field meta "$now")" != "$(field meta "$ref")" ]; then
        echo "SOURCE_CHANGED $t in $SRC during the run ($TAG): the run is void (at the push: $ref; now: ${now:-no reading})"
        exit 3
    fi
done
exit $bad
