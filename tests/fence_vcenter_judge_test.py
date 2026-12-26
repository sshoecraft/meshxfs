#!/usr/bin/env python3
"""tests/fence_vcenter_judge_test.py -- the vCenter fence helper's death judgement, offline.

tools/mxfs_fence_vcenter.py decides from vCenter's state whether a boot of a node has ended.  In the strict modes
(check-reset / fence-reset, the module's vcenter_fence_reset_only=1, the default) a boot ends ONLY on vCenter's record
of a hard end of its VM: poweredOff read with the VM and its ESXi host connected, a power-off the attempt asked for
completing, or a VmPoweredOffEvent / VmPoweredOnEvent / DrsVmPoweredOnEvent / VmResettingEvent on that VM with an
event key AND a vCenter createdTime after the anchor (vCenter's newest event key and clock, read from inside a boot
when it tagged) of that boot or of a later boot of the VM.  A later boot's tag alone is never evidence (a warm
reboot keeps the old boot's queued I/O); neither is a guest reboot event, an event on another VM, an unanchored
entry, or any event once vCenter's newest key is below a key in the log (an event store restored backwards).
fence-reset power-CYCLES a peer's VM (certified on the power-off task's success, powered on after the report; a VM
found already off is left off) and, for this node's own earlier boot, writes a reset intent with a fresh anchor and
asks vCenter to reset this VM -- never twice from one boot, never past RESET_STRIKES earlier boots whose reset
produced no event.  The legacy modes (check / fence, the =0 control) still take any later boot's tag.

No vCenter and no pyVmomi: the helper's vCenter reads (inventory, field keys, latest event key, event query, BIOS
UUID, own identity) are stubbed with fabricated objects shaped as the helper reads them.  Exit 0 when every case
holds, 1 otherwise.  Runs anywhere python3 runs.  It exercises the helper only; the kernel's acceptance of its
report (dlm/v5_mount.c v5_shared_boot_ended, dlm/disklock.c mxfs_disklock_cert_method_ok) is not reached here.
"""
import importlib.util
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("fenceh", os.path.join(HERE, "..", "tools", "mxfs_fence_vcenter.py"))
h = importlib.util.module_from_spec(spec)
spec.loader.exec_module(h)

fails = 0
total = 0


def check(name, ok, got=""):
    global fails, total
    total += 1
    fails += not ok
    print("%s %-78s %s" % ("PASS" if ok else "FAIL", name, got))


class CV:
    def __init__(self, key, value):
        self.key = key
        self.value = value


class HostRT:
    def __init__(self, conn):
        self.connectionState = conn


class Host:
    def __init__(self, moid, conn="connected"):
        self._moId = moid
        self.runtime = HostRT(conn)


class Snap:
    def __init__(self, state):
        self.state = state
        self.childSnapshotList = []


class SnapTree:
    def __init__(self, state):
        self.rootSnapshotList = [Snap(state)]


class Task:
    def __init__(self, state="success", msg=""):
        self.info = type("I", (), {"state": state,
                                   "error": type("E", (), {"msg": msg})() if msg else None})()


class Obj:
    """A VM managed object: records the power operations asked of it."""
    def __init__(self, name, off_state="success", reset_state="success"):
        self.name = name
        self.calls = []
        self.off_state = off_state
        self.reset_state = reset_state

    def PowerOffVM_Task(self):
        self.calls.append("off")
        return Task(self.off_state, "" if self.off_state == "success" else "refused")

    def PowerOnVM_Task(self):
        self.calls.append("on")
        return Task()

    def ResetVM_Task(self):
        self.calls.append("reset")
        return Task(self.reset_state, "" if self.reset_state == "success" else "no permission")


KEYS = {h.FIELD_HOST: 1, h.FIELD_BOOT: 2, h.FIELD_BOOTLOG: 3}
A, B, C, D = "a" * 32, "b" * 32, "c" * 32, "d" * 32
TA, KA = 1_000_000.0, 500        # boot A's vCenter anchor: clock, newest event key
TB, KB = 1_000_400.0, 540        # boot B's (a later boot of the same VM)


