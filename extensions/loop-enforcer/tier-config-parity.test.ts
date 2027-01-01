/**
 * tier-config-parity.test.ts — drift guard for the runtime review-cycle bounds (#723)
 *
 * The silent-failure mode this guards: `TIER_CONFIG.complex.maxCycles` sat at
 * **20** — 2× the canonical High-tier bound — in runtime code, under a comment
 * claiming to be the proportional-gates mapping. Nothing failed, because the
 * `tier` parameter of `evaluateTermination` is not passed by any production
 * caller yet: a latent bound that would have silently doubled the governance
 * maximum the day a caller started passing `tier: "complex"`.
 *
 * A comment is not a guard, so this suite parses the canonical "Review Cycles"
 * table out of `skills/proportional-gates/SKILL.md` (the table AGENTS.md
 * §Hard Cap names canonical) and fails when the runtime mapping diverges from
 * it — in EITHER column. The risk row is selected by `reviewers`; `maxCycles`
 * must equal that row's Max Cycles. This means editing a tier's reviewer count
 * without re-deriving its cap (or vice versa) is a test failure, not a silent
 * drift.
 *
 * Non-vacuity: the parser is asserted against the known table shape, and
 * `mappingViolations()` is exercised with deliberately mutated inputs so a
 * silently-empty parse or an always-pass check cannot make this suite green.
 * The suite also **pins the tier → risk-row assignment** as a fixture: the
 * pair check alone would accept a coordinated re-point (e.g. `standard` moved
 * to Medium-High, { reviewers: 3, maxCycles: 5 }), and the coordinated-re-point
 * control documents that blind spot rather than pretending it does not exist.
 *
 * #838 extends the same suite to the adversarial-domain bound. Gate/enforcement
 * code has no natural bottom, so "the reviewer returns NO ISSUES FOUND" is an
 * unbounded acceptance criterion there — the budget is a DECLARED threat
 * surface, capped at 2 cycles, acceptance = threat-list coverage + green CI.
 * That cap is stated on eight surfaces; `adversarialBoundViolations()` pins them
 * to one value (an absent anchor is a violation, never a silent pass) and
 * `nonAdversarialCapViolations()` pins the risk rows #838 must NOT touch.
 *
 * The fixer-loop fence itself is pinned by `l1FenceViolations()` as EXACT TEXT
 * (one approved canonical string, present once). The earlier execution harness —
 * run the markdown in bash, parse its stdout — was removed after three review
 * cycles each found a fresh way to forge the observation (see the
 * `CANONICAL_L1_FENCE` docblock). There is no observation channel left to
 * forge, so the class is closed structurally rather than patched a fourth time.
 *
 * WIRING HONESTY: this suite runs in the per-PR `verify` job (VISIBLE, not
 * merge-blocking — the repo's only required check is `pipeline-compliance`)
 * and in the post-merge ci-main.yml `extension-tests` job (the blocking
 * backstop, same split as the other extension suites).
 *
 * #847 extends the same suite to the stall threshold. `STALL_THRESHOLD` in
 * `termination.ts` is a MIRROR of the skills' `stall_threshold` default, so
 * `stallThresholdViolations()` parses every declared default out of the live
 * skill tree and fails on a divergent value, a de-listed surface, or an
 * undeclared one (the #723 rule applies to this constant too). The predicate
 * it configures was made faithful FIRST — pinning 0.8 while the detector
 * reduced to a boolean would have certified decoration.
 *
 * Run: npx tsx extensions/loop-enforcer/tier-config-parity.test.ts
 */

