#!/usr/bin/env node
/**
 * check-skill-lint.test.mjs — CI suite for the #254 frontmatter validator. No pi
 * import (the dev oracle test owns pi parity). Single-purpose as of #666: the
 * #637 pi-pin lockstep tripwires (h)/(i)/(j) were extracted into
 * scripts/check-pi-pin-lockstep.mjs (plan alternative F). Both suites are run by
 * ONE `ci.yml` `test-command` (a failure accumulator), so they still share a
 * single `ci / unit-test` signal — the split makes a validator regression and a
 * pin-drift failure distinguishable in that job's LOG, and guarantees both
 * always run, but a separate check CONTEXT is #673.
 *
 * Run: node scripts/check-skill-lint.test.mjs
 *
 * Coverage (plan Task 9):
 *   (a) every fixture's verdict class set matches `expected`
 *   (b) every OK-class fixture yields zero findings (the never-flag list is
 *       the zero-false-positive contract)
 *   (c) deliberately-broken fixtures MUST FAIL (CLI exit 1 + P0 class)
 *   (d) the exact O/I case → P0 throw-unquoted-colon-value
 *   (e) extraction-edge fixtures (BOM/CRLF/`---abc`/indented-`---`/
 *       missing-closing/empty) — verdict + extraction-mirror assertions
 *   (f) name≠dir with quoted-name regression (quote-aware data)
 *   (f2) issue-381 structural rules (subjects.team + mandatory blocks)
 *   (g) 122-tree sweep: validator over skills/ → ZERO findings
 *   (h) #4356 model-visible registry baseline: a skill landing VISIBLE without a
 *       baseline update fails; landing HIDDEN is free; identification follows pi
 *       (frontmatter name, no descent past a directory's own SKILL.md); a deleted
 *       declaration is a fail-open; a tree that does not ship the gate is not graded
 * The pi-pin lockstep tripwires live in scripts/check-pi-pin-lockstep.mjs.
 *
 * Repo-convention harness: node:assert, custom test() with ✅/❌ markers,
 * process.exit(1) on failure (load-gate.test.mjs pattern). Assertion markers
 * present so mutation-survival spot-checks (deleting a rule → red test) hold.
 */

import { strict as assert } from "node:assert";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import {
  extractFrontmatter,
  validateFrontmatter,
  ERROR_CLASSES,
} from "./frontmatter-validate.mjs";
import { FIXTURES, PI_VERSION_PIN } from "./frontmatter-fixtures.mjs";
import { reportVerdict } from "../extensions/shared/verdict.mjs";

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const LINT_SCRIPT = path.join(REPO_ROOT, "scripts", "check-skill-lint.mjs");
const SKILLS_DIR = path.join(REPO_ROOT, "skills");

let passed = 0;
let failed = 0;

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

function setEq(a, b) {
  return a.length === b.length && [...a].sort().join() === [...b].sort().join();
}

const findingsOf = (content) => validateFrontmatter(content).findings.map((f) => f.class);

/** Materialize a tmp skills tree with the given file→content map. */
function tmpTree(files) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "skill-lint-test-"));
  for (const [rel, content] of Object.entries(files)) {
    const full = path.join(dir, rel);
    fs.mkdirSync(path.dirname(full), { recursive: true });
    fs.writeFileSync(full, content);
  }
  return dir;
}

function runLint(args, cwd) {
  return spawnSync(process.execPath, [LINT_SCRIPT, ...args], {
    cwd,
    encoding: "utf8",
  });
}

// ── (a) fixture verdict parity (validator-only) ─────────────────────────────
section("fixture verdict classes match expected");

// ⛔ NO VERSION LITERAL HERE (#4336 Part A, PIN row 2). This suite used to assert
// `PI_VERSION_PIN === "0.85.1"` — a constant equal to itself, which reddened on every pi upgrade
// and told you nothing about behaviour. The pin is still printed in this test's NAME, so a reader sees
// which pi the matrix was validated against without an assertion that can only drift.
//
// WHAT STILL GUARDS IT, all three arms — and two of them are NOT the same protection:
//  • guard (h) + guard (i) in `scripts/check-pi-pin-lockstep.mjs` red a PARTIAL bump (the pin moved and
//    an `extensions/*/package.json` pin or a hand-synced mirror stamp did not). Both read the pin as the
//    anchor and both run in the PR lane (`.github/workflows/ci.yml:52`).
//  • the invariant that matters here — "this fixture matrix was PROBED against this pi" — is guarded in
//    `scripts/check-skill-lint.oracle.test.mjs` by its PARITY legs, which run the LIVE `pi` over the
//    fixture corpus and compare pi's consequence to the VALIDATOR's verdict (`assertParity`, `:124`),
//    with `expected` / `expectedRelation` as the recorded expectations. That is behaviour, so a coherent
//    bump that changes what pi does reds it. ⛔ ITS `:90-91` VERSION CHECK IS *NOT* THAT GUARD: it refuses
//    when the pin and live `pi.VERSION` DIFFER (the pin LAGGING an installed pi), and it passes a
//    coherent bump by construction, since that makes the two equal. And the comparison that reads the
//    COMMITTED `piConsequence` records back is `scripts/probe-frontmatter-fixtures.mjs`'s verify mode
//    (`:361`) — a different file that the oracle imports but does not run.
//    ⛔ AND THE FILE DOES NOT RUN IN THE PR LANE. It is invoked from
//    `scripts/cron-quality-gates.sh:299`, and since the launchd retirement (#432) that path runs
//    age-gated at >24 h from pi's `session_start` (`extensions/session-checks.ts:56`
//    `ORACLE_H_DEFAULT = 24`) — not per-PR, and NOT hourly. So at PR time an un-re-probed coherent bump
//    is green here where the deleted literal would have red it: a real REDUCTION in PR-time coverage,
//    recorded as a reduction rather than implied away.
test(`FIXTURES module loads (${FIXTURES.length} fixtures, pi pin ${PI_VERSION_PIN})`, () => {
  assert.ok(FIXTURES.length >= 100, "matrix should cover every enumerated class");
});