def ent(boot, t, k, intent=False, host="host-11"):
    return {"boot": boot, "t": t, "host": host, "k": k, "intent": intent}


def log(*entries):
    return h.format_log(list(entries))


LOG_BA = log(ent(B, TB, KB), ent(A, TA, KA))


def vm(tag, blog, power="poweredOn", conn="connected", hconn="connected", obj=None, uuid="peer-uuid", hostname="peerhost"):
    return {"obj": obj or Obj("peer"), "runtime.powerState": power, "runtime.connectionState": conn,
            "runtime.host": Host("host-11", hconn), "config.uuid": uuid, "name": "vm",
            "config.instanceUuid": "i-" + uuid,
            "customValue": [CV(1, hostname), CV(2, tag), CV(3, blog)], "snapshot": None}


# the vCenter reads the strict judgement makes, stubbed per case
STATE = {"latest": 600, "events": []}
h.latest_key = lambda si: STATE["latest"]
h.query_events = lambda si, v: [(n, k, t, v["obj"] if tgt is None else tgt) for n, k, t, tgt in STATE["events"]]


def strict(v, boot=A, latest=600, events=()):
    STATE["latest"] = latest
    STATE["events"] = list(events)
    return h.judge_strict(None, v, KEYS, boot)


# ---- judge_strict --------------------------------------------------------------------------------------------
OTHER = Obj("other")
CASES = [
    ("powered off, VM and host connected", vm(B, LOG_BA, "poweredOff"), (), 600, "POWERED_OFF"),
    ("powered off, VM disconnected (last-known state)", vm(B, LOG_BA, "poweredOff", conn="disconnected"), (), 600, None),
    ("powered off, VM orphaned", vm(B, LOG_BA, "poweredOff", conn="orphaned"), (), 600, None),
    ("powered off, ESXi host notResponding", vm(B, LOG_BA, "poweredOff", hconn="notResponding"), (), 600, None),
    ("warm reboot: B tagged, no hard-end event (kexec)", vm(B, LOG_BA), (), 600, None),
    ("A still tagged, no event (running)", vm(A, log(ent(A, TA, KA))), (), 600, None),
    ("power-on after A's anchor (cold or HA restart)", vm(B, LOG_BA),
     [("VmPoweredOnEvent", KA + 10, TA + 30, None)], 600, "HARD_END_EVENT"),
    ("DRS power-on after A's anchor", vm(B, LOG_BA), [("DrsVmPoweredOnEvent", KA + 10, TA + 30, None)], 600,
     "HARD_END_EVENT"),
    ("reset after A's anchor", vm(B, LOG_BA), [("VmResettingEvent", KA + 1, TA + 1, None)], 600, "HARD_END_EVENT"),
    ("power-off event after A's anchor, VM on again", vm(B, LOG_BA), [("VmPoweredOffEvent", KA + 5, TA + 9, None)],
     600, "HARD_END_EVENT"),
    ("guest reboot event after A's anchor (warm)", vm(B, LOG_BA), [("VmGuestRebootEvent", KA + 5, TA + 9, None)],
     600, None),
    ("power-on with key after A's but createdTime before (clock went back)", vm(B, LOG_BA),
     [("VmPoweredOnEvent", KA + 10, TA - 30, None)], 600, None),
    ("power-on createdTime after A's but key before (late-recorded)", vm(B, LOG_BA),
     [("VmPoweredOnEvent", KA - 10, TA + 30, None)], 600, None),
    ("power-on at exactly A's anchor key", vm(B, LOG_BA), [("VmPoweredOnEvent", KA, TA + 30, None)], 600, None),
    ("power-on of ANOTHER VM after A's anchor", vm(B, LOG_BA), [("VmPoweredOnEvent", KA + 10, TA + 30, OTHER)],
     600, None),
    ("event store rolled back (newest key below the log's)", vm(B, LOG_BA),
     [("VmPoweredOnEvent", KA + 10, TA + 30, None)], KB - 1, None),
    ("A not in the boot log", vm(B, log(ent(B, TB, KB))), [("VmPoweredOnEvent", KA + 10, TA + 30, None)], 600, None),
    ("A unanchored, no later anchor", vm(B, log(ent(B, None, None), ent(A, None, None))),
     [("VmPoweredOnEvent", KA + 10, TA + 30, None)], 600, None),
    ("A unanchored, event after later boot B's anchor", vm(B, log(ent(B, TB, KB), ent(A, None, None))),
     [("VmResettingEvent", KB + 3, TB + 3, None)], 600, "HARD_END_EVENT"),
    ("A unanchored, event only between A and B's anchor", vm(B, log(ent(B, TB, KB), ent(A, None, None))),
     [("VmResettingEvent", KB - 3, TB - 3, None)], 600, None),
    ("older helper's log ('<boot>@<stamp>@<host>' entries)",
     vm(B, "%s@%d@host-11;%s@%d@host-11" % (B, 1000400, A, 1000000)),
     [("VmPoweredOnEvent", 999999, 2e9, None)], 10 ** 7, None),
    ("event after B's anchor ends A too (B later than A)", vm(C, log(ent(C, TB + 99, KB + 99), ent(B, TB, KB),
                                                                 ent(A, TA, KA))),
     [("VmResettingEvent", KB + 9, TB + 9, None)], 700, "HARD_END_EVENT"),
    ("event after a LATER boot's anchor does not end... a boot newer than it", vm(C, log(ent(C, TB + 99, KB + 99),
                                                                                        ent(B, TB, KB))),
     [("VmResettingEvent", KA + 9, TA + 9, None)], 700, None),
    ("suspended (not powered off), no event", vm(B, LOG_BA, power="suspended"), (), 600, None),
]
for name, v, events, latest, want in CASES:
    boot = B if "newer than it" in name else A
    got, why = strict(v, boot, latest, events)
    check("strict: " + name, got == want, "-> %s (%s)" % (got, why))

