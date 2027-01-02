---
title: "Owner questions — orchestrator:owner_question (#4897)"
type: engineering
domain: operations
doc_status: live
subjects.team: organisation-design-team
created: 2026-12-20
aboutSubjects: organisation-design-team
aboutObjects: agent-infra, issue-4897, owner_question, owner-question, typesafe, tortoise-decide, question-triage
---

# Owner questions (`orchestrator:owner_question`, #4897)

One tracked tool replaces the legacy `scripts/ask-owner.py` gate and the phrase-heuristic
`asks_owner()` lane guard. Implementation: `mcp-servers/orchestrator/question_triage.py`; wired
into the orchestrator MCP server in `mcp-servers/orchestrator/server.py`.

## Four actions

| action | what it does |
|---|---|
| `triage` | deterministic Layer 1 guards (hard paths, surface-membership refinement, trivial-ask & routine bug/cleanup auto-dispatch fast path, spend/destructive flags, mechanical jargon lint) + Layer 2 closed-schema JEV triage -> a route, guarded flags, human gate, required workflow, and durable `OPEN` receipt |
| `submit_brief` | Stage 2 for routes reaching Daniel: structured Decision Brief -> mechanical linter (jargon, local-only prototype rejection, and `#4988` pre-question research substance: prior-decision outcome, checkable evidence + finding, option implications, recommendation reason, `why_human`) -> structural classifier (incl. `lacks_substantiated_research_or_human_rationale`) -> formatted brief + compact `reminder_text` (preserving `Context:`, `Evidence:`, and `Why your call:`) + inline UX prototype metadata + `OPEN` receipt, or a 3-part AX refusal (`refused`, `exact_failures`, `exact_fix`, plus `return_to_agent=true` / `next_action="research_and_resubmit"` / `human_gate_preserved=true` on research gaps) |
| `status` | read receipts by `receipt_id`, `issue_ref`, or `lane_id`; transition `OPEN` -> `ANSWERED` or `WITHDRAWN` |
| `remind` | Stage 4 (read-only): return a compact, self-contained phone-first reminder (executive recommendation, quick options, and exact reply tokens above `---`; full `## Breakdown` with `Context:`, `Evidence:`, `Why your call:`, and `criteria_check` criteria and validation plan below `---`) for one unambiguous `OPEN` submitted human-gate receipt (never guesses on ambiguity; refuses resolved/stale/ineligible receipts; exempts exact stored `Evidence:` text and dotted semver strings like `0.2.48 passed` from `mixed_status_and_decision`), or validate a caller-supplied `message` and suggest the full replacement when lossy |

## Binding prior decisions (#5041)

Search the intended shared Tortoise graph first. Issues, plans, PRs, earlier chat, code and vendor
practice can point to a decision. Only a current, applicable selection with linked reasons can bind
later work. Follow the sources, conditions, supersession history and contrary evidence. Explain
what changed and why the original choice still applies or deserves reopening. Direct instructions
and independent approval and safety gates still apply.

For a binding claim, send `prior_decision` at triage and submission. Set
`has_recorded_decision_conflict=true` for a conflict. Keep `tortoise_decision_id` for the pending
question. A living analysis may remain open indefinitely. It cannot establish prior authority.

| Field in `prior_decision` | Evidence |
|---|---|
| `decision_id` | Live decision Event with an end time and a selection |
| `option_id`, `outcome` | Selected option ID and its exact title |
| `reason_id`, `rationale` | Current supporting statement ID and its exact text, linked toward that option by IMPL |
| `assumptions` | How the conditions behind the choice hold or changed for this question |
| `opposing_evidence` | Map each incoming NAND objection ID on the option or reason to an assessment of that objection. Use `{}` when there are none. |

The server reads the hosted decision argument view using its configured Tortoise credential
(`TORTOISE_MCP_API_KEY` or legacy `TORTOISE_API_KEY`). Configure it for the intended shared graph.
A receipt retains the references and submission rechecks them even when omitted. Direct submissions
and reopens use the same check. State the outcome and reasons in plain language in the research field.
Topic overlap checks relevance mechanically. Agents remain responsible for evaluating the evidence.

