"""Where run output lives, for Python readers: the same answer as harness/state.sh.

Run output is per-host state, not source: it lives in the XDG state directory (on clyde the root
NVMe, off the 870 EVO the v-sata rows measure), never in the tree.
"""
import os

STATE_ROOT = os.path.join(os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state"), "mxfs")
BENCH_STATE = os.environ.get("CMPBENCH_STATE") or os.path.join(STATE_ROOT, "bench")
INTEGRITY_STATE = os.environ.get("INTEGRITY_STATE") or os.path.join(STATE_ROOT, "integrity")