got, why = strict(vm(B, LOG_BA))
check("strict: a warm reboot's reason names it 'booted again, not ended:'", why.startswith("booted again, not ended:"),
      why)

# ---- legacy judge (the =0 control) ---------------------------------------------------------------------------
LEG = [
    ("legacy: booted again", vm(B, LOG_BA), "BOOTED_AGAIN"),
    ("legacy: memory snapshot held", dict(vm(B, LOG_BA), snapshot=SnapTree("poweredOn")), None),
    ("legacy: A still tagged", vm(A, LOG_BA), None),
    ("legacy: powered off", vm(B, LOG_BA, "poweredOff"), "POWERED_OFF"),
]
for name, v, want in LEG:
    got, why = h.judge(v, KEYS, A, False)
    check(name, got == want, "-> %s" % got)


# ---- do_check: peer and own, act and not ---------------------------------------------------------------------
class Fields:
    def __init__(self, store):
        self.field = []
        self.store = store

    def SetField(self, entity, key, value):
        for cv in self.store[entity]["customValue"]:
            if cv.key == key:
                cv.value = value
                return
        self.store[entity]["customValue"].append(CV(key, value))


class Content:
    def __init__(self, store):
        self.customFieldsManager = Fields(store)


class SI:
    def __init__(self, t=2_000_000.0):
        self.t = t

    def CurrentTime(self):
        import datetime
        return datetime.datetime.fromtimestamp(self.t, datetime.timezone.utc)


OWN_UUID = "11111111-2222-3333-4444-555555555555"
h.bios_uuid = lambda: (OWN_UUID, OWN_UUID)
h.field_keys = lambda content, create: dict(KEYS)
h.wait_task = lambda task: (str(task.info.state), task.info.error.msg if task.info.error else "", 0.1)
h.note = lambda msg: None
h.mounted_mxfs = lambda: ""


