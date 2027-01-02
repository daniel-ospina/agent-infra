---
title: "Headed cloud-cell lanes via T3 Code (#4952)"
type: engineering
domain: operations
doc_status: live
subjects.team: organisation-design-team
created: 2026-12-23
aboutSubjects: organisation-design-team
aboutObjects: agent-infra, issue-4952, t3-code, cloud-cells, owner_question
---

# Headed cloud-cell lanes via T3 Code (#4952)

Cloud-cell lanes on `pi-cell-1..5` can run as headed T3 Code threads hosted directly on the cell —
without requiring peer links and with **zero access from any cloud cell back to the Mac**.

## Zero-peer-link architecture

1. **Outbound dispatch (Mac → cell):** Mac agents reach cells over `cmux vm exec` via
   `tools/fleet/remote_dispatch.py` (or `orchestrator:lane.dispatch(box=..., surface="auto"|"t3")`)
   and invoke `scripts/orchestrator-harness/cell-dispatch-recv.sh` with `--surface t3`.
2. **Local headed launch on the cell:** `cell-dispatch-recv.sh` verifies repo/branch/base/disk
   without creating a competing shell worktree, then calls
   `scripts/orchestrator-harness/t3-lane-dispatch.sh`, which runs the documented T3 CLI locally
   (`t3 thread start --provider pi --model deepseek/deepseek-flash --worktree <base> --branch <br> --json <project> -`).
3. **Human surfacing (desktop/mobile → cell):** Daniel's T3 Code app connects outward to each
   cell's T3 Connect endpoint. When a cloud lane hits a human gate and `owner_question(action="submit_brief")`
   passes, it posts the brief inside its own thread, auto-pins + marks it unread on the cell's local
   T3 MCP (`#4962`; fails loud in `t3_surface` on error), and waits for reply.

No T3 peer link (`cell → Mac` or `Mac → cell`) is required.

## Launcher CLI (`t3-lane-dispatch.sh`)

```bash
# Check whether this host can launch headed T3 lanes (exit 0 eligible, 78 ineligible)
# Defaults to T3_LANE_PROVIDER (fallback: PI_LANE_PROVIDER, then pi) and T3_LANE_MODEL
# (codex defaults to gpt-6.2-sol; pi/deepseek defaults to deepseek/deepseek-flash).
# For --provider codex, --probe verifies codex is installed, and that `codex login status` succeeds
# (or CODEX_API_KEY is set).
bash scripts/orchestrator-harness/t3-lane-dispatch.sh --probe --json
bash scripts/orchestrator-harness/t3-lane-dispatch.sh --probe --provider codex --json

# Launch a headed lane (normalizes deepseek / deepseek-flash -> pi / deepseek/deepseek-flash)
# Note: direct t3-lane-dispatch.sh takes `--base origin/main`, whereas
# cell-dispatch-recv.sh stage --surface t3 takes `--base main` (it prepends `refs/remotes/origin/`).
bash scripts/orchestrator-harness/t3-lane-dispatch.sh \
  --name lane-123 --project /home/cmux/tortoise --brief /path/to/brief.md \
  --base origin/main --branch feat/123-example --json

# Optional explicit headless fallback on ineligible cells (delegates to nonblocking-dispatch.sh)
bash scripts/orchestrator-harness/t3-lane-dispatch.sh \
  --name lane-123 --project /home/cmux/tortoise --brief /path/to/brief.md \
  --base origin/main --branch feat/123-example --fallback-headless /path/to/wt

# Optional cross-box claim: acquire refs/claims/<issue-N|pr-N> as <host>:t3:lane-<name>
# before launching. Contention refuses (rc 1) with no thread started; launch failure releases
# fenced via the EXIT trap. The lane prompt tells the thread how to renew/release with the
# claim.renew / claim.release MCP tools. Not combinable with --fallback-headless.
bash scripts/orchestrator-harness/t3-lane-dispatch.sh \
  --name lane-123 --project /home/cmux/tortoise --brief /path/to/brief.md \
  --base origin/main --branch feat/123-example --claim-key issue-123

# Inspect / message / list headed lanes
bash scripts/orchestrator-harness/t3-lane-dispatch.sh --status lane-123 --json
bash scripts/orchestrator-harness/t3-lane-dispatch.sh --send lane-123 reply.txt --wait --json
bash scripts/orchestrator-harness/t3-lane-dispatch.sh --list --json
```

