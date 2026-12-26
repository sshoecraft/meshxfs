#!/usr/bin/python3
#
# mxfs_fence_vcenter.py — the shared attachment's vCenter fence helper
#
# docs/shared-disk-attachment.md, fence=vcenter.  The mxfs module runs this
# node-local helper (installed as /usr/sbin/mxfs_fence_vcenter.py) and waits,
# bounded, for its report:
#
#   mxfs_fence_vcenter.py <nonce> <mode> <host> <boot> <report-path>
#
#   arm    tag this node's own VM, found by its BIOS UUID, with the custom
#          attributes mxfs.host=<host> and mxfs.boot=<boot>, and record this
#          boot in mxfs.bootlog with its vCenter anchor (below).  RESULT=ARMED,
#          or REFUSED when vCenter cannot be reached, no VM or more than one VM
#          has this BIOS UUID, another VM already carries mxfs.host=<host> (a
#          clone that kept /etc/machine-id), or the VM has a snapshot that
#          holds its memory (reverting one resumes an old boot alive).
#   check, fence
#          the legacy modes (the module's vcenter_fence_reset_only=0, a
#          same-build control, never a shipped setting): the VM tagged mxfs.host=
#          <host> powered off (HOW=POWERED_OFF) or tagged by a later boot
#          (HOW=BOOTED_AGAIN) ends <boot>.  A warm reboot (kexec, a kdump crash
#          kernel) passes that test with the old boot's queued I/O still live.
#          fence powers a VM still running that boot off first.
#   check-reset, fence-reset
#          the strict modes (vcenter_fence_reset_only=1, the default).  <boot>
#          has ended only on vCenter's record of a HARD end of the VM:
#            POWERED_OFF     the VM reads poweredOff with the VM and its ESXi host
#                            connected (a disconnected host's power state is a
#                            last-known value), or a power-off this attempt
#                            asked for completed;
#            HARD_END_EVENT  a VmPoweredOffEvent, VmPoweredOnEvent,
#                            DrsVmPoweredOnEvent or VmResettingEvent on that VM
#                            recorded AFTER the anchor of that boot or of a later
#                            boot of the same VM (below).  Never a guest reboot
#                            event, never runtime.bootTime, never a tag alone.
#          fence-reset, when neither holds:
#            a peer's VM   is power-CYCLED: powered off, certified on the task's
#                          success (or a connected poweredOff read back), then
#                          powered on again after the report, so the peer comes
#                          back by itself.  A VM found already off is certified
#                          and left off: it was not this helper that removed it.
#            this node's   own earlier boot: the helper asks vCenter to hard-reset
#                          THIS VM (ResetVM_Task), after writing that intent with
#                          a fresh anchor into this boot's log entry.  The next
#                          boot then certifies every earlier boot from the reset's
#                          event.  Never twice from one boot, never while this
#                          node has any MXFS volume mounted (the module also
#                          refuses it once this mount is up), and never after
#                          RESET_STRIKES earlier boots asked and no event came.
#
# THE ANCHOR.  Each bootlog entry is '<boot>@<T>@<ESXi host>@<K>@<flags>':
# T = vCenter's ServiceInstance.CurrentTime() and K = vCenter's newest event key
# (eventManager.latestEvent), both read from inside that boot, ONLY while the VM
# and its ESXi host read connected; otherwise 'x' (that entry orders nothing).
# An event counts only with key > K AND createdTime > T: one clock, vCenter's,
# and its event sequence.  Connected at the anchor means vCenter has already
# processed the host's reconnect, so an event it records late for an action
# before the anchor is stamped before T.  flags: 'R' = this boot asked vCenter
# to reset its VM.  An event after a LATER boot's anchor ends an earlier boot
# too: one kernel runs in a VM, so the earlier kernel had stopped before the
# later boot ran, and the hard end killed whatever the earlier one had queued.
# vCenter's newest key below a key in the log means its event store went back
# (a restore): events are then no evidence at all.
#
# The report is KEY=value lines (NONCE, MODE, RESULT, HOW, VM, POWER,
# VM_BOOT, DETAIL) and the end mark MXFS-FENCEH-END, written to <report-path>
# (/proc/fs/mxfs/fence_report) in one write.  The module parses it and judges
# nothing but those fields; a helper that cannot answer reports why and is
# never taken as evidence.  A power-on that completes a cycle runs after the
# report is written and is logged to syslog.
#
# Configuration, /etc/mxfs/vcenter.conf (root-owned):
#   server=<vCenter address>
#   user=<account>          privileges: read VMs and events, set a custom
#                           attribute, define one (first use only), power a VM
#                           off, on, and reset it
#   password_file=<path>    the password alone, root-owned, mode 0600
#   insecure=1              optional: skip vCenter's certificate check
#
# Needs pyVmomi (python3-pyvmomi, or pip install pyvmomi).
#
import os
import socket
import ssl
import sys
import time

