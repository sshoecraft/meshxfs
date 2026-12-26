# How a MeshXFS release is verified

The product is a filesystem: the kernel module and the tools it ships (`mkfs.mxfs`, `chk_mxfs`,
`resize_mxfs`). A release is made in three steps, one after the other:

1. **Fix the filesystem defects that block it.** A blocker is a filesystem defect that corrupts or
   loses data, or crashes, hangs or shuts down a node.
2. **Run the release verification once, on the finished tree.** Nothing in the source changes
   while it runs.
3. **If it passed, publish that build.** If it failed, the failure is a filesystem defect and the
   process goes back to step 1.

A defect in the test harness, the rig or the release tooling never blocks a release. It stays in
the queue as work.

## The run ledger

Every board has a ledger beside it, `<board>.runs.jsonl`: `data/criteria.runs.jsonl` for the
primary board, and the same beside the DRBD rig's, the Proxmox pair's and the vSphere rig's
boards. `tools/criteria.py` is its only writer.

- **One line per run**, keyed by (configuration, row, ISO stamp). That is the key the defect
  queue uses to name a run. Each line carries the outcome, the raw status, the full reason, the
  measured text, elapsed time and the budget applied, the build (module srcversion), any variant,
  the run id, the evidence path, the seed, the platform and the kernel.
- **Annotations are separate lines**, appended next to the run they refer to: `retired_by` (a
  removal retired it), `detector_defect` and `infra_proven` (a finding that the detector or the
  rig failed, not MeshXFS), and `withdrawn` (one of those taken back). No line is ever rewritten.
- **Write order.** The ledger line is appended and fsynced under the board's lock before the
  board file is rewritten, so the board can never get ahead of the ledger. A reader skips a torn
  last line; it never repairs one.
- **The board file is a display.** It keeps each cell's latest run and a short history, but no
  verdict is computed from it.
- **One specification.** Every row's requirement, detector, budget, dispatch class and node range
  live in `data/criteria.json`. A board kept elsewhere (`MXFS_CRIT`) receives results only, so a
  copy cannot drift or be edited to change what a row means.

## What a run says

The harness records the outcome where it knows it. A status the board does not recognise is
recorded as FAIL with its text, never refused: a refused result is a lost result.

| Outcome | Meaning | Incident? |
|---|---|---|
| PASS | the row's assertions held within its budget | no |
| FAIL | a fault was detected; the row overran its budget; or a file operation stalled longer than the policy's `stall_limit_s` | yes |
| INFRA | the harness proved, with positive evidence from outside MeshXFS, that the rig failed first | yes, until an `infra` annotation settles it |
| INCOMPLETE | the run measured nothing and nobody yet knows why (a hung mount looks like this too) | yes |
| UNREACHED | the run never got to the row | no: not an observation |
| SKIP | the row does not apply | no |
| CONTROL | a negative control declared before it ran | no |

**Stalls.** A file operation stalled longer than `stall_limit_s` (30 s) is a stability failure,
whatever status the row reported. That is the usual SCSI command timeout inside a VM guest: past
it, the guests on a datastore start failing their own I/O.

**Variants.** A run with a module knob set, a test environment override or rig-specific budgets
is recorded with a `variant`. A variant run never grades a release. Its failures are still
incidents.

## Grading

