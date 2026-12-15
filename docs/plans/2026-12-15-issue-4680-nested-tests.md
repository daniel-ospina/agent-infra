---
title: "check-untested-modules: recognize nested __tests__ .test/.spec tests for TS/TSX"
type: engineering
domain: operations
doc_status: live
created: 2026-12-15
subjects.team: organisation-design-team
aboutSubjects: organisation-design-team
aboutObjects: agent-infra
---
<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/4680#issuecomment-7721173874 -->
<!-- plan-review: cycles=2, status=clean, version=2.3.0 -->

# check-untested-modules: recognize nested `__tests__` `.test`/`.spec` tests for TS/TSX

> **For Pi:** Use `executing-plans` to implement this plan task-by-task.

**Goal:** Make `scripts/check-untested-modules.cjs` recognize conventional same-stem `.test` and `.spec` files inside a module directory's `__tests__/` folder for `.ts` and `.tsx` sources, while preserving every existing check, exemption, symlink, output, and exit-code behavior.

**Team:** agent-infra

**Architecture:** Extend `findTestFile()`'s literal candidate list with exactly two same-stem corresponding-extension paths under `__tests__/` after the three existing candidates. Add a zero-dependency CLI integration suite using real git fixtures and a mutation proof that removes the two new candidates in a temporary copy. No fuzzy matching, no shared-suite inference, no exemption or output changes.

**Tech Stack:** Node.js built-ins (`fs`, `os`, `path`, `child_process`, `assert`), temporary git repositories.

## Integration Surface Map

| # | Surface | Type | Data Flow | Test Layer | Contract | Key Failure Modes |
|---|---------|------|-----------|------------|----------|-------------------|
| 1 | `findTestFile()` candidate resolution | State / filesystem | In (module path) → Out (test path or null) | Integration (real CLI over temp git repo) | Exact same-stem same-extension candidates; legacy candidates stay first | New candidates missing/misordered; old precedence changed; fuzzy/shared-suite/other-subtree false PASS; mismatched extension accepted |
| 2 | CLI process contract (`--repo`, `--base-branch`, `--json`, `--warn`) | Process boundary | In argv/stdout/stderr → Out exit code + JSON/text | Integration (`spawnSync(process.execPath, ...)`) | Exit 0 success/warn, 1 strict untested, 2 usage; JSON fields and exact `details`; success JSON followed by summary | Wrong exit code; `--warn` broken; JSON counts/details drift; summary lost |
| 3 | Git diff discovery + symlink handling | External process / filesystem | In repo + `main...HEAD` added files → Out new-file list | Integration fixture with real `git init`, base commit, feature commit, symlink | Added `.ts/.tsx` discovered; symlink alias skipped, real target checked | Empty-diff fixture passes vacuously; alias reported untested; target coverage lost |
| 4 | Exemption classification + module output | State / filesystem read | In module content/path → Out exempt reason or test status | Integration via CLI JSON | Existing type-only/config/barrel/no-logic exemptions and reasons unchanged | Exemption order/reasons changed; exempt module newly tested/untested; output changed |

### Bug Pattern Flags
- **Conditional guard / false PASS:** candidate ordering and exactness are the guard; mutation proof deletes the two new candidates and must turn matching tests red.
- **Silent function skips:** `getNewFiles` returns `[]` on git errors; tests assert exact non-zero `new_files` and exact details so an empty diff cannot pass.

### Checklist Notes
- Fixtures must contain non-exempt modules: >2 non-export lines, a value export, and logic, otherwise `isExempt()` treats single-line value exports as pure re-export barrels.
- On the success path `--json` prints the JSON object followed by a human summary line; tests parse the JSON prefix and assert the trailing summary remains.

### Review Scope Contract
**Class:** code

