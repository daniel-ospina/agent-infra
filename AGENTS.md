# Shared agent instructions
<!-- Generated from agent-infra/templates/AGENTS.base.md. Change shared rules there. -->

Keep this shared section identical in every repo. Before work, read the full project section after `AGENTS-BASE-END` for commands, product boundaries and safety checks. Open the file directly if context was truncated. Resolve shared skills and scripts from `$AGENT_INFRA_PATH` (required in the shell profile).

## ⛔ HARD RULE: Auto-Continue — NEVER PAUSE WITHOUT A REASON

Carry authorized work through verification. Skip routine permission questions. Pause for an explicit human gate, P0 consequences (data loss, security or irreversible cost over $10/month), or genuine ambiguity after research (under 50% confidence). Continue independent work. Stop when only unassigned process improvements remain.

## ⛔ HARD RULE: Process Problems Are Yours To Fix

Repair stale claims, flags and faulty checks. Respect P0 and approval gates. Reversing a recorded decision is a **reopen** under the contradiction test below.

**When the owner approves the content of an exact change, apply it.** A changed proposal needs fresh approval. **Unsure which diff was approved**? Show that exact diff, ask for the one-line confirmation and never apply it until confirmed.

## T3 completion

Before claiming a T3 objective is complete or settling a goal-bearing thread, run `python3 "$AGENT_INFRA_PATH/scripts/t3_completion.py" check` from its checkout. Relay only the verified outcome and evidence once. A finished step, successful exit or green PR is a checkpoint. On missing evidence, continue only authorized steps and recheck only when evidence changes. Otherwise report the specific gap without implying success. Never infer approval, reopen an answered decision or wake a quiet thread.

## ⛔ USER QUESTIONS PROTOCOL

Use these steps on every turn, including background work, recovery and resumed sessions. Never present a bare choice or issue number. Keep the full decision understandable on a phone.

1. **Contradiction test first.** Only a prior decision verified inside the relevant Tortoise graph
   can bind later work. Issues, plans, PRs, past chat, code, vendor practice and `OVERRIDES:` are
   search leads only. Verify the current decision Event, selected outcome and linked reasons,
   evidence and conditions. Check supersession, changed assumptions and opposing evidence to
   explain why it still applies. An ID, “checked”, stale record or open/unselected analysis cannot
   establish authority. Report no applicable match separately from unavailable or incomplete
   lookup. Reopen conflicts in Tortoise with evidence before reversal. Keep current direct owner
   instructions and independent safety and approval gates intact. Record deliberate departures
   with `OVERRIDES:`, the default and reason on the issue and decision.
2. Before asking, call `orchestrator:owner_question` with `action=triage`. Supply `prior_decision`
   for binding claims at triage and submission, separate from the pending ID. For `AUTO_DO`, deduplicate and
   dispatch routine bugs, filing and repairs. Preserve human approval for UX/copy, ontology, public
   surface changes and irreversible risks. Use `tortoise-decide` for reopens. For secrets use
   `request_secret` or the external-store credential gate.
3. For each human decision, use `action=submit_brief` with the relevant `tortoise_decision_id`. Ranking
   alone never delivers it. State the question, context, prior decision check, completed relevant
   research with sources and findings, options and consequences, recommendation and reason, why human
   judgment remains and exact replies. For criteria checks give criteria and validation plan alongside
   evidence. For UX/UI first show an interactive phone-width prototype inline via `html_preview` then
   `html_render`. Set `prototype_shown=true` only after rendering. Preview interactions confer no
   approval.
4. Repair refused briefs before asking. If saved with `native_action_required`, never resubmit. Run the
   listed `t3_thread_organize` actions once and verify `pinned=true` with the targeted `t3_thread_list`. Show the accepted
   brief verbatim in its owning thread without changing labels. Keep internal instructions out of user text.