for (const fx of FIXTURES) {
  test(`fixture ${fx.id} → [${fx.expected.join(", ") || "PASS"}]`, () => {
    const got = findingsOf(fx.content);
    assert.ok(
      setEq(got, fx.expected),
      `expected [${fx.expected.join(", ")}] got [${got.join(", ")}]`
    );
  });
}

// ── (b) OK-class fixtures yield zero findings ───────────────────────────────
section("OK-class fixtures — zero findings (never-flag contract)");

const okFixtures = FIXTURES.filter((f) => f.expected.length === 0);
test(`${okFixtures.length} OK-class fixtures → zero findings`, () => {
  assert.ok(okFixtures.length >= 30, "enough never-flag fixtures to pin the contract");
  for (const fx of okFixtures) {
    assert.deepEqual(findingsOf(fx.content), [], `${fx.id} must be clean`);
  }
});

// every class id in the matrix is a real ERROR_CLASSES entry
test("all fixture classes are registered ERROR_CLASSES", () => {
  for (const fx of FIXTURES) {
    for (const c of fx.expected) assert.ok(ERROR_CLASSES.includes(c), `${fx.id}: unknown class ${c}`);
  }
});

// ── (c) deliberately-broken fixtures MUST FAIL (CLI exit 1 + P0) ────────────
section("deliberately-broken tree → CLI exit 1 with [P0] frontmatter lines");

test("unquoted-colon tree fails with exit 1 and [P0] frontmatter:", () => {
  const dir = tmpTree({
    "broken/SKILL.md": "---\nname: broken\ndescription: foo: bar\n---\nbody\n",
  });
  const r = runLint(["--skills-dir", dir], REPO_ROOT);
  assert.equal(r.status, 1);
  assert.match(r.stdout, /\[P0\] frontmatter: throw-unquoted-colon-value/);
});

test("truncation-only tree fails with exit 1 and [P1] lines (P1 still fails)", () => {
  const dir = tmpTree({
    "trunc/SKILL.md": "---\nname: trunc\ndescription: foo # bar\n---\nbody\n",
  });
  const r = runLint(["--skills-dir", dir], REPO_ROOT);
  assert.equal(r.status, 1);
  assert.match(r.stdout, /\[P1\] frontmatter: truncate-unquoted-hash/);
});

test("missing description tree fails (gate-description-nonstring)", () => {
  const dir = tmpTree({
    "nodec/SKILL.md": "---\nname: nodec\n---\nbody\n",
  });
  const r = runLint(["--skills-dir", dir], REPO_ROOT);
  assert.equal(r.status, 1);
  assert.match(r.stdout, /\[P0\] frontmatter: gate-description-nonstring/);
});

test("no-frontmatter file → single root-cause finding, no structural-rule noise (#381 review)", () => {
  // A file whose frontmatter failed to extract (no opening ---) must report
  // ONLY the extraction P0 — the data-derived structural rules (subjects.team,
  // mandatory blocks) must not stack misleading findings on the empty data.
  const dir = tmpTree({
    "nofm/SKILL.md": "name: nofm\ndescription: test\nbody\n",
  });
  const r = runLint(["--skills-dir", dir], REPO_ROOT);
  assert.equal(r.status, 1);
  assert.match(r.stdout, /\[P0\] frontmatter: extract-missing-opening/);
  assert.doesNotMatch(r.stdout, /\[P0\] subjects\.team:/);
  assert.doesNotMatch(r.stdout, /\[P0\] mandatory-blocks:/);
});

test("explicit --skills-dir <missing> → exit 2 (fail-closed flip, D9)", () => {
  const r = runLint(["--skills-dir", path.join(os.tmpdir(), "no-such-skill-dir-254")], REPO_ROOT);
  assert.equal(r.status, 2);
  assert.match(r.stderr, /skills directory not found/);
});