**Risk surface** — what this change can break, each with the check that would catch it:
- R1 Conventional same-stem tests in a module's `__tests__/` are not recognized for `.ts`/`.tsx` → caught by nested positive tests (all four variants), nested precedence tests, and the mutation proof.
- R2 Existing sibling `.test`/`.spec`, bare `__tests__/base`, or candidate precedence breaks → caught by old-path and precedence assertions on the exact `test_file` returned.
- R3 Matching becomes fuzzy or over-broad (extension mismatch, unrelated stem, shared suite, different subtree, missing test) and produces a false pass → caught by exact `details.untested` assertions and JSON counts.
- R4 Exemption classification or reasons change → caught by exact `details.exempt` reasons and counts.
- R5 CLI exit codes, `--warn`, JSON counts/details, or success-after-JSON summary change → caught by success JSON + trailing-summary assertions, and mixed strict exit 1 / warn exit 0 assertions with stderr labels.
- R6 Symlink alias handling regresses → caught by alias-absent + real-target tested/untested assertions.
- R7 Tests pass vacuously (CLI not really executed, empty git diff, JSON parsing hides appended output, mutation removal is a no-op) → caught by exact non-zero `new_files`/details assertions, JSON-prefix tail assertions, and mutation source-line presence/removal checks.

**Threat classes** (gate-enforcement only): not applicable — `code` class.

**Out of scope — must NOT be raised** (note, file, do not chase):
- pre-existing defects outside the diff · style/prose preference with no behaviour change
- architectures the plan did not propose · incidental test/fixture shape
- CI workflow wiring for the new test file (brief restricts staged files to script, test, and plan doc)
- changes to exemption heuristics, diff discovery, or shared-suite/fuzzy test discovery beyond the two literal candidates

**Acceptance:** every `R<n>` has its named evidence, and no open item remains on the declared surface.

## Wiring

| Consumer / call site / reference | What it does |
|---|---|
| `scripts/check-untested-modules.cjs:124` `findTestFile(filePath)` | Sole implementation of candidate resolution; called internally at line 210 from `main()` for each non-exempt added `.ts/.tsx` module. |
| `scripts/check-untested-modules.cjs:250` `module.exports` | Exports `parseArgs, printHelp, isExempt, findTestFile, getNewFiles, main`; no other repo file imports or requires this module. |
| `scripts/check-untested-modules.cjs` `require.main === module` | CLI entry guard; direct `node scripts/check-untested-modules.cjs ...` execution. |
| `skills/commit-workflow/workflow/01-preflight.md:76` | Agent instruction: run `node scripts/check-untested-modules.cjs` for Medium+ changes. No code import. |
| `docs/ci-audit.md:214` | Inventory table listing `check-untested-modules` → `scripts/check-untested-modules.cjs`. Documentation only. |
| `docs/plans/2026-09-11-issue-708-entrypoint-symlink.md:89` | Historical audit row noting the `require.main === module` entry guard is symlink-insensitive. No runtime consumer. |
| `docs/plans/2026-09-07-issue-574-cache-timeout-fake-pi.md:47,145` | Historical plan notes on gate cost/behavior. No runtime consumer. |
| `extensions/shared/task-runs.test.ts:10` | Comment only: companion test satisfies `scripts/check-untested-modules.cjs`. No import/call. |
| `.github/workflows/*` | No workflow invocation or import of `check-untested-modules.cjs` at this head. |
| `scripts/check-untested-modules.test.mjs` (new) | New CLI integration test consumer; invokes the script as a real subprocess over temp git repos and a mutation copy. |

---

### Task 1: Pin the missing nested candidates with a RED CLI integration suite

**Intent:** Prove the four current false negatives and all preservation requirements through the real CLI before touching production code.
**Acceptance:** `node scripts/check-untested-modules.test.mjs` fails against the unmodified script for nested positives/precedence/symlink/mutation expectations, while old-path assertions already pass; mutation proof is non-recursive, uses the explicit CLI seam, and proves both nested-fail and legacy-pass against the mutant.

**Files:**
- Create: `scripts/check-untested-modules.test.mjs`
- Test: `scripts/check-untested-modules.test.mjs`

**Step 1: Write the failing test**

