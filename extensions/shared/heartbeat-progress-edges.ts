/**
 * heartbeat-progress-edges.ts — the ONE declaration of what counts as progress (#1068).
 *
 * WHY THIS FILE EXISTS
 * --------------------
 * The input to every stall bound in this repo is a classification: which events
 * count as progress. Before this module that classification was declared
 * independently by each producer — the child clock in
 * `extensions/task-heartbeat.ts` (in-process pi events → `touchActivity()`) and
 * the parent's parsed-marker latches in `extensions/builtin-tools/index.ts`
 * (`everSawRealActivity` / `everSawMsg` / `everSawTool` / `firstActivityAt`) —
 * with the wire FORMAT drift-guarded (E14) but the edge SEMANTICS unasserted. A
 * new edge added to one side was silently absent from the other.
 *
 * THE INVARIANT IS *NOT* "THE TWO SIDES ARE EQUAL"
 * ------------------------------------------------
 * They legitimately differ, and this table records exactly how:
 *   · `session_start` advances the child's clock but `ready` deliberately does
 *     NOT latch real activity (a session that only started has not worked);
 *   · `turn_start` sets `everSawWork` but NOT `everSawRealActivity` — the #279
 *     footgun guard, recorded here as a DECLARED, ASSERTED exception rather than
 *     an in-code comment;
 *   · `tool_end` sets `everSawRealActivity` and resets the parent's stream age,
 *     but never sets `everSawWork`.
 * Encoding equality would have been wrong. Encoding EACH SIDE'S EFFECT PER EDGE
 * is the contract; the tests assert each side implements its row.
 *
 * WHAT IS CONSUMED WHERE
 * ----------------------
 *   · `extensions/task-heartbeat.ts` imports `ACTIVITY_EDGE_EVENTS`,
 *     `LIFECYCLE_EVENTS`, `CLOCK_RESET_EVENT` and the `ActivityEdge` type, and
 *     routes every clock advance through the declared edge name.
 *   · `extensions/builtin-tools/index.ts` derives `KNOWN_MARKER_KINDS` from
 *     `MARKER_KINDS` and `HeartbeatKillReason` from `HEARTBEAT_KILL_REASONS`.
 *   · `extensions/shared/heartbeat-progress-edges.test.ts` consumes `isActivityEdge`
 *     and `childRegisteredEvents` and asserts table ↔ source parity in BOTH
 *     directions, including the stall-term registry against its owner files.
 *
 * WHAT THIS FILE DOES NOT DO
 * --------------------------
 * It holds NO `stall_threshold` value. That bound is owned by #847
 * (`extensions/loop-enforcer/tier-config-parity.test.ts`, `STALL_THRESHOLD_SURFACES`);
 * `STALL_THRESHOLD` appears here only as a POINTER with `value: null`, and the
 * test asserts no registered term matching `/stall_?threshold/i` carries a value.
 *
 * ZERO-DEPENDENCY IMPORT CONTRACT: this module (and everything it imports) is
 * `node:*`-only, because the per-PR `ci.yml` `verify` job runs the shared suites
 * with NO `npm ci`.
 */

import { collectFiles, type ScanSpec, type StallTerm, type Exemption, type ProgressDriver } from "./declared-surface.js";
import * as path from "node:path";

// ── the progress-edge classification ────────────────────────────────────────

/** pi events that advance the child's stream-age clock (`touchActivity`). */
export const ACTIVITY_EDGE_EVENTS = [
  "turn_start",
  "turn_end",
  "tool_execution_start",
  "tool_execution_update",
  "tool_execution_end",
  "message_start",
  "message_update",
] as const;

/** pi lifecycle events the child registers — NOT activity/progress edges. */
export const LIFECYCLE_EVENTS = ["session_start", "session_shutdown"] as const;

export type ActivityEdge = (typeof ACTIVITY_EDGE_EVENTS)[number];
export type LifecycleEvent = (typeof LIFECYCLE_EVENTS)[number];

/**
 * The lifecycle event that RESETS the child clock (sets it to now without being
 * an activity edge — a session that merely started has not worked, which is why
 * its wire kind `ready` does not latch the parent's real-activity flag).
 *
 * NOTE: a reset is a CLOCK effect, distinct from "is a progress edge" —
 * `session_start` advances the clock (the child calls
 * `touchActivity(CLOCK_RESET_EVENT)`) while not being one of
 * `ACTIVITY_EDGE_EVENTS`. The two terms are not synonyms.
 */
export const CLOCK_RESET_EVENT = "session_start" as const;

/** The axes a registered term answers to. Declared so a typo cannot hide one. */
export const STALL_AXES = [
  "kill",
  "loop-exit",
  "gate",
  "reap",
  "retention",
  "hygiene",
  "heartbeat",
] as const;

export type StallAxis = (typeof STALL_AXES)[number];

/**
 * Registered terms whose NAMES are not in-family — camelCase accessors and
 * constants like `FIRST_OUTPUT_TIMEOUT_MS` whose name carries no stall/silence
 * family token (see `inFamily`). `scanDeclarations` never sees them, so neither
 * the reverse check nor the owners check can cover them. Listed explicitly so a
 * NEW out-of-family term FAILS the registry test instead of silently escaping
 * both directions.
 *
 * This list is NOT the only guard for these: every bound a DECLARED kill clause
 * names must also resolve to a registry entry (the clause→bound closure test),
 * which is what keeps `FIRST_OUTPUT_TIMEOUT_MS` and `DEFAULT_HARD_CAP_MS` — both
 * named only in clause prose — from drifting silently. What remains uncovered is
 * DISCLOSED, not detected: a brand-new out-of-family bound that NO clause names
 * and that nobody lists here is invisible to both scan directions. The tests can
 * only enforce `registered ⇒ in-family or listed here`; they cannot see a term
 * that was never registered at all.
 */
export const OUT_OF_FAMILY_TERMS = [
  "getSubagentBackstopFreshMs",
  "getToolStallMs",
  "getStreamStallMs",
  // #1030: camelCase (not `_MS`), so the name scan cannot see it — listed
  // deliberately, with its own value+behaviour pin in builtin-tools.test.ts.
  "resolveStreamStallMs",
  "getFirstMessageMs",
  "getFirstOutputTimeoutMs",
  "getTaskMaxDispatchMs",
  "getCutGapMs",
  "getEffectiveCutGapMs",
  "getCpuStallMs",
  // #5195: camelCase (not `_MS`), so the name scan cannot see it — listed
  // deliberately, with its own value+behaviour pin in builtin-tools.test.ts.
  "getProgressAgeMs",
  "getTaskBackstopMs",
  "FIRST_OUTPUT_TIMEOUT_MS",
  "DEFAULT_HARD_CAP_MS",
  // agent-infra#2229: the origination reader's in-flight/dead bound. No family token in `RUNNING`,
  // so the name scan cannot see it; listed deliberately, with its value pinned by the registration
  // above and its BEHAVIOUR pinned by origination-funnel.test.sh §5c (young ⇒ in flight, past the
  // bound ⇒ BLOCKED, unreadable `at=` ⇒ BLOCKED).
  "RUNNING_STALE_MIN",
  // agent-infra#3584: the in-cycle TRANSIENT retry's ATTEMPT cap. `inFamily` needs a family TOKEN
  // *and* a bound SUFFIX: the token is present (`REFRESH` contains `FRESH`), but `_ATTEMPTS` is not
  // in `SCAN_BOUND_SUFFIXES`, so the name scan cannot see it. Listed deliberately, with its value
  // pinned by the registration above and its BEHAVIOUR pinned by refresh-scout.test.sh §7
  // (b1) (3 attempts with the cap at 3, read off the invoke count), (b2) (cap=1 makes exactly one) and
  // (b6)+(b11) (a junk and an over-range value are both rejected by ONE guard).
  "REFRESH_RETRY_MAX_ATTEMPTS",
  // agent-infra#4165: the hourly hygiene pass's docker IMAGE age grace. `HYGIENE` is not a family
  // token, so the reverse name scan cannot see it even though `_HOURS` IS a bound suffix — listed
  // deliberately, with its value pinned by the registration above and its BEHAVIOUR pinned by the
  // hygiene suite (the argv is asserted whole, filters included, and a garbage value skips the verb).
  "HYGIENE_DOCKER_IMAGE_HOURS",
  "DEFAULT_MAX_DISPATCH_MS",
  // #1167: the merge rail's two surviving re-run bounds. Their shell symbols
  // carry no stall-family token (the STALLED threshold is now the DERIVED
  // per-shard bound, so the FLOOR and the fail-safe are the operator-reachable
  // constants). Listed deliberately, with their value pins in this registry and
  // their behaviour pinned by tests/admin-merge/run.sh §41.
  "RERUN_FLOOR",
  "FAILSAFE_RERUN_TIMEOUT",
  // #1500 Leg B: the dispatched child's default bash bound, and the getter that
  // resolves it. Neither name carries a stall-family TOKEN (`_S` IS a bound
  // suffix — `SCAN_BOUND_SUFFIXES` — but `inFamily` needs token AND suffix), so
  // the name scan cannot see them. `getToolTimeoutSeconds` is a FUNCTION and is
  // registered below as well, because every name in this list must also be a
  // registry entry.
  "DEFAULT_TOOL_TIMEOUT_S",
  "getToolTimeoutSeconds",
  // #2026: four of the five bounds behind the fleet supervisor's liveness table
  // (`scripts/lib/fleet-inventory.sh`). Their symbols' distinctive words
  // (`CONTROLLER`/`CADENCE`/`LANDER`/`JOB`) are none of them in
  // `SCAN_NAME_FAMILIES`, so `inFamily` cannot match them even though `_S` IS a
  // bound suffix — the name scan never sees them. Do NOT add those words to
  // `SCAN_NAME_FAMILIES` to "cover" them: the registration below is what covers
  // them, and widening the family list would silently pull in unrelated bounds.
  // The fifth, `FLEET_HEARTBEAT_LATE_S`, IS in-family (the `HEARTBEAT` token) and
  // is registered as such, which is how this file was found at all — the scan
  // found one declaration in it, not the file. Listed here so the whole table is
  // declared rather than half-covered: each is a real liveness bound with
  // seam-moving arms in `scripts/fleet-inventory.test.sh`.
  "FLEET_CONTROLLER_LATE_S",
  "FLEET_CADENCE_LATE_S",
  "FLEET_LANDER_BOUND_S",
  "FLEET_JOB_SLACK_S",
  // #1932 (review of PR #1949): the venv reaper's STATED free-disk floor. Its
  // name carries the `REAP` family TOKEN but `_MB` is not one of
  // `SCAN_BOUND_SUFFIXES`, so `inFamily` cannot see it and the reverse scan would
  // never demand the entry it now has. Registered deliberately rather than left
  // exempt: it bounds how much of the box the fleet may consume, and a bound only
  // the reaper knows about is invisible to the audit that exists to notice exactly
  // that. Value pinned by this registry's forward scan; BEHAVIOUR pinned by
  // `scripts/reap-lane-venvs.test.sh` §H (below the floor ⇒ `floor_ok=no` + exit 5;
  // unreadable `df` ⇒ `floor_ok=unknown`, never a pass).
  "REAP_VENV_FREE_FLOOR_MB",
] as const;

/** The wire marker vocabulary. Single source for the parent's `KNOWN_MARKER_KINDS`. */
export const MARKER_KINDS = [
  "ready",
  "tool_start",
  "tool_end",
  "turn_start",
  "turn_end",
  "tick",
  "session_end",
] as const;

export type MarkerKind = (typeof MARKER_KINDS)[number];

export function isActivityEdge(event: string): event is ActivityEdge {
  return (ACTIVITY_EDGE_EVENTS as readonly string[]).includes(event);
}

/** #783 §6.6 / #1505: the events the dispatch child registers that are not
 * activity or lifecycle edges — a `tool_call` handler (#1500 Leg B) mutates
 * `input.timeout` before a bash call runs and feeds no clock, so it belongs to
 * neither table. Declared here so `childRegisteredEvents()` stays the single
 * source of the child's registration set and the parity test keeps its bite. */
export const PREVENTION_EVENTS = ["tool_call"] as const;

/** Every `pi.on(...)` event the dispatch child registers. */
export function childRegisteredEvents(): string[] {
  return [...ACTIVITY_EDGE_EVENTS, ...LIFECYCLE_EVENTS, ...PREVENTION_EVENTS];
}

/**
 * One row: one classified edge (activity, lifecycle, or synthetic), and EACH
 * SIDE's declared effect on it.
 *
 * Field meanings (one falsifiable meaning each — no field is a label):
 *   advancesClock ........ child: `lastActivityAt = Date.now()`
 *   feedsToolUpdates ..... child: adds `toolCallId` to `updatedToolIds`, which
 *                          `computeToolUpdates` folds into the tick's
 *                          `tool_updates` field
 *   setsEverSawWork ...... parent: sets `everSawWork = true`. NOT a claim about
 *                          `everSawRealActivity` — the `tool-start` row sets
 *                          both, and the #279 guard is expressed by
 *                          `realActivity: false` on the `turn-start` row
 *                          (asserted as the ABSENCE of
 *                          `everSawRealActivity = true` in that arm)
 *   realActivity ......... parent: sets `everSawRealActivity = true` directly
 *   resetsStreamAge ...... parent: `state.streamAgeMs = 0`
 *   resetsToolAge ........ parent: `state.toolAgeMaxMs = 0`
 *   drivesToolUpdates .... parent: writes `state.toolUpdates` from the wire
 *   resetsToolUpdates .... parent: conditionally clears `state.toolUpdates`
 */
export interface ProgressEdge {
  id: string;
  /** The child pi event, or `null` for a synthetic row (the tick timer). */
  event: ActivityEdge | LifecycleEvent | null;
  /** True when the row has no pi event and must be excluded from the child loop. */
  synthetic: boolean;
  /** The wire marker kind emitted for this edge, if any. */
  wireKind: MarkerKind | null;
  advancesClock: boolean;
  /** Pre-condition on the child clock advance. */
  advancesClockCondition?: string;
  feedsToolUpdates: boolean;
  setsEverSawWork: boolean;
  realActivity: boolean;
  resetsStreamAge: boolean;
  resetsToolAge: boolean;
  drivesToolUpdates: boolean;
  resetsToolUpdates: boolean;
  /** The tick's conditional real-activity latch. */
  realActivityCondition?: string;
}

export const PROGRESS_EDGE_TABLE: readonly ProgressEdge[] = [
  {
    id: "session-start",
    event: "session_start",
    synthetic: false,
    wireKind: "ready",
    advancesClock: true,
    feedsToolUpdates: false,
    setsEverSawWork: false,
    realActivity: false,
    resetsStreamAge: false,
    resetsToolAge: false,
    drivesToolUpdates: false,
    resetsToolUpdates: false,
  },
  {
    id: "turn-start",
    event: "turn_start",
    synthetic: false,
    wireKind: "turn_start",
    advancesClock: true,
    feedsToolUpdates: false,
    // #279: the declared, asserted exception — everSawWork yes, everSawRealActivity no.
    setsEverSawWork: true,
    realActivity: false,
    resetsStreamAge: true,
    resetsToolAge: true,
    drivesToolUpdates: false,
    resetsToolUpdates: false,
  },
  {
    id: "turn-end",
    event: "turn_end",
    synthetic: false,
    wireKind: "turn_end",
    advancesClock: true,
    feedsToolUpdates: false,
    setsEverSawWork: false,
    realActivity: false,
    resetsStreamAge: true,
    resetsToolAge: true,
    drivesToolUpdates: false,
    resetsToolUpdates: false,
  },
  {
    id: "tool-start",
    event: "tool_execution_start",
    synthetic: false,
    wireKind: "tool_start",
    advancesClock: true,
    feedsToolUpdates: false,
    setsEverSawWork: true,
    realActivity: true,
    resetsStreamAge: false,
    resetsToolAge: false,
    drivesToolUpdates: false,
    resetsToolUpdates: true,
  },
  {
    id: "tool-update",
    event: "tool_execution_update",
    synthetic: false,
    // No marker of its own — it rides the tick's `stream_age_ms` / `tool_updates`.
    wireKind: null,
    advancesClock: true,
    feedsToolUpdates: true,
    setsEverSawWork: false,
    realActivity: false,
    resetsStreamAge: false,
    resetsToolAge: false,
    drivesToolUpdates: false,
    resetsToolUpdates: false,
  },
  {
    id: "tool-end",
    event: "tool_execution_end",
    synthetic: false,
    wireKind: "tool_end",
    advancesClock: true,
    feedsToolUpdates: false,
    // everSawRealActivity yes; everSawWork NO (it is latched only by tool_start / turn_start).
    setsEverSawWork: false,
    realActivity: true,
    resetsStreamAge: true,
    resetsToolAge: false,
    drivesToolUpdates: false,
    resetsToolUpdates: true,
  },
  {
    id: "message-start",
    event: "message_start",
    synthetic: false,
    wireKind: null,
    advancesClock: true,
    advancesClockCondition: 'message.role === "assistant"',
    feedsToolUpdates: false,
    setsEverSawWork: false,
    realActivity: false,
    resetsStreamAge: false,
    resetsToolAge: false,
    drivesToolUpdates: false,
    resetsToolUpdates: false,
  },
  {
    id: "message-update",
    event: "message_update",
    synthetic: false,
    wireKind: null,
    advancesClock: true,
    feedsToolUpdates: false,
    setsEverSawWork: false,
    realActivity: false,
    resetsStreamAge: false,
    resetsToolAge: false,
    drivesToolUpdates: false,
    resetsToolUpdates: false,
  },
  {
    id: "session-shutdown",
    event: "session_shutdown",
    synthetic: false,
    wireKind: "session_end",
    advancesClock: false,
    feedsToolUpdates: false,
    setsEverSawWork: false,
    realActivity: false,
    resetsStreamAge: false,
    resetsToolAge: false,
    drivesToolUpdates: false,
    resetsToolUpdates: false,
  },
  {
    id: "child-tick",
    event: null,
    synthetic: true,
    wireKind: "tick",
    advancesClock: false,
    feedsToolUpdates: false,
    setsEverSawWork: false,
    realActivity: false,
    resetsStreamAge: false,
    resetsToolAge: false,
    drivesToolUpdates: true,
    resetsToolUpdates: false,
    realActivityCondition: "toolsInFlight > 0 || turnSawMessage || turnSawTool",
  },
];

// ── kill reasons (the clause vocabulary) ────────────────────────────────────

/**
 * The `HeartbeatKillReason` members, each with the bound that drives it. The
 * union TYPE is derived from this list — a new clause cannot be added to the
 * parent without appearing here.
 */
export const HEARTBEAT_KILL_REASONS = [
  "zero-output",
  "silence-threshold",
  "stream-stall",
  "tool-silence",
  "tool-dead",
  "tool-stall",
  "first-message-stall",
  "max-dispatch",
  "cut",
  "no-progress",
] as const;

export type HeartbeatKillReasonName = (typeof HEARTBEAT_KILL_REASONS)[number];

/** clause → the bound constant that gates it. */
export const KILL_REASON_BOUNDS: Readonly<Record<HeartbeatKillReasonName, string>> = {
  "zero-output": "FIRST_OUTPUT_TIMEOUT_MS — the tier-1 deadline that populates the entry's `firstOutputTimeoutMs`",
  "silence-threshold": "HEARTBEAT_TIMEOUT_MS (T)",
  "stream-stall": "max(60 s, TASK_STREAM_STALL_MS) override (env), else max(60 s, DEFAULT_STREAM_STALL_MS) (S) — resolvable PER DISPATCH from the task tool's stream_stall_ms arg (#1030) via resolveStreamStallMs, 60 s floor on every path",
  // Shares S with stream-stall: one constant, two conditions. Naming them as one
  // term would be wrong; naming them as two unrelated bounds would be wrong too.
  "tool-silence": "max(60 s, TASK_STREAM_STALL_MS) override (env), else max(60 s, DEFAULT_STREAM_STALL_MS) (S) — same bound as stream-stall, different condition; the dispatch override (stream_stall_ms, #1030) moves this clause too. Since #5389 it fires CONJUNCTIVELY with C as well (positive no-progress evidence from the CPU channel), so `TASK_CPU_STALL_MS=0` stands it down too and at the shipped defaults the binding condition is max(S, C) = C",
  // #928: the CPU-liveness bound (C) for a SILENT in-flight tool. The effective
  // value is resolved by getCpuStallMs (env override, 60 s floor, blank → the
  // default — never disabled by a typo), and 0 is the explicit off switch.
  "tool-dead": "max(60 s, TASK_CPU_STALL_MS) override (env) — 0 = OFF (explicit off switch), else DEFAULT_CPU_STALL_MS = 30 min (C); effective bound resolved by getCpuStallMs. Fires conjunctively with S, so the binding condition is max(S, C) = C",

  // The EFFECTIVE bound is max(60 s, TASK_TOOL_STALL_MS) when the env override
  // is a positive finite number; otherwise max(60 s, fraction × cap). Recording
  // only the fraction would let the bound move through a path the registry
  // cannot see, and omitting the 60 s floor would record a bound that does not
  // exist (#1068 review; the same shape PR #873 / #991 caught).
  "tool-stall": "max(60 s, TASK_TOOL_STALL_MS) override (env), else max(60 s, TASK_TOOL_STALL_FRACTION × effective hard cap from DEFAULT_HARD_CAP_MS) (L) — floored further by HEARTBEAT_TIMEOUT_MS while no turn is active",
  "first-message-stall": "max(60 s, TASK_FIRST_MESSAGE_MS) override (env), else max(60 s, DEFAULT_FIRST_MESSAGE_MS) (M) — then load-scaled and latched at the dispatch site",
  "max-dispatch": "max(60 s, TASK_MAX_DISPATCH_MS) override (env), else OFF — DEFAULT_MAX_DISPATCH_MS = 0 disables the cap (D)",
  // #5195: the ONLY progress-keyed bound. Not load-scaled and not latched — a
  // bound that WIDENS is how the class this clause catches escaped every other
  // clause, so widening is exactly what it must not do. 0 = explicit off.
  "no-progress": "max(60 s, 3 × the effective heartbeat interval, TASK_PROGRESS_AGE_MS) override (env) — 0 = OFF (explicit off switch, never a typo), else DEFAULT_PROGRESS_AGE_MS (45 min), both floored at the REPORTING CADENCE (the parent can only see progress when the child reports it, and the tick interval is operator-settable to 300 s). Deliberately NOT load-scaled and NOT latched; measured against PROGRESS (a completed unit of work or content-grounded child progress), never against elapsed dispatch time",
  "cut": "getEffectiveCutGapMs() / getCutGapMs() / TASK_HEARTBEAT_CUT_GAP_MS",
};