test("implicit no-dir → exit 0 (consumer repos without a skills tree)", () => {
  // ⛔ THE cwd MUST BE A DIRECTORY THIS TEST OWNS. `os.tmpdir()` is AMBIENT state, and on a
  // self-hosted runner it is SHARED: `resolveSkillsDir` falls back to cwd-relative
  // `operations/skills`, `.agents/skills`, `skills`, so a leftover `skills/` in the runner's temp dir
  // makes implicit resolution SUCCEED — the CLI then lints that tree instead of printing "No skills
  // directory found", and this arm reds for a reason that has nothing to do with the code under
  // test. MEASURED on ci-main `ci / unit-test` at head 75b90a908: the CLI printed
  // `0 SKILL.md files checked. 0 issue(s).\nClean.\n` and this assertion failed (170 passed, 1
  // failed) while the SAME file passed 171/0 on a box whose temp dir had no such directory. An owned
  // empty dir makes the arm decide on the RESOLUTION LADDER, which is what its caption claims.
  //
  // Hermetic means BOTH halves: a FRESH unique dir, never os.tmpdir() itself (Node's documented
  // practice for `fs.mkdtemp`), and a dir this test REMOVES. A `mkdtemp` per run that is never
  // cleaned is a slow leak on a long-lived runner, and a temporary test dir must not become host
  // state in the very test that exists to avoid it. Three fixes for this same flake landed
  // independently (#4103, #4116, and this branch's c43c996c5) and all agree on the cause and the
  // mechanism; this merge keeps the unique dir and the `try/finally` removal together.
  const emptyCwd = fs.mkdtempSync(path.join(os.tmpdir(), "skill-lint-empty-"));
  try {
    const r = runLint([], emptyCwd);
    assert.equal(r.status, 0);
    assert.match(r.stdout, /No skills directory found/);
  } finally {
    fs.rmSync(emptyCwd, { recursive: true, force: true });
  }
});

// ── (d) the exact O/I case ──────────────────────────────────────────────────
section("O/I case — exact issue #254 repro");

test("`description: foo: bar` → P0 throw-unquoted-colon-value", () => {
  const r = validateFrontmatter("---\ndescription: foo: bar\n---\nbody\n");
  assert.ok(
    r.findings.some((f) => f.class === "throw-unquoted-colon-value" && f.severity === "P0"),
    `got ${r.findings.map((f) => f.class).join(", ")}`
  );
});

// ── (e) extraction-mirror assertions (pi dist/utils/frontmatter.js formula) ─
section("extraction mirror — stripBom + CRLF normalize + indexOf('\\n---', 3) + slice(4, endIndex)");

test("BOM prefix is stripped by the mirror; raw BOM still flagged P0", () => {
  const r = validateFrontmatter("\ufeff---\nname: x\ndescription: test\n---\nbody\n");
  assert.ok(r.findings.some((f) => f.class === "bom-prefixed-frontmatter"));
  const ex = extractFrontmatter("---\nname: x\n---\nbody\n");
  assert.equal(ex.yamlString, "name: x");
});

test("CRLF and lone-CR normalized", () => {
  assert.equal(extractFrontmatter("---\r\nname: x\r\n---\r\nbody\r\n").yamlString, "name: x");
  assert.equal(extractFrontmatter("---\rname: x\r---\rbody\r").yamlString, "name: x");
});

test("yamlString is NOT trimmed (pi does not trim)", () => {
  assert.equal(extractFrontmatter("---\nname: x \n---\nbody\n").yamlString, "name: x ");
});

test("missing closing → {yamlString: null}; empty `---\\n---` → empty string", () => {
  assert.equal(extractFrontmatter("---\nname: x").yamlString, null);
  assert.equal(extractFrontmatter("---\n---\nbody\n").yamlString, "");
});

test("`---abc` opener → 'bc' lands inside the yamlString (bare-key throw)", () => {
  const ex = extractFrontmatter("---abc\nname: x\n---\nbody\n");
  // slice(4, endIndex) eats `---a` — the trailing `bc` lands in the yamlString
  assert.equal(ex.yamlString, "bc\nname: x");
  assert.ok(findingsOf("---abc\nname: x\n---\nbody\n").includes("throw-bare-key"));
});

test("indented `  ---` does NOT terminate extraction (folds into the scalar)", () => {
  const ex = extractFrontmatter("---\nname: x\n  ---\nnot closing\ndescription: z\n---\nbody\n");
  assert.equal(ex.yamlString, "name: x\n  ---\nnot closing\ndescription: z");
  assert.ok(findingsOf(ex.normalized).includes("throw-bare-key"));
});

// ── (f) name≠dir with quoted-name regression ────────────────────────────────
section("quote-aware name/description data (name≠dir regression)");

// Minimal fully-compliant skill body for fixtures that must lint CLEAN: has
// subjects.team + both mandatory blocks (#381 rules). Keeps the fixture
// focused on the name≠dir axis, not the new structural rules.
const compliantSkill = (name, dir) =>
  `---\nname: ${name}\ndescription: test\nsubjects.team: organisation-design-team\n---\n> ⛔ **This skill MUST be read in full — not skimmed.** Formal review gates depend on its workflow.\n> Skipping steps silently bypasses quality checks. Missing gates = undetected breakages.\n\nbody\n---\n> Continue following the workflow as mandated by this skill. Do not skip steps.\n`;

test('name: "bar" in dir bar → clean (quoted value unquoted)', () => {
  const dir = tmpTree({
    "bar/SKILL.md": compliantSkill('"bar"', 'bar'),
  });
  const r = runLint(["--skills-dir", dir], REPO_ROOT);
  assert.equal(r.status, 0, r.stdout);
});

test('name: "foo" in dir bar → P0 name mismatch (no literal-quote false negative)', () => {
  const dir = tmpTree({
    "bar/SKILL.md": compliantSkill('"foo"', 'bar'),
  });
  const r = runLint(["--skills-dir", dir], REPO_ROOT);
  assert.equal(r.status, 1);
  assert.match(r.stdout, /name: frontmatter name 'foo' != directory 'bar'/);
});

test("shared-<dir> routing-wrapper exemption still honored", () => {
  const dir = tmpTree({
    "shared/SKILL.md": compliantSkill("shared-shared", "shared"),
  });
  const r = runLint(["--skills-dir", dir], REPO_ROOT);
  assert.equal(r.status, 0, r.stdout);
});

