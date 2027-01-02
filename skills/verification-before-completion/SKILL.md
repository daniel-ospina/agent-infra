---
name: verification-before-completion
description: "Proof-of-work gate before claiming any task is done. Runs verification appropriate to the task type (code → typecheck+tests, deploy → browser screenshot, content → schema validate). Use whenever Pi is about to tell the user something is 'done' or 'fixed.' Not tied to commit-workflow — covers non-commit verification (research, content, config, deploy)."
subjects.team: organisation-design-team
allowed-tools: read write edit bash
version: 1.2.0
---
> ⛔ **This skill MUST be read in full — not skimmed.** Formal review gates depend on its workflow.
> Skipping steps silently bypasses quality checks. Missing gates = undetected breakages.

# Verification Before Completion

## Overview

Agents are comfortable saying "Fixed" or "Done" without evidence. This skill makes Pi **prove the work** before claiming success.

## When to Invoke

- After implementing a feature (before `commit-workflow` pre-flight)
- After deploying something (edge function, migration, config change)
- After writing content (editorial, deal, guide)
- After making configuration changes
- After fixing a bug
- After scoping an issue (confirm verification gates passed - see the `task-workflow-standard` note below)
- Before telling the user "this is ready" / "done" / "fixed"

## Scoping Verification

> **`task-workflow-standard` (agent-infra#2861) - this section does not apply, and its failure row is EXPECTED there.**
>
> `issue-scoping`'s `problem-verify` and `solution-verify` are **not dispatched** by that pipeline: its merged `PLAN-VERIFY` is the single pre-code round. So the plan comment deliberately carries **no `## Verification Gates` block** (`issue-scoping`'s Phase 8 banner says so), and "No Verification Gates section" is **not** a missing gate, **not** a pre-v5.1.0 skill, and **not** a human gate.
>
> The check that replaces it - same question (*did the pre-code review actually run?*), different artifact: the `<!-- plan-review: cycles=<n>, status=<clean|threat-surface-covered>, version=2.3.0 -->` signature in the plan doc, mirrored by `**Rounds:** <rounds> (verifiers: <count>, class: <class>)` in the plan comment. **Absent signature = stop and run PLAN-VERIFY**; present = verified. For the epic/project pipelines, everything below stands unchanged.

**⛔ MANDATORY before claiming scoping is complete.**

The `issue-scoping` skill (v5.1.0) has integrated verification gates — `problem-verify` and `solution-verify` (or `full-diamond-verify` for Micro). Each gate dispatches verifier sub-agents that check diamond quality (diverge thoroughness, converge rigor, quality over convenience).

This section is a **thin confirmation wrapper** — it does not re-verify. It confirms the gates ran and passed.

### Step 1 — Check Gate Results

Read the scoping plan comment:

```bash
gh issue view $ISSUE_NUMBER --json body -q '.body' | grep -A5 "Verification Gates"
```

Expected output (varies by tier):
```
## Verification Gates
<!-- Standard/Complex: -->
### problem-verify: N cycles, clean
### solution-verify: N cycles, clean
<!-- Micro: -->
### full-diamond-verify: N cycles, clean
```

### Step 2 — Gate Confirmation

| Result | Action |
|--------|--------|
| Both gates clean | ✅ Scoping verified. Proceed to label transition. |
| Gate shows "N issues remain" | ❌ Do NOT claim scoping done. Re-open the gate and re-verify. |
| No Verification Gates section | ⚠️ Scoping was run with pre-v5.1.0 skill. Gate missing — escalate to human. **`task-workflow-standard`: this row is EXPECTED — check the `plan-review` signature instead (note above); never escalate to a human on it.** |
| Micro tier: full-diamond-verify clean | ✅ Scoping verified (same check). |

### Step 3 — Evidence

```
## Scoping Verification — #N
**problem-verify:** N cycles, clean  (or **full-diamond-verify:** N cycles, clean for Micro)
**solution-verify:** N cycles, clean  (skip for Micro)
**Result:** ✅ Gates passed
```

No sub-agent dispatch needed — the gates already ran during scoping.

<HARD-GATE>

## Verifier Sub-Agent Dispatch (Code Changes Only)