// ── independent drivers of "what counts as progress" ───────────────────────

/**
 * Every implementation that classifies progress, registered so the declaration
 * covers all of them. A driver that does NOT consume the shared classification
 * must state why (checked by `driverViolations`).
 */
export const PROGRESS_DRIVERS: readonly ProgressDriver[] = [
  {
    id: "child-clock",
    owner: "extensions/task-heartbeat.ts",
    mechanism: "in-process pi events → touchActivity() → stream_age_ms on the wire",
    sharesDeclaration: true,
  },
  {
    id: "parent-latches",
    owner: "extensions/builtin-tools/index.ts",
    mechanism: "parsed child marker kinds → everSawRealActivity/everSawMsg/everSawTool/firstActivityAt",
    sharesDeclaration: true,
  },
  {
    id: "child-content-progress",
    owner: "extensions/task-heartbeat.ts",
    mechanism:
      "assistantMessageEvent content inspection → `progress=<0|1>` on the tick; the parent stamps lastProgressAt from it (and from a parsed tool_end)",
    sharesDeclaration: false,
    reason:
      "#5195 — this is deliberately a SECOND, independent classifier, and it does NOT consume the edge table above. The edge table answers 'which pi events are LIFE SIGNS' (and every edge advances the child's activity clock). This driver answers a different question — 'did a unit of work COMPLETE, or did the model produce real CONTENT' — and it must NOT share the life-sign table, because sharing it is the bug: a tick/life-sign-only classification is forgeable by a process that is alive but doing nothing, which is exactly how the empty-turn loop and the drip stream escaped all nine existing clauses. Registered here so the divergence is DECLARED rather than accidental (the #1068 discipline: a driver that does not share the classification must say why).",
  },
  {
    id: "checkpoint-gate",
    owner: "extensions/sequence-enforcer/index.ts",
    mechanism: "wall-clock since the current checkpoint step last advanced",
    sharesDeclaration: false,
    reason:
      "gate axis: the input is checkpoint-step progress, not agent activity; it shares the stall vocabulary via this registry but not the edge classification.",
  },
  {
    id: "loop-exit",
    owner: "extensions/loop-enforcer/termination.ts",
    mechanism: "issue-fingerprint recurrence ratio between review cycles",
    sharesDeclaration: false,
    reason:
      "loop-exit axis: a fingerprint-recurrence ratio over cycles, not a time-since-progress clock; the value is owned by #847 and referenced here only as a pointer.",
  },
  {
    id: "fleet-reaper",
    owner: "scripts/pi-reap-idle.sh",
    mechanism: "process probe + pi session-JSONL last-entry age + cmux lifecycle veto",
    sharesDeclaration: false,
    reason:
      "reap axis: the input is a filesystem/process probe of a live session, not an in-session event stream; it cannot consume an in-process edge table.",
  },
  {
    id: "measurement-lane",
    owner: "scripts/time-to-first-activity-sweep.ts",
    mechanism: "session-log forensics (T0 = session event, first assistant message with content, first toolCall)",
    sharesDeclaration: false,
    reason:
      "measurement-only lane (#282): T0 is derived from persisted session JSONL, a different input shape; it must not share the child clock's implementation, only this declaration.",
  },
];

// ── the stall-term registry ─────────────────────────────────────────────────

const SCAN_OWNER = "extensions/shared/heartbeat-progress-edges.test.ts (forward assertion)";
const E14_PIN = "extensions/builtin-tools/builtin-tools.test.ts literal pin";
const SUBAGENT_PARITY = "extensions/subagent/subagent-parity.test.ts literal pin";
const SUBAGENT_TEST = "extensions/subagent/index.test.ts value+behaviour pin";
const BT_TEST = "extensions/builtin-tools/builtin-tools.test.ts value+behaviour pin";
const NONE = "declared and asserted by this registry (was unguarded before #1068)";
const FLEET_SUITE =
  "scripts/fleet-inventory.test.sh §9t (heartbeat, controller, cadence, job-slack) + §9e (lander) — each of these five seams moved on its own, BOTH directions, so a row can only flip because the BOUND moved and not because an age tripped any bound; this registry's forward check pins the VALUE";

/**
 * The stall / liveness / staleness bound vocabulary, with each term's owner
 * file(s), the fragment of its declaration line that carries the value, and who
 * guards it TODAY. `value: null` means the value is not a local literal: a
 * POINTER to another guard, DERIVED from other bounds, or resolved by a FUNCTION
 * (an env override). Its presence is still asserted, in declaration shape.
 *
 * SCOPE — what the two scan directions can and cannot see. The reverse scan
 * matches NAMES (`inFamily`), so a bound whose name carries no family token is
 * invisible to it unless it is registered in `OUT_OF_FAMILY_TERMS`. Two guards
 * keep that from being silent: (a) every bound a DECLARED kill clause names must
 * resolve to a registry entry (the clause→registry closure test), and (b) every
 * name listed in `OUT_OF_FAMILY_TERMS` must be registered in both directions.
 * What remains uncovered is DISCLOSED: a brand-new out-of-family bound that no
 * clause names and nobody registers is not detected. This registry is a
 * maintained vocabulary with a drift gate, not a proof of completeness.
 */
