#!/bin/bash
# node_getbuf_reach.sh — runs ON A RIG NODE (launched as /src/mxfs/tests/lib/
# node_getbuf_reach.sh; nodes mount the tree only at /src/mxfs).  Puts the
# xfs_trans_get_buf + xfs_trans_binval sites of D-GETBUF-BINVAL-SITES-CAPTURE-
# AN-UNREAD-UNTYPED-CANCEL-SURVIVOR-REFUSES-SLICE on the path of a node's
# removals: a remote symlink's inactivation (xfs_symlink_remote_truncate), a
# leaf-format attribute fork's (xfs_attr3_root_inactive on a leaf root) and a
# node-format one's (xfs_attr3_node_inactive for each child leaf, then the
# root).  Each takes its block with xfs_trans_get_buf, so the buf log item is
# fresh and untyped whenever the block's previous item was retired by
# writeback; build therefore ends by forcing the log and pushing the whole AIL,
# so by the removal every such block is written back and its item gone.
#
# MXFS inactivates synchronously in the unlinking task on a multi-node mount
# (xfs/xfs_icache.c, 'run inactivation synchronously'), so each rm returns
# after its inactivation transactions committed; remove then forces the log so
# they are in the journal before the caller destroys the node.
#
# The kernel's own lines are the evidence, one per site call: P-BINVAL-BOUND
# (mxfs.binval_bind=1), P-BINVAL-UNBOUND-CTL (=0), P-BINVAL-BIND-REFUSED (a
# binding the invalidation rejects, mxfs.dbg_binval_bind_forge=1),
# P-BINVAL-BIND-UNUSED (no capture ran) (pal/linux/xfs_buf_item.c
# mxfs_trans_binval_bound).
#
# Sharded directories (D-AGFL-POP-AND-DIRSHARD-HOLDER-GETBUF-FREES-CAPTURE-AN-
# UNTYPED-CANCEL, the dirshard holder site): with nshard > 0, build also creates
# nshard sharded directories gshard_<i> of 16 containers each
# (MXFS_IOC_DIRSHARD_MKDIR through tests/dirshard_ioctl.py; the format needs
# mkfs -D and the node mxfs.dirshard_mkdir_enable=1, which the caller sets),
# and remove rmdirs them: each one's inactivation frees its 16 containers and
# then its locator holder, whose manifest block mxfs_dirshard_free_holder takes
# with xfs_trans_get_buf (site=dirshard-holder).
#
# The AGFL pop (the same record's other site): with nagfl=1, build also writes
# gagfl_0, a sparse file with one block at offset 0 and one at 1 MiB, and
# remove's 'agfl' step arms the TEST ONLY mxfs.dbg_agfl_pop_userdata=1 and
# writes one O_DIRECT block into the file's hole at 8 KiB: a one-block,
# unaligned user-data allocation inside EOF, which the switch sends down
# xfs_alloc_ag_vextent_small's freelist branch (P-DBG-AGFL-POP-USERDATA), where
# the popped block is taken with xfs_trans_get_buf and invalidated
# (site=agfl-userdata).  The file is kept: the block is live user data.
#
# Usage: node_getbuf_reach.sh build <dir> <nsym> <nleaf> <nnode> [nshard] [nagfl]
#          prints 'GBR-BUILD sym=N/N leaf=N/N node=N/N[ shard=N/N]' where the
#          second number of each pair counts the files whose blocks show the
#          intended format (st_blocks: remote symlink and leaf fork one block,
#          node fork three or more; a sharded directory whose INFO reads
#          state=PUBLISHED nshards=16), and 'GBR-BUILD ok' or
#          'GBR-BUILD fail ...'
#        node_getbuf_reach.sh remove <dir> <wait_s> [agfl] [retire]
#          prints 'GBR-RESULT sites=N bound=N ctl=N refused=N unused=N
#          forced=0|1 waited_ms=N holder=N rmdir=N/N agfl_site=N agfl_pop=N
#          agfl_write=ok|fail|skip agfl_left=N retire=ok|fail|skip holds=N'
#          (holder / agfl_site: the new lines naming site=dirshard-holder /
#          site=agfl-userdata; rmdir: sharded directories removed of those
#          found; agfl_pop: new P-DBG-AGFL-POP-USERDATA lines; agfl_left: the
#          switch read back after the write, 0 when the diversion took; holds:
#          new P-DBG-DIRSHARD-HOLDER-HOLD lines) and up to 12 'GBR-LINE ...'
#          lines.
#          'retire': each rmdir runs with the TEST ONLY
#          mxfs.dbg_dirshard_holder_hold_ms=3000, and inside that hold (after
#          the containers' frees, before the holder's) the log is forced and
#          the AIL pushed twice, so the manifest block's typed log item is
#          written back and retired and the holder free meets a fresh,
#          untyped one -- the state a dead node's swept set or a writeback
#          between the two steps leaves it in.
# Each call is bounded by its caller (rs <seconds>); it starts nothing that
# outlives it.
set -u
cmd=${1:?build|remove}; dir=${2:?dir}
pat='P-BINVAL-BOUND\|P-BINVAL-UNBOUND-CTL\|P-BINVAL-BIND-REFUSED\|P-BINVAL-BIND-UNUSED'
case "$cmd" in
build)
    nsym=${3:?nsym}; nleaf=${4:?nleaf}; nnode=${5:?nnode}; nshard=${6:-0}; nagfl=${7:-0}
    python3 - "$dir" "$nsym" "$nleaf" "$nnode" "$nshard" "$nagfl" <<'EOF'