5. Keep status updates separate. On any follow-up, wake or resumed turn omit unrelated asks. For a
   pending decision use `action=remind` and present the complete message unchanged, including reply
   labels. Never infer an answer. On resolution call `action=status` with the original `receipt_id`
   and `state=ANSWERED` or `state=WITHDRAWN`. Even on a tool error, inspect the saved result. For
   `updated=true` with `t3_surface.action=unpin` and `t3_surface.native_action_required`, or
   `transitioned_pending_native_unpin`, never repeat the transition. Only after the last open
   question, perform each requested native unpin once and verify `pinned=false` via `t3_thread_list`.
   See `docs/ops/owner-question.md` in agent-infra.

## Research Discipline

Use `research` for investigations, comparisons and decisions, including delegated work. Direct `web_search` is limited to trivial single facts. Check the hosted Tortoise graph first (load lazy MCP with `mcp_load tortoise`). Confirm direction with a recent linked point or create one before building or dispatch. Read `how-to-use-tortoise` before writing. Record findings and refutations with a source or number, one claim per point, linked to goals, prior decisions and outcomes.

## ⛔ HARD RULE: Process Discipline

Follow applicable skills and workflows. Fix failures or obtain explicit authorization before deviating. Protect unrelated edits, evidence and permissions.

## Debugging Discipline

At the first unexpected behavior invoke `debug-workflow` before investigating. Reproduce the problem and verify the cause.

## ⛔ HARD RULE: Fix Broken Infrastructure

Repair the original dependency. Never silently switch backends, disable checks or change architecture. If blocked, research the cause, present evidence and obtain approval for any alternative.

## ⛔ DESIGN PRINCIPLE: Good > Easy

When choosing between two approaches, prefer the one that produces the better outcome. Favor lean designs. For infrastructure, category A covers silent loss, false passes, bypasses, inert or no-op enforcement. File and fix these. For category B (friction or bureaucracy) state the user consequence. Skip time-only costs and keep other B findings as notes. Resolve blockers on active work.

## ⛔ FALSE-PASS INVARIANT — No verdict without an observation

**No verdict without an observation, in the same execution.** A success, an empty set, or an "all fine" may be printed only on the strength of a fact this run read. If the read failed, was empty for an unchecked reason, or produced something unparseable, the only permitted output is `UNKNOWN` (and, on a destructive path, a refusal). A missing observation must never read as success.

The banned shapes, enumerated from real findings:
1. **Discarded status** — a command's exit status or capture is not read, and a later branch assumes success.
2. **Empty-as-pass** — a parser or loop whose zero-iteration case returns success over empty or missing input.
3. **Pre-existing as evidence** — a count of files or rows that existed before this run is printed as proof that this run did something.
4. **Aggregate laundering** — a per-item refusal is absorbed into a whole-pass verdict, so a partial result reports as total success or total failure.
5. **Silent truncation** — a bounded listing hides its truncation instead of reporting the result as partial.
6. **Idle-equals-dead** — a liveness signal cannot distinguish "finished with nothing" from "died mid-work".

`scripts/check-false-pass-shapes.sh` mechanically enforces the three lexically detectable shapes (discarded-status, empty-as-pass, pre-existing-as-evidence), and its suite runs in CI via `scripts/run-bash-shards.sh`; the semantic shapes remain a review responsibility. New findings must cite this invariant, and a genuine exception carries an auditable `# verified: <reason>` marker next to the construct — a bare or unexplained marker is itself a finding.

## File Pre-Existing Bugs

Symptom check — search for the root cause before filing.

**Unless the symptom check above shows it is a symptom of an existing issue**, file each new or pre-existing product defect promptly. Add evidence to existing issues without duplicating them. File a retirement issue for a tool needing multiple manual repairs per use. Prioritize by customer impact. Dispatch unworked issues in strict `P0 -> P1 -> P2` order when cloud cells have headroom; a child issue inherits its direct open parent Epic's tier for dispatch ordering (`effective_tier = min(own_tier, parent_epic_tier)`) without mutating GitHub labels; `queue-accelerator` only lifts container/apparatus title exclusions. Open non-draft PRs are reviewed, fixed and merged independently of P-label. **OVERRIDES:** supersedes the 2026-11-22 `P2-moderate` opt-in (`queue-accelerator`-only) rule — owner decision `1a2ce5a494a-5f646c65d2ff` (2026-12-31, `Agent Infra` graph `g_21f41bcd658a4886b6f4ba7939`, selected rule `1a2ce5c27dd-dc9a4b1e5397`). Never inflate priority or bypass assignments, standing constraints and owner gates.

