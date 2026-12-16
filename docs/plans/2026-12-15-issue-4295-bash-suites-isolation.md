<!-- research-path: docs/plans/2026-12-15-issue-4295-bash-suites-isolation.md#research -->
<!-- plan-review: cycles=2, status=clean, version=2.3.0 -->

# #4295 — isolate bash-suite tests from the ambient caller environment and from CPU-starvation lock fail-open

## Research

**Findings date:** 2026-12-15 (lane evidence collected 2026-12-16 UTC)

**Search:** rung 3 (`web_fetch`) — 1/1 returned.

**Internal** (each with a locator and the quoted line):

- `scripts/orchestrator-harness/nonblocking-dispatch.sh:117` — `_NB_WORK="${O_WORK:-$O}"` → the dispatcher prefers an inherited `O_WORK` over the test fixture's `O`, so six invocations in `nonblocking-dispatch.test.sh` that set only `O` source the caller's live `spawn-gate.sh` instead of the fixture's stub.
- `scripts/orchestrator-harness/nonblocking-dispatch.test.sh:62` — `out1="$(O="$O1" NB_START_SETTLE=4 bash "$DISPATCH" t1 "$WT" "$BRIEF" 30 2>&1)"; rc1=$?` → the same shape at the six existing invocations `:62`, `:70` (T1b), `:76` (T6), `:85` (T7), `:103` (T2), `:117` (T8): each sets `O` but inherits `O_WORK`, `ENV_FILE`, `RECV_HARNESS_DIR`, `HOME`, `TMPDIR`, `GIT_*`. (`:131` `--status` returns at `nonblocking-dispatch.sh:32-86` before the `:117` `O_WORK` read.)
- `scripts/orchestrator-harness/cell-dispatch-recv.sh:209` — `_RECV_WORK="$O_WORK"` → and `:1013`/`:1014` prepend `${_RECV_WORK:-$O}/gh-limit|gh-rest`, so an inherited `O_WORK` replaces the fixture's `$OBASE/gh-*` PATH entries (the T4d failure).
- `scripts/orchestrator-harness/cell-dispatch-recv.sh:989` — `ENV_FILE="${ENV_FILE:-$HOME/keys.env}"` → an inherited `ENV_FILE` makes the receiver source a caller file instead of the fixture cell home's `keys.env`.
- `scripts/orchestrator-harness/cell-dispatch-recv.test.sh:163` — `recv() {` sets `CELL_HOME`, `RECV_HARNESS_DIR`, `O`, `TMUX_TMPDIR`; line `:164` already unsets only `GIT_DIR`, `GIT_CONFIG_GLOBAL`, `GIT_WORK_TREE`, while `O_WORK`, `ENV_FILE`, `AGENT_INFRA_PATH`, and other `GIT_*` are inherited.
- `scripts/orchestrator-harness/worker-supply.test.sh:505` — the success label reads `instead of` followed by backticked `clean` inside double quotes → old-style backticks inside double quotes execute the external command `clean`, emitting `clean: command not found` on both Bash 3.2 and 5.3.
- `tests/gh-shim/run.sh:22` — `TMP="$(mktemp -d "${TMPDIR:-/tmp}/gh-shim-suite.XXXXXX")"` → the suite then exports `AGENT_GH_REAL`, `AGENT_GH_GATE_DIR`, `AGENT_GH_GATE_INTERVAL_MS` but never scrubs ambient `AGENT_GH_GATE_*` / `AGENT_GH_SHIM_*` / `GH_LIMIT_NO_WAIT*` / `HOME`; `:2478` reads/writes `${HOME}/.pi/agent/gh-gate-degraded.log`.
- `scripts/gh-shim/gh:1842` — `LOCK_TIMEOUT_MS="$(num_or "${AGENT_GH_GATE_LOCK_TIMEOUT_MS:-}" 2000)"` → and `:1606` (`return 2` when `admit_slot` cannot take the mutex) with `:1958`-`:1964` announce and run the call UNGATED (`:1977` onward). Under a CPU-starved self-hosted runner a 2 s mutex wait expires, so the cap and burst arms observe more than `MAX_INFLIGHT` children / more than one refusal.
- `tests/gh-shim/run.sh:811`–`:816` (13(a)) and `:1068`–`:1078` (13(e)) assert the real cap (`the concurrency bound did not hold: saw $maxc in flight with a cap of 2`, `the burst was not absorbed by the shared cooldown: $refusals refusal(s), expected 1`); `:2407`–`:2424` (16(b)) deliberately pins fail-open on an uncontestable mutex.