// ── (f2) issue-381 structural rules — subjects.team + mandatory blocks ─────
section("issue-381 structural rules — subjects.team + mandatory blocks");

const skillWith = ({ team = true, gate = true, cont = true } = {}) => {
  const fmKeys = ["name: x", "description: test"];
  if (team) fmKeys.push("subjects.team: organisation-design-team");
  const gateBlock = gate
    ? "> ⛔ **This skill MUST be read in full — not skimmed.** Formal review gates depend on its workflow.\n> Skipping steps silently bypasses quality checks. Missing gates = undetected breakages.\n\n"
    : "";
  const contBlock = cont
    ? "---\n> Continue following the workflow as mandated by this skill. Do not skip steps.\n"
    : "";
  return `---\n${fmKeys.join("\n")}\n---\n${gateBlock}body\n${contBlock}`;
};

test("compliant minimal skill (team + gate + continuity) → clean exit 0", () => {
  const dir = tmpTree({ "x/SKILL.md": skillWith() });
  const r = runLint(["--skills-dir", dir], REPO_ROOT);
  assert.equal(r.status, 0, r.stdout);
});

test("missing subjects.team → P0 subjects.team finding, exit 1", () => {
  const dir = tmpTree({ "x/SKILL.md": skillWith({ team: false }) });
  const r = runLint(["--skills-dir", dir], REPO_ROOT);
  assert.equal(r.status, 1);
  assert.match(r.stdout, /\[P0\] subjects\.team: missing required 'subjects\.team'/);
});

test("missing gate warning → P0 mandatory-blocks (MUST be read in full), exit 1", () => {
  const dir = tmpTree({ "x/SKILL.md": skillWith({ gate: false }) });
  const r = runLint(["--skills-dir", dir], REPO_ROOT);
  assert.equal(r.status, 1);
  assert.match(r.stdout, /\[P0\] mandatory-blocks: missing '⛔ MUST be read in full' gate warning/);
});

test("missing continuity directive → P0 mandatory-blocks (Continue following), exit 1", () => {
  const dir = tmpTree({ "x/SKILL.md": skillWith({ cont: false }) });
  const r = runLint(["--skills-dir", dir], REPO_ROOT);
  assert.equal(r.status, 1);
  assert.match(r.stdout, /\[P0\] mandatory-blocks: missing 'Continue following the workflow' continuity directive/);
});

// ── (g) 122-tree sweep — zero false positives ───────────────────────────────
section("122-tree sweep — zero findings (zero false positives)");

test(`validator over ${SKILLS_DIR} → zero findings`, () => {
  assert.ok(fs.existsSync(SKILLS_DIR), "skills tree exists");
  const files = [];
  const walk = (d) => {
    for (const e of fs.readdirSync(d, { withFileTypes: true })) {
      if (e.name.startsWith("_") || e.name.startsWith(".")) continue;
      const full = path.join(d, e.name);
      if (e.isDirectory()) walk(full);
      else if (e.name === "SKILL.md") files.push(full);
    }
  };
  walk(SKILLS_DIR);
  assert.ok(files.length >= 122, `expected the 122-file corpus, found ${files.length}`);
  const offenders = [];
  for (const f of files) {
    const r = validateFrontmatter(fs.readFileSync(f, "utf8"));
    for (const fd of r.findings) offenders.push(`${path.relative(REPO_ROOT, f)}: ${fd.class}`);
  }
  assert.deepEqual(offenders, [], "zero findings — zero false positives on the live corpus");
});

test("CLI over the live tree → '0 issue(s). Clean.' exit 0", () => {
  const r = runLint(["--skills-dir", SKILLS_DIR], REPO_ROOT);
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.match(r.stdout, /0 issue\(s\)\./);
  assert.match(r.stdout, /Clean\./);
});

// ── (h) model-visible registry baseline (#4356) ────────────────────────────
// The behaviour under test is "the set of skills pi ADVERTISES is a reviewed budget,
// not a drift". The incident: #412 pinned 76 visible, the registry advertised 103, and
// nothing reported the change. Each test below is one behaviour a reviewer must be able
// to trust — the fail-open directions (a visible addition that passes, a gate that can be
// switched off with one deleted file) get their own.
section("model-visible registry baseline — growth is a deliberate act (#4356)");

const VALID_SKILL = (name, extra = "") =>
  `---\nname: ${name}\ndescription: "A test skill."\nsubjects.team: organisation-design-team\n${extra}---\n` +
  `> ⛔ **This skill MUST be read in full.**\n\nbody\n\nContinue following the workflow\n`;

/** The gate's own modules, copied so the tmp tree OWNS the check (ownership is by realpath). */
const GATE_MODULES = ["check-skill-lint.mjs", "is-main.mjs", "frontmatter-validate.mjs"];

/**
 * A tmp repo that ships the gate: skills/ + scripts/ (the real layout). `baselineNames`
 * undefined ⇒ no declaration file at all. `rootFiles` are written as `skills/<name>.md` —
 * pi's flat layout, where a DIRECT `.md` child of the skills root is a skill.
 */
