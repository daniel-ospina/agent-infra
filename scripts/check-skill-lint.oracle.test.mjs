#!/usr/bin/env node
/**
 * check-skill-lint.oracle.test.mjs — dev-machine oracle test for #254.
 *
 * The drift lock: imports pi's REAL bundle and asserts the validator's net
 * consequence matches pi's on the enumerated fixture matrix + the live
 * 122-file corpus + deterministic fuzz. NOT wired into CI (dev machine /
 * cron only — scripts/cron-quality-gates.sh oracle).
 *
 * Run: node scripts/check-skill-lint.oracle.test.mjs
 *      node scripts/check-skill-lint.oracle.test.mjs --write-append <id> <relation> <content-file>
 *
 * Exit: 0 clean / 1 drift (incl. version mismatch) / 2 pi not found or env
 * problem. Blocking legs: fixture parity, live-corpus parity (shadowing-aware
 * loaded set), extraction parity (BOM fixture excluded per D11), adversarial
 * fuzz (FUZZ_SEED=254, N=1000). Consumer sweep (tortoise/eldato when
 * checkouts exist) is REPORT-ONLY — never exit-1 (Task 10 e, #359 sequencing).
 *
 * Version pin: bundle VERSION must equal PI_VERSION_PIN (re-probe
 * deliberately, never soft-skip). PI resolution: PI_NODE_ROOT glob
 * node-v* glob … dist/bundle/index.js → PI_NODE_BIN → command -v pi (probe
 * precedent). Standardized on dist/bundle/index.js — if the bundle path
 * vanishes in a pi upgrade and only dist/index.js survives → hard-fail exit 2
 * with a re-probe message, never silently fall back.
 */

import { strict as assert } from "node:assert";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import {
  extractFrontmatter,
  validateFrontmatter,
} from "./frontmatter-validate.mjs";
import { visibleSet } from "./check-skill-lint.mjs";
import { FIXTURES, PI_VERSION_PIN, FUZZ_SEED, FUZZ_TRIAGE } from "./frontmatter-fixtures.mjs";
import { resolvePiBundle } from "./probe-frontmatter-fixtures.mjs";

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const SKILLS_DIR = path.join(REPO_ROOT, "skills");
const FIXTURES_FILE = path.join(REPO_ROOT, "scripts", "frontmatter-fixtures.mjs");

let passed = 0;
let failed = 0;
const reports = [];

function test(name, fn) {
  try {
    fn();
    passed++;
    console.log(`  ✅ ${name}`);
  } catch (err) {
    failed++;
    console.log(`  ❌ ${name}: ${err.message}`);
  }
}
function section(name) {
  console.log(`\n${name}:`);
}
const setEq = (a, b) => a.length === b.length && [...a].sort().join() === [...b].sort().join();

/** block-scalar fixture — value is a canonical representation (contentIndent
 *  not stripped, chomping not applied), so the oracle asserts direction
 *  (both non-empty strings) instead of byte equality.
 *  ⛔ BOTH INDICATOR ORDERS (YAML 1.2 §8.1.1): `|+2` is chomp-then-indent and
 *  `|2+` is indent-then-chomp, and BOTH are valid headers. The predicate carried
 *  only the first order, so an indent-then-chomp fixture (`>1-`) was not
 *  recognised as a block scalar and the leg compared byte-for-byte — the same
 *  one-sided-predicate class #370's round-1 fix closed for comment-carrying
 *  headers (11b73738c). The expression must mirror `frontmatter-validate.mjs`'s
 *  header grammar, which is the point of the drift lock. */
