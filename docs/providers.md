---
title: "Provider reliability guide — qwen + the task tool"
type: engineering
domain: operations
doc_status: live
subjects.team: organisation-design-team
created: 2026-08-14
aboutSubjects: organisation-design-team
aboutObjects: agent-infra, builtin-tools, custom-provider-qwen, custom-provider-openrouter, provider-failover, issue-284, issue-476, issue-637, issue-727
---

# Provider reliability guide — qwen + the task tool

Covers the failure taxonomy, the agent-infra mitigations for #152 (connection
errors) and #153 (silent stall), and the env overrides that tune them. Written
as part of the qwen-reliability work (2026-08-10); the full evidence analysis is
in `docs/plans/2026-08-10-qwen-reliability-plan.md`.

---

## 1. Failure taxonomy

Both failures were observed on the same aliyuncs compatible-mode endpoint
(`ws-t54s8opy1qoqvnrc.ap-southeast-1.maas.aliyuncs.com/compatible-mode/v1`)
via two different API keys with identical pi provider code paths.

| Class | Symptom | Where it shows up | Who fixes it |
|-------|---------|-------------------|--------------|
| **Connection-error storm** (#152) | Mid-stream death → `stopReason: "error"`, `errorMessage: "terminated"` → 3 retries fail with `"Connection error."` → session ends | Session files (`stopReason: "error"`), retry logs | agent-infra: task-tool provider fallback; **upstream**: dead-socket pool reuse in `openai-completions.js` (Issue B), coarse `"terminated"` classification (Issue C) |
| **Silent stall** (#153) | Session completes (`stopReason: "stop"`, file flushed) but `pi` process hangs on exit — event loop won't drain (MCP disconnect leaks, slack-bridge retry exhaustion, cmux hook failure) | `ps` shows state S, 0 TCP connections; cleanup events logged but process never exits | agent-infra: task-tool tier-3 exit watchdog; **upstream**: event-loop drain after MCP forced disconnects (Issue A) |

### Why qwen but not deepseek

- **#152**: the DeepSeek endpoint handles long sessions with tool-call gaps
  gracefully; the aliyuncs endpoint kills connections under concurrent load
  and/or has a ~8-minute connection TTL. DeepSeek is the stable fallback target.
- **#153**: not actually a provider difference — sessions that reach
  `stopReason: "stop"` (successful completion) trigger the full shutdown
  sequence where the hang lives. #152 sessions die with errors before reaching
  that path. DeepSeek sessions complete and exit normally because the hang is a
  timing/MCP-server-set race, not provider-specific.

## 2. Where the mitigations live (agent-infra)

`extensions/builtin-tools/index.ts` — the `task` tool's sub-agent dispatch:

### Tier 3 — exit watchdog (#153)

When a sub-agent's `stdout` and `stderr` both emit `"end"` (streams closed = the
child finished writing) but `proc.on("close")` has not fired within the grace
period, the process is hung on exit. The watchdog kills it
(SIGTERM via tree-kill → SIGKILL after 5s) and the parent gets the
already-captured output immediately instead of waiting out the tier-2 30-minute
heartbeat window.

- Default grace: **120s**
- Env override: `TASK_EXIT_GRACE_MS` (clamped ≥ 1000ms)
- Kills via `extensions/shared/tree-kill.ts` (reaps orphaned MCP server
  processes too, same pattern as the subagent extension #137)

### Provider fallback (#152)

The existing retry wrapper only re-runs on *zero-output* failures. A
connection-error death returns a *defined* result (non-zero exit + error text),
so it exits the retry loop as "success". The fallback step detects that
signature — `connectionErrorDetected()` recognizes `Connection error`,
`stopReason: "error"`, and `"terminated"` in the output/stderr — and, when the
provider is a **qwen variant**, retries the dispatch **once** on the fallback
model.

- Default fallback model: **deepseek-v4-pro**
- Env overrides: `TASK_FALLBACK_MODEL`, `TASK_FALLBACK_DISABLE=1` (off)
- Max 1 fallback — the fallback dispatch is not itself eligible, so no loop
- Logged clearly: `[builtin-tools] provider fallback: qwen → deepseek-v4-pro after connection error`
- Clean exits whose output merely *mentions* the phrase (e.g. research content
  about connection errors) do **not** trigger a fallback (exit-code guarded)

### Second-model review — REMOVED (single-model review)

The second-model subsystem has been **removed**: the `check-second-model.sh`
designation guard and its `second-model.json` config, the `$SECOND_MODEL` /
`SECOND_MODEL_GATE_*` environment surface, the final-gate step in the four gate
skills (`code-review` §6.6, `plan-review` §4.5, `issue-scoping` §5.6,
`subagent-driven-development`), and the PR-time check (f) in
`scripts/check-pipeline-compliance.sh`. There is now **one model**: the session
model, used at every review stage.

**This is a deliberate, recorded decision — not an accident.** The removed final
gate was the pipeline's only *cross-model* review: a different, stronger reasoner
that catches what the cheaper reviewers miss. Single-model review means a model's
own blind spots are structurally invisible to it. The owner traded that quality
control for cost and simplicity, for four recorded reasons:

1. No usable independent model is available — the one funded window (OpenRouter,
   2026-09-12) resolved a candidate the owner has ruled out and that stalls with
   zero tool calls (#742, #860, #978).
2. It did not enforce what it documented: the `[SECOND-MODEL-GATE]` marker was
   unsigned raw text, so solvency was never verified and any PR-body sentence
   could satisfy it (#977).
3. It was the only thing blocking the **entire guarded surface** — every PR
   touching `AGENTS.md`, the gate scripts, the workflows or the four skills was
   unmergeable for reasons unrelated to its content.
4. It could not repair itself: the fix touched a guarded file, so it failed its
   own check.

The venice cold-class seam (`COLD_CLASS_PROVIDER`, §8) is unrelated and
untouched. See PR #980 for the full rationale.

## 3. Env var reference

| Var | Default | Meaning |
|-----|---------|---------|
| `TASK_EXIT_GRACE_MS` | `120000` | Exit-watchdog grace: stream EOF → forced kill of a hung-on-exit sub-agent |
| `TASK_FALLBACK_MODEL` | `deepseek-v4-pro` | Model used for the one-shot fallback dispatch after a qwen connection-error death |
| `TASK_FALLBACK_DISABLE` | unset | `1` turns the provider fallback off |
| `TASK_HEARTBEAT_TIMEOUT_MS` | `1800000` (30 min) | Tier-2 silence threshold (pre-existing #489) |
| `QWEN_HA_DISABLE` | unset | `1` (or `true`) disables the qwen-ha provider extension entirely (registers nothing, warns once) |
| `QWEN_WS_BASE_URL` | aliyuncs compatible-mode/v1 (models.json default) | Endpoint override for the qwen-ha provider (§5) |
| `QWEN_WS_API_KEY` | — | API key for qwen-ha — same key the existing `qwen` provider uses |

## 4. Design decisions + open questions

- **Why kill at 120s and not immediately on stream EOF?** A process may still
  be flushing final buffers / running legitimate shutdown between EOF and exit.
  The grace period distinguishes "briefly finishing" from "hung on exit".
- **Why qwen-only fallback?** Only qwen exhibits the #152 storm; falling back on
  every provider would hide genuine deepseek failures and add cost (deepseek-v4-pro
  may be pricier than qwen3.8-max).
- **Upstream follow-ups** (drafted in `docs/upstream-pi-bugs.md`): event-loop
  drain (Issue A), dead-socket pool reuse (Issue B), `"terminated"` classification
  (Issue C). Filed by the orchestrator; the agent-infra mitigations make these
  non-blocking.
- **Settings tuning (plan T3) — SUPERSEDED by #1088.** The orchestrator applied
  `retry.provider.maxRetries` globally in `~/.pi/agent/settings.json` alongside
  the pre-existing `retry.provider.timeoutMs: 600000`; **#1088 pins it back to
  absent/`0`** (provider-level retries multiply the calls inside one attempt, so
  they are part of the hang window) and `scripts/check-cost-config.sh` blocks a
  non-zero value — see `docs/ops/cost-config-policy.md` §2. Per-provider
  retry blocks (`providers.qwen.retry.*`) are **not supported**: pi's
  settings-manager `getProviderRetrySettings()` reads global `retry.provider.*`
  only (Q2 answered — verified in `dist/core/settings-manager.js`), so retry
  tuning is global for every provider, not qwen-specific.
- **Custom qwen provider wrapper (plan T4) — SHIPPED** as
  `extensions/custom-provider-qwen/` (new provider id `qwen-ha`, §5). Q1
  answered: pi-ai **does** accept a per-request `fetch` override —
  `StreamOptions.fetch` flows into `createClient()` → `new OpenAI({ fetch })`
  (verified in `dist/api/openai-completions.js`), so connection hygiene is
  expressible at the provider level with no upstream change required.

## 5. qwen-ha — high-availability provider (plan T4)

`extensions/custom-provider-qwen/index.ts` registers a NEW provider `qwen-ha`
serving `qwen3.8-max` on the same aliyuncs compatible-mode endpoint, with
connection hygiene aimed at the #152 dead-socket failure. It is a drop-in for
`qwen`/`qwen3.8-max`: same key (`$QWEN_WS_API_KEY`), same base URL, same model
capabilities/compat — only the HTTP layer differs.

### Why a new provider id

pi's legacy `registerProvider("qwen", { … })` form cannot inject a custom
`fetch` (its `api` field is a string). The native form —
`registerProvider(createProvider({ api }))` with a wrapped `ProviderStreams`
object — can. Registering under `qwen-ha` (instead of overriding `qwen`) keeps
the existing wiring untouched and gives the task-tool fallback work (#152/#154)
an explicit target: `TASK_FALLBACK_MODEL=qwen-ha/qwen3.8-max` or provider
`qwen-ha`.

### Connection hygiene

All qwen-ha requests go through a tuned undici `Agent` (the extension bundles
its own `undici@8.9.0` copy — the same version pi ships):

- `pipelining: 0` — undici closes the socket after every response; no socket
  outlives a turn, so the LB never gets a chance to hold a socket the pool
  still thinks is alive.
- `keepAliveTimeout: 4000` — backstop: idle sockets die client-side at ~4s,
  well under the endpoint's ~8-minute kill TTL, so dead-socket reuse is
  impossible.
- `connections: 4` — cap on concurrent sockets per origin; parallel pi
  sessions share the pool.
- Honors `HTTP(S)_PROXY` env vars by switching to `EnvHttpProxyAgent` when set.

Tradeoff: every turn pays a fresh TCP+TLS handshake (~100–300 ms on this
route) — noise against LLM streaming time, bought for #152 immunity.

### Verified against pi 0.85.1 internals (Q1)

`dist/api/openai-completions.js`: `stream()` passes `options?.fetch` into
`createClient()` (call site, line 202) → `new OpenAI({ apiKey, baseURL, fetch, … })`
(`fetch` argument, line 577); `StreamOptions.fetch?: FetchFunction` is part of the public type.
So `{ ...options, fetch: tunedFetch }` in a wrapped `ProviderStreams` is all
that is needed — no upstream change. The extension factory is
failure-contained: it never throws (any setup error → warn + no registration),
so pi startup cannot be blocked.

## 6. Bounded retry — survive a transient outage, never hang silently (#318, #1088)

By default pi retries a failed LLM turn 3 times (2s → 4s → 8s exponential
backoff) and then **ends the session** with the error. On a wifi drop that
means a session stops dead. The agent-infra bounded-retry patch changes the
policy to: quick retries first, then a uniform (capped) retry cadence —
**bounded to a finite budget**, so a transient outage recovers on its own and a
persistent failure terminates the turn **visibly** instead of spinning. See
`docs/ops/cost-config-policy.md` §2 for the contract, the arithmetic, and the
guard coupling; that section — not this summary — is the authority pinned to
`scripts/check-cost-config.sh` by `tests/cost-config/run.sh` test 19.

### What changed

| Surface | Change | Where |
|---|---|---|
| Agent-turn retry (the visible "Retry N/M" path) | Backoff capped (cap value in `docs/ops/cost-config-policy.md` §2) | patched `dist/core/agent-session.js` in the installed pi |
| Compaction / branch-summary retry | Same cap (same no-cap backoff; §2) | patched `pi-ai/dist/utils/retry.js` |
| Retry budget | `retry.maxRetries: 7` (8 attempts; ladder + no-progress window derived and asserted in `docs/ops/cost-config-policy.md` §2) | `~/.pi/agent/settings.json` + `pi-bootstrap/pi-config/settings.json` |
| Silent-hang ceiling | `httpIdleTimeoutMs: 300000` (undici headers/body idle — pi's own default) | `~/.pi/agent/settings.json` + `pi-bootstrap/pi-config/settings.json` |
| Task sub-agents | Network-aware kill suppression — while the network is unreachable AND the child is alive (fresh heartbeat markers), the stall clauses (stream-stall / silence / first-message) don't kill it; it survives in retry | `extensions/builtin-tools/index.ts` (`heartbeatKillDecision` + probe in the heartbeat loop) |

### The patch lifecycle

The pi dist patch is **not** a normal repo file — it lives in the installed
package and would be wiped by `pi update`. `scripts/patch-pi-retry.sh`
applies it idempotently (no-op when already patched, fails loudly if a pi
upgrade changed the target code so the patch must be re-based). It is wired
into `pi-bootstrap/setup.sh`, which auto-sync runs at every session start, so
a pi update is re-patched automatically on the next sync. Verify anytime:

```bash
scripts/patch-pi-retry.sh --check
```

### Behavior

- Network dies mid-turn: 3 quick retries, then a uniform cadence until the
  finite budget is spent → **stop, and surface the failure** (8 attempts total).
  The retry ladder and the no-progress window — both durations, computed from the
  shipped values — are stated and enforced in `docs/ops/cost-config-policy.md`
  §2 and deliberately not restated here.
- Abort anytime with Esc (RPC `abort_retry`); `retry.enabled: false` in
  settings disables retrying entirely (setup.sh deep-merges the `retry` block
  per-key, so a local `enabled: false` survives every sync). A persistent
  retryable failure (sustained 5xx, poisoned connection) now ends the turn
  loudly with the provider error — that visible terminal state, not a
  multi-day spin, is the #1088 objective.
- A task sub-agent in retry is not killed by the parent while the network is
  down — but ONLY for kills the pure decision would suppress (network down
  AND fresh heartbeat markers; a never-initialized child or a dead child with
  stale markers is still killed, outage or not). The hard cap
  (`TASK_HARD_CAP_MS`, 6h default) still bounds each dispatch as the last
  resort — the opt-in `TASK_MAX_DISPATCH_MS` wall-clock cap is also
  suppressed during an outage (the child is waiting, not drip-streaming; the
  hard cap is the outage bound). The suppression is ON by default (behavior
  change for task sub-agents); `TASK_NETWORK_WAIT=0` disables it (fail-open
  legacy).
- Env knobs: `PI_MAX_RETRY_DELAY_MS` (patch cap; it must equal
  `RETRY_MAX_BACKOFF_MS` in `scripts/check-cost-config.sh` — the value itself
  lives in `docs/ops/cost-config-policy.md` §2),
  `TASK_NETWORK_PROBE_URL` (probe target, default = provider baseUrl from
  models.json), `TASK_NETWORK_PROBE_TIMEOUT_MS` (default 5000, clamped ≤ 9s
  so ticks never overlap), `TASK_NETWORK_PROBE_CACHE_MS` (default 15000).

Upstream gap (no configurable agent-level retry delay cap) is drafted in
`docs/upstream-pi-bugs.md` as Issue D.

## 7. Provider-exhaustion failover (#476)

DeepSeek-official prepaid credit drains to `402 {"message":"Insufficient Balance"}`
repeatedly (25× in 30d, Sep 2026 census — including an 11-concurrent-session kill
in ~94s). pi has no re-drive-after-terminal-error API, so agent-infra ships a
role-guarded hop to independent balances serving name-compatible deepseek models,
with automatic return after balance restore.

### Components

- `extensions/shared/provider-failover.ts` — the latch single-source-of-truth:
  durable state at `~/.pi/agent/state/provider-exhaustion.json`
  (`{version: 1, epoch, updatedAt, primaries, blockedLegs}`), alias-family chain
  table, exhaustion signature classifier (canonical 402 + "credit balance too
  low"; 401/healthy never latch), O_EXCL pidfile lock + epoch CAS + atomic
  writes. Ships a CLI: `npx tsx extensions/shared/provider-failover.ts --status | --clear <primary|*>`.
- `extensions/builtin-tools` — resolveProviderModel/dispatch wiring: pre-tool-call
  re-dispatch onto the next chain leg, per-leg circuit breaker, structured HALT
  when every leg is blocked (never a silent fallthrough to a latched default).
- `extensions/provider-exhaustion.ts` — session extension: child (print/json)
  marker emission on `session_shutdown`, interactive (tui-only) latch + hop
  (`pi.setModel`) + restore, session_start pre-prompt hop for latched families.
- `scripts/checkout-hygiene/deepseek-balance-watch.sh` + `deepseek-balance-latch.py`
  — the SINGLE restore authority (launchd, 15 min): zero-token probes
  (`/user/balance`, openrouter `/auth/key`), WARN at balance ≤ warn (default
  $30 — a low balance NEVER sets the latch; per the #1508 decision a warning
  must not switch providers), CLEAR only on
  verified positive balance AND a 5-token chat probe, and because warn (30) sits
  ABOVE clear (20) the two thresholds OVERLAP: a latched provider clears from
  $20 up, an unlatched one warns at $30 down. Clear-eligibility is keyed on the
  latch, not on the band — a warn-first chain would swallow 20–30 and a latched
  provider recovering to $25 could never clear. 401/403
  never latch, defer+escalate after 3 consecutive failures.
- `scripts/checkout-hygiene/deepseek-balance-latch.py` mirrors the TS module's
  durable JSON contract so poller + sessions interoperate on one state file.

### Behavior contract

- Marker-only latch trigger (fail-closed nonce auth on the child marker).
- Alias-family hop chains: `deepseek-flash (canonical; legacy alias
  deepseek-v4-flash) → qwen-tp/deepseek-v4-flash-0731
  → openrouter/deepseek/deepseek-v4.1-flash` (qwen-tp is env-blocked until its
  401 remediation; default chain while blocked: deepseek → openrouter). The
  family KEY stays the legacy `deepseek-v4-flash` (it is the durable latch-state
  key); `familyOf`/`legIdentity` normalize BOTH root spellings onto the chain,
  so an un-migrated legacy frontmatter/session keeps its hop protection.
  #727: the openrouter hop leg is the **V4.1** slug, so a failover serves the
  same generation as the primary instead of the April 0423 build. Cost delta on
  the emergency leg: `deepseek/deepseek-v4-flash`'s $0.0882/$0.1764 (cache-read
  $0.01764) vs `deepseek/deepseek-v4.1-flash` — 1.70x input / 3.40x output in the
  DeepSeek first-party OFF-PEAK window ($0.15/$0.60, cache-read $0.003) and
  3.40x / 6.80x at the catalog reference + peak windows ($0.30/$1.20, cache-read
  $0.006); cache-read is cheaper than the 0423 slug's in both. Accepted
  2026-09-14 and recorded here per #727 indicator (c). The legacy
  `deepseek/deepseek-v4-flash` entry stays in the table but is RESOLUTION-ONLY
  (`RESOLUTION_ONLY_LEGS`): it is there so stale pre-#727 state (latch file /
  in-flight marker / session pinned to the slug) still matches its own leg — an
  absent entry would make `nextLegAfter`'s startIdx -1 and restart the walk at
  `legs[0]` (the DRAINING root for an in-flight marker, where the write path
  walks pre-write state, #715; the first AVAILABLE leg for a read-side latch) —
  while no automatic path can serve it or advance onto it: the
  advance walk skips it, resolution's latched-active fast path refuses a frozen
  `activeLeg` that is this slug (a pre-#727 latch recorded exactly that — such a
  record re-resolves the family's first available leg, i.e. the V4.1 openrouter
  leg while `qwen-tp` stays config-blocked, instead of dispatching the older
  build), and a dispatch of the retired slug under a fresh latch is re-resolved
  the same way. The only way to run the 0423 build is to ask for that exact leg
  with nothing for resolution to re-derive: no fresh latch at all (`clear`), an
  explicit must-stay dispatch (`PI_FAILOVER_NO_HOP=1`), or the kill switch
  (`PROVIDER_FAILOVER_DISABLE=1`) — all three return the requested leg verbatim.
  The advance walk therefore HALTS after the V4.1 leg, exactly where it halted
  before the V4.1 leg existed.
  Thinking is CONFIGURABLE on the V4.1 leg (off/high/max — the levels the
  deepseek primary can express); `minimal`/`low`/`medium` stay unmapped for hop
  parity — the upstream slug accepts them, the primary cannot express them, and
  a hop must not change the session's thinking level.
- Env knobs: `PROVIDER_FAILOVER_DISABLE=1` (kill switch), `PI_FAILOVER_NO_HOP=1`
  (must-stay), `PROVIDER_EXHAUSTION_TTL_MS` (latch TTL, default 24h — the poller
  is the real clear authority; a stale latch self-heals in one TTL at the
  DISPATCH level (resolution returns the primary once the record is stale),
  but an interactive TUI session already on a hop leg stays put until the
  poller clears — TTL expiry alone does not yank the session back),
  `PROVIDER_FAILOVER_BLOCKED` (provider block list; empty string = re-enable),
  `TASK_EXHAUSTION_BLOCK=1` (fail fast instead of hopping).
- Account-of-record (deep-review): a drain records under the family ROOT only
  when it continues an in-flight root exhaustion (root latch FRESH at write)
  or IS the root leg; a hop-leg drain with the root stale/absent records under
  the DRAINED provider's own entry (its independent balance drained) so a
  healthy root is never re-latched on another account's evidence. Consequence:
  a hop-own record is NOT cleared by the deepseek-only poller — it self-heals
  by TTL, or `latch clear --primary <hop>` removes it immediately.
  Auth-blocks (blockedLegs) are likewise read-side TTL-bounded (self-heal on
  key remediation; a still-broken key is re-armed fresh by the next 401/403).
- Hop cost metadata is honest (catalog-authority rates in `models-store.json`),
  or the leg is `costUnknown` and FLAGS.

## 8. Venice cold-class routing — cache-cold verification traffic (#512)

Cache-cold **test/verification** traffic (fresh-context reviewer/eval dispatches
that would otherwise burn deepseek-official credits on a cold prompt cache) can
be routed through the **venice** leg — same model id (`deepseek-v4-flash`),
served by api.venice.ai at venice list pricing, with prompt-cache reads served
to cold traffic (live sample 2026-09-06: a first-ever curl to a short prompt
reported `cache_read_input_tokens=1536` of 1721 prompt tokens).

### The seam (default OFF — inert)

**`COLD_CLASS_PROVIDER`** is an OPERATOR-exported env convention read by
reviewer/eval dispatch-site texts (code-review, plan-review, test-review,
issue-scoping, subagent-driven-development skills) — extension code NEVER
reads it. Unset (the default) the seam is inert — no seam dispatch site
routes venice. When an operator exports
`COLD_CLASS_PROVIDER=venice`, eligible cache-cold one-shot dispatches MAY
launch through the venice leg (`--provider venice --model deepseek-v4-flash`).
Interactive/default traffic NEVER routes venice (warm sessions keep their
cache; only explicitly-opt-in cold-class dispatches burn venice credits).
Note the code-level truth: an EXPLICIT `venice/…` provider/model ask at the
task tool (a manual dispatch or a future extension — the seam texts are the
only in-repo askers today, and they are COLD_CLASS_PROVIDER-gated) routes
venice whenever `VENICE_API_KEY` is present AND venice is neither listed in
`PROVIDER_FAILOVER_BLOCKED` nor durably auth-blocked — `COLD_CLASS_PROVIDER`
does not stop that ask; removing the key does (kill switch #2 below), as
does listing venice in `PROVIDER_FAILOVER_BLOCKED` (kill-switch note below).

The seam is **per-dispatch**, never a family-table edit: `ALIAS_FAMILIES`
(the #476 chain table) has NO venice leg (drift-pinned), so warm traffic and
family resolution are untouched. venice is an independent provider — a drain
on its account records under `primaries["venice"]`, never re-latching or
advancing the deepseek root on another account's evidence.

### Fallback + kill switches

- **Exhaustion fallback** (venice 402/`low_balance`): the #476 machinery hops
  venice → deepseek official → openrouter via the independent-provider
  discriminator (account-of-record: the drain records under `primaries["venice"]`,
  never re-latching the deepseek root). A canceled/empty venice account does
  NOT auto-hop in-dispatch (401/403 = annotation-only `return` + durable
  block, amendment-1 P1-1); the block then gates SUBSEQUENT cold dispatches to
  the default leg pre-spawn (next bullet).
- Kill switches, in order: unset `COLD_CLASS_PROVIDER` (full revert of the
  SEAM — every dispatch-site text stops asking venice; note this env is read
  by the skill texts, not by extension code, so an explicit `venice/…` ask
  at the task tool still routes on key presence — for code-level
  enforcement use the next bullet), remove/unset `VENICE_API_KEY`
  (missing-key → the task-tool gate resolves the dispatch to the default
  deepseek leg BEFORE any spawn), and — while the #476
  machinery is ACTIVE — a durable venice auth-block (`blockedLegs["venice"]`,
  24h TTL) makes the same gate send subsequent cold dispatches to the default
  leg; the block self-heals on key remediation. One more code-level stop,
  INDEPENDENT of the #476 machinery: listing `venice` in
  `PROVIDER_FAILOVER_BLOCKED` env (the alternate-leg gate's env-list arm reads
  it UNCONDITIONALLY — no `failoverActive` guard, so it fires even under
  `PROVIDER_FAILOVER_DISABLE=1`) gates every venice ask to the default leg
  pre-spawn, same as the durable-block arm.
- ⛔ `PROVIDER_FAILOVER_DISABLE=1` is NOT a cold-class kill switch (A1 P3): it
  only disables the #476 fallback machinery — the alternate-leg gate and the
  venice leg ignore it, so cold venice routing stays ACTIVE with NO automatic
  recovery (a venice 402 then strands the dispatch; and because the
  marker→`blockedLegs` conversion runs inside the #476 decision loop, NO
  NEW durable auth-block can form either — a 401/403 venice child is
  re-attempted on every dispatch, bounded only by the retry policy; the one
  exception is a PRE-EXISTING block written before FAILOVER_DISABLE was set
  (within its 24h TTL), which the alternate-leg gate still honors). Full
  revert requires unsetting `COLD_CLASS_PROVIDER` (and removing
  `VENICE_API_KEY`).

### Measurement (the 0a gate)

Production cold-class routing stays OFF until a ≥2-week prospective usage
window validates the burn economics. Per-dispatch measurement is
**default-off**:

- `TASK_USAGE_CAPTURE=1` must reach the CHILD env (task children inherit it;
  a non-task `pi -p` process with the var exported never emits — the
  emission requires a task identity, `TASK_HEARTBEAT=1` + nonce, round-2 P2).
  The child accumulates message_end usage across healthy turns and emits ONE
  `[task-usage]` stderr line at session_shutdown (nonce-authenticated;
  provider attribution from the CLI leg — a venice child never mislabels
  itself deepseek).
- The parent attaches `details.dispatchUsage` to the settled result whenever
  the child emitted (CAPTURE reached the child). `TASK_USAGE_LEDGER=1`
  (parent env) ADDITIONALLY appends the durable `event=dispatch-usage` row to
  `audit/provider-failover.jsonl` (the 0a window reads the ledger).
- A real venice dispatch appends an `event=venice-route` row to the same
  audit file (attributable credit burn without scraping session files).
  `venice-route` and `dispatch-usage` rows share the per-dispatch
  `dispatchId` (the TASK_HEARTBEAT_NONCE hex), so route rows and per-leg
  usage rows are joinable per dispatch.

### Registry

Venice is registered flash-ONLY in `pi-bootstrap/pi-config/models.json`
(`baseUrl https://api.venice.ai/api/v1`, `$VENICE_API_KEY`,
cost 0.14/0.28 input/output + 0.03 cacheRead, contextWindow 800000 — the
shipped clamp, moved 300000→800000 by the owner decision of 2026-10-31,
`docs/ops/cost-config-policy.md` §7.1). The
**#284 carve-out**: `COLD_CLASS_PROVIDER` is an operator override that applies
only to default-leg (flash) cache-cold reviewer/eval dispatches an operator has
explicitly opted in.

---

## 9. `models.json` credentials — a `$VAR` value is a REFERENCE, not a key (#3488)

`pi-bootstrap/pi-config/models.json` declares each provider's credential with pi's own
config-value syntax (`pi/docs/models.md` § "value resolution"):

| shape | meaning |
|---|---|
| `"$NAME"` / `"${NAME}"` | an environment reference — **pi resolves it at load** |
| `"${PREFIX}_${SUFFIX}"` | interpolation inside a larger literal |
| `"$$"` / `"$!"` | escapes, for a literal `$` / `!` |
| `"!cmd"` | a shell command |
| `"sk-…"` | a literal credential |
| `"${NOT-A-NAME}"`, `"pre$-x"`, `"sk-abc$"` | **MALFORMED** — a `$` pi degrades to a literal that names no variable |

**pi never sends the reference.** Measured on pi 0.85.1 (2026-11-05, fake provider on
127.0.0.1): with `DEEPSEEK_API_KEY` unset and no `auth.json` entry, `pi -p` answers
`No API key found for deepseek.` and makes **zero** requests; with the variable set the
request carries the resolved value. `auth.json` outranks the reference when both exist
(measured: `auth.json`'s key was sent). So the placeholder is *masked* on a box whose
`auth.json` carries that provider — and **not masked** on a box it does not, which is why
the same file behaves differently on a cell and on the operator's laptop.

**Any consumer that is not pi inherits none of that.** Reading
`providers.<p>.apiKey` out of the JSON and putting it in `Authorization: Bearer …` sends
the 17-character string `$DEEPSEEK_API_KEY` *as the key*; the provider answers
`401 … "Your api key … is invalid"`, which is indistinguishable from a revoked key, so the
natural remedy (re-login, rotate) is the wrong one and does not help.

Rules for anything in this repo that needs a provider credential:

1. **Use the ONE resolver** — `scripts/lib/models-api-key.py`. The full, runnable pattern
   (this is `provider-latency-tripwire.sh::resolve_key`, which is the reference implementation
   — copy it rather than re-deriving it):

   ```bash
   # a DIAGNOSTIC scratch, never a dependency: an unwritable $TMPDIR must not kill the caller
   # (under `set -euo pipefail` a bare `mktemp` does exactly that — #3488 review B4).
   TMP_WHY="$(mktemp "${TMPDIR:-/tmp}/my-sender.why.XXXXXX" 2>/dev/null)" || TMP_WHY=/dev/null
   WHY_DIR="$TMP_WHY"; [ "$TMP_WHY" = /dev/null ] && WHY_DIR=""
   # ⛔ guard the cleanup: an unguarded `rm -f "$TMP_WHY"` DELETES /dev/null on a root-run box
   trap '[ -n "$WHY_DIR" ] && rm -f "$WHY_DIR"' EXIT

   if ! key="$(python3 "$KEY_RESOLVER" --models "$MODELS_JSON" deepseek 2>"$TMP_WHY")"; then
     why="$(tr '\n' ' ' < "$TMP_WHY" 2>/dev/null | sed 's/[[:space:]]*$//')"
     log "SKIP no deepseek api key — ${why:-resolver exited non-zero without a diagnostic}"
   fi
   ```

   Exit 2 prints NOTHING on stdout and NAMES the reason on stderr —
   `no credential for provider "deepseek": … apiKey references $DEEPSEEK_API_KEY, which is
   UNSET — refusing to send the reference as a key`, and for the malformed class another
   named refusal (`… carries a `$` that is not a well-formed reference … Write `$$` where a
   literal `$` was meant`). A send-only-on-exit-0 `if ! …` is therefore the whole gate: there
   is no stdout to leak on a refusal.

   `--name` prints the env var name a provider's `apiKey` references (nothing for a
   literal, a `!command`, an absent provider or a missing file) — the "what do I have to
   provision" answer for a READER. It refuses a `!command` value rather than executing it.
   `provider-latency-tripwire.sh` and `deepseek-balance-watch.sh` both go through the
   resolver's value path; a hand-written `case "$ref" in \$*) skip ;;` is the shape this
   replaces, and it was both narrower (it missed `pre$-x`) and noisier (it called the
   reference a missing key).
2. **Report a config error as a config error.** A skip whose reason is "the variable is
   unset" is not an incident: log it by name, do not page, do not file an alert.
3. **A sync must never degrade a box.** `pi-bootstrap/lib/merge-models.py` keeps a live
   **literal** `apiKey` against a shipped *reference* (and names it:
   `kept 1 live LITERAL apiKey(s) …`). Shipped still wins in every other pairing, so a
   box that configures providers by environment sees no change. Without that exception a
   hand-set working key was silently replaced by `$VAR` on every `setup.sh` run — which is
   how a box ends up with "no API key" and an operator re-login that appears unrelated.
   The reference-vs-literal test it applies is **imported from the resolver**, not a second
   implementation: the two hand-written copies disagreed on 178 of 1,110 short values, and
   every disagreement destroyed a live credential (#3488 review B2).
4. **Never commit a literal credential** to `models.json`, and never commit a *bare* value
   that is neither a well-formed reference nor a literal. Both are gated by
   `pi-bootstrap/tests/test-models-apikey.sh`, and "well-formed" there means the resolver's
   own `classify()` — so the malformed-brace family (`${NOT-A-NAME}`, `${FOO`) is RED, not
   passed by a substring test.

**Why the references are not simply deleted from the shipped file:** they are the only
declarative env binding for the provider ids that pi does not have built in
(`qwen-tp`, `moonshot`, `venice` — measured: a custom id with no `apiKey` answers
`No API key found` even with its env var exported), and the *name* of the variable is what
the spawn gate provisions into a lane's pane (`scripts/orchestrator-harness/key-gate.sh`
`MODE=var`, `worker-terminal.sh::wt_provider_key_var`). Deleting them would trade a
recoverable misconfiguration for two lost capabilities.