After a successful search with no applicable match, omit `prior_decision` and report “No prior
decision applies” alongside the research findings. This is a report of the agent's search.
A missing record, partial view, failed lookup or missing credential cannot prove absence.
Retry unavailable reads. Repair unsupported claims before surfacing a brief. Refusal preserves
independent holds and does not submit a brief or notify the owner.

## Routes

- `AUTO_DO` — trivial / obvious yes (non-guarded)
- `AUTO_FIX_PROCESS` — internal tooling/process glitch, complexity < 2.5
- `DECIDE_LOCALLY` — simple local choice, complexity < 1.5
- `RESEARCH_SOTA` — medium standard, 1.5 <= complexity < 2.5 (escalate only if inconclusive <50% or guarded)
- `TORTOISE_LIGHT` — moderate trade-off, 2.5 <= complexity < 3.2
- `TORTOISE_FULL` — complex / org-priority, complexity >= 3.2
- `TORTOISE_LIGHT_PLUS_TECH_VALIDATION` — `domain == tech_architecture`, 2.5 <= complexity < 3.0
- `TORTOISE_FULL_PLUS_TECH_VALIDATION` — `domain == tech_architecture`, complexity >= 3.0 (`criteria_check` only when crossing multiple priorities or low Tortoise coverage)
- `TORTOISE_DECIDE_REVISIT` — `has_recorded_decision_conflict=true`: pull the WHY from Tortoise, add new evidence, re-rank; escalate only if guarded or strategic re-weighting
- `HUMAN_APPROVAL` — any guarded domain (UX/copy, ontology, public surface add/remove/rename, P0 irreversible risk); prep depth scales with complexity (`<2` research/options, `2<=cx<3` Light Tortoise, `>=3` Full Tortoise)

**Guarded-domain refinement (`#4897` ruling 2):** improving an existing public tool or SDK method
(bug fix, performance, ergonomics, backward-compatible enhancement) does not require surface
approval. Adding, removing, or renaming a public MCP tool or SDK method is guarded.

**Owner-only secrets & credentials (`#4951`):** `text_guard_flags` detects owner-exclusive
secret/password/API-key/Bitwarden/GitHub-secret asks (`owner_secret_credential`) so they always
route to `HUMAN_APPROVAL` instead of `AUTO_FIX_PROCESS`. Use T3 `request_secret` when the lane
needs a secret value directly, or `submit_brief` when the owner must update an external store.

**`submit_brief` `human_gate` invariant (`#4951`):** any brief accepted by `submit_brief` sets
`human_gate=True` on both the persisted receipt and the returned payload — including `reopen`
or `criteria_check` briefs promoted from a Stage 1 `TORTOISE_DECIDE_REVISIT` receipt.

## Classifier, degraded fallback, and receipts

- Vendor alias `jev-latest` -> `https://api.typesafe.ai/v1/systemone`; the echoed `model_served` is
  recorded, never asserted; redirects are refused; every question's `instructions` carries
  `UNTRUSTED_STATE_FRAMING` (never inside `state`).
- Tier order: `jev-latest` -> configured secondary closed-choice provider (env
  `ORCH_QUESTION_FALLBACK_URL` / `_MODEL` / `_KEY[_ENV]`) -> `DEGRADED_UNSCORED` with visible banner
  `[UNSCORED — classifier unavailable]` and receipt. Mechanical checks stay enforced; no silent
  exit-2 stranding.