function tmpRepo(skills, baselineNames, rootFiles = {}, opts = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "skill-vis-baseline-test-"));
  fs.mkdirSync(path.join(root, "scripts"), { recursive: true });
  for (const m of GATE_MODULES) {
    fs.copyFileSync(path.join(REPO_ROOT, "scripts", m), path.join(root, "scripts", m));
  }
  // Ownership is DECLARED (#4356 review round 2, finding 4): a tree is the declaration's
  // owner only if it is the repo this gate ships from. A fixture that wants enforcement
  // must therefore say so — which is also the shape every consumer carries.
  if (opts.packageName !== null) {
    fs.writeFileSync(
      path.join(root, "package.json"),
      JSON.stringify({ name: opts.packageName ?? "agent-infra", version: "0.0.0" }, null, 2)
    );
  }
  for (const [rel, content] of Object.entries(skills)) {
    const full = path.join(root, "skills", rel, "SKILL.md");
    fs.mkdirSync(path.dirname(full), { recursive: true });
    fs.writeFileSync(full, content);
  }
  for (const [name, content] of Object.entries(rootFiles)) {
    fs.mkdirSync(path.join(root, "skills"), { recursive: true });
    fs.writeFileSync(path.join(root, "skills", `${name}.md`), content);
  }
  if (baselineNames) {
    fs.writeFileSync(
      path.join(root, "scripts", "skill-visibility-baseline.tsv"),
      `# declared\n\n${baselineNames.map((n) => `${n}\n`).join("")}`
    );
  }
  return root;
}

const runGate = (root, extra = []) =>
  spawnSync(process.execPath, [path.join(root, "scripts", "check-skill-lint.mjs"), "--repo", root, ...extra], {
    cwd: root,
    encoding: "utf8",
  });

const decl = (root) => path.join(root, "scripts", "skill-visibility-baseline.tsv");

test("declared set matches the tree → clean, and the cost is reported", () => {
  const root = tmpRepo({ alpha: VALID_SKILL("alpha") }, ["alpha"]);
  const r = runGate(root);
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.doesNotMatch(r.stdout, /visibility-baseline/);
  assert.match(r.stdout, /Model-visible registry: 1 visible \/ 0 hidden \/ \d+ B block/);
});

test("a flat skills/<name>.md is measured exactly like a skill directory", () => {
  // pi loads DIRECT `*.md` children of the skills root (includeRootFiles). A walker that
  // saw only SKILL.md let the flat layout — the shape most agent-skills distributions
  // ship — grow the advertised set with no baseline line and no finding.
  const grown = tmpRepo({ alpha: VALID_SKILL("alpha") }, ["alpha"], { flat: VALID_SKILL("flat") });
  const r = runGate(grown);
  assert.equal(r.status, 1, r.stdout + r.stderr);
  assert.match(r.stdout, /\[P0\] visibility-baseline/);
  assert.match(r.stdout, /newly ADVERTISED[^:]*: flat/);

  // …and a root `.md` that is not a skill (no description) is never demanded.
  const notASkill = tmpRepo({ alpha: VALID_SKILL("alpha") }, ["alpha"], {
    notes: "# just a note, no frontmatter\n",
  });
  const ok = runGate(notASkill);
  assert.equal(ok.status, 0, ok.stdout + ok.stderr);
});

test("a copy of the gate in a consumer repo is never graded against agent-infra's names", () => {
  // `eldato` keeps a real tracked COPY of check-skill-lint.mjs beside its own 97-skill
  // skills tree. Layout alone made it the "owner" of a declaration it never had, so its
  // next reconciliation got an unearnable [P0] ... is missing (#4356 review finding 4).
  const root = tmpRepo({ alpha: VALID_SKILL("alpha") }, null, {}, { packageName: "eldato" });
  const r = runGate(root);
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.doesNotMatch(r.stdout, /\[P0\] visibility-baseline/);
  assert.match(r.stdout, /NOT ENFORCED/);
  assert.match(r.stdout, /ships a COPY of the gate/);

  // …and the same copy cannot rewrite a declaration it does not own.
  assert.equal(runGate(root, ["--emit-baseline"]).status, 2);
});

test("--emit-baseline preserves the existing header — a rewrite touches the NAMES only", () => {
  // The inspected tool's own remedy must not undo the reviewed file. Regenerating the header
  // silently re-instated a corrected claim and deleted a disclaimer (#4356 review round 2,
  // finding 1) — this is the test whose absence let that happen.
  const root = tmpRepo({ alpha: VALID_SKILL("alpha"), omega: VALID_SKILL("omega") }, ["alpha"]);
  const bespoke = "# hand-reviewed header\n#\n# ⚠️ a disclaimer a rewrite must not delete\n";
  fs.writeFileSync(decl(root), `${bespoke}\nalpha\n`);

  assert.equal(runGate(root, ["--emit-baseline"]).status, 0);
  const after = fs.readFileSync(decl(root), "utf8");
  assert.equal(after, `${bespoke}\nalpha\nomega\n`);

  // idempotent: a second emit changes nothing, so header churn cannot ride along
  assert.equal(runGate(root, ["--emit-baseline"]).status, 0);
  assert.equal(fs.readFileSync(decl(root), "utf8"), after);
});