const isBlockScalarFixture = (content) => /:[ \t]*[>|](?:[+-]?[1-9]?|[1-9][+-]?)[ \t]*(?:#.*)?\n/.test(content);

// ── pi bundle ───────────────────────────────────────────────────────────────
let pi;
try {
  const bundlePath = resolvePiBundle();
  if (!/dist[\\/]bundle[\\/]index\.js$/.test(bundlePath)) {
    console.error(`❌ expected the production bundle entry (dist/bundle/index.js), resolved ${bundlePath}`);
    process.exit(2);
  }
  pi = await import(bundlePath);
} catch (e) {
  console.error(`❌ pi not found: ${e.message}`);
  process.exit(2);
}

const piVersion = pi.VERSION;
if (piVersion !== PI_VERSION_PIN) {
  console.error(`❌ pi version drift: live ${piVersion} vs pinned ${PI_VERSION_PIN} — re-probe deliberately (scripts/probe-frontmatter-fixtures.mjs --write), never soft-skip`);
  process.exit(1);
}
console.log(`pi ${piVersion} (bundle) — version pin OK`);

/** pi's net consequence for a full SKILL.md content (real loader, real gate). */
function piConsequence(content) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "oracle-probe-"));
  const skillDir = path.join(dir, "x");
  fs.mkdirSync(skillDir, { recursive: true });
  const full = content.endsWith("\n") ? content : `${content}\n`;
  fs.writeFileSync(path.join(skillDir, "SKILL.md"), full);
  let parseErr = null;
  try {
    pi.parseFrontmatter(full);
  } catch (e) {
    parseErr = e.message.split("\n")[0];
  }
  const r = pi.loadSkillsFromDir({ dir, source: "oracle" });
  const s = r.skills[0] ?? null;
  return { loaded: !!s, name: s ? s.name : null, description: s ? s.description : null, parseErr };
}

// ack-drift classes — validator flags, pi loads (R2 name gates, R5 BOM, R3)
const ACK_DRIFT_P0 = new Set([
  "gate-name-nonstring",
  "gate-name-empty",
  "gate-name-absent",
  "bom-prefixed-frontmatter",
]);
const ACK_DRIFT_P1 = new Set(["truncate-fm-continuation"]);

/** Assert validator verdict vs pi net consequence (D12 semantics). */
function assertParity(verdict, consequence, ctx, { ackDrift = false } = {}) {
  const p0s = verdict.findings.filter((f) => f.severity === "P0").map((f) => f.class);
  const p1s = verdict.findings.filter((f) => f.severity === "P1").map((f) => f.class);
  const hasHardP0 = p0s.some((c) => !ACK_DRIFT_P0.has(c));
  const hasAckP1 = p1s.some((c) => ACK_DRIFT_P1.has(c));
  const hasTruncateP1 = p1s.some((c) => !ACK_DRIFT_P1.has(c));

  if (ackDrift && verdict.findings.length > 0) {
    // fixture-declared divergence — pi must load
    assert.ok(consequence.loaded, `${ctx}: ack-drift fixture must still load in pi (loaded=${consequence.loaded})`);
    return;
  }
  if (hasHardP0) {
    assert.ok(!consequence.loaded, `${ctx}: P0 ${p0s.join(",")} but pi loaded (parseErr=${consequence.parseErr ?? "none"})`);
    return;
  }
  if (hasTruncateP1) {
    // P1 truncate → pi loads with the truncated value
    assert.ok(consequence.loaded, `${ctx}: P1 truncate but pi did not load`);
    return;
  }
  if (hasAckP1) {
    assert.ok(consequence.loaded, `${ctx}: R3 warning but pi did not load`);
    return;
  }
  if (verdict.findings.length === 0) {
    assert.ok(consequence.loaded, `${ctx}: validator clean but pi dropped the skill`);
    return;
  }
  // only ack-drift P0s
  assert.ok(consequence.loaded, `${ctx}: only ack-drift findings but pi did not load`);
}

// ── (a) fixture parity ──────────────────────────────────────────────────────
section("fixture parity — validator verdict + derived data vs pi live consequence");

for (const fx of FIXTURES) {
  test(`fixture ${fx.id} (${fx.expectedRelation})`, () => {
    const verdict = validateFrontmatter(fx.content);
    assert.ok(
      setEq(verdict.findings.map((f) => f.class), fx.expected),
      `validator [${verdict.findings.map((f) => f.class).join(", ")}] != expected [${fx.expected.join(", ")}]`
    );
    const con = piConsequence(fx.content);
    assertParity(verdict, con, `fixture ${fx.id}`, { ackDrift: fx.expectedRelation === "ack-drift-flagged" });
    // description parity for load/load-with-truncation fixtures. Single-line
    // values must match exactly; multi-line/block values (quote-span folding,
    // block-scalar chomp) are a canonical representation, so assert direction
    // (both non-empty strings) instead of byte equality.
    if ((fx.expectedRelation === "load" || fx.expectedRelation === "load-with-truncation") && con.loaded) {
      const derived = String(verdict.data.description);
      const loaded = String(con.description);
      if (fx.content.includes("\n  ") || fx.content.includes("\n    ") || isBlockScalarFixture(fx.content)) {
        assert.ok(derived.trim() !== "" && loaded.trim() !== "", `fixture ${fx.id}: multi-line description must stay a non-empty string on both sides`);
      } else {
        assert.equal(derived, loaded, `fixture ${fx.id}: derived description != pi loaded description`);
      }
    }
  });
}