export const STALL_TERM_REGISTRY: readonly StallTerm[] = [
  // — kill axis: child heartbeat protocol —
  {
    name: "HEARTBEAT_INTERVAL_MIN_MS",
    owners: ["extensions/builtin-tools/index.ts", "extensions/task-heartbeat.ts"],
    value: "= 5_000;",
    axis: "kill",
    guardedBy: E14_PIN,
    note: "declared in BOTH the child and the parent — the duplicate E14 keeps equal",
  },
  {
    name: "HEARTBEAT_INTERVAL_MAX_MS",
    owners: ["extensions/builtin-tools/index.ts", "extensions/task-heartbeat.ts"],
    value: "= 300_000;",
    axis: "kill",
    guardedBy: E14_PIN,
  },
  {
    name: "DEFAULT_HEARTBEAT_INTERVAL_MS",
    owners: ["extensions/builtin-tools/index.ts", "extensions/task-heartbeat.ts"],
    value: "= 30_000;",
    axis: "kill",
    guardedBy: E14_PIN,
  },
  {
    name: "HEARTBEAT_TIMEOUT_MS",
    owners: ["extensions/builtin-tools/index.ts"],
    value: "|| 1_800_000",
    axis: "kill",
    guardedBy: NONE,
    note: "the `silence-threshold` clause bound (T); configurable via TASK_HEARTBEAT_TIMEOUT_MS",
  },
  // — kill axis: task-path bounds —
  {
    name: "DEFAULT_STREAM_STALL_MS",
    owners: ["extensions/builtin-tools/index.ts"],
    value: "= 1_200_000;",
    axis: "kill",
    guardedBy: NONE,
    note: "S — gates BOTH stream-stall and tool-silence; the EFFECTIVE bound is resolved by getStreamStallMs (a positive finite env override, else the default; FAIL-CLOSED, 60 s floor), or PER DISPATCH by resolveStreamStallMs (#1030)",
  },
  {
    name: "DEFAULT_TOOL_STALL_MS",
    owners: ["extensions/builtin-tools/index.ts"],
    value: "= 21_600_000;",
    axis: "kill",
    guardedBy: E14_PIN,
    note: "FROZEN 6h; the subagent backstop derives from it",
  },
  {
    name: "TASK_TOOL_STALL_FRACTION",
    owners: ["extensions/builtin-tools/index.ts"],
    value: "= 2 / 3;",
    axis: "kill",
    guardedBy: SUBAGENT_PARITY,
    note: "L is DERIVED: max(60 s, fraction × effective hard cap) — SUPERSEDED by the TASK_TOOL_STALL_MS env override when that is positive finite; BOTH paths floor at 60 s (see getToolStallMs)",
  },
  {
    name: "DEFAULT_FIRST_MESSAGE_MS",
    owners: ["extensions/builtin-tools/index.ts"],
    value: "= 300_000;",
    axis: "kill",
    guardedBy: NONE,
    note: "M — before #1068 only self-compared, so any value passed; the EFFECTIVE bound is resolved by getFirstMessageMs (env override, 60 s floor)",
  },
  {
    name: "DEFAULT_BACKSTOP_MARGIN_MS",
    owners: ["extensions/builtin-tools/index.ts", "extensions/subagent/index.ts"],
    value: "= 1_800_000;",
    axis: "kill",
    guardedBy: E14_PIN,
    note: "30 min over the frozen tool-stall bound",
  },
  {
    name: "DEFAULT_SUBAGENT_BACKSTOP_MARGIN_MS",
    owners: ["extensions/subagent/index.ts"],
    value: "= 900_000;",
    axis: "kill",
    guardedBy: SUBAGENT_PARITY,
  },
  {
    name: "HEARTBEAT_MS",
    owners: ["extensions/subagent/index.ts", "extensions/slack-bridge/socket-mode.ts"],
    value: "= 30_000;",
    axis: "heartbeat",
    guardedBy: NONE,
    note: "liveness CADENCE, not a stall bound: the subagent keep-alive emission interval and the slack-bridge socket keepalive. Two INDEPENDENT intervals that happen to share a name and a value. The shared forward assertion is deliberate — if either moves, this registry must be updated together (if they should diverge, split this into two terms with separate notes).",
  },
  // — loop-exit axis (pointer: #847 owns the value) —
  {
    name: "STALL_THRESHOLD",
    owners: ["extensions/loop-enforcer/termination.ts"],
    value: null,
    axis: "loop-exit",
    guardedBy: "extensions/loop-enforcer/tier-config-parity.test.ts (#847 STALL_THRESHOLD_SURFACES, 7 surfaces)",
    note: "POINTER ONLY — this registry deliberately holds no `stall_threshold` value",
  },
  // — hygiene axis: the lane's merge-phase marker (#2029) —
  {
    name: "_PHASE_AGE",
    owners: ["scripts/orchestrator-harness/chain-merge.sh"],
    value: null,
    axis: "hygiene",
    guardedBy:
      "scripts/orchestrator-harness/chain-merge-verdict.test.sh (case 4b: a marker older than the lane's wall limit is called STALE, reviewed immediately and removed) + this registry's presence check",
    note: "DERIVED, not a bound: the age in SECONDS of state/lanemerge-<PR>.phase, computed as now minus the epoch the marker itself carries. It belongs in this vocabulary because it answers a staleness question ('is this marker still a claim about the present'), but there is no local literal for the forward check to pin — the value is a subtraction of a value read at runtime — hence `value: null`. Its partner `_PHASE_STALE_AFTER` is the comparison bound and is deliberately NOT registered: it is not a local literal either (it is `LANE_TIMEOUT + 60s`, a pointer to the lane's own declared wall clock), and registering a pointer-to-a-pointer would imply an independence that does not exist.",
  },
  // — gate axis —
  {
    name: "WALL_CLOCK_STALL_MS",
    owners: ["extensions/sequence-enforcer/index.ts"],
    value: "= 5 * 60 * 1000;",
    axis: "gate",
    guardedBy: NONE,
    note: "checkpoint park trigger — parks state, kills nothing",
  },
  {
    name: "RERUN_FLOOR",
    owners: ["scripts/admin-merge.sh"],
    value: "${ADMIN_MERGE_RERUN_FLOOR:-1200}",
    axis: "gate",
    guardedBy: NONE,
    note: "the merge gate's re-run bound FLOOR (#1167): the bound is max(FLOOR, 2 × max(green duration) for the shard), and that DERIVED per-shard bound is the rail's ONLY STALLED threshold — a remote run exposes no within-job activity signal, so there is no second window to order against it. The FLOOR only ever RAISES a bound, so it cannot false-block a healthy run. Env seam ADMIN_MERGE_RERUN_FLOOR; shipped default 1200 s; behaviour pinned by tests/admin-merge/run.sh §41.",
  },
  {
    name: "FAILSAFE_RERUN_TIMEOUT",
    owners: ["scripts/admin-merge.sh"],
    value: "${ADMIN_MERGE_RERUN_TIMEOUT_FALLBACK:-3900}",
    axis: "gate",
    guardedBy: NONE,
    note: "the merge gate's derivation FAIL-SAFE (#1167): the bound used when the per-shard derivation is unavailable. The shipped default (3900 s) is deliberately well above RERUN_FLOOR's 1200, because a derivation that failed must never produce a SMALL bound. Env seam ADMIN_MERGE_RERUN_TIMEOUT_FALLBACK; behaviour pinned by tests/admin-merge/run.sh §41.",
  },
  {
    name: "QUEUE_STUCK_AFTER_S",
    owners: ["scripts/ci_runner_gate.sh"],
    value: "${CI_GATE_QUEUE_STUCK_AFTER_S:-1800}",
    axis: "gate",
    guardedBy:
      "scripts/ci_runner_gate.test.sh (#2904: a stalled queue takes the fallback path, a deep-but-serving queue and a young queue take NO action, an unreadable floor exits 2, plus the age-only mutant that proves the conjunction is load-bearing) + this registry's forward check pins the shipped default",
    note: "the CI runner gate's ABSORPTION floor (agent-infra#2904): how long a QUEUED run may wait while NOTHING is executing before GitHub-hosted is called unhealthy and the gate takes its own existing fallback path. The clock is QUEUE WAIT — `now - created_at` of a still-queued run — NOT run duration: `run_started_at` is not a dispatch marker for a queued run (measured, run 40508520800: created 13:01:55Z, run_started_at 13:01:55Z, first job dispatched 13:23:59Z). Shipped default 1800 s, drawn from the same repo's own measurements: 12,624 of 13,000 sampled runs waited 0 s, and the longest gap between run starts while runs were still being created was 920 s. ⛔ IT IS DELIBERATELY NOT NAMED `*_STALL_THRESHOLD`: that phrase is #847's single authority, and the boundary test above refuses a term carrying `/stall_?threshold/i` WHILE holding a value here — this bound is owned HERE, so the honest option is a name the reverse scan can still see (`STUCK` is a declared family token, `_S` a declared bound suffix) and a registered value, not a `value: null` pointer that would falsely claim #847 owns it.",
  },
  // — reap axis (interactive session reaper) —
  {
    name: "REAP_IDLE_HOURS",
    owners: ["scripts/pi-reap-idle.sh"],
    value: "${REAP_IDLE_HOURS:-24}",
    axis: "reap",
    guardedBy: NONE,
    overrides: ['REAP_IDLE_HOURS="$2"', "10#${REAP_IDLE_HOURS}"],
    note: "the owner re-assigns it twice more (a `--hours` CLI override, then a base-10 coercion) — both lines are recorded so a third assignment cannot shadow the default unnoticed",
  },
  {
    name: "REAP_STUCK_HOURS",
    owners: ["scripts/pi-reap-idle.sh"],
    value: null,
    axis: "reap",
    guardedBy: NONE,
    overrides: ['REAP_STUCK_HOURS="$2"', "REAP_IDLE_HOURS * 3", "10#${REAP_STUCK_HOURS}"],
    note: "DERIVED: defaults to 3× REAP_IDLE_HOURS, resolved at runtime; the three further assignments are the CLI override, the derivation and the coercion",
  },
  {
    name: "CR_MIN_AGE",
    owners: ["scripts/orchestrator-harness/claim-reaper.sh"],
    value: "=10800",
    axis: "reap",
    guardedBy: NONE,
    overrides: ['CR_MIN_AGE="${1:-}"'],
    note: "#2246 — the age FLOOR below which a claim is never released however dead its holder looks (default 10800 s). It is the belt that makes holder-absence evidence a FLOOR rather than a proof: `claim-reaper.sh` releases nothing on age alone (`TOO-YOUNG` is a verdict), and this floor is what bounds the damage when an absence probe is wrong. ⛔ IT IS A BELT, NOT THE LONGEST LEASE AND NOT `CLAIM_ISSUE_TTL` (this note said '10800 s = CLAIM_ISSUE_TTL, the longest shipped lease', which was already the wrong equality and is false at every shipped value now): `CLAIM_ISSUE_TTL` is 48000 s since agent-infra#4034, and `CR_MIN_AGE` deliberately did not follow the leases up — it only ever RELEASES on positive holder-absence evidence, so it may sit below them. The `--min-age` flag re-assigns it, so both lines are recorded. Only a magnitude of at most 18 digits is accepted (`cr_int`), because an overflowing bound makes `[ -lt ]` ERROR and an errored test is FALSE — the gate would fail OPEN. Behaviour pinned by scripts/orchestrator-harness/claim-reaper.test.sh case A (a young claim is TOO-YOUNG and survives `--release`) and case E (an overflowing `--min-age` is refused, exit 3).",
  },
  {
    name: "REAP_GRACE_SECONDS",
    owners: ["scripts/pi-reap-idle.sh"],
    value: "${REAP_GRACE_SECONDS:-5}",
    axis: "reap",
    guardedBy: NONE,
    note: "post-signal settle grace before the survivor re-check",
  },
  {
    name: "REAP_MAX_HOURS",
    owners: ["scripts/pi-reap-idle.sh"],
    value: "${REAP_MAX_HOURS:-1000000}",
    axis: "reap",
    guardedBy: NONE,
    overrides: ["10#${REAP_MAX_HOURS}"],
  },
  {
    name: "REAP_LOCK_STALE_SECONDS",
    owners: ["scripts/pi-reap-idle.sh"],
    value: "${REAP_LOCK_STALE_SECONDS:-1800}",
    axis: "reap",
    guardedBy: NONE,
  },
  // — reap axis: the ORPHAN reaper (scripts/pi-reap-orphans.sh, #1862). The
  //   reverse scan found FIVE the moment the reaper was versioned, exactly as it
  //   did for the heartbeat bounds in #1552; the SIXTH, the active-CPU floor,
  //   ends in `_CENTISECONDS`, which the suffix set did not carry until #1863 —
  //   it was invisible to the name scan, not absent. Registered rather than
  //   exempted: each IS a real liveness bound governing whether a candidate may
  //   be signalled. The two properties the issue requires live here and in the
  //   ancestry gate: an ACTIVE CPU advance (never a PARKED test, cf. #1343) on an
  //   AGE FLOOR, and a POSITIVE human-ancestry refusal.
  {
    name: "REAP_ORPHAN_SAMPLE_SECONDS",
    owners: ["scripts/pi-reap-orphans.sh"],
    value: "${REAP_ORPHAN_SAMPLE_SECONDS:-3}",
    axis: "reap",
    guardedBy: NONE,
    overrides: ['REAP_ORPHAN_SAMPLE_SECONDS="$2"'],
    note: "the two-`ps`-snapshot window the CPU-time delta is measured over; the second assignment is the `--sample-seconds` CLI override",
  },
  {
    name: "REAP_ORPHAN_MIN_CPU_CENTISECONDS",
    owners: ["scripts/pi-reap-orphans.sh"],
    value: "${REAP_ORPHAN_MIN_CPU_CENTISECONDS:-1}",
    axis: "reap",
    guardedBy: NONE,
    overrides: ['REAP_ORPHAN_MIN_CPU_CENTISECONDS="$2"'],
    note: "the ACTIVE-CPU floor: cpu-time must advance by at least this many CENTISECONDS across the sample window (1 = any measurable advance; 100 = one CPU-second). CPU time stays in centiseconds because `ps -o time` prints MM:SS.ss and integer-second truncation read a sustained 10%-of-a-core leak as 0 -> 0 (`cpu-idle`). The `--min-cpu-centiseconds` CLI override is the second assignment.",
  },
  {
    name: "REAP_ORPHAN_MIN_ELAPSED_SECONDS",
    owners: ["scripts/pi-reap-orphans.sh"],
    value: "${REAP_ORPHAN_MIN_ELAPSED_SECONDS:-60}",
    axis: "reap",
    guardedBy: NONE,
    overrides: ['REAP_ORPHAN_MIN_ELAPSED_SECONDS="$2"'],
    note: "the AGE FLOOR: a process younger than this is never signalled (the leak class outlives its harness by minutes, and a fresh reparented child is still being set up). Active-CPU advance is the other half of the pair — a PARKED process is never a candidate (#1343).",
  },
  {
    name: "REAP_ORPHAN_TERM_GRACE_SECONDS",
    owners: ["scripts/pi-reap-orphans.sh"],
    value: "${REAP_ORPHAN_TERM_GRACE_SECONDS:-5}",
    axis: "reap",
    guardedBy: NONE,
    note: "post-SIGTERM settle grace before the re-probe escalates to SIGKILL; a death that cannot be re-verified counts as STILL ALIVE",
  },
  {
    name: "REAP_ORPHAN_BUDGET_SECONDS",
    owners: ["scripts/pi-reap-orphans.sh"],
    value: "${REAP_ORPHAN_BUDGET_SECONDS:-300}",
    axis: "reap",
    guardedBy: NONE,
    note: "the pass wall-clock budget: classification stops and DEFERS the remainder rather than holding the host it exists to unload",
  },
  // — reap axis: the LANE test-DB container reaper (scripts/orchestrator-harness/lane-container-reap.sh,
  //   #4435). Its `ci` population is proved gone by monotonic `Runner.Worker` causality — a container
  //   created before EVERY live worker started cannot be in use by one — and the margin below is the
  //   clock slack that comparison allows. It is a real liveness bound (it decides whether a 2 GB
  //   container is deleted), so a second, silent copy of it would be a second deletion policy.
  {
    name: "REAP_CI_CLOCK_MARGIN_S",
    owners: ["scripts/orchestrator-harness/lane-container-reap.sh"],
    value: "${REAP_CI_CLOCK_MARGIN_S:-60}",
    axis: "reap",
    guardedBy:
      "scripts/orchestrator-harness/lane-container-reap.test.sh — CI worker clock-margin boundary assertions (created == oldest_worker_start - margin still KEEPS; one second earlier reaps), plus the octal-looking `08` arm that proves the arithmetic is decimal",
    note: "#4435 — seconds of slack between a `Runner.Worker` START (derived from `ps etime=`) and a CI container's `{{.Created}}` when deciding the container has no owner. One declaration, no overrides: the margin is used through `$(( oldest - 10#$REAP_CI_CLOCK_MARGIN_S ))` and validated as an integer at startup, because a non-numeric value would error in bash arithmetic and an errored `[ -lt ]` is FALSE — i.e. it would fail OPEN and delete a container a live worker owns. Both reads are separated by a docker call and a ps call, which is why an exact comparison is not available.",
  },
  {
    name: "REAP_ORPHAN_LOCK_STALE_SECONDS",
    owners: ["scripts/pi-reap-orphans.sh"],
    value: "${REAP_ORPHAN_LOCK_STALE_SECONDS:-1800}",
    axis: "reap",
    guardedBy: NONE,
    note: "how old a reaper lock must be before a DEAD owner's lock is broken; a LIVE owner holds it outright whatever the directory age",
  },
  {
    name: "LANE_BACKSTOP_S",
    owners: ["scripts/orchestrator-harness/spawn-gate.sh"],
    value: "${LANE_BACKSTOP_S:-36000}",
    axis: "kill",
    overrides: ["LANE_BACKSTOP_S=36000"],
    guardedBy:
      "scripts/orchestrator-harness/lane-bound.test.sh (i0) — the backstop is ABOVE the progress allowance, spawn-gate.sh EXPORTS it, and the consumers that outlive a lane (ai-drainer.sh, chain-merge.sh, pr-doctor.py's PRD_SPAWN_BACKSTOP_S) resolve the same number; the bound itself is DRIVEN through run_agent by (h)/(h3)",
    note: "agent-infra#2888 — the ONE absolute backstop for a dispatch lane, in seconds, consumed by lane.sh, fix-one.sh and nonblocking-dispatch.sh. It is deliberately not the PRIMARY bound: lane-bound.sh's 2700 s PROGRESS allowance decides wedged-vs-slow, and this number must sit strictly ABOVE it or the backstop pre-empts the bound it is supposed to back up — the shipped pair was wall 2400 < allowance 2700, which is precisely how a flat 40-minute cap came to censor ≥50% of repair lanes at their median. ⛔ IT IS NO LONGER PROVISIONAL (agent-infra#4034): 7200 → 36000, MEASURED 2026-11-12 on `pi-cell-4` over 2,033 lane logs — 20 `exceeded-wallclock` vs 2 `stalled`, 12 of the 20 with `silent=0s` and 12 with `cpu_delta_cs > 0`, i.e. the backstop was ending lanes the progress rule said were still working. Its derived leases moved in the same commit (#2888: raise `CLAIM_TTL_MAX`/`CLAIM_ISSUE_TTL` with it, or a peer reads a live claim as expired). Registered here because a NEW stall bound must not land unregistered: the reverse scan is the only thing that makes a second, silent threshold visible.",
  },
  {
    name: "IDLE_BOUND_S",
    owners: ["scripts/orchestrator-harness/lane-merge.sh"],
    value: "${LANE_BOUND_IDLE_S:-2700}",
    axis: "kill",
    overrides: ["IDLE_BOUND_S=2700"],
    guardedBy: NONE,
    note: "#3584 — lane-merge.sh's own view of lane-bound.sh's IDLE progress allowance (2700 s). It is READ and it decides a kill twice over: it caps the check wait when no watchdog-visible heartbeat target exists (an uncapped wait is TERMed as `stalled` with NO verdict, which is strictly worse than any hand-off), and it caps each `--watch` chunk, since a watch chunk writes no heartbeat and a sequence longer than this is killed with nothing written. Registered rather than exempted because the reverse scan is the only thing that stops a second, silent copy of the 2700 s appearing in the harness — this declaration landed with the #3584 watchdog cap and red `verify` until it was listed here. `guardedBy: NONE` is deliberate, not a gap, and for the same reason its lane-bound sibling records it: every suite that exercises this bound drives the ENV spelling `LANE_BOUND_IDLE_S`, which never names the bare symbol, so citing one here would be exactly the misattribution the citation test refuses — the two fields would then disagree about which is lying. The value and the declaration COUNT (two, hence the override above: the 2700 default and the `is_limit` fallback on the same line) are pinned by this registry's own forward check.",
  },
  {
    name: "REAP_MIN_S",
    owners: ["scripts/orchestrator-harness/cloud-cell-doctor.sh"],
    value: "${REAP_MIN_S:-2700}",
    axis: "reap",
    guardedBy:
      "scripts/orchestrator-harness/cloud-cell-doctor.test.sh §reap — a lane younger than the floor is NOT killed, and one past it is; the value is asserted by THIS registry's forward check, since the suite drives its own REAP_MIN_S in the environment",
    note: "how long a worker lane must have been idle before the cell's reap role may kill it (45 min). The cell reaps on a schedule, so the floor is what stops a scheduled pass from killing a lane that is merely between tool calls — the same class `REAP_IDLE_HOURS` bounds for the interactive reaper, at the far shorter cadence a cloud cell runs at.",
  },
  {
    name: "REAP_SAMPLE_S",
    owners: ["scripts/orchestrator-harness/cloud-cell-doctor.sh"],
    value: "${REAP_SAMPLE_S:-15}",
    axis: "reap",
    guardedBy:
      "scripts/orchestrator-harness/cloud-cell-doctor.test.sh §reap — the two-observation gate: a lane that is BUSY on the second sample is not reaped, and an unreadable first sample is cannot-verify rather than dead",
    note: "the spacing between the reap role's two observations of a candidate lane's CPU. Two samples are what separate an idle lane from one that is mid-command (a single snapshot cannot), so this is the width of that gate — NOT a bound on how long work may take.",
  },
  {
    name: "REAP_DOCKER_BUILDX_MIN_AGE_SECONDS",
    owners: ["scripts/reap-docker.sh"],
    value: "${REAP_DOCKER_BUILDX_MIN_AGE_SECONDS:-14400}",
    axis: "reap",
    guardedBy:
      "scripts/reap-docker.test.sh — case A (an AGED builder is reaped, the YOUNG one beside it is KEPT by name at this floor) plus its mutant, which deletes the comparison and reaps the young builder",
    note: "#4165 — how old an ORPHANED `buildx_buildkit_builder-*` container must be before `class=docker` may `docker rm -f` it (4 h). Deliberately NOT named `MIN_AGE`: that symbol is `lane-container-reap.sh`'s and one name for two delete policies is how they come to disagree. It is the class's primary proof that a builder is abandoned — an entry created seconds ago is exactly what a LIVE build looks like in the gap between two calls — which is why a `0` value is REFUSED at startup rather than honoured (`age >= 0` would delete the gate itself).",
  },
  {
    name: "REAP_DOCKER_VOLUME_MIN_AGE_SECONDS",
    owners: ["scripts/reap-docker.sh"],
    value: "${REAP_DOCKER_VOLUME_MIN_AGE_SECONDS:-14400}",
    axis: "reap",
    guardedBy:
      "scripts/reap-docker.test.sh — case D (default-armed BuildKit volume cleanup, --no-volumes disarm, and >=23.0 version gate) and case I (a dangling NAMED volume that is not BuildKit state is never touched, with its mutation)",
    note: "#4165 — the same 4 h floor for a dangling `buildx_buildkit_*_state` VOLUME. Volume cleanup defaults ON (`REAP_DOCKER_VOLUMES=1`; disarm via `--no-volumes` or `REAP_DOCKER_VOLUMES=0`) and strictly targets BuildKit state + ≥23.0 anonymous prune (`is_protected_name` and prefix match keep service volumes intact); a `0` here is refused for the same reason as the container floor.",
  },
  {
    name: "REAP_DOCKER_IMAGE_MIN_AGE_HOURS",
    owners: ["scripts/reap-docker.sh"],
    value: "${REAP_DOCKER_IMAGE_MIN_AGE_HOURS:-48}",
    axis: "reap",
    guardedBy:
      "scripts/reap-docker.test.sh — case E (`reclaimed_any` is PARSED from docker's own `Total reclaimed space:` / BuildKit `Total:` figures, both directions) and case D (a `--dry-run` reaches no prune verb at all)",
    note: "#4165 — the `until=` grace on `docker image prune -af`, so a concurrent CI job's just-pulled image is not eligible the moment its container exits. 48 h is the SAME window `cloud-cell-doctor.sh`'s hourly hygiene now uses (`HYGIENE_DOCKER_IMAGE_HOURS`) — one policy, two executors, so the hourly doctor cannot undo what the reaper's grace period protects. The `label!=ci.persist=true` filter travels with it and is asserted on the argv.",
  },
  {
    name: "REAP_DOCKER_CACHE_MIN_AGE_HOURS",
    owners: ["scripts/reap-docker.sh"],
    value: "${REAP_DOCKER_CACHE_MIN_AGE_HOURS:-48}",
    axis: "reap",
    guardedBy:
      "scripts/reap-docker.test.sh — case E, whose BuildKit fixture is the tab-separated `Total:\t1.45GB` form this verb emits, plus the mutant that removes that arm (a real build-cache reclaim then reads as 0B)",
    note: "#4165 — the `until=` grace on `docker builder prune -af`. BuildKit's own output shape (`Total:\t<size>`, a real TAB) is why the parser accepts it alongside `Total reclaimed space:`; a verb whose reclaim reads as 0B is refused a `df` attribution, so getting this parse wrong starves the class's ledger rather than its safety.",
  },
  {
    name: "REAP_DOCKER_CMD_TIMEOUT_SECONDS",
    owners: ["scripts/reap-docker.sh"],
    value: "${REAP_DOCKER_CMD_TIMEOUT_SECONDS:-120}",
    axis: "reap",
    guardedBy:
      "scripts/reap-docker.test.sh — the startup-seam cases (a non-number and a leading zero are REFUSALS, and a refused startup runs no docker verb at all); the bound itself is driven by every case, since every probe goes through the one `tb_timeout` wrapper",
    note: "#4165 — the wall-clock bound on EVERY `docker`/`ps` probe in `class=docker`. A reaper that HANGS the cell is worse than the disk it was reclaiming, and a hung `docker info` against a wedged daemon is the ordinary way that happens. A `0` is REFUSED: `timeout 0` means NO timeout at all, so a rendered `=0` would silently remove the only bound while the configuration looked deliberate.",
  },
  {
    name: "HYGIENE_DOCKER_IMAGE_HOURS",
    owners: ["scripts/orchestrator-harness/cloud-cell-doctor.sh"],
    value: "${HYGIENE_DOCKER_IMAGE_HOURS:-48}",
    axis: "reap",
    guardedBy:
      "scripts/orchestrator-harness/cloud-cell-doctor.hygiene.test.sh — the image prune's argv is asserted WHOLE (`image prune -af --filter until=48h --filter label!=ci.persist=true`), which is what makes a dropped filter visible; the allowlist arm then refuses any other docker verb",
    note: "#4165 — the age grace the HOURLY, UNATTENDED hygiene pass applies before `docker image prune -af`. Before it, a bare `-af` was a race with live CI on the exact population the role exists to reclaim: a job's just-pulled image became eligible the moment its container exited, and an image the job pins (`ci.persist=true`) was wiped regardless. It must equal `REAP_DOCKER_IMAGE_MIN_AGE_HOURS` — two owners of one policy — and a garbage value SKIPS the verb (naming it) rather than running it with no window.",
  },
  {
    name: "HYGIENE_TMP_MIN_AGE_S",
    owners: ["scripts/orchestrator-harness/cloud-cell-doctor.sh"],
    value: "${HYGIENE_TMP_MIN_AGE_S:-3600}",
    axis: "reap",
    guardedBy:
      "scripts/orchestrator-harness/cloud-cell-doctor.hygiene.test.sh §temp — a dir whose embedded pid is dead AND whose mtime is past this floor is reaped, while a FRESH one (dead pid, written seconds ago) is KEPT with its reason; the `> 0` bound is refused at load by cloud-cell-doctor.sh's numeric validation, because a zero floor leaves a recycled pid as the only proof a temp dir is idle",
    note: "#2573 — how long a `cloud-cell-<pid>.<rand>` temp dir must have been untouched before the hygiene role may reclaim it, once its embedded pid is provably gone. The pid is the primary proof; this floor is the SECOND gate that covers pid RECYCLING (the name's pid can be dead now and have belonged to something else by the time the dir was written). A zero floor makes the recycling hole unbounded, which is why the loader refuses it by name rather than silently accepting a vacuous bound.",
  },
  {
    name: "RETRY_STAGED_MAX_AGE_MS",
    owners: ["extensions/reflect-hook.ts"],
    value: "= 6 * 60 * 60 * 1000;",
    axis: "reap",
    guardedBy: NONE,
    note: "agent-infra#4108 (introduced in #4147, REGISTERED here from #4237) — how old a STAGED capture-retry body must be before the sweep may unlink it, once its worker is provably gone. The same two-gate shape as HYGIENE_TMP_MIN_AGE_S: the PRIMARY proof is the worker's absence (a live worker deletes its own body on every one of its exits — LANDED, TERMINAL, EXHAUSTED, ABORTED — so a body this old belongs to a worker killed mid-wait), and the age floor is the SECOND gate that covers the reboot/SIGKILL/OOM case, where nothing deletes anything and a full transcript would otherwise sit in `~/.tortoise/capture-retry/` for ever. 6 h is 60× the 360 s worst case a live worker can hold a body (RETRY_MAX_ATTEMPTS-1 = 3 waits, each clamped to RETRY_MAX_WAIT_MS = 120 s), so no live retry can ever be swept. ⚠️ DISCLOSED, not claimed: this row pins the LITERAL (the forward scan asserts `= 6 * 60 * 60 * 1000;` in the owner) and NOT the sweep's behaviour — `sweepStaleStaged` is module-private and no suite calls it, which is how the bound shipped unregistered and unnoticed until the reverse scan caught it. A behaviour pin (young body KEPT, past-floor body UNLINKED, unreadable stat never throwing) is owed and is not claimed here.",
  },
  {
    name: "LANE_IDLE_MIN",
    owners: ["scripts/orchestrator-harness/lane-reap.sh"],
    value: "${LANE_REAP_IDLE_MIN:-120}",
    axis: "reap",
    guardedBy:
      "scripts/orchestrator-harness/lane-reap.test.sh §idle — a lane whose log has not advanced past the bound is a reap candidate, and one that HAS keeps it; the value is asserted by THIS registry's forward check, since the suite drives its own LANE_REAP_IDLE_MIN in the environment",
    overrides: ["LANE_IDLE_MIN=120"],
    note: "#2163 — how long a lane's own activity log must have gone untouched before the reaper treats the lane as finished (2 h), in MINUTES. Deliberately NOT named `IDLE_MIN`: that symbol is a REGISTERED term owned by `scripts/orchestrator-heartbeat.sh` (a 9-minute spinner-absent classification bound, declared-not-read), and sharing the name made one authority out of two unrelated numbers — exactly the divergence this registry exists to surface. This one is READ (it decides a kill), and it is the log-evidence gate that outranks age: a lane with no log takes the 12 h `NO_LOG_H` path instead, and a lane whose log advanced inside this window is never signalled.",
  },
  {
    name: "MAX_AGE",
    owners: ["scripts/monitor-worker.sh"],
    value: "${2:-60}",
    axis: "reap",
    guardedBy: NONE,
    note: "worker-log freshness bound — an AGED, not family-named, bound",
  },
  {
    name: "HEARTBEAT_CHECK_MAX_AGE",
    owners: ["scripts/heartbeat-launch.sh"],
    value: '"${HEARTBEAT_CHECK_MAX_AGE:-900}"',
    axis: "gate",
    guardedBy:
      "scripts/heartbeat-launch.test.sh §12 and §13c — §12 ages the fleet snapshot 40 min and requires the 900 s default to answer STALE (a bound past ~40 min would read the same file as fresh and go green), and §13c drives the validator: `15m`, `-1`, `0` and a 13-digit number are all UNKNOWN (rc 2) that NAMES the variable, never a DRIFT verdict, with a positive control on the same state so the validator did not turn the verb into a refusal. The VALUE is pinned by the forward check; the suite sets its own bound in the environment it drives.",
    overrides: [],
    note: "#1867 — how old `state/lane-status.last.json` may be and still count as a FRESH fleet read (900 s) before `scripts/heartbeat-launch.sh check` answers STALE/DRIFT instead of reporting the old rows as current. On the GATE axis for the same reason CIQ_STALE_MAX is: it is an EVIDENCE AGE that decides whether a verdict may be given at all, not a kill or reclaim floor — a bound that only the launcher knew would let a dead publisher read as a live fleet. ⛔ Rewritten from the shell name `MAX_AGE`, which is a DIFFERENT registered term (monitor-worker.sh, 60 s, worker-log freshness): two unrelated numbers under one symbol is the divergence this registry exists to surface, and the LANE_IDLE_MIN note above records the identical collision. The shell variable now carries the env seam's own name, so there is no translation layer to shadow.",
  },
  {
    name: "SWEEP_MAX_AGE",
    owners: ["scripts/orchestrator-harness/orch-loop.sh"],
    value: '"${SWEEP_MAX_AGE:-600}"',
    axis: "hygiene",
    guardedBy:
      "scripts/orchestrator-harness/sweep-quota.test.sh behaviour + non-vacuity pin (fixtures 5, 11 and 13 drive the staleness floor: a stale stamp forces the fetch, a future stamp and a >10-digit stamp are both dropped); the VALUE is asserted by THIS registry's forward check, not by the suite — the suite sets its own SWEEP_MAX_AGE in the environment it drives",
    overrides: ["SWEEP_MAX_AGE=600"],
    note: "how long a 304 may serve a cached PR listing before `If-None-Match` is DROPPED and a full sweep forced (#1762). A FRESHNESS bound, not a kill bound: a completed check run does NOT reliably bump the listing ETag (measured), so without this floor a green PR could sit unmerged behind a cached \"unchanged\" forever — the cell-cannot-merge-reads-as-idle failure the bound exists to remove. The second declaration is the is_limit coercion; it is recorded so a third assignment cannot shadow the default unnoticed.",
  },
  // — hygiene axis: the claim snapshot's FRESHNESS bound (#2466) —
  //
  // A cache-freshness bound, not a kill bound: `$O/state/claims-snapshot` is rewritten each cycle
  // so `claim_live()` pays no per-PR network call, and this is how long a read may be believed
  // before the file is refused as `claim-unreadable`. Without it the cache is an unfalsifiable
  // answer — a claim published since the last good fetch would be INVISIBLE, and two cells would
  // select the same PR. The reverse scan caught its absence here: a new stall-family declaration
  // that nobody classified is exactly how an unbounded bound reappears, so it is registered on
  // introduction rather than after the first incident.
  {
    name: "CLAIM_SNAPSHOT_MAX_AGE",
    owners: ["scripts/orchestrator-harness/claims.sh",
             "scripts/orchestrator-harness/lane-container-reap.sh"],
    value: '"${CLAIM_SNAPSHOT_MAX_AGE:-900}"',
    axis: "hygiene",
    guardedBy:
      "scripts/orchestrator-harness/test-gates.sh — \"a snapshot OLDER than the age bound is NOT ownership (a claim published since would be invisible)\" drives the shipped reader with a snapshot 100000 s old and asserts UNOWNED; the value itself is asserted by THIS registry's forward check, not by the suite, because the suite ages the FILE rather than setting the bound",
    overrides: [
      "''|*[!0123456789]*|0*) CLAIM_SNAPSHOT_MAX_AGE=900 ;;",
      "[ \"${#CLAIM_SNAPSHOT_MAX_AGE}\" -le 9 ] || CLAIM_SNAPSHOT_MAX_AGE=900 ;;",
    ],
    note: "#2466 — how stale a claim snapshot may be and still be believed (900 s ≈ 3.75 cycles at the shipped CYC=240). MANY shapes reach `claim-unreadable` (several `why=` sites in `claim_snapshot_verdict` alone, claims.sh:1967-2026, most of them NOT the bound's) and the bound governs exactly TWO of them: an `ok` header older than itself, and a HEADERLESS legacy snapshot older than itself by MTIME (claims.sh:1991 makes mtime the only age available for a writer that predates the header, and the same age test then fires). It must never be read as re-admitting any of the others: no file at all, a header whose own fetch field says `failed` (refused at ANY age, because the failed-fetch test and the age test are branches of the SAME chain and the fetch branch is tested FIRST — `claims.sh:2021` before `:2025` — so the bound must never be read as re-admitting a failed read). The second declaration is the is_limit-style coercion that drops a zero/overflowing value back to 900, so an overflowing bound cannot make `[ -gt ]` error and turn the age test FALSE — an errored test is FALSE, which here would fail OPEN by believing every snapshot forever; it is recorded so a third assignment cannot shadow the default unnoticed. The digit class is written OUT (`[!0123456789]`) rather than as the range `[!0-9]`: a bracket RANGE resolves against the current locale's collating sequence, so in a dictionary-sorting locale `[0-9]` need not be exactly the ten digits — this registry records the shipped explicit form, which is the locale-safe one.",
  },
  {
    name: "CLAIM_UNREADABLE_LEASE_MAX_AGE",
    owners: ["scripts/orchestrator-harness/claims.sh"],
    value: '"${CLAIM_UNREADABLE_LEASE_MAX_AGE:-48000}"',
    axis: "reap",
    guardedBy:
      "scripts/orchestrator-harness/claim-reaper.test.sh — case F asserts the abstention message NAMES this bound as the reap that ends the block (a reader must state its own deadline, not abstain forever); the VALUE is pinned by THIS registry's forward check",
    overrides: [
      "''|*[!0123456789]*|0*) CLAIM_UNREADABLE_LEASE_MAX_AGE=48000 ;;",
      "[ \"${#CLAIM_UNREADABLE_LEASE_MAX_AGE}\" -le 9 ] || CLAIM_UNREADABLE_LEASE_MAX_AGE=48000 ;;",
      '&& CLAIM_UNREADABLE_LEASE_MAX_AGE="$_claim_floor_term"',
      '&& CLAIM_UNREADABLE_LEASE_MAX_AGE="$CLAIM_UNREADABLE_LEASE_MAX_AGE_CEIL"',
    ],
    note: "#3203 — how old a claim commit may be before `claim_prune` DELETES a ref whose lease this reader cannot parse (default 48000 s = `CLAIM_ISSUE_TTL`, the longest shipped lease; 18000 until agent-infra#4034 raised the lane term 5x). It bounds WAITING, never grants a steal: every READER keeps answering abstention, and only `claim_prune` acts, on a line that names the ref, the age and the bound (claims.sh:2314). ⛔ IT GOVERNS ONLY THE CLASS IT CAN SEE: it is consulted INSIDE `if _lease_unparseable \"$until\"` (claims.sh:2295) and nowhere else, and that predicate (claims.sh:1302) admits only empty / `0` / leading-zero / non-digit / 19+-digit terms — a MINTED lease is a parseable epoch however long it is, so no mintable term is ever compared against this bound, and it must not be read as bounding live claims. The BOUND was introduced by agent-infra#3515 and went unregistered then; #3760 (`9ff6cf0bc`) added this row with `guardedBy: NONE`, and this commit is the corrected registration of it. The FIVE declaration sites this row models are the default plus the four `overrides`, and all five sit in the clamp chain at claims.sh:215-274 (a digit clamp, a magnitude guard, the FLOOR raise to `_claim_floor_term`, the CEILING clamp and its floor-vs-ceiling rule). ⛔ THE MECHANICS ARE DOCUMENTED AT THE SOURCE, NOT PARAPHRASED HERE: each of those five can move the effective bound, and a restatement of HOW is exactly the kind of prose that goes stale and then misleads the reader it was written for. What the row does assert is the two properties worth pinning in one place — every value below the floor term resolves UP to it, so no knob can push the bound below the floor (measured on the shipped file: `CLAIM_UNREADABLE_LEASE_MAX_AGE=1` → 48000 — the floor term is `max(CLAIM_ISSUE_TTL, CLAIM_BRANCH_TTL, CLAIM_TTL_MAX)`, and it read 18000 only until agent-infra#4034 moved those three), and the ceiling plus its 30-day hard cap stop a large value re-creating the eternal block this arm exists to end. The CEILING KNOB itself (`CLAIM_UNREADABLE_LEASE_MAX_AGE_CEIL`) is a SEPARATE symbol, outside the scan's name family and registered NOWHERE, so neither scan direction can demand it — agent-infra#3773 records that gap, and this note points at it rather than implying coverage.",
  },
  {
    name: "CRP_MIN_AGE",
    owners: ["scripts/orchestrator-harness/claim-reaper-pass.sh"],
    value: '"${CLAIM_REAPER_MIN_AGE:-}"',
    axis: "reap",
    guardedBy: NONE,
    note: "#3602 — the age FLOOR the scheduled claim-reaper PASS forwards to `claim-reaper.sh` as `--min-age`, reachable as `CLAIM_REAPER_MIN_AGE` and EMPTY by default. Deliberately not a second local number: with nothing set the flag is OMITTED (`[ -n \"$CRP_MIN_AGE\" ] && args+=(--min-age …)`) so the tool's own registered CR_MIN_AGE (10800 s) governs — ONE authority for the floor, which cannot disagree with the tool it drives. The reverse scan found it unregistered on introduction, which is exactly the hole that direction exists to close: a reap-family bound no audit knew about, in the script that arms the unattended hourly reap. `guardedBy` stays NONE — i.e. THIS registry's forward check pins the value — even though the pass-through itself IS pinned, at `scripts/orchestrator-harness/claim-reaper-pass.test.sh:161` (`ckg \"5 the age floor is passed through\" \"--min-age 600\" \"$ARGV\"`): that test drives the env ALIAS `CLAIM_REAPER_MIN_AGE` and never names the shell variable `CRP_MIN_AGE`, so citing it here would be a misattribution the registry's own test rejects — the two fields would then disagree about which one is lying.",
  },
  {
    name: "LANE_ARM_SNAPSHOT_MAX_AGE",
    owners: ["scripts/lane-arm.sh"],
    value: "\"${LANE_ARM_SNAPSHOT_MAX_AGE_OPT:-$(( BUDGET * 2 ))}\"",
    axis: "hygiene",
    guardedBy: NONE,
    note: "how old the reading a lane-arm pass publishes may be WHEN IT BECOMES CURRENT (default 2 x --budget = 480 s), reachable as `--max-snapshot-age`. Applied twice: before the renderer (cheap refusal) and again at PUBLISH, which is the binding arm because it also covers the renderer's own bounded run — the stamp in the queue header is rewritten to that same number so the field and the gate cannot disagree. ⛔ DERIVED, NOT A LITERAL, AND THAT WAS THE FIX (2026-10-31 review): over a 240 s sampler budget a literal 900 was a bound the code could not reach — the sample is hard-killed at its budget, so `sa` is always < BUDGET — i.e. an inert enforcer advertising protection it never gave. The derivation makes the ceiling the pass's own structural worst case (sample bound + renderer bound), so it binds exactly when a pass overruns what its own bounds permit, and it does not silently loosen when an operator raises --budget. Deliberately NOT named `MAX_AGE`: that symbol is a REGISTERED term owned by `scripts/monitor-worker.sh` (a worker-log freshness bound at `${2:-60}`), and the reverse scan refused the collision — one name over two unrelated numbers is the divergence this registry exists to surface. Co-owner registration instead would be a lie: the forward check requires the SAME value in every owner. The `_OPT` suffix on the CLI variable keeps this the ONE declaration of the term, so the override fragment is the default assignment rather than a second declaration.",
  },
  {
    name: "LANE_ARM_LOCK_REAP_S",
    owners: ["scripts/lane-arm.sh"],
    value: "$(( BUDGET * 2 + 60 ))",
    axis: "reap",
    guardedBy: NONE,
    note: "how old a lane-arm pass's LOCK file may be before the next pass reaps it, default 2 x --budget + 60 s. ⛔ THE INEQUALITY IS THE POINT (2026-10-31 review): this bound must EXCEED the longest legitimate pass (2 x BUDGET, sample plus renderer), or a second fire reaps a LIVE lock and the two passes interleave their artefacts — one pass's snapshot published beside the other's queue. A fixed 900 against a `--budget 1200` pass (2400 s worst case) did exactly that, measured; deriving it from the budget makes the inequality structural instead of a constant an operator can outgrow. ⛔ LOCK OWNERSHIP IS A PID, NOT THIS AGE: the lock records its holder and a pid that no longer exists is stale IMMEDIATELY, so a SIGKILLed pass no longer makes every fire for the whole window print 'skipping' and exit 0 (under Type=oneshot, SUCCESS with nothing produced — the no-op-gate shape). This bound is only the last resort for a lock whose holder this pass cannot identify at all.",
  },
  // — gate axis: the merge-priority gate's measured EVIDENCE AGES (#2040) —
  //
  // These are not kill bounds. They are the two readings the bounded
  // merge-priority gate compares against its age window, and the failure they
  // exist to prevent is the gate that can never open: "drain the unowned PRs
  // first" is a condition no unattended lane can clear, so an UNBOUNDED gate
  // stops dispatch forever while every cycle reports success. Registering them
  // here is what stops a future lane from re-introducing an unbounded form
  // unnoticed: the reverse scan refuses a new stall/liveness-family
  // declaration that nobody classified, which is exactly how an unbounded
  // bound reappears.
  {
    name: "LAND_AGE",
    owners: ["scripts/orchestrator-harness/orch-loop.sh"],
    value: '""',
    axis: "gate",
    guardedBy:
      "test-gates.sh: the value is driven from a REAL backdated state/merged-<PR>.done marker and read back through mp_recent_land (a fresh stamp yields a small age, a stale one a large age); the no-marker case is an empty value, which the [cap] line renders as '?'",
    overrides: ["$(( (_now_a - (10#$LAND_EPOCH)) / 60 ))"],
    note: "age (minutes) of the last LAND seen by this box; the second declaration is the derived value from LAND_EPOCH. Empty means 'no land observed'. It is DISPLAY ONLY (#2099): it feeds the `[cap] last_land=` field and the DRAIN STALLED diagnostic, and it deliberately gates NOTHING — an empty or large age must never open the issue path, because 'PRs are not landing' is a land/capacity problem to fix, not a licence to dispatch new work (the age-based RELEASE #2038 proposed was rejected as a reversal of the owner's ruling and is pinned absent in test-gates.sh).",
  },
  // — gate axis: the ORIGINATION funnel's one liveness bound (agent-infra#2229) —
  //
  // `refresh-candidates.sh` writes a `result=running` tombstone at entry and its outcome at
  // exit, so a record that still says `running` cannot distinguish a pass that is WORKING from
  // one that DIED. The reader separates them by AGE against this bound, and the SAME constant
  // bounds the stale-`.refresh.lock` guard — one number, two uses, so the beat and the
  // controller cannot disagree about when a pass is dead. Registered here because a bound the
  // beat acts on but no audit knows about is exactly the invisibility #1068 exists to remove.
  {
    name: "REFRESH_STALE_LOCK_MIN",
    owners: ["scripts/orchestrator-harness/orch-loop.sh"],
    value: '"${REFRESH_STALE_LOCK_MIN:-20}"',
    overrides: ["REFRESH_STALE_LOCK_MIN=20"],
    axis: "gate",
    guardedBy:
      "scripts/orchestrator-harness/origination-funnel.test.sh §5c drives the shipped gate block: a start marker YOUNGER than the bound reads as in flight (`deferred (` / `nothing to defer`), a marker PAST it reads `BLOCKED`, and an unreadable `at=` reads `BLOCKED`",
    note: "the in-flight/dead bound for an ORIGINATION pass (20 min default, env seam REFRESH_STALE_LOCK_MIN): younger ⇒ a pass is working (the ordinary state on a short backlog, because the refresh only runs while the queue is short — never `BLOCKED`); older ⇒ it DIED (SIGKILL, OOM, cycle timeout, uncaught error) and nothing but a finishing pass will replace the marker. Reused deliberately as the stale-`.refresh.lock` bound so there is ONE number, not two that can drift.",
  },
  {
    name: "RUNNING_STALE_MIN",
    owners: ["scripts/orchestrator-harness/orch-loop.sh"],
    value: '"${REFRESH_RUNNING_STALE_MIN:-$REFRESH_STALE_LOCK_MIN}"',
    overrides: ['RUNNING_STALE_MIN="$REFRESH_STALE_LOCK_MIN"'],
    axis: "gate",
    guardedBy:
      "scripts/orchestrator-harness/origination-funnel.test.sh §5c — the reader's in-flight/dead split (see REFRESH_STALE_LOCK_MIN)",
    note: "DERIVED alias of REFRESH_STALE_LOCK_MIN, kept as its own symbol so the reader can be re-pointed without touching the lock guard. `inFamily` cannot see it (no family token in `RUNNING`), so it is registered rather than left to the reverse scan — the audit should know every bound the beat acts on.",
  },
  // agent-infra#3584 — the in-cycle TRANSIENT retry bounds. These are the actuation guard for the
  // stall the issue measured: a `TRANSIENT` refresh refusal used to be retried only at the next
  // cycle (15-161 min away, #3585), so a hiccup a 30 s retry clears cost HOURS of origination. The
  // THREE `_S` knobs are seen by the reverse scan (`_S` is a bound suffix) and must be registered;
  // `…_ATTEMPTS` is NOT (no family token), so it is registered DELIBERATELY on the
  // `RUNNING_STALE_MIN` precedent: it is the runaway guard for exactly this failure mode, and a
  // retry loop whose cap nothing audits is a bound nobody notices going missing.
  {
    name: "REFRESH_RETRY_MAX_ATTEMPTS",
    owners: ["scripts/orchestrator-harness/orch-loop.sh"],
    value: '"${REFRESH_RETRY_MAX_ATTEMPTS:-3}"',
    overrides: ["REFRESH_RETRY_MAX_ATTEMPTS=3"],
    axis: "gate",
    guardedBy:
      "scripts/orchestrator-harness/refresh-scout.test.sh §7 (b1)/(b2)/(b6)+(b11) — the shipped retry block is extracted VERBATIM and driven: an invoke count of 3 when the cap is 3, exactly 1 at cap=1, and the default restored when the knob is junk (`abc`) or over its ceiling (`99`). (b11) is the over-range arm's own label — it must NOT be cited as (b8), which is the wall-clock budget arm)",
    note: "attempt cap for the in-cycle retry of a TRANSIENT refresh (3 default, legal range 1-10). `inFamily` cannot see it: the token is there (`REFRESH` contains `FRESH`) but `_ATTEMPTS` is not a bound suffix, so it is registered rather than left to the reverse scan. Validated by ONE `case` whose patterns reject junk, leading zeros AND out-of-range values (the second arm of `[1-9]|10` is the ceiling), so the check is the single authority — three redundant resets used to mean a suite arm could not attribute its red to this guard (review round 2, F3).",
  },
  {
    name: "REFRESH_RETRY_BACKOFF_S",
    owners: ["scripts/orchestrator-harness/orch-loop.sh"],
    value: '"${REFRESH_RETRY_BACKOFF_S:-30}"',
    overrides: ["REFRESH_RETRY_BACKOFF_S=30"],
    axis: "gate",
    guardedBy:
      "scripts/orchestrator-harness/refresh-scout.test.sh §7 (b9) — a 10 s backoff is driven with BOTH the per-delay cap and the budget raised out of the way, and the arm asserts the LOGGED delays are `10s` then `20s`, so the DOUBLING itself is graded (deleting the doubling loop reds it, measured); (b3) proves the delay is REFUSED (not shortened) when it does not fit the budget; and (b7) drives REFRESH_RETRY_MAX_DELAY_S itself (backoff 1000 clamped to a 1 s cap), so the per-DELAY clamp is graded rather than assumed",
    note: "first in-cycle backoff delay for a TRANSIENT refresh, DOUBLED per attempt and clamped by REFRESH_RETRY_MAX_DELAY_S. Suites set it to 0 so the policy is graded instead of slept through — which is also why it is a knob and not a literal.",
  },
  {
    name: "REFRESH_RETRY_MAX_DELAY_S",
    owners: ["scripts/orchestrator-harness/orch-loop.sh"],
    value: '"${REFRESH_RETRY_MAX_DELAY_S:-120}"',
    overrides: ["REFRESH_RETRY_MAX_DELAY_S=120"],
    axis: "gate",
    guardedBy:
      "scripts/orchestrator-harness/refresh-scout.test.sh §7 (b7) — the backoff is set ABOVE the cap and the arm asserts the LOGGED delay is the cap, so `[ \"$_rd\" -gt \"$REFRESH_RETRY_MAX_DELAY_S\" ]` is exercised, and (b7) is the ONLY arm that exercises it: (b3) sets only REFRESH_RETRY_BACKOFF_S=30 and REFRESH_RETRY_BUDGET_S=1, so REFRESH_RETRY_MAX_DELAY_S is the default 120, `_rd` stays 30, the clamp never fires there, and the refusal it logs prints the UNCLAMPED delay (fresh-context review, P2 — measured)",
    note: "per-delay cap on the doubled backoff, so raising REFRESH_RETRY_BACKOFF_S or the attempt cap cannot make one sleep unbounded. The TOTAL bound is REFRESH_RETRY_BUDGET_S, not this — this one only stops a single delay running away.",
  },
  {
    name: "REFRESH_RETRY_BUDGET_S",
    owners: ["scripts/orchestrator-harness/orch-loop.sh"],
    value: '"${REFRESH_RETRY_BUDGET_S:-300}"',
    overrides: ["REFRESH_RETRY_BUDGET_S=300", 'REFRESH_RETRY_BUDGET_S="$_budget_cap"'],
    axis: "gate",
    guardedBy:
      "scripts/orchestrator-harness/refresh-scout.test.sh §7 (b3) — with REFRESH_RETRY_BACKOFF_S=30 and the budget at 1 s the block makes exactly ONE attempt and logs `the 1s in-cycle retry budget is spent` AND names the `stale-lock guard reaping this pass while it still runs` (both greps are required: deleting the guard mention alone reds the arm, measured); (b8) drives a stub that SLEEPS 2 s per pass against the same 1 s budget, so a sleeps-only accumulator (which would see 0 + 0 ≤ 1 and retry) reds, i.e. the bound is wall clock rather than the sum of the sleeps; and (b3b) pins the CEILING — with REFRESH_STALE_LOCK_MIN=1 (a 60 s guard) a bogus `REFRESH_RETRY_BUDGET_S=3000` must fall back to 30 s and refuse a 40 s backoff on the FIRST attempt, so a typo cannot buy a sleep longer than the guard it must not outlive",
    note: "the TOTAL WALL CLOCK the retries may add in one cycle, checked BEFORE each sleep. This is a correctness bound, not politeness: REFRESH_STALE_LOCK_MIN clears `.refresh.lock` after 20 min, so a retrying pass that outlived it would be reaped by the NEXT cycle while STILL RUNNING — exactly the concurrent double-pass the lock exists to prevent. ⛔ WHAT IT DOES AND DOES NOT BOUND (review round 3, measured rather than argued): it bounds the SLEEPS the retries add plus one further pass runtime — the residual is one attempt's own duration, which a retrying pass cannot cap and which a FIRST attempt already carries today (`refresh-candidates.sh:3244-3248` records that a single pass can cross the guard on its own). Worst case is therefore budget + one pass runtime, not budget alone. ⛔ AND IT MAY NOT REACH THE GUARD (review round 2, P2 — measured): the `case` rejects junk but accepted `3000`, which bought 2000 s of sleep against the 1200 s window, so a value at or past `REFRESH_STALE_LOCK_MIN * 60` falls back to `min(300, guard/2)`. The shipped defaults (30 + 60 s of sleep against a 300 s budget, under a 20 min guard) leave a factor of ~4 of headroom for a pass that completes in its usual seconds — ~1.8x at the ~6m20s pass cited above, which is the honest figure rather than 'an order of magnitude'.",
  },
  // — retention axis —
  {
    name: "MAX_AGE_DAYS",
    owners: ["scripts/pi-task-session-prune.sh"],
    value: "${TASK_SESSION_MAX_AGE_DAYS:-7}",
    axis: "retention",
    guardedBy: NONE,
  },
  {
    name: "IDLE_DAYS",
    owners: ["scripts/stale-worktrees.sh"],
    value: "=14",
    axis: "retention",
    guardedBy: NONE,
    overrides: ['IDLE_DAYS="$2"'],
    note: "the owner takes a CLI override in a `case` arm (`--idle-days)`), which is why the shell extraction accepts a name= after any non-identifier character",
  },
  {
    name: "REAP_WT_AGED_DAYS",
    owners: ["scripts/pi-reap-worktrees.sh"],
    value: "${REAP_WT_AGED_DAYS:-7}",
    axis: "retention",
    guardedBy: NONE,
    overrides: ['REAP_WT_AGED_DAYS="$2"'],
  },
  {
    name: "REAP_WT_MERGED_AGE_DAYS",
    owners: ["scripts/pi-reap-worktrees.sh"],
    value: "${REAP_WT_MERGED_AGE_DAYS:-0}",
    axis: "retention",
    guardedBy: NONE,
    note: "#2032 — the age floor applied to a MERGED worktree head (default 0: merged is reclaimed the same day, because the merge is the proof the work landed and the tree is separately required to be clean). It REPLACES REAP_WT_AGED_DAYS for that row only; an UNMERGED head keeps the blanket floor, where age still separates a stale scratch checkout from work in progress. Set it equal to REAP_WT_AGED_DAYS to restore the pre-exemption behaviour. Without it the measured biggest reclaimable checkout on cell-3 (5.7 GB, merged, clean, holder-free) was held for a week while the box sat at 87% used: the merge proves the work landed, and the tree is separately required to be clean, so age has nothing left to protect. Without it the measured biggest reclaimable checkout on cell-3 (5.7 GB, merged, clean, holder-free) was held for a week while the box sat at 87% used. An UNMERGED head keeps the blanket floor — there age still separates a stale scratch checkout from work in progress. 0 restores the pre-exemption behaviour, so the exemption is visible and reversible rather than baked in.",
  },
  {
    name: "REAP_WT_SCRATCH_AGE_DAYS",
    owners: ["scripts/pi-reap-worktrees.sh"],
    value: "${REAP_WT_SCRATCH_AGE_DAYS:-1}",
    axis: "retention",
    guardedBy: NONE,
    note: "#2354 — the age floor for a LANE SCRATCH checkout (`wt-*` / `cell-wt-*` at any depth), 1 day. A dead lane's scratch dir is a throwaway, not the 7-day review surface a named issue branch is; the 7-day blanket floor held it (and its disk) for a week after the lane was gone, which is why the reaper reclaimed zero. It only ever CAPS DOWN (a value above the floor in force has no effect, so 14 cannot mean 'keep longer'), it never replaces a merged/patch-equivalent floor, and it touches AGE ONLY — every survival gate (clean / no live holder / no open PR / ref-holding) is unchanged, so a young-but-finished scratch dir is still reclaimed and an old-but-dirty one is not. Registered rather than exempted because it IS a retention bound in the same family as REAP_WT_AGED_DAYS/REAP_WT_MERGED_AGE_DAYS above, and a reader must be able to see the floor move.",
  },
  {
    name: "REAP_WT_DISPOSABLE_AGE_MINUTES",
    owners: ["scripts/pi-reap-worktrees.sh"],
    value: "${REAP_WT_DISPOSABLE_AGE_MINUTES:-0}",
    axis: "retention",
    guardedBy:
      "scripts/pi-reap-worktrees.test.sh §G6a/G6a2/G6a3 — G6a0 (UNARMED: a 2 d clean row stays behind rule 6's 7 d window and no row cites a ruleD floor), G6a (armed at 720 m: the same row is reclaimable and the row NAMES `floor=720m(ruleD)`), G6a2 (a cooldown ABOVE the row's age still preserves it — the rule lowers a floor, it never removes one), G6a3 (`=0` restores the 7 d floor exactly and the ruleD marker disappears), G6a4 (a box already at `REAP_WT_AGED_DAYS=0` keeps NO floor: the armed cooldown cannot RAISE one onto it), G6d2 and N5a (a MERGED and a PATCH-EQUIVALENT head keep `floor=0m(merged)` under the same arm — the rule never re-decides a floor another rule set), N6a (an ARMED pass over a `wt-*` LANE SCRATCH row leaves it on `floor=1440m(scratch)` with no `ruleD` marker — the `floor_src=scratch` arm, i.e. the #2354 exemption this rule must not re-decide), G6w2 (a DIRTY row between the cooldown and the 7 d window is still `dirty` with the arm on, and reclaimable under the `no-clean-gate` mutant), and A14k (a value large enough for `minutes * 60` to overflow is REFUSED at exit 2 rather than silently deleting the floor)",
    note: "#3888 review F1 — RULE D's cooldown: the age floor for a CLEAN, holder-free, non-open-PR checkout whose floor came from REAP_WT_AGED_DAYS, i.e. the 7-day abandonment PROXY is replaced by a short cooldown once the safety property is already proved (rule 2 refuses uncommitted work, rules 1/7/live-cwd/live-claim refuse a live holder, rule=P refuses an open PR, and `refs=` proves the commits survive the checkout). DEFAULT 0 = OFF, and that is deliberate rather than timid: rule 6's 7-day window is a RECORDED, TESTED decision pinned by ten assertions (A2/A3/A14a/A26c2/E3b/E4/G6a/G6c/G14d), so arming this by default would be a quiet reversal of it — the capability ships unarmed and a box arms it with a dated, reversible operator decision (720 = 12 h is the recommended value, and the one cell-3 was measured with). It only ever LOWERS a floor: a MERGED / PATCH-EQUIVALENT head keeps its own floor, and a LANE SCRATCH checkout (`wt-*` / `cell-wt-*`) keeps REAP_WT_SCRATCH_AGE_DAYS where that cap actually lowered the row's floor (`REAP_WT_SCRATCH_AGE_DAYS` below `REAP_WT_AGED_DAYS` — the code's own condition); with the two dials equal nothing was capped, so the floor came from the aged dial and the cooldown lowers it like any other aged row, and a floor already at 0 (`REAP_WT_AGED_DAYS=0`) STAYS 0, so the rule is INERT there instead of raising a 12 h cooldown onto the most aggressive age setting. Registered rather than exempted because it IS a retention bound in the same family as REAP_WT_AGED_DAYS / REAP_WT_SCRATCH_AGE_DAYS above — and #3405 is the recorded cost of shipping a bound in this family without its registration: the declaration landed, the registration did not, and `verify`'s reverse scan then failed on main for EVERY PR.",
  },
  {
    name: "REAP_WT_MAX_DAYS",
    owners: ["scripts/pi-reap-worktrees.sh"],
    value: "${REAP_WT_MAX_DAYS:-1000000}",
    axis: "retention",
    guardedBy: NONE,
  },
  {
    name: "REAP_WT_PRESERVE_KEEP_DAYS",
    owners: ["scripts/pi-reap-worktrees.sh"],
    value: "${REAP_WT_PRESERVE_KEEP_DAYS:-14}",
    axis: "retention",
    guardedBy:
      "scripts/pi-reap-worktrees.test.sh §G2aa (the archive sink is BOUNDED) — a dated dir older than the floor is PRUNED by `--apply` (and only REPORTED by a dry run), a RECENT dated dir survives, a non-date name and a MALFORMED/prefixed date-shaped name are left alone (only an exact `YYYY-MM-DD` is ever a candidate), `0` keeps EVERYTHING (disabled, not everything-expired), and a non-numeric value is REFUSED by seam validation at exit 2 with the seam NAMED and nothing pruned; the same bound is driven on the FALLBACK root, which is where writes land when the configured root is full or read-only",
    note: "#3405 review round 2 — the ARCHIVE bound on the reclaim path: a reclaimed worktree's evidence is copied into a dated archive, and only subdirectories strictly older than this many days are swept (0 disables the sweep entirely). It is a retention bound in the same family as REAP_WT_AGED_DAYS / REAP_WT_MERGED_AGE_DAYS above, so it is REGISTERED rather than exempted — a reader must be able to see the archive's retention move. It was missing from this registry when the bound shipped, which is why `verify`'s reverse scan failed on main for EVERY PR: the declaration landed, the registration did not, so a base-owned failure on a single unregistered constant held every open PR to a red check none of them caused.",
  },
  {
    name: "REAP_WT_BUDGET_SECONDS",
    owners: ["scripts/pi-reap-worktrees.sh"],
    value: "${REAP_WT_BUDGET_SECONDS:-300}",
    axis: "retention",
    guardedBy: NONE,
  },
  {
    name: "REAP_WT_LOCK_STALE_SECONDS",
    owners: ["scripts/pi-reap-worktrees.sh"],
    value: "${REAP_WT_LOCK_STALE_SECONDS:-1800}",
    axis: "retention",
    guardedBy: NONE,
    overrides: ['REAP_WT_LOCK_STALE_SECONDS="$REAP_WT_LOCK_STALE_CLAMPED"'],
    note: "#2541 review P2 — the lock horizon is RAISED to 4x REAP_WT_BUDGET_SECONDS when the two are configured the wrong way round (a stale-lock age test that ignores the budget breaks a LIVE owner's lock). It is registered as an override, not left unrecorded, because it is a second, value-CHANGING assignment to the same bound: the effective horizon in force is then the clamped one, so an unrecorded clamp is a green gate over a wrong effective value. The clamp is never silent — it is reported as a WARN before the lock is taken, so the artifact always names the horizon actually in force.",
  },
  {
    name: "REAP_WT_BACKOFF_SECONDS",
    owners: ["scripts/pi-reap-worktrees.sh"],
    value: "${REAP_WT_BACKOFF_SECONDS:-3600}",
    axis: "hygiene",
    guardedBy:
      "scripts/pi-reap-worktrees.test.sh §G14s (drives BOTH sides of the window: a LIVE stamp still suppresses a below-floor pass — `VERDICT=backoff` — and an EXPIRED one releases it, logging `BACKOFF EXPIRED` and running a REAL pass, so neither an inert dial nor a permanent stamp can pass; §G14o pins a real back-off pass on a genuinely full box)",
    note: "#4371/#4380 — how long the worktree reaper stays QUIET after a fail-closed abort on a box below REAP_WT_DISK_FLOOR_MB. A below-floor pass is a NET CONSUMER — it reclaims nothing and writes another pass (the ~40 MB REAP_WT_LOG_MAX_BYTES bounds) onto the disk it just refused to reclaim — so the window buys the disk a chance to recover, and its EXPIRY is what stops a full box being silenced for ever: an expired stamp is dropped, a real log-capped pass runs, and if the box is still short `backoff_arm` re-stamps. The disk still OUTRANKS the stamp (a caller that sees space appeared releases early), so a recovered box never sits quiet until the window runs out. Answers to the HYGIENE axis, not retention: it is armed ONLY by a SPACE condition and it never changes what is kept or for how long — it bounds the reaper's SILENCE on a full box, the same reasoning REAP_VENV_FREE_FLOOR_MB records for a SPACE bound. ⛔ WHY IT IS REGISTERED, AND WHY THE EASY EXPLANATION IS WRONG: it is registered because its NAME lands in the `REAP` + `_SECONDS` shape, and that shape is the WHOLE of what this registry's reverse scan can see — the scan is a textual, name-based classification that never observes whether a dial BINDS. MEASURED, because the plausible story ('#4380 made it bind, which promoted it into the family') is FALSE: at `da861dce4` — where `backoff_active` computed `now` and never compared it, i.e. the dial was INERT — the reverse scan was ALREADY red with byte-identical output, and the parent of the squash `b0964a8c5` carries no occurrence of the name at all. Binding is why the term MATTERS (and G14s is what pins it); the NAME is why the gate SEES it. Same class, and the same cost, as REAP_WT_PRESERVE_KEEP_DAYS above and #3405: the declaration landed, the registration did not, and `verify` then failed on main for EVERY open PR.",
  },
  {
    name: "REAP_WT_GHOST_AGE_HOURS",
    owners: ["scripts/pi-reap-worktrees.sh"],
    value: "${REAP_WT_GHOST_AGE_HOURS:-2}",
    axis: "reap",
    guardedBy: NONE,
    note: "#2033 — the ghost class's own HOURS floor (2 h), deliberately NOT the merged row's 0: a ghost is provably dead as soon as nothing holds it, but an operator who created a checkout by hand and is about to start work in it looks identical, so the class errs toward preservation. ⛔ MEASURED ON THE CHECKOUT RECORD (`wt_created_ts`, the admin record's birth/ctime), NOT on the HEAD COMMIT's date — #2102 review §4: both new floors require refs=merged, i.e. the tip IS the base commit, so a commit-date floor was main's tip age and could never fire on this repo (a checkout seconds old read as 73 h). Hours, not days, because seven days of an undispatchable issue is the defect this bound removes.",
  },
  {
    name: "REAP_WT_STALE_INIT_SECONDS",
    owners: ["scripts/pi-reap-worktrees.sh"],
    value: "${REAP_WT_STALE_INIT_SECONDS:-1800}",
    axis: "reap",
    guardedBy: NONE,
    note: "#2033 — how long a surviving `initializing` worktree lock must be old before it is read as an add that DIED rather than one in progress (git holds the lock for seconds; minutes on a huge repo). The age is not the safety: the safety is that the lock file itself is positive evidence, and a live add removes it.",
  },
  {
    name: "REAP_WT_WIP_AGE_HOURS",
    owners: ["scripts/pi-reap-worktrees.sh"],
    value: "${REAP_WT_WIP_AGE_HOURS:-24}",
    axis: "reap",
    guardedBy: NONE,
    note: "#2033 — the abandoned-WIP class's age floor (24 h), much longer than the ghost floor because a dirty tree an hour old may be a lane someone is debugging. ⛔ MEASURED ON THE CHECKOUT RECORD (`wt_created_ts`), NOT on the HEAD COMMIT's date (#2102 review §4): the class requires refs=merged, so the commit date is the BASE commit's age, not the checkout's — the floor was decorative and a minutes-old tree read as days old. An unreadable record age PRESERVES (`unreadable-worktree-age`) rather than reaping on the wrong datum. The class itself is OFF unless REAP_WT_WIP is set AND the patch backup verifies, so this bound only ever narrows a decision the operator already opted into.",
  },
  {
    name: "WT_INIT_LOCK_MIN_AGE",
    owners: ["scripts/orchestrator-harness/wt-lifecycle.sh"],
    value: "${WT_INIT_LOCK_MIN_AGE:-300}",
    axis: "reap",
    guardedBy:
      "scripts/orchestrator-harness/wt-lifecycle.test.sh behaviour pin (fixtures tm-5/tm-6 drive BOTH sides of the floor: a 3600 s floor makes the fresh lock STALE — the interrupted add is repaired — and a 60 s floor makes it YOUNG — the record is REFUSED with rc=2 and left untouched; neither side is ever reported as a reusable worktree)",
    note: "#2033 — how old a surviving `initializing` worktree lock must be before the lifecycle helper calls the add DEAD and rolls the partial materialisation back. The age is NOT the safety: the signal is the lock file itself, which git removes when a checkout completes, so a lock that survived is positive evidence of an add that never finished. The floor only excludes an add that is in progress RIGHT NOW. ⛔ BELOW THE FLOOR IS NOT 'USABLE' (#2102 review P1, MEASURED): a young lock used to fall through to the reuse test, which asks only `symbolic-ref`/`rev-parse HEAD` — both already true in a killed add, because git writes the ref and HEAD before it populates the tree — so a half-materialised checkout answered rc=0 'reused existing worktree' and a lane was spawned into it. A record git still marks `initializing` cannot PROVE a usable checkout, so it is refused (rc=2, nothing changed, retried next cycle) whether the add is running or dead.",
  },
  {
    name: "VENV_MIN_AGE",
    owners: ["scripts/disk-reaper.sh"],
    value: "${DISK_REAPER_VENV_MIN_AGE:-1800}",
    axis: "retention",
    guardedBy: NONE,
    overrides: ['VENV_MIN_AGE="$2"'],
    note: "#2032 — the entry point's pass-through of the venv GC age floor to its owner (reap-lane-venvs.sh, whose own REAP_VENV_MIN_AGE_SECONDS is registered above). It exists here so the scheduled cell pass can tune the floor WITHOUT editing the owner, and it is registered because a floor that only the scheduler knows about is invisible to the audit that exists to notice exactly that. Unset means the owner's 1800 s.",
  },
  {
    name: "REAP_VENV_MIN_AGE_SECONDS",
    owners: ["scripts/reap-lane-venvs.sh"],
    value: "${REAP_VENV_MIN_AGE_SECONDS:-1800}",
    axis: "retention",
    guardedBy: NONE,
    overrides: ['REAP_VENV_MIN_AGE_SECONDS="${1:-}"'],
    note: "#1932 — the GC-only age FLOOR on a lane venv (30 min): a venv whose newest mtime is younger is KEPT regardless of liveness, so a lane that has not yet started work cannot lose its env to a sweep that ran between its `uv sync` and its first command. It is a floor, never a rule — the delete decision is the three live witnesses, and liveness outranks age in BOTH directions (a venv older than the floor is still kept while any witness names a holder). The `--worktree` (lane-exit) mode bypasses it by construction: there the caller declares the lane dead. The floor is registered rather than exempted because it IS a retention bound in the same family as REAP_WT_* above, and a reader must be able to see it move.",
  },
  {
    name: "REAP_VENV_FREE_FLOOR_MB",
    owners: ["scripts/reap-lane-venvs.sh"],
    value: "${REAP_VENV_FREE_FLOOR_MB:-2048}",
    axis: "hygiene",
    guardedBy: NONE,
    note: "#1932 (review of PR #1949) — the STATED free-disk floor the reaper's per-pass capacity line asserts against (2 GiB = one MEASURED lane env, ~1.85 GB of real non-shared disk per lane), so 'above the floor' means 'one more lane still fits'. Registered rather than left as a bare constant because it bounds how much of the box the fleet may consume, and a bound only the reaper knows about is invisible to the audit that exists to notice exactly that. It ASSERTS, it does not reclaim: a breach exits 5 (the reaper's own `over-bound` code — `disk-reaper.sh` KEEPS that 5 since agent-infra#2156 landed, so an apply pass records `rc=3 verdict_venv=fail-closed` and a dry run records `rc=5 verdict_venv=over-bound`; the old `worst_rc` drop of 5 that recorded `rc=0 verdict=ok` is gone, do not restate it) and is named on the report, and no live lane's env is ever deleted to get back above it. Unlike the age floor this is a SPACE bound, so it answers to the hygiene axis (disk reapers that are not agent-stall detectors), not retention.",
  },
  // ── #4168: the runner CACHE reclaim class's age/window bounds, as MATCHED PAIRS ──────────────────
  // The entry point's pass-through seam and the owner's own default are two declarations of one
  // policy (the shape `VENV_MIN_AGE` / `REAP_VENV_MIN_AGE_SECONDS` and `RUNNER_MIN_AGE` /
  // `RUNNER_WORK_MIN_AGE` already use), so both layers are registered. ⛔ THE REVERSE SCAN FOUND THESE
  // THREE THE MOMENT THE CLASSES LANDED, which is the whole point of that direction: `disk-reaper.sh`
  // forwards them through `run_class env`, and a bound only the scheduler knows about is invisible to
  // the audit that exists to notice exactly that. The OWNER's own defaults are NOT declarable
  // symbols — `reap-runner-cache.sh` reads `${REAP_RC_SCRATCH_DAYS:-7}` into `SCRATCH_DAYS`, so the
  // scan sees no declaration of the `REAP_RC_*` name there and the `value` fragment registered here
  // is the pass-through's own RHS. The shipped defaults (7 d, 7 d, 900 s) are asserted by
  // `scripts/reap-runner-cache.test.sh`, which drives every one of them through the seam.
  {
    name: "REAP_RC_SCRATCH_DAYS",
    owners: ["scripts/disk-reaper.sh"],
    value: '"$RUNNER_CACHE_SCRATCH_DAYS"',
    axis: "reap",
    guardedBy: NONE,
    note: "#4168 — the entry point's pass-through of the runner-cache class's `_work/_temp` age bound (`DISK_REAPER_RUNNER_CACHE_SCRATCH_DAYS`, default 7 d) to its owner `reap-runner-cache.sh`. Registered rather than exempted because it IS a stall/liveness-family bound in the `REAP` + `_DAYS` shape: it decides whether a runner's leftover scratch may be removed.",
  },
  {
    name: "REAP_RC_LOG_DAYS",
    owners: ["scripts/disk-reaper.sh"],
    value: '"$RUNNER_CACHE_LOG_DAYS"',
    axis: "reap",
    guardedBy: NONE,
    note: "#4168 — the same pass-through for the `_diag/*.log` age bound (`DISK_REAPER_RUNNER_CACHE_LOG_DAYS`, default 7 d). The owner keeps the NEWEST log per install regardless of age (the listener holds it open), so this bound only ever reaches aged, closed logs.",
  },
  {
    name: "REAP_RC_JOB_WINDOW_S",
    owners: ["scripts/disk-reaper.sh"],
    value: '"$RUNNER_CACHE_JOB_WINDOW"',
    axis: "reap",
    guardedBy: NONE,
    note: "#4168 — the same pass-through for the class's \"a job is running\" freshness window (`DISK_REAPER_RUNNER_CACHE_JOB_WINDOW_S`, default 900 s). ⛔ IT IS A LIVENESS WITNESS, NOT A DELETE BOUND: content written under `_work` inside the window makes the install LIVE and skips its cache whole, so every error direction here keeps data. The witness takes the newest mtime a job WROTE and never the mtime of `_work/_temp` itself, because this class deletes into that directory and `rm` bumps its parent's mtime (#4169 review, P1).",
  },
  // ── ai#3057: the runner-work reclaim class's floor, as a MATCHED PAIR ────────────────────────────
  // The entry point's pass-through and the owner's own floor are two declarations of one policy (as
  // `VENV_MIN_AGE` / `REAP_VENV_MIN_AGE_SECONDS` above are), so both are registered: a floor only ONE
  // of the two layers knows about is invisible to the audit that exists to notice exactly that.
  {
    name: "RUNNER_MIN_AGE",
    owners: ["scripts/disk-reaper.sh"],
    value: "${DISK_REAPER_RUNNER_MIN_AGE:-7200}",
    axis: "reap",
    guardedBy:
      "scripts/disk-reaper-runner-work.test.sh case (a) — (a) drives the seam to 60 s and requires the 5-minute `_work` entry to become a candidate while the 0 s one stays kept, so a hardcoded floor fails it; its SECOND mutant (`MUT_A2` — the entry point's `--min-age \"$RUNNER_MIN_AGE\"` replaced by a literal 3600) is the one that guards THIS symbol, and it turns (a) RED; and `MUT_A3` (this layer's shipped default halved back to 3600) is what pins the registered VALUE — case (a) keeps a 90-minute entry that sits BETWEEN the two, so a halved default turns it RED with no seam set",
    note: "ai#3057 — the entry point's pass-through of the runner `_work` mtime floor to its owner (`reap-runner-work.sh`, whose own `RUNNER_WORK_MIN_AGE` is registered below). It exists here so the scheduled cell pass can tune the floor WITHOUT editing the owner, and it is registered for the same reason `VENV_MIN_AGE` is: a floor that only the scheduler knows about is invisible to the audit. ⛔ NOT an 'idle' or busy-check bound — the class deliberately has none (the listener is a child of the runner service and `_work/<entry>` carries no owner pid or lock), so this mtime floor is the ONLY gate on the delete decision.",
  },
  {
    name: "RUNNER_WORK_MIN_AGE",
    owners: ["scripts/reap-runner-work.sh"],
    value: "${REAP_RW_MIN_AGE:-7200}",
    axis: "reap",
    guardedBy:
      "scripts/disk-reaper-runner-work.test.sh cases (a), (b), (g) and (m) — (a) a YOUNG entry is neither counted nor reaped in `--dry-run` AND `--apply`, (b) an OLD entry IS removed by `--apply` and reported as a `df` delta, (g) a full-disk fallback pass still REAPS the dead entry it exists for, (m) an OUT-OF-RANGE floor is refused with rc 2 so `now - 2^64` can never wrap the floor to `now` and delete a live-looking entry, and a leading-zero floor ('08') is NORMALISED instead of aborting the arithmetic; THREE mutants guard THIS symbol — `MUT_A` (the floor reference becomes `now`), `MUT_M` (the magnitude bound disabled) and `MUT_A4` (this owner's shipped default halved back to 3600, caught by case (a)'s 90-minute entry directly against the owner with no relayed flag) — and each turns its case RED",
    overrides: ['RUNNER_WORK_MIN_AGE="$2"; shift 2 ;;', 'RUNNER_WORK_MIN_AGE="$_rw_floor_norm"'],
    note: "ai#3057 — the owner's own mtime FLOOR for the runner `_work` class: an entry is a candidate only when nothing under it — including its own top directory — has been written for longer than this. ⛔ NAMED `RUNNER_WORK_MIN_AGE`, NOT the bare `MIN_AGE`, and that was a REVIEW FINDING, not a style choice: the bare name is already a REGISTERED term owned by `scripts/orchestrator-harness/lane-container-reap.sh` (4 h), so declaring it here made ONE name hold TWO unrelated floors and the reverse scan refused it — correctly, because co-owner registration would demand both files carry the SAME value and they must not. The `X_MIN_AGE` form is the recorded convention for exactly this collision (`CR_MIN_AGE`/`VENV_MIN_AGE`). ⚠️ The shipped default is 7200 s — the ONLY empirically validated value (the measured 120-minute hand reap that took a cell 98 % → 90 % with no job disturbed) — at BOTH layers. It shipped as 3600 s until a review of this class (P1, commit `6b197040`) measured that 3600 was HALF of that, in a class that is in the default `DISK_REAPER_ONLY` and whose timer carries `--apply`: 3600 s armed a delete at twice the measured aggressiveness on every box. A box whose jobs write outside the checkout should still raise it.",
  },
  // ── #4451: the git-pack reclaim class's time/age bounds, ONE OWNER ───────────────────────────
  // ⛔ ONE FILE DECLARES THEM AND `disk-reaper.sh` DELIBERATELY DOES NOT. Every other class's bounds are
  // a matched pair (the entry point's pass-through + the owner's default) because the entry point tunes
  // the owner; this class has NO pass-through at all, on purpose — the three bounds below are declared
  // once, in the owner, and forwarded nowhere, so they cannot drift between two layers that never had to
  // agree. The reverse scan still found them the moment the file landed, which is the point of that
  // direction: a bound only the scheduled unit knows about is invisible to the audit.
  // ⛔ ONLY THE TIME/AGE DIALS ARE REGISTERED. `REAP_GP_MAX_PACKS`, `REAP_GP_MAX_PACK_MB` and
  // `REAP_GP_MIN_FREE_MB` are SIZE/SPACE bounds, carry no in-family suffix (`_MB`/`_PACKS` are not bound
  // shapes), and the reverse scan cannot see them — adding them here would put a space floor in a
  // vocabulary of liveness bounds, which is the axis confusion `REAP_VENV_FREE_FLOOR_MB` had to be
  // argued out of.
  {
    name: "REAP_GP_TMP_MIN_AGE_MINUTES",
    owners: ["scripts/reap-git-packs.sh"],
    value: "${REAP_GP_TMP_MIN_AGE_MINUTES:-120}",
    axis: "reap",
    guardedBy:
      "scripts/reap-git-packs.test.sh case (d) plus mutants (D) and (J) — (d) asserts BOTH directions on ONE tree: an aged `tmp_pack_*` and an aged `tmp_obj_*` are removed while a FRESH `tmp_pack_*` is KEPT, in a dry run AND an armed pass, and the aged pair is still removed when the headroom gate then refuses the repack; mutant `D` inverts the predicate (`-mmin +N` -> `-mmin -N`) and reddens it, mutant `J` disables the magnitude bound on the same family and reddens the refusal arm",
    note: "#4451 — how old an orphaned `tmp_pack_*` / `tmp_idx_*` / `tmp_rev_*` (under `objects/pack`) or `tmp_obj_*` (under `objects/`) must be before the git-pack class may remove it. These are the staged-then-abandoned outputs of `git index-pack` / `git fetch`, which git itself removes on success — so a file that outlived this bound belongs to a writer that was KILLED. ⛔ A FRESH one is a LIVE writer's file and is never a candidate: that distinction is the whole reason the class has an age bound instead of matching the name. Minutes, not seconds, because the measured population was hundreds of files whose ages are hours-to-weeks and the dial is an operator's, not a scheduler's.",
  },
  {
    name: "REAP_GP_REPACK_TIMEOUT_SECONDS",
    owners: ["scripts/reap-git-packs.sh"],
    value: "${REAP_GP_REPACK_TIMEOUT_SECONDS:-1200}",
    axis: "reap",
    guardedBy:
      "scripts/reap-git-packs.test.sh case (f) — every repack in the suite runs under this bound and through the SAME `tb_timeout` site the shipped default feeds, and the three `--cruft`/legacy paths are each driven end to end; a repack that never returned would starve the suite's own wall clock rather than passing silently",
    note: "#4451 — the wall-clock bound on ONE `git repack`, resolved through `scripts/lib/bounded.sh` (`timeout` -> `gtimeout` -> the internal watchdog, 124 == timeout). ⛔ IT IS DELIBERATELY BELOW `disk-reaper.sh`'s `DISK_REAPER_CLASS_TIMEOUT` (1800 s): if the class bound were the longer one, a slow object store would be killed by the ENTRY POINT's watchdog and the class would never get to say WHY it stopped — the failure would arrive as an opaque rc 124 from a process that never printed its own ledger. At 1200 s the class always reports the timeout itself and maps it to its own `action failed` code (4).",
  },
  {
    name: "REAP_GP_LOCK_STALE_SECONDS",
    owners: ["scripts/reap-git-packs.sh"],
    value: "${REAP_GP_LOCK_STALE_SECONDS:-1800}",
    axis: "reap",
    guardedBy:
      "scripts/reap-git-packs.test.sh case (i) — THREE arms now measure this bound, because the first draft had none and the gap was a review finding: a lock held by a LIVE pid defers (rc 7) regardless of age (mutant `I` makes `mkdir` always succeed and reddens it); a YOUNG tokenless lock defers (rc 7) and is left in place; and a tokenless lock whose DIRECTORY is older than the bound is RECLAIMED and the work it blocked then runs (rc 0, `repacked=1`), which mutant `O` reddens by disabling the age probe (`-mmin \"+$mins\"` -> `-mmin \"+999999\"`)",
    note: "#4451 — the age past which ANOTHER pass's per-repo lock may be reclaimed. The lock is a portable `mkdir` under `$REAP_GP_STATE_DIR`, keyed by the canonical `<git-common-dir>`, with `pid=`/`started=` in `<lock>/token` (no `flock`, no GNU `stat -c` — this class runs on macOS too). ⛔ A LIVE pid always wins regardless of age. An UNATTRIBUTABLE lock (a pass SIGKILLed between `mkdir` and the token write, or a state dir that could not take those two lines) is honoured while YOUNG and RECLAIMED past this bound — the age is then the lock directory's OWN, measured with `find -maxdepth 0 -mmin` (BSD and GNU; `stat -c` is not portable and `-newermt` is GNU-only), and minute granularity is the safe direction because it can only make a reclaim LATER than the dial asks. ⛔ WITHOUT THAT ARM ONE SIGKILL BLOCKED THAT OBJECT STORE FOREVER — and because this owner's 7 maps to 6 DEFERRED, every later pass read GREEN while never touching it (a review P1; the fix: the token write is now CHECKED, and a token that cannot be written removes the dir it cannot attribute rather than leaving the trap behind).",
  },
  {
    name: "REAP_GP_TIMEOUT_SECONDS",
    owners: ["scripts/reap-git-packs.sh"],
    value: "${REAP_GP_TIMEOUT_SECONDS:-120}",
    axis: "reap",
    guardedBy: NONE,
    note: "#4451 — the wall-clock bound on every PROBE subprocess this class spawns (`ps` census, `df`, `du`, `find` enumerations, the lock-dir age probe), resolved through `scripts/lib/bounded.sh` like every other bound in the family. ⛔ REGISTERED AS A REVIEW FINDING, WITH `guardedBy: NONE` RATHER THAN A FALSE CITATION: its three siblings above are cited to the case that varies them, and no case varies this one — the suite's `REAP_GP_PS_BIN` / `REAP_GP_DF_BIN` stubs and its `find` probes all run THROUGH this bound at the shipped 120 s, so a change to the default is exercised but not discriminated, and claiming otherwise would be the misattribution rule `#3442` forbids. It is registered anyway because it is a `_SECONDS` reap bound a hung probe would otherwise spend invisibly: a probe that hangs on a dead mount is exactly the failure the bound exists for. The name is only ever READ (`PROBE_TIMEOUT=\"${REAP_GP_TIMEOUT_SECONDS:-120}\"`), the same shape the `REAP_RC_*` rows above record for an owner-side default.",
  },
  {
    name: "STALL_FIX_BRIEF_MAX_AGE_MIN",
    owners: ["scripts/orchestrator-harness/stall-fix.sh"],
    value: "${STALL_FIX_BRIEF_MAX_AGE_MIN:-1440}",
    axis: "retention",
    guardedBy:
      "scripts/orchestrator-harness/stall-fix.test.sh §E (the sinks are BOUNDED) — a brief past this floor is PRUNED while a neighbouring file the script does not own is left alone, an explicit 0 is CLAMPED so a 2 h-old brief SURVIVES (unclamped it is the eviction), the clamped default still prunes a genuinely OLD brief (the clamp is not an off-switch), and a NON-NUMERIC bound falls back to the default and still prunes rather than making the sweep a no-op; the SAME bound prunes the per-dispatch worker REPORT (§E2) and the worker TRANSCRIPT under `$O/bg/stallfix-*` (§E3, scoped so another lane's transcript is never touched), which are the largest two sinks; §E4 drives the FLOOR — a value BELOW the worker's own liveness pin is RAISED to it, so a knob of 5 cannot prune a LIVE worker's `.pid` (its survival is what keeps `wt_in_use` able to see that worker), while a transcript older than the raised floor is still pruned (the floor is not an off-switch); the 1440 value itself is pinned by THIS registry's forward check",
    overrides: ["STALL_FIX_BRIEF_MAX_AGE_MIN=1440", 'STALL_FIX_BRIEF_MAX_AGE_MIN="$STALL_FIX_PIN_MIN"'],
    note: "#2929 — how long a rendered stall brief under `state/` may live before the next dispatch prunes it (24 h, and the bound is CLAMPED to a positive number with 1440 as the fallback, so neither `0` nor a typo can turn the sweep into either an off-switch or a no-op). Registered rather than exempted because it IS a retention bound on exactly the population `#2929` measured — one brief per `DRAIN_STALL_FIX_EVERY` stalled PASSES (~120 files/day, unbounded, on a box that is stalled BECAUSE nothing lands) — and a bound only the dispatcher knows about is invisible to the audit that exists to notice precisely that. The clamp is the half that matters: it is the same shape `mp_recent_land` carries, and `0` here would mean 'prune every brief I just wrote'. ⛔ THE SECOND OVERRIDE IS A FLOOR, NOT A DEFAULT: this knob is RAISED to `STALL_FIX_PIN_MIN` because the prune and the liveness pin guard the SAME files — see that term.",
  },
  {
    name: "STALL_FIX_PIN_MIN",
    owners: ["scripts/orchestrator-harness/stall-fix.sh"],
    value: null,
    axis: "retention",
    overrides: ["STALL_FIX_PIN_MIN=35"],
    guardedBy:
      "scripts/orchestrator-harness/stall-fix.test.sh §D (an AGED pidfile lifts the pin: a stale pid the kernel recycled cannot freeze the worktree forever) + §E4 (the retention prune cannot evict a LIVE worker's `.pid`, which is what keeps `wt_in_use` able to see that worker)",
    note: "#2929 (fresh-context review of #3181, P1) — DERIVED, so `value: null`: `(DRAIN_STALL_FIX_TIMEOUT + 300) / 60`, i.e. a worker's own maximal wall clock plus its launch grace (35 min at the 1800 s default). It is the age past which a `$O/bg/stallfix-*.pid` cannot describe a live worker — `.rc` is written on the dispatcher's exit path, NOT on SIGKILL/OOM/reboot, and no reaper in this tree DELETES a `$O/bg/*.pid`, so without an age bound a recycled pid pins the shared worktree forever and a days-long stall gets `file:line` reports resolved against a frozen tree. Registered rather than left as a bare constant because it is ALSO the retention floor `STALL_FIX_BRIEF_MAX_AGE_MIN` is raised to, and the two bounds were INDEPENDENT before this: a retention knob below the pin deleted the live worker's own pidfile, after which the pin found nothing and the tree was re-pointed under a worker still reading it. One derived constant now answers both, so they cannot disagree again.",
  },
  // — heartbeat axis: the laptop-only orchestrator heartbeat's lane-classifier
  //   bounds (scripts/orchestrator-heartbeat.sh, landed from the laptop layer in
  //   #1552). They classify a lane as idle / free capacity; they are liveness
  //   thresholds, not kill switches, so they answer to the heartbeat axis. The
  //   reverse scan found all four the moment the file landed — registered here
  //   rather than exempted, because each IS a real liveness bound.
  //   DISCLOSED, not silently skipped: the same file's `STALE_MIN` (12 m),
  //   `MIN_GAP_MIN` (4 m), `PULSE_MIN` (5 m) and `SCAN_INTERVAL_S` (2700 s) carry no
  //   family token, so the name scan cannot see them and neither scan direction can go
  //   red on them — the coverage limit documented at `OUT_OF_FAMILY_TERMS`. They are
  //   named here because each IS a bound in this file, and a reader who trusts the
  //   registry to hold every bound in it should know it does not. They are NOT added to
  //   `OUT_OF_FAMILY_TERMS`: that list's invariant is that every name in it is also a
  //   registry entry.
  {
    name: "IDLE_MIN",
    owners: ["scripts/orchestrator-heartbeat.sh"],
    value: "=9",
    axis: "heartbeat",
    guardedBy: NONE,
    note: "DECLARED, NOT READ — the same shape as SCAN_MAX_AGE_S below, and its sibling `STALE_MIN` (:60, 12 m) is inert the same way. The name describes a real classification rule, but no code path in its owner script, `scripts/orchestrator-heartbeat.sh`, expands either symbol: a word-boundary grep there returns the two declarations and nothing else, and neither is exported. The threshold that actually decides is implemented elsewhere and with a different number — `lane-status.py`'s `stale > 600` and `turn-end.py`'s `IDLE_MIN_S = 600`, i.e. 10 minutes, not 9. Registered so the DECLARED bound is in the vocabulary; the divergence is recorded on #1811 rather than silently relied on.",
  },
  {
    name: "CAP_IDLE_MIN",
    owners: ["scripts/orchestrator-heartbeat.sh"],
    value: "=20",
    axis: "heartbeat",
    guardedBy: NONE,
    note: "the FREE-CAPACITY eligibility bound, in MINUTES: a lane must be stale at least this long before it is a candidate for the free list (a lane merely BETWEEN steps is the measured false positive the clause's 9 m sibling is meant to avoid). Eligibility is not an offer — WHEN the live-record set is non-empty, a candidate with no live pi OF ITS OWN (the pid record, or a pane probe when the record is silent) is then DROPPED, never offered, because a dead pane still carries its last session file and would otherwise read as idle-forever. (The precondition is real: if `cmux sessions list` returns nothing at all the record set is empty, the filter is skipped, and the candidate falls through to the offer — disclosed in the PR body, not fixed here.) A lane with a child in flight is filtered out earlier and never reaches this bound at all. Deliberately above IDLE_MIN.",
  },
  {
    name: "SCAN_MAX_AGE_S",
    owners: ["scripts/orchestrator-heartbeat.sh"],
    value: "${SCAN_MAX_AGE_S:-10800}",
    axis: "heartbeat",
    guardedBy: NONE,
    note: "the ask-scan cache's DECLARED absolute freshness ceiling (3 h), the outer bound of the reuse window SCAN_INTERVAL_S (45 min); both are env-overridable. ⚠️ Declared, not read: the only comparison the script performs is `ASK_AGE < SCAN_INTERVAL_S`, and with the shipped defaults that subsumes this value, so a stamp older than 3 h does re-run the scan — by way of the reuse window, not by reading this one. Registering it keeps the declared ceiling in the vocabulary; nothing expands it (filed as a separate defect rather than silently relied on).",
  },
  {
    name: "ASK_AGE",
    owners: ["scripts/orchestrator-heartbeat.sh"],
    value: null,
    axis: "heartbeat",
    guardedBy: NONE,
    note: "DERIVED at runtime: now − the cache stamp, compared against SCAN_INTERVAL_S to decide cache reuse. Registered (not value-pinned) so the reuse decision's age input is in the vocabulary.",
  },
  // — heartbeat axis: the fleet supervisor's component-liveness table
  //   (scripts/lib/fleet-inventory.sh, #2026). These are the bounds a `status`
  //   row calls LATE on: the process is alive and its OWN freshness signal is
  //   older than this, which is the "silently off" state the file exists to
  //   name. Liveness thresholds, not kill switches — nothing here terminates a
  //   process, so they answer to the heartbeat axis.
  //   Only FLEET_HEARTBEAT_LATE_S is name-visible to the reverse scan; its four
  //   siblings are declared in OUT_OF_FAMILY_TERMS for the same reason.
  {
    name: "FLEET_CONTROLLER_LATE_S",
    owners: ["scripts/lib/fleet-inventory.sh"],
    value: "${FLEET_CONTROLLER_LATE_S:-1800}",
    axis: "heartbeat",
    guardedBy: FLEET_SUITE,
    note: "the controller row's freshness bound on `$O/heartbeat`. `orch-loop.sh` sleeps its `CYC` budget (240 s default, minus a jitter share) plus each cycle's own work, so 1800 s of silence is many cycles; the count is deliberately not stated as a NUMBER because a cycle's work is unbounded and nothing pins a multiple. A live controller whose heartbeat is older is WEDGED (alive, dispatching nothing), which is a LATE row, not a healthy one.",
  },
  {
    name: "FLEET_HEARTBEAT_LATE_S",
    owners: ["scripts/lib/fleet-inventory.sh"],
    value: "${FLEET_HEARTBEAT_LATE_S:-2700}",
    axis: "heartbeat",
    guardedBy: FLEET_SUITE,
    note: "the heartbeat-loop row's bound on its own log — ~45 min, about FIVE passes of the loop's own ~9 min total-pass budget (`TARGET=540`; the sleep is target-minus-elapsed, not a fixed interval added on top). Deliberately ABOVE its sibling FLEET_CONTROLLER_LATE_S (1800 s), because a loop a few passes behind is slow, not late. NOT the \"9-11 min pass\" figure `cadence-timer.sh`'s header still quotes from the pre-budget design — that figure is stale, and a bound derived from it would be wrong by minutes. THIS is the term the reverse scan found (the `HEARTBEAT` token makes it in-family), and that finding is what registered the whole table.",
  },
  {
    name: "FLEET_CADENCE_LATE_S",
    owners: ["scripts/lib/fleet-inventory.sh"],
    value: "${FLEET_CADENCE_LATE_S:-1800}",
    axis: "heartbeat",
    guardedBy: FLEET_SUITE,
    note: "the cadence-timer row's bound on `cadence-timer.beat`. At the shipped defaults this is four of the timer's own 450 s intervals (1800 s), but the RELATIONSHIP is not enforced anywhere: `CADENCE_TIMER_INTERVAL` is pinned by no gate and is not its own registry term, so moving that default silently changes the multiplier (300 s → 6x, 600 s → 3x) while every suite stays green. Named here as the unguarded input, the same way the IDLE_MIN note names its downstream divergence rather than asserting a coupling nothing enforces. Reads the timer's OWN beacon, never the sibling heartbeat loop's log (which is appended every pass and masked the one state the row exists for).",
  },
  {
    name: "FLEET_LANDER_BOUND_S",
    owners: ["scripts/lib/fleet-inventory.sh"],
    value: "${FLEET_LANDER_BOUND_S:-9000}",
    axis: "heartbeat",
    guardedBy: FLEET_SUITE,
    note: "a lander's expiry bound: `chain-merge.sh` waits at most 90 min for a PR to exist (90 x a 60 s poll) and then runs the merge, so 150 min is a PLANNING ALLOCATION on top of that wait — NOT the sum of two named bounds. The merge path's own tail (`merge-one.sh`'s 1800 s review bound, plus the rail's re-run fail-safe) is not bounded by the remaining 60 min, so a busy chain-merge can outlive this and read EXPIRED; that direction is deliberate, since over-reporting a busy lander costs a look while under-reporting IS the parked-green-PR state this row exists for. Past it a waiter is EXPIRED, not merely slow. Zero landers is normal (demand-driven), so the failure is an AGE, never an absence.",
  },
  {
    name: "FLEET_JOB_SLACK_S",
    owners: ["scripts/lib/fleet-inventory.sh"],
    value: "${FLEET_JOB_SLACK_S:-300}",
    axis: "heartbeat",
    guardedBy: FLEET_SUITE,
    note: "tolerated scheduling slack added on top of 2× a launchd job's OWN StartInterval before its output counts as stale. Asymmetric on purpose: too small false-flags a correctly-configured job as LATE, too large hides a job that stopped being scheduled.",
  },
  // — hygiene axis (idle reapers that are NOT agent-stall detectors) —
  {
    name: "DEFAULT_IDLE_TIMEOUT_MS",
    owners: ["extensions/mcp-client/index.ts"],
    value: "= 30 * 60 * 1000;",
    axis: "hygiene",
    guardedBy: NONE,
    note: "MCP client idle teardown",
  },
  {
    name: "IDLE_SWEEP_INTERVAL_MS",
    owners: ["extensions/mcp-client/index.ts"],
    value: "= 60 * 1000;",
    axis: "hygiene",
    guardedBy: NONE,
  },
  {
    name: "DEFAULT_HTTP_IDLE_TIMEOUT_MS",
    owners: ["extensions/http-pool-hygiene/pool-hygiene.mjs"],
    value: "= 300_000;",
    axis: "hygiene",
    guardedBy: NONE,
    note: "mirrors pi's own DEFAULT_HTTP_IDLE_TIMEOUT_MS",
  },
  {
    name: "HTTP_IDLE_TIMEOUT_MS",
    owners: ["scripts/check-cost-config.sh"],
    value: "=300000",
    axis: "hygiene",
    guardedBy: "tests/cost-config/run.sh exact-value + derived-window pin",
    note: "the SILENT-HANG ceiling (#1088) — undici's idle timeout, pinned to pi's own 300000 by the #1088 contract; the reverse scan caught this one the moment the branch rebased onto the commit that introduced it",
  },
  {
    name: "DEFAULT_LOCK_AGE_MS",
    owners: ["extensions/shared/branch-ownership.mjs"],
    value: "= 10 * 60_000;",
    axis: "hygiene",
    guardedBy: NONE,
  },
  // — repo-freshness staleness bounds (extensions/repo-freshness.ts) —
  {
    name: "DEFAULT_FRESHNESS_INTERVAL_MS",
    owners: ["extensions/repo-freshness.ts"],
    value: "= 1_200_000;",
    axis: "hygiene",
    guardedBy: NONE,
    note: "staleness bound on the SOURCE TREE, not on agent liveness: the default interval between repo-freshness checks (20 min). Found by the fixed comment stripper — before it, a `/*` inside a line comment in this file hid it from the scan.",
  },
  {
    name: "MIN_FRESHNESS_INTERVAL_MS",
    owners: ["extensions/repo-freshness.ts"],
    value: "= 300_000;",
    axis: "hygiene",
    guardedBy: NONE,
    note: "floor the configured freshness interval is clamped up to (5 min)",
  },
  // — subagent byte-freshness backstop (class 2: value+behaviour pinned) —
  {
    name: "getSubagentBackstopFreshMs",
    owners: ["extensions/subagent/index.ts"],
    value: null,
    axis: "kill",
    guardedBy: SUBAGENT_TEST,
    note: "FUNCTION, not a const: default 60 min, floor 60 s — declared here so the axis is not invisible to the registry",
  },
  {
    name: "getToolStallMs",
    owners: ["extensions/builtin-tools/index.ts"],
    value: null,
    axis: "kill",
    guardedBy: BT_TEST,
    note: "FUNCTION, not a const: the EFFECTIVE tool-stall bound (L) — max(60 s, TASK_TOOL_STALL_MS) when the env override is positive finite, else max(60 s, TASK_TOOL_STALL_FRACTION × effective hard cap). Declared so the env path AND its 60 s safety floor are visible to the registry rather than only the fraction literal.",
  },
  {
    name: "getStreamStallMs",
    owners: ["extensions/builtin-tools/index.ts"],
    value: null,
    axis: "kill",
    guardedBy: BT_TEST,
    note: "FUNCTION, not a const: the EFFECTIVE stream-stall/tool-silence bound (S) — max(60 s, TASK_STREAM_STALL_MS) when the override is a POSITIVE FINITE number, else MAX(60 s, DEFAULT_STREAM_STALL_MS). A non-finite or non-positive override (`Infinity`, `1e400`, `NaN`, `0`, negative) fails CLOSED to the default rather than being clamped up — the same inert-enforcer guard getToolStallMs and getTaskHardCapMs carry, added here in #1030's review cycle 1 (before it, `Number(env) || DEFAULT` let `TASK_STREAM_STALL_MS=Infinity` disarm the silence clauses, and the per-dispatch resolver's own fail-closed fallback inherited that). Registered for the same reason as getToolStallMs: without it the env path and the 60 s floor are invisible and only the literal is recorded.",
  },
  {
    name: "resolveStreamStallMs",
    owners: ["extensions/builtin-tools/index.ts"],
    value: null,
    axis: "kill",
    guardedBy: BT_TEST,
    note: "FUNCTION, not a const: the PER-DISPATCH resolver for S (#1030) — a positive finite override is honoured VERBATIM above a 60 s floor (never load-rescaled, per docs/ops/load-policy.md §3), and every bad shape (Infinity, 1e400, NaN, 0, negative, non-numeric) falls back to getStreamStallMs(). Registered for the same reason as its two sources: this is a THIRD path by which the silence bound moves, and a reader who saw only the env path and the literal would believe S cannot be raised per dispatch. A value at or above the age backstop is WARNED about (streamStallInertWarning), never clamped.",
  },
  {
    name: "getFirstMessageMs",
    owners: ["extensions/builtin-tools/index.ts"],
    value: null,
    axis: "kill",
    guardedBy: BT_TEST,
    note: "FUNCTION, not a const: the EFFECTIVE first-message bound (M) — max(60 s, TASK_FIRST_MESSAGE_MS) when set, else max(60 s, DEFAULT_FIRST_MESSAGE_MS).",
  },
  {
    name: "getFirstOutputTimeoutMs",
    owners: ["extensions/builtin-tools/index.ts"],
    value: null,
    axis: "kill",
    guardedBy: BT_TEST,
    note: "FUNCTION, not a const: the EFFECTIVE tier-1 FIRST-OUTPUT bound (#1073) — max(60 s, TASK_FIRST_OUTPUT_TIMEOUT_MS) when the override is a positive finite number, else 60 s; a non-finite override fails CLOSED to 60 s so `1e400` cannot disarm the zero-output detector. The 60 s default is the literal the getter body carries (pinned against §3 of docs/ops/load-policy.md by load-scale-contract.test.ts); this entry exists so the effective bound is in the vocabulary, like every other env-overridable getter here.",
  },
  {
    name: "getTaskMaxDispatchMs",
    owners: ["extensions/builtin-tools/index.ts"],
    value: null,
    axis: "kill",
    guardedBy: BT_TEST,
    note: "FUNCTION, not a const: the EFFECTIVE total-dispatch cap (D) — max(60 s, TASK_MAX_DISPATCH_MS) when the override is positive finite, else DEFAULT_MAX_DISPATCH_MS = 0, which DISABLES the cap (NOT floored: 0 means off, and the floor only applies to an env-supplied cap).",
  },
  // — kill axis: bounds a DECLARED clause names, whose NAME is out of the
  // reverse scan's family vocabulary (`inFamily` needs a family token or an age
  // suffix). They are registered explicitly so the clause→bound closure test can
  // hold: every bound a clause NAMES must be in this registry. A brand-new
  // out-of-family bound that no clause names is still invisible to the reverse
  // scan — that is the disclosed limit of a name-shaped scan.
  {
    name: "FIRST_OUTPUT_TIMEOUT_MS",
    owners: ["extensions/builtin-tools/index.ts"],
    // #1073 — this used to be the local literal `= 60_000;`. The bound is now
    // READ from the env-aware getter, so the registry records the DERIVATION
    // (that the clause's deadline keeps resolving through the getter, i.e. the
    // documented TASK_FIRST_OUTPUT_TIMEOUT_MS override stays live) rather than
    // a literal the declaration no longer carries. The 60 s number itself is
    // pinned by the getter's own body — builtin-tools.test.ts
    // value+behaviour pin, plus load-scale-contract.test.ts's §3-doc pin — and
    // the effective bound is registered separately as `getFirstOutputTimeoutMs`.
    value: "= getFirstOutputTimeoutMs();",
    axis: "kill",
    guardedBy: BT_TEST,
    note: "the tier-1 FIRST-OUTPUT deadline (zero-output clause), per-dispatch and DERIVED from getFirstOutputTimeoutMs() so TASK_FIRST_OUTPUT_TIMEOUT_MS is live (#1073 — before that wiring the doc named an env var nothing read). Function-local, and its name carries no stall/silence family token, so only the clause→bound closure test plus this entry keep it visible.",
  },
  {
    name: "DEFAULT_HARD_CAP_MS",
    owners: ["extensions/builtin-tools/index.ts"],
    value: "= 21_600_000;",
    axis: "kill",
    guardedBy: BT_TEST,
    note: "6h base of the EFFECTIVE hard cap (TASK_HARD_CAP_MS overrides it, 60 s floor) — the cap the tool-stall (L) derivation multiplies by 2/3.",
  },
  {
    name: "DEFAULT_TOOL_TIMEOUT_S",
    owners: ["extensions/task-heartbeat.ts"],
    value: "= 7200;",
    axis: "kill",
    guardedBy: BT_TEST,
    note: "#1500 Leg B: the default wall-clock bound on a DISPATCHED child's `bash` call, filled in by the `tool_call` handler only when the caller supplied no `timeout`. Derived from the measured completed-call tail (max 5417.8 s over 658,981 calls; 0 > 7200 s) — deliberately NOT from the killed population, which is absent from a completed-call corpus by construction.",
  },
  {
    name: "getToolTimeoutSeconds",
    owners: ["extensions/task-heartbeat.ts"],
    value: null,
    axis: "kill",
    guardedBy: BT_TEST,
    note: "FUNCTION, not a const: env override TASK_TOOL_TIMEOUT_S — absent → DEFAULT_TOOL_TIMEOUT_S (7200 s); non-positive / non-finite / unparseable → null = DISARMED, with a once-only warning from toolTimeoutDisarmWarning; a finite positive value is CLAMPED to floor(2147483647/1000) s so pi's own resolveTimeoutMs does not reject the call (`Invalid timeout: maximum is 2147483.647 seconds`) rather than letting a Node timer overflow. Mirrors getToolStallMs.",
  },
  {
    name: "DEFAULT_MAX_DISPATCH_MS",
    owners: ["extensions/builtin-tools/index.ts"],
    value: "= 0;",
    axis: "kill",
    guardedBy: NONE,
    note: "0 = the max-dispatch cap is OFF unless TASK_MAX_DISPATCH_MS supplies a positive finite value. Pinned by the registry's forward assertion (BT_TEST pins the getter's behaviour with a literal, not this constant).",
  },
  {
    name: "getEffectiveCutGapMs",
    owners: ["extensions/builtin-tools/index.ts"],
    value: null,
    axis: "kill",
    guardedBy: BT_TEST,
    note: "FUNCTION, not a const: the EFFECTIVE cut deadline the parser actually uses — getCutGapMs() scaled by system load (1×/2×/3× bands via loadScaledBound) and latched per dispatch. Registered separately from getCutGapMs because the runtime reads this one; recording only the base would record a bound up to 3× smaller than the effective one.",
  },
  {
    name: "getTaskBackstopMs",
    owners: ["extensions/builtin-tools/index.ts"],
    value: null,
    axis: "kill",
    guardedBy: BT_TEST,
    note: "FUNCTION, not a const: the parent's detector-dead backstop (23.4 h default = DEFAULT_TOOL_STALL_MS + DEFAULT_BACKSTOP_MARGIN_MS), TASK_BACKSTOP_MS override, 0 = OFF explicitly. Out-of-family name, so only this entry keeps it visible.",
  },
  {
    name: "getCutGapMs",
    owners: ["extensions/builtin-tools/index.ts"],
    value: null,
    axis: "kill",
    guardedBy: BT_TEST,
    note: "FUNCTION, not a const: the cut clause's marker-gap deadline — 1.25× the tick interval from getHeartbeatIntervalMs, 15 s floor, TASK_HEARTBEAT_CUT_GAP_MS override.",
  },
  {
    name: "DEFAULT_CPU_STALL_MS",
    owners: ["extensions/builtin-tools/index.ts"],
    value: "= 1_800_000;",
    axis: "kill",
    guardedBy: BT_TEST,
    note: "#928 (C) — the shipped CPU-stall bound of the `tool-dead` clause: 30 min of flat CPU, admitted ONLY for a tool that has DEMONSTRATED CPU work this round (`cpu_advanced`) and is silent past S. The EFFECTIVE bound is resolved by getCpuStallMs (env override, 60 s floor, 0 = OFF). Calibrated to cover a tool that burned CPU and is now blocked on I/O, without re-creating the #363/#489 kill-productive-agents class.",
  },
  {
    name: "getCpuStallMs",
    owners: ["extensions/builtin-tools/index.ts"],
    value: null,
    axis: "kill",
    guardedBy: BT_TEST,
    note: "FUNCTION, not a const: the EFFECTIVE `tool-dead` CPU-stall bound (C) — max(60 s, TASK_CPU_STALL_MS) when the override is a positive finite number; the VALUE 0 disables the clause outright; blank/whitespace/negative/non-finite fall back to DEFAULT_CPU_STALL_MS so a launcher typo cannot silently disarm a kill path. Registered separately from the literal for the same reason as its siblings: without it the env path, its 60 s floor and its off switch are invisible to the registry.",
  },
  {
    name: "DEFAULT_PROGRESS_AGE_MS",
    owners: ["extensions/builtin-tools/index.ts"],
    value: "= 2_700_000;",
    axis: "kill",
    guardedBy: BT_TEST,
    note: "#5195 (X) — the shipped bound of the `no-progress` clause, and the ONLY bound in the family keyed on PROGRESS rather than liveness: 45 min with no COMPLETED unit of work (`tool_end`) or content-grounded child progress (`progress=1`) while no tool is in flight. Deliberately NOT load-scaled and NOT latched — a bound that WIDENS is how the class this clause catches (`#363` hard cap 2h→6h, `ea22897` making S per-dispatch) escaped every other clause. The EFFECTIVE bound is resolved by getProgressAgeMs (env override; 0 = OFF; floored at the REPORTING CADENCE, `max(60 s, 3 x the heartbeat interval)`, because the parent can only see progress when the child reports it). 45 min is the repo's own declared ceiling for the child's retry/hang window (`HANG_WINDOW_CEILING_MS = 2700000` in scripts/check-cost-config.sh:198; docs/ops/cost-config-policy.md:102-103 derives the real 43.0 min window and requires it <= that ceiling) — set BELOW it, X would pre-empt a chattering retrying child's own bounded visible recovery. Still ~8x below the 6h hard-cap backstop.",
  },
  {
    name: "getProgressAgeMs",
    owners: ["extensions/builtin-tools/index.ts"],
    value: null,
    axis: "kill",
    guardedBy: BT_TEST,
    note: "FUNCTION, not a const: the EFFECTIVE `no-progress` bound (X) — max(reporting-cadence floor, TASK_PROGRESS_AGE_MS) when the override is a positive finite number; the VALUE 0 disables the clause outright; blank/whitespace/negative/non-finite fall back to DEFAULT_PROGRESS_AGE_MS, so a launcher typo cannot silently disarm the one clause that bounds the content-free-loop class. The floor is the REPORTING CADENCE — `max(60 s, 3 x the effective heartbeat interval)` — NOT a bare 60 s: the parent can only see progress when the child reports it, so a bound below the cadence fires before the evidence it waits for and would cut a genuinely progressing content-only child (TASK_PROGRESS_AGE_MS=60000 with a 300 s interval is the worked case; caught in review). Registered separately from the literal for the same reason as its siblings: otherwise the env path, its floor and its off switch are invisible to the registry.",
  },
  // — reap axis: the cloud cell's reclaim AGE FLOORS —
  // #2850 landed the pre-dispatch disk floor, #2756 the worktree reaper decision and #2868/#2870 the
  // lane test-DB container reaper. All three introduced age floors the reverse scan reads and none
  // registered them, so `reverseViolations` went RED on main and stayed red for every PR whose base
  // carried them (measured 2026-10-27: identical FOUR violations on #2751 and #2851, two unrelated
  // diffs — three before #2870 landed, four after).
  // Registered here rather than exempted: these ARE stall/reclaim bounds and a value change must be
  // visible. Note HOW the scan reaches them: none carries a SCAN_NAME_FAMILIES token, so they are
  // caught by their AGE SHAPE (`_AGE_S`/`_AGE` suffix) through `inFamily`'s first branch — which is
  // why they were invisible to a reader looking for a family token and can never be invisible to the
  // scan.
  // ⚠️ THE `value` FRAGMENT PINS ONLY THE DEFAULT LITERAL. It does not model the env seam or the
  // coercion: `="$(echo 86400)"` or `="$(disk_floor_num "" 86400)"` would still carry it while
  // destroying the override. Those two properties are pinned by the `guardedBy` polarities below,
  // not here — the split is deliberate, and each half is claimed only where it is enforced.
  {
    name: "DISK_FLOOR_COPY_MIN_AGE_S",
    owners: ["scripts/orchestrator-harness/disk-floor.sh"],
    value: "86400",
    axis: "reap",
    guardedBy: "scripts/orchestrator-harness/disk-floor.test.sh — the age-seam polarities (genuinely unset, set-but-empty, unusable, literal 0, leading-zero 0400, valid override)",
    note: "age floor for the STALE-COPY class inside disk_floor_num(): the 86400 in the declaration line IS the default, and it is what makes a copy eligible for reclaim. `value` here is a bare fragment because a syntax-bearing one (`86400)`) false-alarms on a pure reformat — the registry's contract is that formatting stays free while the bound does not. Env-overridable; a non-numeric or leading-zero value falls back to the default rather than to 0, because a 0 age floor would make every copy instantly reclaimable.",
  },
  {
    name: "DISK_FLOOR_SCRATCH_MIN_AGE_S",
    owners: ["scripts/orchestrator-harness/disk-floor.sh"],
    value: "86400",
    axis: "reap",
    guardedBy: "scripts/orchestrator-harness/disk-floor.test.sh — the age-seam polarities (genuinely unset, set-but-empty, unusable, literal 0, leading-zero 0400, valid override)",
    note: "age floor for the LANE-SCRATCH class, resolved by the same disk_floor_num() coercion and therefore with the same never-0 contract. Kept a separate term from the stale-copy floor above because the two classes are reclaimed by different sweeps (`disk_floor_reclaim_copies` vs `disk_floor_reclaim_scratch`) and one can move without the other.",
  },
  {
    name: "REAP_WT_MIN_AGE_MINUTES",
    owners: ["scripts/pi-reap-worktrees.sh"],
    value: "${REAP_WT_MIN_AGE_MINUTES:-45}",
    axis: "reap",
    guardedBy: "scripts/pi-reap-worktrees.test.sh G6e + G6f (rule 7, too-young)",
    note: "the reaper's too-young rule: NOTHING younger than this is removable, whatever else the rules say. It is the one clause that protects work a lane is actively writing, so it outranks the merged/aged/classification rules rather than being weighed beside them (#2756). NOTE the citation is deliberately only pi-reap-worktrees.test.sh: scripts/disk-reaper.test.sh:170 sets REAP_WT_MIN_AGE_MINUTES=0 in its own wrapper, i.e. it DISABLES rule 7 so its fixtures are not gated by it — it neither pins the 45 nor the behaviour, and citing it here would be a guard claim that reads backwards.",
  },
  // — REAP_WT_PRESERVE_KEEP_DAYS: REGISTERED ABOVE, NOT HERE —
  // This branch used to carry its OWN registration for that term, and the merge at 74ce0d413 kept BOTH: the
  // copy inherited from `origin/main` (#3503, `axis: "retention"`, `guardedBy: NONE`) at the REAP_WT_*
  // block and this one (`axis: "reap"`, guarded by `pi-reap-worktrees.test.sh G2aa`). Nothing rejects a
  // duplicate — `forwardViolations` is per-term and the test builds a `Map` by name — so the later entry
  // silently shadowed the earlier and the registry whose stated job is to be the ONE place a bound's
  // movement is visible held two accounts of it, differing in `axis`, `guardedBy` and `note` (fresh review
  // of PR #3399, P2 — REPRODUCED: `origin/main` has one occurrence, this head had two).
  // ⛔ THE COMMENT THAT STOOD HERE ALSO BECAME FALSE, WHICH IS WHY IT IS DELETED RATHER THAN REWORDED: it
  // described itself as "a BYTE-IDENTICAL COPY of the one PR #3431 registers" — while the copy that landed
  // (#3503) is not byte-identical to the one this branch wrote. It also said "whichever lands second should
  // drop its own copy", which is now an instruction with an addressee: #3503 is on `main`, so THIS branch is
  // the one that drops its copy. The term stays registered exactly once, by the entry that landed first.
  // ⛔ AND NOTHING IS LOST BY DROPPING IT HERE: `verify`'s reverse scan wants the term registered, not
  // registered twice, and #3503's entry is in the same file under REAP_WT_AGED_DAYS / REAP_WT_MERGED_AGE_DAYS.
  {
    name: "MIN_AGE",
    owners: ["scripts/orchestrator-harness/lane-container-reap.sh"],
    value: "${LANE_CONTAINER_MIN_AGE:-14400}",
    overrides: ['--min-age) MIN_AGE="${2:-$MIN_AGE}"'],
    axis: "reap",
    guardedBy: "scripts/orchestrator-harness/lane-container-reap.test.sh — case B keeps a container YOUNGER than the floor and case A reaps one past it (the too-young rule, not the default value; the default is pinned by `value` above)",
    note: "#2868/#2870 lane test-DB containers: a container younger than four hours is never reaped, which is what stops the sweep from killing a test database a lane is still using. The bare name `MIN_AGE` is in-family by SHAPE, and registering it makes the gate STRICTER, not blind: `reverseViolations` matches name AND owner, so a future script reusing the bare name fails the reverse scan by design — the correct fix then is to rename that declaration (`X_MIN_AGE`, as `CR_MIN_AGE`/`VENV_MIN_AGE` already do), NOT to add the new file to this term's owners, which would demand it carry this exact default and declaration count.",
  },
  // — the #1881 fix lane: three MORE reverse-scan reds inherited from main —
  // Measured 2026-10-29 at `890544aff` (the #1881 head, whose base carried them): `verify` went RED
  // with FOUR violations — `IDLE_S`, `MIN_SESSION_AGE_S` and `TRIGGER_BACKSTOP_S` in two files — all
  // of them byte-identical to `origin/main`, i.e. unattributable to the diff that inherited them and
  // red for every PR cut from that base. Registered, not exempted: each IS a liveness/stall bound
  // whose value a change must be visible on. HOW the scan reaches them differs, and that is the point
  // of recording them here — `IDLE_S` carries a family token (`IDLE`) plus a bound suffix, while
  // `MIN_SESSION_AGE_S` and `TRIGGER_BACKSTOP_S` are caught by SHAPE (`_AGE_S`) and by
  // `BACKSTOP`+`_S`, so none of the three can be found by grepping for the family alone.
  {
    name: "TRIGGER_BACKSTOP_S",
    owners: ["scripts/install-repair-service.sh", "scripts/pr-repair-loop.sh"],
    value: "REPAIR_TRIGGER_BACKSTOP_S:-1800",
    axis: "gate",
    guardedBy: NONE,
    note: "the repair actuator's BACKSTOP: the demoted timer that fires a `--trigger` pass when the event-driven front end has not run for 30 minutes (#2732). Both owners declare it from ONE env var with the same default — the installer writes the systemd unit that sets the timer, and the loop reads it — so they are registered as co-owners rather than exempted as a duplicate: a divergence between them is exactly the drift the reverse scan exists to catch. Registered rather than exempted because a 0 here would make the backstop fire continuously and a huge value would retire the sweep silently. DISCLOSED, not modelled: `scripts/pr-doctor-trigger.py:257` holds a THIRD copy of the number as the `--backstop` argparse default, and the declaration scan cannot see it AT ALL — its corpus is `extensions/**/*.{ts,mjs}` plus `scripts/**/*.{sh,ts,mjs}` (`stallScanFiles`), so no Python declaration is ever read, in any form (`BACKSTOP_S = 1800` would be equally invisible); the loop always passes the value explicitly, so a drift there is observable only when something runs the trigger without a backstop.",
  },
  {
    name: "IDLE_S",
    owners: ["scripts/orchestrator-harness/lane-bound.sh"],
    value: "IDLE_S=\"\"",
    overrides: ['IDLE_S="$2"', 'IDLE_S="$(num_or "${LANE_BOUND_IDLE_S:-}" 2700)"'],
    axis: "kill",
    guardedBy: NONE,
    note: "lane-bound's idle bound — the `stalled` clause that kills a lane whose output has not grown and whose CPU has not advanced for this long. THREE declaration lines, and the REGISTERED DEFAULT IS THE THIRD: the first is the empty initializer (kept first so `-n` can distinguish \"unset by any seam\" from \"explicitly empty\"), the second is the `--idle` CLI override, and the third resolves the env seam `LANE_BOUND_IDLE_S` against the 2700 s literal — which is why `value` pins the initializer and the two seams are recorded as overrides. `guardedBy: NONE` is deliberate and not a gap: the CLI/env seam is exercised by the lane-bound suite through its ENV spelling (`LANE_BOUND_IDLE_S=2`), which never mentions the bare symbol, so citing that file here would be the exact misattribution the citation test refuses. The literals and the declaration count are pinned by this registry's forward check.",
  },
  {
    name: "MIN_SESSION_AGE_S",
    owners: ["scripts/orchestrator-harness/orphaned-harness.sh"],
    value: "MIN_SESSION_AGE_S:-600",
    axis: "reap",
    guardedBy:
      "scripts/orchestrator-harness/orphaned-harness.test.sh — OH1/OH2 (a dead harness lane PAST the floor is named with its PR; a live one is not), OH8 (a just-spawned session with no `pi` descendant YET is NOT named — the too-young direction, which NOTHING drove before: `NEW` was computed and documented 'must NOT be named' from the day the suite landed, so a floor lowered to 0 stayed GREEN), and OH9 (a session armed at `NOW - 300` is NOT named, so any floor lowered to five minutes or less is caught — because the comparison is `-ge`, a 300 s floor names it and OH9 reds; the report reads its own clock at read time, so what it sees is `300 + elapsed` and a 301 s floor reds OH9 as soon as one second has elapsed rather than leaving it reliably green). What the three cases do NOT pin is the exact `600`: OH8 and OH1 bracket it by a factor of 200 and OH9 pins only its magnitude, so the exact value is pinned by `value` above, in the `MIN_AGE` row's precedent, and NOT by a boundary case — the report reads the wall clock, so a fixture 599 s old is 600 s old one second later and cannot pin an integer boundary without making the suite flaky. The two MUTANTS: M1 deletes the `dead && age >= floor` clause and turns OH1 RED; M3 replaces the floor OPERAND with a literal past every fixture and turns OH1 RED with the clause intact — i.e. M3 pins the COMPARISON, not the default's value, and is not a `Constant Replacement` mutant.",
    note: "the orphan REPORT's AGE FLOOR: a harness session whose panes hold NO live `pi` descendant is 'dead', and naming requires BOTH that AND age >= the floor. A worker that has just been spawned holds no `pi` YET, so without this floor a lane would be reported as an orphan during its LAUNCH window — from spawn until the agent exists, which is short but is not the floor's business — and the report would be unreadable exactly when an operator is hunting the real ones. The 600 s is a GRACE, not the length of that exposure: a lane that HOLDS a live `pi` is never named at any age (OH2's 1000 s-old live session is not named), so the coverage the floor actually adds past the launch window is a session whose agent has already exited — genuinely dead, merely between incarnations. It decides REPORTABILITY only, and the script is READ-ONLY (`orphaned-harness.sh` stops nothing, kills nothing, deletes nothing). ⚠️ NO ACTUATOR CONSUMES THIS FLOOR TODAY, stated so the row does not read as remediated: `scripts/orphan-reap.py` reaps a different class (ppid-1 test/tooling orphans) and its gate 2 lists `tmux` among the KEEP-HUMAN ancestors, so it refuses a dead `merge-*` session outright and never touches the unit surface at all, and nothing else reads this report's output. A 0 here therefore names a freshly-spawned lane during its launch window; it does not cause any reaping. Caught by the reverse scan by SHAPE (`_AGE_S`) — the name carries no family token. The age is the session's own `session_created` delta, so an UNREADABLE age is 'cannot tell' and is never named — the absence of a reading is not a verdict.",
  },
  // — kill axis: the remote-dispatch receiver's operator-supplied backstop (#4391). The
  //   reverse scan caught it the day the receiver landed on main (agent-infra CI `verify`:
  //   `cell-dispatch-recv.sh: BACKSTOP_S … not in the registry and is not exempt`).
  //   REGISTERED rather than exempted: it IS a liveness bound — the receiver kills a dispatch
  //   whose worker has not finished inside it — so exempting it would be the silent escape the
  //   registry exists to prevent. It is the same SHAPE as `IDLE_S` / `CR_MIN_AGE` above: an
  //   empty initialiser plus a CLI seam, which is why the initialiser is `value` and the seam is
  //   an `override`.
  {
    name: "BACKSTOP_S",
    owners: ["scripts/orchestrator-harness/cell-dispatch-recv.sh"],
    value: 'BACKSTOP_S=""',
    overrides: ['BACKSTOP_S="${2:-}"', 'BACKSTOP_S="$M_BACKSTOP"'],
    axis: "kill",
    guardedBy: NONE,
    note: "the receiver's backstop in SECONDS: `--backstop-s` sets it (the second declaration). ⛔ AN UNSET VALUE IS NOT UNBOUNDED (corrected in review cycle 21): the receiver then emits `s:backstop_s` with an empty value and supplies no backstop of its OWN, but the LAUNCHER applies `LANE_BACKSTOP_S` — `nonblocking-dispatch.sh` resolves `T=\"${LANE_BACKSTOP_S:-}\"` when no timeout was given and refuses (78) if the box cannot resolve it — and that symbol is registered in this file as `${LANE_BACKSTOP_S:-36000}`. So an unset `--backstop-s` silently substitutes the 10-hour lane backstop, which is why this row must not be read as 'no bound'. Recorded with the initialiser as `value` for the same reason `IDLE_S` is: `-n` has to distinguish unset-by-any-seam from explicitly-empty. The bound itself is enforced where it is USED (a non-integer or < 1 is refused at load, exit 2 — `_valid_uint`), so `guardedBy: NONE` is not a gap: no suite pins the exact integer, because there is no shipped default to pin. Owner: agent-infra#4391; registered here by agent-infra#4408 (which could not land while this reverse violation reddened `verify` on every PR).",
  },
];