**External**: https://www.gnu.org/software/bash/manual/bash.html §3.5.4 "Command Substitution" → old-style backquoted substitution is performed inside double quotes, which is why `ok "instead of \`clean\`"` runs `clean` as a command; the same manual distinguishes quoting/env propagation relevant to `HOME`/`TMPDIR` isolation.

**Measured reproduction (current head `4ec5e9e1c1`):**

- `bash scripts/orchestrator-harness/nonblocking-dispatch.test.sh` in the ambient worker environment (`HOME=/home/cmux`, `CELL_HOME=/home/cmux`, `O=/home/cmux/orchestrator`, `O_WORK=/home/cmux/orchestrator`, `RECV_HARNESS_DIR=/home/cmux/harness/...`, `AGENT_INFRA_PATH=/home/cmux/agent-infra`) → `14 passed, 11 failed` (workers refused by the live harness's real gates); `env -i PATH=/usr/local/bin:/usr/bin:/bin HOME=/tmp/isolated-home ...` → `28 passed, 0 failed`.
- `bash scripts/orchestrator-harness/cell-dispatch-recv.test.sh` in the same ambient environment → `67 passed, 1 failed` (`T4d gh-rest precedes gh-limit on the launcher's PATH`).
- `tests/gh-shim/run.sh` concurrency arm under 60 CPU hogs pinned to one core (`taskset -c 0`) with the shipped 2000 ms lock timeout → `maxc=3 seen=4` (cap 2) and `events.log`: `the gate mutex is unavailable (lock_acquire spent 2000ms) — running this call UNGATED (announced)`; the burst arm with a 50 ms override reproduced `refusals=4` (expected 1). With the lock timeout raised the same fixture is deterministic (further reproduced in the lane's TDD evidence).
- `bash scripts/orchestrator-harness/worker-supply.test.sh` → rc 0 with `scripts/orchestrator-harness/worker-supply.test.sh: line 505: clean: command not found`.

**FALSIFIER:** If the dispatcher/receiver failures persist after the suites explicitly bind `O_WORK` to their own fixture root and scrub `ENV_FILE`/`RECV_HARNESS_DIR`/`AGENT_INFRA_PATH`/`GIT_*`/`HOME`/`TMPDIR` (while the product still prefers `O_WORK` when legitimately separate), then the root is not ambient env leakage. If the gh-shim concurrency arms still fail under the same CPU starvation after the suite pins its gate lock timeout and scrubs ambient gate knobs (leaving 16(b)'s fail-open arm explicit), then lock fail-open is not the mechanism. If the concurrency arms still pass when the cap assertion's product behavior is broken, the assertion was weakened.

**Gaps:** none; the three failures are reproduced mechanically.

## Problem & scope

This change is **test isolation and diagnostic truthfulness**, not a product behavior change:

1. `scripts/orchestrator-harness/nonblocking-dispatch.test.sh`: the six existing dispatcher invocations must exercise only their own fixture under a competing ambient controller (`O_WORK` pointing to a marker-writing stub that exits 78), leaving its marker untouched, while still detecting incorrect launcher behavior (T1/T1b/T6/T7/T2/T8 assertions unchanged). Also fix T4/T7's missing-ledger diagnostic (`wc -l < missing` prints `No such file or directory`): absent ledger means 0 rows, an unreadable existing ledger is an explicit failure, and an unexpected row still fails.
2. `scripts/orchestrator-harness/cell-dispatch-recv.test.sh`: isolate `O_WORK`, `ENV_FILE`, `RECV_HARNESS_DIR`, `AGENT_INFRA_PATH`, `GIT_*`, `HOME`, `TMPDIR` so T4d and T4b/T4g measure the fixture, not the caller's box.
3. `scripts/orchestrator-harness/worker-supply.test.sh`: fix the success text at line 505 so it neither executes a command nor emits a shell error.
4. `tests/gh-shim/run.sh`: scrub ambient gate/controller env at suite start (`AGENT_GH_GATE_*`, `AGENT_GH_REAL`, `AGENT_GH_SHIM_*`, `GH_LIMIT_NO_WAIT*`, `AGENT_ADMIN_MERGE_OVERRIDE`, `SCEN`, `GH_REPO`), isolate `HOME`/`TMPDIR` inside the suite's temp dir, and pin a generous gate mutex timeout for the suite while keeping 16(b)'s fail-open arm explicitly at the shipped 2000 ms. Keep every assertion and count exactly as-is; the concurrency arms still assert `saw <= 2`, `seen == 4`, `refusals == 1`, and clean slot release.

**Alternatives considered:**
- Remove the gate's fail-open-on-mutex behavior or change the product's `O_WORK` preference. Rejected: both are documented product decisions (`tests/gh-shim/run.sh` §16(b) pins fail-open; `nonblocking-dispatch.sh:117` prefers `O_WORK` for legitimate separate state/work roots).
- Skip/exempt the three suites or relax their assertions. Rejected by #4295's "What NOT to do" (trades false red for false green).
- Only unset `O_WORK` in the suite top so it works locally. Rejected: the acceptance requires exercising the existing dispatcher cases under a competing controller setting and leaving its marker untouched; binding each invocation to its fixture root proves the property even if the caller env changes again.

## Complexity & domains

Standard task, domain: tests / ops-infra. Files changed: 4 test files + this plan (no product script changes). Measured baseline worker-supply pass count at HEAD `4ec5e9e1c1`: `128 passed, 0 failed`.

## Integration Surface Map

| # | Surface | Type | Data Flow | Test Layer | Contract | Key Failure Modes |
|---|---|---|---|---|---|---|
| 1 | `nonblocking-dispatch.test.sh` fixture→dispatcher (`O`, `O_WORK`, `HOME`, `TMPDIR`, inherited controller env) | State | In | bash suite driving shipped `nonblocking-dispatch.sh` | each case uses only its fixture `O`; competing ambient `O_WORK` marker stub never executes; failure arms still exit 75/NOT STARTED with cell-side state | ambient O_WORK leaks; fixture assertions bypassed; marker touched |
| 2 | Dispatch ledger read in T4/T7 | State | In | bash suite | absent ledger = 0 rows with no shell diagnostic; unreadable existing ledger is reported as failure; unexpected row fails | missing file shell error; unreadable ledger read as 0 (false pass) |
| 3 | `cell-dispatch-recv.test.sh` → receiver fixture env (`O_WORK`, `ENV_FILE`, `RECV_HARNESS_DIR`, `AGENT_INFRA_PATH` | State | In | bash suite driving shipped receiver | T4d fixture `$OBASE/gh-rest` precedes `$OBASE/gh-limit`; T4b snippet sourced from fixture cell home; T4g manifest cell home wins over foreign HOME | inherited O_WORK replaces fixture gh PATH; inherited ENV_FILE sources caller keys; ambient AGENT_INFRA_PATH loads another tree |
| 4 | `tests/gh-shim/run.sh` suite env + gate lock timeout | Concurrent | Both | bash suite driving shipped gh shim | suite ignores ambient gate knobs/HOME/TMPDIR; concurrency arm cap holds and burst yields exactly 1 refusal under CPU starvation; 16(b) still shows fail-open promptly at explicit 2000 ms | ambient AGENT_GH_GATE_SLOT bypasses cap; lock timeout fails open under load; suite writes caller HOME degraded log |
| 5 | `worker-supply.test.sh` success text | State | Out | bash suite | success label prints without executing `clean` or shell error; baseline 128/128 decisions unchanged | command substitution runs external command |

## Wiring

| Call site / consumer | What this change touches | Behaviour there |
|---|---|---|
| `scripts/orchestrator-harness/nonblocking-dispatch.test.sh` | isolate suite env after `TMP` creation; bind fixture `O_WORK="$O"` + scrub `ENV_FILE`/`RECV_HARNESS_DIR`/`AGENT_INFRA_PATH`/`CELL_HOME`/`REPO`/`CLAIM_REPO`/`WORKTREE`/`GH_REPO`/`GIT_*` per dispatcher invocation (`:62`, `:70`, `:76`, `:85`, `:103`, `:117`); competing temp controller marker stub; ledger_rows helper + three-branch fixture arm | six existing cases use only their fixture under competing ambient controller; marker untouched; T1/T1b/T6/T7/T2/T8 assertions unchanged; T4/T7 and the ledger_rows arm distinguish absent vs unreadable ledger without shell error |
| `scripts/orchestrator-harness/nonblocking-dispatch.sh` | **not changed** | keeps `_NB_WORK="${O_WORK:-$O}"` (legitimate separate-directory behavior) |
| `scripts/orchestrator-harness/cell-dispatch-recv.test.sh` | isolate suite env after `T` creation and in `recv()` (unset `O_WORK`, `ENV_FILE`, `RECV_HARNESS_DIR`, `AGENT_INFRA_PATH`, `GIT_*`, `GH_REPO`; fixture `HOME`/`TMPDIR`) | receiver fixture measurements are independent of caller env; T4d/T4b/T4g pass under ambient and clean env |
| `scripts/orchestrator-harness/worker-supply.test.sh` | line 505 success label quoting | no command substitution, no `clean: command not found`, same assertions |
| `tests/gh-shim/run.sh` | top-level scrub + fixture `HOME`/`TMPDIR`, suite default `AGENT_GH_GATE_LOCK_TIMEOUT_MS=60000`, explicit `2000` on 16(b) arm | concurrency/burst arms measure the cap/cooldown, not scheduler-induced lock fail-open; every assertion unchanged; 16(b) still pins prompt fail-open |
| `scripts/gh-shim/gh` | **not changed** | fail-open and lock timeout semantics unchanged |

## Implementation steps (TDD)

1. Record red on the untracked tree before edits:
   - run `nonblocking-dispatch.test.sh` under ambient env (`14/11`) and isolated env (`28/0`);
   - run `cell-dispatch-recv.test.sh` under ambient env (`67/1`, T4d);
   - run the two concurrency reproductions under CPU starvation (`taskset -c 0` + hogs) at shipped defaults and with ambient gate knobs; capture `saw 3` / `refusals > 1` and `events.log` `lock_acquire spent 2000ms`;
   - run `worker-supply.test.sh` and capture line 505 `clean: command not found`.
2. Edit the four test files only. Keep every assertion string/count unchanged at the existing arms; add only env isolation, the competing-controller marker guard, the ledger_rows helper with an explicit three-branch fixture arm (absent path → `0` and empty stderr; existing unreadable path — a directory at the ledger path, root-safe — → `UNREADABLE`; readable ledger → row count), and the explicit fixture lock-timeout knob.
3. Prove green in both clean and dirty ambient env:
   - nonblocking: clean `32/0`, dirty ambient (`O_WORK`, `ENV_FILE`, `RECV_HARNESS_DIR`, `AGENT_INFRA_PATH`, poisoned `GIT_*`, quoted `HOME`/`TMPDIR`) `32/0` — the 28 pre-existing assertions plus the 3 T9 `ledger_rows` assertions and the I1 competing-marker assertion — competing marker absent;
   - receiver: clean `68/0`, dirty ambient (`O_WORK=/home/cmux/orchestrator`, `ENV_FILE=...`, `RECV_HARNESS_DIR=...`, `AGENT_INFRA_PATH=...`) `68/0`;
   - worker-supply: baseline `128/0` at HEAD → same pass count and rc 0 after edit, with no `clean: command not found` on stderr;
   - gh-shim: full `bash tests/gh-shim/run.sh` green clean AND under the CPU-starvation repro; full `bash tests/gh-shim-retry/run.sh` unaffected/green.
4. Mutation/non-vacuity checks (temporary local edits only, reverted):
   - remove the per-invocation `O_WORK` binding / env scrub in nonblocking suite → dirty env run reds / competing marker is touched;
   - temporarily change concurrency arm assertion to allow cap 4 (or run with product cap bypass via ambient slot before scrub) → assertion would fail → restore;
   - confirm T1 still fails if launcher behavior is broken (the stub returns 1 path stays driven).
5. Commit plan + test changes in coherent commits, push, open draft PR referencing `Closes #4295`, run fresh-context code/test review to `NO ISSUES FOUND`, then `record-review.sh` at exact HEAD. Do not merge.

## Review Scope Contract

**Class:** code
**Risk surface** — what this change can break, each with the check that would catch it:
- R1 Ambient caller environment still leaks into `nonblocking-dispatch.test.sh` or `cell-dispatch-recv.test.sh` → run both suites under the dirty ambient env used in reproduction (with `O_WORK`, `ENV_FILE`, `RECV_HARNESS_DIR`, `AGENT_INFRA_PATH`, `GIT_*`, `HOME`, `TMPDIR`) and get 32/0 and 68/0.
- R2 Isolation weakens existing dispatcher/receiver assertions or bypasses fixture stubs → existing T1/T1b/T6/T7/T2/T8 and T4/T4g arms still drive the shipped scripts and fail on the bad-launcher paths; competing controller marker file stays absent; T4d still asserts fixture PATH order.
- R3 T4/T7 missing-ledger diagnostics regress: missing ledger prints shell error or is confused with unreadable, unexpected rows stop failing → an explicit suite arm drives all three `ledger_rows` branches (absent path → `0` with empty stderr; existing unreadable path — a directory at the ledger path, root-safe — → `UNREADABLE`; readable ledger → row count), and T4/T7 still fail on non-zero rows; run suite with stderr captured and assert no `No such file or directory`. Deleting the unreadable branch reddens the arm.
- R4 gh-shim suite mutates real HOME/TMPDIR or ambient gate knobs still affect it → suite sets fixture HOME/TMPDIR; run with poisoned `AGENT_GH_GATE_SLOT`/`AGENT_GH_GATE_MAX_INFLIGHT`/`HOME` and confirm the full suite is green and no file created under caller HOME.
- R5 gh-shim concurrency/burst arms remain flaky under CPU starvation, or pinning the lock timeout weakens the cap/cooldown assertion → run full suite under the CPU-starvation harness and see 13(a) saw<=2 seen=4 and 13(e) refusals=1; temporarily deleting/neutering the cap logic (mutation) shows the assertions still fail.
- R6 16(b) fail-open arm becomes slow or inert after the suite-wide lock-timeout change → 16(b) explicitly sets `AGENT_GH_GATE_LOCK_TIMEOUT_MS=2000` and still reports fail-open within its 15 s bound.
- R7 worker-supply success label still executes a command or emits stderr → run `worker-supply.test.sh` and assert rc 0, same `128` passed / `0` failed baseline count, and no `clean: command not found` in stderr/output.
**Out of scope — must NOT be raised**:
- pre-existing defects outside the diff · style/prose preference with no behaviour change
- architectures the plan did not propose · incidental test/fixture shape
- changing product `O_WORK` precedence or gh-shim fail-open behavior (documented decisions)

**Acceptance:** every `R<n>` has its named evidence, and no open item remains on the declared surface.

## Verification plan

- Repro/TDD evidence for all four files, clean + dirty ambient env, full `tests/gh-shim/run.sh`, `tests/gh-shim-retry/run.sh`, `scripts/orchestrator-harness/nonblocking-dispatch.test.sh`, `scripts/orchestrator-harness/cell-dispatch-recv.test.sh`, `scripts/orchestrator-harness/worker-supply.test.sh`.
- Shell syntax check `bash -n` on changed files.
- Fresh-context code + test review to `NO ISSUES FOUND`, then `record-review.sh` at exact HEAD; draft PR only, no merge.