// ── (a2) fuzz-triage parity (--write-append entries, P1-3) ──────────────────
section("fuzz-triage parity — appended entries (--write-append)");

for (const fx of FUZZ_TRIAGE ?? []) {
  test(`triage ${fx.id} (${fx.expectedRelation})`, () => {
    const verdict = validateFrontmatter(fx.content);
    assert.ok(
      setEq(verdict.findings.map((f) => f.class), fx.expected),
      `validator [${verdict.findings.map((f) => f.class).join(", ")}] != expected [${fx.expected.join(", ")}]`
    );
    const con = piConsequence(fx.content);
    assertParity(verdict, con, `triage ${fx.id}`);
  });
}

// ── (b) live-corpus parity (shadowing-aware) ────────────────────────────────
section("live-corpus parity — validator verdict vs pi net consequence per file");

const corpusFiles = [];
const walk = (d) => {
  for (const e of fs.readdirSync(d, { withFileTypes: true })) {
    if (e.name.startsWith("_") || e.name.startsWith(".") || e.name === "node_modules") continue;
    const full = path.join(d, e.name);
    if (e.isDirectory()) walk(full);
    else if (e.name === "SKILL.md") corpusFiles.push(full);
  }
};
walk(SKILLS_DIR);

/** pi's shadowing-aware loaded set: a dir with its own SKILL.md shadows
 *  nested SKILL.md files (the loader returns on the first SKILL.md hit). */
function piLoadedSet() {
  const loaded = new Set();
  const diag = [];
  const loadDir = (d) => {
    let entries;
    try {
      entries = fs.readdirSync(d, { withFileTypes: true });
    } catch {
      return;
    }
    const skill = entries.find((e) => e.name === "SKILL.md" && e.isFile());
    if (skill) {
      const full = path.join(d, skill.name);
      const r = pi.loadSkillsFromDir({ dir: d, source: "oracle-corpus" });
      for (const s of r.skills) loaded.add(fs.realpathSync(s.filePath));
      diag.push(...r.diagnostics);
      return; // shadowed: nested SKILL.md files are never loaded
    }
    for (const e of entries) {
      if (!e.isDirectory() || e.name.startsWith(".") || e.name === "node_modules") continue;
      loadDir(path.join(d, e.name));
    }
  };
  loadDir(SKILLS_DIR);
  return { loaded, diag };
}

// ── (b2) model-visible walk parity (#4356) ─────────────────────────────────
// `skillFilesAsPiLoads`/`visibleSet` claim to mirror pi's loader. That claim had no
// check, so a pi loader change could desync the measured set in the FAIL-OPEN
// direction — a skill pi starts advertising is simply never demanded of the baseline,
// and the run stays green while the prompt grew (#4356 review round 2, finding 3).
// One call to pi's own recursive discovery is the ground truth for both sets.
section("model-visible walk parity — the checker measures what pi advertises (#4356)");

/**
 * The ONE comparison: does our walk advertise exactly what pi advertises, and hide
 * exactly what pi hides? Kept in one place so the live test and its mutant cannot
 * drift into two different assertions.
 */
function assertVisibleParity(piResult, ours) {
  const piAdvertised = piResult.skills
    .filter((s) => s.disableModelInvocation !== true)
    .map((s) => s.name)
    .sort();
  const piHidden = piResult.skills
    .filter((s) => s.disableModelInvocation === true)
    .map((s) => s.name)
    .sort();
  assert.deepEqual(
    ours.visible.map((s) => s.name).sort(),
    piAdvertised,
    "skillFilesAsPiLoads/visibleSet disagrees with pi about who is ADVERTISED — the baseline is measuring a different population than the prompt",
  );
  assert.deepEqual(
    ours.hidden.map((s) => s.name).sort(),
    piHidden,
    "skillFilesAsPiLoads/visibleSet disagrees with pi about who is HIDDEN",
  );
  return { piAdvertised, piHidden };
}