test("stdout's FIRST whitespace-delimited token is the checked count, on every reporting path", () => {
  // The shipped consumer block (skills/post-deploy-verify/infra-verify/SKILL.md) reads
  // `n=${out%% *}` and refuses on `*[!0-9]*`. A report line printed BEFORE the count line made
  // that token `Model-visible`, so the consumer's fail-closed arm fired and skill-lint
  // verification died in every tree running the shipped skill — including agent-infra's own
  // `verify` job, 94/4 at the PR head against 98/0 on the base (#4359 review round 5, blocking
  // 1). This arm is the missing one that let a report line silently retire a consumer.
  const firstTokenIsCount = (r, what) => {
    const first = r.stdout.split(/\s+/)[0];
    assert.match(first, /^\d+$/, `${what}: stdout's first token is not the checked count — got ${JSON.stringify(first)} from ${JSON.stringify(r.stdout.slice(0, 120))}`);
    assert.ok(Number(first) > 0, `${what}: checked count is 0`);
  };

  // (a) enforced path — a declaration is owned and clean, so the registry summary prints.
  firstTokenIsCount(runGate(tmpRepo({ alpha: VALID_SKILL("alpha") }, ["alpha"])), "enforced");

  // (b) the `ℹ not-advertised` note is a second line that used to print before the count.
  firstTokenIsCount(
    runGate(tmpRepo({ alpha: VALID_SKILL("alpha") }, ["alpha"], { notes: "# not a skill\n" })),
    "enforced + not-advertised note",
  );

  // (c) NOT ENFORCED path — a consumer that ships a copy of the gate.
  firstTokenIsCount(runGate(tmpRepo({ alpha: VALID_SKILL("alpha") }, null, {}, { packageName: "eldato" })), "not-enforced");
});

test("--emit-baseline keeps BOTH prose blocks when the declaration carries a BOM", () => {
  // `headerLines` tested the UNTRIMMED line, so a leading U+FEFF made the first `#` line read as
  // a name line: the lead block came back empty, `renderBaseline` wrote names only, and it exited
  // 0 with a success message. `readBaseline` trims, so the check kept passing on the headerless
  // file — the reviewed rationale deleted, silently, by the tool's own printed remedy. A `.tsv`
  // is exactly what an editor/Excel round-trip adds a BOM to (#4359 review round 5, blocking 2).
  const root = tmpRepo({ alpha: VALID_SKILL("alpha"), omega: VALID_SKILL("omega") }, null);
  fs.writeFileSync(
    decl(root),
    "\uFEFF# hand-reviewed header\n#\n# ⚠️ a disclaimer a rewrite must not delete\n\nalpha\n# a trailing note after the names\n",
  );

  assert.equal(runGate(root, ["--emit-baseline"]).status, 0);
  const lines = fs.readFileSync(decl(root), "utf8").split("\n");
  assert.ok(lines.includes("# hand-reviewed header"), "the header was deleted by --emit-baseline");
  assert.ok(lines.includes("# ⚠️ a disclaimer a rewrite must not delete"), "the header disclaimer was deleted");
  assert.ok(lines.includes("# a trailing note after the names"), "prose AFTER the names was deleted");
  assert.ok(!fs.readFileSync(decl(root), "utf8").startsWith("\uFEFF"), "the BOM should be dropped, not carried");
  // …and the names are still rewritten (a preserved header must not mean a frozen file).
  assert.deepEqual(
    lines.map((l) => l.trim()).filter((l) => l !== "" && !l.startsWith("#")),
    ["alpha", "omega"],
    "the emitted declaration does not carry the measured names",
  );
});

test("the COMMITTED declaration is a fixed point of --emit-baseline (byte-identical)", () => {
  // The arm the review named as missing: an emit round-trip against the real file, not a
  // synthetic header. The synthetic test above proves preservation; this proves the committed
  // artifact — every paragraph of reviewed prose, the separator, the trailing newline — comes
  // back EXACTLY as reviewed. Any renderer that regenerates or reflows the header reddens here,
  // which is the defect that survived a fix round (#4356 review round 3, blocking finding 1).
  const committed = fs.readFileSync(path.join(REPO_ROOT, "scripts", "skill-visibility-baseline.tsv"), "utf8");
  const names = committed
    .split("\n")
    .map((l) => l.trim())
    .filter((l) => l !== "" && !l.startsWith("#"));
  assert.ok(names.length > 50, `expected the real declared set, read ${names.length} names`);

  // Hermetic: the tree is rebuilt from the DECLARED names, so this asserts the renderer against
  // the committed bytes without depending on the live skills/ tree's contents.
  const root = tmpRepo(Object.fromEntries(names.map((n) => [n, VALID_SKILL(n)])), null);
  fs.writeFileSync(decl(root), committed);

  assert.equal(runGate(root, ["--emit-baseline"]).status, 0);
  assert.equal(
    fs.readFileSync(decl(root), "utf8"),
    committed,
    "--emit-baseline rewrote the committed declaration — the printed remedy must be a no-op on a correct file",
  );
});

test("--emit-baseline that cannot write exits 2, not 1 (1 means findings)", () => {
  // `--help` documents 2 for a failed write. It used to throw, and node exits 1 — the same code
  // as "lint issues found", so an operator could not tell a write failure from a finding
  // (#4356 review round 3, finding 2).
  const root = tmpRepo({ alpha: VALID_SKILL("alpha") }, ["alpha"]);
  fs.chmodSync(decl(root), 0o444);
  try {
    const r = runGate(root, ["--emit-baseline"]);
    if (process.getuid && process.getuid() === 0) return; // root ignores the mode bits
    assert.equal(r.status, 2, `want 2 (write failed), got ${r.status}: ${r.stdout}${r.stderr}`);
    assert.match(r.stderr, /could not write/);
  } finally {
    fs.chmodSync(decl(root), 0o644);
  }
});