import os, subprocess, sys
d, nsym, nleaf, nnode, nshard, nagfl = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5]), int(sys.argv[6])
os.makedirs(d, exist_ok=True)
def blocks(p):
    return os.lstat(p).st_blocks
try:
    sym_ok = 0
    for i in range(nsym):
        p = os.path.join(d, 'gsym_%d' % i)
        os.symlink(('t%04d/' % i) + 'x' * 994, p)
        sym_ok += blocks(p) > 0
    leaf_ok = 0
    for i in range(nleaf):
        p = os.path.join(d, 'gleaf_%d' % i)
        open(p, 'w').close()
        for j in range(12):
            os.setxattr(p, 'user.a%02d' % j, b'v' * 200)
        leaf_ok += blocks(p) == 8
    node_ok = 0
    for i in range(nnode):
        p = os.path.join(d, 'gnode_%d' % i)
        open(p, 'w').close()
        for j in range(60):
            os.setxattr(p, 'user.n%03d' % j, b'w' * 200)
        node_ok += blocks(p) >= 24
    shard_ok = 0
    ioc = '/src/mxfs/tests/dirshard_ioctl.py'
    for i in range(nshard):
        name = 'gshard_%d' % i
        r = subprocess.run(['python3', ioc, 'mkdir', d, name, '16'], capture_output=True, text=True, timeout=20)
        if r.returncode != 0 or r.stdout.strip().splitlines()[-1:] != ['OK']:
            print('GBR-BUILD fail sharded mkdir %s rc=%d out=%s' % (name, r.returncode, (r.stdout + r.stderr).strip().replace('\n', '|')[:200]))
            sys.exit(1)
        r = subprocess.run(['python3', ioc, 'info', os.path.join(d, name)], capture_output=True, text=True, timeout=20)
        shard_ok += r.returncode == 0 and r.stdout.startswith('state=PUBLISHED nshards=16 ')
    agfl_ok = 0
    for i in range(nagfl):
        # one block at 0 and one at 1 MiB: the hole at 8 KiB is inside EOF
        p = os.path.join(d, 'gagfl_%d' % i)
        fd = os.open(p, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o644)
        os.pwrite(fd, b'\x3c' * 4096, 0)
        os.pwrite(fd, b'\x3d' * 4096, 1 << 20)
        os.fsync(fd)
        os.close(fd)
        agfl_ok += blocks(p) == 16
    dfd = os.open(d, os.O_RDONLY)
    os.fsync(dfd)
    os.close(dfd)
except (OSError, subprocess.TimeoutExpired) as e:
    print('GBR-BUILD fail err=%s' % e)
    sys.exit(1)
print('GBR-BUILD sym=%d/%d leaf=%d/%d node=%d/%d%s%s' % (nsym, sym_ok, nleaf, leaf_ok, nnode, node_ok,
      (' shard=%d/%d' % (nshard, shard_ok)) if nshard else '',
      (' agfl=%d/%d' % (nagfl, agfl_ok)) if nagfl else ''))
EOF
    rc=$?
    [ $rc = 0 ] || exit $rc
    # every block the files took written back and its log item retired
    sync -f "$dir"
    for f in /sys/kernel/debug/mxfs/*/ail_push; do [ -w "$f" ] && echo 1 > "$f" 2>/dev/null; done
    sleep 2
    for f in /sys/kernel/debug/mxfs/*/ail_push; do [ -w "$f" ] && echo 1 > "$f" 2>/dev/null; done
    sleep 1
    echo "GBR-BUILD ok"
    ;;