Standalone zero-dependency harness using Node built-ins (`node:assert`, `fs`, `os`, `path`, `child_process.spawnSync`) and temporary git fixtures. Test cases:
1. Nested `__tests__` positives for `.ts`/`.tsx` × `.test`/`.spec`, success JSON counts (`new_files`, `tested`, `untested`, `exempt`), exact `details.tested.test_file` paths, trailing success summary after JSON, and `--warn` exit 0.
2. Old paths and precedence: assert the full candidate chain with isolating fixtures where every higher and next candidate is present — sibling `.test` → sibling `.spec` → bare `__tests__/base` → nested `.test` → nested `.spec` — checking the exact `details.tested.test_file` returned for each adjacent pair.
3. Mixed fixture: exact `details.tested`, exact `details.untested` (mismatched extension, unrelated stem, shared suite not inferred, different subtree, missing test), exact `details.exempt` reasons (type-only, config, pure re-export barrel, no-logic), including at least one exempt fixture (e.g. config or pure re-export barrel) that ALSO has a matching nested `__tests__/<stem>.test.<ext>` and is asserted to stay in `details.exempt` with its exact reason and absent from `details.tested`/`details.untested`; strict exit 1 vs `--warn` exit 0, stderr labels, direct JSON parse on failure path.
4. Symlink alias vs real target: aliases skipped, real target tested/untested correctly, aliases absent from `details`.
5. Mutation proof: the test harness resolves its CLI through an explicit seam `CHECK_UNTESTED_MODULES_CLI` (default `<test dir>/check-untested-modules.cjs`) and honors `CHECK_UNTESTED_MODULES_MUTATION_CHILD=1` to skip the mutation-proof test in a child run (no recursion). Read the real script, assert the exact two new candidate lines exist, remove ONLY those two lines in a temporary copy, and assert the mutated copy retains the three legacy candidates and removed exactly two lines. Run a nested-fail invocation against the mutant (`--json` strict: exit `1`, `tested: 0`, `untested: 4`) and a separate legacy-pass invocation against the mutant (old-path fixture: exit `0`, all legacy modules still `tested`). Also run the test suite as a child with `CHECK_UNTESTED_MODULES_CLI=<mutant>` and `CHECK_UNTESTED_MODULES_MUTATION_CHILD=1`: assert non-zero exit, nested-positive/precedence assertions fail by name, and legacy assertions pass in the same run (the standalone harness records per-test results and exits non-zero at the end).

**Step 2: Run test to verify it fails**

Run: `node scripts/check-untested-modules.test.mjs`
Expected: FAIL on the nested `__tests__` positives (e.g. `src/a.ts` reported untested with only `src/__tests__/a.test.ts` present).

**Step 3: Commit (after Step 4 passes; stage only script, test, plan)**
No commit before the script fix.

### Task 2: Add exactly the two nested candidates

**Intent:** Resolve all four nested false negatives with literal same-stem corresponding-extension candidates and no behavior changes elsewhere.
**Acceptance:** The full test suite passes against the real script; mutation proof fails matching nested tests.

**Files:**
- Modify: `scripts/check-untested-modules.cjs` (`findTestFile` candidate list, lines 127-131)
- Test: `scripts/check-untested-modules.test.mjs`

**Step 1: Extend the candidate list after all current candidates**

```js
  const candidates = [
    path.join(dir, base.replace(/\.(ts|tsx)$/, '.test.$1')),
    path.join(dir, base.replace(/\.(ts|tsx)$/, '.spec.$1')),
    path.join(dir, '__tests__', base),
    path.join(dir, '__tests__', base.replace(/\.(ts|tsx)$/, '.test.$1')),
    path.join(dir, '__tests__', base.replace(/\.(ts|tsx)$/, '.spec.$1')),
  ];
```

**Step 2: Run test to verify it passes**

Run: `node scripts/check-untested-modules.test.mjs`
Expected: PASS (exit 0), including mutation proof and all JSON/exit-code/symlink/exemption assertions.

**Step 3: Run the checker itself on the worktree**

Run: `node scripts/check-untested-modules.cjs --repo . --json` and `node --check scripts/check-untested-modules.cjs`
Expected: no new untested modules introduced by this change; syntax check exits 0.

**Step 4: Commit**

Stage only `scripts/check-untested-modules.cjs`, `scripts/check-untested-modules.test.mjs`, and `docs/plans/2026-12-15-issue-4680-nested-tests.md`; commit with `git commit -F <unique message file>`.
