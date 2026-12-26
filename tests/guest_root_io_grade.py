#!/usr/bin/env python3
"""tests/guest_root_io_grade.py <lap evidence dir>...

Grades tests/guest_root_io_lap.sh's evidence for
D-8NETMESH-SUSTAINED-IO-GUEST-ROOT-JBD2-BLOCKED-30S-WITH-THE-HOST-NVME-IDLE: where a guest's root
disk write waited when its journal thread was reported blocked.

Reads, per lap directory: clock_<node>.txt (the guest's clock against the host's), grs_<node>.txt
(tests/guest_root_io_sampler.sh), kmsg_<node>.txt.gz (the guest's kernel log from the lap's
mark, uptime stamps) and host.txt (tests/guest_root_io_host_sampler.sh).  Prints:

  GRIO <node> samples= hung= disk= wr_lat_max_ms= fl_lat_max_ms= stuck_max_s= jbd2_d_max_s=
       dom_standstill_max_s= dom_wr_lat_max_ms= dom_fl_lat_max_ms=
    stuck_max_s: the longest run of samples with writes in flight on the guest's root disk and
      neither its completed writes nor its completed flushes moving.
    dom_standstill_max_s: the longest run, while the guest had writes in flight, of QEMU's
      completed-write and completed-flush counts for that domain both standing still.
  GRIO_HUNG <node> task= at_uptime= host_epoch= window_s= guest_inflight_w_max=
       guest_wr_done= guest_fl_done= guest_stuck_s= dom_wr_done= dom_fl_done= dom_standstill_s=
       dom_wr_lat_max_ms= dom_fl_lat_max_ms= host_disk_util_max= host_disk_await_max_ms=
       host_disk_inflight_max= qemu_d_samples= qemu_d_top=[...] held=host|guest|unclear
    one per 'INFO: task ... blocked for more than N seconds' line, over the N + 5 s before it.
    held=host: QEMU completed none of that domain's writes or flushes for at least 25 s of the
      window while the guest had writes in flight (the request was held below the guest).
    held=guest: QEMU kept completing that domain's requests (some completed in every 10 s of the
      window) while the guest's root disk completed nothing with writes in flight.
    held=unclear: anything else, or a window the samplers do not cover (named in why=).
  GRIO_SUM evidence= arm= nodes= sampled= hung_nodes= hung_tasks= held_host= held_guest=
       unclear= host_disk_util_max= host_disk_await_max_ms= worst_stuck=<node>:<s>

Exit 0 when every lap directory was read; 1 when one could not be (missing host samples).
"""
import gzip
import os
import re
import statistics
import sys

PAIR = re.compile(r"(\w+)=\[([^\]]*)\]")
HUNG = re.compile(r"^\[\s*(\d+\.\d+)\]\s+INFO: task (\S+):(\d+) blocked for more than (\d+) seconds")
KMSG_T = re.compile(r"^\[\s*(\d+\.\d+)\]")


def nums(s):
    out = []
    for x in s.split():
        try:
            out.append(int(x))
        except ValueError:
            return []
    return out


def read_clock(path):
    try:
        line = open(path).read().split("\n")[0]
    except OSError:
        return None
    m = re.search(r"host_before=([\d.]+) guest=([\d.]+) host_after=([\d.]+)", line)
    if not m:
        return None
    h0, g, h1 = (float(x) for x in m.groups())
    return g - (h0 + h1) / 2.0   # guest minus host


def read_guest(path):
    samples = []
    start = {}
    try:
        f = open(path, errors="replace")
    except OSError:
        return start, samples
    with f:
        for line in f:
            if line.startswith("GRS_START"):
                start = dict(re.findall(r"(\w+)=(\S+)", line))
            elif line.startswith("S "):
                p = line.split(None, 3)
                if len(p) < 4:
                    continue
                try:
                    ep, up = float(p[1]), float(p[2])
                except ValueError:
                    continue
                kv = dict(PAIR.findall(p[3]))
                samples.append({"ep": ep, "up": up, "disk": nums(kv.get("disk", "")),
                                "dif": nums(kv.get("disk_if", "")), "j": kv.get("jbd2", "- -")})
    return start, samples