For Codex OAuth, the launcher also checks quota through `codex app-server --stdio`.
The JSON fields `provider_quota_ok`, `codex_used_pct`, `codex_plan_type` and
`codex_resets_at` are nullable. Unknown quota leaves the login check in charge.
An exhausted window or active manual hold makes the lane ineligible (78).
Cell preflight reports `why=codex-rate-limited` (3) before attempting a model call.
`LANE_PREFLIGHT_SKIP_CODEX_QUOTA=1` skips this extra preflight check. API-key calls
skip both OAuth quota checks.

Run `python3 ~/.pi/agent/scripts/fleet/codex_rate_limit.py probe` to read usage
without changing state. Use `sync` to reconcile it, `status` to inspect the hold,
`latch --until EPOCH` for a manual hold, and `clear` to release it. Times are Unix
seconds. To replay a historical failure use `latch --err-at EPOCH --last-ok EPOCH`.
The per-user state defaults to `~/.pi/agent/state/codex-rate-limit-latch.json`.
Use `CODEX_RATE_LIMIT_LATCH_PATH` or `--state` to isolate accounts sharing a home.

Records are written atomically (`0600`) to `$O/bg/<name>.t3.json`, with a dispatch row appended to
`$O/bg/dispatch-log.tsv` (`t3:<threadId>` in the pid column).

Ordinary interactive T3 threads launched WITHOUT `--claim-key` are reconciled automatically by the
host-side `tools/fleet/t3_claim_sync.py` publisher (also run by `orch-loop.sh` each cycle when `t3`
and the helper are present): it derives explicit keys from `pullRequests`/`linkedPullRequest`,
branch `fix/<N>`/`feat/<N>`/`pr-<N>`, or `#<N>` in the title, mints `<host>:t3:<thread_id>` claims, and
releases them fenced on settle/archive/disappearance. The agent should still call `claim.acquire`
immediately when it knows its key, closing the window before the first sync tick. See
[`fleet-liveness.md`](fleet-liveness.md) §7 for TTL recovery and the stated host boundaries.

## Checking completion (#5042)

A terminal turn says the worker stopped. The receiver still uses JSON `status` for that
accounting. A status poll does no review and returns `objectiveStatus=unverified`.

Before claiming completion, a worker runs `python3 "$AGENT_INFRA_PATH/scripts/t3_completion.py" check`
from the repository. This invokes one ephemeral, read-only Codex review of the T3 user inputs
and current commit. It requires a configured Codex CLI and a complete local thread history.
It validates the cited lines in Git and checks native pending input and the configured owner
receipt store before and after review. Use it for outcomes provable from committed artifacts.
External delivery, execution or rollout without independent proof remains unverified.
A missing verifier, truncated history or unavailable store also leaves the objective unverified.

Relay the verified message verbatim once. On a gap, continue only authorized independent work,
then recheck after evidence changes. The checker never sends a message or changes a decision.
Launch and send with `--wait` withhold zero-exit replies without matching proof and return
nonzero for unverified results. An existing request for input still exits 2.

The trusted project hook in `.codex/hooks.json` can request one corrective continuation for an
explicit completion claim. It cannot retract text T3 has already displayed. It needs normal
Codex hook trust. Other checkouts need their own trusted entry pointing at this helper.
Neither the launcher nor the checker installs hooks or grants trust.

## `surface` option across dispatch layers

- `auto` (default): selects `t3` iff `t3_headed_ready` is true and `--repo`/`--branch` are given
  without `--worktree`/`--reuse-worktree`; otherwise falls back to `headless` and records
  `t3_fallback_reason`.