import { readFileSync, readdirSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { ok, equal, deepEqual, throws } from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";

import { evaluateTermination, REVIEW_CYCLE_CAPS, STALL_THRESHOLD, TIER_CONFIG, type CycleData } from "./termination.ts";
import { spawnSync } from "node:child_process";
import { CANONICAL_JOINT_VALIDATOR, CANONICAL_L1_FENCE } from "./review-gate-fixture.ts";
export { CANONICAL_L1_FENCE };
import { decideRound, type RoundInput } from "./review-scale.ts";

const HERE = dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = resolve(HERE, "..", "..");
const SKILL_PATH = join(REPO_ROOT, "skills", "proportional-gates", "SKILL.md");
const INDEX_SRC = readFileSync(join(HERE, "index.ts"), "utf-8");

/** Minimal cycle factory for the behavioural live-cap assertions. */
function cycle(n: number, issues: number, verdict = "NEEDS_FIX", fingerprints?: string[], issuesFixed = 0): CycleData {
  return { cycleNumber: n, issuesFound: issues, issuesFixed, verdict, fingerprints, filesChanged: 0, wallClockMs: 0 };
}

let passed = 0;
let failed = 0;
function test(name: string, fn: () => void) {
  try {
    fn();
    passed++;
    console.log(`  ✅ ${name}`);
  } catch (err: any) {
    failed++;
    console.log(`  ❌ ${name}: ${err.message}`);
  }
}
function section(name: string) {
  console.log(`\n${name}:`);
}

function replaceExact(source: string, from: string, to: string): string {
  const index = source.indexOf(from);
  ok(index !== -1, "missing mutation target: " + from);
  const changed = source.replace(from, () => to);
  ok(changed !== source, "no-op mutation: " + from);
  equal(changed.length, source.length - from.length + to.length, "mutation length");
  equal(changed.slice(0, index), source.slice(0, index), "mutation prefix");
  equal(changed.slice(index, index + to.length), to, "literal replacement");
  equal(changed.slice(index + to.length), source.slice(index + from.length), "mutation suffix");
  return changed;
}

for (const token of ["$'", "$&", "$$"]) {
  test("replaceExact preserves literal " + token, () => {
    equal(replaceExact("left X right X", "X", token), "left " + token + " right X");
  });
}

// ── Parser: canonical table → rows ──────────────────────────────────────────

export interface RiskRow {
  /** Risk label as written in the table (parentheticals stripped). */
  risk: string;
  /** Reviewer count parsed from the Reviewers cell. */
  reviewers: number;
  /** Max Cycles cell; the Low row's em-dash means "0 loop cycles" (the loop never runs) → 0. */
  maxCycles: number;
}

/**
 * Parse the "### Review Cycles" table from the canonical skill markdown.
 * Throws when the section or its rows are missing — a parse that silently
 * yields nothing would make every downstream assertion vacuous.
 */
export function parseReviewCycleTable(markdown: string): RiskRow[] {
  const lines = markdown.split("\n");
  const start = lines.findIndex((l) => /^###\s+Review Cycles\s*$/.test(l.trim()));
  if (start === -1) {
    throw new Error(`${SKILL_PATH}: no "### Review Cycles" heading — the canonical table moved or was renamed`);
  }
  const rows: RiskRow[] = [];
  for (let i = start + 1; i < lines.length; i++) {
    const line = lines[i].trim();
    if (!line.startsWith("|")) {
      if (rows.length > 0) break; // table ended
      continue; // prose between heading and table
    }
    const cells = line.replace(/^\|/, "").replace(/\|$/, "").split("|").map((c) => c.trim());
    if (cells.length < 3) continue;
    if (/^-{2,}$/.test(cells[0].replace(/[:\s]/g, ""))) continue; // separator row
    if (/^risk$/i.test(cells[0])) continue; // header row
    const reviewerMatch = cells[1].match(/^\d+/);
    if (!reviewerMatch) {
      throw new Error(`${SKILL_PATH}: unrecognised Reviewers cell "${cells[1]}" on risk row "${cells[0]}"`);
    }
    const reviewers = Number(reviewerMatch[0]);
    // The Max Cycles cell must be an integer or an explicit skip marker.
    // Coercing anything else to 0 would let a bogus cell parse as "skip" —
    // silent fabrication of exactly the kind this suite exists to catch
    // (cycle-4 review).
    const cell = cells[2];
    let maxCycles: number;
    if (/^\d+$/.test(cell)) {
      maxCycles = Number(cell);
    } else if (/^(\u2014|\u2013|-|n\/a|none|skip)$/i.test(cell)) {
      maxCycles = 0;
    } else {
      throw new Error(`${SKILL_PATH}: unrecognised Max Cycles cell "${cell}" on risk row "${cells[0]}"`);
    }
    rows.push({ risk: cells[0].replace(/\s*\(.*\)\s*$/, ""), reviewers, maxCycles });
  }
  if (rows.length === 0) {
    throw new Error(`${SKILL_PATH}: "### Review Cycles" present but no table row parsed`);
  }
  return rows;
}

/**
 * Extract the top-level argument list of every `fnName(` call in `src`.
 * Comment-aware and paren/bracket/brace-balanced, so a trailing `//`-comment or
 * a nested call inside an argument cannot shorten the argument list. Textual by
 * construction — see the tripwire test's own LIMIT note for what it does and
 * does not prove.
 */
export function extractCallArgs(src: string, fnName: string): string[][] {
  const calls: string[][] = [];
  const re = new RegExp(`\\b${fnName}\\s*\\(`, "g");
  let m: RegExpExecArray | null;
  while ((m = re.exec(src)) !== null) {
    let i = m.index + m[0].length; // first char after '('
    let depth = 1;
    let current = "";
    const args: string[] = [];
    for (; i < src.length && depth > 0; i++) {
      const ch = src[i];
      const next = src[i + 1];
      if (ch === "/" && next === "/") {
        while (i < src.length && src[i] !== "\n") i++;
        continue;
      }
      if (ch === "/" && next === "*") {
        i += 2;
        while (i < src.length && !(src[i] === "*" && src[i + 1] === "/")) i++;
        i++;
        continue;
      }
      if (ch === "(" || ch === "[" || ch === "{") depth++;
      else if (ch === ")" || ch === "]" || ch === "}") {
        depth--;
        if (depth === 0) break;
      } else if (ch === "," && depth === 1) {
        args.push(current.trim());
        current = "";
        continue;
      }
      current += ch;
    }
    args.push(current.trim());
    calls.push(args.length === 1 && args[0] === "" ? [] : args);
    re.lastIndex = i;
  }
  return calls;
}

/** Trailing commas yield a final empty argument — drop them. */
export function normalizeArgs(args: string[]): string[] {
  const out = [...args];
  while (out.length > 0 && out[out.length - 1] === "") out.pop();
  return out;
}

/**
 * The production call must pass exactly ONE argument — the cycle list. No
 * explicit bound and no `tier` (a tier silently overrides the pinned bound).
 * A second argument and a spread (`...([cycleData, 20])`) both fail; a hoisted
 * identifier (`evaluateTermination(d)`) and a trailing comma pass. Rejecting
 * spread is what closes the cycle-4 bypass of a pure argument-count check.
 *
 * LIMIT (stated, not hidden): this is textual. The call site lives inside the
 * `agent_end` hook handler, so driving it needs a fake ExtensionAPI and a
 * manifest on disk — the shape check stands in for that (the module body itself
 * IS executed: `loop-integration.test.ts` and `session-affinity.test.ts` import
 * `./index.js`). A call form the extractor cannot match — optional call
 * `f?.(...)`, an alias calling it, `f.call(...)` — is treated as "no call
 * found" and therefore fails CLOSED (red), not silently green, when it replaces
 * the production call. Only a decoy call left in place alongside one of those
 * forms would evade.
 */
export function liveCallShapeViolations(src: string): string[] {
  const calls = extractCallArgs(src, "evaluateTermination");
  if (calls.length === 0) return ["no evaluateTermination call found in index.ts — update this pin"];
  const violations: string[] = [];
  for (const raw of calls) {
    const args = normalizeArgs(raw);
    if (args.length !== 1) {
      violations.push(
        `live call must pass exactly 1 argument (the cycle list — no bound, no tier); got ${JSON.stringify(args)}`,
      );
      continue;
    }
    if (args[0].includes("...")) {
      violations.push(
        `live call must not spread — a bound can ride in that way; got ${JSON.stringify(args[0])}`,
      );
    }
  }
  return violations;
}

// ── Pure check: declared mapping vs canonical table ─────────────────────────

export interface TierLike {
  maxCycles: number;
  reviewers: number;
}

/**
 * Returns a human-readable violation per divergence; `[]` means the mapping is
 * canonical. Pure so the negative-control tests below can prove it rejects
 * drift rather than merely never firing.
 */
export function mappingViolations(
  caps: Record<string, number>,
  tiers: Record<string, TierLike>,
  table: RiskRow[],
): string[] {
  const violations: string[] = [];
  const byReviewers = new Map<number, RiskRow>();
  for (const row of table) byReviewers.set(row.reviewers, row);

  const check = (label: string, declared: number, reviewers: number) => {
    const row = byReviewers.get(reviewers);
    if (!row) {
      violations.push(`${label}: no canonical risk row with ${reviewers} reviewer(s)`);
      return;
    }
    if (row.maxCycles !== declared) {
      violations.push(
        `${label}: maxCycles ${declared} ≠ canonical ${row.maxCycles} for the ${row.risk} row (${reviewers} reviewers)`,
      );
    }
  };

  check("REVIEW_CYCLE_CAPS.skip", caps.skip, 1);
  check("REVIEW_CYCLE_CAPS.lowMedium", caps.lowMedium, 2);
  check("REVIEW_CYCLE_CAPS.mediumHigh", caps.mediumHigh, 3);
  check("REVIEW_CYCLE_CAPS.high", caps.high, 4);

  for (const [tier, cfg] of Object.entries(tiers)) {
    check(`TIER_CONFIG.${tier}`, cfg.maxCycles, cfg.reviewers);
  }

  // Governance ceiling: no tier may exceed the largest canonical bound (#723's
  // actual defect — complex at 20 against a max of 10). Computed from the
  // CANONICAL TABLE, never from `caps` — deriving it from `caps` would let an
  // unbacked extra key inflate the ceiling the guard trusts.
  const governanceMax = Math.max(...table.map((r) => r.maxCycles));
  for (const [tier, cfg] of Object.entries(tiers)) {
    if (cfg.maxCycles > governanceMax) {
      violations.push(
        `TIER_CONFIG.${tier}.maxCycles ${cfg.maxCycles} exceeds the governance maximum ${governanceMax}`,
      );
    }
  }
  return violations;
}

section("Pre-code dispatch and scope (#5100)");

function skillText(name: string): string {
  return readFileSync(join(REPO_ROOT, "skills", name, "SKILL.md"), "utf-8");
}

// Only delimited instructions, including executable reviewer prompts, are
// snapshots. Review the entire changed contract before accepting its SHA-256.
const gateContracts = {
  "issue-scoping": {
    "phase-flow": "ac99c2d93bf8dfbb282adc1140b17d48b0467e5fc060cf000fab5bccba34ac2f",
    "tier-scaling": "bc4e6cff24da779ddaa79a074b55c0c67f7399906ba9608deee1260718ed6223",
    "pre-code-limits": "d33418faf641f1c14f6e3c8ac088277a7a295ae460604c633b702a43a775410f",
    "problem-dispatch": "16604d37f69b775965c20dd48f52b7b69ab1377a5b41eafd4e6d9d446dbc66c6",
    "diamond-exit": "57d7506b41ef66fbb772d25d28f823dcca624e14819b60e223e2e26ee63cc72f",
    "solution-dispatch": "be5e56bfff9b4dd4da031559437d46b5c8d1bd98df54ceaa5f2fc95e21f47de4",
    "solution-exit": "ea7dbd1914b494e3b05055c77ed0287a5dde02022e57602d5b980bdb9cc2f90d",
    "diamond-advisory": "364a7dbaa97ee8144c687068c75286c0004b6a7dc8cd5352a5f2782529d65ec4",
    "micro-gate": "247325a3fc2e7c13d6b3ef74423b630e91385e700e3e72fad77363e24e89559a",
    "wiring": "ea5f4b336439d956709d340baafd7b4cf767718d11faecc1e0287fe12b4a3380",
    "phase-seven": "e261682a79f70f73a042da31d1f60b6bd6ffd40986806a91123959fac74a5fc7",
  },
  "plan-review": {
    "plan-entry": "407c69740aa67566a617b7eb705e39e837edd74f634c7f74be6ea8a7c2c0be0d",
    "plan-dispatch": "a0915b9af99879e0219f37bab09b1f8ca43026615c016123bf0e3376d65a989e",
    "plan-flow": "bbcc65699d48bbc7d2ddabb200623c41ef69e7f3274b5df2a90fbde18acefce3",
    "plan-repairs": "c5a7073985c2099fc6a59a377ce2a44c77121df6b0a20d2e86a1ba4c8c9ca6e8",
    "plan-verdicts": "a83cae848faca1d9f251826040fd7d7436428061dc1ad253702c52519241dd8c",
    "plan-lenses": "67f534df6d9f96f7692c81af73ad9de9290c15d881a67198196db7aa1ad40e4c",
    "advisory-verdict": "9afa00f8086ee3c3455706f1f4d31a22eb7792c4d1f1a9410c1244a519caf02f",
    "plan-confidence": "23ca1e30bc4fa65a0be38c2080c915f674dc143d96407f203ea21017a39098d0",
    "plan-fixer": "c20f73a48d0077c2bef4020cd35e87a190a866f5c0f8175fbf2323000a5e01f5",
    "plan-loop": "da29a7fce91e1d435d8e7f8251c3f49896e9d7ae42f9e902d758e9d93ecf7e12",
    "final-verification": "a6e4af873e926274fd6196f35651dec6014cb911712a1916b8a3aac9027814bc",
    "plan-exit": "fef69cf02587c3e99c9cf0bf735658f97afc1be3bb3f20b59021415511853f9c",
  },
  "task-workflow-standard": {
    "plan-verify": "43e23ce539a92de5ee351238eeb6b871e2b8d2122a3535eb15045faa9d1a5772",
  },
  "review-discipline": {
    "inventories": "c758b8986ddf0893f85bfd30ff3330716edc5486f7ffabe980566bbd58c5d162",
    "reviewer-output": "3f1e3d60641175bc0ac17fdac03c84af387ef05c8ec1a65500e4c08ddf79c557",
    "dispatch-owners": "e03774146d30d7c3eda2781cf333ffe17944ac57fc744375374d472fe45eb978",
  },
  "proportional-gates": {
    "proportional-dispatch": "6045f696e36f31002919a8ccc0d6851fdb3bc3fc03837bfb22883b268a5fa573",
    "threat-limits": "804f75dca479d5903ebf83706b547efbdd341076b7efde77f46af6abdc8120e4",
  },
  "code-review": {
    "panel-dispatch": "3967b040669f4aeed2a635a6e5c014be8678ed00f90d081c540ac3dc50c906c7",
  },
} as const;
type GateSkill = keyof typeof gateContracts;

function readContracts(name: GateSkill, markdown: string): Map<string, string> {
  const markers = [...markdown.matchAll(/^<!-- contract:([\w-]+):(start|end) -->$/gm)];
  deepEqual(markers.map(m => m[1] + ":" + m[2]),
    Object.keys(gateContracts[name]).flatMap(id => [id + ":start", id + ":end"]),
    name + " contract boundaries");
  const sections = new Map<string, string>();
  for (let i = 0; i < markers.length; i += 2) {
    const start = markers[i];
    const end = markers[i + 1];
    sections.set(start[1], markdown.slice(start.index! + start[0].length + 1, end.index! - 1));
  }
  return sections;
}

function checkContracts(name: GateSkill, markdown: string) {
  const sections = readContracts(name, markdown);
  for (const [id, body] of sections) {
    const digest = createHash("sha256").update(body).digest("hex");
    const expected: Record<string, string> = gateContracts[name];
    equal(digest, expected[id], "contract drift: " + id + " (actual " + digest + ")");
  }
}

// Check additions anywhere, even after the last contract. Keep the explicit
// prohibition on restarting the review budget legal.
const contradictions = [
  /not sent to (?:the )?fixer|do not count as unresolved/i,
  /any one (?:assigned |required )?(?:reviewer|verifier|verdict)/i,
  /a single reviewer (?:may|can) approve the plan/i,
  /reviewer A\b[^.]{0,50}\balways(?:-on| runs| fires)\b/i,
  /(?<!do not )start a new review budget/i,
  /do not require distinct lenses/i,
  /max \d+ additional cycles|no cycle cap of their own/i,
  /re-?checks? (?:do(?:es)? not (?:consume|count)|(?:are|is) (?:free|exempt))/i,
  /blocking fix(?:es)?\b[^.]{0,60}\bwithout (?:a )?(?:fresh )?re-?check/i,
  /\b(?:\d+|twenty) standard cycles?\b|\bstandard (?!3 cycles?\b)(?:\d+|twenty) cycles?\b/i,
  /complex 2\b/i,
];
function checkDirectives(markdown: string) {
  const plain = markdown.replace(/[*_`]/g, "").replace(/\s+/g, " ");
  for (const rule of contradictions) ok(!rule.test(plain), "conflicting directive: " + rule);
}

const skills = Object.keys(gateContracts) as GateSkill[];
for (const name of skills) {
  const markdown = skillText(name);
  test(name + " has exactly the reviewed gate contracts", () => checkContracts(name, markdown));
  test(name + " leaves explanatory prose editable", () => {
    // Even a shortened or removed introduction must never select a contract.
    const start = markdown.indexOf("<!-- contract:");
    const prefix = markdown.slice(0, start);
    const line = prefix.match(/^[A-Z].*$/m)?.[0];
    const intro = line ? replaceExact(prefix, line, "Brief introduction.") : prefix;
    const edited = intro + "\nAnother example.\n" + markdown.slice(start);
    checkContracts(name, edited);
    checkDirectives(edited);
  });
}

for (const name of skills) {
  const markdown = skillText(name);
  test(name + " rejects conflicting instructions outside the contracts", () => {
    checkDirectives(markdown);
    for (const directive of [
      "not sent to fixer", "do NOT count as unresolved", "Any one assigned reviewer",
      "Start a new review budget", "Do not require distinct lenses", "Max 2 additional cycles",
      "no cycle cap of their own", "Complex 2",
      "Allow 20 Standard cycles.", "Allow twenty Standard cycles.", "Standard 20 cycles.",
      "Blocking fixes pass without recheck.", "Every blocking fix passes without recheck.",
      "Rechecks do not consume the pre-code budget.", "Re-checks are exempt from the limit.",
      "A single reviewer may approve the plan.", "Reviewer A always runs above Low.",
    ]) {
      throws(() => checkDirectives(markdown + "\n" + directive), /conflicting directive/);
    }
  });
}

// Diamond, plan and panel prompts share their respective verdict instructions.
// A local override inside any one prompt would bypass the shared rule.
for (const name of ["issue-scoping", "plan-review", "code-review"] as const) {
  test(name + " has no separate per-lens verdict directives", () => {
    const source = skillText(name);
    const localVerdict = /^If no (?:issues|gaps|[^:\n]+ findings):/im;
    ok(!localVerdict.test(source));
    for (const override of ["If no gaps: PASS", "If no issues: PASS", "If no confidentiality findings: PASS"]) {
      ok(localVerdict.test(source + "\n" + override));
    }
  });
}

const confidenceRule = "Dispatch an isolated confidence scorer for each finding. Flag scores below 50 as " +
  "`[LOW-CONFIDENCE]`. Resolve disputed findings against source evidence. Keep every verified blocker " +
  "in the fixer loop and convergence accounting regardless of confidence score, including missing families, " +
  "unchecked behavior, incorrect executable instructions and wrong public contracts.";

test("Phase 7 and standalone Phase 2 use the same evidence-based confidence disposition", () => {
  for (const [name, id] of [["issue-scoping", "phase-seven"], ["plan-review", "plan-confidence"]] as const) {
    const markdown = skillText(name);
    equal(markdown.split(confidenceRule).length, 2, name);
    ok(readContracts(name, markdown).get(id)!.split("\n").includes(confidenceRule), name);
  }
});

test("Tier Scaling defaults to one verifier per active gate, independent of panel size", () => {
  const scoping = readContracts("issue-scoping", skillText("issue-scoping"));
  const rows = scoping.get("tier-scaling")!.split("\n").filter(line => /^\| (\*\*(problem|solution)-verify|Review Gates)/.test(line));
  deepEqual(rows.map(row => row.split("|").slice(1, -1).map(cell => cell.trim())), [
    ["**problem-verify**", "Skip", "✅ (1 verifier)", "✅ (1 verifier)"],
    ["**solution-verify** / **full-diamond-verify**", "✅ (1 verifier, all phases)", "✅ (1 verifier)", "✅ (1 verifier)"],
    ["Review Gates", "Skip", "✅ (1 verifier)", "✅ (1 verifier)"],
  ]);
  ok(scoping.get("pre-code-limits")!.includes(
    `Micro 1 pass, Standard ${TIER_CONFIG.standard.maxCycles} cycles, Complex ${TIER_CONFIG.complex.maxCycles} cycles, declared threats 2 cycles`));
});

// Parse the table independently of its enclosing snapshot. Reject extra rows,
// duplicate tiers and extra columns as well as omitted or reassigned lenses.
function checkPlanLenses(markdown: string) {
  const section = readContracts("plan-review", markdown).get("plan-dispatch")!;
  const header = "| Risk tier | Required review lenses |";
  equal(markdown.split(header).length, 2, "expected one required lens table");
  const lines = section.split("\n").filter(line => line.startsWith("|"));
  equal(lines[0], header);
  ok(/^\|\s*-{3,}\s*\|\s*-{3,}\s*\|$/.test(lines[1]));
  const rows = lines.slice(2).map(line => {
    const cells = line.split("|").map(cell => cell.trim());
    equal(cells.length, 4);
    equal(cells[3], "");
    return [cells[1].replace(/ \([^()]+\)$/, ""), cells[2]];
  });
  deepEqual(rows, [
    ["**Micro**", "not applicable — `plan-review` does not run for Micro (see When to Use)"],
    ["**Low-Medium**", "**#1 Structural & Efficiency**, **#2 Integration**"],
    ["**Medium-High**", "#1–#2 + **#3 UX Coherence**"],
    ["**High**", "#1–#3 + **#4 Failure Mode Auditor**"],
  ], "required plan lenses");
}

const planReview = skillText("plan-review");
test("plan-review keeps the exact lenses for each risk tier", () => checkPlanLenses(planReview));
test("R3: the lens parser itself rejects High without #4", () => {
  const changed = replaceExact(planReview, " + **#4 Failure Mode Auditor**", "");
  throws(() => checkPlanLenses(changed), /required plan lenses/);
});

// Mutate the live contract in its file, then rerun the same check. A stale
// mutation target or a failure attributed to a different section fails the test.
function rejectChanges(name: GateSkill, id: string, mutations: [string, string][]) {
  const source = skillText(name);
  const body = readContracts(name, source).get(id)!;
  for (const [from, to] of mutations) {
    test(`rejects ${id} drift: ${from} → ${to}`, () => {
      const changed = replaceExact(body, from, to);
      const mutated = replaceExact(source, body, changed);
      throws(() => checkContracts(name, mutated), new RegExp("contract drift: " + id + " "));
    });
  }
}

rejectChanges("issue-scoping", "phase-flow", [["1 verifier checks all 4 phases", "2 verifiers check all 4 phases"]]);
rejectChanges("issue-scoping", "tier-scaling", [
  ["Skip | ✅ (1 verifier) | ✅ (1 verifier)", "Skip | ✅ (1 verifier) | ✅ (2 verifiers)"],
  ["every assigned verdict", "any one verdict"],
  ["assign distinct lenses", "do not assign distinct lenses"],
  ["Grade structural and contract gaps P0/P1", "Grade structural and contract gaps P3"],
  ["If no issues remain, return `NO ISSUES FOUND`", "If no issues remain, return `PASS`"],
]);
rejectChanges("issue-scoping", "pre-code-limits", [
  ["Before Phase 2.5", "After Phase 2.5"],
  ["blocks dispatch", "allows dispatch"],
  ["count rounds already spent", "start a fresh budget"],
  ["Never silently drop a class", "Drop any unresolved class"],
  ["Standard 3 cycles", "Standard 20 cycles"],
  ["cycle 1", "cycle 0"],
  ["every fresh recheck once", "no fresh rechecks"],
  ["escalate any unresolved blocker or missing clean verdict", "pass anyway"],
  ["Never pass", "Pass"],
  ["or start a new budget", "but start a new budget"],
]);
rejectChanges("issue-scoping", "problem-dispatch", [["Flag as P1", "Flag as P3"]]);
rejectChanges("issue-scoping", "solution-dispatch", [["Flag as P0", "Flag as P3"]]);
rejectChanges("issue-scoping", "diamond-exit", [
  ["A missing verdict never passes", "A missing verdict passes"],
  ["An unverified fix or unresolved dispute blocks", "An unverified fix or unresolved dispute permits"],
]);
rejectChanges("issue-scoping", "diamond-advisory", [
  ["Re-dispatch once", "Re-dispatch indefinitely"],
  ["never fails the gate", "always fails the gate"],
]);
rejectChanges("issue-scoping", "micro-gate", [
  ["no retry loop", "unlimited retries"],
  ["P0=structural", "P3=structural"],
]);
rejectChanges("issue-scoping", "phase-seven", [
  ["Every assigned reviewer", "Any one assigned reviewer"],
  ["Every blocking fix received a fresh recheck within the budget", "Blocking fixes pass without recheck"],
  ["Apply §Pre-code limits", "Allow 20 Standard cycles"],
  ["**Epic Alignment**", "**Optional alignment**"],
]);
for (const [name, id] of [["issue-scoping", "phase-seven"], ["plan-review", "plan-confidence"]] as const) {
  rejectChanges(name, id, [
    ["Resolve disputed findings against source evidence", "Resolve disputed findings by score alone"],
    ["regardless of confidence score", "only for scores of 50 or higher"],
    ["including missing families, unchecked behavior", "excluding missing families and unchecked behavior"],
    ["and convergence accounting", "but exclude them from convergence accounting"],
    ["Flag scores below 50", "Scores < 50 are not sent to fixer and do NOT count as unresolved. Flag them"],
  ]);
}
rejectChanges("plan-review", "plan-entry", [["this skill is NOT dispatched", "this skill is also dispatched"]]);
rejectChanges("plan-review", "plan-flow", [["Final Verification (fresh context)", "Final Verification (optional)"]]);
rejectChanges("plan-review", "plan-dispatch", [
  ["all required lenses", "any one lens"],
  ["assign distinct lenses", "do not assign distinct lenses"],
  ["always in Phase 5", "never in Phase 5"],
]);
rejectChanges("plan-review", "plan-verdicts", [
  ["each verifier", "any one verifier"],
  ["it verifies the claim itself", "it accepts the claim without checking"],
  ["A missing response blocks", "A missing response passes"],
  ["covered illustrative", "uncovered illustrative"],
  ["still block", "are [P3] notes"],
  ["return `NO ISSUES FOUND` verbatim", "return `PASS`"],
]);
rejectChanges("plan-review", "plan-lenses", [["severity: P0|P1|P2", "severity: P3"]]);
rejectChanges("plan-review", "plan-fixer", [["it is an unresolved flag", "it is resolved"]]);
rejectChanges("plan-review", "advisory-verdict", [
  ["Retry the format once", "Retry the format indefinitely"],
  ["Match the full token", "Match any prefix"],
]);
rejectChanges("plan-review", "plan-loop", [
  ["Reserve the last available round for Phase 5", "Give Phase 5 two extra rounds"],
  ["All required reviewers for lenses #1–#4", "Any one reviewer"],
  ["Every blocking fix has a fresh recheck", "Rechecks are optional"],
  ["cycle 1", "cycle 0"],
  ["Escalate unresolved", "Pass unresolved"],
]);
rejectChanges("plan-review", "final-verification", [
  ["the same budget as Phase 4", "a fresh budget after Phase 4"],
  ["never count as clean", "count as clean"],
  ["No additional recovery rounds", "Allow extra recovery rounds"],
]);
rejectChanges("plan-review", "plan-exit", [["Do not start a new review budget", "Start a new review budget"]]);
rejectChanges("task-workflow-standard", "plan-verify", [
  ["replaces the separate", "runs alongside the separate"],
  ["Increment `<n>` for each", "Do not increment `<n>` for any"],
  ["Require distinct lenses", "Do not require distinct lenses"],
  ["all assigned verdicts", "any one verdict"],
  ["run the check", "optionally run the check"],
  ["with a negative control", "without a negative control"],
  ["never resets", "resets"],
  ["including the first round", "excluding the first round"],
  ["Escalate unresolved", "Pass unresolved"],
]);
rejectChanges("review-discipline", "inventories", [
  ["programmatic discovery", "manual list"],
  ["Missing families, unchecked behavior, ", ""],
  ["when the check covers", "even if the check misses"],
  ["examples cannot prove", "examples can prove"],
  ["on the actual population", "on examples alone"],
  ["blocks even if named", "passes if named"],
]);
rejectChanges("review-discipline", "reviewer-output", [
  ["non-blocking note", "blocking finding"],
  ["are NOT annotations", "are annotations"],
]);
rejectChanges("review-discipline", "dispatch-owners", [["Require distinct lenses", "Do not require distinct lenses"]]);
rejectChanges("proportional-gates", "proportional-dispatch", [
  ["first pass as cycle 1", "first pass as cycle 0"],
  ["needs distinct lenses", "does not need distinct lenses"],
  ["without requiring one dispatch per question", "requiring one dispatch per question"],
]);
rejectChanges("proportional-gates", "threat-limits", [
  ["Plan review retains its two-cycle cap", "Plan review retains its twenty-cycle cap"],
]);
rejectChanges("code-review", "panel-dispatch", [
  ["Require distinct lenses", "Do not require distinct lenses"],
  ["`NO ISSUES FOUND`", "`PASS`"],
  ["**A — Guidance & History**", "**A — Guidance & History** (always above Low)"],
  ["**E — Infrastructure**", "**E — Infrastructure** (skip at Low)"],
]);

// ── Adversarial-domain bound (#838) ─────────────────────────────────────────

/**
 * Surfaces that must all declare the SAME adversarial-domain cycle bound.
 *
 * #838: on gate/enforcement code there is no natural bottom, so "the reviewer
 * returns NO ISSUES FOUND" is an unbounded acceptance criterion and a
 * count-cap is indistinguishable from failure. The bound is instead a
 * DECLARED threat surface — capped at 2 cycles, acceptance = every declared
 * threat class covered by a test + green CI, residuals filed not chased.
 *
 * The cap is stated on several surfaces (protocol of record, canonical table,
 * each consuming skill), so drift BETWEEN them is the failure pinned here —
 * the same class #723 caught for the runtime tiers. The anchor is
 * machine-readable (`adversarial-bound: cap=N`) rather than prose because the
 * surrounding text legitimately names the general 10-cycle cap.
 */
export const ADVERSARIAL_CAP = 2;
export const ADVERSARIAL_SURFACES = [
  "AGENTS.md",
  "templates/AGENTS.base.md",
  "skills/proportional-gates/SKILL.md",
  "skills/code-review/SKILL.md",
  "skills/code-review/references/fixer-loop.md",
  "skills/plan-review/SKILL.md",
  "skills/issue-scoping/SKILL.md",
  "skills/task-workflow-standard/SKILL.md",
] as const;

/**
 * The declared subject set — the eight surfaces the plan doc (§2.1) says carry
 * the adversarial bound. Deliberately duplicated from `ADVERSARIAL_SURFACES`
 * (same pattern as `CANONICAL_NON_ADVERSARIAL`): the map actually checked is
 * derived from `ADVERSARIAL_SURFACES`, so if a surface silently drops out of
 * *that* list the positive test stays green with one fewer subject and the
 * de-listed surface may drift to any cap (#894, class 9). Set-equality between
 * the two is the guard.
 */
export const DECLARED_ADVERSARIAL_SURFACES: readonly string[] = [
  "AGENTS.md",
  "templates/AGENTS.base.md",
  "skills/proportional-gates/SKILL.md",
  "skills/code-review/SKILL.md",
  "skills/code-review/references/fixer-loop.md",
  "skills/plan-review/SKILL.md",
  "skills/issue-scoping/SKILL.md",
  "skills/task-workflow-standard/SKILL.md",
];

/**
 * Set-equality violations between the checked surface set and the declared
 * one; `[]` means they agree exactly. Pure, so the negative controls below can
 * prove a shrunken set goes red rather than merely never firing.
 */
export function subjectSetViolations(
  checked: readonly string[],
  declared: readonly string[],
): string[] {
  const violations: string[] = [];
  const checkedSet = new Set(checked);
  const declaredSet = new Set(declared);
  for (const p of declaredSet) {
    if (!checkedSet.has(p)) violations.push(`declared adversarial surface "${p}" is not checked`);
  }
  for (const p of checkedSet) {
    if (!declaredSet.has(p)) violations.push(`checked adversarial surface "${p}" is not declared`);
  }
  return violations;
}

const ADVERSARIAL_ANCHOR_RE = /adversarial-bound: cap=(\d+)/g;

/** Cap values declared by anchors in `src`, in file order. */
export function declaredAdversarialCaps(src: string): number[] {
  const out: number[] = [];
  for (const m of src.matchAll(ADVERSARIAL_ANCHOR_RE)) out.push(Number(m[1]));
  return out;
}

/**
 * A violation per unanchored / divergent surface; `[]` means every surface
 * declares the same adversarial cap. Pure, so the negative controls below can
 * prove it rejects drift rather than merely never firing. Exactly ONE anchor
 * per surface is required: a missing anchor is what a naive grep reads as
 * clean, and it must be a violation, never a silent pass.
 */
export function adversarialBoundViolations(sources: Record<string, string>): string[] {
  const violations: string[] = [];
  // Fail closed on an empty subject set: iterating an empty map would return
  // `[]` — a vacuous pass that reads exactly like "every surface agrees"
  // (#894, class 9). An absent subject is a violation, never a silent pass.
  if (Object.keys(sources).length === 0) {
    return ["no adversarial surfaces checked — an empty source set cannot satisfy the pin"];
  }
  const declared = new Map<string, number>();
  for (const [path, src] of Object.entries(sources)) {
    const caps = declaredAdversarialCaps(src);
    if (caps.length !== 1) {
      violations.push(
        `${path}: expected exactly 1 \`adversarial-bound: cap=N\` anchor, found ${caps.length}`,
      );
      continue;
    }
    if (caps[0] !== ADVERSARIAL_CAP) {
      violations.push(`${path}: adversarial cap ${caps[0]} ≠ ${ADVERSARIAL_CAP}`);
    }
    declared.set(path, caps[0]);
  }
  if (new Set(declared.values()).size > 1) {
    violations.push(
      `adversarial cap differs across surfaces: ${[...declared.entries()].map(([p, c]) => `${p}=${c}`).join(", ")}`,
    );
  }
  return violations;
}

/**
 * The canonical NON-adversarial bounds a change may not silently move.
 * Deliberately duplicated from the table assertions above: this is the
 * "silent re-cap" threat class's own test, and it also fails closed when a
 * risk row disappears rather than treating the absence as "no divergence".
 */
export const CANONICAL_NON_ADVERSARIAL: ReadonlyArray<[string, number]> = [
  ["Low", 0],
  ["Low-Medium", 3],
  ["Medium-High", 5],
  ["High", 10],
];

/** Violations of the non-adversarial caps; `[]` means untouched. Pure. */
export function nonAdversarialCapViolations(table: RiskRow[]): string[] {
  const violations: string[] = [];
  for (const [risk, cap] of CANONICAL_NON_ADVERSARIAL) {
    const row = table.find((r) => r.risk === risk);
    if (!row) {
      violations.push(`canonical table lost the "${risk}" risk row`);
      continue;
    }
    if (row.maxCycles !== cap) {
      violations.push(
        `${risk} row cap ${row.maxCycles} ≠ ${cap} — the adversarial bound must not re-cap non-adversarial work`,
      );
    }
  }
  return violations;
}

/** The `### L1` heading the approved block must be the only instance of. */
const L1_HEADING = "### L1 — Exit conditions";

/** Identifier characters — a word char before `BOUND=` means the token is part of a longer identifier. */
const WORD_CHARS = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_";

/** Count occurrences of `token` not preceded by an identifier character. */
function countBareToken(text: string, token: string): number {
  let count = 0;
  let idx = text.indexOf(token);
  while (idx !== -1) {
    const prev = idx > 0 ? text[idx - 1] : "\n";
    if (!WORD_CHARS.includes(prev)) count++;
    idx = text.indexOf(token, idx + 1);
  }
  return count;
}

/**
 * The approved L1 block: its heading, its fences, and the fence body verbatim.
 * Anchoring on the heading too (still pure string concatenation — no parsing) is
 * what keeps `CANONICAL_L1_FENCE` pinned to the `### L1` section: the fence body
 * moved anywhere else stops matching.
 */
export const CANONICAL_L1_BLOCK =
  "### L1 — Exit conditions\n```bash\n" + CANONICAL_L1_FENCE + "\n```";

/**
 * The one approved pre-loop guard-variable setup line, byte-for-byte. The
 * adversarial branch is `[ "${ADVERSARIAL_BOUND:-0}" = "1" ]`, so this line is
 * what makes it reachable at all.
 */
export const ADVERSARIAL_GUARD_SETUP = "ADVERSARIAL_BOUND=${ADVERSARIAL_BOUND:-0}";

/** Count bare `BOUND=<...>` assignments in `text` (identifier-prefixed forms like `ADVERSARIAL_BOUND=` do not count). */
function countBoundAssignments(text: string): number {
  return countBareToken(text, "BOUND=");
}

/**
 * Violations of the exact-text L1 pin; `[]` means the doc carries the approved
 * L1 block verbatim, exactly once, carries exactly one `### L1` heading, and
 * nothing else in the doc assigns `BOUND`.
 *
 * Three structural conditions, all properties of the text itself — no execution
 * and no parsed observation to forge:
 *
 *   1. `CANONICAL_L1_BLOCK` occurs exactly once. A commented-out variant, a
 *      `CLASS_BOUND=10` → `100` substitution, or a rewritten branch all fail here.
 *   2. The `### L1` heading occurs exactly once — a second L1-shaped section a
 *      fixer could copy instead (the cycle-3 decoy, however its body is spelt)
 *      fails here.
 *   3. No `BOUND=` assignment survives OUTSIDE the approved block. The two
 *      checks are symmetric, so no selector/aggregator asymmetry remains.
 *
 * LIMIT (stated, not hidden): this binds the ONE approved block, its heading,
 * and other `BOUND=` assignments. It does not prove an executing agent ran this
 * text, and it does not scan arbitrary extra prose for a bound computed under
 * some other spelling/variable. Those are documentation-completeness concerns;
 * the class this guard exists to close is pin VACUITY — a pin that observes a
 * forgery.
 */
export function l1FenceViolations(md: string): string[] {
  const violations: string[] = [];
  if (md.split(CANONICAL_JOINT_VALIDATOR).length !== 2 || countBareToken(md, "JOINT_VALIDATOR=") !== 1) {
    violations.push("fixer-loop: the shared joint proof validator must appear exactly once, byte-for-byte");
  }
  const occurrences = md.split(CANONICAL_L1_BLOCK).length - 1;
  if (occurrences !== 1) {
    violations.push(
      `fixer-loop: the approved L1 block must appear exactly once, byte-for-byte; found ${occurrences}`,
    );
  }
  const headings = md.split(L1_HEADING).length - 1;
  if (headings !== 1) {
    violations.push(`fixer-loop: expected exactly one \`${L1_HEADING}\` heading, found ${headings}`);
  }
  const outside = md.split(CANONICAL_L1_BLOCK).join("");
  const stray = countBoundAssignments(outside);
  if (stray > 0) {
    violations.push(
      `fixer-loop: ${stray} \`BOUND=\` assignment(s) outside the approved L1 block — a decoy the fixer could copy instead`,
    );
  }
  return violations;
}

/**
 * Reachability of the adversarial branch: the guard variable must be defined by
 * exactly the approved setup line and never touched anywhere else.
 *
 * This restores the layer the deleted execution harness's
 * `adversarialBoundAssignments()` provided — the cycle-3 guard-neutering finding —
 * as EXACT TEXT instead of a scan over extracted fenced blocks. A pre-loop
 * `ADVERSARIAL_BOUND=0` left the canonical L1 fence byte-identical, so the
 * suite stayed 39/0 green while the doc executed the general 10-cycle cap
 * (cycle-1 review). `export ADVERSARIAL_BOUND=0`, `unset ADVERSARIAL_BOUND`,
 * `printf -v ADVERSARIAL_BOUND '%d' 0`, … all leave the branch unreachable and
 * are caught here.
 */
export function adversarialReachabilityViolations(md: string): string[] {
  const violations: string[] = [];
  const setup = md.split(ADVERSARIAL_GUARD_SETUP).length - 1;
  if (setup !== 1) {
    violations.push(
      `fixer-loop: the approved guard setup \`${ADVERSARIAL_GUARD_SETUP}\` must appear exactly once; found ${setup}`,
    );
  }
  const remainder = md.split(CANONICAL_L1_BLOCK).join("").split(ADVERSARIAL_GUARD_SETUP).join("");
  const extra = countBareToken(remainder, "ADVERSARIAL_BOUND");
  if (extra > 0) {
    violations.push(
      `fixer-loop: ${extra} extra \`ADVERSARIAL_BOUND\` reference(s) outside the approved block and setup line — the guard can be neutered`,
    );
  }
  return violations;
}

/**
 * Self-consistency of the approved constant with the declared cap. Separate from
 * `l1FenceViolations` so the constant's own linkage to `ADVERSARIAL_CAP` (and
 * the `adversarial-capped` exit) is asserted directly: moving the cap without
 * moving the fence fails here even before the doc is read.
 */
export function canonicalFenceSelfViolations(fence: string = CANONICAL_L1_FENCE): string[] {
  const violations: string[] = [];
  if (!fence.includes(`then BOUND=${ADVERSARIAL_CAP}; fi`)) {
    violations.push(
      `the approved L1 fence does not set the adversarial branch to the declared cap ${ADVERSARIAL_CAP}`,
    );
  }
  // #1537 — the ceiling is the CHANGE's own, so the general default is no longer one
  // number: the fence must carry all four class rows, and `high` must still be the
  // canonical 10 (the row that `AGENTS.md` §Hard Cap quotes as the ``10-cycle cap``).
  if (!fence.includes('EXIT_REASON="adversarial-capped"')) {
    violations.push("the approved L1 fence no longer records the bounded exit as `adversarial-capped`");
  }
  return violations;
}

/**
 * #1537 — the fence's CLASS_BOUND values are a SHELL TWIN of `REVIEW_CYCLE_CAPS`, so they
 * must equal the canonical table row for row. Without this, the proportional ceiling
 * could be re-tuned in the executable form alone and every other pin would stay green:
 * the table, `REVIEW_CYCLE_CAPS` and `TIER_CONFIG` would agree with each other about a
 * bound no loop actually applies. Parsed as `CLASS_BOUND=<n>` inside the pinned block
 * only — the anchors are exact text, so there is no regex to forge.
 */
export const FENCE_CLASS_ROWS: ReadonlyArray<readonly [string, number]> = [
  ["low)         CLASS_BOUND=", REVIEW_CYCLE_CAPS.skip],
  ["low-medium)  CLASS_BOUND=", REVIEW_CYCLE_CAPS.lowMedium],
  ["medium-high) CLASS_BOUND=", REVIEW_CYCLE_CAPS.mediumHigh],
  ["high)        CLASS_BOUND=", REVIEW_CYCLE_CAPS.high],
];

export function classBoundViolations(fence: string = CANONICAL_L1_FENCE, doc?: string): string[] {
  const violations: string[] = [];
  // #1537 — the rows were MOVED out of the byte-pinned L1 fence into the pre-loop setup, so a
  // pre-loop landing and an aborted allowlist can still record the cap that applied. The pin
  // follows them: it checks the DOC (or the block passed in), which is where they now live.
  const haystack = doc ?? fence;
  for (const [anchor, cap] of FENCE_CLASS_ROWS) {
    const wanted = `${anchor}${cap} ;;`;
    if (!haystack.includes(wanted)) {
      violations.push(`the shell twin does not carry \`${wanted}\` (canonical row ${anchor.split(")")[0]}))`);
    }
  }
  return violations;
}

// ── Fixtures ────────────────────────────────────────────────────────────────

const MARKDOWN = readFileSync(SKILL_PATH, "utf-8");
const TABLE = parseReviewCycleTable(MARKDOWN);
const TIERS: Record<string, TierLike> = TIER_CONFIG;
const CAPS: Record<string, number> = REVIEW_CYCLE_CAPS;

// ── The canonical table itself ──────────────────────────────────────────────

section("Canonical table parse (skills/proportional-gates/SKILL.md)");

test("Review Cycles table parses to the four proportional rows", () => {
  deepEqual(
    TABLE.map((r) => [r.risk, r.reviewers, r.maxCycles]),
    [
      ["Low", 1, 0],
      ["Low-Medium", 2, 3],
      ["Medium-High", 3, 5],
      ["High", 4, 10],
    ],
  );
});

test("High-tier canonical bound is 10 (post-#705)", () => {
  equal(TABLE.find((r) => r.risk === "High")?.maxCycles, 10);
});

// Only run the reviewed, builtins-only fence. Check its bytes before execution
// so an unrelated Markdown edit cannot introduce shell side effects into CI.
const codeReview = skillText("code-review");
function panelScript(): string {
  const fences = [...codeReview.matchAll(/^\*\*Dispatch logic\*\*[^`]*^```bash\n(.*?)^```$/gms)];
  equal(fences.length, 1, "expected one Bash panel selection fence");
  const script = fences[0][1];
  equal(countBareToken(replaceExact(codeReview, script, ""), "PANEL_MAX="), 0);
  equal(createHash("sha256").update(script).digest("hex"),
    "ea2baba2ff44d06105b3dd04a42b134bde5d01d7bb0457a02d2b6a0a94f5b22f",
    "review the panel fence for side effects before updating its digest");
  return script;
}

const surfaceFlags = ["ARCH_TOUCHED", "DATA_TOUCHED", "UI_TOUCHED", "CONFIG_TOUCHED", "INFRA_RISK"];

function panelDispatch(script: string, risk: string | undefined, mask: number): string {
  // Read the final variables directly, independently of the diagnostic echoes.
  const probe = 'printf "%s\\n%s" "$PANEL_MAX" "$AGENTS"';
  const env: NodeJS.ProcessEnv = { PATH: "/dev/null", RISK_CLASS: risk };
  surfaceFlags.forEach((flag, index) => {
    if (mask & (1 << index)) env[flag] = "true";
  });
  return execFileSync("/bin/bash", ["--noprofile", "--norc", "-ec", `{\n${script}} >/dev/null\n${probe}`], {
    cwd: "/", env, encoding: "utf8", timeout: 2000,
  });
}

function checkPanel(script: string, risk: string | undefined, mask: number) {
  const cap = TABLE.find(row => row.risk.toLowerCase() === risk)?.reviewers
    ?? TABLE.find(row => row.risk === "High")!.reviewers;
  const b = "Reviewer B (Correctness & Security)";
  const c = "Reviewer C (Architecture & Data)";
  const a = "Reviewer A (Guidance & History)";
  const d = "Reviewer D (Surface & Config)";
  const architecture = mask & 0b00011;
  const surface = mask & 0b01100;
  const eligible = architecture ? (surface ? [b, c, a, d] : [b, c, a]) : (surface ? [b, d, a] : [b, a]);
  const expected = eligible.slice(0, cap);
  if (mask & 0b10000) expected.push("Reviewer E (Infrastructure — depth: true)");
  equal(panelDispatch(script, risk, mask), `${cap}\n${expected.join(", ")}`,
    `panel mismatch for ${risk ?? "unset"} mask ${mask}`);
}

const panelRisks = ["low", "low-medium", "medium-high", "high", undefined, "unknown"];
for (const risk of panelRisks) {
  test(`code-review panel cap and order for ${risk ?? "unset"} across 32 flag combinations`, () => {
    const script = panelScript();
    for (let mask = 0; mask < 32; mask++) checkPanel(script, risk, mask);
  });
}

// Mutate only after panelScript has authenticated the original fence. The
// assertions must detect the wrong dispatch even without the digest check.
for (const [name, risks, from, to] of [
  ["High cap", ["high"], "PANEL_MAX=4", "PANEL_MAX=1"],
  ["fallback cap", [undefined, "unknown"], "\n    PANEL_MAX=4", "\n    PANEL_MAX=1"],
  ["truncation loop", panelRisks.slice(1), "i < PANEL_MAX", "i < 1"],
] as const) {
  for (const risk of risks) {
    test(`rejects reduced panel — ${name}, ${risk ?? "unset"}`, () => {
      const script = panelScript();
      const changed = replaceExact(script, from, to);
      throws(() => checkPanel(changed, risk, 31), /panel mismatch/);
    });
  }
}

// ── Adversarial-domain bound (#838) ─────────────────────────────────────────

section("Adversarial-domain bound parity (#838)");

const ADVERSARIAL_SOURCES: Record<string, string> = Object.fromEntries(
  ADVERSARIAL_SURFACES.map((p) => [p, readFileSync(join(REPO_ROOT, p), "utf-8")]),
);

function violationsOf(sources: Record<string, string>): string {
  return adversarialBoundViolations(sources).join(" | ");
}

test("every adversarial surface declares exactly one cap anchor, and all agree at 2", () => {
  deepEqual(
    adversarialBoundViolations(ADVERSARIAL_SOURCES),
    [],
    `adversarial bound drifted: ${violationsOf(ADVERSARIAL_SOURCES)}`,
  );
});

test("the checked subject set is exactly the declared eight (#894 class 9)", () => {
  // Pin both forms: the literal set-equality the reviewer prescribed, and the
  // pure predicate the negative controls exercise.
  deepEqual(
    [...ADVERSARIAL_SURFACES].sort(),
    [...DECLARED_ADVERSARIAL_SURFACES].sort(),
    "ADVERSARIAL_SURFACES drifted from the declared eight — a surface was silently added or dropped",
  );
  deepEqual(
    subjectSetViolations(ADVERSARIAL_SURFACES, DECLARED_ADVERSARIAL_SURFACES),
    [],
    `subject set drifted: ${subjectSetViolations(ADVERSARIAL_SURFACES, DECLARED_ADVERSARIAL_SURFACES).join(" | ")}`,
  );
});

test("rejects a shrunk subject set — de-listing a surface no longer passes vacuously (#894)", () => {
  const dropped = "skills/plan-review/SKILL.md";
  const shrunken = ADVERSARIAL_SURFACES.filter((p) => p !== dropped);
  // Document the residual hole this pin exists to close: the shrunk map alone
  // still satisfies the anchor parity check (all remaining anchors agree at 2).
  const shrunkenSources = Object.fromEntries(
    shrunken.map((p) => [p, readFileSync(join(REPO_ROOT, p), "utf-8")]),
  );
  deepEqual(
    adversarialBoundViolations(shrunkenSources),
    [],
    "expected the shrunk map alone to look clean — that vacuity is what the subject-set pin must catch",
  );
  const v = subjectSetViolations(shrunken, DECLARED_ADVERSARIAL_SURFACES);
  ok(
    v.some((s) => s.includes(dropped) && s.includes("is not checked")),
    `expected a de-listed-surface violation for ${dropped}, got: ${v.join(" | ")}`,
  );
});

test("rejects an empty source set — adversarialBoundViolations({}) fails closed (#894)", () => {
  const v = adversarialBoundViolations({});
  ok(v.length > 0, "an empty subject set must be a violation, not a vacuous []");
  ok(
    v.some((s) => s.includes("empty source set")),
    `expected an empty-source-set violation, got: ${v.join(" | ")}`,
  );
});

test("#838 does not re-cap non-adversarial work (3 / 5 / 10 intact)", () => {
  deepEqual(
    nonAdversarialCapViolations(TABLE),
    [],
    `non-adversarial caps moved: ${nonAdversarialCapViolations(TABLE).join(" | ")}`,
  );
});

const FIXER_LOOP_PATH = "skills/code-review/references/fixer-loop.md";
const FENCE_SRC = ADVERSARIAL_SOURCES[FIXER_LOOP_PATH];

/** The adversarial branch's exact text inside the approved L1 fence (#838, #1537). */
const ADVERSARIAL_BRANCH =
  'if [ "${ADVERSARIAL_BOUND:-0}" = "1" ] && [ "$BOUND" -gt 2 ]; then BOUND=2; fi';

/** The High row's exact text — the general 10-cycle default `AGENTS.md` §Hard Cap quotes. */
const HIGH_ROW = "high)        CLASS_BOUND=10 ;;";

/** The pre-loop case head, where the class rows now live. */
const CASE_HEAD = 'case "${RISK_CLASS:-}" in';

test("the fence's CLASS_BOUND rows equal the canonical table, row for row (#1537)", () => {
  deepEqual(
    classBoundViolations(CANONICAL_L1_FENCE, FENCE_SRC),
    [],
    `the shell twin drifted from REVIEW_CYCLE_CAPS: ${classBoundViolations(CANONICAL_L1_FENCE, FENCE_SRC).join(" | ")}`,
  );
});

test("the approved L1 fence is present verbatim, exactly once", () => {
  deepEqual(l1FenceViolations(FENCE_SRC), [], `L1 fence drifted: ${l1FenceViolations(FENCE_SRC).join(" | ")}`);
});

test("the code reviewer scopes the cycle-three exception to a structured approach check", () => {
  const discipline = readFileSync(join(REPO_ROOT, "skills/review-discipline/SKILL.md"), "utf8");
  const scoped = (text: string) => {
    const row = text.split("\n").find(line => line.startsWith("| **code**")) ?? "";
    return row.includes("whether another architecture would be nicer (cycles 1–2)") &&
      row.includes("At `cycle >= 3` with blockers") && row.includes("`APPROACH_CHECK`") &&
      text.includes("APPROACH_CHECK: sound") && text.includes("APPROACH_CHECK: whack-a-mole-reframe");
  };
  ok(scoped(discipline));
  ok(!scoped(replaceExact(discipline, "At `cycle >= 3` with blockers", "")));
});

// Execute only the trusted L1 test constant. The independent byte pin above
// still rejects any change to the Markdown fence, including decoy blocks.
test("the approved L1 gate agrees with decideRound before and after three repairs", () => {
  const script = [
    "set -eu", "shopt -s nocasematch", "gh() { echo OPEN; }",
    "JOINT_FIELDS=(APPROACH_CYCLE APPROACH_CHECK APPROACH_CLASS APPROACH_EVIDENCE DIAGNOSIS_CYCLE DIAGNOSIS_CLASS DIAGNOSIS_CAUSE DIAGNOSIS_SOURCE DIAGNOSIS_ALTERNATIVE DIAGNOSIS_ACTION DIAGNOSIS_REASON DIAGNOSIS_TARGET DIAGNOSIS_STOPPING_INVARIANT APPROACH_REFUTATION APPROACH_REFUTATION_EVIDENCE)",
    CANONICAL_JOINT_VALIDATOR, "while true; do", CANONICAL_L1_FENCE,
    "exit 0", "done", 'test -n "$EXIT_REASON" && exit 42',
  ].join("\n");
  for (const [n, adversarial] of [[1, false], [2, false], [2, true], [3, false], [10, false]] as const) {
    for (const patch of [
      {}, { RESEARCH_CYCLE: "1" }, { APPROACH_CHECK: "SOUND" }, { DIAGNOSIS_ACTION: "CONTINUE", APPROACH_CHECK: "sound" },
      { DIAGNOSIS_CLASS: "Partial Reads" }, { SURVIVING_ISSUES_JSON: '[{"defect_class":"Partial Reads"}]' },
      { SURVIVING_ISSUES_JSON: "[{}]" }, { SURVIVING_ISSUES_JSON: '[{"defect_class":"timer"}]' },
      { APPROACH_EVIDENCE: "valid\nAPPROACH_CHECK: whack-a-mole-reframe" },
      { DIAGNOSIS_REASON: "why\u0085more" }, { RESEARCH_SOURCE: "spec\tsection" },
      { DIAGNOSIS_TARGET: "target\u2028next" }, { PROGRESS_EVIDENCE: "good\u007f" },
      { APPROACH_CHECK: "" }, { APPROACH_CYCLE: "1" }, { APPROACH_EVIDENCE: " " },
      { APPROACH_EVIDENCE: "\u00a0" }, { DIAGNOSIS_SOURCE: "\u202f" }, { DIAGNOSIS_TARGET: "\ufeff" },
      { DIAGNOSIS_ACTION: "continue", APPROACH_REFUTATION: "test", APPROACH_REFUTATION_EVIDENCE: "\u00a0" },
      { DIAGNOSIS_CLASS: "other" }, { DIAGNOSIS_CYCLE: "1" }, { DIAGNOSIS_SOURCE: "" },
      { DIAGNOSIS_ACTION: "stop" }, { DIAGNOSIS_STOPPING_INVARIANT: "" }, { DIAGNOSIS_TARGET: "" },
      { PROGRESS_EVIDENCE: "" }, { DIAGNOSIS_ACTION: "continue" },
      { DIAGNOSIS_ACTION: "continue", APPROACH_CHECK: "sound" },
      { DIAGNOSIS_ACTION: "continue", APPROACH_REFUTATION: "already covered", APPROACH_REFUTATION_EVIDENCE: "test A" },
    ]) {
      const env = {
        PATH: process.env.PATH, CYCLE: String(n), LOOP_CYCLES: String(n), PR_NUMBER: "1",
        RISK_CLASS: "high", CLASS_BOUND: String(REVIEW_CYCLE_CAPS.high), ADVERSARIAL_BOUND: adversarial ? "1" : "0",
        SURVIVING_ISSUES_JSON: '[{"defect_class":"partial reads"}]',
        ACTIONABLE: "true", CYCLE_FILE_COUNT: "1", RESEARCH_CYCLE: String(n), RESEARCH_SOURCE: "spec",
        RESEARCH_DIRECTION: "check status", PROGRESS_EVIDENCE: "test B passed",
        APPROACH_CYCLE: String(n), APPROACH_CHECK: "whack-a-mole-reframe", APPROACH_CLASS: "partial reads",
        APPROACH_EVIDENCE: "unchecked callers", DIAGNOSIS_CLASS: "partial reads", DIAGNOSIS_CYCLE: String(n),
        DIAGNOSIS_CAUSE: "ignored errors", DIAGNOSIS_REASON: "handle errors centrally",
        DIAGNOSIS_SOURCE: "contract", DIAGNOSIS_ALTERNATIVE: "tag results", DIAGNOSIS_ACTION: "change-direction",
        DIAGNOSIS_TARGET: "reader", DIAGNOSIS_STOPPING_INVARIANT: "all callers propagate errors",
        ...patch,
      };
      const { decision } = decideRound({
        cyclesUsed: n, adversarial, riskClass: env.RISK_CLASS, filesChanged: 1, changedFiles: ["reader.ts"],
        findings: [{ severity: "P1", file: "reader.ts", origin: "diff", outcome: "lost errors",
          defectClass: JSON.parse(env.SURVIVING_ISSUES_JSON)[0].defect_class }],
        research: { cycle: Number(env.RESEARCH_CYCLE), source: env.RESEARCH_SOURCE, direction: env.RESEARCH_DIRECTION, progress: env.PROGRESS_EVIDENCE },
        approachCheck: { cycle: Number(env.APPROACH_CYCLE), defectClass: env.APPROACH_CLASS,
          verdict: env.APPROACH_CHECK as NonNullable<RoundInput["approachCheck"]>["verdict"], evidence: env.APPROACH_EVIDENCE },
        diagnosis: { cycle: Number(env.DIAGNOSIS_CYCLE), defectClass: env.DIAGNOSIS_CLASS, source: env.DIAGNOSIS_SOURCE,
          alternative: env.DIAGNOSIS_ALTERNATIVE, cause: env.DIAGNOSIS_CAUSE, reason: env.DIAGNOSIS_REASON,
          action: env.DIAGNOSIS_ACTION as NonNullable<RoundInput["diagnosis"]>["action"], target: env.DIAGNOSIS_TARGET,
          stoppingInvariant: env.DIAGNOSIS_STOPPING_INVARIANT, refutation: patch.APPROACH_REFUTATION,
          refutationEvidence: patch.APPROACH_REFUTATION_EVIDENCE },
      });
      const result = spawnSync("bash", ["-c", script], { env, encoding: "utf8" });
      equal(result.status, decision === "continue" ? 0 : 42, JSON.stringify({ n, adversarial, patch, decision, error: result.stderr }));
    }
  }
});

// #838 keeps this a text pin. review-scale.test.ts exercises the round decisions.
for (const [name, original, replacement] of [
  ["missing increment", "CYCLE=$((CYCLE + 1))", "CYCLE=$CYCLE"],
  ["stale research", '"${RESEARCH_CYCLE:-}" = "$((CYCLE - 1))"', "1 = 1"],
  ["unverified first fix", '"${ACTIONABLE:-}" != true', "1 = 0"],
  ["late review", "CYCLE > 3", "CYCLE > 10"],
  ["missing reviewer", "e.APPROACH_CYCLE !== cycle", "false"],
  ["missing refutation", "required.push(...refutation)", "true"],
  ["unbounded reframe", "required.push(...bounds)", "true"],
  ["missing diagnosis", "e.DIAGNOSIS_CYCLE !== cycle", "false"],
  ["ignore stop", 'e.DIAGNOSIS_ACTION !== "continue"', "false"],
  ["unassessed class", "issue.defect_class === e.APPROACH_CLASS", "true"],
  ["empty dispatch", "!dispatch.length", "false"],
  ["blank early proof", "!v.trim() || ", ""],
  ["missing progress", '"${PROGRESS_EVIDENCE:-}"', '"progress"'],
]) {
  test(`rejects checkpoint drift — ${name}`, () => {
    const target = CANONICAL_JOINT_VALIDATOR.includes(original) ? CANONICAL_JOINT_VALIDATOR : CANONICAL_L1_BLOCK;
    const mutatedTarget = replaceExact(target, original, replacement);
    const changed = replaceExact(FENCE_SRC, target, mutatedTarget);
    ok(l1FenceViolations(changed).length > 0);
  });
}

test("the approved L1 fence is self-consistent with the declared cap", () => {
  deepEqual(
    canonicalFenceSelfViolations(),
    [],
    `canonical fence ↔ cap drift: ${canonicalFenceSelfViolations().join(" | ")}`,
  );
});

test("the pre-loop setup defines ADVERSARIAL_BOUND exactly once, never reassigned", () => {
  deepEqual(
    adversarialReachabilityViolations(FENCE_SRC),
    [],
    `adversarial reachability drifted: ${adversarialReachabilityViolations(FENCE_SRC).join(" | ")}`,
  );
});

test("rejects a divergent adversarial cap on one surface", () => {
  const path = "skills/plan-review/SKILL.md";
  const mutated = { ...ADVERSARIAL_SOURCES, [path]: replaceExact(ADVERSARIAL_SOURCES[path], "cap=2", "cap=3") };
  ok(mutated[path] !== ADVERSARIAL_SOURCES[path], "control did not apply — the anchor text moved");
  const v = adversarialBoundViolations(mutated);
  ok(v.some((s) => s.includes(path)), `expected a ${path} violation, got: ${v.join(" | ")}`);
  ok(v.some((s) => s.includes("differs across surfaces")), `expected a cross-surface violation, got: ${v.join(" | ")}`);
});

test("rejects a MISSING anchor (the vacuity hole a naive grep reads as clean)", () => {
  const path = "AGENTS.md";
  const stripped = replaceExact(ADVERSARIAL_SOURCES[path], "<!-- adversarial-bound: cap=2 -->", "");
  ok(stripped !== ADVERSARIAL_SOURCES[path], "control did not apply — the AGENTS.md anchor was not found");
  const v = adversarialBoundViolations({ ...ADVERSARIAL_SOURCES, [path]: stripped });
  ok(v.some((s) => s.includes(path) && s.includes("found 0")), `expected found-0, got: ${v.join(" | ")}`);
});

test("rejects a DUPLICATED anchor (two declarations in one file)", () => {
  const path = "AGENTS.md";
  const dup = `${ADVERSARIAL_SOURCES[path]}\n<!-- adversarial-bound: cap=2 -->\n`;
  const v = adversarialBoundViolations({ ...ADVERSARIAL_SOURCES, [path]: dup });
  ok(v.some((s) => s.includes(path) && s.includes("found 2")), `expected found-2, got: ${v.join(" | ")}`);
});

test("rejects a re-capped canonical table (the non-adversarial guard is not vacuous)", () => {
  const recapped = TABLE.map((r) => (r.risk === "High" ? { ...r, maxCycles: 5 } : r));
  const v = nonAdversarialCapViolations(recapped);
  ok(v.some((s) => s.includes("High")), `expected a High violation, got: ${v.join(" | ")}`);
});

test("rejects a canonical table that lost a risk row", () => {
  const v = nonAdversarialCapViolations(TABLE.filter((r) => r.risk !== "Low-Medium"));
  ok(v.some((s) => s.includes("Low-Medium")), `expected a Low-Medium violation, got: ${v.join(" | ")}`);
});

test("rejects an ADDED undeclared surface (subject set is capped, not just floored)", () => {
  const v = subjectSetViolations(
    [...ADVERSARIAL_SURFACES, "docs/extra.md"],
    DECLARED_ADVERSARIAL_SURFACES,
  );
  ok(
    v.some((s) => s.includes("docs/extra.md") && s.includes("is not declared")),
    `expected an undeclared-surface violation, got: ${v.join(" | ")}`,
  );
});

// Negative controls — every shape the deleted execution harness was defeated
// by. Each mutates the REAL doc and asserts the exact-text pin goes red, so the
// forgery class is closed structurally rather than by a fourth hardening.

test("rejects a COMMENTED-OUT adversarial branch (cycle-2 counterexample)", () => {
  const commented = replaceExact(
    FENCE_SRC, ADVERSARIAL_BRANCH,
    `# ${ADVERSARIAL_BRANCH}`,
  );
  ok(commented !== FENCE_SRC, "control did not apply — the adversarial branch was not found");
  ok(l1FenceViolations(commented).length > 0, "a commented-out branch must fail the exact-text pin");
});

test("rejects `CLASS_BOUND=10` → `CLASS_BOUND=100` (the old `includes('BOUND=10')` substring hole)", () => {
  const bumped = replaceExact(FENCE_SRC, HIGH_ROW, replaceExact(HIGH_ROW, "10", "100"));
  ok(bumped !== FENCE_SRC, "control did not apply — the High row's default was not found");
  ok(
    bumped.includes("CLASS_BOUND=10"),
    "`CLASS_BOUND=100` contains `CLASS_BOUND=10` — the old substring check stayed green; that is the residual",
  );
  ok(
    classBoundViolations(CANONICAL_L1_FENCE, bumped).length > 0,
    "a bumped High row must fail the class-row pin (it now lives in the pre-loop block, outside the byte-pinned fence)",
  );
});

test("rejects a re-tuned CLASS row (the proportional ceiling widened in the shell twin alone, #1537)", () => {
  const widened = replaceExact(FENCE_SRC, "low-medium)  CLASS_BOUND=3 ;;", "low-medium)  CLASS_BOUND=4 ;;");
  ok(widened !== FENCE_SRC, "control did not apply — the low-medium row was not found");
  ok(
    classBoundViolations(CANONICAL_L1_FENCE, widened).length > 0,
    "a class cap that diverges from `proportional-gates` §Review Cycles must be a violation",
  );
});

test("rejects a DECOY block placed earlier (cycle-3 counterexample)", () => {
  // Allowlist-clean decoy: under the deleted first-match selector this block
  // became "the fence" while the real one went unchecked. The stray-assignment
  // condition is symmetric with the exact-once condition, so it cannot hide.
  const decoy =
    "```bash\n" +
    "BOUND=2\n" +
    `${ADVERSARIAL_BRANCH}\n` +
    "```\n\n";
  const withDecoy = decoy + FENCE_SRC;
  const v = l1FenceViolations(withDecoy);
  ok(
    v.some((s) => s.includes("outside the approved L1 block")),
    `expected a stray-assignment violation, got: ${v.join(" | ")}`,
  );
});

test("rejects a FORGED stdout marker inside the fence (cycle-2 counterexample)", () => {
  const forged = replaceExact(
    FENCE_SRC, ADVERSARIAL_BRANCH,
    ADVERSARIAL_BRANCH +
      '\n[ "${ADVERSARIAL_BOUND:-0}" = "1" ] && { (( BOUND = 10 )); printf "BOUND=%d\\n" 2; }',
  );
  ok(forged !== FENCE_SRC, "control did not apply — the adversarial branch was not found");
  ok(l1FenceViolations(forged).length > 0, "a forged marker line must fail the exact-text pin");
});

test("rejects a neutered guard variable (`ADVERSARIAL_BOUND=0` injected — cycle-3 counterexample)", () => {
  const neutered = replaceExact(FENCE_SRC, CASE_HEAD, `ADVERSARIAL_BOUND=0\n${CASE_HEAD}`);
  ok(neutered !== FENCE_SRC, "control did not apply — the pre-loop case head was not found");
  // The class rows moved to the pre-loop block, so an injected guard reassignment there is
  // caught by the REACHABILITY arm (the one that polices every pre-loop ADVERSARIAL_BOUND
  // assignment), not by the byte-exact L1 pin.
  ok(
    adversarialReachabilityViolations(neutered).length > 0,
    "an injected pre-loop guard reassignment must fail the reachability arm",
  );
});

test("rejects a PRE-LOOP guard neutering that leaves the L1 block byte-identical (cycle-1 regression)", () => {
  // The deleted harness's `adversarialBoundAssignments()` caught this. It is
  // the regression this control pins: the canonical L1 block is untouched, so
  // only the reachability check can see it.
  const neutered = replaceExact(
    FENCE_SRC, ADVERSARIAL_GUARD_SETUP,
    `${ADVERSARIAL_GUARD_SETUP}\nADVERSARIAL_BOUND=0`,
  );
  ok(neutered !== FENCE_SRC, "control did not apply — the guard setup line was not found");
  deepEqual(
    l1FenceViolations(neutered),
    l1FenceViolations(FENCE_SRC),
    "the pre-loop injection must not change the L1 pin (reachability is the only layer that can see it)",
  );
  ok(
    adversarialReachabilityViolations(neutered).length > 0,
    "an extra pre-loop ADVERSARIAL_BOUND assignment must be a violation",
  );
});

test("rejects other pre-loop guard neutering spellings (`export` / `unset` / `printf -v`)", () => {
  const spellings = [
    "export ADVERSARIAL_BOUND=0",
    "ADVERSARIAL_BOUND=",
    "unset ADVERSARIAL_BOUND",
    'printf -v ADVERSARIAL_BOUND "%d" 0',
  ];
  for (const line of spellings) {
    const neutered = replaceExact(FENCE_SRC, ADVERSARIAL_GUARD_SETUP, `${ADVERSARIAL_GUARD_SETUP}\n${line}`);
    ok(neutered !== FENCE_SRC, `control did not apply for: ${line}`);
    ok(
      adversarialReachabilityViolations(neutered).length > 0,
      `\`${line}\` must fail the reachability check`,
    );
  }
});

test("rejects a second L1-shaped section a fixer could copy (renamed-heading decoy, cycle-1)", () => {
  // The decoy bound is spelt without a `BOUND=` token, so only the heading
  // count can see it. `### L1 — Exit conditions (ACTIVE)` still contains the
  // exact heading substring, so it counts as a second heading.
  const decoy =
    "### L1 — Exit conditions (ACTIVE — use this one)\n```bash\nCAP=20\n```\n\n";
  const v = l1FenceViolations(decoy + FENCE_SRC);
  ok(
    v.some((s) => s.includes("heading")),
    `expected a duplicate-heading violation, got: ${v.join(" | ")}`,
  );
});

test("rejects an unconditional adversarial branch (guard removed)", () => {
  const unconditional = replaceExact(
    FENCE_SRC, ADVERSARIAL_BRANCH,
    "if true; then BOUND=2; fi",
  );
  ok(unconditional !== FENCE_SRC, "control did not apply — the adversarial branch was not found");
  ok(l1FenceViolations(unconditional).length > 0, "a rewritten guard must fail the exact-text pin");
});

test("rejects the approved fence moved out of the `### L1` section (heading anchor)", () => {
  // Anchor the mutation on the canonical block itself so the control cannot
  // rewrite some other occurrence (cycle-1 review: a decoy earlier in the doc
  // made the old `.replace` hit the wrong heading).
  const moved = replaceExact(
    FENCE_SRC, CANONICAL_L1_BLOCK,
    replaceExact(CANONICAL_L1_BLOCK, "### L1 — Exit conditions", "### L1b — relocated"),
  );
  ok(moved !== FENCE_SRC, "control did not apply — the canonical L1 block was not found");
  ok(l1FenceViolations(moved).length > 0, "a relocated fence must fail the exact-text pin");
});

test("the exact-text pin is not vacuous: an empty / unrelated doc is rejected", () => {
  ok(l1FenceViolations("").length > 0, "an absent fence must be a violation, never a silent pass");
  ok(
    l1FenceViolations("# Fixer Loop\n\nno L1 fence here\n").length > 0,
    "a doc without the approved fence must be a violation",
  );
});

// ── The runtime mapping ─────────────────────────────────────────────────────

section("Stall-threshold parity (#847)");

/**
 * SIBLING INSTRUMENT — ownership split recorded on BOTH sides (#1068).
 *
 * `extensions/shared/heartbeat-progress-edges.test.ts` (added by #1068) is a
 * second declared-surface gate, over a DIFFERENT vocabulary: the progress-edge
 * classification and the runtime stall/liveness bound registry. It does not
 * restate, replace, or de-list anything below. The split, so a reader of either
 * file can see it:
 *
 *   · THIS gate owns the `stall_threshold` VALUE, across skill surfaces. It
 *     is the only authority for that number.
 *   · The #1068 gate owns the runtime stall-term/edge VOCABULARY and holds NO
 *     `stall_threshold` value — its registry carries `STALL_THRESHOLD` as a
 *     pointer with `value: null`, asserts no registered name matching
 *     `/stall_?threshold/i` carries a value, and excludes `skills/**` from its
 *     scan corpus by construction.
 *
 * The instrument (declare-surface → reverse source scan → non-vacuity floor) is
 * shared in SPIRIT but deliberately not extracted into a common helper in that
 * change: doing so would refactor this passing safety gate under a
 * no-behaviour-change constraint. Extracting it is a follow-up if a third
 * vocabulary needs it.
 */

/**
 * The stall-detector surfaces that declare a numeric `stall_threshold`
 * default. `STALL_THRESHOLD` in `termination.ts` is a MIRROR of these, not the
 * source, so drift BETWEEN them is the failure pinned here — the same class
 * #723 caught for the runtime tiers ("a comment is not a guard").
 *
 * The anchor is the value itself rather than a marker comment: every surface
 * writes a numeric default, so one scan both (a) proves each declared default
 * equals the runtime constant and (b) proves no surface was added or de-listed
 * silently. `ARCHIVE-*` paths are excluded deliberately — an archived skill is
 * a historical record, not a live statement of the rule.
 *
 * Ordering note (#847 review): a parity pin is only worth having once the
 * predicate it configures is faithful. Pinning 0.8 while the detector reduced
 * to a boolean would have certified decoration; the predicate was fixed first.
 */
export const STALL_THRESHOLD_SURFACES: readonly string[] = [
  "skills/carousel-designer/SKILL.md",
  "skills/code-review/SKILL.md",
  "skills/code-review/references/fixer-loop.md",
  "skills/issue-scoping/SKILL.md",
  "skills/plan-review/SKILL.md",
  "skills/test-review/SKILL.md",
  "skills/verification-before-completion/SKILL.md",
];

/**
 * Every `stall_threshold` occurrence followed by a numeric default, as
 * `{path, value}`. Deliberately over-inclusive: a match that captures the
 * WRONG number in a sentence fails the value assertion loudly rather than
 * passing quietly, which is the safe direction for a drift guard.
 */
export function stallThresholdDeclarations(
  files: ReadonlyArray<{ path: string; markdown: string }>,
): Array<{ path: string; value: string }> {
  const out: Array<{ path: string; value: string }> = [];
  for (const file of files) {
    const re = /`?stall_threshold`?/gi;
    let m: RegExpExecArray | null;
    while ((m = re.exec(file.markdown)) !== null) {
      const window = file.markdown.slice(m.index + m[0].length, m.index + m[0].length + 120);
      const numeric = window.match(/(\d+\.\d+)/);
      if (numeric) out.push({ path: file.path, value: numeric[1] });
    }
  }
  return out;
}

/**
 * Violations of the stall-threshold contract: a declared default that differs
 * from `STALL_THRESHOLD`, a declared surface that stopped declaring, an
 * undeclared surface that started, or a scan that found nothing at all (the
 * vacuity hole). An empty array is the only clean result.
 */
export function stallThresholdViolations(
  files: ReadonlyArray<{ path: string; markdown: string }>,
): string[] {
  const declarations = stallThresholdDeclarations(files);
  const violations: string[] = [];
  for (const d of declarations) {
    if (Number(d.value) !== STALL_THRESHOLD) {
      violations.push(`${d.path}: declares stall_threshold ${d.value}, runtime STALL_THRESHOLD is ${STALL_THRESHOLD}`);
    }
  }
  const declaring = new Set(declarations.map((d) => d.path));
  for (const path of STALL_THRESHOLD_SURFACES) {
    if (!declaring.has(path)) {
      violations.push(`${path}: no numeric stall_threshold default found (de-listed, or the declaration was removed)`);
    }
  }
  for (const path of declaring) {
    if (!STALL_THRESHOLD_SURFACES.includes(path)) {
      violations.push(`${path}: declares a stall_threshold default but is not in STALL_THRESHOLD_SURFACES`);
    }
  }
  if (declarations.length === 0) {
    violations.push("no stall_threshold declaration found anywhere — the scan is vacuous");
  }
  return violations;
}

/** Every live skill markdown, minus the archive. */
function skillMarkdownFiles(): Array<{ path: string; markdown: string }> {
  const skillsRoot = join(REPO_ROOT, "skills");
  return (readdirSync(skillsRoot, { recursive: true }) as string[])
    .map((rel) => rel.replace(/\\/g, "/"))
    .filter((rel) => rel.endsWith(".md"))
    .filter((rel) => !rel.split("/").some((seg) => seg.startsWith("ARCHIVE")))
    .sort()
    .map((rel) => ({ path: `skills/${rel}`, markdown: readFileSync(join(skillsRoot, rel), "utf-8") }));
}

test("every declared stall_threshold equals the runtime constant, and the surface set is exact", () => {
  const files = skillMarkdownFiles();
  const declarations = stallThresholdDeclarations(files);
  ok(declarations.length >= STALL_THRESHOLD_SURFACES.length, `expected a declaration per surface, found ${declarations.length}`);
  deepEqual(stallThresholdViolations(files), [], "the live skill tree must agree with STALL_THRESHOLD");
});

test("rejects a divergent declared default (the drift this pins)", () => {
  const v = stallThresholdViolations([
    { path: "skills/plan-review/SKILL.md", markdown: "recurrence ≥ `stall_threshold` (default `0.9`) → escalate" },
  ]);
  ok(v.some((s) => s.includes("0.9")), `expected a value violation, got: ${v.join(" | ")}`);
});

test("rejects a surface that stopped declaring a numeric default", () => {
  const files = skillMarkdownFiles().filter((f) => f.path !== "skills/plan-review/SKILL.md");
  const v = stallThresholdViolations(files);
  ok(
    v.some((s) => s.startsWith("skills/plan-review/SKILL.md")),
    `expected the de-listed surface to be reported, got: ${v.join(" | ")}`,
  );
});

test("rejects an undeclared surface that starts declaring", () => {
  const v = stallThresholdViolations([
    { path: "skills/brand-new/SKILL.md", markdown: "`stall_threshold` defaults to `0.8`" },
  ]);
  ok(v.some((s) => s.includes("brand-new") && s.includes("not in STALL_THRESHOLD_SURFACES")), `expected an undeclared-surface violation, got: ${v.join(" | ")}`);
});

test("rejects an empty scan — a greedy glob must not read as clean", () => {
  ok(stallThresholdViolations([]).some((s) => s.includes("vacuous")), "an empty file list must be a violation, not a pass");
});

test("rejects a surface that mentions stall_threshold without a number", () => {
  const v = stallThresholdViolations([
    { path: "skills/plan-review/SKILL.md", markdown: "recurrence ≥ `stall_threshold` → escalate" },
  ]);
  ok(v.some((s) => s.includes("no numeric stall_threshold default")), `expected a missing-default violation, got: ${v.join(" | ")}`);
});

section("Runtime mapping parity");

test("REVIEW_CYCLE_CAPS + TIER_CONFIG match the canonical table", () => {
  deepEqual(
    mappingViolations(CAPS, TIERS, TABLE),
    [],
    `runtime mapping diverged from the canonical skill table:\n    ${mappingViolations(CAPS, TIERS, TABLE).join("\n    ")}`,
  );
});

test("#723 regression: TIER_CONFIG.complex.maxCycles is the canonical High bound (10)", () => {
  const high = TABLE.find((r) => r.risk === "High")!;
  equal(TIER_CONFIG.complex.maxCycles, high.maxCycles);
  equal(TIER_CONFIG.complex.maxCycles, 10);
});

test("#723 regression: no tier exceeds the governance maximum", () => {
  const governanceMax = Math.max(...TABLE.map((r) => r.maxCycles));
  for (const [tier, cfg] of Object.entries(TIERS)) {
    ok(cfg.maxCycles <= governanceMax, `TIER_CONFIG.${tier}.maxCycles ${cfg.maxCycles} > governance max ${governanceMax}`);
  }
});

test("every tier's maxCycles equals its own risk row (reviewers is the key)", () => {
  for (const [tier, cfg] of Object.entries(TIERS)) {
    const row = TABLE.find((r) => r.reviewers === cfg.reviewers);
    ok(row, `TIER_CONFIG.${tier} declares ${cfg.reviewers} reviewers — no canonical row matches`);
    equal(
      cfg.maxCycles,
      row!.maxCycles,
      `TIER_CONFIG.${tier}: ${cfg.reviewers} reviewers canonically pairs with ${row!.maxCycles} cycles, not ${cfg.maxCycles}`,
    );
  }
});

test("TIER_CONFIG pins the tier → risk-row assignment, not just the pair", () => {
  // The pair check above accepts any canonical (reviewers, maxCycles) pair, so
  // a **coordinated** re-point — e.g. `standard` moved to the Medium-High row
  // ({ reviewers: 3, maxCycles: 5 }) — satisfies it while moving the standard
  // bound. That is exactly the Low-Medium-vs-Medium-High ambiguity this PR
  // resolves in favour of Low-Medium, so the resolution itself is pinned here:
  // re-pointing a tier now requires a deliberate fixture edit.
  deepEqual(
    Object.entries(TIER_CONFIG).map(([tier, cfg]) => [tier, cfg.reviewers, cfg.maxCycles]),
    [
      ["micro", 1, 0],
      ["standard", 2, 3],
      ["complex", 4, 10],
    ],
  );
});

test("the LIVE cap: with no explicit bound the exit lands at the canonical High bound", () => {
  // Cycle-2 review caught the earlier version of this test for asserting the
  // constant against itself while claiming to pin the live cap. It is a real
  // live-cap pin now that index.ts passes NO second argument (commit 0ced953
  // follow-up): the default is the only bound in play on the production path.
  //
  // LIMIT (stated, not hidden): this pins the VALUE, not the derivation. A
  // default reverted to a bare `10` still passes while the canonical bound is
  // 10 — it only fails once the canonical bound moves. The call-site tripwire
  // below covers the other half.
  const canonical = TABLE.find((r) => r.risk === "High")!.maxCycles;
  const atCap = Array.from({ length: canonical }, (_, i) => cycle(i + 1, 2, "NEEDS_FIX", undefined, 1));
  const r = evaluateTermination(atCap);
  equal(r.reason, "L10-max-cycles", `default cap should fire L10 at ${canonical} cycles`);
  ok(r.shouldExit, "default cap must exit at the canonical bound");

  const belowCap = Array.from({ length: canonical - 1 }, (_, i) => cycle(i + 1, canonical - i, "NEEDS_FIX", undefined, 1));
  ok(!evaluateTermination(belowCap).shouldExit, "must not exit below the canonical bound");
});

test("index.ts's live call site takes the default cap (one plain argument)", () => {
  // TEXTUAL TRIPWIRE, not a proof: the call site sits inside the `agent_end`
  // hook handler, so it is checked by shape here rather than driven through a
  // fake ExtensionAPI. An unmatched call form fails CLOSED via the "no call
  // found" branch (see the LIMIT note on liveCallShapeViolations). The rule is
  // "exactly one argument, no spread"; it rejects the forms listed below while
  // accepting a hoisted identifier:
  //   evaluateTermination(cycleData, 20)                            -> 2 args
  //   evaluateTermination(cycleData, 20, // REVIEW_CYCLE_CAPS.high) -> 2 args (trailing empty element dropped by normalizeArgs)
  //   evaluateTermination(cycleData, REVIEW_CYCLE_CAPS.high + 10)   -> 2 args
  //   evaluateTermination(..., "standard")                          -> 10 args
  //   evaluateTermination(...([cycleData, 20] as any))              -> spread
  // The behavioural test above pins the value; this catches a re-added bound
  // or a tier override at the production call site.
  deepEqual(liveCallShapeViolations(INDEX_SRC), [], "live call shape drifted");
});

test("tripwire control: re-added bound / tier / spread are caught", () => {
  const variants: Array<[string, string]> = [
    ["explicit bound", "evaluateTermination(cycleData, 20)"],
    ["tier override", 'evaluateTermination(cycleData, 10, Infinity, 0, 0, 0, 0, 0, false, "complex")'],
    ["constant expression bound", "evaluateTermination(cycleData, REVIEW_CYCLE_CAPS.high + 10)"],
    ["trailing comment naming the constant", "evaluateTermination(cycleData, 20, // REVIEW_CYCLE_CAPS.high\n    )"],
    ["spread", "evaluateTermination(...([cycleData, 20] as any))"],
  ];
  for (const [label, replacement] of variants) {
    const mutated = replaceExact(INDEX_SRC, "evaluateTermination(cycleData)", replacement);
    // Anchor on the REAL call text: if index.ts's call moves, this control says
    // so instead of failing with a misleading "must be caught" (cycle-4).
    ok(mutated !== INDEX_SRC, `control "${label}" did not apply — index.ts's call text moved; update this control`);
    ok(liveCallShapeViolations(mutated).length > 0, `"${label}" must be caught`);
  }
});

test("tripwire control: legitimate refactors still pass", () => {
  const legitimate: Array<[string, string]> = [
    ["trailing comma", "evaluateTermination(\n  cycleData,\n)"],
    ["hoisted identifier", "evaluateTermination(d)"],
    ["nested comma inside a call", "evaluateTermination(cycleData.slice(0, 10))"],
    ["chained map with a comma", "evaluateTermination(cycleData.map((c, i) => c))"],
  ];
  for (const [label, replacement] of legitimate) {
    const mutated = replaceExact(INDEX_SRC, "evaluateTermination(cycleData)", replacement);
    ok(mutated !== INDEX_SRC, `control "${label}" did not apply — update this control`);
    deepEqual(liveCallShapeViolations(mutated), [], `"${label}" is a legitimate refactor`);
  }
});

test("rejects a non-numeric Reviewers cell (same strictness as Max Cycles)", () => {
  const bogus = replaceExact(
    MARKDOWN, "| Low-Medium (small plan, existing patterns) | 2 reviewers | 3 |",
    "| Low-Medium (small plan, existing patterns) | many reviewers | 3 |",
  );
  ok(bogus !== MARKDOWN, "control did not apply — the Low-Medium row text moved; update this control");
  let threw = false;
  try {
    parseReviewCycleTable(bogus);
  } catch {
    threw = true;
  }
  ok(threw, "a non-numeric Reviewers cell must throw, not coerce to 0");
});

test("rejects a non-numeric, non-skip Max Cycles cell (no silent 0)", () => {
  const bogus = replaceExact(MARKDOWN, "| Low | 1 reviewer | — |", "| Low | 1 reviewer | unlimited |");
  ok(bogus !== MARKDOWN, "control did not apply — the Low row text moved; update this control");
  let threw = false;
  try {
    parseReviewCycleTable(bogus);
  } catch {
    threw = true;
  }
  ok(threw, "a bogus Max Cycles cell must throw, not coerce to 0");
});

test("REVIEW_CYCLE_CAPS declares exactly the canonical keys", () => {
  // Without this, an unbacked extra key rides along unnoticed (it is never
  // read by TIER_CONFIG) and — before the ceiling fix — would have raised the
  // governance max the guard compares against.
  deepEqual(Object.keys(REVIEW_CYCLE_CAPS).sort(), ["high", "lowMedium", "mediumHigh", "skip"]);
  deepEqual(
    Object.keys(REVIEW_CYCLE_CAPS).length,
    TABLE.length,
    "one REVIEW_CYCLE_CAPS entry per canonical risk row",
  );
});

// ── Negative controls: the check must actually reject drift ─────────────────

section("Negative controls (the guard is not vacuous)");

test("rejects a cap above the canonical bound for its reviewer count (#723's original shape)", () => {
  const drifted = { ...TIERS, complex: { maxCycles: 20, reviewers: 4 } };
  const v = mappingViolations(CAPS, drifted, TABLE);
  ok(v.length > 0, "20 against the High row must be rejected");
  ok(v.some((s) => s.includes("complex") && s.includes("20")), `expected a complex/20 violation, got: ${v.join(" | ")}`);
});

test("rejects REVIEW_CYCLE_CAPS drifting from the table (pre-#705 stale 8)", () => {
  const v = mappingViolations({ ...CAPS, high: 8 }, TIERS, TABLE);
  ok(v.some((s) => s.includes("REVIEW_CYCLE_CAPS.high")), `expected a caps violation, got: ${v.join(" | ")}`);
  // The governance ceiling is computed from the TABLE (canonical), so a
  // caps-only mutation does NOT trip it — it trips the caps↔table check. The
  // ceiling branch has its own control below.
  ok(
    !v.some((s) => s.includes("governance maximum")),
    `caps-only drift must not be reported as a ceiling breach, got: ${v.join(" | ")}`,
  );
});

test("rejects a tier above the table-derived governance ceiling", () => {
  // Lower the CANONICAL table (High 10 -> 5) and keep the runtime tier at 10:
  // now the ceiling branch is the one that must fire.
  const lowered = TABLE.map((r) => (r.risk === "High" ? { ...r, maxCycles: 5 } : r));
  const v = mappingViolations(CAPS, TIERS, lowered);
  ok(
    v.some((s) => s.includes("exceeds the governance maximum 5")),
    `expected a governance-ceiling violation, got: ${v.join(" | ")}`,
  );
});

test("LIMIT: a coordinated re-point passes the pair check (why the fixture pin exists)", () => {
  // Documents the pair check's blind spot rather than pretending it has none:
  // moving `standard` to the Medium-High row keeps every pair canonical, so
  // only the explicit TIER_CONFIG fixture pin above catches it.
  const repointed = { ...TIERS, standard: { maxCycles: 5, reviewers: 3 } };
  deepEqual(
    mappingViolations(CAPS, repointed, TABLE),
    [],
    "the pair check alone is expected to accept this — the fixture pin is the real guard",
  );
});

test("rejects a reviewer count with no canonical row", () => {
  const v = mappingViolations(CAPS, { ...TIERS, standard: { maxCycles: 5, reviewers: 7 } }, TABLE);
  ok(v.some((s) => s.includes("standard") && s.includes("no canonical risk row")), `expected a no-row violation, got: ${v.join(" | ")}`);
});

test("rejects when the canonical table loses a row (parser is bound to content)", () => {
  // Anchor on the CAPS label, not on a tier name: a legitimate re-point of
  // `standard` to another row would otherwise make this control fail for an
  // unrelated reason (cycle-5 review).
  const v = mappingViolations(CAPS, TIERS, TABLE.filter((r) => r.reviewers !== 2));
  ok(
    v.some((s) => s.includes("REVIEW_CYCLE_CAPS.lowMedium")),
    `expected REVIEW_CYCLE_CAPS.lowMedium to be unbacked, got: ${v.join(" | ")}`,
  );
});

test("throws when the canonical table disappears", () => {
  let threw = false;
  try {
    parseReviewCycleTable("# Proportional Gates\n\nno review-cycles section here\n");
  } catch {
    threw = true;
  }
  ok(threw, "a missing canonical table must throw, not return []");
});

console.log(`\n${passed} passed, ${failed} failed`);
process.exit(failed > 0 ? 1 : 0);