def read_host(path):
    H, B, Q, HP = [], {}, {}, []
    setting = "-"
    try:
        f = open(path, errors="replace")
    except OSError:
        return None
    with f:
        for line in f:
            if line.startswith("H "):
                p = line.split(None, 2)
                try:
                    ep = float(p[1])
                except (IndexError, ValueError):
                    continue
                kv = dict(PAIR.findall(p[2] if len(p) > 2 else ""))
                H.append({"ep": ep, "disk": nums(kv.get("disk", "")), "dif": nums(kv.get("disk_if", "")),
                          "ddq": nums(kv.get("ddq", "")), "ddo": nums(kv.get("ddo", "")),
                          "wbt": nums(kv.get("wbt", "")), "dtasks": nums(kv.get("dtasks", ""))})
            elif line.startswith("HP "):
                m = re.search(r"host_us=(\d+)", line)
                if m:
                    HP.append(int(m.group(1)))
            elif line.startswith("GRH_START "):
                m = re.search(r"machine_slice_io_prio_class=(\S+)", line)
                setting = m.group(1) if m else "-"
                for key in ("nr_requests", "wbt_lat_usec"):
                    m = re.search(key + r"=(\S+)", line)
                    if m:
                        setting += f",{key}={m.group(1)}"
            elif line.startswith("B "):
                p = line.split()
                if len(p) < 3:
                    continue
                try:
                    ep = float(p[1])
                except ValueError:
                    continue
                kv = dict(x.split("=", 1) for x in p[3:] if "=" in x)
                try:
                    rec = {"ep": ep, "wr": int(kv["wr_reqs"]), "wt": int(kv["wr_times"]),
                           "fl": int(kv["fl_reqs"]), "ft": int(kv["fl_times"])}
                except (KeyError, ValueError):
                    continue
                B.setdefault(p[2], []).append(rec)
            elif line.startswith("Q "):
                p = line.split(None, 3)
                if len(p) < 4:
                    continue
                try:
                    ep = float(p[1])
                except ValueError:
                    continue
                m = re.search(r"stack=\[([^\]]*)\]", p[3])
                c = re.search(r"comm=(\S+)", p[3])
                Q.setdefault(p[2], []).append({"ep": ep, "stack": m.group(1) if m else "",
                                               "comm": c.group(1) if c else "-"})
    return {"H": H, "B": B, "Q": Q, "HP": HP, "setting": setting}


def sched_summary(H):
    """mq-deadline's per-class counts across the samples: max queued and max driver-owned per class
    (rt be idle), and how many samples held any rt request -- the proof a guests-rt lap's guest
    requests reached the real-time class."""
    if not any(len(h["ddq"]) >= 3 for h in H):
        return "ddq=-"
    qmax = [max((h["ddq"][i] for h in H if len(h["ddq"]) >= 3), default=0) for i in range(3)]
    omax = [max((h["ddo"][i] for h in H if len(h["ddo"]) >= 3), default=0) for i in range(3)]
    rt = sum(1 for h in H if (len(h["ddq"]) >= 3 and h["ddq"][0] > 0) or (len(h["ddo"]) >= 3 and h["ddo"][0] > 0))
    out = (f"queued_max_rt_be_idle={qmax[0]},{qmax[1]},{qmax[2]} owned_max_rt_be_idle={omax[0]},{omax[1]},{omax[2]} "
           f"samples_with_rt={rt}/{len(H)}")
    W = [h["wbt"] for h in H if len(h["wbt"]) >= 3]
    if W:
        # blk-wbt: its state (debugfs 'enabled': 1 on by default, 2 on by hand, 3 off by default, 4 off by hand --
        # wbt_lat_usec=0), the normal (sync/fsync write-back) depth's minimum, how many samples it sat at 1 or 2
        out += (f" wbt_state={W[-1][0]} wbt_normal_min={min(w[1] for w in W)} "
                f"wbt_normal_le2={sum(1 for w in W if w[1] <= 2)}/{len(W)}")
    return out


def read_hung(path):
    out = []
    try:
        f = gzip.open(path, "rt", errors="replace")
    except OSError:
        return out
    try:
        with f:
            for line in f:
                m = HUNG.match(line)
                if m:
                    out.append((float(m.group(1)), m.group(2) + ":" + m.group(3), int(m.group(4))))
    except (OSError, EOFError):
        pass
    return out