/**
 * Explicit carve-outs from the reverse scan. Each MUST carry a substantive
 * rationale. TWO reasons are admissible, and a reader must be able to tell which
 * one a row takes: (a) the identifier is NOT a stall/liveness bound at all (the
 * original purpose — a measurement, a retention floor); or (b) it IS a real
 * stall/liveness bound whose DECLARATION ARITY no single registry row can
 * express (the ONE-NAME/TWO-SITES shape `RUNNER_WORK_MIN_AGE`'s note records for the bare
 * `MIN_AGE` — two SHIPPED owners at values that must differ, resolved there by RENAMING;
 * here the second site is a TEST FIXTURE rather than a second floor) — in which case the
 * rationale must also say how the VALUE is pinned elsewhere, because this list
 * removes the declaration from the gate and nothing else.
 */
export const STALL_SCAN_EXEMPTIONS: readonly Exemption[] = [
  {
    symbol: "_WREAP_WINDOW_MIN",
    rationale:
      "#3793 — the #2104 reaper's two-sample WINDOW (`4d56e7cc8`), carried in TWO files at DIFFERENT arities, so no single registry row can hold it. `scripts/orchestrator-harness/orch-loop.sh` is the DEFINITION: two lines (`_WREAP_WINDOW_MIN=\"${WREAP_WINDOW_MIN:-6}\"` and its `is_num` fallback). `scripts/orchestrator-harness/selftest.sh` is FIVE lines and not one of them defines the bound: the suite's OWN SHELL assigns 0 (`_WREAP_WINDOW_MIN=0`, the line that makes every sibling arm inherit 0, disarming the window for the arms whose subject is something else), `_wreap_verdict_win` sets 6 inside its own subshell to drive the too-young side, and the remaining three are fixture preludes that also set 0 (the `rl.sh`, `rl2.sh` and `rr.sh` preludes). ⛔ SITES ARE CITED BY SYMBOL, NOT BY LINE, and the history is stated precisely because an earlier revision of this very sentence got it wrong: each `:NNN` into `selftest.sh` was EXACT when the arms landed, and then the four refs BELOW the added comment block drifted by +10 in the next commit of this same PR (which is where round-1's fix inserted 11 comment lines for 1), while the three above it did not move at all. So the drift was self-inflicted and is inherent to citing lines in the file being edited — the same failure mode this exemption's own rationale is about, a pointer that reads as a fact and is not one. The forward check demands that EVERY owner of a term declare it exactly `1 + overrides.length` times, so the only row that could name both owners would have to record one of them as carrying a count it does not — a false record, which is the failure mode this registry exists to prevent. Registering the definition alone is equally red: the reverse scan then reports the selftest's fixture assignments as a registered term re-declared in a file that is not an owner. This is the `X_MIN` collision recorded in `RUNNER_WORK_MIN_AGE`'s note, with a TEST FIXTURE as the second site rather than a second floor — the shape the registry has no row for, which is what an exemption carrying this rationale is for. ⛔ THE VALUE IS PINNED BY TWO ARMS ADDED WITH THIS EXEMPTION, because the earlier state of this class is the reason it is declared here at all: `4d56e7cc8` shipped the bound with NOTHING measuring either literal — every window-sensitive arm in the suite inherited the ambient `0` that the suite's own shell assigns (`_WREAP_WINDOW_MIN=0`), and `1 >= 0` is true for any default, so the shipped number was never read. `_wreap_verdict_def` unsets the variable so `_wreap_verdict` resolves the shipped `${_WREAP_WINDOW_MIN:-6}`, and requires a flat reading across a 3600 s gap to be IDLE (rc 0) — a default past 60 min turns the same baseline into UNKNOWN (rc 2) and reds it (verified by mutation: the consumer's `:-6}` rewritten to `:-120}` yields rc 2); and because `reapw_prelude` extracts FUNCTIONS only, the DECLARATION's default never enters the extracted unit, so that literal is pinned by the `grep -qF` SHAPE arm that sits beside it. ⛔ WHAT THAT SHAPE PIN DOES AND DOES NOT BUY, stated because claiming more would be false: the grep pattern IS the literal, so it pins that the declaration still reads `:-6}` and forces an edit here whenever the declaration moves — a tripwire, not an invariant. It does NOT tie `orch-loop.sh:2183` to the consumer fallback at `:2357`, which the behavioural arm above brackets only at `<= 60` min (its baseline is 3600 s, so `mmin` is 60); nor does it read the other two literal sites, `:2184` (`_WREAP_WINDOW_MIN=6`) and `:2485` (the operator-facing `window=${_WREAP_WINDOW_MIN:-6}m` log). Pinned: the declaration's exact `6`, and the consumer's `<= 60`. NOT pinned: their equality, and those two sites — tracked in #3804, filed with this exemption, rather than asserted as covered. ⚠️ DISCLOSED, not modelled: unlike a registered row — which reds when a term is declared in a file the registry does not list as an owner — an exemption is keyed on the SYMBOL ALONE (`declared-surface.ts`'s `reverseViolations` consults the exemption map only for an UNREGISTERED symbol), so a FUTURE third file declaring `_WREAP_WINDOW_MIN` is invisible to this gate — the carve-out is SYMBOL-WIDE, not file-scoped, and it is only that today's two declaring files are in fact the two above. Found while merging #3712, whose diff is untouched by any of it.",
    owner: "#3793",
  },
  {
    symbol: "EDGE_REAP_MS",
    rationale:
      "live e2e harness socket-close delay in a load-balancer test script, not a session-liveness bound",
    owner: "#1068",
  },
  {
    symbol: "CR_AGE",
    rationale:
      "a MEASURED age in seconds (the claim commit's own %ct subtracted from now), never a bound: the `_AGE` suffix rule matches the accumulator's initializer line, but the value is read from the claim commit and compared against the registered CR_MIN_AGE floor. Registering it as a term would put a measurement in a vocabulary of bounds",
    owner: "#2246",
  },
  {
    symbol: "CIQ_AGE",
    rationale:
      "a MEASURED age in seconds — how old the cached CI-queue reading is (0 on a fresh read, the record's own `at=` delta on a cache hit) — printed in the verdict token so an operator can judge it. It is never a bound: the freshness DECISION is `CIQ_STALE_MAX`/`CIQ_TTL`, and the age is compared against them, not used as one. The `_AGE` suffix rule matches its initializer/assignment lines. Registering it as a term would put a measurement in a vocabulary of bounds, exactly as CR_AGE is exempted (#2333 review)",
    owner: "#2426",
  },
  {
    symbol: "LANE_ARM_SNAPSHOT_AGE",
    rationale:
      "a MEASURED age in seconds — the wall time a lane-arm pass spent obtaining its own sample, exported to the queue renderer and stamped into the queue header as `snapshot_age=<N>s` so a reader can judge the datum's currency. It is never a bound: the freshness DECISION is LANE_ARM_SNAPSHOT_MAX_AGE (registered on its own row above), and this age is what that bound is COMPARED AGAINST. The `_AGE` suffix rule matches the `export LANE_ARM_SNAPSHOT_AGE` line. Registering it as a term would put a measurement in a vocabulary of bounds, exactly as CR_AGE and CIQ_AGE are exempted — the failure this exemption guards against is a stamp that reads zero seconds on every row because it was arithmetic rather than a measurement, which is fixed by measuring it, never by registering it",
    owner: "#1567",
  },
  {
    symbol: "DEFAULT_TASK_RUNS_MAX_AGE_MS",
    rationale:
      "durable task-run RECORD retention age (7 days) in shared/task-runs.ts — a disk-retention backstop for the run-record/log tree, not a session or child liveness bound (the byte cap binds first in practice); paired with the live-pid / settle-grace guard so it never evicts an in-flight lane",
    owner: "#1662",
  },
  {
    symbol: "REC_DEPLOYED_AGE",
    rationale:
      "a MEASURED age in seconds — the wall age of the commit this box actually RUNS (`now - commit_ct`), stamped into the pass record as `deployed_age_s` and printed by `fleet-health.py` as \"running code 6d old\" — never a bound (agent-infra#4237). The staleness DECISION is made by `harness-apply-pass.sh`'s own grade (the farm's content fingerprint and the `origin/main..ref` relation); this number is what a READER judges that grade against, which is why nothing compares against it. The `_AGE` suffix rule matches its initializer and its `unknown` pre-assignment, and registering it as a term would put a measurement in a vocabulary of bounds — the same rationale as CR_AGE (#2246), CIQ_AGE (#2426) and LANE_ARM_SNAPSHOT_AGE (#1567). ⛔ The failure this exemption guards against is the reason #4237 existed at all: a stale-farm red carried NO age anywhere, so a six-day-old farm read as healthy, and the fix is to MEASURE the age and publish it, never to register it as a bound",
    owner: "#4237",
  },
];

