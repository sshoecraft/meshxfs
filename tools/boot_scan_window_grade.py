#!/usr/bin/env python3
"""
tools/boot_scan_window_grade.py -- grade the whole-cluster bootstrap's
heartbeat-table scans in one tests/d_intents_2tcp_open_efi.sh MODE=custodian_kill
lap: how long the first node back watched the table, and how long its mount took.

WHY IT EXISTS.  D-TOTAL-OUTAGE-BOOTSTRAP-SCANS-TWO-60S-LEASE-WINDOWS-NOT-THE-12S-
DEATH-WINDOW: after a total outage the first node back read the heartbeat table
twice for a frozen-table verdict, each time for the lease subsystem's 60 s timeout
instead of the 12 s death window the live monitor uses on a SCSI attachment, and
its mount took ~140 s.  boot_scan_peer_window (dlm/v5_mount.c) makes each scan
wait the monitor's window; this reads one lap's evidence and says which window
the node used.

INPUT: the lap's evidence directory, the first node back (the lap's V), the arm
(fix = boot_scan_peer_window=1, ctl = 0, passed to the restarted nodes with
REJOIN_MODARGS), and the lap's console (for the remount's prep_ms).

WHAT IS MEASURED, from <dir>/dmesg_<node>_remount.txt:
  P-BOOT-SCAN-POLICY     present on the fix arm only (own_window_ms=...)
  P-BOOT-SCAN-WINDOW     the scan's effective window (fix arm)
  P-BOOT-SCAN-FROZEN     'unchanged for N ms', one per scan: the time each scan
                         actually watched the table
  P-BOOT-RECOVERY-COMPLETE  the bootstrap finished
and from the console the first 'MEASURED <node> remount ... prep_ms=N'.

EXPECTATIONS (the bounds are derived, not round):
  fix: policy present; two FROZEN scans, each under 2 x own_window_ms (a pass
       starts every 2.5 s, so a scan ends within one pass of the window);
       prep_ms <= 2 x (own window + 2 x 2.5 s pass) + 30 s for the fence
       certification, the replay and the module load and mount (an ordinary
       rejoin's prep_ms is 7-13 s on this rig)
  ctl: no policy line; each FROZEN scan >= 60000 ms; prep_ms >= 120000
  both: P-BOOT-RECOVERY-COMPLETE present.
Exit 0 = every expectation met, 1 = one failed, 2 = the evidence is missing
(nothing measured: not a result).

Usage: tools/boot_scan_window_grade.py <evidence_dir> <node> <fix|ctl> <console>
"""
import re
import sys


def main():
    if len(sys.argv) != 5 or sys.argv[3] not in ('fix', 'ctl'):
        print(__doc__.strip().splitlines()[-1])
        return 2
    d, node, arm, console = sys.argv[1:5]
    path = '%s/dmesg_%s_remount.txt' % (d.rstrip('/'), node)
    try:
        log = open(path, errors='replace').read().splitlines()
    except OSError as e:
        print('NO-EVIDENCE: %s (%s) -- nothing was measured' % (path, e))
        return 2
    try:
        con = open(console, errors='replace').read()
    except OSError as e:
        print('NO-EVIDENCE: %s (%s) -- nothing was measured' % (console, e))
        return 2

    policy = [l for l in log if 'P-BOOT-SCAN-POLICY' in l]
    windows = [l for l in log if 'P-BOOT-SCAN-WINDOW ' in l]
    frozen = []
    for l in log:
        m = re.search(r'P-BOOT-SCAN-FROZEN \d+ occupied record\(s\) unchanged for (\d+) ms', l)
        if m:
            frozen.append(int(m.group(1)))
    complete = any('P-BOOT-RECOVERY-COMPLETE' in l for l in log)
    m = re.search(r'MEASURED %s remount \(prep_node\.sh [a-z]+\): prep_rc=(\d+) prep_ms=(\d+)'
                  % re.escape(node), con)
    prep_rc, prep_ms = (int(m.group(1)), int(m.group(2))) if m else (None, None)
    own = None
    if policy:
        mm = re.search(r'own_window_ms=(\d+)', policy[0])
        own = int(mm.group(1)) if mm else None

    print('MEASURED node=%s arm=%s policy_lines=%d own_window_ms=%s scans_frozen_ms=%s '
          'effective=%s recovery_complete=%d prep_rc=%s prep_ms=%s' %
          (node, arm, len(policy), own, frozen,
           [re.search(r'window_ms=(\d+)', l).group(1) for l in windows
            if re.search(r'window_ms=(\d+)', l)],
           1 if complete else 0, prep_rc, prep_ms))

    fails = 0

    def ck(what, ok):
        nonlocal fails
        print('  %s %s' % ('PASS' if ok else 'FAIL', what))
        if not ok:
            fails += 1

    if not frozen and not policy and prep_ms is None:
        print('NO-EVIDENCE: no bootstrap scan line and no remount measurement -- '
              'the lap did not bootstrap (not a total outage?)')
        return 2
    ck('the bootstrap completed (P-BOOT-RECOVERY-COMPLETE)', complete)
    ck('two frozen-table scans (entry and seal)', len(frozen) == 2)
    if arm == 'fix':
        ck('the scan policy is the monitor\'s death window (P-BOOT-SCAN-POLICY)',
           own is not None)
        if own is not None:
            ck('each scan watched the table under 2 x own_window_ms (%d)' % (2 * own),
               bool(frozen) and all(f < 2 * own for f in frozen))
            bound = 2 * (own + 2 * 2500) + 30000
            ck('the first-back mount took <= %d ms' % bound,
               prep_ms is not None and prep_ms <= bound)
    else:
        ck('no scan policy line (the lease-timeout window)', not policy)
        ck('each scan watched the table >= 60000 ms',
           bool(frozen) and all(f >= 60000 for f in frozen))
        ck('the first-back mount took >= 120000 ms',
           prep_ms is not None and prep_ms >= 120000)
    print('RESULT: %s node=%s arm=%s fails=%d' % ('PASS' if not fails else 'FAIL',
                                                  node, arm, fails))
    return 1 if fails else 0


if __name__ == '__main__':
    sys.exit(main())