CONF = "/etc/mxfs/vcenter.conf"
FIELD_HOST = "mxfs.host"
FIELD_BOOT = "mxfs.boot"
FIELD_BOOTLOG = "mxfs.bootlog"
BOOTLOG_KEEP = 8
# the event types that record a hard end of a VM's running boot; matched by
# exact type name, never by a parent class
HARD_END_TYPES = ("VmPoweredOffEvent", "VmPoweredOnEvent", "DrsVmPoweredOnEvent",
                  "VmResettingEvent")
# earlier boots that asked for a reset with no event after: past this many, a
# person decides (vCenter's event pipeline is not recording resets)
RESET_STRIKES = 2
END_MARK = "MXFS-FENCEH-END"
# Each vCenter call is bounded by this socket timeout; the module's own bound
# on the whole upcall (fence_vcenter_timeout_ms, 60 s) covers a login, one
# inventory read, an event query, a power-off task and the read after it.
CALL_TIMEOUT_S = 20
POWEROFF_WAIT_S = 30


def report(path, fields):
    lines = "".join("%s=%s\n" % (k, str(v).replace("\n", " ")) for k, v in fields.items())
    with open(path, "w") as f:
        f.write(lines + END_MARK + "\n")


def note(msg):
    try:
        import syslog
        syslog.syslog(syslog.LOG_WARNING, "mxfs_fence_vcenter: " + msg)
    except Exception:
        pass


def read_conf():
    conf = {}
    st = os.stat(CONF)
    if st.st_uid != 0:
        raise RuntimeError("%s is not owned by root" % CONF)
    with open(CONF) as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            conf[k.strip()] = v.strip()
    for k in ("server", "user", "password_file"):
        if not conf.get(k):
            raise RuntimeError("%s has no %s=" % (CONF, k))
    pst = os.stat(conf["password_file"])
    if pst.st_uid != 0 or pst.st_mode & 0o077:
        raise RuntimeError("%s must be root-owned and mode 0600" % conf["password_file"])
    with open(conf["password_file"]) as f:
        conf["password"] = f.read().strip()
    return conf


def bios_uuid():
    with open("/sys/class/dmi/id/product_uuid") as f:
        u = f.read().strip().lower()
    # SMBIOS before 2.6 stores the first three fields little-endian, and a
    # kernel reading such a table prints them swapped from what vSphere shows.
    p = u.split("-")
    if len(p) != 5:
        return u, u

    def swap(h):
        return "".join(reversed([h[i:i + 2] for i in range(0, len(h), 2)]))
    return u, "-".join([swap(p[0]), swap(p[1]), swap(p[2]), p[3], p[4]])


def connect(conf):
    from pyVim.connect import SmartConnect
    socket.setdefaulttimeout(CALL_TIMEOUT_S)
    ctx = ssl.create_default_context()
    if conf.get("insecure") == "1":
        ctx = ssl._create_unverified_context()
    return SmartConnect(host=conf["server"], user=conf["user"],
                        pwd=conf["password"], sslContext=ctx)