def run_check(v, boot, act, events=(), latest=600, cur=C):
    store = {v["obj"]: v}
    h.inventory = lambda si: (Content(store), [v])
    h.own_identity = lambda: ("victimhost", cur)
    STATE["latest"] = latest
    STATE["events"] = list(events)
    return h.do_check(SI(), "victimhost", boot, act, True)


# peer, warm reboot, act: power cycle
p = vm(B, LOG_BA, hostname="victimhost")
out, after = run_check(p, A, True)
check("peer warm reboot, act: power-off asked, certified POWERED_OFF",
      out.get("RESULT") == "ENDED" and out.get("HOW") == "POWERED_OFF" and p["obj"].calls == ["off"], str(out))
check("peer warm reboot: before-it text kept", "(before it: booted again, not ended:" in out.get("DETAIL", ""),
      out.get("DETAIL", ""))
ran = after is not None
if after:
    after()
check("peer power cycle: powered on again after the report", ran and p["obj"].calls == ["off", "on"],
      str(p["obj"].calls))

# peer, act=0: nothing done
p = vm(B, LOG_BA, hostname="victimhost")
out, after = run_check(p, A, False)
check("peer warm reboot, check only: RUNNING, nothing asked", out.get("RESULT") == "RUNNING" and not p["obj"].calls
      and after is None, str(out))

# peer already off: certified, left off
p = vm(B, LOG_BA, "poweredOff", hostname="victimhost")
out, after = run_check(p, A, True)
check("peer already off: certified, not powered on", out.get("HOW") == "POWERED_OFF" and not p["obj"].calls
      and after is None, str(out))

# peer cold restart: event, no action
p = vm(B, LOG_BA, hostname="victimhost")
out, after = run_check(p, A, True, [("VmPoweredOnEvent", KA + 10, TA + 30, None)])
check("peer cold restart: HARD_END_EVENT, VM untouched", out.get("HOW") == "HARD_END_EVENT" and not p["obj"].calls
      and after is None, str(out))

# peer, power-off task fails, VM still on
p = vm(B, LOG_BA, hostname="victimhost", obj=Obj("peer", off_state="error"))
out, after = run_check(p, A, True)
check("peer power-off task fails, VM on: RUNNING, not powered on", out.get("RESULT") == "RUNNING" and after is None
      and p["obj"].calls == ["off"], str(out))

# own earlier boot, cold restart: certified from the power-on event
OWN_LOG = log(ent(C, TB + 50, KB + 50), ent(A, TA, KA))
o = vm(C, OWN_LOG, uuid=OWN_UUID, hostname="victimhost", obj=Obj("own"))
out, after = run_check(o, A, True, [("VmPoweredOnEvent", KA + 10, TA + 30, None)])
check("own earlier boot after a power-on: HARD_END_EVENT, no reset", out.get("HOW") == "HARD_END_EVENT"
      and not o["obj"].calls, str(out))

# own earlier boot, warm (no event), act=0: RUNNING, nothing
o = vm(C, OWN_LOG, uuid=OWN_UUID, hostname="victimhost", obj=Obj("own"))
out, after = run_check(o, A, False)
check("own earlier boot warm, check only: RUNNING, no reset", out.get("RESULT") == "RUNNING" and not o["obj"].calls,
      str(out))

# own earlier boot, warm, act: intent written with a fresh anchor, then reset asked
o = vm(C, OWN_LOG, uuid=OWN_UUID, hostname="victimhost", obj=Obj("own", reset_state="error"))
out, after = run_check(o, A, True, latest=777)
newlog = h.parse_log(o["customValue"][2].value)
check("own earlier boot warm, act: reset asked once", o["obj"].calls == ["reset"], str(o["obj"].calls))
check("own self-reset: intent and fresh anchor on this boot's entry before the reset",
      newlog[0]["boot"] == C and newlog[0]["intent"] and newlog[0]["k"] == 777 and newlog[0]["t"] == 2_000_000.0,
      str(newlog[0]))