test("visibleSet agrees with pi.loadSkillsFromDir on who is advertised and who is hidden", () => {
  const piResult = pi.loadSkillsFromDir({ dir: SKILLS_DIR, source: "oracle-visibility" });
  assertVisibleParity(piResult, visibleSet(SKILLS_DIR));
});

test("MUTANT: a skill pi starts advertising that our walk misses is RED, not a green run", () => {
  // The parity assertion is only worth having if it DISCRIMINATES. Mutate the loader's own
  // answer — pi advertising one skill the walk never demanded — and require the comparison to
  // fail. This is the fail-open direction the review named: without it, a pi loader change
  // desyncs the measured set and the run stays green while the per-request prompt grew
  // (#4356 review rounds 2 and 3, finding 3). The mutation is on the SIDE THE CHECKER TRUSTS,
  // never on the checker's own output.
  const piResult = pi.loadSkillsFromDir({ dir: SKILLS_DIR, source: "oracle-visibility" });
  const ours = visibleSet(SKILLS_DIR);

  // control: the unmutated pair passes, so a red below cannot be blamed on the corpus
  assertVisibleParity(piResult, ours);

  const mutant = {
    ...piResult,
    skills: [...piResult.skills, { name: "zz-mutant-pi-only", disableModelInvocation: false }],
  };
  assert.throws(
    () => assertVisibleParity(mutant, ours),
    /disagrees with pi about who is ADVERTISED/,
    "a skill pi advertises but visibleSet never demands went UNDETECTED — the parity check is vacuous",
  );
});

// checkout currency — a stale checkout would give parity against a stale corpus
let checkoutStale = false;
try {
  const head = execFileSync("git", ["rev-parse", "HEAD"], { cwd: REPO_ROOT, encoding: "utf8" }).trim();
  let originMain;
  try {
    originMain = execFileSync("git", ["rev-parse", "origin/main"], { cwd: REPO_ROOT, encoding: "utf8" }).trim();
  } catch {
    originMain = null;
  }
  if (originMain && head !== originMain) {
    checkoutStale = true;
    console.log(`⚠️  checkout is not at origin/main (HEAD ${head.slice(0, 8)} vs origin/main ${originMain.slice(0, 8)}) — corpus parity runs against a possibly-stale skills/ tree`);
  }
} catch {
  /* not a git checkout — skip currency check */
}

test("live corpus: validator verdict matches pi net consequence (shadowing-aware)", () => {
  const { loaded } = piLoadedSet();
  const overFlags = [];
  let checked = 0;
  for (const file of corpusFiles) {
    const content = fs.readFileSync(file, "utf8");
    const verdict = validateFrontmatter(content);
    const con = piConsequence(content);
    const isPiLoaded = loaded.has(fs.realpathSync(file));
    if (isPiLoaded) {
      assertParity(verdict, con, path.relative(REPO_ROOT, file));
      checked++;
    } else {
      // pi skipped the file (shadowed or otherwise) — a validator pass is
      // vacuously consistent; a finding is an over-flag candidate for triage
      if (verdict.findings.length > 0) overFlags.push(`${path.relative(REPO_ROOT, file)}: [${verdict.findings.map((f) => f.class).join(", ")}]`);
      else checked++;
    }
  }
  assert.ok(corpusFiles.length >= 122, `corpus has ${corpusFiles.length} files`);
  assert.ok(checked > 0, "at least one corpus file checked for parity");
  reports.push(`corpus: ${corpusFiles.length} files, ${checked} parity-checked, over-flag candidates: ${overFlags.length}`);
  if (overFlags.length > 0) {
    console.log(`   ⚠️  over-flag candidates (pi-skipped files the validator flags — triage, not parity failures):\n      ${overFlags.join("\n      ")}`);
  }
  if (checkoutStale) {
    console.log("   (corpus leg ran against a stale checkout — re-run after fetching origin/main)");
  }
});

// ── (c) extraction parity ───────────────────────────────────────────────────
section("extraction parity — extractFrontmatter vs pi parseFrontmatter extraction");