remove)
    wait_s=${3:?wait_s}; shift 3
    agfl=""; retire=""
    for flag in "$@"; do
        case "$flag" in
            agfl) agfl=agfl ;;
            retire) retire=retire ;;
            *) echo "GBR-ERROR unknown remove flag $flag"; exit 2 ;;
        esac
    done
    c0=$(dmesg | grep -ac "$pat")
    a0=$(dmesg | grep -ac 'P-DBG-AGFL-POP-USERDATA ')
    h0=$(dmesg | grep -ac 'P-DBG-DIRSHARD-HOLDER-HOLD ')
    t0=$(date +%s%3N)
    aw=skip; aleft=-1; rt=skip
    if [ "$agfl" = agfl ]; then
        # one user-data block into the published sparse file's hole, the
        # diversion armed for exactly that allocation, disarmed after
        knob=/sys/module/mxfs/parameters/dbg_agfl_pop_userdata
        if [ -w "$knob" ] && echo 1 > "$knob"; then
            python3 -c "
import mmap, os, sys
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_DIRECT)
buf = mmap.mmap(-1, 4096)
buf.write(b'\x3e' * 4096)
n = os.pwrite(fd, buf, 8192)
os.fsync(fd)
os.close(fd)
sys.exit(0 if n == 4096 else 1)
" "$dir/gagfl_0" && aw=ok || aw=fail
            aleft=$(cat "$knob" 2>/dev/null || echo -1)
            echo 0 > "$knob"
        else
            aw=fail
        fi
    fi
    rm -f "$dir"/gsym_* "$dir"/gleaf_* "$dir"/gnode_*
    # the sharded directories (empty): each rmdir inactivates its set
    # synchronously, containers then the holder
    nsd=0; nrm=0
    hknob=/sys/module/mxfs/parameters/dbg_dirshard_holder_hold_ms
    if [ "$retire" = retire ]; then
        if [ -w "$hknob" ] && echo 3000 > "$hknob"; then rt=ok; else rt=fail; fi
    fi
    for sd in "$dir"/gshard_*; do
        [ -d "$sd" ] || continue
        nsd=$((nsd + 1))
        if [ "$rt" = ok ]; then
            # the rmdir parks in the hold after its containers' frees; retire
            # the manifest's log item inside it, then let the holder free run
            hb=$(dmesg | grep -ac 'P-DBG-DIRSHARD-HOLDER-HOLD ')
            rmdir "$sd" & rp=$!
            i=0
            while [ $i -lt 40 ] && [ "$(dmesg | grep -ac 'P-DBG-DIRSHARD-HOLDER-HOLD ')" = "$hb" ]; do
                sleep 0.1; i=$((i + 1))
            done
            [ $i -lt 40 ] || rt=fail
            sync -f "$dir"
            for f in /sys/kernel/debug/mxfs/*/ail_push; do [ -w "$f" ] && echo 1 > "$f" 2>/dev/null; done
            sleep 0.5
            for f in /sys/kernel/debug/mxfs/*/ail_push; do [ -w "$f" ] && echo 1 > "$f" 2>/dev/null; done
            wait "$rp" && nrm=$((nrm + 1))
        else
            rmdir "$sd" && nrm=$((nrm + 1))
        fi
    done
    [ "$retire" = retire ] && echo 0 > "$hknob" 2>/dev/null
    # the removals' inactivation ran in rm; give the probe lines a moment, then
    # stop when they no longer grow
    last=-1; now=$c0; i=0
    while [ $i -lt $((wait_s * 2)) ]; do
        now=$(dmesg | grep -ac "$pat")
        [ "$now" = "$last" ] && [ "$now" -gt "$c0" ] && break
        last=$now; sleep 0.5; i=$((i + 1))
    done
    python3 -c "import os,sys; fd=os.open(sys.argv[1], os.O_CREAT|os.O_WRONLY, 0o644); os.fsync(fd); os.close(fd)" "$dir/.gbr_flush"; frc=$?
    t1=$(date +%s%3N)
    new=$(dmesg | grep -a "$pat" | tail -n +$((c0 + 1)))
    n() { printf '%s\n' "$new" | grep -ac "$1"; }
    echo "GBR-RESULT sites=$(printf '%s\n' "$new" | grep -ac .) bound=$(n P-BINVAL-BOUND) ctl=$(n P-BINVAL-UNBOUND-CTL) refused=$(n P-BINVAL-BIND-REFUSED) unused=$(n P-BINVAL-BIND-UNUSED) forced=$([ $frc = 0 ] && echo 1 || echo 0) waited_ms=$((t1 - t0)) holder=$(n 'site=dirshard-holder ') rmdir=$nrm/$nsd agfl_site=$(n 'site=agfl-userdata ') agfl_pop=$(( $(dmesg | grep -ac 'P-DBG-AGFL-POP-USERDATA ') - a0 )) agfl_write=$aw agfl_left=$aleft retire=$rt holds=$(( $(dmesg | grep -ac 'P-DBG-DIRSHARD-HOLDER-HOLD ') - h0 ))"
    printf '%s\n' "$new" | grep -a . | head -n 12 | cut -c1-230 | sed 's/^/GBR-LINE /'
    ;;
*)
    echo "GBR-ERROR unknown command $cmd"; exit 2 ;;
esac