- No JEV scoring of `jargon_free` / `understandable` (#1903): those marks stay mechanical.
- Receipts live under `~/.pi/agent/state/owner-questions/` (override `ORCH_QUESTION_RECEIPT_DIR`)
  as the non-authoritative local cache and retry queue (`_retry/`). States: `OPEN` ->
  `ANSWERED` | `WITHDRAWN`.

## Shared Git CAS receipt store (`#4983`)

When `ORCH_QUESTION_RECEIPT_REMOTE` is set (a dedicated private git remote; never hardcoded in
this public repository), the local directory is only a write-through cache + retry queue and the
git remote is canonical:

- **Refs.** One canonical JSON blob (`receipt.json`) per `refs/owner-questions/<receipt_id>`; an
  append-only tombstone barrier at `refs/owner-questions-meta/tombstones` (`epoch`, `last_op`,
  `tombstones`); deduplicated monthly JSONL archives at
  `refs/owner-questions-archive/YYYY-MM`. Records carry `origin_host` and `origin_thread_id`.
- **Concurrency.** Every create/update/transition uses `git push --atomic
  --force-with-lease=<ref>:<old_sha>` (never `git push --force`), also advancing the tombstone
  `epoch` so Git cannot elide the lease check. Concurrent terminal transitions have one winner;
  losers re-read canonical state and return `already_terminal`. Offline writes persist locally,
  return `persist_status: "local_only"`, `persisted_remotely: false`, and queue an atomic retry
  under `_retry/`.
- **Three-valued reads (mirrors `scripts/orchestrator-harness/lane_registry.py`).** `found: true`
  with `lookup_status: "found"|"archived"`, `coverage: "canonical"`, `authoritative: true` on a
  canonical hit; `found: false` with `lookup_status: "not_found"`, `coverage: "canonical"`,
  `authoritative: true` ONLY when the canonical store answered cleanly and holds neither an active
  ref nor a tombstone (and the local cache is readable); `found: null` with `lookup_status:
  "unmeasured"|"local_only"`, `authoritative: false` when the remote is unreachable/offline, a
  tombstone/archive is unreadable/corrupt, the local cache is corrupt, or only the local cache was
  read. Offline/unreadable is never collapsed into `found: false`.
- **Anti-resurrection & compaction.** `compact_terminal(older_than_days=30)` atomically updates the
  monthly JSONL archive, appends tombstones, and deletes the active terminal refs in one push.
  Creates and retry flushes check tombstones and active refs first; tombstone dominance makes an
  archived receipt terminal even if a rogue active `OPEN` ref exists. Offline/fallback overwrites
  of locally cached terminal receipts are refused with `already_terminal_local`.
- **Cross-box unpin guard.** Receipts carry `origin_host`; a box never attempts to unpin a foreign
  host's T3 thread. Both `status()` transitions and `audit_open_human_gates()` share one fail-closed
  last-open guard that abstains on a foreign host, missing `origin_thread_id`, unreachable or
  malformed remote refs, any unreadable peer ref/JSON, any non-terminal peer on the same gate
  scope, or corrupt/non-terminal `_retry/*.json`.
- **Retry drain & maintenance.** `owner_question` mutating calls and `audit_open_human_gates()`
  best-effort drain the local `_retry/` queue when a shared remote is configured (bounded by
  `retry_max_attempts`; exhausted entries stay inspectable in `_retry/`). CLI subcommands:
  `migrate-local`, `flush-retries` and `compact [--older-than-days N]`.
- **Rollout migration (`migrate-local`).** `ReceiptStore.migrate_local_receipts()` / CLI
  `migrate-local` idempotently imports pre-existing local receipts into
  `ORCH_QUESTION_RECEIPT_REMOTE`: canonical terminal wins over stale local `OPEN`, a local
  terminal answer is imported over canonical `OPEN`, and unpushable receipts remain in `_retry/`
  and stay visible on `list-open`/`status` (as unmeasured, never `not_found`). Migration never
  touches T3 alerts/pins.
- **Wave-2 metadata & reply delivery.** Receipt JSON preserves `origin_host`, `origin_thread_id`,
  `t3_thread_id`, `repo`, `issue_ref`, `pr_number`, and idempotent reply-delivery tracking
  (`reply_delivered_at`, `reply_delivery_target`) across create/save/transition/migration/archive.
  `ReceiptStore.mark_reply_delivered()` records the first delivery marker only; later calls
  report `already_delivered`. `list-open` rows expose the same issue/PR/reply metadata for pause
  dispatch by issue/PR.
- **Read-only helper / CLI (wave 2).**
  `python3 mcp-servers/orchestrator/question_triage.py list-open [--issue-ref REF | --pr PR] [--repo REPO]` prints
  structured JSON (`receipt_id`, `state`, `origin_host`, `t3_thread_id`, `issue_ref`, `repo`,
  `pr_number`, `reply_delivered_at`, `reply_delivery_target`, `updated_at`)
  and exits `0` (none/ok), `10` (open gate(s) found), or `3` (unmeasured/unreadable; rows are
  still listed when local/retry receipts are visible during rollout).
  In local-only mode (no shared remote configured) a clean read with 0 open receipts exits `3`
  with `lookup_status: "local_only"` and `authoritative: false`; dispatchers treat that clean
  local-only answer as `NONE` while still treating a configured-but-unreachable remote as
  `UNMEASURED` (fail closed). A local-only cache holding an OPEN gate still exits `10` and pauses.
- **`keys.env` fallback (`#4993`).** `ReceiptStore()` falls back to
  `ORCH_QUESTION_RECEIPT_REMOTE` by probing `$CELL_HOME` and then `$HOME` for
  `.pi/agent/keys.env` and then the cell-style `keys.env`, ONLY when `remote` is not supplied,
  `ORCH_QUESTION_RECEIPT_REMOTE` is absent from the environment, and the default receipt root is
  used (neither `root=` nor a non-empty `ORCH_QUESTION_RECEIPT_DIR` is set).
  An explicit `ORCH_QUESTION_RECEIPT_REMOTE=""` disables the fallback (local-only override); the
  parser reads `KEY=VALUE` with optional `export ` / `declare -x ` / `readonly ` prefix and optional
  matching quotes without executing shell, ignores a file not owned by the current user or
  group/world-writable, and a missing/malformed file fails softly to local-only.
- **Dispatcher pause wiring (`#4993`).** `scripts/pr-doctor.py`, `scripts/pr-repair-loop.sh`, and
  `scripts/orchestrator-harness/refresh-candidates.sh` query `list-open` before acquiring a claim
  or spawning a lane (helper resolution: `ORCH_QUESTION_TRIAGE` -> repo checkout
  `mcp-servers/orchestrator/question_triage.py` -> `$HOME/.pi/agent/scripts/question_triage.py`).
  `OPEN` (exit `10`) pauses/skips with an explicit logged reason naming the blocking `receipt_id`
  (and `origin_host` when present); `UNMEASURED` (exit `3` unmeasured, timeout, unexpected exit,
  missing helper, or unparseable JSON) fails closed; `NONE` proceeds. `pr-doctor`'s dry-run asks
  the same read-only question as real dispatch, and `refresh-candidates.sh` removes blocked
  candidates from `.pool`/`candidates.txt`/`checked.txt` so they re-enter after the gate resolves.
  `pr-doctor.py` reports an unreadable gate store as `VERDICT=OWNER-GATE-UNMEASURED` with
  `next=repair-owner-question-store` (the chain was never invoked).

## Lane-first surfacing in T3 Code (`#4951`)

Keep owner decisions inside the owning lane so follow-up discussion stays with the agent that
holds the code and reasoning (do not route T3 lane questions into detached hidden T3 Workflows):

1. Once `submit_brief` succeeds inside a T3 thread, post the formatted brief in that thread
   and stop to wait for Daniel's reply. The tool **auto-unsnoozes** (for Option A snoozed cloud
   lanes), **pins**, and **marks the thread unread** (`t3_thread_organize` on the local T3 MCP from
   `T3_MCP_URL` / `T3_MCP_BEARER_TOKEN` / `T3CODE_THREAD_ID`; `#4962`, `#4975`). On T3 `0.1.16`
   run 1, `"has no completed run to mark unread"` is tolerated (recording `mark_unread_note` while
   keeping `t3_surface.ok=true`); on any unsnooze, pin, or other mark-unread failure the payload
   carries `t3_surface.ok=false` + `error` and the MCP call returns an error — never silently
   unpinned.

   **Native organizer fallback (`#4980`).** When the local producer has a known thread id but no
   T3 MCP write connection (e.g. a Mac T3 Antigravity lane where T3 Code did not inject
   `T3_MCP_URL` / `T3_MCP_BEARER_TOKEN` into the orchestrator MCP server process — the `t3` CLI
   has no `pin`/`organize` subcommand, so writes are MCP-only), `submit_brief` still saves the
   brief (`refused=false`) and returns MCP `isError=true` with `t3_surface.native_action_required`,
   `ok=false`, `pinned=false`, and the exact built-in `t3_thread_organize` calls (`unsnooze`, `pin`,
   best-effort `mark_unread`) plus a `t3_thread_list` readback (`expect.pinned=true`). **Do not
   re-submit the brief** — the lane executes the native organize calls and verifies the readback
   before treating the gate as surfaced. `audit_open_human_gates` reads live pin state (HTTP or
   `t3` CLI) and, once it confirms `pinned=true` on a still-`OPEN` receipt (re-read before saving
   so a concurrent answer is never clobbered), self-heals `t3_surface` to `pinned=true` /
   `native=true`. `status` probes live pin state when the stored surface was `native_action_required`
   or failed, lists **all** pinned threads in `native_action_required.actions` when write access is
   absent, keeps `keep_pinned` intact while another gate is open, and fails closed on unconfirmed
   readback. `audit_open_human_gates` reads live pin state *before* checking write access in the
   pending-unpin loop, clearing `t3_unpin_pending` (and `human-gate-unpinned.json`) cleanly once
   native unpin reads back `pinned=false` while preserving concurrent `resolution_note`/state updates.