const extractionEdges = FIXTURES.filter(
  (f) => f.id.startsWith("extract-") && f.id !== "extract-bom" // D11: BOM fixture excluded
);
for (const fx of extractionEdges) {
  test(`extraction ${fx.id}`, () => {
    const ours = extractFrontmatter(fx.content);
    let theirs = null;
    let parseThrew = false;
    try {
      theirs = pi.parseFrontmatter(fx.content); // returns {frontmatter, body} — no yamlString
    } catch {
      parseThrew = true; // extraction succeeded; the yaml PARSE threw downstream
    }
    if (parseThrew) {
      assert.ok(ours.yamlString !== null, `${fx.id}: pi's parse threw — extraction must have produced a non-null yamlString`);
    } else {
      // body is exposed by both; yamlString shape is inferred from pi's
      // frontmatter (non-empty frontmatter ⟺ non-empty yamlString)
      assert.equal(ours.body, theirs.body, `${fx.id}: body mismatch`);
      const piHasContent = Object.keys(theirs.frontmatter).length > 0;
      const oursHasContent = ours.yamlString !== null && ours.yamlString !== '';
      assert.equal(oursHasContent, piHasContent, `${fx.id}: extraction shape mismatch (pi frontmatter ${JSON.stringify(theirs.frontmatter)})`);
    }
  });
}

// ── (d) adversarial fuzz leg ────────────────────────────────────────────────
section(`adversarial fuzz — deterministic (FUZZ_SEED=${FUZZ_SEED}, N=1000)`);