def inventory(si):
    """Every VM with the properties the decisions read, in one collector call."""
    from pyVmomi import vim, vmodl
    content = si.RetrieveContent()
    view = content.viewManager.CreateContainerView(content.rootFolder,
                                                   [vim.VirtualMachine], True)
    try:
        props = ["name", "config.uuid", "config.instanceUuid",
                 "runtime.powerState", "runtime.connectionState", "runtime.host",
                 "customValue", "snapshot"]
        spec = vmodl.query.PropertyCollector.FilterSpec(
            objectSet=[vmodl.query.PropertyCollector.ObjectSpec(
                obj=view, skip=True,
                selectSet=[vmodl.query.PropertyCollector.TraversalSpec(
                    name="t", path="view", skip=False,
                    type=vim.view.ContainerView)])],
            propSet=[vmodl.query.PropertyCollector.PropertySpec(
                type=vim.VirtualMachine, pathSet=props)])
        out = content.propertyCollector.RetrieveContents([spec])
    finally:
        view.Destroy()
    vms = []
    for oc in out:
        d = {"obj": oc.obj}
        for p in oc.propSet:
            d[p.name] = p.val
        vms.append(d)
    return content, vms


def field_keys(content, create):
    from pyVmomi import vim
    cfm = content.customFieldsManager
    keys = {}
    for f in cfm.field or []:
        if f.name in (FIELD_HOST, FIELD_BOOT, FIELD_BOOTLOG) and \
                f.managedObjectType in (None, vim.VirtualMachine):
            keys[f.name] = f.key
    for name in (FIELD_HOST, FIELD_BOOT, FIELD_BOOTLOG):
        if name not in keys and create:
            keys[name] = cfm.AddCustomFieldDef(name=name, moType=vim.VirtualMachine).key
    return keys


def value_of(vm, key):
    if key is None:
        return ""
    for cv in vm.get("customValue") or []:
        if cv.key == key:
            return cv.value
    return ""


def memory_snapshot(vm):
    """A snapshot taken powered on holds the VM's memory: reverting to it
    resumes the boot that was running then, alive, whatever came after."""
    snap = vm.get("snapshot")
    stack = list(snap.rootSnapshotList) if snap else []
    while stack:
        s = stack.pop()
        if str(s.state) == "poweredOn":
            return True
        stack.extend(s.childSnapshotList or [])
    return False


def vm_name(vm):
    return "%s (%s)" % (vm.get("name", "?"), vm.get("config.instanceUuid", "?"))


def own_vm(vms):
    a, b = bios_uuid()
    mine = [vm for vm in vms if (vm.get("config.uuid") or "").lower() in (a, b)]
    if len(mine) != 1:
        raise RuntimeError("%d VMs have this node's BIOS UUID %s" % (len(mine), a))
    return mine[0]


def host_moid(vm):
    return getattr(vm.get("runtime.host"), "_moId", "") or ""


def connection(vm):
    """'connected', or what the VM's or its ESXi host's connection reads.  A
    disconnected host's VM power state is vCenter's last-known value."""
    c = str(vm.get("runtime.connectionState"))
    if c != "connected":
        return "VM connection %s" % c
    try:
        hc = str(vm.get("runtime.host").runtime.connectionState)
    except Exception as e:
        return "ESXi host connection unreadable (%s)" % type(e).__name__
    return "connected" if hc == "connected" else "ESXi host connection %s" % hc


# -- the boot log -----------------------------------------------------------

def parse_log(s):
    """Newest first: [{boot, t, host, k, intent}].  An entry without a vCenter
    anchor (an older helper's '<boot>@<stamp>@<host>', or 'x') has t, k None."""
    out = []
    for raw in (s or "").split(";"):
        if not raw:
            continue
        p = raw.split("@")
        e = {"boot": p[0], "t": None, "host": p[2] if len(p) > 2 else "",
             "k": None, "intent": False}
        if len(p) >= 5:
            try:
                t, k = float(p[1]), int(p[3])
                if t > 0 and k >= 0:
                    e["t"], e["k"] = t, k
            except ValueError:
                pass
            e["intent"] = "R" in p[4]
        out.append(e)
    return out


