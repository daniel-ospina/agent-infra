---
title: "Restore the checkpoint escape under the gh/quota PATH shim via handler-owned command provenance"
type: engineering
domain: operations
doc_status: live
created: 2026-12-15
subjects.team: organisation-design-team
aboutSubjects: organisation-design-team
aboutObjects: agent-infra
---
<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/1868#issuecomment-7736023864 -->
<!-- plan-review: cycles=2, status=threat-surface-covered, version=2.3.0 -->

# Restore the checkpoint escape under the gh/quota PATH shim via handler-owned command provenance

> **For Pi:** Use `executing-plans` to implement this plan task-by-task.

**Goal:** Make the `sequence-enforcer` checkpoint escape (the sole-command `parallel_work_check` invocation) and the #1418 stale-branch remedy set evaluate the CALLER's original command while the executed command keeps the `review-enforcer` #984 `export PATH=…` prefix (single, dual and quota-only layers), so the mandatory checker is no longer inert — 0 false blocks, 0 false advances.

**Team:** organisation-design-team

**Architecture:** Add one zero-dependency shared module (`extensions/shared/command-provenance.ts`) that stores handler-owned provenance in a **process-global** `WeakMap` keyed by the `tool_call` event object (under a `Symbol.for` cell on `globalThis`, because Pi's loader gives every extension its own jiti module graph with `moduleCache: false`). `review-enforcer` records the caller's raw command and the exact shimmed text it wrote into `event.input.command` right after the #984 mutation. `sequence-enforcer` reads the provenance ONLY in its checkpoint gate validation path: `intact` (recorded executed text still equals `event.input.command`) → validate the checkpoint grammar/remedy rules against the recorded caller command; `changed` (another handler mutated the command after the shim) → **explicit fail-closed refusal in BOTH checkpoint branches (pending AND fresh-ok)** — an explicit `provenanceChanged` refusal in `validateToolCall`'s checkpoint branch, never a value that merely fails one regex (an empty/benign command would fall through `block:false` in the fresh-ok branch, which is a fail-open); `none` (no provenance record — e.g. shim disabled or reverse handler order) → validate the current command exactly as today. Non-checkpoint validation, the executed command text, the grammar, the remedy rules, the token contract and all other gates are unchanged.

**Tech Stack:** TypeScript (tsx), Node built-ins, Pi extension API (`tool_call` handler composition), bash git fixtures, the vendored stock checker `scripts/parallel_work_check.sh` + `scripts/parallel_work_check.py`.

## Execution constraints (operator-mandated 2026-12-15 — SUPERSEDE every `npx tsx` command below)

These constraints are mandatory and override any plain `npx tsx` invocation in this plan or its tasks:

- **Exclusive isolated test runner.** ALL fixture runs — baseline, mutation, nested test processes, SDK/typecheck, and any test command run by a verifier — MUST run from the worktree root through the preverified CI runner:
  `bash /home/cmux/orchestrator/ai1868-checkpoint-shim/inspect-AT7UdqAC/archive.sh <tsx|tsc|node|pytest> <args>`.
  It creates a disposable synthetic HOME + all user/platform config paths + clean PATH + a **private tmpfs `/tmp`** (`bwrap --unshare-all --clearenv --tmpfs /tmp`, no network, no live credentials) BEFORE loading Node, and verifies the live `gh` shim link/target metadata/digest and host enforcement-marker snapshot around each invocation (rc 73/74 = live impact, STOP). The private tmpfs covers #4694's literal `/tmp/agent-sequence-mode` and `/tmp/agent-issue-complexity` marker paths for every run including on interruption. No plain `npx`, `npm`, direct test execution, or ad hoc runners.
- **Both suites must be safe when normally run by others, not only through the wrapper.** `extensions/shared/test-disposable-home.ts` (test-only, zero-dep) is imported LITERALLY FIRST as a side-effect import in `extensions/sequence-enforcer/sequence-enforcer.test.ts` AND `extensions/review-enforcer/index.test.ts`, before any import that captures the home directory at load (`review-enforcer` `NEUTRAL_GH_SHIM_DIR`, `sequence-enforcer` `BRIDGE_DIR`). It mkdtemp's a disposable root and sets synthetic outer (`HOME`) + inner (`PI_CODING_AGENT_DIR`, XDG/appdata) paths, `USERPROFILE`, `TMPDIR`, and sanitizes `PATH` (drops live `~/.pi/agent/shims`, `$O/gh-limit`, `$O/gh-rest`) and clears inherited `AGENT_GH_SHIM_DIR`, `AGENT_GH_LIMIT_DIR`, `O`, `AGENT_GH_SHIM`, `AGENT_GH_LIMIT`, `PARALLEL_CHECK_*`, and inherited mode/skip vars; it cleans up synchronously on exit/error/signal. No test may reference the live account HOME or an active shim path.
- **Order guard + synthetic sentinel + subprocess coverage.** Before the first possible materialization each suite asserts the exact synthetic `NEUTRAL_GH_SHIM_DIR` (derived from the disposable HOME) and that `HOME`/XDG/`PI_CODING_AGENT_DIR` are synthetic; includes an executable synthetic sentinel regression proving materialization lands only in the disposable root, and subprocess coverage proving a spawned child inherits the synthetic env and resolves no live shim.
- **Hermetic nested subprocess.** The pre-existing `#1770.20` child (sequence-enforcer) and `runDriver` (review-enforcer) spawn `npx`; under the isolated runner (disposable HOME/empty npm cache/clean PATH) they must not depend on an ambient npm cache. BOTH are replaced with the current tsx-runner invocation (`process.execPath` + `process.execArgv` + driver) so the children stay offline and hermetic.
- **No production routing / user-home changes.** Live account `HOME`, deployed config and active sessions are untouched; the incident (issue #1868 comment 7736778864) must never recur.

## Integration Surface Map

| # | Surface | Type | Data Flow | Test Layer | Contract | Key Failure Modes |
|---|---------|------|-----------|------------|----------|-------------------|
| 1 | `review-enforcer` `tool_call` handler → `event.input.command` mutation | State mutation | In (caller raw command) → Out (event.input.command = `export PATH=…\n<raw>`) | Handler-level regression via real factory (`sequence-enforcer.test.ts`, zero-dep) + real Pi loader (`review-enforcer/index.test.ts`, SDK-bearing) | Prefix is one line + command, single `[shimDir]`, dual `[quota, shimDir]`, quota-only `[quota]`; `AGENT_GH_SHIM=0` → no mutation (`null`), `AGENT_GH_LIMIT=0` → shim-only prefix (NOT null); provenance recorded ONLY on actual mutation | Prefix dropped or altered; provenance recorded when no mutation happened; double prefix; handler order dependence |
| 2 | `sequence-enforcer` checkpoint gate (`validateToolCall` + handler) | State / event | In (event + provenance) → Out (block/allow + advancement) | Handler-level regression via real factory (gate mode, pending + fresh-ok checkpoints) | `intact` → grammar sees recorded caller command; `changed` → fail closed; `none` → current command; grammar and remedy regexes byte-identical | Wrong-phase/appended/lookalike/caller-field/changed-input admitted; `checkpoint_token_fresh` or remedy set still inert; false advance |
| 3 | Cross-extension provenance channel | Shared state across module graphs | Internal | Unit/two-instance (`?instance=2`, a new test row in `sequence-enforcer.test.ts`) + real Pi loader (`discoverAndLoadExtensions` + `ExtensionRunner.emitToolCall`, `review-enforcer/index.test.ts`) | `globalThis[Symbol.for("pi.agent-infra.command-provenance.v1")]` → `WeakMap<event, {rawCommand, executedCommand}>` | Module-local copy (inert across Pi's per-extension jiti graphs — the #1419/#1868 class); caller-forged field; leak after call |
| 4 | Real stock checker + token file | External process / filesystem | Out (shimmed sole command run in bash) → In (token file written only on CLEAR) | Integration in isolated scratch repo + temp token path (no real `/tmp/parallel-check-token.*`, no live board) | `plan` (C3) and `implement` (C4) real verdicts write `{phase, verdict:"CLEAR", ts, repo, mode:"no-board-skip"}`; non-CLEAR unlinks | Token forged/faked; stale/corrupt/wrong-phase/no-result advancing; behind-origin STALE advancing |
| 5 | `review-enforcer` SDK import boundary for the zero-dep suite | Import boundary | Static import | Zero-dep `verify` suite import + `extensions/shared/tool-call-event.test.ts` consumer pin + `tool-call-event-parity.test.ts` | `isToolCallEventType` imported from `../shared/tool-call-event.js` (the repo's ONE parity-pinned copy) | `verify` job import failure (missing pi package); drift from real SDK export |
| 6 | Pi loader / handler dispatch semantics | Runtime contract / events | In (one event object, sequential handlers) | Integration via real `discoverAndLoadExtensions` + `ExtensionRunner.emitToolCall` | Same `event` object reaches every handler; one jiti graph per extension path | Event cloned between handlers; per-extension graph isolates provenance (inert fix) |

### Bug Pattern Flags
- **Silent function skips:** the #1868 defect itself — the documented escape silently never fires. Covered by the composed-handler positive controls (plan + implement) and the real stock checker e2e.
- **Conditional guards:** the checkpoint branch (`intact` / `changed` / `none`), wrong-phase guard, `checkpoint_token_fresh` re-run guard and each remedy verb; every refusal branch gets a negative control AND a mutation proof (delete/neuter the branch → the guarding assertion goes red).
- **State mutation / shared mutable input:** the shared `event.input.command` is the seam; provenance is handler-owned (WeakMap, not a caller-settable field) and bound to the exact executed string.

### Checklist Notes
- Tests must NEVER write the live token path: use `PARALLEL_CHECK_TOKEN_FILE` (or `_setTokenFileForTest`) into a `mkdtemp` dir and clear board env vars in the child env; restore env after each case.
- No token manufacture: the positive e2e cases must run the REAL `scripts/parallel_work_check.sh <phase>` through `bash -c` on the exact `event.input.command` the handlers produced; negative token cases may write a corrupt/stale token only to prove it is REFUSED (never to pass).
- **Suite self-isolation (#1868 incident acceptance):** both suites install the test-only disposable-home side-effect import before any home-capturing import, assert the synthetic `NEUTRAL_GH_SHIM_DIR` guard, and carry a synthetic executable sentinel + subprocess isolation regression; all runs go through `/home/cmux/orchestrator/ai1868-checkpoint-shim/inspect-AT7UdqAC/archive.sh`.
- E2E binding mechanism (named, not assumed): the scratch repo is a clone of a **local bare origin** (so `git fetch origin main` runs offline), and the enforcer is bound to it with `PARALLEL_CHECK_REPO=<scratch repo path>` in `withEnv` — `bindingRepo()` then runs the checker's own `git -C <scratch> remote get-url origin` (`sanitizeRemoteUrl` leaves a local path byte-identical on both sides), matching the token's `repo` field; no `_setRepoForTest` seam and no network origin.
- The quota-only prefix shape (`review-enforcer:426`) is unreachable through the handler in this tree because `resolveGhShimDir()` falls back to the checkout's executable `scripts/gh-shim` (`AGENT_GH_SHIM=0` returns `null`, not quota-only). The composed-handler positive controls cover single and dual PATH entries; the quota-only prefix is pinned by the existing direct `withGhLayers("true", null)` assertion (`review-enforcer/index.test.ts:7489`) and the provenance mechanism is prefix-shape agnostic (it binds to whatever executed text `withGhLayers` set) — covered by a provenance unit case using that exact quota-only prefix string.
- Handler load order is OS `readdirSync` order (unsorted): the composed harness drives the observed order (review-enforcer then sequence-enforcer) AND the reverse order must still admit the raw command.

### Verification Plan

**Domain(s):** code
**Complexity:** Architecture=standard, UX=low, Ontology=low, Accessibility=low

| # | Skill | Depth | Reason |
|---|-------|-------|--------|
| 1 | test-writing | standard | Handler-level regression + refusal-branch negative controls in both existing wired suites (test-first, base red shown first) |
| 2 | test-integration | standard | Real stock checker e2e in an isolated scratch git repo + temp token path, for PLAN and IMPLEMENT phases |
| 3 | test-review | standard | Required review gate on the new tests after they are green |

| Skill | Reason |
|-------|--------|
| test-e2e (Playwright) | Not applicable — no UI/browser surface |
| ux-verification | Not applicable — no UI |
| content/config/research-verification | Not applicable — no content/CI-config/research artifact (a new file under `extensions/shared/` is an existing symlinked entry, verified by the repo's `check-pi-config-extensions.sh`) |

## Task 1: Failing composed-handler regression on base (test-first)

**Intent:** Prove the defect through the REAL `review-enforcer` then `sequence-enforcer` `tool_call` handlers before any source change, so the regression can fail.
**Acceptance:** On base (HEAD 33768429ee), the composed test drives one `bash` event through both real extension factories (sequentially, same event object) at a pending `implement` checkpoint with the gh shim active; the exact raw sole-command printed by `gateGuidance` is BLOCKED (red). Record the red output.
**Files:**
- Modify: `extensions/sequence-enforcer/sequence-enforcer.test.ts` (add a composed-handler harness + base-red positive controls for single and dual PATH layers, and the real-checker e2e skeleton)

**Step 1:** Add the composed harness: a `fakePi()`-style registrar per extension that awaits all `tool_call` handlers sequentially on the SAME event object (mirroring `runner.js:957-971`), plus a helper to create the review-enforcer factory and sequence-enforcer factory.
**Step 2:** Add the positive control: pending checkpoint (`token_phase: "implement"`), `AGENT_SEQUENCE_MODE=gate`, a temp gh shim dir (`AGENT_GH_SHIM_DIR`) → call the exact `gateGuidance` shell command; assert NOT blocked (and `event.input.command` starts with `export PATH=`).
**Step 3:** Run `bash /home/cmux/orchestrator/ai1868-checkpoint-shim/inspect-AT7UdqAC/archive.sh tsx extensions/sequence-enforcer/sequence-enforcer.test.ts` → the new positive controls FAIL (blocked) on base. Record the failure output (isolation regression must be in place first).

## Task 2: Shared provenance module + wiring in both handlers

**Intent:** Give the checkpoint gate a handler-owned, un-spoofable view of the caller's original command while the executed command keeps the #984 PATH prefix.
**Acceptance:** `extensions/shared/command-provenance.ts` exists (zero-dep); `review-enforcer` records provenance right after mutating `event.input.command`; `sequence-enforcer` uses it ONLY for the checkpoint validation path; Task 1's red tests pass; all pre-existing tests stay green.
**Files:**
- Create: `extensions/shared/command-provenance.ts`
- Modify: `extensions/review-enforcer/index.ts` (import + record after `event.input.command = shimmed`)
- Modify: `extensions/sequence-enforcer/index.ts` (import + compute the checkpoint-validation command; use it for the checkpoint-branch `validateToolCall` calls only)

**Step 1:** Implement `command-provenance.ts`: `globalThis[Symbol.for("pi.agent-infra.command-provenance.v1")]` → `WeakMap<object, {rawCommand, executedCommand}>`; `recordCommandProvenance(event, rawCommand, executedCommand)`; `readCommandProvenance(event, currentCommand)` → `{state:"none"}` | `{state:"intact", rawCommand}` | `{state:"changed"}`. No helper returns an empty/benign sentinel for `changed` — the handler passes the explicit `changed` state so both checkpoint branches refuse it.
**Step 2:** review-enforcer: call `recordCommandProvenance(event, rawCommand, shimmed)` inside `if (shimmed !== null) { event.input.command = shimmed; ... }`.
**Step 3:** sequence-enforcer handler: compute the provenance state for bash events in the checkpoint branch; pass the recorded caller command when `intact` and pass an explicit `provenanceChanged` refusal flag to `validateToolCall` when `changed` so BOTH the fresh-ok branch and the pending branch return `{block:true, reason: …provenance…}` (an empty/benign sentinel is NOT enough: the fresh-ok branch returns `block:false` for any command that does not match `CHECKPOINT_ESCAPE_RE`, so a sentinel would fail open there). `none` → validate the current command exactly as today. Non-checkpoint validation and the executed command text are untouched.
**Step 4:** Run the composed tests → green; run both existing suites → green.

## Task 3: Zero-dep import boundary for the composed suite

**Intent:** Make the real `review-enforcer` factory importable in the zero-dep `verify` job so the composed regression runs per-PR (not only post-merge).
**Acceptance:** `extensions/review-enforcer/index.ts` imports `isToolCallEventType` from `../shared/tool-call-event.js`; `extensions/shared/tool-call-event.test.ts` consumer pin names `extensions/review-enforcer/index.ts`; both suites and `extensions/shared/tool-call-event.test.ts` pass with no `node_modules` present under `extensions/review-enforcer`.
**Files:**
- Modify: `extensions/review-enforcer/index.ts:2` (import source)
- Modify: `extensions/shared/tool-call-event.test.ts` (consumers pin; header line 6 comment)
- Modify: `extensions/shared/tool-call-event.ts:6` (consumer list comment names skill-enforcer, sequence-enforcer, review-enforcer)

**Step 1:** Switch the import to the shared zero-dep copy (single home for the predicate, parity-pinned against the real SDK export by `extensions/verification-gate/tool-call-event-parity.test.ts`).
**Step 2:** Update the consumer pin list and the header comment; run `bash /home/cmux/orchestrator/ai1868-checkpoint-shim/inspect-AT7UdqAC/archive.sh tsx extensions/shared/tool-call-event.test.ts` and `extensions/verification-gate/tool-call-event-parity.test.ts` (SDK installed in verification-gate? run the zero-dep one; parity where installed).

## Task 4: Full negative-control matrix + real stock checker e2e (PLAN and IMPLEMENT)

**Intent:** Prove 0 false blocks and 0 false advances across every required case, through both real handlers in observed order, with the real stock checker producing fresh phase-correct results.
**Acceptance:** Each of the following is asserted through the composed handlers (single AND dual PATH variants for the positive cases):
- correct-phase sole checker admitted; executed `event.input.command` keeps the exact `export PATH=…` prefix (single `[shimDir]`, dual `[quota, shimDir]`) — gh/quota routing preserved. The quota-only prefix shape (`review-enforcer:426`) is NOT reachable through the handler while `scripts/gh-shim` exists (see Checklist Notes): it is covered by the existing direct `withGhLayers(cmd, null)` assertion in `review-enforcer/index.test.ts:7489` plus a provenance unit case using that exact quota-only prefix string (record → intact raw);
- wrong-phase checker blocked at the pending checkpoint;
- appended/chained command blocked (`… implement; true`, `… implement && …`, second line);
- lookalike prefix (caller writes `export PATH="<shim>":"$PATH"\n<checker>` as the raw command) blocked;
- caller-supplied raw fields (`event.input.__rawCommand`, `rawCommand`, copies of the checker command) do not qualify;
- changed input (another handler mutates `event.input.command` after the shim) blocked in BOTH directions, each its own fixture/assertion: **(a)** raw command is a valid sole checker and the post-shim mutation makes it invalid/chained (catches a neutered `changed` check / always-intact); **(b)** raw command is benign/invalid and the post-shim mutation turns it into a valid sole checker (catches a neutered fail-closed `changed` branch that evaluates the current command); AND the changed case at a **fresh-ok** checkpoint (where a non-matching command normally returns `block:false`) must be blocked too (catches the fresh-ok fail-open);
- reverse handler order (sequence-enforcer first) still admits the raw sole checker;
- stale-branch remedy set at a pending checkpoint (`git fetch`, `git status`, `git diff`, `git rebase origin/main`, `git add <unmerged>`, `git rm <unmerged>`) is admitted through the shimmed command, and non-remedy git commands stay blocked;
- `checkpoint_token_fresh` re-run block fires at a fresh-ok checkpoint through the shimmed command;
- provenance channel two-instance test (`?instance=2`, in `sequence-enforcer.test.ts`, mirroring `kill-switch.test.ts:378-395`): import `command-provenance.ts` as two distinct module instances; record in instance 1 → instance 2 reads `intact`; mutate the text → `changed`; clear/absent → `none` (catches a module-local store — mutation M5);
- real stock checker e2e in an isolated scratch repo (local bare origin + clone up to date; `PARALLEL_CHECK_REPO=<scratch repo path>` so `bindingRepo()` matches the token's repo; temp `PARALLEL_CHECK_TOKEN_FILE`; no board env):
  - PLAN: checkpoint `token_phase:"plan"` → handlers allow the exact `…/scripts/parallel_work_check.sh plan` → run the real shimmed command via `bash -c` in the scratch repo → verdict CLEAR (no-board-skip) writes a fresh `phase:"plan"` token → stepIndex stays 0 at `tool_call`, advances to 1 only at `tool_result`;
  - IMPLEMENT: checkpoint `token_phase:"implement"` → same with `… implement` → C4 CLEAR (no-board-skip, behind=0) writes `phase:"implement"` token → advances only at `tool_result`;
  - STALE implement: scratch clone behind origin → real checker prints STALE and unlinks the token → `tool_result` does NOT advance;
  - invalid/stale/wrong-phase token file written directly → `tool_result` does NOT advance; no `tool_result` → no advance.
**Files:**
- Modify: `extensions/sequence-enforcer/sequence-enforcer.test.ts`

**Step 1:** Add the negative controls (each with its own assertion) — each MUST go red if the corresponding branch is neutered (mutation proof in Task 6).
**Step 2:** Add the real-checker e2e helper (mkdtemp scratch repo: `git init --bare origin.git`, clone, commit, push to `main`, clone again for the clone-under-test; `PARALLEL_CHECK_REPO=<scratch clone>`, temp `PARALLEL_CHECK_TOKEN_FILE`, `withEnv` for `AGENT_SEQUENCE_MODE=gate`, `AGENT_GH_SHIM_DIR`, `PARALLEL_CHECK_TIMEOUT_SECS=60`, cleared board env).
**Step 3:** Run the whole suite → green; record the PLAN and IMPLEMENT fresh-result outputs.

## Task 5: Real Pi loader + input-identity verification (SDK-bearing suite)

**Intent:** Verify the provenance survives Pi's ACTUAL extension loading (a fresh `jiti` with `moduleCache: false` per extension path) and that one event object flows through both handlers.
**Acceptance:** In `extensions/review-enforcer/index.test.ts` (pi devDep installed): `discoverAndLoadExtensions([reviewPath, sequencePath], tempCwd, tempAgentDir)` loads both extensions without errors; an `ExtensionRunner` drives `emitToolCall` with one event object; the review-enforcer handler prefixes `event.input.command`, sequence-enforcer admits the pending-checkpoint escape (single and dual PATH variants), the shared predicate module is a distinct instance per graph but the provenance cell is shared, and a tampered `event.input.command` is blocked.
**Files:**
- Modify: `extensions/review-enforcer/index.test.ts`

**Step 1:** Add the real-loader test (hermetic temp cwd/agentDir; no real ~/.pi extension discovery; env restored).
**Step 2:** Run `bash /home/cmux/orchestrator/ai1868-checkpoint-shim/inspect-AT7UdqAC/archive.sh tsx extensions/review-enforcer/index.test.ts` → green.

## Task 6: Mutation attribution proofs + refusal-branch mutations

**Intent:** Prove every new assertion discriminates and every refusal branch is load-bearing.
**Acceptance:** For each mutation below, apply it ONLY to a disposable copy inside the sandbox (a temp tree/driver or disposable copy — NEVER the implementation worktree or any live file; every run goes through `bash /home/cmux/orchestrator/ai1868-checkpoint-shim/inspect-AT7UdqAC/archive.sh`) , run the targeted suite, observe the guarding assertion RED, and paste the red output in the PR body:
- M1 delete the `recordCommandProvenance` call in review-enforcer → composed positive controls go red (escape inert again);
- M2 neuter the `intact` branch (use current command) → composed positive controls go red;
- M3 neuter the `changed` fail-closed branch (evaluate the current command instead) → changed-input fixture (b) (raw benign → post-shim mutated to a valid sole checker) goes red;
- M4 neuter the provenance `changed` check (treat any record as intact) → changed-input fixture (a) (raw valid sole checker → post-shim mutated invalid) goes red;
- M5 move the provenance store to a module-local `WeakMap` (not `globalThis`) → the `?instance=2` channel test goes red;
- M6 delete the wrong-phase refusal (admit any phase) → wrong-phase negative control goes red;
- M7 delete the `checkpoint_token_fresh` re-run guard → fresh-ok re-run negative control goes red;
- M8 make the real-checker e2e accept a STALE verdict (write token on STALE) → STALE-does-not-advance assertion goes red.
**Files:** none committed (temp copies).

## Task 7: Verification, commit, PR, review

**Intent:** Close PROVE + the pre-PR gates and open one draft PR with the Review Scope Contract, proof per risk and mutations.
**Acceptance:** typecheck/compile as applicable; both extension suites + shared tool-call-event suite + `scripts/test_parallel_work_check.py`; VGATE verify files covering every staged path with PASS; `check-pipeline-compliance.sh --issue-only` pre-PR pass; draft PR `Closes #1868` with contract evidence; fresh independent Pi task code-review at the exact final head (required panel + second-model gate); review evidence comment posted; `scripts/record-review.sh --evidence comment:<id>` run ONCE at the final head; `--check-carry` verified. No merge/CI management.
**Files:**
- Create: `docs/plans/2026-12-15-issue-1868-checkpoint-shim-provenance.md` (already created by PLAN)
- All changed files committed with explicit `git add`

### Review Scope Contract

**Class:** gate-enforcement

**Risk surface** — what this change can break, each with the check that would catch it:
- R1 The composed handlers still block the valid correct-phase sole checker while a PATH layer is active (single or dual) → caught by composed-handler positive controls (single + dual) and the real stock checker PLAN + IMPLEMENT e2e; mutation M1/M2. (The quota-only prefix shape is unreachable through the handler while the checkout shim exists; it is covered by the existing direct `withGhLayers(cmd, null)` pin plus a provenance case with that exact prefix string — the provenance binds to whatever text was executed.)
- R2 The escape grammar, remedy rules or other gates are weakened/broadened (wrong phase, appended command, lookalike prefix, caller fields, changed input in either direction or at a fresh-ok checkpoint, fresh-ok re-run admitted) → caught by the negative-control matrix and mutation M3/M4/M6/M7.
- R3 The executed command loses the `export PATH=…` prefix, so gh/quota routing breaks → caught by exact prefix assertions on `event.input.command` for single and dual layers plus the existing direct quota-only pin (`review-enforcer/index.test.ts:7489`).
- R4 Provenance is module-local and therefore inert across Pi's per-extension module graphs (the #1419/#1868 class) → caught by the `?instance=2` two-instance channel test (a scheduled row in `sequence-enforcer.test.ts`) and the real Pi `discoverAndLoadExtensions` + `ExtensionRunner.emitToolCall` test; mutation M5.
- R5 Pre-existing checkpoint/token behavior changes (remedy set admitted too broadly, `checkpoint_token_fresh` still inert or wrongly blocking, non-checkpoint gates changed) → caught by the existing sequence-enforcer and review-enforcer suites staying green plus new remedy/fresh tests.
- R6 Advancement happens without a genuine fresh phase-correct CLEAR token, or fails to advance when the real checker produces one → caught by PLAN + IMPLEMENT real-checker e2e (binding via `PARALLEL_CHECK_REPO=<scratch repo>`, offline local bare origin) and the STALE/invalid/no-result negative controls; mutation M8.
- R7 Caller-supplied input fields can qualify the escape → caught by caller-field negative controls and the WeakMap (not caller field) structural assertion.
- R8 The zero-dep `verify` job breaks because review-enforcer is imported there, or the shared-predicate single-home pin breaks → caught by running both suites under the zero-dep invocation and `extensions/shared/tool-call-event.test.ts`.

**Threat classes** (gate-enforcement only) — in-scope bypass classes, each requiring a covering test:
- `T1` Forge provenance via caller-supplied raw fields (`__rawCommand`, `rawCommand`, any JSON field) → must NOT qualify.
- `T2` Textual prefix lookalike (caller writes the exact `export PATH="…":"$PATH"\n<checker>` two-line text) → must NOT qualify (whitespace reject on the caller's own text).
- `T3` Appended/prepended/chained or metachar/tab/NBSP/zero-width commands at a checkpoint → must stay blocked.
- `T4` Wrong-phase checker invocation at a pending checkpoint → must stay blocked with guidance.
- `T5` Changed input between handlers (an actor mutates `event.input.command` after the shim) → must fail closed in BOTH directions and in BOTH checkpoint branches (pending and fresh-ok); the escape does not qualify and a non-matching changed command is not silently allowed.
- `T6` Checker re-run at a fresh-ok checkpoint (`checkpoint_token_fresh`) → must be blocked (and now actually fires through provenance) — including when the post-shim text was changed (provenance-changed refusal covers it).
- `T7` PATH-layer routing loss / bypass: the executed command must keep the exact #984 prefix (single/dual via handler; quota-only shape by the existing direct pin); no checker or remedy command may execute without the injected layer.
- `T8` Token forgery/staleness: no advancement without a fresh phase-correct CLEAR token from the real checker; stale/corrupt/wrong-phase/no-result/STALE do not advance; provenance cannot mint a token.
- `T9` Cross-module-graph inertness: provenance must survive Pi's per-extension module graphs (`moduleCache:false`), else the fix is inert (the #1868 class).
- **Out of scope (declared):** a user/agent with filesystem write access forging the token file or editing the checker (#357 trust boundary is workflow-enforcement against honest-but-lazy agents, recorded in `extensions/shared/kill-switch.ts`); the operator kill switches `AGENT_GH_SHIM=0` / `AGENT_GH_LIMIT=0`; arbitrary shell-obfuscation beyond the recorded #357 grammar; handler load order (the fix must not rely on it — no provenance → current command).

**Out of scope — must NOT be raised** (note, file, do not chase):
- pre-existing defects outside the diff · style/prose preference with no behaviour change
- architectures the plan did not propose · incidental test/fixture shape
- CI workflow wiring changes (the new shared module is inside the already-wired `extensions/shared` symlinked directory; no `ci.yml` step changes)
- #4094, #4682 and any other issue not #1868

**Acceptance:** every `R<n>` has its named evidence, and no open item remains on the declared surface.