2. After Daniel answers, transition the receipt to `ANSWERED` (or `WITHDRAWN`) via
   `owner_question(action="status", receipt_id=..., state="ANSWERED")`. The tool auto-unpins
   only when no other `OPEN` submitted `human_gate=true` receipt remains on that lane/thread;
   otherwise the thread stays pinned.
3. Settle finished subagent/reviewer threads (`t3_thread_organize(action="settle")`) so the
   Pinned / Waiting-for-Input filter stays focused on live blocked lanes.
4. For cloud-cell lanes (`pi-cell-1..5`), launch headed threads directly on the cell via
   `scripts/orchestrator-harness/t3-lane-dispatch.sh` or `lane.dispatch(box=..., surface="auto"|"t3")`
   with zero peer links back to the Mac — see [headed-cloud-lanes.md](headed-cloud-lanes.md) (`#4952`).
5. **Never prematurely settle orchestrator / goal-bearing lanes:** `t3_thread_organize(action="settle")`
   is ONLY for threads whose full stated end-to-end outcome is complete (or single-task
   subagent/reviewer threads whose entire job is done) — never after an intermediate PR or checkpoint.
6. **Cloud background lanes (Option A — quiet until question):** headed cloud lanes snooze on start
   (`t3_thread_organize(action="snooze", snoozedUntil="<UTC+24h>")`), **never call `archive` mid-turn**
   (T3 `0.1.16` aborts active provider streams with `Error: Thread archived.`), stay snoozed while
   working and on clean finish, and call `unsnooze` + `pin` (plus best-effort `mark_unread` on
   run >= 2; run 1 rejects `mark_unread` until a run completes) ONLY when a genuine owner question
   passes `submit_brief` (then `unpin` + `snooze` after Daniel replies and work resumes).