function mulberry32(seed) {
  let a = seed >>> 0;
  return () => {
    a += 0x6d2b79f5;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

const VALUE_POOL = [
  "test value",
  "foo: bar",
  "foo:",
  "foo:bar",
  "https://x.com/a",
  '"quoted value"',
  "'single quoted'",
  "42",
  "-42",
  "1e3",
  "true",
  "yes",
  "2026-08-28",
  "1_000",
  "foo # truncated",
  "foo {a: b} bar",
  "foo [a, b] bar",
  "{a: b}",
  "[a, b]",
  "{a: b} trailing",
  '"x" trailing',
  "l'intention",
  "@at-start",
  "`backtick`",
  "|",
  "|-",
  ">",
  "- item",
  "-item",
  "190:20:30",
  "*nope",
  "&anchor",
  "~",
  "null",
  '"a\n  b"',
  '"a\nb"',
  "continued",
  "sub-key: value",
  // P1-2 — matching anchor/alias name pairs: when a case draws `&v …` before
  // `*v` the alias resolves (collection → gate, quoted → string, null → gate);
  // when `*v` comes first it is an unresolved-alias throw. Both sides of the
  // parity contract are exercised.
  "&v",
  "&v 42",
  "&v \"x\"",
  "&v 'y'",
  "&v {k: 1}",
  "&v [1, 2]",
  "&v # comment",
  "*v",
  // P1-3 — tab-lead block-scalar body lines (pi drops; validator must flag
  // throw-tab-indent) and tab-after-spaces (pi loads; must stay clean).
  "|\n\tline1",
  "|\n  line1\n\tline2",
  "|\n  line1\n  \tok",
  // P2-1 — invalid explicit-indent block-scalar headers (pi drops; validator
  // must flag throw-invalid-block-header).
  "|0",
  "|12",
  "|+0",
  ">0",
  // #370 — block-scalar header + space + NON-comment token (pi drops: "Not a
  // YAML token: <tok>"; validator flags throw-invalid-block-header). The
  // whitespace-run + #-comment forms must stay passing wherever pi loads.
  "| #c",
  "|  # two-space comment",
  "| comment",
  "| 0",
  "| 42",
  "> text",
  "|1 token",
  "|- x",
  "| x # y",
  // #458 — the NO-SPACE sibling class: indicator immediately followed by a
  // non-grammar tail. #370 pinned the space-then-token forms above but not the
  // adjacent boundary, which is the one the header regex never matched at all
  // (it requires whitespace before a tail) → fell through to the plain-scalar
  // path → typed string → gate passed → pi dropped. The legal modifier-only
  // headers are here too: `|` and `|-` above, and bare `|1` / `|+` in the
  // boundary block below — and `|1 #c` / `|- #c` sit on the false-positive
  // boundary the generalized guard must not cross.
  "|#c",
  "|#",
  ">#x",
  "|x",
  "|comment",
  ">text",
  "|-#c",
  "|+x",
  "|1x",
  "|-x",
  "|1 #c",
  "|- #c",
  // #458 review round 2 — the modifier-only headers this pool did NOT already
  // carry: `|-` and `|` were here, bare `|1` and `|+` were not (only the
  // ILLEGAL `|1 token`, `|+0`, `|+2+`). Both are legal and pi loads them.
  "|1",
  "|+",
  // #458 review round 1 — the OTHER legal indicator order (YAML 1.2 §8.1.1
  // permits indentation-then-chomping as well). These LOAD in yaml, so the
  // header regex must accept them; a validator that flags them is the
  // false-positive direction this pool now catches.
  "|2",
  "|2+",
  "|2-",
  ">1-",
  "|2+ #c",
  "|1+ #c",
  // …and the illegal double-indicator forms, which must stay rejected.
  "|+2+",
  "|2+-",
];
const KEY_POOL = ["name", "description", "steps", "other", "key", "subjects.team"];

function fuzzCase(rand) {
  const lines = [];
  const n = 1 + Math.floor(rand() * 5);
  let usedDesc = false;
  let usedName = false;
  for (let i = 0; i < n; i++) {
    const indent = rand() < 0.25 ? "  " : "";
    const isList = rand() < 0.3;
    const key = KEY_POOL[Math.floor(rand() * KEY_POOL.length)];
    const value = VALUE_POOL[Math.floor(rand() * VALUE_POOL.length)];
    if (key === "name") usedName = true;
    if (key === "description") usedDesc = true;
    if (isList) {
      lines.push(`${indent}- ${key}: ${value}`);
      if (rand() < 0.4) lines.push(`${indent}  extra: line`);
    } else {
      lines.push(`${indent}${key}: ${value}`);
    }
    if (rand() < 0.2) lines.push("");
  }
  if (!usedName) lines.push("name: x");
  if (!usedDesc) lines.push("description: filler");
  return `---\n${lines.join("\n")}\n---\nbody\n`;
}

test(`fuzz N=1000: validator verdict ↔ pi net consequence (seed ${FUZZ_SEED})`, () => {
  const rand = mulberry32(FUZZ_SEED);
  let divergences = 0;
  const firstDivergences = [];
  for (let i = 0; i < 1000; i++) {
    const content = fuzzCase(rand);
    const verdict = validateFrontmatter(content);
    const con = piConsequence(content);
    try {
      assertParity(verdict, con, `fuzz #${i}`);
    } catch (e) {
      divergences++;
      if (firstDivergences.length < 5) {
        firstDivergences.push(`#${i} ${JSON.stringify(content.split("\n").slice(1, -2))} → ${e.message}`);
      }
    }
  }
  reports.push(`fuzz: ${divergences} divergences / 1000`);
  if (divergences > 0) {
    throw new Error(
      `${divergences} fuzz divergences. Triage: node scripts/check-skill-lint.oracle.test.mjs --write-append <id> <relation> <content-file> (or copy the case into scripts/probe-frontmatter-fixtures.mjs FIXTURE_DEFS and re-run --write). First cases:\n      ${firstDivergences.join("\n      ")}`
    );
  }
});

// ── (e) consumer sweep — report-only (Task 10 e, #359 sequencing) ───────────
section("consumer sweep — report-only pre-warning (tortoise/eldato when present)");

for (const name of ["tortoise", "eldato"]) {
  const candidate = path.join(os.homedir(), "Documents", "GitHub", name);
  const sweepDir = fs.existsSync(candidate) && fs.existsSync(path.join(candidate, "skills"))
    ? path.join(candidate, "skills")
    : null;
  if (!sweepDir) {
    console.log(`  ⚠️  ${name} checkout not present — documented skip`);
    continue;
  }
  test(`sweep ${name}/skills (report-only, never exit-1)`, () => {
    const files = [];
    const walkS = (d) => {
      for (const e of fs.readdirSync(d, { withFileTypes: true })) {
        if (e.name.startsWith("_") || e.name.startsWith(".") || e.name === "node_modules") continue;
        const full = path.join(d, e.name);
        if (e.isDirectory()) walkS(full);
        else if (e.name === "SKILL.md") files.push(full);
      }
    };
    walkS(sweepDir);
    const divergences = [];
    for (const file of files) {
      const content = fs.readFileSync(file, "utf8");
      const verdict = validateFrontmatter(content);
      const con = piConsequence(content);
      const p0s = verdict.findings.filter((f) => f.severity === "P0").map((f) => f.class);
      const hasHardP0 = p0s.some((c) => !ACK_DRIFT_P0.has(c));
      if (hasHardP0 && con.loaded) divergences.push(`${path.relative(candidate, file)}: P0 [${p0s.join(",")}] but pi loads`);
      if (!hasHardP0 && verdict.findings.length === 0 && !con.loaded) divergences.push(`${path.relative(candidate, file)}: validator clean but pi drops`);
    }
    reports.push(`consumer-sweep ${name}: ${files.length} files, ${divergences.length} divergences (register for #359 propagation)`);
    if (divergences.length > 0) {
      console.log(`   ⚠️  ${name} divergences (report-only — fixing is #359's propagation work):\n      ${divergences.slice(0, 10).join("\n      ")}`);
    }
  });
}

// ── --write-append triage path ──────────────────────────────────────────────
const appendIdx = process.argv.indexOf("--write-append");
if (appendIdx >= 0) {
  const id = process.argv[appendIdx + 1];
  const relation = process.argv[appendIdx + 2];
  const contentFile = process.argv[appendIdx + 3];
  if (!id || !relation || !contentFile || !fs.existsSync(contentFile)) {
    console.error("Usage: node scripts/check-skill-lint.oracle.test.mjs --write-append <id> <relation> <content-file>");
    process.exit(2);
  }
  const content = fs.readFileSync(contentFile, "utf8");
  const verdict = validateFrontmatter(content);
  const con = piConsequence(content);
  const entry = {
    id,
    class: "fuzz-triage",
    expected: verdict.findings.map((f) => f.class).sort(),
    expectedRelation: relation,
    content,
    piConsequence: { parseErr: con.parseErr, loaded: con.loaded, name: con.name, description: con.description, diagnostics: [] },
    _appended: true,
  };
  const fixtureSrc = fs.readFileSync(FIXTURES_FILE, "utf8");
  const marker = "// ── fuzz-triage append region (--write-append; regenerate via probe --write) ──";
  const json = JSON.stringify(entry, null, 2);
  let updated;
  const markerIdx = fixtureSrc.indexOf(marker);
  if (markerIdx < 0) {
    // first append — create the FUZZ_TRIAGE region at the END of the module.
    // P1-3: the previous append wrote a bare top-level `{...},` AFTER the
    // FIXTURES `];` — a SyntaxError on import that broke CI. The appended
    // entries must live inside `export const FUZZ_TRIAGE = [ ... ];`
    // (trailing comma legal) so the module always parses.
    updated = `${fixtureSrc.replace(/\s+$/, "")}\n\n${marker}\nexport const FUZZ_TRIAGE = [\n${json},\n];\n`;
  } else {
    const closeIdx = fixtureSrc.indexOf("];", markerIdx);
    if (closeIdx < 0) {
      console.error("❌ FUZZ_TRIAGE region is malformed (no closing `];`) — fix by hand or regenerate via probe --write");
      process.exit(2);
    }
    updated = `${fixtureSrc.slice(0, closeIdx)}${json},\n${fixtureSrc.slice(closeIdx)}`;
  }
  fs.writeFileSync(FIXTURES_FILE, updated);
  // self-check (P1-3): the written module must parse — on failure revert the
  // file and exit 2 (a corrupt fixtures module breaks CI on the next import)
  try {
    execFileSync(process.execPath, ["--check", FIXTURES_FILE], { stdio: "pipe" });
  } catch (e) {
    fs.writeFileSync(FIXTURES_FILE, fixtureSrc); // revert
    const firstErr = String(e.stderr ?? e.message).trim().split("\n")[0];
    console.error(`❌ --write-append produced an invalid module — reverted (${firstErr})`);
    process.exit(2);
  }
  console.log(`✅ appended ${id} (${relation}) to ${FIXTURES_FILE} — review, then regenerate with probe --write after moving it into FIXTURE_DEFS`);
  process.exit(0);
}

// ── summary ─────────────────────────────────────────────────────────────────
console.log(`\nreports:`);
for (const r of reports) console.log(`  - ${r}`);
console.log(`\ncheck-skill-lint.oracle.test.mjs: ${passed} passed, ${failed} failed`);
if (failed > 0) {
  console.error("❌ ORACLE DRIFT DETECTED");
  process.exit(1);
}
console.log("✅ ORACLE CLEAN — linter verdicts match pi's loader on fixtures + corpus + fuzz");
process.exit(0);