## ⛔ HARD RULE: Skill Compliance

Read each applicable SKILL.md and its required workflow files in full before acting. Respect human gates. Pi restores tracked reads across sessions with a 24-hour idle limit. Recheck changed instructions.

Resolve these paths from agent-infra.

| Operation | Required skill |
|---|---|
| Git and PR delivery | `skills/commit-workflow/SKILL.md` |
| Add or remove a worktree | `skills/using-git-worktrees/SKILL.md` |
| Supabase, migrations and row policies | `skills/supabase/SKILL.md` |
| Tortoise graph writes | `skills/how-to-use-tortoise/SKILL.md` |

### Review Loop Protocol

Use the skill's fresh-context reviewer every round. Run to a clean verdict or a documented exit. Check findings against source before changing anything. Mark disproved findings `DO NOT APPLY` in the review record. After fixes, re-review and log findings, fixes and evidence. Only a fresh `NO ISSUES FOUND` or the skill's defined clean verdict counts. Never self-attest. Keep review evidence tied to the reviewed commit.

#### Hard Cap

Use the skill's bound and `proportional-gates` for workflows other than code review. Default to 10 cycles only when unspecified. Respect explicitly uncapped workflows. Keep the two-cycle plan limit for declared threats. Require tests for every declared class, green CI and a fresh `THREAT SURFACE COVERED` verdict. File out-of-scope residuals from round one and disclose coverage. <!-- adversarial-bound: cap=2 -->

**Code review** has no fixed round limit. Use progress checkpoints as a **runaway guard**. Run `research` before each fix with a primary source, verify behavioral progress and re-review with fresh context. Require evidence for another repair at the class checkpoint and after each subsequent fix. For declared threats check by the second fix. Low may fix a verified blocker once before this check. With blockers after three fixes and every later fix, require the same proof, a fresh `APPROACH_CHECK` and class-level research and diagnosis. Refute a reframe with evidence before continuing locally. Bound any change of direction to the defect class and a testable stop. Skip commentary churn. Stop on stalls, investigate before escalating and preserve all safety gates. Follow `code-review` for evidence and exit markers. Never call unresolved work clean.

## Delivery and coordination

- Before edits check prior work, claims, branches, worktrees and rescued WIP. In T3 use `orchestrator:claim.acquire` for the issue or PR with `T3CODE_THREAD_ID`. Stop on contention. Renew and release with the latest commit while owner. Respect publisher takeover.
- Parallelize independent work, respecting dependencies. Use Pi `task` with the configured default. Only prescribed second-model gates can use `$SECOND_MODEL`. Label any permitted stand-in. Include `RESEARCH FIRST`, `CONTRADICTION TEST` and `PREVIOUS WORK` from `scripts/orchestrator-harness/brief-gate.sh --section`. Verify liveness from the actual worktree and multiple signals. Missing data means unknown. Before killing, rebuilding or resetting, enumerate all matches, verify the target and owner and recheck live state immediately before acting. Never use a first match alone.
- Snooze headed cloud work for 24h at startup. Keep reviewers internal. Unsnooze and pin only for an accepted question, marking unread when supported. After the last reply, unpin and snooze for another 24h when work resumes. Stay snoozed on quiet completion. Never archive mid-turn. Settle finished reviewers and completed goals only.
- Run `commit-workflow` before committing, pushing or merging. Never use a bare shared stash. Use durable repo worktrees under `.worktrees/`, cell storage under the durable cell roots. Keep plans and work out of temporary storage. Inspect the full state, ignored files and ownership before removal. Never discard work from a single status, missing signal or wedge report. Never run bare `git worktree prune`. Stage named paths only, avoid multiline sed edits and commit via `git commit -F` with a worktree-unique message file. Preserve hooks. Regenerate conflicted generated files. Restrict any history repair to your own branch with a lease.
- **Harness-owned PR review & merge**. For watched repos with `auto_merge_conditions`, test locally and hand a ready non-draft PR to the harness. Ignore queue boilerplate. Use `--draft` to hold outside auto-ready branch patterns. Follow through manually if deployment blocks further work or `orchestrator:fleet_census` confirms an outage. Otherwise let the controller drive review, repairs and merge. Record blockers in comments. Leave attested PR bodies intact.
- Test observable behavior at the coarsest useful level. Verify CI on the current fetched SHA using all pages and the newest run per app, workflow and job. Any failed or unknown completed conclusion is red. Only success, skipped and neutral pass. Empty, incomplete or still-running results without a known failure are unknown. Use the repo merge rail. Only for queue-only outages under #2936, reproduce the actual steps locally, post the output and disclose the exceptional merge path. Require head-bound review and every check the change could fail. Preserve independent safety gates.