def format_log(entries):
    return ";".join("%s@%s@%s@%s@%s" % (e["boot"], "%.6f" % e["t"] if e["t"] is not None else "x",
                                        e["host"], "%d" % e["k"] if e["k"] is not None else "x",
                                        "R" if e["intent"] else "")
                    for e in entries[:BOOTLOG_KEEP])


def vc_anchor(si, vm):
    """(T, K, why): vCenter's clock and newest event key, read while the VM and
    its host are connected; (None, None, why) otherwise."""
    c = connection(vm)
    if c != "connected":
        return None, None, c
    try:
        t = si.CurrentTime().timestamp()
        k = latest_key(si)
    except Exception as e:
        return None, None, "vCenter clock or event key unreadable (%s: %s)" % (type(e).__name__, e)
    if k is None:
        return None, None, "vCenter has no newest event"
    return t, k, ""


def latest_key(si):
    ev = si.RetrieveContent().eventManager.latestEvent
    return ev.key if ev is not None else None


def query_events(si, vm):
    """The VM's hard-end events as (type name, key, createdTime epoch s, vm obj)."""
    from pyVmomi import vim
    em = si.RetrieveContent().eventManager
    spec = vim.event.EventFilterSpec(
        entity=vim.event.EventFilterSpec.ByEntity(entity=vm["obj"], recursion="self"),
        eventTypeId=list(HARD_END_TYPES))
    out = []
    for e in em.QueryEvents(spec) or []:
        name = type(e).__name__.split(".")[-1]
        target = getattr(getattr(e, "vm", None), "vm", None)
        out.append((name, e.key, e.createdTime.timestamp(), target))
    return out


def judge_strict(si, vm, keys, boot):
    """(HOW or None, why).  Only vCenter's record of a hard end: a connected
    poweredOff, or a hard-end event after the anchor of <boot> or of a later
    boot of this VM."""
    power = str(vm.get("runtime.powerState"))
    if power == "poweredOff":
        c = connection(vm)
        if c == "connected":
            return "POWERED_OFF", ""
        return None, "vCenter shows the VM powered off but %s: a last-known state, not an observation" % c
    log = parse_log(value_of(vm, keys.get(FIELD_BOOTLOG)))
    idx = [i for i, e in enumerate(log) if e["boot"] == boot]
    tagged = value_of(vm, keys.get(FIELD_BOOT))
    lead = ("booted again, not ended: " if tagged and tagged != boot else
            "the VM still runs that boot: ")
    if not idx:
        return None, lead + "that boot is not in the VM's boot log, so no event can be ordered after it"
    # that boot's own entry and every later boot's, anchored
    anchors = [e for e in log[:idx[0] + 1] if e["k"] is not None]
    if not anchors:
        return None, lead + "no vCenter anchor on that boot or a later one (tagged while not connected)"
    newest = latest_key(si)
    top = max(e["k"] for e in log if e["k"] is not None)
    if newest is None or newest < top:
        return None, lead + ("vCenter's newest event key %s is below the boot log's %d: its event store "
                             "went back, and no event is evidence" % (newest, top))
    floor = min(anchors, key=lambda e: e["k"])
    for name, key, created, target in query_events(si, vm):
        if name not in HARD_END_TYPES or target != vm["obj"]:
            continue
        for a in anchors:
            if key > a["k"] and created > a["t"]:
                return "HARD_END_EVENT", ("%s key=%d after the anchor key=%d of boot %s" %
                                          (name, key, a["k"], a["boot"]))
    return None, lead + ("no power-off, power-on or reset event on the VM after anchor key=%d "
                         "(a warm reboot, or the boot still runs)" % floor["k"])


