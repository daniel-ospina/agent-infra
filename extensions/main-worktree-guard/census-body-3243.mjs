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
//
// Run:
//   node extensions/main-worktree-guard/census-body-3243.mjs --write /tmp/base.json
//   <apply the candidate change>
//   node extensions/main-worktree-guard/census-body-3243.mjs --baseline /tmp/base.json
//
// Exit: 0 = census completed and the pair is comparable;
//       1 = the environment moved (corpus or identity) — the pair is NOT comparable;
//       2 = no usable census (handler failed to load / degraded, a script threw,
//           an argument was malformed, a baseline could not be read).
// The POLARITY line is a verdict for a reader; it is not an exit code, because a
// net-loss census is still a successful measurement.
import { execSync } from "node:child_process";
import { writeFileSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { register, registerHooks } from "node:module";

const HERE = fileURLToPath(new URL(".", import.meta.url));
const INDEX_TS = join(HERE, "index.ts");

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
for (const v of ["AGENT_ALLOW_MAIN_EDITS", "ELDATO_ALLOW_MAIN_EDITS"]) delete process.env[v];

const toolCall = await loadHandler();

let identity;
try {
  identity = {
    corpus: Number(execSync("git ls-files '*.sh' | wc -l", { cwd: REPO, encoding: "utf8" }).trim()),
    home: homedir(),
    toplevel: execSync("git rev-parse --show-toplevel", { cwd: REPO, encoding: "utf8" }).trim(),
    head: execSync("git rev-parse HEAD", { cwd: REPO, encoding: "utf8" }).trim(),
    node: process.versions.node,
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
  process.exit(0);
}
if (BASE) {
  let base;
  try { base = JSON.parse(readFileSync(BASE, "utf8")); }
  catch (e) { die(2, `cannot read the baseline ${BASE}: ${String(e?.message ?? e).slice(0, 160)}`); }
  const drift = ["corpus", "home", "toplevel", "node"].filter((k) => base[k] !== census[k]);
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
for (const f of blocked) console.log(`  ${f}`);
