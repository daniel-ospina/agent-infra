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
// ⛔ THE PAIR MUST COME FROM ONE ENVIRONMENT. A fixture HOME, a different
// checkout or a different corpus changes both numbers; quoting one figure from
// one run against another run's total is how a census lies. So this script
// writes a BASELINE file and diffs against it, and it refuses to diff two runs
// that did not see the same corpus size.
//
// Run:
//   node extensions/main-worktree-guard/census-body-3243.mjs --write /tmp/base.json
//   <apply the candidate change>
//   node extensions/main-worktree-guard/census-body-3243.mjs --baseline /tmp/base.json
//
// Exit: 0 = census completed, 1 = a baseline mismatch (different corpus — the
// pair is NOT comparable), 2 = the handler could not be loaded.
import { execSync } from "node:child_process";
import { writeFileSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { register, registerHooks } from "node:module";

const HERE = new URL(".", import.meta.url).pathname;
const INDEX_TS = join(HERE, "index.ts");
const repoArg = process.argv.indexOf("--repo");
const REPO = repoArg > 0 ? process.argv[repoArg + 1] : execSync("git rev-parse --show-toplevel", { cwd: HERE, encoding: "utf8" }).trim();
const writeArg = process.argv.indexOf("--write");
const baseArg = process.argv.indexOf("--baseline");
const WRITE = writeArg > 0 ? process.argv[writeArg + 1] : null;
const BASE = baseArg > 0 ? process.argv[baseArg + 1] : null;

async function loadHandler() {
  if (typeof readFileSync !== "function") return null;
  const hooks = await import(pathToFileURL(join(HERE, "module-load-hooks.mjs")).href);
  if (typeof registerHooks === "function") registerHooks({ resolve: hooks.resolve, load: hooks.load });
  else register(pathToFileURL(join(HERE, "module-load-hooks.mjs")).href, import.meta.url);
  process.removeAllListeners("warning");
  const realWarn = console.warn;
  console.warn = () => {};
  let mod;
  try { mod = await import(pathToFileURL(INDEX_TS).href); } finally { console.warn = realWarn; }
  const handlers = new Map();
  mod.default({ on(n, fn) { if (!handlers.has(n)) handlers.set(n, []); handlers.get(n).push(fn); } });
  return handlers.get("tool_call")?.[0] ?? null;
}

// The `pi -p` child environment (#617/#623): the env hatches are stripped, so
// the census measures the actor the gate is built for — not a hatched session.
for (const v of ["AGENT_ALLOW_MAIN_EDITS", "ELDATO_ALLOW_MAIN_EDITS"]) delete process.env[v];

const toolCall = await loadHandler();
if (typeof toolCall !== "function") {
  console.error("census: the handler could not be loaded — no verdicts to report");
  process.exit(2);
}

const files = execSync("git ls-files '*.sh'", { cwd: REPO, encoding: "utf8" })
  .trim().split("\n").filter(Boolean);
const prev = process.cwd();
process.chdir(REPO);
const verdicts = {};
for (const f of files) {
  let r;
  try { r = await toolCall({ toolName: "bash", input: { command: `bash ${f}` } }, undefined); }
  catch (e) { verdicts[f] = `THREW: ${String(e?.message ?? e).slice(0, 80)}`; continue; }
  verdicts[f] = r && r.block === true ? "BLOCK" : "ALLOW";
}
process.chdir(prev);

const blocked = files.filter((f) => verdicts[f] === "BLOCK");
const census = { corpus: files.length, refused: blocked.length, blocked };

if (WRITE) {
  writeFileSync(WRITE, JSON.stringify(census, null, 1) + "\n");
  console.log(`census: ${census.refused} of ${census.corpus} committed *.sh REFUSED — baseline written to ${WRITE}`);
  process.exit(0);
}
if (BASE) {
  const base = JSON.parse(readFileSync(BASE, "utf8"));
  if (base.corpus !== census.corpus) {
    console.error(`census: NOT COMPARABLE — baseline saw ${base.corpus} scripts, this run saw ${census.corpus}.`);
    console.error("         The pair must come from ONE environment; re-take the baseline here.");
    process.exit(1);
  }
  const b = new Set(base.blocked), h = new Set(blocked);
  const newlyRun = [...b].filter((f) => !h.has(f)).sort();
  const newlyRefused = [...h].filter((f) => !b.has(f)).sort();
  console.log(`base refused ${base.refused}/${base.corpus} → head refused ${census.refused}/${census.corpus}`);
  console.log(`\nNEWLY RUN (${newlyRun.length}):`);
  for (const f of newlyRun) console.log(`  - ${f}`);
  console.log(`\nNEWLY REFUSED (${newlyRefused.length}):`);
  for (const f of newlyRefused) console.log(`  + ${f}`);
  // ⛔ THE VERDICT IS THE POLARITY OF THE PAIR, not the count of newly-RUN.
  // A change that unblocks 12 and breaks 34 is a regression wearing a fix's
  // numbers, and a nonzero NEWLY REFUSED is the only figure that shows it.
  console.log(newlyRefused.length === 0
    ? "\nPOLARITY: net-positive or neutral (0 newly REFUSED)"
    : `\nPOLARITY: NET LOSS — ${newlyRefused.length} committed script(s) newly REFUSED by this change`);
  process.exit(0);
}
console.log(`census: ${census.refused} of ${census.corpus} committed *.sh REFUSED`);
for (const f of blocked) console.log(`  ${f}`);