def judge(vm, keys, boot, strict=False):
    """The legacy judgement (check/fence, vcenter_fence_reset_only=0): a later
    boot's tag ends a boot.  strict is accepted for old callers and routes
    nowhere: the strict modes use judge_strict."""
    power = str(vm.get("runtime.powerState"))
    if power == "poweredOff":
        return "POWERED_OFF", ""
    if strict:
        return None, "strict modes are judged by judge_strict"
    tagged = value_of(vm, keys[FIELD_BOOT])
    if tagged and tagged != boot and not memory_snapshot(vm):
        return "BOOTED_AGAIN", ""
    return None, "the VM still runs that boot"


# -- arm ---------------------------------------------------------------------

def do_arm(si, host, boot):
    content, vms = inventory(si)
    me = own_vm(vms)
    keys = field_keys(content, create=True)
    if memory_snapshot(me):
        return {"RESULT": "REFUSED", "VM": vm_name(me),
                "POWER": me.get("runtime.powerState"),
                "DETAIL": "this VM has a snapshot that holds its memory; "
                          "reverting to it would resume an old boot alive"}
    for vm in vms:
        if vm["obj"] != me["obj"] and value_of(vm, keys[FIELD_HOST]) == host:
            return {"RESULT": "REFUSED", "VM": vm_name(me),
                    "POWER": me.get("runtime.powerState"),
                    "DETAIL": "VM %s already carries %s=%s: two VMs share this "
                              "machine-id (regenerate it on the clone, then "
                              "clear the attribute)" % (vm_name(vm), FIELD_HOST, host)}
    cfm = content.customFieldsManager
    t, k, why = vc_anchor(si, me)
    log = parse_log(value_of(me, keys[FIELD_BOOTLOG]))
    old = [e for e in log if e["boot"] == boot]
    entry = {"boot": boot, "t": t, "host": host_moid(me), "k": k,
             "intent": bool(old and old[0]["intent"])}
    if old and k is None and old[0]["k"] is not None:
        # this boot was anchored earlier and cannot be now: keep that anchor
        entry.update({"t": old[0]["t"], "k": old[0]["k"]})
    log = [entry] + [e for e in log if e["boot"] != boot]
    want = format_log(log)
    # this boot in the log first, so every state in between leaves the earlier
    # boot tagged (a survivor then treats it as running, never as ended)
    cfm.SetField(entity=me["obj"], key=keys[FIELD_BOOTLOG], value=want)
    cfm.SetField(entity=me["obj"], key=keys[FIELD_HOST], value=host)
    cfm.SetField(entity=me["obj"], key=keys[FIELD_BOOT], value=boot)
    content, vms = inventory(si)
    me = own_vm(vms)
    if value_of(me, keys[FIELD_HOST]) != host or value_of(me, keys[FIELD_BOOT]) != boot or \
            value_of(me, keys[FIELD_BOOTLOG]) != want:
        return {"RESULT": "REFUSED", "VM": vm_name(me),
                "DETAIL": "the attributes did not read back as written"}
    out = {"RESULT": "ARMED", "VM": vm_name(me),
           "POWER": me.get("runtime.powerState"), "VM_BOOT": boot}
    if entry["k"] is None:
        out["DETAIL"] = "no vCenter anchor for this boot (%s): only a power-off or a later boot's " \
                        "anchor can end it" % why
    return out


# -- check / fence -----------------------------------------------------------

def wait_task(task):
    t0 = time.time()
    while str(task.info.state) in ("queued", "running") and time.time() - t0 < POWEROFF_WAIT_S:
        time.sleep(0.5)
    err = task.info.error.msg if task.info.error else ""
    return str(task.info.state), err, time.time() - t0


def mounted_mxfs():
    """The mount points of every MXFS volume this node has mounted ('' when
    none; unreadable /proc/mounts counts as mounted).  A volume being mounted
    right now is not listed until its mount completes."""
    try:
        with open("/proc/mounts") as f:
            return " ".join(p[1] for p in (l.split() for l in f) if len(p) > 2 and p[2] == "mxfs")
    except OSError as e:
        return "/proc/mounts unreadable: %s" % e


