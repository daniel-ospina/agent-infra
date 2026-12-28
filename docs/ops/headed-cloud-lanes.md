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
with **zero peer links** and **zero access from any cloud cell back to Daniel's Mac**.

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

Records are written atomically (`0600`) to `$O/bg/<name>.t3.json`, with a dispatch row appended to
`$O/bg/dispatch-log.tsv` (`t3:<threadId>` in the pid column).

Ordinary interactive T3 threads launched WITHOUT `--claim-key` are reconciled automatically by the
host-side `tools/fleet/t3_claim_sync.py` publisher (also run by `orch-loop.sh` each cycle when `t3`
and the helper are present): it derives explicit keys from `pullRequests`/`linkedPullRequest`,
branch `fix/<N>`/`feat/<N>`/`pr-<N>`, or `#<N>` in the title, mints `<host>:t3:<thread_id>` claims, and
releases them fenced on settle/archive/disappearance. The agent should still call `claim.acquire`
immediately when it knows its key, closing the window before the first sync tick. See
[`fleet-liveness.md`](fleet-liveness.md) §7 for TTL recovery and the stated host boundaries.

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