def guest_runs(samples):
    """Longest stuck run (writes in flight, no write or flush completion) and longest jbd2 D run."""
    stuck = best = 0.0
    jrun = jbest = 0.0
    for a, b in zip(samples, samples[1:]):
        dt = b["ep"] - a["ep"]
        if len(a["disk"]) >= 17 and len(b["disk"]) >= 17 and len(b["dif"]) >= 2:
            moved = (b["disk"][4] != a["disk"][4]) or (b["disk"][15] != a["disk"][15])
            if b["dif"][1] > 0 and not moved:
                stuck += dt
                best = max(best, stuck)
            else:
                stuck = 0.0
        st = b["j"].split()[0] if b["j"] else "-"
        if st == "D":
            jrun += dt
            jbest = max(jbest, jrun)
        else:
            jrun = 0.0
    return best, jbest


def lat_max(samples, n_i, t_i):
    best = 0.0
    for a, b in zip(samples, samples[1:]):
        if len(a["disk"]) > max(n_i, t_i) and len(b["disk"]) > max(n_i, t_i):
            dn = b["disk"][n_i] - a["disk"][n_i]
            dtk = b["disk"][t_i] - a["disk"][t_i]
            if dn > 0:
                best = max(best, dtk / dn)
    return best


def guest_inflight_at(samples, ep_guest):
    """writes in flight at the sample nearest a guest-clock instant"""
    if not samples:
        return None
    s = min(samples, key=lambda x: abs(x["ep"] - ep_guest))
    return s["dif"][1] if len(s["dif"]) >= 2 else None


def dom_standstill(brecs, samples, off, lo=None, hi=None):
    """longest run of B samples (host clock) with wr and fl both unchanged while the guest had
    writes in flight; also per-interval max mean latency of writes and flushes (ms)"""
    run = best = 0.0
    wl = fl = 0.0
    for a, b in zip(brecs, brecs[1:]):
        if lo is not None and (b["ep"] < lo or a["ep"] > hi):
            continue
        dt = b["ep"] - a["ep"]
        dw, df = b["wr"] - a["wr"], b["fl"] - a["fl"]
        if dw > 0:
            wl = max(wl, (b["wt"] - a["wt"]) / dw / 1e6)
        if df > 0:
            fl = max(fl, (b["ft"] - a["ft"]) / df / 1e6)
        inflight = guest_inflight_at(samples, b["ep"] + off) if off is not None else None
        if dw == 0 and df == 0 and inflight:
            run += dt
            best = max(best, run)
        else:
            run = 0.0
    return best, wl, fl


def host_disk(H, lo=None, hi=None):
    util = aw = 0.0
    infl = 0
    for a, b in zip(H, H[1:]):
        if lo is not None and (b["ep"] < lo or a["ep"] > hi):
            continue
        if len(a["disk"]) < 11 or len(b["disk"]) < 11:
            continue
        dt = b["ep"] - a["ep"]
        if dt <= 0:
            continue
        ios = (b["disk"][0] - a["disk"][0]) + (b["disk"][4] - a["disk"][4])
        ticks = (b["disk"][3] - a["disk"][3]) + (b["disk"][7] - a["disk"][7])
        util = max(util, (b["disk"][9] - a["disk"][9]) / (dt * 1000.0))
        if ios > 0:
            aw = max(aw, ticks / ios)
        if len(b["dif"]) >= 2:
            infl = max(infl, b["dif"][0] + b["dif"][1])
    return util, aw, infl


def read_probes(path):
    """grp_<node>.txt: 'PR <epoch> root_us=N' and 'PL <epoch> lun_us=N' (tests/guest_root_io_sampler.sh)."""
    pr, pl = [], []
    if not os.path.exists(path):
        return pr, pl
    for line in open(path, errors="replace"):
        f = line.split()
        if len(f) < 3:
            continue
        try:
            v = int(f[2].split("=", 1)[1])
        except (IndexError, ValueError):
            continue
        if f[0] == "PR":
            pr.append(v)
        elif f[0] == "PL":
            pl.append(v)
    return pr, pl


def probe_summary(vals):
    """count p50 p99 max (ms) and how many over 1 s and 30 s, from probe latencies in microseconds."""
    if not vals:
        return "n=0"
    s = sorted(vals)
    q = lambda p: s[min(len(s) - 1, int(p * (len(s) - 1)))] / 1000.0
    return (f"n={len(s)} p50_ms={q(0.5):.1f} p99_ms={q(0.99):.1f} max_ms={s[-1] / 1000.0:.1f} "
            f"over_1s={sum(1 for v in s if v > 1000000)} over_30s={sum(1 for v in s if v > 30000000)}")