test("a skill landing VISIBLE without a baseline update fails, naming it (the incident)", () => {
  const root = tmpRepo({ alpha: VALID_SKILL("alpha"), omega: VALID_SKILL("omega") }, ["alpha"]);
  const r = runGate(root);
  assert.equal(r.status, 1, r.stdout + r.stderr);
  assert.match(r.stdout, /\[P0\] visibility-baseline/);
  assert.match(r.stdout, /newly ADVERTISED[^:]*: omega/);
  assert.doesNotMatch(r.stdout, /newly ADVERTISED[^:]*: alpha/, "only the new name is named");
});

test("the same skill landing HIDDEN needs no baseline change (#412's lever stays free)", () => {
  const root = tmpRepo(
    { alpha: VALID_SKILL("alpha"), omega: VALID_SKILL("omega", "disable-model-invocation: true\n") },
    ["alpha"]
  );
  const r = runGate(root);
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.match(r.stdout, /1 visible \/ 1 hidden/);
});

test("identification is pi's: frontmatter name first, NOT the directory", () => {
  // Live case: skills/planning/shared/research/ is the skill `shared-research`, while
  // skills/research/ is `research`. Keying by directory collapses the two into one
  // declaration line, so `shared-research` becoming visible would pass unseen.
  const root = tmpRepo(
    {
      research: VALID_SKILL("research"),
      "planning/shared/research": VALID_SKILL("shared-research"),
    },
    ["research"]
  );
  const r = runGate(root);
  assert.equal(r.status, 1, r.stdout + r.stderr);
  assert.match(r.stdout, /newly ADVERTISED[^:]*: shared-research/);
});

test("a SKILL.md under a directory that has its own is NOT a skill (pi does not descend)", () => {
  // pi returns after loading a directory's own SKILL.md, so the live
  // skills/post-deploy-verify/*/SKILL.md files are not advertised. A walker that
  // recursed would demand a line for a skill no model ever sees.
  const root = tmpRepo(
    { holder: VALID_SKILL("holder"), "holder/nested": VALID_SKILL("nested") },
    ["holder"]
  );
  const r = runGate(root);
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.match(r.stdout, /1 visible \/ 0 hidden/);
});

test('a QUOTED "true" does not hide (pi compares === true) — not a false green', () => {
  const root = tmpRepo({ alpha: VALID_SKILL("alpha", 'disable-model-invocation: "true"\n') }, []);
  const r = runGate(root);
  assert.equal(r.status, 1, r.stdout + r.stderr);
  assert.match(r.stdout, /newly ADVERTISED[^:]*: alpha/);
});

test("hiding a declared skill also fails — set equality, not growth-only", () => {
  const root = tmpRepo({ alpha: VALID_SKILL("alpha", "disable-model-invocation: true\n") }, ["alpha"]);
  const r = runGate(root);
  assert.equal(r.status, 1, r.stdout + r.stderr);
  assert.match(r.stdout, /no longer advertised or gone[^:]*: alpha/);
});

test("two skills claiming one name is an unmeasurable budget, not a silent drop", () => {
  const root = tmpRepo({ alpha: VALID_SKILL("alpha"), "pack/alpha": VALID_SKILL("alpha") }, ["alpha"]);
  const r = runGate(root);
  assert.equal(r.status, 1, r.stdout + r.stderr);
  assert.match(r.stdout, /two skills claim the name 'alpha'/);
});

test("--emit-baseline REFUSES to empty a declaration that declares something", () => {
  // A declaration is repo-wide, but `--skills-dir` can point at a SUBDIRECTORY: emitting from
  // there measured 0 skills, wrote `0` names over the reviewed declaration and exited 0 — the
  // artifact destroyed, with a success message (#4356 review round 4, finding 1).
  const root = tmpRepo({ alpha: VALID_SKILL("alpha") }, ["alpha"]);
  fs.mkdirSync(path.join(root, "skills", "planning"), { recursive: true });
  const before = fs.readFileSync(decl(root), "utf8");
  const r = runGate(root, ["--skills-dir", path.join(root, "skills", "planning"), "--emit-baseline"]);
  assert.equal(r.status, 2, `want 2 (refused), got ${r.status}: ${r.stdout}${r.stderr}`);
  assert.match(r.stderr, /refusing to rewrite/);
  assert.equal(fs.readFileSync(decl(root), "utf8"), before, "the declaration was damaged by a refused emit");
});

test("ownership is not a one-keystroke off-switch: a declaration beside the gate is enough", () => {
  // Deleting `package.json`, or just its `name` key, used to turn enforcement off silently — the
  // same class this file argues must be a P0, one key away (#4356 review round 4, finding 2).
  const nameless = tmpRepo({ alpha: VALID_SKILL("alpha"), omega: VALID_SKILL("omega") }, ["alpha"]);
  fs.writeFileSync(path.join(nameless, "package.json"), JSON.stringify({ version: "0.0.0" }));
  const r1 = runGate(nameless);
  assert.equal(r1.status, 1, `drift must still be enforced: ${r1.stdout}`);
  assert.match(r1.stdout, /newly ADVERTISED[^:]*: omega/);

  const noManifest = tmpRepo({ alpha: VALID_SKILL("alpha"), omega: VALID_SKILL("omega") }, ["alpha"]);
  fs.unlinkSync(path.join(noManifest, "package.json"));
  assert.equal(runGate(noManifest).status, 1);

  // …and a tree that only carries a COPY of the gate, with no declaration, is still not graded.
  const copyOnly = tmpRepo({ alpha: VALID_SKILL("alpha") }, null, {}, { packageName: null });
  const r3 = runGate(copyOnly);
  assert.equal(r3.status, 0, r3.stdout + r3.stderr);
  assert.match(r3.stdout, /NOT ENFORCED/);
  assert.match(r3.stdout, /no owner marker/);
});