- `headless`: explicit legacy opt-out — byte-identical legacy wire calls through
  `nonblocking-dispatch.sh` and `spawn-gate.sh`.
- `t3`: requires `--repo` and `--branch` (forbids `--worktree` / `--reuse-worktree`); fails fast
  pre-stage with `refused: "t3-unavailable"` if the cell probe reports `t3_headed_ready: false`.

`RECV_PROTOCOL_VERSION` remains `1` — all additions in `probe`, `stage`, `launch`, and `verify`
are strictly additive.

## Automated cloud dispatch surface default (#4994)

Automated cloud dispatch defaults to `surface=auto` instead of an unconditional headless launch:

- In `tools/fleet/remote_dispatch.py`, `--surface` already defaults to `auto` (headed T3 when the
  cell probe reports `t3_headed_ready: true`, otherwise headless with an explicit
  `t3_fallback_reason` in the JSON result).
- `scripts/orchestrator-harness/cell-remote-dispatch.sh` now owns the same surface policy for its
  callers (`CRD_SURFACE`, default `auto`; `--surface auto|headless|t3` on its direct CLI):
  `crd_resolve_surface <vm_id>` probes the target cell's `t3-lane-dispatch.sh --probe --json`
  through one bounded outbound `cmux vm exec`.
  - `auto` → `t3` when the probe is eligible; otherwise `headless` and logs an explicit
    `surface=headless reason=t3-probe-unavailable: <reason>` (or `worker-command-not-headed-t3`
    for shell worker commands that are not brief-bearing T3 lane launches, and
    `worker-command-not-headed-t3` is recorded as `surface=` / `surface_reason=` in the worker
    record).
  - `headless` → explicit no-probe opt-out (`surface=headless reason=explicit-headless`).
  - `t3` → fails closed with an explicit reason when the probe is unavailable (never a silent
    downgrade).
  - `crd_dispatch_lane` (CLI: `cell-remote-dispatch.sh [--surface …] dispatch-lane …`) is the
    brief-bearing automated cloud lane entry point: it resolves the surface, delegates the wire
    launch to `tools/fleet/remote_dispatch.py`, and logs `t3_fallback_reason` when the driver
    reports a headless fallback.
- **Automated issue-lane dispatch (`crd_dispatch_issues`)** resolves the surface against the cell
  probe (capable=1). When `auto`/`t3` resolves headed T3, the remote batch installs a cell-side
  `wt_spawn` hook for `lane-$N` only: it dry-runs `lane.sh` in `dispatch-merge.sh`'s freshly
  provisioned worktree to produce the canonical lane brief (restoring/removing the dry-run's
  per-run `.owner`/`.outcome`/log artifacts so no false `outcome=done reason=dry-run` verdict
  remains), releases that empty branch/worktree,
  launches the lane via `t3-lane-dispatch.sh` (T3 creates its own worktree on the same branch),
  and falls back headless (restoring the worktree) with an explicit warning on any failure.
  `chain-$N` still spawns headless alongside it. Shell PR worker commands (`fix-one.sh`,
  `merge-one.sh`) are not brief-bearing T3 lane launches: under `auto`, `crd_wt_spawn` records/
  falls back headless with the explicit `worker-command-not-headed-t3` reason; under explicit
  `surface=t3`, the resolver logs `worker-command-not-headed-t3` and refuses the worker rather
  than silently downgrading.

## Outbound-only Mac question watcher & reply relay (#4994)