def grade(ev):
    nodes = sorted(f[len("grs_"):-len(".txt")] for f in os.listdir(ev)
                   if f.startswith("grs_") and f.endswith(".txt"))
    probe_max = {"root": 0, "lun": 0}
    for n in nodes:
        pr, pl = read_probes(os.path.join(ev, f"grp_{n}.txt"))
        if pr or pl:
            print(f"GRIO_PROBE {n} root=[{probe_summary(pr)}]" + (f" lun=[{probe_summary(pl)}]" if pl else ""))
        probe_max["root"] = max([probe_max["root"]] + pr)
        probe_max["lun"] = max([probe_max["lun"]] + pl)
    print(f"GRIO_PROBE_SUM root_max_ms={probe_max['root'] / 1000.0:.1f} lun_max_ms={probe_max['lun'] / 1000.0:.1f}")
    host = read_host(os.path.join(ev, "host.txt"))
    arm = os.path.basename(ev.rstrip("/")).split("_")[1] if "_" in os.path.basename(ev.rstrip("/")) else "-"
    if host is None:
        print(f"GRIO_SUM evidence={ev} arm={arm} nodes={len(nodes)} sampled=- hung_nodes=- hung_tasks=- "
              f"held_host=- held_guest=- unclear=- host_disk_util_max=- host_disk_await_max_ms=- "
              f"worst_stuck=- why=no-host-samples")
        return False
    print(f"GRIO_SDA setting={host['setting']} {sched_summary(host['H'])}")
    # where QEMU's threads waited when the host sampler found them in D state: blk-wbt (rq_qos/wbt_wait), a
    # scheduler tag (blk_mq_get_tag), write-back completion (folio_wait_writeback), the device flush or XFS log
    wait = {"wbt": 0, "tag": 0, "writeback": 0, "flush": 0, "xfslog": 0, "other": 0}
    for recs in host["Q"].values():
        for r in recs:
            s = r["stack"]
            k = ("wbt" if "wbt_wait" in s else "tag" if "blk_mq_get_tag" in s else
                 "writeback" if "folio_wait_writeback" in s else "flush" if "blkdev_issue_flush" in s else
                 "xfslog" if "xlog_" in s else "other")
            wait[k] += 1
    print("GRIO_QSTACK d_samples=%d %s" % (sum(wait.values()), " ".join(f"{k}={v}" for k, v in wait.items())))
    # the host's own side of the shared disk: its fsync probe on /mxfs and its threads in D state
    dt = [h["dtasks"][0] for h in host["H"] if h["dtasks"]]
    print(f"GRIO_HOST probe=[{probe_summary(host['HP'])}] dtasks_max={max(dt) if dt else '-'} "
          f"dtasks_p50={sorted(dt)[len(dt) // 2] if dt else '-'}")
    sampled = hung_nodes = hung_tasks = 0
    held = {"host": 0, "guest": 0, "unclear": 0}
    worst = ("-", 0.0)
    for n in nodes:
        off = read_clock(os.path.join(ev, f"clock_{n}.txt"))
        start, S = read_guest(os.path.join(ev, f"grs_{n}.txt"))
        if S:
            sampled += 1
        hung = read_hung(os.path.join(ev, f"kmsg_{n}.txt.gz"))
        stuck, jd = guest_runs(S)
        if stuck > worst[1]:
            worst = (n, stuck)
        brecs = host["B"].get(n, [])
        dstill, dwl, dfl = dom_standstill(brecs, S, off)
        print(f"GRIO {n} samples={len(S)} hung={len(hung)} disk={start.get('disk', '-')} "
              f"wr_lat_max_ms={lat_max(S, 4, 7):.1f} fl_lat_max_ms={lat_max(S, 15, 16):.1f} "
              f"stuck_max_s={stuck:.1f} jbd2_d_max_s={jd:.1f} dom_standstill_max_s={dstill:.1f} "
              f"dom_wr_lat_max_ms={dwl:.1f} dom_fl_lat_max_ms={dfl:.1f} clock_off_s="
              f"{'-' if off is None else f'{off:.3f}'}")
        if hung:
            hung_nodes += 1
        for up, task, secs in hung:
            hung_tasks += 1
            why = []
            if not S or off is None:
                why.append("no-guest-samples-or-clock")
                print(f"GRIO_HUNG {n} task={task} at_uptime={up:.1f} host_epoch=- window_s={secs + 5} "
                      f"held=unclear why={','.join(why)}")
                held["unclear"] += 1
                continue
            d_up = statistics.median(s["ep"] - s["up"] for s in S)
            g_ep = up + d_up
            h_ep = g_ep - off
            lo, hi = h_ep - (secs + 5), h_ep
            win = [s for s in S if lo + off <= s["ep"] <= hi + off]
            if len(win) < 2 or win[0]["ep"] - off > lo + 5:
                why.append("guest-samples-do-not-cover-the-window")
            gi = max((s["dif"][1] for s in win if len(s["dif"]) >= 2), default=0)
            gw = (win[-1]["disk"][4] - win[0]["disk"][4]) if len(win) >= 2 and len(win[0]["disk"]) >= 17 else -1
            gf = (win[-1]["disk"][15] - win[0]["disk"][15]) if len(win) >= 2 and len(win[0]["disk"]) >= 17 else -1
            gstuck, _ = guest_runs(win)
            bw = [b for b in brecs if lo <= b["ep"] <= hi]
            if len(bw) < 2 or bw[0]["ep"] > lo + 5:
                why.append("host-samples-do-not-cover-the-window")
            dw = (bw[-1]["wr"] - bw[0]["wr"]) if len(bw) >= 2 else -1
            df = (bw[-1]["fl"] - bw[0]["fl"]) if len(bw) >= 2 else -1
            ds, wl, fl = dom_standstill(brecs, S, off, lo, hi)
            # QEMU completing something in every 10 s slice of the window
            slices_busy = True
            if len(bw) >= 2:
                t = lo
                while t < hi:
                    sl = [b for b in bw if t <= b["ep"] <= t + 10]
                    if len(sl) >= 2 and (sl[-1]["wr"] - sl[0]["wr"]) + (sl[-1]["fl"] - sl[0]["fl"]) == 0:
                        slices_busy = False
                    t += 10
            else:
                slices_busy = False
            util, aw, infl = host_disk(host["H"], lo, hi)
            qd = [q for q in host["Q"].get(n, []) if lo <= q["ep"] <= hi]
            tops = {}
            for q in qd:
                key = q["comm"] + ":" + "|".join(q["stack"].split("|")[:4])
                tops[key] = tops.get(key, 0) + 1
            top = "; ".join(f"{k} x{v}" for k, v in sorted(tops.items(), key=lambda kv: -kv[1])[:3])
            if why:
                verdict = "unclear"
            elif ds >= 25 and gi > 0:
                verdict = "host"
            elif slices_busy and gstuck >= 25:
                verdict = "guest"
            else:
                verdict = "unclear"
            held[verdict] += 1
            print(f"GRIO_HUNG {n} task={task} at_uptime={up:.1f} host_epoch={h_ep:.1f} window_s={secs + 5} "
                  f"guest_inflight_w_max={gi} guest_wr_done={gw} guest_fl_done={gf} guest_stuck_s={gstuck:.1f} "
                  f"dom_wr_done={dw} dom_fl_done={df} dom_standstill_s={ds:.1f} dom_wr_lat_max_ms={wl:.1f} "
                  f"dom_fl_lat_max_ms={fl:.1f} host_disk_util_max={util:.3f} host_disk_await_max_ms={aw:.1f} "
                  f"host_disk_inflight_max={infl} qemu_d_samples={len(qd)} qemu_d_top=[{top}] held={verdict}"
                  + (f" why={','.join(why)}" if why else ""))
    util, aw, infl = host_disk(host["H"])
    print(f"GRIO_SUM evidence={ev} arm={arm} nodes={len(nodes)} sampled={sampled} hung_nodes={hung_nodes} "
          f"hung_tasks={hung_tasks} held_host={held['host']} held_guest={held['guest']} "
          f"unclear={held['unclear']} host_disk_util_max={util:.3f} host_disk_await_max_ms={aw:.1f} "
          f"host_disk_inflight_max={infl} worst_stuck={worst[0]}:{worst[1]:.1f}")
    return True


def main(argv):
    if len(argv) < 2:
        print(__doc__.strip().split("\n")[0])
        return 2
    ok = True
    for ev in argv[1:]:
        ok = grade(ev) and ok
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