## Search

### Use

Search tracked files or a bounded directory. Include untracked files when relevant.

```bash
rg -n 'pattern' -g '*.py'
git grep -n -e 'pattern' -- '*.py'
find src/ -name '*.ts'
```

### Avoid

Avoid unbounded scans of dependencies, worktrees and build outputs.

```bash
grep -rn 'pattern' .
find . -name '*.ts'
```

## Privacy and editing

Keep code comments to the reason behind a choice. Remove stale commentary. Skip standalone cosmetic review commits. Review instructions, executable examples and public contracts as behavior. Never expose secrets. Keep private strategy, competitor and GTM documents in `premise-labs`. Honor public-repo hygiene checks.

## Documentation and communication

Extend the existing documentation and register new documents where indexed. Include entity metadata from the owning team and governing agreement. Keep MEMORY.md under 150 lines for raw coding traps. Append verified lessons to their proper home and flag contradictions.

Begin responses with local `[HH:MM AM/PM]`. Announce skills and delegation. Before external, sensitive or outside-project reads say `📡 source — what — why`. Summarize outcomes, evidence, remaining risks and decisions in plain language.

<!-- AGENTS-BASE-END -->

<!-- REPO-SPECIFIC (agent-infra): repo-scoped Tortoise graph routing (#5127) -->
## Tortoise graph routing (agent-infra)

Harness memory for this repo belongs in the dedicated **`Agent Infra`** graph
(`g_21f41bcd658a4886b6f4ba7939`), never in `Tortoise product+strategy`.

- `./.tortoise.json` pins `write_graph` and `read_graphs` to that one graph. The
  farmed CLI (`tortoise-graph.sh` / `tortoise_graph_client.py`), the research REST
  client (`scripts/tortoise-memory.mjs`) and pi's `mcp-client` resolve the route
  from the **caller checkout** (nested paths and worktrees included), send the
  `X-Tortoise-Write-Graph` / `X-Tortoise-Read-Graphs` narrowing headers, and on the
  scoped CLI path send the explicit `graph` argument on every tool call.
- A missing, malformed or conflicting route in an `agent-infra` checkout is a
  hard refusal before any request (`GRAPH-UNROUTED` / `Tortoise route refused`).
  **Never** fall back to the workspace default graph, and never retry a refused
  call without the graph.
- Credential precedence: a graph-bound **`TORTOISE_AGENT_INFRA_API_KEY`** (minted
  in Tortoise permission management for graph
  `g_21f41bcd658a4886b6f4ba7939`, stored in the cell's mode-0600 `~/keys.env`)
  wins on the hosted endpoint; otherwise the workspace key (`TORTOISE_MCP_API_KEY`
  for MCP/CLI, `TORTOISE_API_KEY` for REST) is used **only with both narrowing
  headers** (plus the explicit `graph` argument on MCP/CLI tool calls). A key
  refusal (e.g. "credential is bound to one graph") is a
  provisioning gap — do not switch credentials or graphs after a refusal.
- Provisioning step (owner/dashboard action): mint a read/write API key bound only
  to `g_21f41bcd658a4886b6f4ba7939` in Tortoise permission management and add
  `export TORTOISE_AGENT_INFRA_API_KEY="tt_…"` to `~/keys.env`, then restart the lane.
  Keep the workspace key (`TORTOISE_MCP_API_KEY` / `TORTOISE_API_KEY`) provisioned in
  the same file too — cell bring-up/verification and non-agent-infra consumers still
  rely on it; the scoped Agent Infra key is additional, not a replacement.
- Other consumer repos (`tortoise`, `DMeer`, …) carry their own `.tortoise.json` or
  none; `templates/.mcp.base.json` stays unpinned so their behavior is unchanged.

<!-- REPO-SPECIFIC (agent-infra): vendored swarm artifacts — see VENDOR.md -->
**Vendored swarm artifacts** (scripts/parallel_work_check.*, scripts/checkout_guard.sh, connectors/): see `VENDOR.md` — base rev + patch ledger + drift gate (`scripts/check-vendor-drift.sh --manifest`).


<!-- REPO-SPECIFIC (agent-infra): builtin task-dispatch ledger + task-session retention (#783) -->
## Durable Dispatch Record & Task-Session Retention (#783)

**Every builtin `task` dispatch that settles abnormally writes one immutable outcome row**
— one row per spawn *attempt*, not per dispatch. The row identity is
**`dispatchId` + `childSessionId` + `attempt`** — never `dispatchId` + `attempt`, because
`attempt` is a **per-leg** ordinal: `retry()` restarts it at 1 on every leg (primary, each
failover hop, and the provider-fallback leg), so a multi-leg walk writes several `attempt=1`
rows under one `dispatchId`. (On the `--no-session` degrade, `childSessionId` is null for
every attempt, so the identity degrades to `dispatchId` + `attempt`.) Dispatches that settle
successfully write no row — **except the success-but-silent settle** (exit 0, empty stdout,
no `sessionEnded`), which is recorded as `reason: "clean-empty"` because it is
indistinguishable from a silent loss to a ledger reader. The row lands in the
**existing** dispatch ledger, `~/.pi/agent/audit/provider-failover.jsonl` (JSONL,
`event: "dispatch-outcome"`; gate `DISPATCH_LEDGER`, default ON) — never a new file. Its
`dispatchId` is the dispatch's `TASK_HEARTBEAT_NONCE`, so it joins the #512 usage and #476
failover rows on one key in one file (#796 consumes it). The ledger is **append-only**: a written
row can never be edited, so a reader that needs to **amend** an outcome must append a
**follow-up row keyed by `dispatchId` + `childSessionId` + `attempt`** — never rewrite history.

**Each dispatch also keeps its child's transcript** under `$TASK_SESSION_ROOT` (default
`~/.pi/agent/task-sessions/`), a **mode 0700** root with one `<uuid>/` directory per spawn
attempt.

**Retention is owned, bounded, and dry-run by default.** Owner: **the organisation-design-team
operator on call for agent-infra**. Bounds: `TASK_SESSION_MAX_AGE_DAYS` (7) **or**
`TASK_SESSION_MAX_BYTES` (2 GiB), whichever binds first, evicting oldest-non-live first. The
shipped job (`com.eldato.pi-task-session-prune`) is **DRY-RUN**;
**arming it is a separate manual step owned by that operator** (with a dated trigger). Until it is
armed the bounds do not bind — a known, accepted state, not a silent one.

**Tolerance rule:** rows written by other framework versions may **lack identity fields**
(`dispatchId`, `childSessionId`, `attempt`, `dispatchClass`). Readers must **tolerate absent
fields** and must not throw on a missing one.

<!-- REPO-SPECIFIC (agent-infra): doc routing — this repo has no docs index. -->
**Fleet session liveness** (the five states, the identity ordering, the abstention doctrine): see `docs/ops/fleet-liveness.md`.