def self_reset(si, content, keys, me, victim, why):
    """This node's own earlier boot <victim> is not shown ended: ask vCenter to
    hard-reset this VM, once, after recording the intent with a fresh anchor."""
    _, cur = own_identity()
    fields = {"VM": vm_name(me), "POWER": me.get("runtime.powerState"),
              "VM_BOOT": value_of(me, keys.get(FIELD_BOOT))}
    log = parse_log(value_of(me, keys.get(FIELD_BOOTLOG)))
    if not [e for e in log if e["boot"] == victim]:
        fields.update({"RESULT": "RUNNING", "DETAIL": "this node's own earlier boot (%s); it is not in "
                       "this VM's boot log, so no reset can be ordered after it: an operator must "
                       "confirm it" % why})
        return fields, None
    busy = mounted_mxfs()
    if busy:
        fields.update({"RESULT": "RUNNING", "DETAIL": "this node's own earlier boot (%s); no reset asked: "
                       "this node has an MXFS volume mounted (%s), and a reset would end it" % (why, busy)})
        return fields, None
    mine = [e for e in log if e["boot"] == cur]
    if mine and mine[0]["intent"]:
        fields.update({"RESULT": "RUNNING", "DETAIL": "this node's own earlier boot (%s); this boot "
                       "already asked vCenter to reset its VM and still runs, so it does not ask "
                       "again" % why})
        return fields, None
    strikes = 0
    for e in [e for e in log if e["boot"] != cur]:
        if not e["intent"] or judge_strict(si, me, keys, e["boot"])[0]:
            break
        strikes += 1
    if strikes >= RESET_STRIKES:
        fields.update({"RESULT": "RUNNING", "DETAIL": "this node's own earlier boot (%s); %d earlier "
                       "boots asked vCenter to reset this VM and no reset event followed: not asked "
                       "again, an operator must act" % (why, strikes)})
        return fields, None
    t, k, cwhy = vc_anchor(si, me)
    if k is None:
        fields.update({"RESULT": "RUNNING", "DETAIL": "this node's own earlier boot (%s); no reset "
                       "asked: no vCenter anchor now (%s)" % (why, cwhy)})
        return fields, None
    entry = {"boot": cur, "t": t, "host": host_moid(me), "k": k, "intent": True}
    want = format_log([entry] + [e for e in log if e["boot"] != cur])
    content.customFieldsManager.SetField(entity=me["obj"], key=keys[FIELD_BOOTLOG], value=want)
    _, vms = inventory(si)
    again = [x for x in vms if x["obj"] == me["obj"]]
    if not again or value_of(again[0], keys[FIELD_BOOTLOG]) != want:
        fields.update({"RESULT": "RUNNING", "DETAIL": "this node's own earlier boot (%s); the reset "
                       "intent did not read back, no reset asked" % why})
        return fields, None
    note("own earlier boot %s not shown ended (%s): resetting this VM %s, intent at key %d" %
         (victim, why, vm_name(me), k))
    tstate, terr, dt = wait_task(me["obj"].ResetVM_Task())
    # still running: the reset did not happen
    fields.update({"RESULT": "RUNNING", "DETAIL": "this node's own earlier boot (%s); reset task %s "
                   "after %.1f s %s" % (why, tstate, dt, terr)})
    return fields, None