check("own self-reset that did not happen: RUNNING, never ENDED", out.get("RESULT") == "RUNNING", str(out))

# the same boot asks again: refused (the intent is on its entry)
out, after = run_check(o, A, True, latest=778)
check("own: this boot already asked, still runs: not asked again", o["obj"].calls == ["reset"]
      and out.get("RESULT") == "RUNNING", out.get("DETAIL", ""))

# the next boot after a reset: the reset event certifies both earlier boots
D_LOG = log(ent(D, TB + 200, 800), ent(C, 2_000_000.0, 777, intent=True), ent(A, TA, KA))
o = vm(D, D_LOG, uuid=OWN_UUID, hostname="victimhost", obj=Obj("own"))
for victim in (C, A):
    out, after = run_check(o, victim, True, [("VmResettingEvent", 779, 2_000_001.0, None)], latest=900, cur=D)
    check("next boot after the reset: own earlier boot %s certified by the reset event" % victim[0],
          out.get("HOW") == "HARD_END_EVENT" and not o["obj"].calls, str(out))

# strikes: two earlier boots asked and no event followed: refused
S_LOG = log(ent(D, TB + 300, 900), ent(C, TB + 200, 800, intent=True), ent(B, TB + 100, 700, intent=True),
            ent(A, TA, KA))
o = vm(D, S_LOG, uuid=OWN_UUID, hostname="victimhost", obj=Obj("own"))
out, after = run_check(o, A, True, latest=950, cur=D)
check("own: %d earlier boots asked with no reset event: refused, no reset" % h.RESET_STRIKES,
      not o["obj"].calls and out.get("RESULT") == "RUNNING" and "operator" in out.get("DETAIL", ""),
      out.get("DETAIL", ""))

# one strike only: asked again
S1_LOG = log(ent(D, TB + 300, 900), ent(C, TB + 200, 800, intent=True), ent(A, TA, KA))
o = vm(D, S1_LOG, uuid=OWN_UUID, hostname="victimhost", obj=Obj("own", reset_state="error"))
out, after = run_check(o, A, True, latest=950, cur=D)
check("own: one earlier boot asked with no event: this boot asks once", o["obj"].calls == ["reset"], str(out))

# another MXFS volume mounted on this node: no reset
o = vm(C, OWN_LOG, uuid=OWN_UUID, hostname="victimhost", obj=Obj("own"))
h.mounted_mxfs = lambda: "/mnt/other"
out, after = run_check(o, A, True)
h.mounted_mxfs = lambda: ""
check("own earlier boot while another MXFS volume is mounted here: no reset", not o["obj"].calls
      and out.get("RESULT") == "RUNNING" and "/mnt/other" in out.get("DETAIL", ""), out.get("DETAIL", ""))

# own earlier boot not in the log: no reset, operator
o = vm(C, log(ent(C, TB, KB)), uuid=OWN_UUID, hostname="victimhost", obj=Obj("own"))
out, after = run_check(o, A, True)
check("own earlier boot not in the log: no reset", not o["obj"].calls and out.get("RESULT") == "RUNNING",
      out.get("DETAIL", ""))

# own VM disconnected: no anchor, no reset
o = vm(C, OWN_LOG, uuid=OWN_UUID, hostname="victimhost", obj=Obj("own"), hconn="disconnected")
out, after = run_check(o, A, True)
check("own earlier boot, host disconnected: no anchor, no reset", not o["obj"].calls
      and out.get("RESULT") == "RUNNING", out.get("DETAIL", ""))

# own VM reads powered off while running: never ENDED
o = vm(C, OWN_LOG, "poweredOff", uuid=OWN_UUID, hostname="victimhost", obj=Obj("own"))
out, after = run_check(o, A, True)
check("own VM reads poweredOff: RUNNING, never certified", out.get("RESULT") == "RUNNING" and not o["obj"].calls,
      str(out))