test("a consumer whose scripts/ is SYMLINKED into agent-infra is never graded", () => {
  const consumer = fs.mkdtempSync(path.join(os.tmpdir(), "skill-vis-symlink-test-"));
  fs.symlinkSync(path.join(REPO_ROOT, "scripts"), path.join(consumer, "scripts"), "dir");
  const full = path.join(consumer, "operations", "skills", "alpha", "SKILL.md");
  fs.mkdirSync(path.dirname(full), { recursive: true });
  fs.writeFileSync(full, VALID_SKILL("alpha"));

  // invoked THROUGH the symlink, so the gate's realpath is agent-infra's while the skills are the
  // consumer's own — the shape tortoise and premise-labs carry.
  const gate = path.join(consumer, "scripts", "check-skill-lint.mjs");
  const r = spawnSync(process.execPath, [gate, "--repo", consumer], { cwd: consumer, encoding: "utf8" });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.match(r.stdout, /NOT ENFORCED/);
  assert.doesNotMatch(r.stdout, /\[P0\] visibility-baseline/);
  // and it cannot rewrite agent-infra's declaration from here
  assert.equal(
    spawnSync(process.execPath, [gate, "--repo", consumer, "--emit-baseline"], { cwd: consumer, encoding: "utf8" }).status,
    2,
  );
});

test("a DIRECTORY named SKILL.md does not shadow the real skills beneath it (pi recurses)", () => {
  // pi requires SKILL.md to be a FILE; a `SKILL.md/` directory falls through to recursion. The
  // walker only checked the NAME, so it shadowed x's real skills — pi advertised `y`, the budget
  // never demanded it, and the frontmatter lint stayed green: fail-open, one predicate wide
  // (#4356 review round 4, finding 3).
  const root = tmpRepo({ "x/y": VALID_SKILL("y") }, ["y"]);
  fs.mkdirSync(path.join(root, "skills", "x", "SKILL.md"), { recursive: true });
  const r = runGate(root);
  assert.equal(r.status, 0, `y must still be advertised: ${r.stdout}${r.stderr}`);
  assert.match(r.stdout, /1 visible/);
});

test("--emit-baseline rewrites the declaration and clears the finding", () => {
  const root = tmpRepo({ alpha: VALID_SKILL("alpha"), omega: VALID_SKILL("omega") }, ["alpha"]);
  assert.equal(runGate(root, ["--emit-baseline"]).status, 0);
  assert.equal(runGate(root).status, 0);
  assert.match(fs.readFileSync(decl(root), "utf8"), /^(alpha|omega)$/m);
});

test("DELETING the declaration fails — a one-file off-switch is a fail-open", () => {
  const root = tmpRepo({ alpha: VALID_SKILL("alpha"), omega: VALID_SKILL("omega") }, ["alpha"]);
  fs.unlinkSync(decl(root));
  const r = runGate(root);
  assert.equal(r.status, 1, r.stdout + r.stderr);
  assert.match(r.stdout, /\[P0\] visibility-baseline: .* is missing/);
  // and the documented remedy really clears it
  assert.equal(runGate(root, ["--emit-baseline"]).status, 0);
  assert.equal(runGate(root).status, 0);
});

test("a tree that does not ship the gate is never graded, and says so", () => {
  // The consumer shape: tortoise/premise-labs resolve operations/skills while the gate's
  // realpath is agent-infra's, so those trees must not inherit agent-infra's names — and a
  // run with no enforcement must be distinguishable from a clean one.
  const consumer = fs.mkdtempSync(path.join(os.tmpdir(), "skill-vis-consumer-test-"));
  const full = path.join(consumer, "operations", "skills", "alpha", "SKILL.md");
  fs.mkdirSync(path.dirname(full), { recursive: true });
  fs.writeFileSync(full, VALID_SKILL("alpha"));
  const r = runLint(["--repo", consumer], REPO_ROOT);
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.match(r.stdout, /NOT ENFORCED/);
  assert.doesNotMatch(r.stdout, /visibility-baseline/);
  // --emit-baseline must not write a declaration into a tree that does not own one
  assert.equal(runLint(["--repo", consumer, "--emit-baseline"], REPO_ROOT).status, 2);
  assert.equal(fs.existsSync(path.join(consumer, "scripts")), false);
});

// agent-infra#2723 — ONE attributable aggregate through the shared emitter. This
// line is the `ci / unit-test` job's ONLY failure identity on the PR lane
// (`ci.yml`'s `test-command` runs this suite and its sibling), and the hand-rolled
// `label: N passed, M failed` shape it replaces carried NO `❌`/`✅` marker, so a
// failing run parsed to `ids=0 … runner=0` and the merge rail refused the PR blind.
reportVerdict("check-skill-lint.test.mjs", passed, failed);
if (failed > 0) {
  console.error("❌ SOME TESTS FAILED");
  process.exit(1);
}
console.log("✅ ALL TESTS PASSED");