def power_cycle(si, keys, vm, boot, why_before):
    """A peer's VM still running, or running a later boot: power off, certify,
    and return the power-on to run after the report."""
    tstate, terr, dt = wait_task(vm["obj"].PowerOffVM_Task())
    if tstate == "success":
        obj = vm["obj"]

        # armed before anything else can raise: the VM this helper powered off is
        # powered on again whatever happens to the report (main runs it last)
        def power_on():
            try:
                st, err, t = wait_task(obj.PowerOnVM_Task())
                note("power cycle of %s: power-on task %s in %.1f s %s" % (vm_name(vm), st, t, err))
            except Exception as e:
                note("power cycle of %s: power-on failed: %s: %s" % (vm_name(vm), type(e).__name__, e))
        cur = vm
        try:
            _, vms = inventory(si)
            again = [x for x in vms if x["obj"] == vm["obj"]]
            cur = again[0] if again else vm
        except Exception:
            pass
        fields = {"RESULT": "ENDED", "HOW": "POWERED_OFF", "VM": vm_name(cur),
                  "POWER": cur.get("runtime.powerState"),
                  "VM_BOOT": value_of(cur, keys.get(FIELD_BOOT)),
                  "DETAIL": "power-off task success in %.1f s (before it: %s)" % (dt, why_before)}
        return fields, power_on
    _, vms = inventory(si)
    again = [x for x in vms if x["obj"] == vm["obj"]]
    if not again:
        return {"RESULT": "RUNNING", "DETAIL": "the VM left the inventory during the power-off"}, None
    cur = again[0]
    fields = {"VM": vm_name(cur), "POWER": cur.get("runtime.powerState"),
              "VM_BOOT": value_of(cur, keys.get(FIELD_BOOT))}
    how, why = judge_strict(si, cur, keys, boot)
    if how:
        # off (or reset) by someone else meanwhile: certified, and left as found
        fields.update({"RESULT": "ENDED", "HOW": how,
                       "DETAIL": "power-off task %s %s; %s (before it: %s)" % (tstate, terr, why, why_before)})
    else:
        fields.update({"RESULT": "RUNNING", "DETAIL": "power-off task %s %s" % (tstate, terr)})
    return fields, None


def do_check(si, host, boot, act, strict):
    """(report fields, an action to run after the report or None)."""
    content, vms = inventory(si)
    keys = field_keys(content, create=False)
    if FIELD_HOST not in keys or FIELD_BOOT not in keys:
        return {"RESULT": "RUNNING", "DETAIL": "vCenter has no %s attribute: no "
                "node ever armed" % FIELD_HOST}, None
    tagged = [vm for vm in vms if value_of(vm, keys[FIELD_HOST]) == host]
    if len(tagged) != 1:
        return {"RESULT": "RUNNING", "DETAIL": "%d VMs carry %s=%s; the victim's "
                "VM cannot be named" % (len(tagged), FIELD_HOST, host)}, None
    vm = tagged[0]
    a, b = bios_uuid()
    own = (vm.get("config.uuid") or "").lower() in (a, b)
    fields = {"VM": vm_name(vm), "POWER": vm.get("runtime.powerState"),
              "VM_BOOT": value_of(vm, keys[FIELD_BOOT])}
    if not strict:
        if own:
            fields.update({"RESULT": "RUNNING",
                           "DETAIL": "the VM tagged with that host is this node's own"})
            return fields, None
        return do_check_legacy(si, keys, vm, boot, act, fields), None
    how, why = judge_strict(si, vm, keys, boot)
    if how == "POWERED_OFF" and own:
        fields.update({"RESULT": "RUNNING", "DETAIL": "this node's own VM reads powered off while "
                       "this node runs: vCenter's state is not current"})
        return fields, None
    if how:
        fields.update({"RESULT": "ENDED", "HOW": how, "DETAIL": why})
        return fields, None
    if not act:
        fields.update({"RESULT": "RUNNING", "DETAIL": why})
        return fields, None
    if own:
        return self_reset(si, content, keys, vm, boot, why)
    return power_cycle(si, keys, vm, boot, why)


def do_check_legacy(si, keys, vm, boot, act, fields):
    how, why = judge(vm, keys, boot, False)
    if how:
        fields.update({"RESULT": "ENDED", "HOW": how})
        return fields
    if not act:
        fields.update({"RESULT": "RUNNING", "DETAIL": why})
        return fields
    tstate, terr, dt = wait_task(vm["obj"].PowerOffVM_Task())
    _, vms = inventory(si)
    again = [x for x in vms if x["obj"] == vm["obj"]]
    if not again:
        fields.update({"RESULT": "RUNNING",
                       "DETAIL": "the VM left the inventory during the power-off"})
        return fields
    vm = again[0]
    how, why2 = judge(vm, keys, boot, False)
    fields = {"VM": vm_name(vm), "POWER": vm.get("runtime.powerState"),
              "VM_BOOT": value_of(vm, keys[FIELD_BOOT])}
    if how:
        fields.update({"RESULT": "ENDED", "HOW": how,
                       "DETAIL": "power-off task %s in %.1f s (before it: %s)" % (tstate, dt, why)})
    else:
        fields.update({"RESULT": "RUNNING", "DETAIL": "power-off task %s %s" % (tstate, terr)})
    return fields