# legacy own: never ended, never powered off
o = vm(C, OWN_LOG, uuid=OWN_UUID, hostname="victimhost", obj=Obj("own"))
store = {o["obj"]: o}
h.inventory = lambda si: (Content(store), [o])
out, after = h.do_check(SI(), "victimhost", A, True, False)
check("legacy own: RUNNING, untouched", out.get("RESULT") == "RUNNING" and not o["obj"].calls, str(out))


# ---- do_arm: the anchor ---------------------------------------------------------------------------------------
def run_arm(v, boot, latest):
    store = {v["obj"]: v}
    h.inventory = lambda si: (Content(store), [v])
    STATE["latest"] = latest
    return h.do_arm(SI(3_000_000.0), "victimhost", boot)


o = vm(A, log(ent(A, TA, KA)), uuid=OWN_UUID, hostname="victimhost", obj=Obj("own"))
out = run_arm(o, B, 1234)
e = h.parse_log(o["customValue"][2].value)
check("arm: new boot entry first, anchored at vCenter's clock and newest key",
      out.get("RESULT") == "ARMED" and e[0]["boot"] == B and e[0]["k"] == 1234 and e[0]["t"] == 3_000_000.0
      and e[1]["boot"] == A, str(e[:2]))
o["runtime.host"] = Host("host-11", "disconnected")
out = run_arm(o, B, 1300)
e = h.parse_log(o["customValue"][2].value)
check("arm again while disconnected: keeps this boot's earlier anchor", e[0]["k"] == 1234 and len(e) == 2, str(e[:2]))
o2 = vm("", "", uuid=OWN_UUID, hostname="victimhost", obj=Obj("own"), hconn="disconnected")
out = run_arm(o2, C, 1400)
e = h.parse_log(o2["customValue"][2].value)
check("arm while disconnected, no earlier anchor: entry unanchored, ARMED with a note",
      e[0]["k"] is None and out.get("RESULT") == "ARMED" and "no vCenter anchor" in out.get("DETAIL", ""), str(out))
many = log(*[ent("%032x" % i, TA + i, KA + i) for i in range(12)])
check("boot log keeps the newest %d entries" % h.BOOTLOG_KEEP, len(h.parse_log(many)) == h.BOOTLOG_KEEP)


# ---- main(): the report, then the power cycle's power-on, even when the report cannot be written ----------------
import tempfile

calls = []
h.read_conf = lambda: {}
h.connect = lambda conf: object()
h.do_check = lambda si, host, boot, act, strict: ({"RESULT": "ENDED", "HOW": "POWERED_OFF"},
                                                  lambda: calls.append("on"))
sys.modules.setdefault("pyVim", type(sys)("pyVim"))
pc = type(sys)("pyVim.connect")
pc.Disconnect = lambda si: calls.append("disconnect")
sys.modules["pyVim.connect"] = pc
with tempfile.TemporaryDirectory() as td:
    rp = os.path.join(td, "report")
    h.main(["helper", "n1", "fence-reset", "h", "b", rp])
    text = open(rp).read()
    check("main: report written, then the power-on, then disconnect",
          "RESULT=ENDED" in text and text.rstrip().endswith(h.END_MARK) and calls == ["on", "disconnect"], str(calls))
    calls.clear()
    h.main(["helper", "n2", "fence-reset", "h", "b", os.path.join(td, "no-such-dir", "report")])
    check("main: report undeliverable (module stopped waiting): the power-on still runs",
          calls == ["on", "disconnect"], str(calls))
    calls.clear()

    def boom(si, host, boot, act, strict):
        raise RuntimeError("vCenter went away")
    h.do_check = boom
    h.main(["helper", "n3", "fence-reset", "h", "b", rp])
    text = open(rp).read()
    check("main: a failure is reported RUNNING, no HOW, nothing powered on",
          "RESULT=RUNNING" in text and "HOW=" not in text and "on" not in calls, text.replace("\n", "|"))

print("RESULT: %s cases=%d fails=%d" % ("PASS" if not fails else "FAIL", total, fails))
sys.exit(1 if fails else 0)