// ── scan specification ──────────────────────────────────────────────────────

/**
 * Name families whose bounds belong in the registry. `REAP` is included because
 * the fleet reaper's staleness bounds are stall terms in the issue's own
 * vocabulary; the `boundSuffixes` shape rule is what keeps the worktree
 * reaper's subprocess timeouts (`REAP_WT_*_TIMEOUT`) out.
 */
export const SCAN_NAME_FAMILIES = [
  "STALL",
  "SILENCE",
  "IDLE",
  "STUCK",
  "REAP",
  "FRESH",
  "BACKSTOP",
  "FIRST_MESSAGE",
  "HEARTBEAT",
] as const;

/** Bound shapes — a family token alone is not enough (see `inFamily`). */
export const SCAN_BOUND_SUFFIXES = [
  "_MS",
  "_S",
  "_SEC",
  "_SECONDS",
  // The orphan reaper's active-CPU floor is measured in CENTISECONDS (`ps -o
  // time` resolution); without this the reverse name scan could not see it at
  // all (#1863 F9).
  "_CENTISECONDS",
  "_MIN",
  "_MINUTES",
  "_HOURS",
  "_DAYS",
  "_THRESHOLD",
  "_FRACTION",
  "_RATIO",
] as const;

/** Age-shaped bounds carry no family token at all (`MAX_AGE`, `MAX_AGE_DAYS`). */
export const SCAN_AGE_SUFFIXES = ["_AGE", "_AGE_MS", "_AGE_S", "_AGE_HOURS", "_AGE_DAYS"] as const;

/** Files the registry is asserted over. Excludes tests — they are not producers. */
export function stallScanFiles(root: string, errors?: string[]): string[] {
  const isTest = (n: string) => /\.test\./i.test(n) || /^test-/i.test(n);
  return [
    ...collectFiles(root, "extensions", (n) => /\.(ts|mjs)$/.test(n) && !isTest(n), 6, errors),
    ...collectFiles(root, "scripts", (n) => /\.(sh|ts|mjs)$/.test(n) && !isTest(n), 6, errors),
  ];
}

/** The scan spec consumed by the registry test. */
export function stallScanSpec(root: string): ScanSpec {
  const walkErrors: string[] = [];
  return {
    files: stallScanFiles(root, walkErrors),
    families: SCAN_NAME_FAMILIES,
    boundSuffixes: SCAN_BOUND_SUFFIXES,
    ageSuffixes: SCAN_AGE_SUFFIXES,
    walkErrors,
  };
}

/** Repo root from a module-relative path. */
export function repoRoot(moduleDir: string): string {
  return path.resolve(moduleDir, "../..");
}