`tools/fleet/owner_question_watch.py` surfaces foreign-host `OPEN` owner-question receipts in Mac
T3 without any inbound access to the Mac (#4952 zero-peer-link preserved):

- `poll` reads `question_triage.list_open_receipts()` from the shared canonical Git CAS store
  (`ORCH_QUESTION_RECEIPT_REMOTE`; when unset and the default state file is used, the value may be
  read non-executing from `$HOME/.pi/agent/keys.env`), keeps only submitted `human_gate=true`
  receipts whose `origin_host != current_host`, and checks the originating thread first (#5084).
- **Origin delivery.** On every poll the watcher checks the Mac's existing outbound links with
  `t3 environment list --json`. It uses outbound cmux to read the actual reply target with
  `t3 thread show <id> --messages 8 --json`. The thread's V2 link must identify one reachable,
  unexpired, writable environment. The thread must be pinned, unsnoozed, unarchived, unsettled
  and top-level. An assistant message must contain the exact current reminder including the
  receipt ID. A historical origin ID or another question on the same issue cannot establish
  delivery. The watcher reports these IDs in `origin_visible` without saving transcripts or
  creating inbox entries. This verifies availability, not whether the owner has read a brief.
- **Fallback.** A missing, inaccessible or ambiguous link, CLI failure, missing delivery in
  the latest eight messages or later loss of visibility uses the existing Mac inbox. The
  origin CLI probes share 15 seconds per tick. Reply cleanup does not repeat the probes.
  Both origin reads and replies use a noninteractive shell on the cell. It checks for
  an executable `t3` on the cell's PATH, then `$HOME/.local/bin/t3`. It runs the selected
  binary once, without loading profiles or trying another binary on failure.
  No new links, credentials, pin transfers or user setting changes are required.
  Existing inbox posts retain their reply route. An edited brief needs a fresh delivery.
  A changed target on an already posted receipt is reported in `route_conflicts` and
  cannot receive the old answer. Resolve the conflict at the originating lane.
- The fallback writes one deduplicated, self-contained Mac entry per receipt into local state
  (`~/.pi/agent/state/owner-question-watch.json`, atomic 0600 `.tmp` + `os.replace`). The entry
  preserves the receipt's context, evidence, options and consequences, recommendation and reason,
  `why_human`, deep link when recorded, `origin_host`/`t3_thread_id`/`repo`/`issue_ref`/`pr_number`,
  and the outbound reply route. Repeated polls are idempotent (`surface_count` stays 1).
- **Last-open guard:** entries are grouped by `(origin_host, t3_thread_id)`. Answering one of two
  open questions on the same origin thread keeps BOTH the Mac entry and the origin thread pinned;
  Mac clears/unpins only when the authoritative canonical scan shows no other `OPEN` submitted
  human-gate receipt remains on that group. Origin unpin stays guarded by the shared fail-closed
  `question_triage.last_open_guard` on the origin lane (whose process holds the cell's local T3 MCP
  write connection); an optional `OWNER_QUESTION_WATCH_ORIGIN_UNPIN_CMD` JSON argv hook can run an
  outbound `cmux vm exec` unpin on last-open.
- **Fail-closed abstention:** an unreachable/unreadable canonical store, peer-listing errors, or an
  unmeasured receipt lookup exits `3` loudly and preserves existing watcher entries — no bogus
  unpins and no duplicate alerts. Pre-existing local rollout receipts (`origin_host == current_host`
  or unscoped) are never surfaced, migrated, wiped, or duplicated.
- `reply --receipt-id <id> --message <text>` (or `--message-file`/`--keep-open`) resolves
  `origin_host` → the addressable cmux VM NAME via `cmux vm list` / `--json` (`cmux vm <verb>`
  addresses the NAME column — the first table column / JSON `id` — while `pi-cell-N` is a LABEL
  later in the row; matching is ambiguity-refusing). Checks `reply_delivered_at` first (a second
  call returns `already_delivered` with zero sends), sends outbound-only positional argv
  (`t3 thread send <t3_thread_id> <message>` via `cmux vm exec`, never `--message`), and only
  after `cmux` exits `0` records `ReceiptStore.mark_reply_delivered(rid, target="<origin_host>:<t3_thread_id>")`
  and transitions the receipt to `ANSWERED` unless `--keep-open` is given. A failed/offline send or
  unresolvable host changes nothing, so the reply stays retryable.
- **Cell host identity requirement:** a receipt's `origin_host` comes from
  `ORCH_QUESTION_RECEIPT_HOST` / `ORCH_HOST_NAME` / `hostname`. Cells that still share the generic
  hostname `cmux` cannot be disambiguated by the Mac: `reply` fails closed with `host-unaddressable`
  (no send) and names the fix. Set `ORCH_QUESTION_RECEIPT_HOST=pi-cell-<N>` (or the cell's addressable
  VM NAME) in the cell's `keys.env` / T3 service env (`t3code-agent.env` forwards non-repo-target
  keys), or apply an explicit alias map with `OWNER_QUESTION_WATCH_HOST_MAP` (inline JSON object or
  path to a JSON file; e.g. `{"cmux":"pi-cell-3"}`) / `--host-map`. `t3-lane-dispatch.sh` records
  the cell identity as `originHost` on `$O/bg/<name>.t3.json` and warns loudly at launch when the
  identity is generic/unaddressable.
- **Stated host boundaries:** (1) T3 Code `0.1.16` has no `t3` CLI pin/unpin; Mac pin/unpin uses
  the local T3 MCP endpoint (`T3_MCP_URL`/`T3_MCP_BEARER_TOKEN`) and posts into a configured Mac
  inbox thread (`OWNER_QUESTION_WATCH_T3_THREAD_ID`) via the local `t3` CLI. Absent write credentials
  return a structured `native_action_required` payload with exact `t3_thread_organize` actions
  instead of claiming a pin/unpin. (2) A cell's T3 MCP write token is injected per-thread, not into
  an arbitrary outbound `cmux vm exec` shell, so origin unpin is deferred to the origin lane's
  shared last-open guard unless an explicit origin-unpin hook is configured. (3) Deep links appear
  only when the receipt carries one; otherwise the owning thread id + `origin_host` are stated.
- **Inbox recovery (#5066)** — The first read baselines up to 50 messages. Later reads ask
  for eight during routine intake. After a withdrawal the watcher requests up to 500
  immediately, so its first successful read sets the cutoff for queued replies.
  If the last observed message or a pending retry falls outside that window,
  the watcher reports incomplete intake and requests up to 500 on the next scheduled tick.
  Each tick makes one inbox read with a 15-second timeout. A failed read leaves the cursor
  intact. Recovery processes up to 50 records in order per tick and stops on a failed
  delivery. A legacy cursor needs a wider read to recover the prior boundary.
  If the wider read cannot identify the boundary or pending retries unambiguously,
  `inbox history gap` requires operator reconciliation. Preserve the state file. Deleting
  it would baseline unread replies. The CLI exposes only the latest messages, so a gap
  beyond this window cannot be automatically recovered. A full 500-message legacy read
  without stable message IDs also needs reconciliation. A run ID can cover several messages.
  The timeline count includes non-message items, so a large jump can require a wider
  read even when only a few replies arrived.
- **Scheduled Mac activation (`#5015`):** `templates/launchd/com.eldato.owner-question-watch.plist`
  runs `~/.pi/agent/scripts/fleet/owner_question_watch.py watch --mac-only` every 60s under `launchd`
  (serialized via `fcntl.flock`, self-logging capped `0600` JSONL log at
  `~/.pi/agent/state/owner-question-watch.log`). Private routing values
  (`ORCH_QUESTION_RECEIPT_REMOTE`, `OWNER_QUESTION_WATCH_T3_THREAD_ID`, optional host map) are read
  non-executing from `~/.pi/agent/keys.env` (`0600`) when the default state file is used. Ordinary
  replies in the configured Mac inbox thread route outbound-only after first-run baselining, with
  explicit `Ref: oq-...` / `#issue` / `PR #N` disambiguation when multiple foreign gates are open,
  and a shared-inbox last-open Mac unpin guard.
- **Relay health** — Run `owner_question_watch.py health --json` to inspect local state without
  contacting T3 or the receipt store. Exit 0 requires a successful receipt poll and, for a
  configured inbox, successful reply intake. Each must be at most 300 seconds old by default
  (`--max-age-seconds`). `last_poll_status`, `last_ok_at` and `age_seconds` describe the poll.
  `last_inbox_status` and `inbox_age_seconds` describe intake. A timeout or retryable delivery
  failure leaves intake `failed`. A new or interrupted read is `unmeasured`, including on upgrade
  until the first successful watch. A standalone poll or direct reply cannot restore intake
  health. The next successful watch can, even with zero messages. A watch with no inbox
  configured records `disabled` and requires only the poll.

## Quiet-until-question lifecycle (Option A)

Headed cloud background lanes launched by `t3-lane-dispatch.sh` default to quiet mode
(`T3_LANE_QUIET_MODE=1`; opt out with `--visible` or `T3_LANE_QUIET_MODE=0`). After
`brief-gate.sh --check` passes on the unmodified brief file, the launcher prepends the Option A
preamble to the prompt sent on stdin (never mutating the brief on disk) and records
`"quietMode": true|false` in `$O/bg/<name>.t3.json`:

1. Call `t3_thread_organize(action="snooze", snoozedUntil="<UTC+24h>")` immediately on start so the
   lane stays out of Daniel's active T3 sidebar while working. **Never call `action="archive"`
   mid-turn** — T3 `0.1.16` aborts active provider streams on `archive` (`Error: Thread archived.`).
2. Keep subagents/reviewers internal (`task`/`subagent`); never spawn child T3 threads.
3. Pop up ONLY when a genuine, researched owner question passes `orchestrator:owner_question`
   (`triage` then `submit_brief`, including non-prospective prior-decision check outcome, checkable
   completed decision-relevant primary evidence + finding — future `validation_plan` stays allowed on
   `criteria_check` alongside completed research, never instead of it — option implications,
   recommendation + reason, and `why_human`; `#4988`/`#4991` — never open a
   bare pending Tortoise decision Event without `submit_brief(tortoise_decision_id=...)`;
   automatically dispatch routine bugs/filing/cleanup/engineering test strategy with deduplication
   instead of asking). For UI/UX choices, run `html_preview` (~390px) + `html_render` inline in this
   thread before asking, then pass `prototype_shown=true` (omitting it refuses without pinning;
   no desktop-file links/placeholders; preview interactions cannot count as approval; keep raw tool
   instructions out of visible user-facing messages). `submit_brief` itself auto-unsnoozes + pins on the cell's local T3 MCP (tolerating
   T3's run-1 `"has no completed run to mark unread"` rejection while marking unread on run >= 2;
   `#4975`), or emits `T3_NATIVE_ORGANIZER_REQUIRED` when write credentials are absent (`#4980`).
   Post a single phone-sized self-contained brief preserving `Context:`, `Evidence:`, tradeoffs,
   recommendation + reason, `Why your call:` when set, and `criteria_check` criteria and validation
   plan, then wait for Daniel's reply.
4. Keep background progress/status updates separate and quiet. On scheduled wakes or follow-ups for
   an OPEN gate, call `owner_question(action="remind", receipt_id=...)` and reuse its compact
   self-contained message (`#4979`/`#4988`). Once Daniel replies, mark the receipt `ANSWERED`, call
   `unpin` + `snooze` (fresh UTC `+24h` `snoozedUntil`), and continue.
5. Stay snoozed on clean completion with no open owner questions (or `settle` at turn end for a
   single-task worker thread whose entire job is done). **Never prematurely settle** an
   orchestrator or goal-bearing lane after an intermediate PR or checkpoint — only call `settle`
   when the thread's full stated end-to-end outcome is complete.

PID-tracked cell loops (`orch-loop.sh` / `ai-drainer.sh`) remain headless.

## Cell T3 service environment

Each cell installs a systemd user drop-in (`~/.config/systemd/user/t3code.service.d/10-agent-env.conf`)
referencing a `0600` `~/.config/systemd/user/t3code-agent.env` file that exports
`AGENT_INFRA_PATH=/home/cmux/agent-infra` plus non-repo-target keys from `/home/cmux/keys.env`
(explicitly excluding `OR`, `REPO`, `TORTOISE_REPO`, `GH_REPO`, `HOME`, and `PATH`) so `pi` threads
inside T3 can load `orchestrator:owner_question` and `tortoise` via `mcp_load`.

## Tailscale Serve reachability (#4963)

Cells that hit the T3 Connect managed-tunnel cap can publish their loopback T3 server via
`t3 pair --tailscale` (Tailscale Serve HTTPS `https://<cell>.<tailnet>.ts.net` →
`http://127.0.0.1:<port>`), keeping `t3` bound strictly to `127.0.0.1` with zero `0.0.0.0` exposure
and zero peer links. `t3-lane-dispatch.sh --probe` validates `tailscale status --json`
(`BackendState == "Running"` and `Self.Online == true`) and `tailscale serve status --json`
(HTTPS `/` handler proxying to loopback matching the port in `userdata/server-runtime.json`), and
exposes `tailscale_serve_reachable` and `tailscale_serve_url`.

## Live cell status (2026-12-24)

| Cell | T3 service | Reachability | Default headed? |
|---|---|---|---|
| `pi-cell-1` | `t3@0.1.16` active, `pi` enabled | T3 Connect (QUIC) | Yes (`eligible: true`) |
| `pi-cell-5` | `t3@0.1.16` active, `pi` enabled | T3 Connect (QUIC) | Yes (`eligible: true`) |
| `pi-cell-2..4` | `t3@0.1.16` active, `pi` enabled | Tailscale Serve HTTPS (`tail31cb1d.ts.net`) | Yes (`eligible: true`) |

## Ordinary-thread attention sweep (#5148)

The sweep examines completed and interrupted turns on human-created web or mobile
threads after five quiet minutes. This positive origin check excludes harness and
agent-created lanes, with an explicit managed-thread exclusion when an inventory is
available. #5085 owns managed-lane dispositions and continuation accounting.

| Observation | Disposition |
|---|---|
| Open owner receipt, pending T3 input, background work, watched PR, or explicit external wait | Leave with the current owner |
| Unsubmitted explicit approval or decision ask | Candidate for sidebar visibility |
| Routine bug, filing, or cleanup ask | Candidate for existing AUTO_DO triage |
| Explicit remaining work | Candidate for authorization and dependency verification |
| Independently verified completion | Eligible for quiet disposition by the settlement owner |
| Incomplete reads or ambiguous text | Abstain |

Use deterministic rules and the shared question classifier. A missed gate should
surface the existing thread by pinning, unsnoozing, and marking it unread. A
correction message would start the same unsafe send path as a continuation. Routine
candidates require the existing owner-question flow. Completion requires
run-bound evidence from the objective verifier.

Keep one durable continuation reservation per original objective and its accepted
scope. Ordinary threads should use the same continuation primitive as #5085 once
its scope includes them. T3 currently turns a send into an answer if a question
appears before delivery, and its organizer accepts no expected run revision.
Readback can detect a race after an operation, but cannot prevent it. The sweep
therefore emits observations only until T3 can enforce the write preconditions and
provide unread readback.

The operational target is a dedicated five-minute Mac launchd tick with bounded
thread pages and message tails. Persist progress under the local agent state
directory, separately from owner-question receipts and with a single writer. A
failed or stale observation must remain eligible for reinspection.

Run one read-only page with `python3 tools/fleet/attention_sweep.py`. It uses
the existing T3 MCP and canonical receipt configuration, with up to 20 thread
summaries and four messages per candidate. Pass `--cursor` with the returned
`nextCursor` for a subsequent page and `--managed-thread` for each known managed
thread ID. A partial page reports unknown observations or unattributed receipts and returns
exit 3 without an advance cursor. A batch outage or changed thread identity returns exit 3 without a
cursor.