def own_identity():
    """This node's host and boot as the module names them (dlm/hostid.c):
    /etc/machine-id and the kernel's boot_id, 32 lowercase hex digits each."""
    with open("/etc/machine-id") as f:
        host = f.read().strip().lower()
    with open("/proc/sys/kernel/random/boot_id") as f:
        boot = f.read().strip().lower().replace("-", "")
    for v in (host, boot):
        if len(v) != 32 or any(c not in "0123456789abcdef" for c in v):
            raise RuntimeError("cannot read this node's identity (%r)" % v)
    return host, boot


def boot_tag():
    """`boot`: tag this VM with the boot now running, before anything mounts
    (mxfs-vcenter-tag.service), and record it in the boot log with its vCenter
    anchor.  The earlier boot's end is then judged from vCenter's record of a
    hard end after that boot's (or this boot's) anchor; a tag alone ends
    nothing in the strict modes.  The tag is written from inside the new boot,
    as a mount's arm writes it, under the same refusals.  vCenter may not
    answer yet early in boot: tried BOOT_TRIES times, BOOT_RETRY_S apart."""
    host, boot = own_identity()
    fields = {}
    for attempt in range(BOOT_TRIES):
        fields = {"NONCE": "boot", "MODE": "boot", "ATTEMPT": attempt + 1}
        try:
            si = connect(read_conf())
            try:
                # a refusal here is vCenter's answer, not a failure to reach it
                fields.update(do_arm(si, host, boot))
            finally:
                from pyVim.connect import Disconnect
                Disconnect(si)
            break
        except Exception as e:
            fields.update({"RESULT": "REFUSED", "DETAIL": "%s: %s" % (type(e).__name__, e)})
        if attempt + 1 < BOOT_TRIES:
            time.sleep(BOOT_RETRY_S)
    sys.stdout.write("".join("%s=%s\n" % (k, str(v).replace("\n", " ")) for k, v in fields.items()))
    return 0 if fields.get("RESULT") == "ARMED" else 1


BOOT_TRIES = 6
BOOT_RETRY_S = 10


def main(argv):
    if argv[1:] == ["boot"]:
        return boot_tag()
    if len(argv) != 6:
        sys.stderr.write("usage: %s <nonce> <arm|check|fence|check-reset|fence-reset> <host> <boot> <report>\n"
                         "       %s boot\n" % (argv[0], argv[0]))
        return 2
    nonce, mode, host, boot, path = argv[1:]
    fields = {"NONCE": nonce, "MODE": mode}
    after = None
    si = None
    try:
        si = connect(read_conf())
        if mode == "arm":
            fields.update(do_arm(si, host, boot))
        elif mode in ("check", "fence", "check-reset", "fence-reset"):
            out, after = do_check(si, host, boot, mode.startswith("fence"),
                                  mode.endswith("-reset"))
            fields.update(out)
        else:
            fields.update({"RESULT": "REFUSED", "DETAIL": "unknown mode"})
    except Exception as e:  # every failure is reported, never taken as evidence
        fields["RESULT"] = "REFUSED" if mode == "arm" else "RUNNING"
        fields.pop("HOW", None)
        fields["DETAIL"] = "%s: %s" % (type(e).__name__, e)
    try:
        report(path, fields)
    except Exception as e:
        # the module stopped waiting (its bound passed) or refused the write:
        # nothing was certified by this attempt; a power cycle still completes
        note("report not delivered (%s: %s): %s" % (type(e).__name__, e, fields))
    try:
        if after:
            after()
    finally:
        if si is not None:
            try:
                from pyVim.connect import Disconnect
                Disconnect(si)
            except Exception:
                pass
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