- **By build.** A cell reads PASS only when the runs on the build being graded (`--build`, or the
  build of the row's newest run) hold no FAIL, unless every FAIL is named by a record that does
  not block, no unresolved INCOMPLETE, and at least the policy's required number of PASSes. Runs
  on any other build never grade it.
- **NOBLOCK.** A cell whose required runs are made up only with FAILs, or INCOMPLETEs (runs that
  measured nothing because of the defect), that open `noblock` records name reads NOBLOCK. It meets the release bar, which is data integrity and stability under
  ordinary load: performance is not a release gate (a row's budget overrun or a throughput score
  under its yardstick), and neither is a stability defect seen only under an induced condition.
  The board never shows such a row as PASS, and its records stay open as work.
- **One run, by its run id** (`criteria.py lap <run id>`). A harness that runs whole boards
  grades each lap from the runs that lap recorded, never from the board, because the board also
  shows rows the lap never reached.

## The incident gate

`tools/criteria.py incidents` lists every FAIL and INCOMPLETE on the release boards, from any
build, that nothing accounts for. It exits 1 while the list is not empty. A run leaves the list in
one of two ways:

- an open defect record names it in its `cells`; the record then blocks or does not by its own
  scope, bar and reach;
- a disposition settles it: retired by a removal, or annotated as a detector defect or a proven
  infrastructure fault.

Nothing leaves by age, and no regular expression over a failure's reason excuses it.

## The defect queue

`tools/defects.py` keeps the queue. Membership is the status: a record is in the queue until it
is removed with evidence. Three fields decide whether a record blocks a release:

| Field | Values | What it says |
|---|---|---|
| `scope` | `filesystem` (the default), `harness` | what the record is a defect in. Only a filesystem defect can block a release |
| `impact` | `integrity`, `stability`, `verify`, `noblock` | what the defect does. Only `integrity` and `stability` block. A bar is set with `--impact-why` stating what was measured |
| `nodes`, `config`, `platform` | reach | which configurations can exercise it. They default to every configuration |

`defects.py --at X --release` lists the filesystem records rated integrity or stability that reach
X, and says how many filesystem records reaching X are not rated yet, so a record nobody has read
is visible.

**Removing a record.** `remove --fixed --why "..."` is for a proven cause whose fix was reproduced
clean; `remove --disproved --why "..."` is for direct evidence that the behaviour was not a
MeshXFS defect. Either retires the board runs the record names, and prints the `CHANGELOG.md` line.

## The policy file

`data/release_policy.json` holds the gate's numbers. Every value is an owner decision.

| Field | Value | What it is |
|---|---|---|
| `stall_limit_s` | 30 | a longer file-operation stall is a stability failure, not a performance one |
| `required_runs` | 1 | PASSes a cell needs on the build being released |
| `default_install` | `net/mesh/*` | what a package installed with its defaults runs |

## The default install path

The packages load the module with the network lock manager on any attachment and at any node count.
Everyone who installs a package with its defaults therefore runs every `net/mesh` configuration,
whether the release claims it or not.

So `release_status --gate` fails the whole release when a release-blocking record reaches one of
those configurations, at the node counts the release table names or in its `released_earlier`
list. The only exception is a configuration with a guard in `data/guards.json` whose test passed
on the release build: the package refuses that configuration and tells the user what to use
instead. Leaving a configuration out of the claims exempts nothing.

## The release verification

Run once the fixes are in, on the finished tree, with nothing else changing it:

1. build the module and the tools (`make modules`, `make -C tools`);
2. run each claimed configuration's board through `run.sh` (every row enforces its own derived
   budget, so run.sh is never wrapped in a timeout), and the DRBD verification for the DRBD
   configuration;
3. run the integrity suite (`integrity/release_run.sh`) on the release package, under both lock
   managers at every node count the release claims. It is required: power cuts, a cut lock network, stalled storage and long soaks are
   not on the boards. Every workload has to pass on this build, and every run on it counts, so a
   failure is not cleared by a later pass (`integrity/release_gate.py`);
4. `tools/release_status.py --gate`: every row of the release table Ready on this build, the
   integrity suite's rows among them, and no release-blocking record on the default install path;
5. run the benchmark (`bench/cmpbench`) on the release package and rebuild `bench/RESULTS.md`,
   before the commit and the push. It is always run, so users see the numbers of the version they
   are installing. Its numbers never hold a release: performance is not a gate.

**No row runs for a chosen length of time.** Each one is a fixed workload with a budget of 2× what
native XFS measured for the same work. A test sized in seconds only fails when it hangs, which is
not a performance assertion.

## The publisher

`scripts/release.sh --publish` refuses unless `tools/release_status.py --gate` passes on this
build. It then checks the public text, builds the packages on the lab's oldest target
distributions, checks each claimed platform's verification and the own-rig verdicts, and
publishes. Commit and push happen during the release, just before it is published.

## Limits of the design

- **Testing bounds known defects, not unknown ones.** A board that passes shows the rows held on
  that build. It does not show that an untested workload cannot reveal a new defect.
- **Reach by node count.** A record's `nodes` is the smallest cluster it was seen on, so a defect
  seen only at 32 nodes does not block a 2-16 node release. Races need not get worse as nodes are
  added, so this is a known exposure. The owner chose to keep it.

## Open

- **Coverage beyond the matrix**, each planned separately:
  - an independent tagged-data oracle, so silent wrong data is caught even when the filesystem is
    structurally clean;
  - crash-consistency recording;
  - xfstests groups;
  - seeded randomized histories.
