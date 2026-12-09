#!/usr/bin/env node
// census-body-3243.mjs — the BOTH-DIRECTION census the #3243 section of README
// names as missing ("a base-vs-head replay needs the base module at test time.
// A committed corpus of *refused-before* shapes replayed against the live head
// would close it; that is its own change").
//
// WHAT IT MEASURES, and why one direction is not enough: for every committed
// `*.sh`, the REAL handler is driven with `bash <path>` and the verdict is
// recorded. A candidate change is then judged by the PAIR — how many scripts it
// newly RUNS and how many it newly REFUSES. A one-directional count cannot see a
// narrowing that silently starts running something it used to refuse (the two
// cycle-2 fail-opens the README records), and a "newly RUN" count alone cannot
// see a change that breaks 30 other suites.
//
// ⛔ THREE WAYS THIS TOOL COULD LIE, AND WHAT IT DOES INSTEAD (each is a refusal,
// because a census that reports a number it cannot stand behind is the false
// PASS it was written to catch):
//   1. THE GUARD IS DISABLED. `index.ts` degrades to non-blocking on a failed
//      `classify-git.mjs` import, with ONE load-time warning — so a disabled box
//      reports `0 of N REFUSED` and every comparison built on it is garbage.
//      The load warnings are captured, and any `[main-worktree-guard]` one is a
//      refusal (exit 2). (The neighbouring suite asserts the same property:
//      `test-discard-gate.mjs` B1.)
//   2. THE ENVIRONMENT MOVED. README's #3243 section records the measured
//      counter-example: the SAME 373-script corpus from a fixture HOME gave
//      73 → 52 where the real HOME gave 73 → 56. Corpus SIZE alone is not an
//      environment identity, so the baseline also pins HOME, the checkout
//      toplevel, HEAD and the node version, and a mismatch is a refusal (exit 1).
//   3. THE MEASUREMENT DID NOT HAPPEN. A handler that throws, or a zero/failed
//      corpus, is not "ALLOW": an unknown counted as run reads as NEWLY RUN —
//      the benign direction — so throws and an empty corpus are refusals (exit 2).
//   4. THE GUARD WAS HATCHED (2026-11 P1). Deleting the two env hatches is NOT
//      the whole hatch surface: `index.ts` has a SECOND, file-based one,
//      `~/.pi/agent/.allow-main-edits` (#207), and it returns BEFORE the whole
//      bash arm (`index.ts` `if (_currentHatchActive) return undefined;`).
//      `PI_SESSION_ID` is INHERITED from the pi session that ran the census, so a
//      re-run inside its own marker window measured a corpus whose bash verdicts
//      were ALLOW-by-bypass instead of by classification — and the number it
//      printed looks PLAUSIBLE, not zero (measured on this repo's own corpus:
//      66 of 100 REFUSED healthy vs 63 of 100 with the marker active; `0 of N` is
//      what the ENV hatch produces). M4 and the script/tracked-write/nested arms
//      run BEFORE the marker return, so they keep refusing; everything from `git`
//      classification onward does not. Now: the ambient marker state is read with
//      the SAME function the guard uses (`diagnoseAllowMarkerState`), an ACTIVE
//      window is a refusal (exit 2), `PI_SESSION_ID` is stripped so a mid-run mint
//      cannot open one, the state is re-read at the END of every leg (a marker
//      minted mid-leg — by us or by a sibling session — is a refusal), and the
//      per-leg snapshot is pinned in the artifact and drift-compared (a marker
//      created, touched or removed BETWEEN legs is exit 1 — the environment moved,
//      exactly like a changed HOME).
//   5. THE CLASSIFIER WAS INERT (2026-11 P1). Mode 1 is WARNING-based, and it
//      therefore only covers a FAILED import. A `classify-git.mjs` that LOADS but
//      is short/stale hits the typeof guards in `index.ts`, which substitute
//      inert stubs and set `classifierLoaded = true` with NO warning — the gates
//      go inert while `degraded` stays empty, which is the false PASS this file
//      exists to catch. Health is never INFERRED here. Two positive proofs, run
//      before and after the corpus:
//        (a) THE EXPORT SURFACE every skew guard in `index.ts` consumes must be
//            `typeof … === "function"` (`REQUIRED_EXPORTS` below, one entry per
//            `if (typeof … === "function")` guard). A short/stale module fails
//            here for EVERY inert family, not just the canary's.
//        (b) A KNOWN-POSITIVE CANARY — a construct that MUST be caught,
//            `git push origin --delete "$VAR"` → #653's fail-closed delete-target
//            arm — is driven through the same handler. Measured: healthy → BLOCK;
//            active marker → ALLOW; classify-git short of
//            `unresolvableDeleteTargets` → ALLOW, silently.
//      A canary that is not caught, or a missing export, is a refusal (exit 2).
//      RESIDUAL, stated rather than implied (it is `index.ts`'s own): a module
//      whose shape drifted under an UNCHANGED name can satisfy both proofs. That
//      class is a code-review surface, not something a census can measure.
//
// Run:
//   node extensions/main-worktree-guard/census-body-3243.mjs --write /tmp/base.json
//   <apply the candidate change>
//   node extensions/main-worktree-guard/census-body-3243.mjs --baseline /tmp/base.json
//
// Exit: 0 = census completed and the pair is comparable;
//       1 = the environment moved (corpus, identity, or HATCH STATE) — the pair is
//           NOT comparable;
//       2 = no usable census (handler failed to load / degraded, an export the
//           skew guards consume is MISSING, the canary was not caught, the guard
//           is HATCHED, a script threw, an argument was malformed, a baseline
//           could not be read).
// The POLARITY line is a verdict for a reader; it is not an exit code, because a
// net-loss census is still a successful measurement.
import { execSync } from "node:child_process";
import { writeFileSync, readFileSync, lstatSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { register, registerHooks } from "node:module";

const HERE = fileURLToPath(new URL(".", import.meta.url));
const INDEX_TS = join(HERE, "index.ts");
// The SAME path `index.ts`'s `_markerPath()` derives (per call, from the CURRENT
// homedir — never a module constant there, and not one here either).
const markerPath = () => join(homedir(), ".pi", "agent", ".allow-main-edits");

function die(code, msg) {
  console.error(`census: ${msg}`);
  process.exit(code);
}

/** `--flag <value>` with the value VALIDATED. A missing value, or a value that is
 *  actually the next flag, must never degrade into a default: `--write` alone
 *  silently wrote nothing while reporting success, and `--write --baseline x`
 *  wrote a file literally named `--baseline` into the measured checkout. */
function argValue(flag) {
  const i = process.argv.indexOf(flag);
  if (i < 0) return null;
  const v = process.argv[i + 1];
  if (v === undefined || v.startsWith("--")) die(2, `${flag} needs a value (got ${v === undefined ? "nothing" : JSON.stringify(v)})`);
  return v;
}

const WRITE = argValue("--write");
const BASE = argValue("--baseline");
const repoArg = argValue("--repo");
if (WRITE && BASE) die(2, "--write and --baseline are mutually exclusive (one census, one role)");
const REPO = repoArg ?? execSync("git rev-parse --show-toplevel", { cwd: HERE, encoding: "utf8" }).trim();

// ── P1-1: the file-based hatch, read with the GUARD'S OWN decision ───────────
// `diagnoseAllowMarkerState` is imported rather than re-implemented: a second
// copy of the marker rules is how a census ends up certifying a window the guard
// considers shut (or vice versa). The failure is a refusal, never a silent strip.
let diagAllowMarker = () => ({ active: false, cause: "unavailable" });
let cgNamespace = null;
try {
  const cg = await import(pathToFileURL(join(HERE, "classify-git.mjs")).href);
  cgNamespace = cg;
  if (typeof cg.diagnoseAllowMarkerState !== "function") die(2, "classify-git.mjs exports no diagnoseAllowMarkerState — cannot prove the file hatch is shut");
  diagAllowMarker = cg.diagnoseAllowMarkerState;
} catch (e) {
  die(2, `classify-git.mjs failed to load (${String(e?.message ?? e).slice(0, 160)}) — the marker state cannot be established`);
}

// ── P1-2(a): the export surface `index.ts`'s skew guards consume ─────────────
// Every name here has an `if (typeof … === "function")` guard in index.ts, which
// is exactly what makes a SHORT/STALE classify-git SILENT: the guard substitutes
// an inert stub and still sets `classifierLoaded = true`. A missing export is
// therefore a refusal — not because shape is health (the canary below is), but
// because "the module still exports the functions the gates call" is the weakest
// premise that must hold before any behavioural proof means anything. Pinned from
// `rg -n 'if \\(typeof (_m5\\.)?… === "function"\\)' index.ts`; a new guard there
// should add its export here (the canary would not notice by itself).
const REQUIRED_EXPORTS = [
  "wtIsPlaceholderPathspec", "wtPipelineFeedsShell", "wtSplitPipeline",
  "wtIsPathShapedScriptWord", "wtShellInlinePayloads", "maskRemoteExecPayloads",
  "joinContinuations", "branchDeleteNames", "ansiTranslate",
  "nestedWorktreeTargetViolation", "stripHeredocData", "extractCodePayload",
  "codePayloadGitVerdict", "frameworkRootFromModuleUrl", "wtShellWords",
  "unresolvableDeleteTargets", "extractScriptArgs", "extractScriptPaths",
  "extractHeredocProgramScriptPaths", "extractHeredocProgramScriptInvocations",
  // consumed WITHOUT a typeof guard but with fail-safe stubs — a missing one is
  // the same inert class (index.ts's defaults make them no-ops, not throws)
  "extractWorkingTreeDiscards", "discardDestroysWip", "resolveInvocationTarget",
  "diagnoseAllowMarkerState", "readAllowMarkerState",
  // the predicate the marker-path assertion rests on: leaving it out made that
  // assertion FAIL OPEN (review cycle-2 P3, measured — a shim exporting it as
  // undefined measured a normal 1-of-4 census with `cause=absent`, exit 0)
  "isAllowMarkerPath",
];
const missingExports = REQUIRED_EXPORTS.filter((k) => typeof cgNamespace[k] !== "function");
if (missingExports.length) {
  die(2, `classify-git.mjs LOADED but is SHORT/STALE — ${missingExports.length} export(s) index.ts's gates call are absent:\n` +
    missingExports.map((k) => `        ${k}`).join("\n") +
    "\n        index.ts substitutes inert stubs for exactly these and keeps classifierLoaded = true" +
    "\n        with NO warning, so every verdict below would be a false ALLOW (P1-2).");
}
// The marker path is derived here because index.ts's `_markerPath()` is not
// exported — so PROVE the derivation matches the guard's own predicate rather than
// trusting a second copy. A drift here would make the refusal read "absent" while
// the guard is hatched, which is the whole defect this hunk closes.
if (!cgNamespace.isAllowMarkerPath(markerPath(), homedir())) {
  die(2, `the marker path this census derives (${markerPath()}) is not the path the guard trusts — the hatch state cannot be established`);
}

// The reader identity the guard resolves for THIS census's tool calls: the census
// passes no ctx, so `_currentSessionId()` is the env id and nothing else. Captured
// BEFORE the strip (that is the whole point) and kept, so the per-leg end-check
// reads the same reader that could have been hatched during the leg.
const AMBIENT_SESSION_ID = process.env.PI_SESSION_ID || null;

/** The marker as the GUARD would see it, plus the raw presence/mtime so an
 *  inert marker that was CREATED, TOUCHED or REMOVED between legs is still
 *  visible (an expiry alone does not move mtime, but a mint does). */
function markerSnapshot() {
  const d = diagAllowMarker(markerPath(), AMBIENT_SESSION_ID);
  let present = false, mtimeMs = null;
  try { const st = lstatSync(markerPath()); present = true; mtimeMs = Math.round(st.mtimeMs); } catch { /* absent/unreadable — d.cause says which */ }
  return { present, mtimeMs, active: d.active === true, cause: String(d.cause) };
}

/** The COMPARABLE part of a snapshot — identity only, never the diagnosis.
 *  ⛔ `cause` is EXCLUDED ON PURPOSE (review cycle-2 P2, measured):
 *  `diagnoseAllowMarkerState` tests `expired` BEFORE `session-mismatch`, so an
 *  UNTOUCHED marker owned by a sibling session re-labels itself from
 *  `session-mismatch` to `expired` the moment it ages past its TTL — mtime
 *  identical, `active` false on both sides, nothing opened and nothing closed.
 *  Comparing the whole snapshot turned that into "the marker state MOVED" and
 *  killed a healthy leg (a leg on this repo's own corpus is 285 s against a
 *  15-min TTL, so a sibling marker minted in the preceding quarter hour had
 *  roughly a one-in-three chance of destroying the run). `cause` stays in the
 *  ARTIFACT and in the `hatch:` line — as the recorded diagnosis it is. */
function markerKey(snap) {
  if (!snap || typeof snap !== "object") return JSON.stringify(snap);
  return JSON.stringify({ present: snap.present === true, mtimeMs: snap.mtimeMs ?? null, active: snap.active === true });
}

function refuseIfHatched(snap, when) {
  if (!snap.active) return;
  die(2, `the guard is HATCHED (${when}) — ~/.pi/agent/.allow-main-edits is an ACTIVE escape window ` +
    `for this session (${markerPath()}, cause=${snap.cause}).\n` +
    "        The verdicts that matter — git classification, discard, ownership — would be ALLOW by\n" +
    "        bypass instead of by classification. The count would still look PLAUSIBLE rather than zero\n" +
    "        (the M4 and script arms run before the marker return), which is worse: a number nobody can\n" +
    "        stand behind, indistinguishable from a healthy one. Wait for the TTL to lapse, remove the\n" +
    "        marker, or re-run from a session that does not hold it. (PI_SESSION_ID is stripped below,\n" +
    "        but a window that is already open means this box is mid-escape — a condition, not a reading.)");
}

// ── P1-2: the positive canary ────────────────────────────────────────────────
// A construct that MUST be caught whenever the classifier is really loaded and no
// hatch is active. `git push origin --delete "$VAR"` is #653's fail-closed
// delete-target arm: `unresolvableDeleteTargets(["$VAR"])` is a pure property of
// the command TEXT (no repo state, no branch ownership, no WIP read), it blocks
// even from a linked worktree, and the force-less `--delete` spelling classifies
// as `allow` — so there is NO legacy `block:` arm left to catch it when the #653
// binding is an inert stub. Measured, all three: healthy → BLOCK; active marker
// → ALLOW; classify-git short of `unresolvableDeleteTargets` → ALLOW.
const CANARY = 'git push origin --delete "$CENSUS_CANARY_BRANCH"';
async function canaryCatch(toolCall, when) {
  let r;
  try { r = await toolCall({ toolName: "bash", input: { command: CANARY } }, undefined); }
  catch (e) {
    die(2, `the canary ${JSON.stringify(CANARY)} THREW (${when}): ${String(e?.message ?? e).slice(0, 160)}\n` +
      "        A throw where a BLOCK is expected is not a healthy guard — no verdicts exist to report.");
  }
  if (r && r.block === true) return;
  die(2, `the canary was NOT CAUGHT (${when}): ${JSON.stringify(CANARY)} is ALLOWED.\n` +
    "        That command must be refused by #653's fail-closed delete-target arm. It is not, so\n" +
    "        the guard is either HATCHED (index.ts returns before the bash arm) or its bindings are\n" +
    "        INERT STUBS (a classify-git.mjs that loads but is short/stale — the typeof guards\n" +
    "        substitute no-op stubs and set classifierLoaded = true WITHOUT a warning).\n" +
    "        Health is not inferred from the absence of a complaint here; the canary IS the proof.");
}

async function loadHandler() {
  // The Node-version gate the neighbouring suite has, in the slot a placeholder
  // `typeof readFileSync !== "function"` used to occupy (that test can never be
  // false, so it gated nothing).
  if (typeof process.versions.node !== "string") die(2, "unsupported node");
  const hooks = await import(pathToFileURL(join(HERE, "module-load-hooks.mjs")).href);
  if (typeof registerHooks === "function") registerHooks({ resolve: hooks.resolve, load: hooks.load });
  else if (typeof register === "function") register(pathToFileURL(join(HERE, "module-load-hooks.mjs")).href, import.meta.url);
  else die(2, `node ${process.versions.node} lacks registerHooks/register (needs Node >= 22.13)`);
  process.removeAllListeners("warning");
  const warnings = [];
  const realWarn = console.warn;
  console.warn = (...a) => warnings.push(a.map(String).join(" "));
  let mod;
  try { mod = await import(pathToFileURL(INDEX_TS).href); }
  catch (e) { die(2, `index.ts failed to load — no verdicts exist to report: ${String(e?.message ?? e).slice(0, 200)}`); }
  finally { console.warn = realWarn; }
  // ⛔ A DEGRADED LOAD IS THE FALSE-PASS. Keep the warning instead of discarding it.
  const degraded = warnings.filter((w) => w.includes("[main-worktree-guard]"));
  if (degraded.length) {
    die(2, "the guard load DEGRADED — its bindings are inert, so every verdict below would be a false ALLOW:\n" +
      degraded.map((w) => `        ${w}`).join("\n"));
  }
  const handlers = new Map();
  mod.default({ on(n, fn) { if (!handlers.has(n)) handlers.set(n, []); handlers.get(n).push(fn); } });
  const tc = handlers.get("tool_call")?.[0];
  if (typeof tc !== "function") die(2, "the factory registered no tool_call handler");
  return tc;
}

// The `pi -p` child environment (#617/#623): the env hatches are stripped, so
// the census measures the actor the gate is built for — not a hatched session.
// ⛔ AND `PI_SESSION_ID` IS STRIPPED WITH THEM (P1-1): the file hatch needs an id
// to match, so with no id no marker can ever be ACTIVE for this process's reads
// (`diagnoseAllowMarkerState` answers false for a null session) — a marker MINTED
// MID-RUN therefore cannot open a window over the corpus evaluated after it.
const legStartMarker = markerSnapshot();
refuseIfHatched(legStartMarker, "at the start of this leg");
for (const v of ["AGENT_ALLOW_MAIN_EDITS", "ELDATO_ALLOW_MAIN_EDITS", "PI_SESSION_ID"]) delete process.env[v];
// ⛔ SELF-ASSERTING, because the id strip is LOAD-BEARING and otherwise unpinned
// (review cycle-2 P2, measured): with the strip removed, a marker minted and
// REMOVED inside one leg — so both boundary checks see a clean state — produced
// `228 of 400 REFUSED` with `canary=CAUGHT` and exit 0, a plausible number no
// instrument disputed, where the shipped census answered 400 of 400. The canary
// and the MOVED compare only sample at leg BOUNDARIES; the strip is the only
// thing covering the window between them. Assert it instead of trusting it.
if (process.env.PI_SESSION_ID) {
  die(2, "PI_SESSION_ID is still set after the strip — a marker minted mid-leg could hatch the corpus (P1-1)");
}

const toolCall = await loadHandler();

let identity;
try {
  identity = {
    corpus: Number(execSync("git ls-files '*.sh' | wc -l", { cwd: REPO, encoding: "utf8" }).trim()),
    home: homedir(),
    toplevel: execSync("git rev-parse --show-toplevel", { cwd: REPO, encoding: "utf8" }).trim(),
    head: execSync("git rev-parse HEAD", { cwd: REPO, encoding: "utf8" }).trim(),
    node: process.versions.node,
    // P1-1: the hatch state is part of the environment identity, not a detail —
    // the two legs must have been measured under the SAME marker conditions, and
    // a marker created/touched/removed between them is drift (exit 1), not a
    // silent mid-measurement change. `active` is proven false by refuseIfHatched
    // above; what this records is what every later leg can be compared against.
    marker: legStartMarker,
  };
  identity.files = execSync("git ls-files '*.sh'", { cwd: REPO, encoding: "utf8" }).trim().split("\n").filter(Boolean);
} catch (e) {
  die(2, `cannot enumerate the corpus in ${REPO}: ${String(e?.message ?? e).slice(0, 160)}`);
}
if (identity.corpus === 0 || identity.files.length !== identity.corpus) {
  die(2, `empty corpus (${identity.files.length} of ${identity.corpus} committed *.sh) — a mistyped --repo is not a clean census`);
}

const prev = process.cwd();
process.chdir(REPO);
// P1-2: prove the gate is LIVE in the geometry that produces the verdicts below,
// before a single one of them is recorded.
await canaryCatch(toolCall, "before the corpus");
const verdicts = {};
const threw = [];
for (const f of identity.files) {
  try {
    const r = await toolCall({ toolName: "bash", input: { command: `bash ${f}` } }, undefined);
    verdicts[f] = r && r.block === true ? "BLOCK" : "ALLOW";
  } catch (e) {
    // ⛔ NOT an ALLOW. An unmeasured script counted as run is NEWLY RUN in the
    // benign direction, which is the lie this file exists to prevent.
    threw.push(`${f}: ${String(e?.message ?? e).slice(0, 120)}`);
  }
}
// P1-1/P1-2 end-of-leg proof: the canary again (a hatch or an inert classifier
// that appeared MID-LEG would otherwise be invisible), and the marker re-read — a
// window minted during the corpus is a refusal even though OUR reads cannot open
// it, because the box was mid-escape while the numbers were taken.
await canaryCatch(toolCall, "after the corpus");
const legEndMarker = markerSnapshot();
refuseIfHatched(legEndMarker, "at the END of this leg — a marker was minted mid-measurement");
// P1-1(d): the state must not have MOVED during the leg either. A mint by a
// sibling session is inert for OUR reads (no id), so it is not a false PASS — but
// the artifact would then claim `marker: absent` for a leg during which a window
// existed, which is the record every later leg is compared against.
if (markerKey(legEndMarker) !== markerKey(legStartMarker)) {
  die(2, `the marker state MOVED mid-leg: ${markerKey(legStartMarker)} → ${markerKey(legEndMarker)}\n` +
    "        A window opened or closed while the corpus was being measured. Our own reads are id-less\n" +
    "        and cannot be hatched by it, but the leg's recorded conditions would be a claim about a\n" +
    "        state that did not hold for the whole leg — re-take it.");
}
process.chdir(prev);
if (threw.length) {
  die(2, `${threw.length} script(s) could not be measured — the census is incomplete, so no pair can be computed:\n` +
    threw.map((t) => `        ${t}`).join("\n"));
}

const blocked = identity.files.filter((f) => verdicts[f] === "BLOCK");
const census = { ...identity, refused: blocked.length, blocked };

if (WRITE) {
  writeFileSync(WRITE, JSON.stringify(census, null, 1) + "\n");
  console.log(`census: ${census.refused} of ${census.corpus} committed *.sh REFUSED — baseline written to ${WRITE}`);
  console.log(`        identity: toplevel=${census.toplevel} head=${census.head.slice(0, 12)} home=${census.home} node=${census.node}`);
  // The hatch conditions this leg was measured under, stated rather than assumed:
  // a later leg is compared against exactly these four fields (drift → exit 1).
  console.log(`        hatch: marker=${census.marker.present ? `present(mtime=${census.marker.mtimeMs})` : "absent"} ` +
    `active=${census.marker.active} cause=${census.marker.cause} canary=CAUGHT(session=${AMBIENT_SESSION_ID ?? "<none>"} stripped)`);
  process.exit(0);
}
if (BASE) {
  let base;
  try { base = JSON.parse(readFileSync(BASE, "utf8")); }
  catch (e) { die(2, `cannot read the baseline ${BASE}: ${String(e?.message ?? e).slice(0, 160)}`); }
  const drift = ["corpus", "home", "toplevel", "node", "marker"].filter((k) => k === "marker"
    // identity only — see markerKey(): a sibling marker AGEING past its TTL
    // relabels its `cause` without anything opening or closing (cycle-2 P2)
    ? markerKey(base[k]) !== markerKey(census[k])
    : JSON.stringify(base[k]) !== JSON.stringify(census[k]));
  if (drift.length) {
    console.error("census: NOT COMPARABLE — the environment moved, so the pair would be two measurements, not one:");
    for (const k of drift) console.error(`         ${k}: baseline ${JSON.stringify(base[k])} → now ${JSON.stringify(census[k])}`);
    console.error("         Re-take the baseline here; README's #3243 section records what a cross-environment pair looks like.");
    process.exit(1);
  }
  const b = new Set(base.blocked), h = new Set(blocked);
  const newlyRun = [...b].filter((f) => !h.has(f)).sort();
  const newlyRefused = [...h].filter((f) => !b.has(f)).sort();
  console.log(`base refused ${base.refused}/${base.corpus} (head ${String(base.head ?? "?").slice(0, 12)})` +
    ` → head refused ${census.refused}/${census.corpus} (head ${census.head.slice(0, 12)})`);
  console.log(`\nNEWLY RUN (${newlyRun.length}):`);
  for (const f of newlyRun) console.log(`  - ${f}`);
  console.log(`\nNEWLY REFUSED (${newlyRefused.length}):`);
  for (const f of newlyRefused) console.log(`  + ${f}`);
  // ⛔ THE VERDICT IS THE POLARITY OF THE PAIR, not the count of newly-RUN.
  // A change that unblocks 12 and breaks 32 is a regression wearing a fix's
  // numbers, and a nonzero NEWLY REFUSED is the only figure that shows it.
  console.log(newlyRefused.length === 0
    ? "\nPOLARITY: net-positive or neutral (0 newly REFUSED)"
    : `\nPOLARITY: NET LOSS — ${newlyRefused.length} committed script(s) newly REFUSED by this change`);
  process.exit(0);
}
console.log(`census: ${census.refused} of ${census.corpus} committed *.sh REFUSED`);
console.log(`        hatch: marker=${census.marker.present ? "present" : "absent"} active=${census.marker.active} ` +
  `cause=${census.marker.cause} canary=CAUGHT(session=${AMBIENT_SESSION_ID ?? "<none>"} stripped)`);
for (const f of blocked) console.log(`  ${f}`);