For ALL code changes (any `.ts`, `.tsx`, `.js`, `.jsx`, `.sql`, `.json` file touched), dispatch an independent verifier sub-agent before claiming "done."

**Dispatch command:**
```
subagent(agent='verifier', task='[VGATE] verify files: <space-separated list>. Classification: <UI|backend|both>. Project root: <PROJECT_ROOT>.', cwd=<PROJECT_ROOT>)
```

The verifier runs typecheck + tests + lightweight test-quality gate for changed `.test.ts`/`.test.tsx` files.

Verifier result format:
```
ISSUE:
  check_type: <type>
  severity: P0|P1|P2
  location: <file>:<line> or [section name]
  description: <what's wrong>
  suggestion: <how to fix>
```

**Skip only when:** No code files were changed. **Micro fix fast-path (#6699):** For complexity:micro fixes (1 file, <20 lines, no schema changes), skip verifier sub-agent dispatch.

**Micro fix in-session commit:** Set `ELDATO_SKIP_VGATE=1` and `AGENT_SKIP_REVIEW_GATE=1` before session start, run typecheck + affected tests, commit normally.

</HARD-GATE>

## Outcome Verification (NEW — #6544)

**⛔ MANDATORY for all task completions where an issue exists.**

Before claiming "done," verify the desired USER OUTCOME was achieved.

### Step 1 — Check Verification Plan

```bash
gh issue view $ISSUE_NUMBER --json body -q '.body' | grep -A20 "Verification Plan"
```

### Step 2 — Outcome Test

| Outcome type | Verify by |
|---|---|
| User action → system response | E2E test or manual walkthrough |
| Process running continuously | Check daemon alive + health endpoint |
| UI element appearing | Screenshot or DOM assertion |
| Message delivered | Check receiving system (Slack, email) |
| Data persisted | Query the database/state file |
| Config applied | Read config + verify runtime behavior |

**Gate:** At least ONE outcome verification must pass with observable evidence.

### Step 3 — Evidence

```
## Outcome Verification — #N
**Expected:** <from issue>
**Method:** <how tested>
**Evidence:** <output, screenshot, log>
**Result:** ✅ PASS | ❌ FAIL | ⚠️ PARTIAL
```

### Step 4 — No Silent Skips

If outcome cannot be verified automatically: file a test gap issue, document manual steps, ask user to confirm.

## Change Classification (UI-visible)

```bash
cd <PROJECT_ROOT> && git diff --name-only HEAD~1 > /tmp/verify-changed.txt
grep -E '\.(tsx|css|scss)$' /tmp/verify-changed.txt  # UI files
grep -E '\.(sql|edge\.ts|functions/)' /tmp/verify-changed.txt  # backend files
```

| Files found | Classification |
|-------------|----------------|
| Only `.tsx`/`.css`/`.scss` | UI |
| Only `.sql`/`.edge.ts`/`functions/` | backend |
| Both | both |
| Neither | backend (default) |

## CTA Click-Through Checklist

- [ ] **Typecheck:** `npx tsc --noEmit` → 0 errors
- [ ] **Tests:** `npx vitest run --changed` → 0 failures
- [ ] **Build:** `npm run build` → exit code 0 (UI changes only)
- [ ] **Verifier sub-agent:** Dispatched and returned PASS
- [ ] **No regressions:** `git diff` shows only intended changes

## Proportional Verification Strategy

| Risk Level | Change Type | Verification |
|------------|-------------|--------------|
| Low | Docs, config, labels, i18n | Hash files only. No typecheck. |
| Medium | 1-3 TS/TSX files, no shared infra | Typecheck + tests + verifier (convergence-gated — see the 10-cycle cap below) |
| High | 3+ files, migrations, auth, shared infra, desktop app | Full suite + verifier (convergence-gated) + browser screenshot |
| Critical | Data migrations, auth changes, payment flows | Full suite + verifier + browser on all routes + schema validate |

## Isolated checkouts — never copy the repo (#1141)

Verification that needs a checkout other than the one you are in (proving a ref,
reproducing on `main`, mutation-probing a fix) MUST use a worktree, never a copy:

```bash
bash scripts/scratch-worktree.sh run --repo <repo> --ref <ref> \
  [--paths <dir,file> | --full] -- <verify-command...>
```

`run` shares the object store (no second `.git`) and **removes the worktree on
EXIT/INT/TERM/HUP**, so an interrupted verification leaves nothing behind.
`--paths` is a sparse checkout (a few KB); prefer it for path-scoped checks. It is
literal: absolute paths, `.`/`..`, and globs are refused, and an absent path fails
rather than yielding an empty checkout.

**BANNED for scratch checkouts:** `git clone`, `cp -R`, `cp -r`, `cp -a`, `rsync`
of the repo, `git archive | tar -x` into a temp dir. One measured review loop left
13 copies of ~126 MB each in `/private/tmp` and drove ~2.4M files of I/O per cycle
— the cost is I/O and filesystem churn, not disk. If you create a worktree by
hand, the trap is mandatory and MUST re-raise the status and name the repo (a trap
that does not `exit` swallows the signal and keeps running; one without `-C`
silently fails once the probe has changed cwd):
`REPO=<repo>; D="$REPO/.worktrees/scratch-$$"; git -C "$REPO" worktree add --detach "$D" <ref>; GD="$(sed -n 's/^gitdir: //p' "$D/.git" 2>/dev/null)"; trap 'rc=$?; rm -rf "${D:-/nonexistent}" 2>/dev/null || true; if [ ! -e "${D:-/nonexistent}" ]; then git -C "$REPO" worktree remove --force "${D:-/nonexistent}" 2>/dev/null || true; case "${GD:-}" in /*/.git/worktrees/*) rm -rf "$GD";; esac; else echo "leftover ${D:-?} - record KEPT so list shows it" >&2; fi; exit $rc' EXIT; trap 'exit 130' INT; trap 'exit 143' TERM`.
The trap removes the TREE first and only then deregisters: `git worktree remove --force`
drops the record even when it FAILS to delete the directory, so deregistering first would
leave a surviving checkout invisible to `list`, to a second `clean <path>` and to the
reaper (#1141).
Cleanup is TARGETED for a reason: a bare `git worktree prune` deregisters every
record whose directory is not currently stat-able — an unmounted volume, a
permission blip, a stale network mount — so it can silently destroy an unrelated
sibling worktree's checkout while its files sit on disk. Remove your own record
(the trap above reads its own `gitdir:` line); never prune the whole repo.

Before reporting done: `bash scripts/scratch-worktree.sh list --repo <repo> --root <the root you used>` must not show a
scratch worktree of YOURS. Clean only your own path (`scratch-worktree.sh clean
<path>`). A bare `clean --all` refuses to sweep (it cannot see a holder whose argv
does not name the path, so it would delete a sibling's in-flight probe);
`clean --all --force-all` is the deliberate sibling sweep — do not run it while
sibling sessions are running.
The check is ROOT-SCOPED (`$SCRATCH_WORKTREE_ROOT`, else `/tmp`), so a bare `list` is
a false PASS for a worktree created under another root.
 A verification claim that leaves scratch debris
falsifies itself.

## Review Loop (CPI-5 — Convergence-Gated)

When the verifier sub-agent returns issues: fix flagged issues → re-dispatch → repeat until clean. Max 10 cycles.

**Stuckness detection:**

| Signal | Threshold | Action |
|--------|-----------|--------|
| Fingerprint `location + severity` — **never** `description`/`suggestion` (a fresh reviewer re-words the same defect; hashing the wording makes recurrence read ~0 on a real stall) | — | — |
| Recurrence `|current ∩ prev| / |prev|` ≥ `stall_threshold` (default `0.8`) | Fingerprint-stall | Escalate to human with stuck issue + attempted fixes |
| Issue count non-decreasing 3 consecutive cycles — **fires on its own, regardless of recurrence** | Honest-stuck | The loop is not shrinking (churn, or issues outpace fixes) — escalate |
| No file changes 2 cycles | Zero-progress | Fixer making no progress — escalate |

> **Fire if `recurrence ≥ stall_threshold` OR the count is non-decreasing for 3 cycles.** Either alone is sufficient; they are independent signals for different pathologies. Recurrence picks the *label* only (`honest-stuck` when the count is not shrinking, else `fingerprint-stall`) — never a precondition for the count signal.

**Exit outcomes:** CLEAN (zero issues), Convergence (shrinking set → escalate), Stall, Honest-stuck, Capped (10 cycles).

## Pre-existing Failure Detection

⚠️ **A bare `git stash push`/`pop` here is NOT lane-scoped** — `refs/stash` is shared by every worktree of the repo, so a peer lane's stash landing on top would be popped into this tree and their ref dropped (#1264). Pin yours by nonce and restore by SHA:

```bash
cd <PROJECT_ROOT>
NONCE="pre-verify-$(git branch --show-current)-$(uuidgen 2>/dev/null || cat /proc/sys/kernel/random/uuid 2>/dev/null || date +%s%N)"
git stash push -u -m "$NONCE" >/dev/null 2>&1 || true
SHA="$(git log --walk-reflogs refs/stash --format='%H %s' | awk -v n="$NONCE" 'index($0,n){print $1; exit}')"
[ -n "$SHA" ] && git update-ref "refs/lane/$(git branch --show-current)/stash/$NONCE" "$SHA"
npx tsc --noEmit 2>&1 | tail -20 > /tmp/verify-base.txt; cat /tmp/verify-base.txt
# restore by SHA — never `stash pop` by position; only drop the shared entry if it is ours
[ -n "$SHA" ] && git stash apply "$SHA"
```

New failures (not in base) block "done" claim. Pre-existing failures are documented.

## Verification Strategy by Task Type

### Code Changes
```
npx tsc --noEmit 2>&1 | tail -5 > /tmp/verify-tsc.txt && cat /tmp/verify-tsc.txt
npx vitest run --reporter=verbose 2>&1 | tail -20 > /tmp/verify-tests.txt && cat /tmp/verify-tests.txt
```
Gate: 0 typecheck errors, 0 test failures. New modules must have test files.

### Deploy (Edge Functions, Migrations, Desktop App)
```
supabase functions list 2>&1
agent-browser open $PROD_URL --screenshot=/tmp/verify-deploy.png
```
Desktop app: invoke `app-test` skill.

### Content (Editorial, Deal, Guide)
```
agent-browser open <page-url> --screenshot=/tmp/verify-content.png
```

### Bug Fix
Reproduce before fix → apply fix → verify repro case passes → run covering test.

### Config Changes
```
cat <config-file> | python3 -m json.tool > /dev/null 2>&1  # JSON
# or language-appropriate validator
```
Gate: config parses without errors. If runtime-required, restart and check logs.

### Research/Decision Verification

Self-audit: was research invoked? Adversarial queries run? Contradictions resolved? Review cycle completed? Claims traceable to sources?

## Browser Verification (agent-browser)

- **Basic Health:** `agent-browser open <url> --screenshot=/tmp/verify-<task>.png`
- **Console Errors:** `agent-browser open <url> --console 2>&1`
- **Mobile Viewport:** `agent-browser open <url> --viewport=375x812 --screenshot=/tmp/verify-mobile.png`

## Verification Gate

| Result | Action |
|--------|--------|
| **CLEAN** | "✅ Verified: <what was checked>." Proceed. |
| **WARNINGS** | "⚠️ Verified with warnings: <list>." Claim "done" but note warnings. |
| **FAILURES** | "❌ Verification failed: <specific>." Do NOT claim "done." |

### Approval Routing (inlined from human-input-framework v2.1.1)

> **Canonical:** `skills/human-input-framework/SKILL.md` → "Approval Routing — Canonical".
> Inlined operational excerpt — cross-session resilience: this skill must run in a fresh session
> without loading the framework skill first. Only the operational core is inlined; the status table,
> store/transport contract, and Slack enablement live canonically (restating them is how the original
> six copies drifted apart).

When a human gate fires — proof adjudication: FAILURES that block the "done" claim, stuck review loops (stall / honest-stuck / zero-progress escalation), or missing gate evidence ("No Verification Gates section") — the agent MUST invoke the approval router to surface the request:

```bash
# Portable invocation (works from ANY repo checkout — swarm #1402 rollout):
python3 -c "
import os, sys
sys.path.insert(0, os.environ.get('SWARM_ROOT', os.path.expanduser('~/swarm')))
from operations.coordination.approval import request_approval
request_approval('product-implementer', artifact='<verify-evidence>.md', context='<task> proof gate for issue <N>')
print('Approval request created')
"
```

⛔ **No dialog pops — do not wait for one.** A `pending` request fires a macOS *notification banner*
(`osascript … display notification`), which has no buttons and no answer path; it is best-effort and
silently no-ops on non-macOS/CI/SSH. Reaching a human on Slack needs more than `SLACK_BOT_TOKEN` +
`SLACK_APPROVAL_CHANNEL`: the bridge derives a **different** store slug than the router, so
`SLACK_APPROVAL_FILE` must be pinned to the router's store (agent-infra #956) or the request just
waits in `~/.swarm/approvals/<slug>.json`.

**Detect the answer — read the record, never infer from a shrinking list:**
```bash
SWARM="${SWARM_ROOT:-$HOME/swarm}/operations/coordination/approval.py"
python3 "$SWARM" --pending --role human    # still open
python3 "$SWARM" --status <req_id>         # this record's status + reviewer
```
A Slack thread reply sets `changes_requested`, which leaves `--pending` **without approving**;
`is_approved(..., requires_human=True)` also returns `False` after a Slack *button* approval (the
bridge overwrites `reviewer` with the clicking user's id — agent-infra #959). Trust `status == 'approved'`.

**Role-based escalation:** with `APPROVAL_AUTO_APPROVE=0`, omitting `requires_human=True` pends for
the requester's `reports_to` role — e.g. `product-strategist` for `product-implementer`; only
`chain[1]` is used, so nothing walks the chain further. Under the default (`APPROVAL_AUTO_APPROVE`
unset, which means `1`) such a request **auto-approves** and never reaches a human — **unless** an
escalation keyword (`deploy`/`delete`/`destroy`/`migrate`/`release`) appears in the artifact/context,
which pends for a human regardless. Pass `requires_human=True` for a real human checkpoint.

⚠️ **This gate currently passes no `requires_human`**, so under the default config it auto-approves —
a FAILURES verdict does not reach a human unless an escalation keyword happens to appear in the
artifact/context (agent-infra #964). Raising it to `requires_human=True` is a deliberate behaviour
change needing its own review; this excerpt documents the current truth.

## What NOT to Verify

- Don't run full test suite for one-line comment change
- Don't open browser for backend-only changes
- One verification method is enough

## RECENT_INSPECTIONS / Tool Output Gap

For critical verification outputs, pipe to file then `read`:
```bash
npx vitest run 2>&1 | tail -20 > /tmp/verify-result.txt
cat /tmp/verify-result.txt
```

## Integration with execution-intent

| Profile | Verification Behavior |
|---------|---------------------|
| **Fast** | Type-appropriate. Report results. |
| **Autonomous** | Type-appropriate + one extra check. Auto-fix to convergence (10-cycle safety cap) — no profile-level retry ceiling. |
| **Budget** | Minimum viable check. Skip browser unless deploy. |

## Examples

### Scoping — "Scoped issue #123"
```
gh issue view 123 --json body -q '.body' | grep -A5 "Verification Gates"
# problem-verify: 2 cycles, clean
# solution-verify: 1 cycle, clean
```
✅ Scoping verified: both diamond gates passed.

### Code — "Refactored the card component"
```
npx tsc --noEmit && npx vitest run src/components/Card
```
✅ Verified: typecheck clean, 12/12 tests pass.

### Deploy — "Deployed new edge function"
```
supabase functions list | grep <name> && agent-browser open $PROD_URL/api/test --console
```
✅ Verified: function deployed, endpoint returns 200.

## References

- agent-browser: https://www.npmjs.com/package/agent-browser
- commit-workflow skill (pre-flight checks)
- ux-qa skill (full UX audit)
- issue-scoping skill (Double Diamond + integrated verification gates)
---
> Continue following the workflow as mandated by this skill. Do not skip steps.

## Verifying an issue close

A PR with a closing keyword needs the [Closure Proof Table](../code-review/SKILL.md#closure-proof-table-for-issue-closing-prs)
before a clean review is recorded. Check each target and material diagnosis
sub-cause against the observed outcome. A passing isolated test proves only
the unit behavior. A live target needs a measurement through its operational
entry point in the environment the issue requires. Confirm the read-only
Tortoise connected-logic result and report unavailable or ambiguous evidence
as `UNVERIFIED`. Use `Refs #N` and a linked follow-up for remaining work.