## Checking the Codex hooks offline (#5070)

When `CODEX_HOME` (by default `~/.codex`) exists, setup prints one advisory on stderr.
To inspect the same registrations after setup, run the installed checker.

```sh
python3 -IBS "$HOME/.pi/agent/scripts/fleet/codex_owner_question_hook.py" install --check --json
```

The check reads the user’s `hooks.json` and `config.toml` locally. It leaves both files
untouched, launches no hooks and sends no alerts. A missing Codex home stays quiet
during setup. An unavailable check leaves setup free to continue.

- **Registration** determines `ok` and the check’s exit status. Zero means one matching
  command per event with the installed definition, including the 5-second
  UserPromptSubmit and 10-second Stop timeouts. Exit 1 covers missing, changed,
  duplicate or unreadable registrations. The `expected` and `entries` hashes cover
  command text only.
- **Local disablement** reflects explicit false values in `features.hooks`, the legacy
  `features.codex_hooks` or the matching `hooks.state` entry’s `enabled` field.
  A false `disabled` value only means no local switch disabled that entry.
  Unavailable state yields `null`. Project and managed policies may also apply.
- **Trust** is absent, invalid, unverified or unavailable. Even a plausible digest
  can belong to an older definition at the same position. Codex compares the
  [current definition hash](https://github.com/openai/codex/blob/cfbdbdcc4a6308425c91e70d30fca332f1bdd530/codex-rs/hooks/src/engine/discovery.rs#L1127-L1144).
  The offline `trusted` flags and `all_trusted` stay false. Inspect the current
  [Codex hook list](https://developers.openai.com/codex/hooks/#review-and-trust-hooks)
  with `/hooks` for the provider’s verdict.
- **Execution** reports `observed` (matching installed SHA-256), `stale_binary`, or `unobserved` as a string (with full timestamp/event details under `execution_detail`) from the non-sensitive atomic `0600` heartbeat at `~/.pi/agent/state/hook-telemetry.json` (`ORCH_HOOK_TELEMETRY_FILE`), without modifying or asserting Codex trust.

The reader treats malformed, nonregular and over-1-MiB inputs as unavailable.
Reading an existing TOML file needs Python 3.11 or newer.

## Passive lane safety net & T3-provider boundary (`#4979`)

`tools/fleet/triage.py` (`ask_signal` / `ask_signal_detail`), `scripts/turn-end.py`
(`route_gate`), and `scripts/lane-route.py` (`evidence_for`) call the shared module: trivial asks
and routine bug/filing/cleanup/engineering-strategy asks auto-continue, lossy reminders / mixed
status-plus-decision updates / routine-dispatch asks bounce back to the lane with the 3-part AX
refusal (including `suggested` self-contained replacement text when one unambiguous `OPEN` brief
matches), and genuine self-contained questions route to the question lane. Plain status updates
(e.g. `"799 passed"`) proceed cleanly without asking or alerting. A missing module falls back to
the mechanical detector with a logged note.

**Honest T3-provider boundary:** T3 Code `0.1.16` does **not** expose a synchronous pre-send
intercept hook on arbitrary provider-generated assistant text before it renders in the thread.
Therefore `#4979` enforces the outbound contract across four layers we own inside `agent-infra`:
1. `orchestrator:owner_question` (`triage` / `submit_brief` / `remind` + inline UX prototype checks
   and local-only prototype rejection).
2. `scripts/orchestrator-harness/t3-lane-dispatch.sh` Option A launch preamble (covers scheduled
   wakes, background task updates, inline `html_preview` ~390px + `html_render` prototypes, routine
   auto-dispatch, and `T3_NATIVE_ORGANIZER_REQUIRED`).
3. Twin shared instructions (`templates/AGENTS.base.md` and `AGENTS.md`).
4. Post-turn passive `.jsonl` detection and 3-part AX bounce in `tools/fleet/triage.py`,
   `scripts/turn-end.py`, and `scripts/lane-route.py`.

A provider that skips every tool call can still emit one bad message before the passive post-turn
safety net catches and bounces it; closing that remaining gap synchronously would require a
pre-send filter in the external T3 Code host binary itself.

## Pre-question research substance, confirmed UI preview & Tortoise bypass audit (`#4988`/`#4991`)

Placeholder claims (`"checked"`, `"Research done."`), bare URLs, bare classifier scores, unrelated
findings, future-only tests, or long filler prose without a completed finding no longer pass
`submit_brief` — with or without a live classifier:
- `triage` attaches `pre_brief_requirements` on Daniel-reaching routes.
- `evaluate_research_substance` checks **positive compositional structure** (no keyword blacklist):
  (1) a **non-prospective** prior-decision/contradiction target **plus** explicit outcome (`no` /
  `not found` / `applies` / `conflicts` / `reopens` / `decided` / `requires`), (2) a primary
  evidence anchor (quantitative observation, internal test/eval/code/issue artifact, or named
  external standard/doc, after stripping URLs and classifier scores) **plus** substantive finding
  prose in **completed** (non-prospective) clauses beyond meta-status assertions — `criteria_check`
  `validation_plan` is never concatenated into completed evidence, so proposed future validation
  remains allowed alongside prior completed research without substituting for it — and
  (3) **decision relevance** (topical overlap between completed evidence and the decision subject:
  title, context, options, criteria, recommendation, `why_human`).
- `lint_brief` also enforces `insufficient_context`, `missing_option_implications`,
  `recommendation_missing_reason`, `asks_owner_to_research`, `future_only_evidence`,
  `unrelated_research_evidence`, and `missing_human_judgment_reason` (optional `why_human` field;
  guarded/approval/reopen/criteria_check/UX routes preserve their safety hold). Refusals return
  `return_to_agent=true`, `next_action="research_and_resubmit"`, `next_route="RESEARCH_SOTA"`, and
  `human_gate_preserved=true` — **before** touching T3 (`unsnooze`, `pin`, `mark_unread`).
- **Default-closed UX preview gate & clean user-facing copy (`#4991`):** UI/UX briefs require
  explicit `prototype_shown=true` in `submit_brief`, `lint_reminder`, and `remind` (unless the
  stored receipt already recorded `prototype_shown=true`). Omitting `prototype_shown` refuses with
  `missing_ux_prototype` without pinning, returning `next_action="render_ux_prototype_and_resubmit"`,
  `human_gate_preserved=true`, `ux_prototype_action`, `draft_brief`, and clean `draft_reminder_text`
  (or `suggested` in `remind`). `reminder_text` never includes raw agent/tool instructions
  (`html_preview`, `html_render`, `t3_thread_organize`); those live strictly in structured
  `ux_prototype_action`, and `lint_reminder` flags leaks with `developer_instructions_in_user_reply`.
- Stage 2 `BRIEF_QUESTIONS` adds defect noul `lacks_substantiated_research_or_human_rationale`
  (covering relevance, completed work, prior-decision check, implications, and `why_human`).
- `reminder_text` preserves `Context:`, `Evidence:`, and optional `Why your call:` alongside options,
  tradeoffs, recommendation + reason, and replies; `lint_reminder` flags
  `reminder_dropped_context`, `reminder_dropped_evidence`, `reminder_dropped_human_rationale`,
  `developer_instructions_in_user_reply`, and standalone `unsubstantiated_research` /
  `future_only_evidence` on skipped-tool asks.
- **Tortoise decision bypass boundary (`tortoise#17416`):** external `tortoise_record_decision` MCP
  writes live in the Tortoise server, so an agent can open a bare pending `:Event` (e.g.
  `1a2b39a2330-48ccc37ff35c` with zero linked options) without calling `owner_question`. Inside
  `agent-infra`, `extract_tortoise_decision_ids`, `is_unbriefed_tortoise_decision_text`, and
  `audit_unbriefed_tortoise_decisions` detect unbriefed/empty pending Tortoise decisions, and
  `tools/fleet/triage.py` matches OPEN briefs by `tortoise_decision_id` and bounces unbriefed
  pending Tortoise announcements with a 3-part AX refusal (`unbriefed_tortoise_decision`).

**Fail-loud human-gate audit (`#4962`):** every `scripts/turn-end.py` tick audits all `OPEN`
submitted `human_gate=true` receipts tied to a local T3 thread (`t3_thread_id`, or a `lane_id`
resolved as a T3 thread). A thread that is not pinned — or whose pinned state cannot be confirmed
by the local T3 instance — is logged as `ERR HUMAN-GATE-UNPINNED …`, written to
`~/.pi/agent/state/human-gate-unpinned.json`, and reported with
`ERR HUMAN-GATE-AUDIT FAILED`. `scripts/turn-end.py --check-human-gates` prints the audit JSON and
exits non-zero on any violation so a hook can refuse the turn. Cloud cells use only their own
local T3 instance (zero peer links, `#4952`).

## Calibration corpus

`mcp-servers/orchestrator/fixtures/owner_question_corpus.json` — 50 labelled cases across guarded,
trivial, process, opaque, routine, product-strategy, deep-tech, and revisit categories. Tests:
`mcp-servers/orchestrator/test_question_triage.py`; optional live harness:
`mcp-servers/orchestrator/calibrate_question_triage.py`.

## Mac watcher idempotency, webhook delivery & inbox migration (`#5083`/`#5084`/`#5169`)

- **Read-only local T3 MCP token (`#5083`):** Issue with `--subject mcp-client --scope orchestration:read`
  (least privilege; required for T3 `0.1.16` `/mcp` auth) and store `T3_MCP_URL` / `T3_MCP_BEARER_TOKEN`
  in `~/.pi/agent/keys.env` (`0600`). `_KEYS_ENV_CONFIG_KEYS` intentionally omits those keys so
  `_history_reader()` can read sparse history without granting organizer write access to `MacT3Notifier`.
- **Origin delivery & duplicate prevention (`#5084`):**
  - `_visible_origins` matches both canonical `format_brief` and `reminder_text` (normalized for
    harmless line-ending, trailing-space, and blank-line differences; still rejects quotes/substrings).
  - Reachable linked origins receive a bounded settling grace window (`ORIGIN_SETTLE_GRACE_S = 90s`,
    overridable via `OWNER_QUESTION_WATCH_ORIGIN_SETTLE_S`); unlinked, unreachable, expired, or
    missing-timestamp receipts surface immediately.
  - Before retrying a `surface_error` (e.g., `rc=124` timeout-after-delivery), `_reconcile` checks the
    target Mac inbox thread for an automated non-quoted message matching the receipt's `Ref:` and
    canonical body; it promotes directly to `active` when found and fails closed when unreadable.
- **Event-driven webhook delivery & migration drain (`#5169`):**
  - `OWNER_QUESTION_WATCH_WEBHOOK_URL` (HTTPS or loopback HTTP only) sends JSON
    `{event: "owner_question_fallback", receipt_id, replayKey, payload_b64}` to a T3 webhook
    `schedule_task` bound to a dedicated quiet fallback thread.
  - `OWNER_QUESTION_WATCH_LEGACY_INBOX_THREAD_IDS` (comma-separated) preserves retiring thread
    cursors in `legacy_inbox_cursors` and keeps draining pending replies without posting new fallbacks
    to legacy threads.
- **Structured reply parsing (`#5169`):** `parse_structured_reply` maps unambiguous exact labels,
  standalone letters (`A`, `B: note`, `Option A`), standalone numbers (`1`, `2`), and `Approve criteria`
  to canonical option labels while passing prose (`"Actually wait"`, `"All cells"`) and out-of-range
  values through verbatim. Multi-open disambiguation remains unchanged.

## Daily synthetic E2E canary (`#5170`)

`tools/fleet/owner_question_canary.py` (scheduled daily at 08:15 via
`templates/launchd/com.eldato.owner-question-canary.plist`) verifies the owner-question pipeline
without sending real alerts or modifying live receipts:

- `--synthetic-only`: isolated temp-dir E2E checks covering `triage` → phone-first `submit_brief`
  (`#5164`/`#5168`), watcher origin-visible skip/settling grace/webhook/`rc=124` reconcile/structured
  reply/last-open unpin (`#5084`/`#5169`), and Codex + Antigravity Stop hooks with spilled outputs
  and telemetry heartbeats (`#5094`/`#5170`).
- `--live-only`: read-only checks of `owner_question_watch.py health --json`, both provider hooks'
  `install --check --json` (offline Codex `all_trusted=false` is informational), and
  `t3 environment list --json` against `--expected-cells` (default `pi-cell-1..5`; empty disables).
- Writes atomic `0600` metadata to `~/.pi/agent/state/owner-question-canary.json` and a capped
  rolling `0600` log to `~/.pi/agent/state/owner-question-canary.log` (`--no-state` disables writes).
- Exit codes: `0` all requested checks pass, `1` concrete check failure, `3` unmeasured/timeout.
