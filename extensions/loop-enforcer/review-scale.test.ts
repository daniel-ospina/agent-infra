/**
 * Self-check: review-scale.test.ts — the review round's SEVERITY / SCOPE / CEILING rule (#1537)
 * Run: npx tsx extensions/loop-enforcer/review-scale.test.ts
 *
 * The four cases the issue names as acceptance, plus the negative controls that keep them
 * from passing for the wrong reason:
 *
 *   (i)   a P2-only round cannot start another round
 *   (ii)  a prose-about-process finding is classified non-blocking
 *   (iii) a correctness finding still blocks
 *   (iv)  removing the ceiling check makes (i) FAIL — non-vacuity, proven by mutation
 *
 * Every case runs through `runSuite(api)`, so the SAME assertions can be replayed against
 * a MUTATED copy of the module. That is how (iv) is proven: mutant M1 deletes the ceiling
 * branch and (i) goes red; mutant M2 flattens the class caps to the widest value and the
 * proportionality cases go red. A suite that stayed green against either mutant would be
 * pinning nothing.
 */

import { ok, equal } from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { isDeepStrictEqual } from "node:util";
import { mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync, unlinkSync } from "fs";
import { dirname, join } from "path";
import { fileURLToPath, pathToFileURL } from "url";
import { cpus, tmpdir } from "node:os";
import { CANONICAL_JOINT_VALIDATOR, CANONICAL_L1_FENCE } from "./review-gate-fixture.ts";
import * as real from "./review-scale.ts";
import { REVIEW_CYCLE_CAPS } from "./termination.ts";
import type { Disposition, RoundDecision, CapResolution, ReviewFinding } from "./review-scale.ts";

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

type Api = {
  parseApproachCheckRecord: typeof real.parseApproachCheckRecord;
  cycleCapForClass: (riskClass: string, adversarial?: boolean) => CapResolution;
  dispositionOf: (finding: ReviewFinding, changedFiles: readonly string[]) => Disposition;
  decideRound: (input: import("./review-scale.ts").RoundInput) => RoundDecision;
};

export interface CaseResult {
  id: string;
  ok: boolean;
  label: string;
}

const CHANGED = [
  ".github/workflows/ci.yml",
  "extensions/loop-enforcer/termination.ts",
  "skills/code-review/SKILL.md",
  // The canonical executable-doc shapes (#4384): root AGENTS.md (the `(^|/)` alternation) and a
  // `docs/ops/**` runbook the AGENTS.md liveness section points at.
  "AGENTS.md",
  "docs/ops/fleet-liveness.md",
];

/** One finding that blocks: about the change, and it names a wrong outcome. */
const correctness: ReviewFinding = {
  defectClass: "partial reads",
  severity: "P2",
  origin: "diff",
  file: "extensions/loop-enforcer/termination.ts",
  outcome: "silent wrong result: a stalled ingest is reported as success",
  description: "the L3 return is dropped on the third cycle",
};

/** One finding the DMeer#1058 pathology produced: comment precision on the change. */
const commentPrecision: ReviewFinding = {
  severity: "P2",
  origin: "diff",
  file: "skills/code-review/SKILL.md",
  outcome: "none",
  description: "the header claims the guard can never false-green while declaring rendering unmodelled",
};

/**
 * The same shape as the measured pathology: a defect in the PR description's prose ABOUT
 * ITS OWN PROCESS. Three review rounds of `DMeer#1069` were this class.
 */
const processProse: ReviewFinding = {
  severity: "P1",
  origin: "process",
  outcome: "none",
  description: "the PR description says the reviewer roster was 3 when the brief said 2",
};

const pathOrigins = ["diff", "annotation"] as const;
const malformedPaths = [null, "", "   ", "\ufeff", ".", "./", "./.", "/", "/./", ".."];
const workflowPaths = [".github/workflows/ci.yml", "./.github/workflows/ci.yml"];

const approachRaw = "APPROACH_CYCLE: 3\nAPPROACH_CHECK: sound\nAPPROACH_CLASS: reader\nAPPROACH_EVIDENCE: fixture: A";
const invalidRecords = {
  duplicate: approachRaw + "\nAPPROACH_CHECK: sound",
  conflict: approachRaw + "\nAPPROACH_CHECK: whack-a-mole-reframe",
  unknown: approachRaw + "\nEXTRA: x",
  missing: approachRaw.split("\n").slice(0, 3).join("\n"),
  wrongKey: replaceExact(approachRaw, "APPROACH_CLASS", "CLASS"),
  empty: replaceExact(approachRaw, "reader", "\ufeff"),
  zero: replaceExact(approachRaw, "3", "0"),
  negative: replaceExact(approachRaw, "3", "-3"),
  fraction: replaceExact(approachRaw, "3", "3.1"),
  unsafe: replaceExact(approachRaw, "3", "9007199254740992"),
  uppercase: replaceExact(approachRaw, "sound", "SOUND"),
  unknownVerdict: replaceExact(approachRaw, "sound", "maybe"),
  multiline: approachRaw + "\nmore",
  control: approachRaw + "\t",
  separator: approachRaw + "\u2028forged",
};

export function runSuite(api: Api): CaseResult[] {
  const results: CaseResult[] = [];
  const expect = (id: string, cond: boolean, label: string) => results.push({ id, ok: cond, label });

  const thirdRound = (finding: ReviewFinding) =>
    api.decideRound({ riskClass: "high", cyclesUsed: 3, findings: [finding], changedFiles: CHANGED }).decision;
  for (const origin of pathOrigins) {
    for (const file of malformedPaths) {
      const finding = { ...correctness, origin, file };
      expect(`path:${origin}:${JSON.stringify(file)}`,
        api.dispositionOf(finding, CHANGED).verdict === "malformed-blocking" && thirdRound(finding) === "escalate",
        "explicit malformed paths block landing");
    }
    expect("path:omitted-" + origin, thirdRound({ ...correctness, origin, file: undefined }) === "land",
      "an omitted file remains a follow-up");
    for (const file of workflowPaths) {
      expect(`path:${origin}:${file}`, api.dispositionOf({ ...correctness, origin, file }, CHANGED).verdict === "blocking",
        "a changed workflow remains attributable");
    }
  }
  for (const origin of ["process", "pre-existing"] as const) {
    expect("path:null-" + origin, thirdRound({ ...correctness, origin, file: null }) === "land",
      "origin-based deferral permits a null file");
  }

  // ── The canonical-table mirror ────────────────────────────────────────────────────
  {
    const r = api.cycleCapForClass("low");
    expect("cap:mirror-termination", r.cap === REVIEW_CYCLE_CAPS.skip,
      "Low's cap is the canonical table's skip sentinel (0 = no re-review loop)");
  }
  {
    const rows: Array<[string, number]> = [
      ["low", REVIEW_CYCLE_CAPS.skip],
      ["low-medium", REVIEW_CYCLE_CAPS.lowMedium],
      ["medium-high", REVIEW_CYCLE_CAPS.mediumHigh],
      ["high", REVIEW_CYCLE_CAPS.high],
    ];
    const wrong = rows.filter(([cls, cap]) => api.cycleCapForClass(cls).cap !== cap);
    expect("cap:row-values", wrong.length === 0,
      `every RISK_CLASS resolves to ITS row's cap (${wrong.map(([c]) => c).join(",") || "none"} wrong)`);
  }
  {
    const r = api.cycleCapForClass("high", true);
    expect("cap:adversarial-tightens", r.cap === 2 && /tightened/.test(r.basis),
      "the adversarial bound tightens a wider class cap to 2 and says so");
  }
  {
    const r = api.cycleCapForClass("low", true);
    expect("cap:adversarial-never-widens", r.cap === REVIEW_CYCLE_CAPS.skip,
      "the adversarial bound never WIDENS a tighter class cap");
  }
  {
    const r = api.cycleCapForClass("bogus");
    expect("cap:unknown-widest", r.cap === REVIEW_CYCLE_CAPS.high && /unrecognised/.test(r.basis),
      "an unrecognised class takes the widest cap AND the basis says the class was unrecognised");
  }

  // ── (ii) scope: prose about the change's own process never blocks ────────────────
  {
    const d = api.dispositionOf(processProse, CHANGED);
    expect("scope:process-prose-non-blocking", d.verdict === "follow_up",
      `(ii) a prose-about-process finding is non-blocking (got ${d.verdict})`);
    expect("scope:process-prose-reason", /DELETION/.test(d.reason),
      "(ii) its disposition names DELETION as the resolution, not another wording round");
  }
  {
    const d = api.dispositionOf({ ...correctness, origin: "pre-existing" }, CHANGED);
    expect("scope:pre-existing-non-blocking", d.verdict === "follow_up",
      "a finding in code the change does not touch is a follow-up (origin-keyed deferral)");
  }
  {
    // The SCOPE CHECK: a finding CLAIMS the diff but cites a file this change never modifies.
    const d = api.dispositionOf({ ...correctness, file: "tortoise/sdk.py" }, CHANGED);
    expect("scope:file-not-in-diff-reclassified", d.verdict === "follow_up" && /reclassified/.test(d.reason),
      "a finding claiming the diff for an UNTOUCHED file is reclassified as pre-existing");
  }
  {
    const d = api.dispositionOf({ ...correctness, file: undefined }, CHANGED);
    expect("scope:no-file-non-blocking", d.verdict === "follow_up",
      "a diff finding that cites no file is not attributable to the change");
  }

  // ── (iii) a correctness finding still blocks ─────────────────────────────────────
  {
    const d = api.dispositionOf(correctness, CHANGED);
    expect("severity:correctness-blocks", d.verdict === "blocking",
      `(iii) a correctness finding attributable to the change still BLOCKS (got ${d.verdict})`);
    expect("severity:correctness-reason", /wrong outcome/.test(d.reason),
      "(iii) the blocking reason names the wrong outcome it is blocking for");
  }
  {
    const d = api.dispositionOf({ ...correctness, severity: "P0", outcome: "data loss: the claim store is truncated" }, CHANGED);
    expect("severity:p0-blocks", d.verdict === "blocking", "a P0 data-loss finding blocks");
  }
  {
    const d = api.dispositionOf({ ...correctness, severity: "P3" }, CHANGED);
    expect("severity:p3-non-blocking", d.verdict === "follow_up",
      "the taxonomy's lowest band (P3) is recorded, never blocking");
  }
  {
    const d = api.dispositionOf(commentPrecision, CHANGED);
    expect("severity:comment-precision-non-blocking", d.verdict === "follow_up",
      "the DMeer#1058 class (comment precision, outcome: none) is a follow-up");
  }

  // ── Fail-closed: an unstated field is never an implicit nit ──────────────────────
  {
    const d = api.dispositionOf(null as unknown as ReviewFinding, CHANGED);
    expect("failclosed:non-object", d.verdict === "malformed-blocking",
      "a non-object finding BLOCKS rather than vanishing from both lists");
  }
  {
    const d = api.dispositionOf(correctness, []);
    expect("failclosed:empty-changed-set", d.verdict === "malformed-blocking",
      "an EMPTY/UNREADABLE changed-file set makes a diff finding BLOCKING, never a silent follow-up");
  }
  {
    const d = api.dispositionOf({ ...correctness, origin: undefined }, CHANGED);
    expect("failclosed:no-origin", d.verdict === "malformed-blocking",
      "an ABSENT origin is malformed and treated as blocking (absence is not 'none')");
  }
  {
    const d = api.dispositionOf({ ...correctness, outcome: undefined }, CHANGED);
    expect("failclosed:no-outcome", d.verdict === "malformed-blocking",
      "an ABSENT outcome is malformed and treated as blocking");
  }
  {
    const d = api.dispositionOf({ ...correctness, origin: "sideways" }, CHANGED);
    expect("failclosed:unknown-origin", d.verdict === "malformed-blocking",
      "an unknown origin is malformed and treated as blocking");
  }

  // ── (v) `origin: annotation` — internal prose is non-blocking, contract text is not (#4384) ────
  // ⛔ THE RULE IS A CATEGORY, NOT A JUDGEMENT CALL, and these are the two directions of it. A
  // reviewer graded an internal comment `P2` to signal diligence and the loop re-reviewed prose for
  // six further cycles (`#4363` rounds 5-7); the fix is not "trust the reviewer's severity" but a
  // boundary the disposition applies itself.
  {
    const d = api.dispositionOf(
      { severity: "P2", origin: "annotation", file: "extensions/loop-enforcer/termination.ts", outcome: "the restated count is stale" },
      CHANGED,
    );
    expect("annotation:internal-code-non-blocking", d.verdict === "follow_up" && /DELETION/.test(d.reason),
      `(v) an internal code annotation is a follow-up resolved by DELETION, never a round (got ${d.verdict})`);
  }
  {
    // ⛔ THE OTHER DIRECTION, and it is why the class cannot simply be banned: this path is SKILL.md —
    // text an agent FOLLOWS. It stays blocking, and the twin must agree (`FIXTURES` below).
    const d = api.dispositionOf(
      { severity: "P2", origin: "annotation", file: "skills/code-review/SKILL.md", outcome: "an agent follows an instruction that no longer holds" },
      CHANGED,
    );
    expect("annotation:executable-doc-blocks", d.verdict === "blocking",
      `(v) an annotation finding in an EXECUTABLE doc still blocks (got ${d.verdict})`);
  }
  {
    const d = api.dispositionOf(
      { severity: "P2", origin: "annotation", file: "./AGENTS.md", outcome: "an operator follows a wrong rule" },
      CHANGED,
    );
    expect("annotation:root-agents-md-blocks", d.verdict === "blocking",
      `(v) a root AGENTS.md is an executable doc even spelled './'-prefixed (got ${d.verdict})`);
  }
  {
    const d = api.dispositionOf(
      { severity: "P2", origin: "annotation", file: "././skills/code-review/SKILL.md", outcome: "an agent follows a wrong rule" },
      CHANGED,
    );
    expect("annotation:normalised-dot-prefix-blocks", d.verdict === "blocking",
      `(v) repeated './' groups normalise and cannot hide an executable doc (got ${d.verdict})`);
  }
  {
    const d = api.dispositionOf(
      { severity: "P2", origin: "annotation", file: "docs/ops/fleet-liveness.md", outcome: "an operator reads a wrong state table" },
      CHANGED,
    );
    expect("annotation:docs-ops-blocks", d.verdict === "blocking",
      `(v) docs/ops/** is an operator runbook and keeps blocking force (got ${d.verdict})`);
  }
  {
    // ⛔ TRAVERSAL HYGIENE IS DECIDED BEFORE ATTRIBUTION. Normalised, this path IS an executable doc
    // (`skills/code-review/SKILL.md`), so an attribution-first implementation would grade it BLOCKING
    // and silently accept a climbing path; it is malformed instead, and malformed blocks.
    const d = api.dispositionOf(
      { severity: "P2", origin: "annotation", file: "docs/../skills/code-review/SKILL.md", outcome: "an agent follows a wrong rule" },
      CHANGED,
    );
    expect("annotation:traversal-malformed", d.verdict === "malformed-blocking" && /escapes the tree/.test(d.reason),
      `(v) a traversing path is REFUSED before attribution (got ${d.verdict})`);
  }
  {
    const d = api.dispositionOf({ severity: "P2", origin: "annotation", outcome: "none" }, CHANGED);
    expect("annotation:no-file-follow-up", d.verdict === "follow_up",
      "(v) an annotation finding that cites no file is not attributable — recorded, never applied");
  }

  {
    const research = { cycle: 10, source: "spec §4", direction: "check exit status", progress: "regression now passes" };
    const approachCheck = { cycle: 10, verdict: "sound" as const, defectClass: "partial reads",
      evidence: "the reader distinguishes failure from absence in fixture A" };
    const diagnosis = { cycle: 10, defectClass: "partial reads", cause: "failed reads reported as missing",
      source: "reader contract §2", alternative: "use a tagged result", action: "continue" as const,
      reason: "one caller still ignores the status" };
    const round = { riskClass: "high", cyclesUsed: 10, research, diagnosis, approachCheck,
      changedFiles: CHANGED, findings: [correctness], filesChanged: 1 };
    const at = (cycle: number) => ({ ...round, cyclesUsed: cycle, research: { ...research, cycle },
      approachCheck: { ...approachCheck, cycle }, diagnosis: { ...diagnosis, cycle } });
    for (const n of [3, 4, 9, 10, 11, 37]) {
      const input = at(n);
      expect(`checkpoint:continue-${n}`, api.decideRound(input).decision === "continue", "current joint proof");
      for (const key of ["diagnosis", "approachCheck", "research", "filesChanged"] as const) {
        expect(`joint:${key}-${n}`, api.decideRound({ ...input, [key]: undefined }).decision === "escalate",
          `require ${key} after ${n} completed repairs`);
      }
    }
    const reader = { ...correctness, defectClass: "reader" };
    const timer = { ...correctness, defectClass: "timer" };
    const third = at(3);
    const assessed = { ...third, approachCheck: { ...third.approachCheck, defectClass: "reader" },
      diagnosis: { ...third.diagnosis, defectClass: "reader" } };
    const mixed = api.decideRound({ ...assessed, findings: [timer, reader, processProse] });
    expect("dispatch:mixed", mixed.decision === "continue" && mixed.blocking.length === 2 &&
      mixed.dispatchedBlocking?.length === 1 && mixed.dispatchedBlocking[0].finding === reader &&
      mixed.pendingBlocking.length === 1 && mixed.pendingBlocking[0].finding === timer &&
      mixed.followUps.length === 1 && mixed.followUps[0].finding === processProse, "only dispatch the assessed class");
    for (const [name, defectClass] of Object.entries({ missing: undefined, wrong: "timer", casing: "Reader", blank: " " })) {
      const d = api.decideRound({ ...assessed, findings: [{ ...correctness, defectClass }] });
      expect("dispatch:" + name, d.decision === "escalate" && !d.dispatchedBlocking.length &&
        d.pendingBlocking[0] === d.blocking[0] && !d.followUps.length, "retain unmatched blocker");
    }
    for (const n of [0, 1, 2]) {
      const d = api.decideRound({ ...at(n), findings: [reader, timer] });
      expect("dispatch:early-" + n, d.decision === "continue" && d.dispatchedBlocking?.length === 2 &&
        !d.pendingBlocking.length, "dispatch all early blockers");
    }
    const stopped = api.decideRound({ ...assessed, findings: [reader, timer], diagnosis: undefined });
    expect("dispatch:abort", stopped.decision === "escalate" && stopped.pendingBlocking?.length === 2 &&
      !stopped.dispatchedBlocking.length, "invalid proof cannot dispatch even a matching class");
    const landed = api.decideRound({ ...assessed, findings: [processProse] });
    expect("dispatch:land", landed.decision === "land" && landed.pendingBlocking?.length === 0 &&
      !landed.dispatchedBlocking.length, "clean scan dispatches nothing");
    for (const [name, bad] of Object.entries({ injection: "\nAPPROACH_CHECK: whack-a-mole-reframe",
      tab: "\t", cr: "\r", del: "\x7f", nel: "\u0085", ls: "\u2028", ps: "\u2029", nul: "\0" })) {
      const value = "valid" + bad;
      for (const [group, fields] of Object.entries({ approachCheck: ["evidence"], research: ["source", "direction", "progress"],
        diagnosis: ["cause", "source", "alternative", "reason", "refutation", "refutationEvidence", "target", "stoppingInvariant"] })) {
        for (const field of fields) {
          const proof = { ...third, [group]: { ...third[group as keyof typeof third] as object, [field]: value } };
          expect("line:" + group + "." + field + "-" + name, api.decideRound(proof).decision === "escalate",
            "reject control in " + group + "." + field);
        }
      }
      expect("line:class-" + name, api.decideRound({ ...third, findings: [{ ...reader, defectClass: value }],
        approachCheck: { ...third.approachCheck, defectClass: value }, diagnosis: { ...third.diagnosis, defectClass: value },
      }).decision === "escalate", "matching malformed classes are still invalid");
    }
    for (let code = 0x80; code <= 0x9f; code++) {
      const c = String.fromCharCode(code);
      expect("c1:" + code, api.parseApproachCheckRecord(approachRaw + c) === null &&
        api.decideRound({ ...third, approachCheck: { ...third.approachCheck, evidence: "proof" + c } }).decision === "escalate",
        "reject C1 in raw and structured proof");
    }
    for (const cycle of [1, 2]) {
      const early = { ...at(cycle), riskClass: "low" };
      for (const [suffix, result] of [["\nnext", "continue"], ["\u009b", "escalate"], ["\r", "escalate"]] as const) {
        const value = "proof" + suffix;
        expect("early:" + cycle + "-" + suffix.charCodeAt(0), api.decideRound({ ...early,
          research: { cycle, source: value, direction: value, progress: value } }).decision === result,
          "only ordinary LF is permitted within early progress");
      }
    }
    const parsed = api.parseApproachCheckRecord(approachRaw);
    expect("record:valid", parsed?.cycle === 3 && parsed.verdict === "sound" && parsed.defectClass === "reader" &&
      parsed.evidence === "fixture: A", "preserve evidence after the first delimiter");
    for (const [name, raw] of Object.entries({ ...invalidRecords, nul: approachRaw + "\0" })) {
      expect("record:" + name, api.parseApproachCheckRecord(raw) === null, "reject " + name);
    }
    // A missing refutation would independently reject unknown verdicts and mask a broken allowlist.
    const refuted = { ...diagnosis, refutation: "the dispatch already handles every read error",
      refutationEvidence: "read matrix: 12 of 12 cases passed" };
    for (const [key, value] of Object.entries({ cycle: 9, verdict: "maybe", defectClass: "other", evidence: "  " })) {
      const d = api.decideRound({ ...round, diagnosis: refuted, findings: [{ ...correctness, defectClass: key === "defectClass" ? String(value) : "partial reads" }], approachCheck: { ...approachCheck, [key]: value } });
      expect(`reviewer:${key}`, d.decision === "escalate", `reject invalid reviewer ${key}`);
    }
    expect("joint:blank-class", api.decideRound({ ...round,
      findings: [{ ...correctness, defectClass: " " }], approachCheck: { ...approachCheck, defectClass: " " }, diagnosis: { ...diagnosis, defectClass: " " },
    }).decision === "escalate", "matching blanks cannot identify a defect class");
    const flagged = { ...round, approachCheck: { ...approachCheck, verdict: "whack-a-mole-reframe" as const } };
    const reframe = { ...diagnosis, action: "change-direction" as const, target: "reader result type",
      stoppingInvariant: "all read errors propagate in the matrix" };
    for (const [name, proof, expected] of [
      ["patch", diagnosis, "escalate"],
      ["unsupported", { ...refuted, refutationEvidence: undefined }, "escalate"],
      ["blank-evidence", { ...refuted, refutationEvidence: " " }, "escalate"],
      ["no-refutation", { ...refuted, refutation: undefined }, "escalate"],
      ["blank-refutation", { ...refuted, refutation: "" }, "escalate"],
      ["refuted", refuted, "continue"],
      ["bounded", reframe, "continue"],
      ["no-target", { ...reframe, target: undefined }, "escalate"],
      ["blank-target", { ...reframe, target: "" }, "escalate"],
      ["no-stop", { ...reframe, stoppingInvariant: undefined }, "escalate"],
      ["blank-stop", { ...reframe, stoppingInvariant: " " }, "escalate"],
      ["bad-action", { ...refuted, ...reframe, action: "retry" }, "escalate"],
    ] as const) {
      const d = api.decideRound({ ...flagged, diagnosis: proof as real.RoundInput["diagnosis"] });
      expect(`joint:${name}`, d.decision === expected, `reframe requested: ${name}`);
    }
    for (const [name, patch] of [
      ["no-target", { target: undefined }], ["blank-target", { target: " " }],
      ["no-stop", { stoppingInvariant: undefined }], ["blank-stop", { stoppingInvariant: "" }],
    ] as const) {
      expect(`joint:sound-${name}`, api.decideRound({ ...round, diagnosis: { ...reframe, ...patch } }).decision === "escalate",
        "even a voluntary change of direction must be bounded: " + name);
    }
    for (const n of [1, 2, 3, 11]) {
      const input = { ...round, cyclesUsed: n, research: undefined, approachCheck: undefined, diagnosis: undefined };
      expect(`joint:clean-${n}`, api.decideRound({ ...input, findings: [] }).decision === "land", "clean scans never need diagnosis");
      if (n < 3) expect(`joint:early-${n}`, api.decideRound(input).decision === "continue", "no early High gate");
    }
    for (const [riskClass, n, adversarial] of [
      ["low", 1, false], ["low-medium", 3, false], ["medium-high", 5, false],
      ["high", 2, true], ["medium-high", 8, true], ["low-medium", 37, true],
    ] as const) {
      const input = { ...at(n), riskClass, adversarial,
        ...(n < 3 ? { diagnosis: undefined, approachCheck: undefined } : {}) };
      expect(`checkpoint:extend-${riskClass}-${n}`, api.decideRound(input).decision === "continue",
        "a substantiated repair can continue after the initial budget");
      expect(`checkpoint:require-${riskClass}-${n}`, api.decideRound({ ...input, research: undefined }).decision === "escalate",
        "a blocker alone cannot extend a review");
    }
    for (const [key, value] of Object.entries({ cycle: 9, cause: " ", action: "stop", reason: "", defectClass: "other", source: " ", alternative: "" })) {
      const d = api.decideRound({ ...round, diagnosis: { ...diagnosis, [key]: value } });
      expect(`diagnosis:${key}`, d.decision === "escalate", `long reviews require current ${key}`);
    }
    for (const [key, value] of Object.entries({ cycle: 9, source: " ", direction: "", progress: " " })) {
      const d = api.decideRound({ ...round, research: { ...research, [key]: value } });
      expect(`checkpoint:${key}`, d.decision === "escalate", `reject stale or missing ${key}`);
    }
    for (const [i, changed] of [
      { research: undefined }, { filesChanged: 0 }, { diagnosis: undefined },
      { riskClass: "unresolved" }, { cyclesUsed: 11, research: { ...research, cycle: 11 } },
      { findings: [correctness, { ...correctness, outcome: undefined }] },
      { findings: [{ ...correctness, origin: "other" }] },
    ].entries()) {
      expect(`checkpoint:stop-${i}`, api.decideRound({ ...round, ...changed }).decision === "escalate",
        `insufficient evidence, malformed finding or tighter bound (${i})`);
    }
    const annotation = { ...correctness, origin: "annotation" };
    expect("checkpoint:comment", api.decideRound({ ...round, findings: [annotation, processProse] }).decision === "land",
      "internal wording alone never starts another cycle");
    expect("checkpoint:instruction", api.decideRound({ ...round, findings: [{ ...annotation, file: "AGENTS.md" }] }).decision === "continue",
      "wrong operating instructions remain actionable");
  }

  // ── (i) a P2-only round cannot start another round ───────────────────────────────
  {
    const d = api.decideRound({
      riskClass: "low-medium",
      cyclesUsed: 2,
      findings: [commentPrecision, { ...commentPrecision, description: "second imprecise sentence" }],
      changedFiles: CHANGED,
    });
    expect("round:p2-only-lands", d.decision === "land",
      `(i) a P2-only round does NOT start another round (got ${d.decision})`);
    expect("round:p2-only-follow-ups-filed", d.followUps.length === 2 && d.blocking.length === 0,
      "(i) both P2s are recorded as follow-ups and none is blocking");
    expect("round:p2-only-disclosure", d.disclosure === "[PROPORTIONAL] cycles=2 cap=3 blocking=0 follow-ups=<#issue,…|none>",
      "(i) the landing carries the [PROPORTIONAL] disclosure line for the PR body");
  }
  {
    const d = api.decideRound({ riskClass: "low-medium", cyclesUsed: 1, findings: [processProse], changedFiles: CHANGED });
    expect("round:process-prose-lands", d.decision === "land",
      "(ii) a round whose only finding is process prose lands instead of re-reviewing");
  }
  {
    const d = api.decideRound({ riskClass: "low-medium", cyclesUsed: 1, findings: [], changedFiles: CHANGED });
    expect("round:clean-lands", d.decision === "land" && d.disclosure === null,
      "a round with no findings at all lands, and a plain clean round carries NO [PROPORTIONAL] line");
  }

  for (const n of [0, 1, 3]) {
    const d = api.decideRound({ riskClass: "high", cyclesUsed: n,
      findings: [{ ...correctness, outcome: undefined }], changedFiles: CHANGED });
    expect(`round:malformed-${n}`, d.decision === "escalate", "never dispatch fixes on incomplete findings");
  }

  // ── (iii) continued: blocking findings keep the round alive, and never land ──────
  {
    const d = api.decideRound({ riskClass: "low-medium", cyclesUsed: 1, findings: [correctness], changedFiles: CHANGED });
    expect("round:correctness-continues", d.decision === "continue",
      "(iii) a correctness finding within the ceiling continues the loop (fix + fresh re-review)");
  }
  {
    const d = api.decideRound({ riskClass: "low-medium", cyclesUsed: 3, findings: [correctness], changedFiles: CHANGED });
    expect("round:ceiling-escalates-not-lands", d.decision === "escalate",
      "(iii) at the class's ceiling a blocking finding ESCALATES — never land");
    expect("round:ceiling-escalation-names-blocker", d.blocking.length === 1 && /NOT a landing/.test(d.reason),
      "(iii) the escalation names the blocker and states it is not a landing");
    expect("round:ceiling-no-disclosure", d.disclosure === null,
      "(iii) an escalation cannot carry the landing disclosure");
  }
  {
    const d = api.decideRound({ riskClass: "low", cyclesUsed: 1, findings: [correctness], changedFiles: CHANGED });
    expect("round:low-class-escalates-immediately", d.decision === "escalate",
      "Low cannot repeat a fix without evidence of progress");
  }
  {
    const d = api.decideRound({ riskClass: "high", cyclesUsed: 3, findings: [correctness], changedFiles: CHANGED });
    expect("round:high-needs-joint-proof", d.decision === "escalate" && d.cap === 10,
      "High keeps its class checkpoint but requires joint proof at three");
  }
  for (const cyclesUsed of [-1, NaN, 1.5, Infinity, Number.MAX_SAFE_INTEGER + 1, "1" as unknown as number]) {
    const d = api.decideRound({ riskClass: "low", cyclesUsed, findings: [], changedFiles: CHANGED });
    expect("round:invalid-cycles-" + cyclesUsed, d.decision === "escalate", "invalid cycle counts must escalate");
  }
  {
    const d = api.decideRound({ riskClass: "low-medium", cyclesUsed: 0, findings: [], changedFiles: CHANGED });
    expect("round:zero-cycles-cannot-land", d.decision === "continue",
      "a landing requires at least ONE review round — zero rounds can never land");
  }
  {
    const d = api.decideRound({
      riskClass: "high",
      cyclesUsed: 2,
      findings: [correctness],
      changedFiles: CHANGED,
      adversarial: true,
    });
    expect("round:adversarial-cap-applies", d.decision === "escalate" && d.cap === 2,
      "the adversarial bound (2) escalates at cycle 2 even though the High row allows 10");
  }

  return results;
}

async function main(): Promise<void> {
  for (const token of ["$'", "$&", "$$"]) {
    equal(replaceExact("left X right X", "X", token), "left " + token + " right X", "replaceExact preserves literal " + token);
  }
  // ── Runner ─────────────────────────────────────────────────────────────────────────
  const base = runSuite(real as unknown as Api);
  let failed = 0;
  for (const r of base) {
    if (r.ok) {
      console.log(`  ✅ [${r.id}] ${r.label}`);
    } else {
      failed++;
      console.error(`  ❌ [${r.id}] ${r.label}`);
    }
  }
  console.log(`\n${base.length - failed} passed, ${failed} failed\n`);

  // ── The DOC TWIN must agree with the module ───────────────────────────────────────
//
// `skills/code-review/references/fixer-loop.md` §L6.1 carries the same disposition as an
// inline python block, because that file is executed in whatever repo the loop runs in and
// cannot import this module. Two copies of one rule drift — the twin was written, and it
// was WRONG within the hour (a missing `verdict, reason = 'blocking', ''` initialiser made
// every attributable finding fall through as a follow-up). So the equivalence is pinned
// here: the doc's helper is EXECUTED against the same fixtures and every verdict must match
// `dispositionOf`. The expected values come from the tested module, never from the doc, so
// this cannot be forged by editing the doc.

const FIXTURES: ReviewFinding[] = [
  ...pathOrigins.flatMap(origin => [
    ...[...malformedPaths, undefined, ...workflowPaths, ".gitignore"].map(file => ({ ...correctness, origin, file })),
    { ...correctness, origin, file: ["AGENTS.md"] } as unknown as ReviewFinding,
    { ...correctness, origin, severity: "P3", outcome: { text: "lost" } } as unknown as ReviewFinding,
  ]),
  { ...correctness, origin: "pre-existing", file: null },
  { ...correctness, origin: 1 } as unknown as ReviewFinding,
  { ...correctness, severity: [] } as unknown as ReviewFinding,
  { severity: "P2", origin: "diff", file: "skills/code-review/SKILL.md", outcome: "none" },
  { severity: "P2", origin: "diff", file: "extensions/loop-enforcer/termination.ts", outcome: "silent wrong result" },
  { severity: "P1", origin: "process", file: null, outcome: "none" },
  { severity: "P1", origin: "diff", file: "tortoise/sdk.py", outcome: "data loss" },
  { severity: "P1", origin: "diff", file: "skills/code-review/SKILL.md" },
  { severity: "P0", origin: "diff", file: "extensions/loop-enforcer/termination.ts", outcome: "data loss: the store is truncated" },
  { severity: "P3", origin: "diff", file: "skills/code-review/SKILL.md", outcome: "minor wording" },
  { severity: "P2", outcome: "none" },
  // Path-normalisation shapes (#1537 review F4): the twin and the module must agree on
  // every one of these, not only on the tidy spellings.
  { severity: "P1", origin: "diff", file: "././skills/code-review/SKILL.md", outcome: "silent wrong result" },
  { severity: "P1", origin: "diff", file: "/extensions/loop-enforcer/termination.ts", outcome: "data loss" },
  { severity: "P0", origin: "diff", file: "./.github/workflows/ci.yml", outcome: "the gate stops running" },
  { severity: "P1", origin: "diff", file: "../extensions/loop-enforcer/termination.ts", outcome: "data loss" },
  // `origin: annotation` (#4384) — the twin must agree on every one of these, because the doc is
  // executed in consumer repos and a divergent copy is a second, silently different rule.
  { severity: "P2", origin: "annotation", file: "extensions/loop-enforcer/termination.ts", outcome: "the restated count is stale" },
  { severity: "P2", origin: "annotation", file: "skills/code-review/SKILL.md", outcome: "an agent follows a wrong rule" },
  { severity: "P2", origin: "annotation", file: "./AGENTS.md", outcome: "an operator follows a wrong rule" },
  { severity: "P2", origin: "annotation", file: "././skills/code-review/SKILL.md", outcome: "an agent follows a wrong rule" },
  { severity: "P2", origin: "annotation", file: "docs/ops/fleet-liveness.md", outcome: "an operator reads a wrong table" },
  { severity: "P2", origin: "annotation", file: "docs/../skills/code-review/SKILL.md", outcome: "an agent follows a wrong rule" },
  { severity: "P2", origin: "annotation", file: "extensions/loop-enforcer/termination.ts" },
  // R3 F2 — an entry the disposition cannot read must BLOCK, not vanish (the twin used to
  // `continue` past these, so they appeared in neither list).
  "not-a-dict" as unknown as ReviewFinding,
  null as unknown as ReviewFinding,
];

async function twinEquivalence(): Promise<string[]> {
  const problems: string[] = [];
  const md = readFileSync(join(HERE, "..", "..", "skills", "code-review", "references", "fixer-loop.md"), "utf-8");
  const fnStart = md.indexOf("REVIEW_JSON_PY='");
  const fnEnd = md.indexOf("# The ceiling is THIS", fnStart);
  if (fnStart < 0 || fnEnd < 0) return ["missing disposition helper"];
  const prelude = md.slice(fnStart, fnEnd);
  const parser = prelude.slice(prelude.indexOf("SCAN_INPUT_PY='"), prelude.indexOf("disposition_json() {"));
  const helper = replaceExact(prelude, parser, "");
  if (!helper.includes("verdict, reason = 'blocking', ''")) {
    problems.push("missing fail-closed disposition initializer");
  }
  const { execFileSync, spawn } = await import("node:child_process");
  const bashBlocks = [...md.matchAll(/^```bash\n([\s\S]*?)^```$/gm)];
  if (!bashBlocks.length) problems.push("missing Bash fences");
  for (const [i, [, source]] of bashBlocks.entries()) {
    if (/\[\[\s+-v\s/.test(source)) problems.push("Bash 3.2 cannot parse -v in block " + (i + 1));
    execFileSync("bash", ["-n"], { input: source });
  }
  // Exercise the actual shell entry point, including its stdin framing.
  const twin = (findings: unknown, files: readonly string[] = CHANGED, fn = helper) =>
    execFileSync("bash", ["-eu", "-c", fn + '\nIFS= read -r rows; IFS= read -r files; disposition_json "$rows" "$files"'], {
      encoding: "utf8", input: JSON.stringify(findings) + "\n" + JSON.stringify(files) + "\n",
    });
  const stdout = twin(FIXTURES);
  for (const [findings, expected] of [
    [[correctness], true],
    [[correctness, processProse], true],
    [[{ ...correctness, origin: "annotation", file: "AGENTS.md" }], true],
    [[{ ...correctness, origin: "annotation" }], false],
    [[correctness, null], false],
    [[correctness, { ...correctness, outcome: "" }], false],
  ] as const) {
    const result = twin(findings);
    if (JSON.parse(result).actionable !== expected) problems.push(`wrong checkpoint eligibility for ${JSON.stringify(findings)}`);
  }
  // A Low repair consumes the serialized Step 6 finding before any post-fix scan.
  const initial = md.match(/^SURVIVING_ISSUES_JSON='(.+)'$/m)?.[1];
  if (!initial || !JSON.parse(twin(JSON.parse(initial))).actionable) {
    problems.push("Step 6 serialization lost attribution before the first Low repair");
  }
  // Use the exact shell wrapper: Python alone misses shell expansion and quoting errors.
  const shellBlock = (heading: string) => md.split(heading)[1].split("```bash\n")[1].split("\n```")[0];
  const scan = parser + shellBlock("Store result as `PATTERN_SCAN_RAW`");
  const l2 = shellBlock("### L2 — Build FIXER_PLAN_TEXT");
  const root = mkdtempSync(join(tmpdir(), "review-loop-"));
  const baseHead = "a".repeat(40);
  const fixHead = "b".repeat(40);
  // setup-python may need its loader paths even when python3 is already on PATH.
  const pythonKeys = ["LD_LIBRARY_PATH", "DYLD_LIBRARY_PATH", "PYTHONPATH", "PYTHONHOME", "VIRTUAL_ENV", "PYTHONUSERBASE"];
  const env = {
    ...Object.fromEntries(pythonKeys.filter(key => process.env[key] !== undefined).map(key => [key, process.env[key]])),
    PATH: process.env.PATH, LC_ALL: "C.UTF-8", BAD_SEP: "a\u2028b", PR_NUMBER: "1", RISK_CLASS: "low", CLASS_BOUND: "0",
    SKIP_LOOP: "false", FIXER_ENABLED: "true", WORKTREE_CREATED: "false", WORKTREE_PATH: "fixture",
    HEAD_SHA: baseHead, FIX_HEAD: baseHead, REVIEWED_HEAD: baseHead, ALLOWLIST_JSON: JSON.stringify(CHANGED),
    SURVIVING_ISSUES_JSON: initial ?? "[]",
  };
  const gitFixture = [
    'git() { test "$3" = rev-parse && echo "$HEAD_SHA"; }',
    'gh() { if [ "$1 $2 $3" = "api graphql --paginate" ]; then echo "${ALL_COMMITS-}"; return; fi',
    'case "$2" in diff) printf "%s\\n" "${PR_DIFF_FILES-AGENTS.md}"; test "${DIFF_FAIL-0}" = 0; return ;; esac',
    'case "$5" in commits) echo "${PR_COMMITS-}" ;; state) echo "${STATE-OPEN}" ;; headRefOid) echo "${LIVE_SHA-$HEAD_SHA}" ;; *) return 1 ;; esac; }',
  ].join("\n");
  const replayIn = (cwd: string) => (body: string, patch: Record<string, string> = {}) =>
    new Promise<string>((resolve, reject) => {
      const script = join(cwd, "replay.sh");
      writeFileSync(script, "set -eu\n" + gitFixture + "\n" + body + "\n");
      const child = spawn("bash", [script], { cwd, env: { ...env, ...patch }, stdio: ["ignore", "pipe", "pipe"] });
      let out = "", err = "";
      child.stdout.setEncoding("utf8").on("data", chunk => { out += chunk; });
      child.stderr.setEncoding("utf8").on("data", chunk => { err += chunk; });
      child.on("error", reject);
      child.on("close", (status, signal) => {
        if (status === 0) resolve(out.trim());
        else reject(new Error(`bash exited ${status ?? signal}: ${err}\n${out.slice(-500)}`));
      });
    });
  const replay = (body: string, patch?: Record<string, string>) =>
    replayIn(mkdtempSync(join(root, "case-")))(body, patch);
  const flat = "severity: P1\norigin: diff\nfile: AGENTS.md\noutcome: loses work\nlocation: AGENTS.md:1\ndescription: can't save\ndefect_class: reader";
  const issue = "ISSUE:\n  " + flat.replaceAll("\n", "\n  ");
  const other = replaceExact(replaceExact(issue, "reader", "timer"), "can't save", "timer broken");
  const setup = shellBlock("## Pre-loop setup");
  const guard = setup.slice(0, setup.indexOf("SKIP_LOOP=false"));
  const initialize = shellBlock("## Initialize");
  const init = guard + prelude.slice(0, prelude.indexOf("disposition_json() {")) + initialize;
  const l0 = shellBlock("## L0 — Disposition");
  const research = shellBlock("**Before each fix**");
  const clear = shellBlock("Clear it before the next scan.");
  const l4 = shellBlock("### L4 — Detect changes");
  const push = shellBlock("### L5 — Push");
  const count = shellBlock("### L6 — Update count");
  const disposition = shellBlock("### L6.1 — Finding disposition");
  const totals = shellBlock("Append this cycle's counts");
  const detect = shellBlock("Fingerprint stall detection (all multi-field");
  const progress = shellBlock("### L7 — Update surviving issues");
  const log = shellBlock("Preserve L6 stops.");
  const cleanup = shellBlock("## Post-loop");
  const post = shellBlock("**Cycle-status YAML**");
  const loop = (...steps: string[]) => ["while true; do", ...steps, "break", "done"].join("\n");
  const mutate = replaceExact;
  const mutateAll = (body: string, from: string, to: string) => {
    const count = body.split(from).length - 1;
    ok(count > 0 && !to.includes(from));
    for (let i = 0; i < count; i++) body = replaceExact(body, from, to);
    return body;
  };
  type Pair = (name: string, correct: boolean, bypassed: boolean) => void;
  // Stateful replays (a Git history or an append-only audit) run in order
  // within a task. Only the worker owns its directory and diagnostics.
  const tasks: Array<() => Promise<{ controls: number; errors: string[] }>> = [];
  const group = (name: string, run: (paired: Pair, problems: string[], cwd: string) => Promise<void>) => {
    tasks.push(async () => {
      let controls = 0;
      const errors: string[] = [];
      const paired: Pair = (label, correct, bypassed) => {
        if (!correct || !bypassed) errors.push(label + (correct ? " mutant survived" : " failed"));
        else controls++;
      };
      try {
        await run(paired, errors, mkdtempSync(join(root, "group-")));
      } catch (error) {
        errors.push(name + ": " + (error instanceof Error ? error.stack : String(error)));
      }
      return { controls, errors };
    });
  };
  try {
    const reviewed = 'SCAN_SCOPE=full-diff SCAN_VERIFIED_HEAD="$REVIEWED_HEAD"';
    const start = async (step = l0, findings = env.SURVIVING_ISSUES_JSON) =>
      await replay([init, helper, step, 'echo "$LANDED/$SKIP_LOOP/$CYCLE/$EXIT_REASON/$ACTIONABLE"'].join("\n"),
        { SURVIVING_ISSUES_JSON: findings });
    const keepBom = mutate(helper, "\\ufeff", "");
    group("initial disposition", async (paired, problems) => {
      paired("L0 landing", await start(l0, "[]") === "1/true/0/clean/false",
        (await start(mutate(l0, "\n    LANDED=1", "\n    :"), "[]")).startsWith("0/"));
      const moved = async (step: string) => replay([init, helper, step, 'echo "$LANDED/$EXIT_REASON"'].join("\n"),
        { LIVE_SHA: fixHead, SURVIVING_ISSUES_JSON: "[]" });
      paired("L0 head changed", await moved(l0) === "0/git-error",
        await moved(mutate(l0, 'verify_heads "${REVIEWED_HEAD:-}"', "true")) === "1/clean");
      if (await start() !== "0/false/0//true" || await start(l0, JSON.stringify([processProse])) !== "1/true/0/proportional-capped/false") {
        problems.push("L0 lost a Low blocker or spent a cycle on a follow-up");
      }
      const checkout = shellBlock("Create a repair checkout");
      const piped = mutate(mutate(setup,
        'if DIFF_FILES=$(gh pr diff "$PR_NUMBER" --name-only); then\n  ALLOWLIST_JSON=$(python3',
        'if ALLOWLIST_JSON=$(gh pr diff "$PR_NUMBER" --name-only | python3'),
        '" <<< "$DIFF_FILES") || ALLOWLIST_JSON=\'[]\'', '"); then :');
      // Isolate a failed allowlist fetch from the review's own diff coverage.
      const partial = async (step: string, reReview: string) => (await replay([
        'gh() { case "$2" in diff) echo other.ts; return 1 ;; view) if [ "$5" = headRefOid ]; then echo "$HEAD_SHA"; fi ;; esac; }',
        step, init, reviewed, l0,
        'echo "$EXIT_REASON/$SKIP_LOOP/$LANDED"', 'echo "$FOLLOW_UPS_JSON"', 'echo "$SURVIVING_ISSUES_JSON"',
      ].join("\n"), { RE_REVIEW: reReview })).split("\n");
      for (const reReview of ["false", "true"]) {
        const [result, followUps, surviving] = await partial(setup, reReview);
        const [bypass, demoted, remaining] = await partial(piped, reReview);
        paired("partial diff RE_REVIEW=" + reReview,
          result === "git-error/true/0" && followUps === "[]" && surviving === env.SURVIVING_ISSUES_JSON,
          bypass === "proportional-capped/true/1" && JSON.parse(demoted)[0]?.severity === "P1" && remaining === "[]");
      }
      const occupied = async (step: string, severity: string) => replay([
        'gh() { case "$2" in diff) echo AGENTS.md ;; view) case "${5:-}" in commits) echo "${PR_COMMITS-}" ;; *) echo "$HEAD_SHA" ;; esac ;; esac; }',
        "git() { echo checkout; return 128; }", setup, init, l0, step,
        'echo "$LANDED/$EXIT_REASON"',
      ].join("\n"), { SURVIVING_ISSUES_JSON: JSON.stringify([{ ...correctness, file: "AGENTS.md", severity }]) });
      paired("follow-up needs no checkout", await occupied(checkout, "P3") === "1/proportional-capped" &&
        await occupied(checkout, "P1") === "checkout\n0/git-error",
        (await occupied(mutate(checkout, '[ "$SKIP_LOOP" != true ] && [ "$ACTIONABLE" = true ]', "true"), "P3")).includes("checkout"));
    });

    const fields = approachRaw.split("\n").map(line => line.replace(/^(\w+): (.*)$/, "$1='$2'"));
    const reconcile = async (inputs: string[], initialize = init, record = approachRaw) => replay([initialize, ...inputs, "reconcile_review",
      'echo "${APPROACH_CHECK:-missing}/${APPROACH_EVIDENCE:-}/${APPROACH_CHECK_RAW-unset}"'].join("\n"), { RAW: record });
    const raw = 'APPROACH_CHECK_RAW="$RAW"';
    group("review fields", async (paired, problems) => {
      paired("raw review presence", await reconcile([raw]) === "sound/fixture: A/unset" &&
        await reconcile([raw], init, "") === "invalid//unset" && await reconcile([]) === "missing//unset",
        await reconcile([raw], mutate(init, "${APPROACH_CHECK_RAW+x}", "${APPROACH_CHECK_RAW:-}"), "") === "missing//unset");
      for (const input of [[raw], fields, [raw, ...fields]]) {
        if (await reconcile(input) !== "sound/fixture: A/unset") problems.push("L6 lost a matching review");
      }
      for (let mask = 1; mask < 15; mask++) {
        const partial = fields.filter((_, i) => mask & (1 << i));
        for (const input of [partial, [raw, ...partial]]) {
          if (await reconcile(input) !== "invalid//unset") problems.push("accepted partial reviewer fields " + mask);
        }
      }
      paired("partial review plus raw", await reconcile([raw, fields[0]]) === "invalid//unset",
        await reconcile([raw, fields[0]], mutate(init, "supplied_count == 4", "supplied_count > 0")) === "sound/fixture: A/unset");
      for (const field of fields) {
        const inputs = [raw, ...fields, field.split("=")[0] + "=conflict"];
        paired("review conflict " + field, await reconcile(inputs) === "invalid//unset",
          await reconcile(inputs, mutate(init, "fields.get(k) !== process.env[k]", "false")) === "sound/fixture: A/unset");
      }
    });

    const proof = [
      "CYCLE=$N LOOP_CYCLES=$N RESEARCH_CYCLE=$N CYCLE_FILE_COUNT=1 ACTIONABLE=true",
      "RESEARCH_SOURCE=spec RESEARCH_DIRECTION=repair PROGRESS_EVIDENCE=improved",
      "APPROACH_CYCLE=$N APPROACH_CLASS=reader APPROACH_EVIDENCE=structure APPROACH_CHECK=sound",
      "DIAGNOSIS_CYCLE=$N DIAGNOSIS_CLASS=reader DIAGNOSIS_SOURCE=contract DIAGNOSIS_ALTERNATIVE=tagged",
      "DIAGNOSIS_CAUSE=ignored DIAGNOSIS_REASON=propagate DIAGNOSIS_ACTION=continue",
    ].join("\n");
    const gate = async (n: number, change: string, fence = CANONICAL_L1_FENCE, validator = CANONICAL_JOINT_VALIDATOR, value = "") =>
      await replay([init, validator, proof, change, loop(fence, "echo continue; exit"),
        'test "$CYCLE" = "$LOOP_CYCLES" && test "$PENDING_ISSUES_JSON" = "$SURVIVING_ISSUES_JSON" && echo escalate'].join("\n"),
      { N: String(n), VALUE: value, SURVIVING_ISSUES_JSON: '[{"defect_class":"reader"}]' });
    group("repair eligibility", async (paired) => {
      const first = "unset RESEARCH_CYCLE RESEARCH_SOURCE RESEARCH_DIRECTION PROGRESS_EVIDENCE CYCLE_FILE_COUNT";
      paired("Low first repair", await gate(0, first) === "continue",
        await gate(0, first, mutate(CANONICAL_L1_FENCE, "CYCLE == 1 || ", "")) === "escalate");
      const weakEarly = mutate(CANONICAL_L1_FENCE, "!v.trim() || ", "");
      const weakJoint = mutate(CANONICAL_JOINT_VALIDATOR, "s.trim().length", "s.length");
      for (const n of [1, 2, 3, 4]) {
        for (const blank of ["\ufeff", "\u00a0"]) {
          for (const key of ["RESEARCH_SOURCE", "RESEARCH_DIRECTION", "PROGRESS_EVIDENCE"]) {
            const change = key + '="$VALUE"';
            const decision = real.decideRound({
              riskClass: "low", cyclesUsed: n, filesChanged: 1, changedFiles: CHANGED,
              findings: [{ ...correctness, defectClass: "reader" }],
              research: { cycle: n, source: key === "RESEARCH_SOURCE" ? blank : "spec",
                direction: key === "RESEARCH_DIRECTION" ? blank : "repair", progress: key === "PROGRESS_EVIDENCE" ? blank : "improved" },
              approachCheck: { cycle: n, defectClass: "reader", verdict: "sound", evidence: "structure" },
              diagnosis: { cycle: n, defectClass: "reader", source: "contract", alternative: "tagged",
                cause: "ignored", reason: "propagate", action: "continue" },
            }).decision;
            paired("C.UTF-8 cycle " + (n + 1) + " " + key + " U+" + blank.charCodeAt(0).toString(16),
              decision === "escalate" && await gate(n, change, undefined, undefined, blank) === decision,
              await gate(n, change, n < 3 ? weakEarly : undefined, n < 3 ? undefined : weakJoint, blank) === "continue");
          }
        }
      }
      for (const n of [1, 2]) {
        const change = 'RESEARCH_SOURCE="$VALUE" RESEARCH_DIRECTION="$VALUE" PROGRESS_EVIDENCE="$VALUE"';
        paired("early LF " + n, await gate(n, change, undefined, undefined, "a\nb") === "continue",
          await gate(n, change, mutate(CANONICAL_L1_FENCE, "\\u0009", "\\u000a"), undefined, "a\nb") === "escalate");
      }
      const preFix = async (value: string, block = research) => replay([init, "CYCLE=1", 'RESEARCH_SOURCE="$VALUE" RESEARCH_DIRECTION=plan',
        loop(block, "echo allowed"), 'echo "$EXIT_REASON"'].join("\n"), { VALUE: value });
      for (const blank of ["\ufeff", "\u00a0"]) {
        paired("pre-fix trim", await preFix(blank) === "tool-unavailable", await preFix(blank, mutate(research, "!v.trim()", "!v")) === "allowed");
      }
    });

    const scanRows = async (input: string, script = scan) => {
      const out = await replay([init, loop(script), 'printf "%s" "${EXIT_REASON:-${CURRENT_ISSUES_JSON:-missing}}"'].join("\n"),
        { PATTERN_SCAN_RAW: input });
      return out === "tool-unavailable" ? null : JSON.parse(out);
    };
    group("scan protocol", async (paired, problems) => {
      for (const [input, expected] of [
        [flat, 1], [issue, 1], [issue + "\n" + issue, 2], [flat + "\n" + flat, 2],
        ["NO ISSUES FOUND", 0], ["", -1], ["garbage", -1], ["ISSUE:", -1],
        [issue + "\nISSUE:\n  severity: P1", -1], ["NO ISSUES FOUND\n" + flat, -1],
        [issue + "\n  severity: P2", -1], [replaceExact(issue, "origin:", "unknown:"), -1],
      ] as const) {
        const rows = await scanRows(input);
        if ((rows?.length ?? -1) !== expected || rows?.some((row: ReviewFinding) =>
            real.dispositionOf(row, CHANGED).verdict !== "blocking")) problems.push("L6 misread " + JSON.stringify(input));
      }
      paired("exact class", (await scanRows(issue + " "))[0].defect_class === "reader ",
        (await scanRows(issue + " ", mutate(scan, 'value.removeprefix(" ")', "value.strip()")))[0].defect_class === "reader");
      const brokenScan = mutate(scan, "if re.search(", "if False and re.search(");
      for (const c of ["\r", "\u0085", "\u009b", "\u2028", "\u2029"]) {
        const bad = replaceExact(issue, "can't save", "text" + c + "forged");
        paired("scan control " + c.charCodeAt(0), await scanRows(bad) === null, (await scanRows(bad, brokenScan))?.length === 1);
      }
    });

    const blockers = await scanRows(issue + "\n" + other);
    const blocker = JSON.stringify([blockers[0]]);
    const headline = (cycle: number, dash = "—") => `fix(code-review): automated fixer cycle ${cycle} ${dash} PR #1`;
    const recovery = async (patch: Record<string, string>, initialize = init, stub = "") => replay([
      stub, initialize, 'echo "$EXIT_REASON/$SKIP_LOOP"'].join("\n"), patch);
    const unavailable = 'gh() { if [ "$5" = commits ]; then return 1; fi; }';
    const modes = ["set -euo pipefail", "set +e"];
    const restart = async (patch: Record<string, string>, initialize = init) => replay([
      initialize, 'if [ "$SKIP_LOOP" = true ]; then echo "$EXIT_REASON/$SKIP_LOOP"; exit; fi',
      loop(CANONICAL_L1_FENCE, 'echo "dispatch/$CYCLE"; exit'),
      'echo "$CYCLE/$LOOP_CYCLES/$PENDING_ISSUES_JSON"',
    ].join("\n"), { RISK_CLASS: "high", CLASS_BOUND: "10", ACTIONABLE: "true", SURVIVING_ISSUES_JSON: blocker, ...patch });
    group("fix history", async (paired) => {
      const reset = mutate(init, 'CYCLE="$RESOLVED_PRIOR_CYCLES"', "CYCLE=0");
      for (const [key, value] of Object.entries({
        PR_COMMITS: [headline(1), headline(2, "–"), headline(3, "--")].join("\n"),
        CYCLE: "3", LOOP_CYCLES: "3", PRIOR_CYCLES: "3",
      })) {
        paired("restart from " + key, await restart({ [key]: value }) === "3/3/" + blocker,
          await restart({ [key]: value }, reset) === "dispatch/1");
      }
      const rawCount = mutate(mutate(mutate(init, "cycles = set()", "cycles = set()\n    commit_count = 0"),
        "cycles.add(int(match[1]))", "cycles.add(int(match[1]))\n            commit_count += 1"), "len(cycles)", "commit_count");
      for (const [name, commits] of [
        ["split repair", [headline(1), headline(1), headline(1)]],
        ["repeated fixer numbers", [headline(1), headline(1, "-"), headline(1, "--")]],
      ] as const) {
        const repeated = { PR_COMMITS: commits.join("\n"), CYCLE: "", LOOP_CYCLES: "", PRIOR_CYCLES: "" };
        paired(name, await restart(repeated) === "dispatch/2", await restart(repeated, rawCount) === "3/3/" + blocker);
      }
      const sparse = { CYCLE: "1", PRIOR_CYCLES: "2", PR_COMMITS: [headline(3), headline(9) + "0", "other"].join("\n") };
      paired("highest matching fixer number", await restart(sparse) === "3/3/" + blocker,
        await restart(sparse, mutate(init, "max(cycles, default=0), ", "")) === "dispatch/3");
    });

    group("initial handoff", async (paired) => {
      const carry = async (initialize: string, step: string) => replay([initialize, helper, step,
        'echo "$LANDED/$ACTIONABLE/$SURVIVING_ISSUES_JSON"'].join("\n"), {
        RE_REVIEW: "false", SURVIVING_ISSUES_JSON: "[]", PENDING_ISSUES_JSON: blocker, SCAN_SCOPE: "full-diff", SCAN_VERIFIED_HEAD: baseHead,
      });
      const carried = await carry(init, l0);
      const keptBlocker = carried.startsWith("0/false/") && isDeepStrictEqual(JSON.parse(carried.slice("0/false/".length)), [blockers[0]]);
      paired("pending across initialization", keptBlocker,
        await carry(mutate(init, 'PENDING_ISSUES_JSON="$recovered_pending"', "PENDING_ISSUES_JSON='[]'"), l0) === "1/false/[]");
      paired("pending into L0", keptBlocker,
        await carry(init, mutate(l0, '"${PENDING_ISSUES_JSON-[]}"', '"[]"')) === "1/false/[]");
      const followUp = async (step: string) => JSON.parse(await replay([init, helper, step, 'echo "$FOLLOW_UPS_JSON"'].join("\n"),
        { SURVIVING_ISSUES_JSON: "[]", FOLLOW_UPS_JSON: JSON.stringify([processProse]) }));
      paired("follow-ups into L0", isDeepStrictEqual(await followUp(l0), [processProse]),
        (await followUp(mutate(l0, '"${FOLLOW_UPS_JSON-[]}"', '"[]"'))).length === 0);
      paired("history unavailable", await recovery({}, init, unavailable) === "git-error/true",
        await recovery({}, mutate(init, 'EXIT_REASON="git-error"; SKIP_LOOP=true', ":"), unavailable) === "/false");
      const handoff = async (mode: string, payload: string, initialize = init) => replay([
        mode, payload, initialize, helper, l0, 'echo "$EXIT_REASON/$SKIP_LOOP/$LANDED/$CYCLE/$LOOP_CYCLES"',
      ].join("\n"), { CYCLE: "3", LOOP_CYCLES: "3" });
      const missing = "set +e; set +u; unset SURVIVING_ISSUES_JSON";
      const stopped = "tool-unavailable/true/0/3/3";
      const clean = "clean/true/1/3/3";
      paired("missing Step 6 payload", await handoff(missing, "") === stopped &&
        await handoff(missing, 'SURVIVING_ISSUES_JSON="[]"') === clean,
        await handoff(missing, "", mutate(init, "${SURVIVING_ISSUES_JSON-}", "${SURVIVING_ISSUES_JSON-[]}") + '\nSURVIVING_ISSUES_JSON="[]"') === clean);
      paired("malformed Step 6 row reaches disposition", await start(l0, "[null]") === "0/false/0//false",
        await start(mutate(l0, '"$SURVIVING_ISSUES_JSON"', '"[]"'), "[null]") === "1/true/0/clean/false");
      for (const mode of modes) {
        const empty = 'SURVIVING_ISSUES_JSON=""';
        const invalid = `SURVIVING_ISSUES_JSON='[{"severity":NaN}]'`;
        paired("empty Step 6 payload " + mode, await handoff(mode, empty) === stopped,
          await handoff(mode, empty, mutate(init, "${SURVIVING_ISSUES_JSON-}", "${SURVIVING_ISSUES_JSON:-[]}") + '\nSURVIVING_ISSUES_JSON="[]"') === clean);
        paired("non-JSON Step 6 constant " + mode, await handoff(mode, invalid) === stopped,
          await recovery({}, mutate(init, "valid_findings(surviving, scan=True)", "[]"), mode + "\n" + invalid) === "/false");
      }
    });

    group("interrupted initialization", async (paired) => {
      // Two recorded commits plus a completed no-op still require proof for cycle four.
      for (const mode of modes) {
        for (const [name, fault, reason] of [
          ["history", unavailable, "git-error"],
          ["pre-loop", "DIFF_FAIL=1\n" + setup, "git-error"],
          ["pending", "PENDING_ISSUES_JSON='['", "tool-unavailable"],
          ["surviving", "SURVIVING_ISSUES_JSON='['", "tool-unavailable"],
          ["non-list", "SURVIVING_ISSUES_JSON='{}'", "tool-unavailable"],
        ]) {
          const retry = async (first: string) => replay([
            mode, "CYCLE=3 LOOP_CYCLES=3 RESOLVED_PRIOR_CYCLES=3 FIXER_ISSUES_BEFORE=7",
            fault, first, 'echo "$EXIT_REASON/$SKIP_LOOP/$CYCLE/$LOOP_CYCLES/$RESOLVED_PRIOR_CYCLES/$FIXER_ISSUES_BEFORE"',
            // Repair rejected Step 6 input explicitly before testing the counter on retry.
            name === "surviving" || name === "non-list"
              ? 'test "${UNRECONCILED_INPUTS[0]-}" = "J$SURVIVING_ISSUES_JSON" && UNRECONCILED_INPUTS=("J$ROWS")' : "",
            gitFixture, 'SKIP_LOOP=false ACTIONABLE=true PENDING_ISSUES_JSON="[]" SURVIVING_ISSUES_JSON="$ROWS"',
            init, 'echo "$CYCLE/$FIXER_ISSUES_BEFORE"', loop(CANONICAL_L1_FENCE, "echo dispatch"), 'echo "$EXIT_REASON"',
          ].join("\n"), { RISK_CLASS: "high", CLASS_BOUND: "10", PR_COMMITS: [headline(1), headline(2)].join("\n"), ROWS: blocker });
          paired("failed initialization " + name + mode, await retry(init) === reason + "/true/3/3/3/7\n3/1\ncycle-cap",
            await retry(init + "\nCYCLE=0 LOOP_CYCLES=0") === reason + "/true/0/0/3/7\n2/1\ndispatch");
        }
      }
    });

    group("history pagination and validation", async (paired) => {
      const page = Array(100).fill("other").join("\n");
      const history = { PR_COMMITS: page, ALL_COMMITS: [page, headline(1), headline(2), headline(3)].join("\n") };
      paired("fixers beyond first page", await restart(history) === "3/3/" + blocker,
        await restart(history, mutate(init, "-ge 100", "-gt 100")) === "dispatch/1");
      const blankLast = page.slice(0, -"other".length);
      const blankHistory = { PR_COMMITS: blankLast, ALL_COMMITS: [blankLast, headline(3)].join("\n") };
      paired("empty headline at page boundary", await restart(blankHistory) === "3/3/" + blocker,
        await restart(blankHistory, mutate(init, " && printf .", "")) === "dispatch/1");
      const prefixCheck = init.split("\n").find(line => line.includes("b.startswith("))!;
      paired("inconsistent history pages", await recovery({ PR_COMMITS: page }) === "git-error/true",
        await recovery({ PR_COMMITS: page }, mutate(init, prefixCheck, ":")) === "/false");
      const firstPage = replaceExact(page, "other", headline(3));
      const folded = { PR_COMMITS: firstPage, ALL_COMMITS: replaceExact(firstPage, "fix(", "Fix(") + "\nother" };
      const insensitive = mutate(init, prefixCheck,
        '[[ "$all" == "$PR_COMMIT_LINES" || "$all" == "$PR_COMMIT_LINES"$\'\\n\'* ]] || return 1');
      paired("history prefix under nocasematch", await restart(folded, "shopt -s nocasematch\n" + init) === "git-error/true",
        await restart(folded, "shopt -s nocasematch\n" + insensitive) === "dispatch/1");
      for (const key of ["PENDING_ISSUES_JSON", "FOLLOW_UPS_JSON"]) {
        const state = 'echo "$EXIT_REASON/$SKIP_LOOP/$LANDED"';
        const blank = async (initialize: string, step: string) => replay([initialize, state, helper, step, state].join("\n"),
          { [key]: "", SURVIVING_ISSUES_JSON: "[]" });
        const defaultEmpty = (body: string) => mutateAll(body, key + "-[]", key + ":-[]");
        paired("empty inherited " + key, await blank(init, l0) === "tool-unavailable/true/0\ntool-unavailable/true/0",
          await blank(defaultEmpty(init), defaultEmpty(l0)) === "/false/0\nclean/true/1");
      }
      for (const [key, value] of Object.entries({ PRIOR_CYCLES: "abc", CYCLE: "01", LOOP_CYCLES: "-1",
        PR_NUMBER: "0", PENDING_ISSUES_JSON: "{}", FOLLOW_UPS_JSON: "{}" })) {
        paired("invalid inherited " + key, await recovery({ [key]: value }) === "tool-unavailable/true",
          await recovery({ [key]: value }, mutateAll(init, 'EXIT_REASON="tool-unavailable"; SKIP_LOOP=true', ":")) === "/false");
      }
      const truncated = { PENDING_ISSUES_JSON: "[" };
      paired("truncated pending JSON", await recovery(truncated) === "tool-unavailable/true",
        await recovery(truncated, mutate(init, "valid_findings(pending)", "[]")) === "/false");
      const nonJson = { PENDING_ISSUES_JSON: '[{"severity":NaN}]' };
      paired("non-JSON constant", await recovery(nonJson) === "tool-unavailable/true",
        await recovery(nonJson, mutate(init, "valid_findings(pending)", "[]")) === "/false");
      const nonObject = { FOLLOW_UPS_JSON: "[null]" };
      paired("non-object follow-up", await recovery(nonObject) === "tool-unavailable/true",
        await recovery(nonObject, mutate(init, "isinstance(row, dict)", "True")) === "/false");
      const overflow = { PRIOR_CYCLES: "9223372036854775807" };
      paired("cycle increment overflow", await recovery(overflow) === "tool-unavailable/true",
        await recovery(overflow, mutate(init, "completed >=", "completed >")) === "/false");
    });

    group("matching pending findings", async (paired) => {
      const pending = async (name: string, prior: object[], fresh: object[], remaining: object[], mutant: string) => {
        const run = async (fn: string) => JSON.parse(await replay([fn, 'disposition_json "$FRESH" "$ALLOWLIST_JSON" "$PRIOR"'].join("\n"),
          { FRESH: JSON.stringify(fresh), PRIOR: JSON.stringify(prior), ALLOWLIST_JSON: JSON.stringify([...CHANGED, "a.ts", "b.ts"]) }));
        const matches = ({ actionable, blocking }: { actionable: boolean; blocking: Record<string, unknown>[] }) =>
          actionable === (remaining.length === 0) &&
          isDeepStrictEqual(blocking.slice(0, fresh.length).map(({ disposition: _disposition, disposition_reason: _reason, ...row }) => row), fresh) &&
          isDeepStrictEqual(blocking.slice(fresh.length), remaining);
        paired("pending " + name, matches(await run(helper)), !matches(await run(mutant)));
      };
      const a = { ...blockers[0], description: "desc A" };
      const b = { ...a, description: "desc B" };
      const p2 = { ...a, severity: "P2" };
      const annotation = { ...a, origin: "annotation" };
      const upper = { ...a, defect_class: "Reader" };
      const unknown = { ...a };
      delete unknown.defect_class;
      const different = { ...b, defect_class: "timer" };
      await pending("severity", [a, p2], [p2], [a],
        mutate(helper, "or str(old.get('severity'))", "or False and str(old.get('severity'))"));
      await pending("origin", [a], [annotation], [a],
        mutate(helper, "or str(old.get('origin'))", "or False and str(old.get('origin'))"));
      await pending("class case", [upper, a], [a], [upper],
        mutate(helper, "old_class == cur_class", "old_class.lower() == cur_class.lower()"));
      await pending("duplicate", [a, a], [a], [a],
        mutate(helper, "add_edge(f_node[idx], sink, 0, 1)", "add_edge(f_node[idx], sink, 0, 2)"));
      const skipExact = mutate(mutate(helper, "'row', 6", "'citation', 4"), "'description', 5", "'citation', 4");
      await pending("description", [a, b], [b], [a], skipExact);
      await pending("non-identical description", [a, { ...b, suggestion: "old" }], [b], [a],
        mutate(helper, "'description', 5", "'citation', 4"));
      await pending("empty scan", [a, b], [], [a, b], mutate(helper, "if idx not in matched_prior:",
        "if idx not in matched_prior and not any(pending_matches(old, cur) for cur in unmatched):"));
      const reversed = mutate(helper, "'description', 2", "'description', 7");
      await pending("reserve classified match", [unknown, a], [a], [unknown], reversed);
      await pending("remaining class", [unknown, a], [a, different], [], reversed);
      const ambiguous = { ...unknown, description: "prior" };
      await pending("ambiguous class", [ambiguous], [a, different], [ambiguous],
        mutate(helper, "elif len(exact) > 1:\n                    exact_ambiguous = True",
          "elif False:\n                    exact_ambiguous = True"));
      const ignoreClasses = mutate(helper, " and len({fresh[f_idx].get('defect_class') for f_idx in descriptions}) > 1", " and False");
      await pending("ambiguous exact description", [unknown], [a, upper], [unknown], ignoreClasses);
      await pending("ambiguous exact description reversed", [unknown], [upper, a], [unknown], ignoreClasses);
      const upperB = { ...upper, description: "desc B" };
      const skipUnknownDesc = mutate(helper, "descriptions = [f_idx for f_idx in exact if exact_description(old, fresh[f_idx])]", "descriptions = []");
      await pending("unique description", [unknown], [a, upperB], [], skipUnknownDesc);
      await pending("unique description reversed", [unknown], [upperB, a], [], skipUnknownDesc);
      await pending("same-class exact duplicates", [unknown], [a, a], [],
        mutate(helper, "if len(descriptions) > 1 and len({fresh[f_idx].get('defect_class') for f_idx in descriptions}) > 1:",
          "if len(descriptions) > 1:"));
      const empty = { ...unknown, description: "" };
      const emptyA = { ...a, description: "" };
      await pending("empty description", [empty], [emptyA, emptyA], [empty],
        mutate(helper, "bool(old.get('description')) and ", ""));
      const malformed = { ...a, defect_class: [] };
      await pending("non-string prior class", [malformed], [a], [malformed],
        mutate(helper, "old_class is not None", "False"));
      await pending("non-string fresh class", [unknown], [{ ...a, defect_class: ["reader"] }], [unknown],
        mutate(helper, "cur_class is not None", "False"));
      const line = { ...a, file: "a.ts", location: "a.ts:50" };
      const movedLine = { ...line, location: "a.ts:51" };
      const exactOnly = mutate(helper, "exact_loc=False", "exact_loc=True");
      for (const [from, to] of [
        ["a.ts:50", "a.ts:51"], ["a.ts:50-55", "a.ts:52-57"], ["a.ts:50:4", "a.ts:51:4"],
        ["a.ts:50", "./a.ts:51"], ["a.ts:L50:2-L55:4", "a.ts:L52:2-L57:4"],
      ]) {
        await pending("shift to " + to, [{ ...line, location: from }], [{ ...line, location: to }], [], exactOnly);
      }
      const untyped = { ...unknown, file: line.file, location: "a.ts:49" };
      const acceptUnforcedMove = mutate(helper, " and scc[p_node[p_idx]] != scc[f_node[f_idx]]", "");
      for (const priors of [[line, line], [untyped, line], [line, untyped]]) {
        await pending("competing shifts " + priors.map(p => p.location), priors, [movedLine], priors, acceptUnforcedMove);
      }
      const otherLine = { ...line, location: "a.ts:52" };
      await pending("two fresh shifts", [line], [movedLine, otherLine], [line], acceptUnforcedMove);
      const atLine = { ...untyped, location: line.location };
      const ignoreExactMoveGuard = mutate(helper, "if not exact_ambiguous and len(exact) <= 1:", "if True:");
      for (const description of [line.description, "reworded"]) {
        const exact = { ...line, description };
        await pending("shift with exact ambiguity " + description, [atLine], [exact, { ...exact, defect_class: "writer" }, movedLine],
          [atLine], ignoreExactMoveGuard);
      }
      await pending("exact match reserved", [line, movedLine], [movedLine], [line],
        mutate(helper, "fresh_idx = [idx for idx in range(len(fresh)) if idx not in used]",
          "fresh_idx = list(range(len(fresh)))"));
      // R32 permutation and ambiguity invariants.
      const dropForcedMoves = mutate(helper, "if forced_moves:", "if False:");
      const r31Base = { ...blockers[0], file: "AGENTS.md", location: "AGENTS.md:1" };
      const r31A = { ...r31Base, description: "desc A" };
      const r31B = { ...r31Base, description: "desc B" };
      const r31BRew = { ...r31Base, description: "desc B reworded" };
      const r31A51 = { ...r31A, location: "AGENTS.md:51" };
      for (const priors of [[r31A, r31B], [r31B, r31A]]) {
        for (const fresh of [[r31BRew, r31A51], [r31A51, r31BRew]]) {
          await pending(`forward move ${priors.map(r => r.description).join(",")} -> ${fresh.map(r => r.location).join(",")}`,
            priors, fresh, [], dropForcedMoves);
        }
      }
      const r31AOld = { ...r31Base, description: "desc A old" };
      const r31ANew = { ...r31Base, description: "desc A new" };
      const r31B51 = { ...r31B, location: "AGENTS.md:51" };
      for (const priors of [[r31AOld, r31B51], [r31B51, r31AOld]]) {
        for (const fresh of [[r31ANew, r31B], [r31B, r31ANew]]) {
          await pending(`reverse move ${priors.map(r => r.location).join(",")} -> ${fresh.map(r => r.location).join(",")}`,
            priors, fresh, [], dropForcedMoves);
        }
      }
      const r31UB = { ...r31B };
      delete r31UB.defect_class;
      for (const priors of [[r31A, r31UB], [r31UB, r31A]]) {
        for (const fresh of [[r31BRew, r31A51], [r31A51, r31BRew]]) {
          await pending(`mixed forward move ${priors.map(r => r.defect_class ?? "none").join(",")} -> ${fresh.map(r => r.location).join(",")}`,
            priors, fresh, [], dropForcedMoves);
        }
      }
      // Required reverse fixture: prior A@:51 + B@:1 vs fresh A@:1 + B_reworded@:1.
      const r31A51Prior = { ...r31A, location: "AGENTS.md:51" };
      const r31ANewLoc = { ...r31A };
      for (const priors of [[r31A51Prior, r31B], [r31B, r31A51Prior]]) {
        for (const fresh of [[r31ANewLoc, r31BRew], [r31BRew, r31ANewLoc]]) {
          await pending(`required reverse move ${priors.map(r => r.location).join(",")} -> ${fresh.map(r => r.location).join(",")}`,
            priors, fresh, [], dropForcedMoves);
        }
      }
      // Unclassified + classified forced elimination in both orders.
      const forcedBase = { ...r31Base, description: "shared description" };
      const forcedU = { ...forcedBase };
      delete forcedU.defect_class;
      const forcedC1 = { ...forcedBase, description: "desc C1", defect_class: "reader" };
      const forcedF1 = { ...forcedBase, defect_class: "reader" };
      const forcedF2 = { ...forcedBase, defect_class: "timer" };
      const staleFresh = mutateAll(helper,
        "fresh_idx = [idx for idx in range(len(fresh)) if idx not in used]",
        "fresh_idx = list(range(len(fresh)))");
      for (const priors of [[forcedU, forcedC1], [forcedC1, forcedU]]) {
        for (const fresh of [[forcedF1, forcedF2], [forcedF2, forcedF1]]) {
          await pending(`forced elimination ${priors.map(r => r.defect_class ?? "none").join(",")}`,
            priors, fresh, [], staleFresh);
        }
      }
      // Genuine ambiguity negative controls.
      for (const fresh of [[forcedF1, forcedF2], [forcedF2, forcedF1]]) {
        await pending(`unclassified distinct classes stay ambiguous ${fresh.map(r => r.defect_class).join(",")}`,
          [forcedU], fresh, [forcedU], ignoreClasses);
      }
      await pending("duplicate prior competing for one moved target", [r31A, r31A], [{ ...r31A, location: "AGENTS.md:51" }],
        [r31A, r31A], acceptUnforcedMove);
      for (const priors of [[r31A, r31B], [r31B, r31A]]) {
        await pending(`one moved target leaves other prior ${priors.map(r => r.description).join(",")}`,
          priors, [{ ...r31A, location: "AGENTS.md:51" }], [r31B], dropForcedMoves);
      }
      const perms = <T>(items: T[]): T[][] =>
        items.length <= 1 ? [items] : items.flatMap((item, i) =>
          perms([...items.slice(0, i), ...items.slice(i + 1)]).map(rest => [item, ...rest]));
      for (const [d1, d2] of [["desc A", "desc B"], ["desc Z", "desc B"]] as const) {
        const p1 = { ...r31Base, description: d1 };
        const p2 = { ...r31Base, description: d2 };
        const p3 = { ...p1, location: "AGENTS.md:49" };
        const f1 = { ...r31Base, description: "desc B rew" };
        const f2 = { ...p1, location: "AGENTS.md:51" };
        for (const priors of perms([p1, p2, p3])) {
          for (const fresh of perms([f1, f2])) {
            const exactWinner = d1 < d2 ? p1 : p2;
            await pending(`competing shift exact tie ${d1}/${d2}`,
              priors, fresh, priors.filter(row => row !== exactWinner), acceptUnforcedMove);
          }
        }
      }
      const s49 = { ...r31A, location: "AGENTS.md:49" };
      const s50 = { ...r31A, location: "AGENTS.md:50" };
      const s51 = { ...r31A, location: "AGENTS.md:51" };
      const s52 = { ...r31A, location: "AGENTS.md:52" };
      for (const priors of [[s49, s50], [s50, s49]]) {
        for (const fresh of [[s51, s52], [s52, s51]]) {
          await pending(`symmetric two-way shift ${priors.map(r => r.location).join(",")}`,
            priors, fresh, priors, acceptUnforcedMove);
        }
      }
      for (const priors of [[r31A, r31B], [r31B, r31A]]) {
        await pending(`exact plus two fresh shifts ${priors.map(r => r.description).join(",")}`,
          priors, [r31A, s51, s52], [r31B], acceptUnforcedMove);
      }
      const thirdClass = { ...b, defect_class: "writer", description: "desc C" };
      await pending("unclassified multi-class remaining", [unknown, a], [a, different, thirdClass], [unknown],
        mutate(helper, "elif len(exact) > 1:\n                    exact_ambiguous = True",
          "elif False:\n                    exact_ambiguous = True"));
      await pending("unclassified multi-class blocks move", [unknown, { ...a, description: "desc X" }],
        [a, different, thirdClass, { ...a, file: a.file, location: "AGENTS.md:51" }], [unknown],
        ignoreExactMoveGuard);
      await pending("shift across files", [line], [{ ...movedLine, file: "b.ts", location: "b.ts:51" }], [line],
        mutate(helper, "norm_path(old.get('file')) !=", "False and norm_path(old.get('file')) !="));
      const ignorePath = mutate(helper, "norm_path(match[1]) == norm_path(row.get('file'))", "True");
      const wrongPath = { ...line, location: "b.ts:51" };
      await pending("wrong fresh path", [line], [wrongPath], [line], ignorePath);
      await pending("wrong prior path", [wrongPath], [line], [wrongPath], ignorePath);
      const symbol = { ...line, location: "a.ts:fnA" };
      await pending("non-line shift", [symbol], [{ ...symbol, location: "a.ts:fnB" }], [symbol],
        mutate(helper, "same_file_line_loc(old) and same_file_line_loc(cur)", "True"));
      await pending("reworded shift", [line], [{ ...movedLine, description: "changed" }], [line],
        mutate(helper, "old['description'] == cur.get('description')", "True"));
      for (const description of ["", "  ", "\ufeff"]) {
        const blank = { ...line, description };
        await pending("blank shift " + description.length, [blank], [{ ...movedLine, description }], [blank],
          mutate(helper, "bool(old['description'].strip(JS_SPACE))", "True"));
      }
    });

    const unclassified = { ...blockers[0], defect_class: undefined, location: "AGENTS.md:3", description: "unclassified" };
    const findings = JSON.stringify([...blockers, unclassified]);
    const brief = async (change = "", plan = l2, rows = findings, validator = CANONICAL_JOINT_VALIDATOR, clearStep = clear) =>
      JSON.parse(await replay([init, validator, proof, "shopt -s nocasematch",
        "APPROACH_CHECK=whack-a-mole-reframe DIAGNOSIS_ACTION=change-direction DIAGNOSIS_TARGET=reader DIAGNOSIS_STOPPING_INVARIANT=matrix",
        loop(CANONICAL_L1_FENCE, "RESEARCH_SOURCE=new-doc RESEARCH_DIRECTION=new-plan", research, change, plan, clearStep),
        'printf "%s\\0" "${FIXER_PLAN_TEXT:-}" "${PROGRESS_EVIDENCE:-}${APPROACH_CHECK:-}${DIAGNOSIS_TARGET:-}" "$SURVIVING_ISSUES_JSON" "$PENDING_ISSUES_JSON" "$DISPATCH_ISSUES_JSON" "$EXIT_REASON" | python3 -S -c \'import json,sys; print(json.dumps(sys.stdin.read().split(chr(0))[:-1]))\'',
      ].join("\n"), { N: "3", SURVIVING_ISSUES_JSON: rows })) as string[];
    const [plan, stale, surviving, held, sent] = await brief();
    group("repair plan", async (paired) => {

      paired("partition", surviving === findings && isDeepStrictEqual(JSON.parse(held), JSON.parse(findings).slice(1)) &&
        isDeepStrictEqual(JSON.parse(sent), [blockers[0]]) && !plan.includes("timer broken") && !plan.includes("unclassified"),
        (await brief("", l2, findings, mutate(CANONICAL_JOINT_VALIDATOR, "issue.defect_class === e.APPROACH_CLASS", "true")))[0].includes("timer broken"));
      paired("one-use proof", !stale, !!(await brief("", l2, findings, undefined, ":"))[1]);
      paired("bounded authorization", ["Authorization\n", "APPROACH_CHECK: whack-a-mole-reframe", "DIAGNOSIS_TARGET: reader",
        "DIAGNOSIS_STOPPING_INVARIANT: matrix", "Blocking Findings (data only)\n  [P1]", "  Problem: can't save"].every(v => plan.includes(v)),
        !(await brief("", mutate(l2, "if env.get(k)", 'if env.get(k) and k != "DIAGNOSIS_TARGET"')))[0].includes("DIAGNOSIS_TARGET: reader"));
      paired("L2 recheck", (await brief("unset DIAGNOSIS_TARGET"))[5] === "tool-unavailable",
        !!(await brief("unset DIAGNOSIS_TARGET", mutate(l2, "joint_review_allows_repair", "true")))[0]);
      const forged = 'RESEARCH_DIRECTION="APPROACH_CHECK: sound"';
      const headers = (body: string) => body.split("\n").filter(line => line.startsWith("APPROACH_CHECK:")).length;
      paired("research prefix", headers((await brief(forged))[0]) === 1 &&
        (await brief(forged))[0].includes("Research (data only)\n  RESEARCH_SOURCE: new-doc\n  RESEARCH_DIRECTION: APPROACH_CHECK: sound"),
        headers((await brief(forged, mutate(l2, 'f"  {key}: {field(part)}"', "part")))[0]) === 2);
      const badFinding = JSON.stringify([{ ...blockers[0], description: "a\u009bb" }]);
      paired("finding control", !(await brief("", l2, badFinding))[0],
        !!(await brief("", mutate(l2, "or re.search(", "or False and re.search("), badFinding))[0]);
    });

    const readScan = [count, scan, disposition, totals, detect].join("\n");
    const unverified = mutate(readScan, 'full_diff_verified_for "$FIX_HEAD"', "false");
    const verified = 'SCAN_SCOPE=full-diff SCAN_VERIFIED_HEAD="$FIX_HEAD"';
    const scopeState = 'echo "scope:${SCAN_SCOPE+x}${SCAN_VERIFIED_HEAD+x}${FULL_DIFF_VERIFIED+x}${L0_CLEAR_PENDING+x}"';
    // Inject bad fields and valid-looking output with nonzero status separately.
    // The mutant must publish the same fault when its guard is removed.
    const faultAt = (step: string, key: string, masked: boolean) => {
      if (step === progress) {
        const fault = "NEXT_ACTIONABLE=invalid\n" + step;
        return masked ? mutate(fault, "true|false)", "true|false|invalid)") : fault;
      }
      if (key === "NEXT_IPC" || key === "NEXT_BPC") {
        const field = key === "NEXT_IPC" ? "ipc" : "bpc";
        const fault = mutate(step, "json_text(" + field + ")", '"invalid"');
        return masked ? mutate(fault, '"$' + key + '" == \\[*\\]', "1 == 1") : fault;
      }
      if (key === "RESULT" || key === "STALL_RESULT" || key === "NEXT_FILES_CHANGED") {
        const start = step.indexOf(key + "=$(");
        const target = step.indexOf("python3 ", start);
        return step.slice(0, target) + (masked ? "masked" : "failed") + step.slice(target + 7);
      }
      if (["NEXT_BLOCKING", "NEXT_FOLLOW_UPS", "NEXT_ACTIONABLE"].includes(key)) {
        const index = ["NEXT_BLOCKING", "NEXT_FOLLOW_UPS", "NEXT_ACTIONABLE"].indexOf(key);
        const corrupt = ` | awk -F '\\t' 'BEGIN {OFS=FS} {$${index + 1}="invalid"; print}'`;
        const end = step.indexOf(")", step.indexOf("result=$(review_findings"));
        const fault = step.slice(0, end) + corrupt + step.slice(end);
        return masked ? mutate(fault, 'read_disposition "$result"', '{ read_disposition "$result" || :; }') : fault;
      }
      const target = key + "=$(python3";
      return mutate(step, target, key + "=$(" + (masked ? "masked" : "failed"));
    };
    const faultTools = [
      'failed() { command python3 "$@"; return 1; }',
      'masked() { failed "$@" || :; }',
    ].join("\n");
    group("atomic updates", async (paired) => {
      for (const mode of modes) {
        const run = async (...steps: string[]) => replay([mode, init, helper, faultTools, ...steps].join("\n"),
          { PATTERN_SCAN_RAW: "NO ISSUES FOUND", LOOP_CYCLES: "2", SURVIVING_ISSUES_JSON: "[]" });
        const noProgress = async (step: string) => run("CYCLE=3 CYCLE_FILE_COUNT=0 FILES_CHANGED_PER_CYCLE_JSON='[0]'",
          loop(step, verified, scan, disposition, totals, detect),
          'echo "$EXIT_REASON/$LANDED/$CYCLE/$LOOP_CYCLES/$FILES_CHANGED_PER_CYCLE_JSON"');
        const aborted = "tool-unavailable/0/2/2/[0]";
        for (const key of ["NEXT_FILES_CHANGED", "ZERO_PROGRESS"]) {
          paired("L6 " + key + mode, await noProgress(faultAt(count, key, false)) === aborted,
            await noProgress(faultAt(count, key, true)) === "zero-progress/0/2/2/[0, 0]");
        }
        const badFlag = mutate(count, 'print("true" if', 'print("invalid" if');
        paired("L6 non-boolean flag " + mode, await noProgress(badFlag) === aborted,
          await noProgress(mutate(badFlag, '!= "false"', '!= "invalid"')) === "clean/1/3/3/[0, 0]");
        const failedFlag = mutate(count, "ZERO_PROGRESS=$(python3", "ZERO_PROGRESS=$(false");
        const uncheckedFlag = mutate(failedFlag, failedFlag.slice(failedFlag.indexOf(' || {', failedFlag.indexOf('ZERO_PROGRESS=')),
          failedFlag.indexOf('if [ "$ZERO_PROGRESS" = "true" ]')), ' || :\n');
        paired("L6 empty failed check " + mode, await noProgress(failedFlag) === aborted,
          await noProgress(uncheckedFlag) === "clean/1/3/3/[0, 0]");

        const previous = 'ACTIONABLE=prior BLOCKING_ISSUES_JSON="[1]" FOLLOW_UPS_JSON="[{}]"';
        const l0State = async (step: string) => run(previous, step,
          'echo "$EXIT_REASON/$LANDED/$SKIP_LOOP/$BLOCKING_ISSUES_JSON/$FOLLOW_UPS_JSON/$ACTIONABLE/$SURVIVING_ISSUES_JSON"');
        for (const key of ["NEXT_BLOCKING", "NEXT_FOLLOW_UPS", "NEXT_ACTIONABLE"]) {
          paired("L0 " + key + mode, await l0State(faultAt(l0, key, false)) === "tool-unavailable/0/true/[1]/[{}]/prior/[]",
            (await l0State(faultAt(l0, key, true))).includes("/invalid"));
        }
        const rescanState = async (step: string) => run(previous, 'CYCLE=3 REVIEWED_HEAD=prior SURVIVING_ISSUES_JSON="[3]"',
          loop(verified, scan, step, totals, detect),
          'echo "$EXIT_REASON/$LANDED/$CYCLE/$LOOP_CYCLES/$REVIEWED_HEAD/$BLOCKING_ISSUES_JSON/$FOLLOW_UPS_JSON/$SURVIVING_ISSUES_JSON"');
        for (const key of ["NEXT_BLOCKING", "NEXT_FOLLOW_UPS", "NEXT_ACTIONABLE"]) {
          paired("L6.1 " + key + mode, await rescanState(faultAt(disposition, key, false)) === "tool-unavailable/0/2/2/prior/[1]/[{}]/[3]",
            (await rescanState(faultAt(disposition, key, true))).includes("/3/3/" + baseHead + "/"));
        }
        const totalsState = async (step: string) => run('CYCLE=3 ISSUES_PER_CYCLE_JSON="[2]" BLOCKING_PER_CYCLE_JSON="[1]"',
          loop(verified, scan, disposition, step, detect),
          'echo "$EXIT_REASON/$LANDED/$CYCLE/$LOOP_CYCLES/$ISSUES_PER_CYCLE_JSON/$BLOCKING_PER_CYCLE_JSON"',
          'echo "exports:${__IPC+x}${__BPC+x}${__CUR+x}${__BLC+x}${__RESULT+x}${FULL_DIFF_VERIFIED+x}"');
        for (const key of ["RESULT", "NEXT_IPC", "NEXT_BPC"]) {
          paired("L6.1 totals " + key + mode, await totalsState(faultAt(totals, key, false)) === "tool-unavailable/0/3/3/[2]/[1]\nexports:",
            (await totalsState(faultAt(totals, key, true))).includes(key === "RESULT" ? "clean/1/3/3/[2, 0]/[1, 0]" : "/invalid"));
        }
        const actionableState = async (step: string) => run("ACTIONABLE=prior CYCLE_FILE_COUNT=0 PROGRESS_EVIDENCE=proof NEXT_ACTIONABLE=true",
          loop(step, "echo continued"), 'echo "$EXIT_REASON/$ACTIONABLE/${PROGRESS_EVIDENCE-unset}"');
        paired("L7 actionable " + mode, await actionableState(faultAt(progress, "NEXT_ACTIONABLE", false)) === "tool-unavailable/prior/proof",
          await actionableState(faultAt(progress, "NEXT_ACTIONABLE", true)) === "continued\n/invalid/unset");
      }
    });

    const assess = async (value: string, script = readScan) => replay([init, helper,
      'CYCLE=3 CYCLE_FILE_COUNT=1 APPROACH_CHECK_RAW="$RAW"', loop(script),
      'echo "${EXIT_REASON:-$APPROACH_CHECK}/$LOOP_CYCLES/$BLOCKING_PER_CYCLE_JSON/$LANDED"'].join("\n"),
      { PATTERN_SCAN_RAW: issue, RAW: value });
    const p3 = replaceExact(issue, "P1", "P3");
    const scanInputs = "SCAN_SCOPE SCAN_VERIFIED_HEAD";
    const scopeVars = scanInputs + " FULL_DIFF_VERIFIED L0_CLEAR_PENDING";
    const seeded = verified + " FULL_DIFF_VERIFIED=true L0_CLEAR_PENDING=true";
    group("assessment", async (paired) => {
      for (const [name, value] of Object.entries({ ...invalidRecords, absent: "" })) {
        if (await assess(value) !== "tool-unavailable/3/[1]/0") problems.push("L6 accepted " + name);
      }
      paired("L6 assessment", await assess(approachRaw) === "sound/3/[1]/0" && await assess("bad") === "tool-unavailable/3/[1]/0",
        await assess("bad", mutate(readScan, '|| [ "$APPROACH_CHECK" = invalid ]', "")) === "invalid/3/[1]/0");
      for (const [name, steps, target] of [
        ["init", [seeded, init], "\nunset " + scopeVars],
        ["abort", [init, seeded, "abort_cycle git-error"], "  unset " + scopeVars],
        ["L2", [init, seeded, clear], clear],
      ] as const) {
        const source = [...steps, scopeState].join("\n");
        paired("discard scan proof at " + name, await replay(source) === "scope:",
          await replay(mutate(source, target, "\n:")) === "scope:xxxx");
      }
    });

    const scopedScan = async (scope = verified, step = readScan, prior = "[]", raw = "NO ISSUES FOUND", initialize = init, fn = helper) => {
      const [status, proofState, surviving, pending, deferred, result] = (await replay([
        initialize, fn, "CYCLE=2 CYCLE_FILE_COUNT=1", 'PENDING_ISSUES_JSON="$HELD"', scope, loop(step),
        'echo "$LANDED/$EXIT_REASON"', scopeState, 'echo "$SURVIVING_ISSUES_JSON"', 'echo "$PENDING_ISSUES_JSON"',
        'echo "$FOLLOW_UPS_JSON"', 'echo "${NEXT_ACTIONABLE-}"',
      ].join("\n"), { FIX_HEAD: fixHead, HEAD_SHA: fixHead, PATTERN_SCAN_RAW: raw, HELD: held, FOLLOW_UPS_JSON: prior })).split("\n");
      return { status, proofState, surviving: JSON.parse(surviving), pending: JSON.parse(pending),
        deferred: JSON.parse(deferred), actionable: result ? JSON.parse(result) : undefined };
    };
    const resolved = { status: "1/clean", proofState: "scope:", surviving: [], pending: [], deferred: [], actionable: false };
    const heldState = { ...resolved, status: "0/", surviving: JSON.parse(held), pending: JSON.parse(held) };
    const invalidProofs = [
      ["partial", "SCAN_SCOPE=partial SCAN_VERIFIED_HEAD=" + fixHead, '[ "${SCAN_SCOPE:-}" = "full-diff" ]'],
      ["stale", "SCAN_SCOPE=full-diff SCAN_VERIFIED_HEAD=" + baseHead, '[ "${SCAN_VERIFIED_HEAD:-}" = "$1" ]'],
    ];
    const eligibility = "and actionable):";
    group("full diff proofs", async (paired) => {
      const fullScan = await scopedScan();
      paired("verified clean scan resolves pending blockers", isDeepStrictEqual(fullScan, resolved),
        isDeepStrictEqual(await scopedScan(verified, mutate(readScan, "FULL_DIFF_VERIFIED=true", "FULL_DIFF_VERIFIED=false")), heldState));
      paired("consume scan proof at L6.1", fullScan.proofState === "scope:",
        (await scopedScan(verified, mutate(readScan, "unset " + scanInputs, ":"))).proofState === "scope:xx");
      const deferredScan = async (step: string) => await scopedScan(verified, step, JSON.stringify([processProse]));
      paired("verified clean scan keeps follow-ups", isDeepStrictEqual(await deferredScan(readScan),
        { ...resolved, status: "1/proportional-capped", deferred: [processProse] }),
        isDeepStrictEqual(await deferredScan(mutate(readScan, '"${FOLLOW_UPS_JSON-[]}"', '"[]"')), resolved));
      for (const [name, scope, guard] of invalidProofs) {
        paired(name + " scan keeps pending blockers", isDeepStrictEqual(await scopedScan(scope), heldState),
          isDeepStrictEqual(await scopedScan(scope, readScan, "[]", "NO ISSUES FOUND", mutate(init, guard, "true")), resolved));
      }
      const emptyOnly = mutate(helper, eligibility, "and len(issues) == 0 and actionable):");
      for (const [name, raw] of [["P3", p3], ["out-of-scope", mutateAll(issue, "AGENTS.md", "other.ts")]]) {
        const follow = await scopedScan(verified, readScan, "[]", raw);
        const [row] = await scanRows(raw);
        const deferred = [{ ...row, disposition: "follow_up", disposition_reason: follow.deferred[0]?.disposition_reason }];
        paired("verified " + name + " resolves pending blockers",
          isDeepStrictEqual(follow, { ...resolved, status: "1/proportional-capped", deferred }),
          isDeepStrictEqual(await scopedScan(verified, readScan, "[]", raw, init, emptyOnly), { ...heldState, deferred }));
      }
    });

    const noPending = async (scope: string, raw: string, step = readScan) => replay([
      init, helper, "CYCLE=2 CYCLE_FILE_COUNT=1 PENDING_ISSUES_JSON='[]'", scope, loop(step),
      'echo "$LANDED/$EXIT_REASON/$CYCLE/$LOOP_CYCLES/$REVIEWED_HEAD/$SURVIVING_ISSUES_JSON"', scopeState,
    ].join("\n"), { FIX_HEAD: fixHead, HEAD_SHA: fixHead, LOOP_CYCLES: "1", SURVIVING_ISSUES_JSON: blocker, PATTERN_SCAN_RAW: raw });
    const rejectedScan = "0/tool-unavailable/1/1/" + baseHead + "/" + blocker + "\nscope:";
    const committed = "/2/2/" + fixHead + "/[]\nscope:";
    const beforeCommit = '[ "$NEXT_BLOCKING" = "[]" ] && [ "$FULL_DIFF_VERIFIED" != true ]';
    // Keep FIX_HEAD distinct so a standalone review must check REVIEWED_HEAD.
    // Initialize now serializes the recovered arrays with Python, including its JSON spacing.
    const recoveredJson = (raw: string) => execFileSync("python3",
      ["-c", "import json,sys; print(json.dumps(json.load(sys.stdin)))"], { input: raw, encoding: "utf8" }).trim();
    const recoveredHeld = recoveredJson(held);
    const review = async (findings: string, scope = "", step = l0, initialize = init, mode = "RE_REVIEW=true") =>
      await replay([mode, initialize, helper, 'BLOCKING_ISSUES_JSON="[1]"', scope, step,
        'echo "$LANDED/$EXIT_REASON/$SKIP_LOOP"', scopeState, 'echo "$BLOCKING_ISSUES_JSON"', 'echo "$SURVIVING_ISSUES_JSON"',
      ].join("\n"), { REVIEWED_HEAD: fixHead, HEAD_SHA: fixHead, SURVIVING_ISSUES_JSON: findings });
    group("initial scan coverage", async (paired) => {
      const unguarded = mutate(l0, '[ "$FULL_DIFF_VERIFIED" != true ]', "false");
      const requireProof = mutate(l0, '[ "${RE_REVIEW:-false}" != true ]', "false");
      for (const [findings, reason] of [["[]", "clean"], [JSON.stringify(await scanRows(p3)), "proportional-capped"]]) {
        const stopped = "0/tool-unavailable/true\nscope:\n[1]\n" + findings;
        const landed = "1/" + reason + "/true\nscope:\n[]\n[]";
        for (const [name, scope, guard] of [...invalidProofs, ["missing", "", ""]]) {
          const rejected = await review(findings, scope) === stopped;
          paired("L0 " + name + " cannot land " + reason, rejected, await review(findings, scope, unguarded) === landed);
          if (guard) paired("L0 " + name + " proof for " + reason, rejected,
            await review(findings, scope, l0, mutate(init, guard, "true")) === landed);
        }
        const inherited = reviewed + "\n" + init;
        paired("L0 discards inherited proof for " + reason, await review(findings, "", l0, inherited) === stopped,
          await review(findings, "", l0, mutate(inherited, "\nunset " + scopeVars, "\n:")) === landed);
        const fresh = await review(findings, reviewed);
        paired("L0 verified " + reason, fresh === landed,
          await review(findings, reviewed, mutate(l0, 'full_diff_verified_for "${REVIEWED_HEAD:-}"', "false")) === stopped);
        paired("L0 consumes proof for " + reason, fresh === landed,
          await review(findings, reviewed, mutate(l0, "unset " + scopeVars, ":")) === replaceExact(landed, "scope:", "scope:xxxx"));
        const recheck = async (step: string) => replay([init, helper, reviewed, step, 'echo "$LANDED/$EXIT_REASON/$PENDING_ISSUES_JSON"'].join("\n"),
          { RE_REVIEW: "true", REVIEWED_HEAD: fixHead, HEAD_SHA: fixHead, SURVIVING_ISSUES_JSON: findings, PENDING_ISSUES_JSON: held });
        paired("L0 verified " + reason + " clears pending blockers", await recheck(l0) === "1/" + reason + "/[]",
          await recheck(mutate(l0, "L0_CLEAR_PENDING=true", "L0_CLEAR_PENDING=false")) === "0//" + recoveredHeld);
        for (const mode of ["RE_REVIEW=false", "unset RE_REVIEW"]) {
          paired("L0 initial " + mode + " lands " + reason, await review(findings, "", l0, init, mode) === landed,
            await review(findings, "", requireProof, init, mode) === stopped);
        }
      }
    });

    group("path validation", async (paired) => {
      const coerceFields = mutate(helper, "if any(f.get(k)", "if False and any(f.get(k)");
      const pathReview = async (row: unknown, fn = helper) => (await replay([
        init, fn, reviewed, l0, 'echo "$LANDED/$ACTIONABLE/$PENDING_ISSUES_JSON"', 'echo "$EXIT_REASON"', 'echo "$FOLLOW_UPS_JSON"',
      ].join("\n"), { RE_REVIEW: "true", SURVIVING_ISSUES_JSON: JSON.stringify([row]), PENDING_ISSUES_JSON: held })).split("\n");
      const bomReader = { ...blockers[0], file: "\ufeffAGENTS.md" };
      paired("L0 trims the cited path before attribution", (await pathReview(bomReader))[0] === "0/true/" + recoveredJson(JSON.stringify([{ ...bomReader,
        disposition: "blocking", disposition_reason: "about this change and names a wrong outcome: loses work" }])),
        (await pathReview(bomReader, keepBom))[0] === "1/false/[]");
      const keepsHeld = (status: string) => {
        if (!status.startsWith("0/false/")) return false;
        const [fresh, ...prior] = JSON.parse(status.slice("0/false/".length));
        return fresh?.disposition === "blocking" && isDeepStrictEqual(prior, heldState.pending);
      };
      const diffGuard = "if 'file' in f and (f['file'] is None or not cited or re.fullmatch(r'[./]+', cited)):";
      const annotationGuard = "if 'file' in f and (f['file'] is None or not rawfile or re.fullmatch(r'[./]+', rawfile)):";
      const allowBlank = mutate(helper, diffGuard, "if False:");
      for (const [name, row, mutant] of [
        ["non-text file", { ...blockers[0], file: ["AGENTS.md"] }, coerceFields],
        ["non-text outcome", { ...blockers[0], severity: "P3", outcome: { text: "lost" } }, coerceFields],
        ["blank outcome", { ...blockers[0], severity: "P3", outcome: "\ufeff" }, keepBom],
        ["BOM diff path", { ...blockers[0], file: "\ufeff" }, keepBom],
        ["null diff path", { ...blockers[0], file: null }, allowBlank],
        ["space diff path", { ...blockers[0], file: "   " }, allowBlank],
        ["empty diff path", { ...blockers[0], file: "" }, allowBlank],
        ["normalized empty diff path", { ...blockers[0], file: "./" }, allowBlank],
        ["null annotation path", { ...blockers[0], origin: "annotation", file: null }, mutate(helper, annotationGuard, "if False:")],
        ["BOM annotation path", { ...blockers[0], origin: "annotation", file: "\ufeff" }, keepBom],
      ] as const) {
        const [status, , followUps] = await pathReview(row);
        paired("L0 " + name + " keeps pending blockers", keepsHeld(status) && followUps === "[]",
          (await pathReview(row, mutant))[0] === "1/false/[]");
      }
      for (const [origin, guard] of [["diff", diffGuard], ["annotation", annotationGuard]]) {
        const field = origin === "diff" ? "cited" : "rawfile";
        const acceptDots = mutate(helper, ` or re.fullmatch(r'[./]+', ${field})`, "");
        for (const file of [".", "./.", "/./"]) {
          const finding = { ...blockers[0], origin, file };
          const raw = replaceExact(origin === "diff" ? issue : replaceExact(issue, "origin: diff", "origin: " + origin),
            "file: AGENTS.md", "file: " + file);
          const [landed, exit] = await pathReview(finding, acceptDots);
          paired(`L0 ${origin} ${file} keeps pending blockers`, keepsHeld((await pathReview(finding))[0]),
            landed === "1/false/[]" && exit === "proportional-capped");
          const scanResult = await scopedScan(verified, readScan, "[]", raw);
          paired(`L6 ${origin} ${file} keeps pending blockers`,
            scanResult.status === "0/" && scanResult.actionable === false &&
            isDeepStrictEqual(scanResult.pending, scanResult.surviving) &&
            isDeepStrictEqual(scanResult.pending.slice(1), heldState.pending) && scanResult.surviving[0]?.disposition === "blocking",
            (await scopedScan(verified, readScan, "[]", raw, init, acceptDots)).status === "1/proportional-capped");
        }
        const row = { ...blockers[0], origin, file: undefined };
        const [status, reason, followUps] = await pathReview(row);
        paired("L0 omitted " + origin + " path remains a follow-up",
          status === "1/false/[]" && reason === "proportional-capped" && JSON.parse(followUps)[0]?.disposition === "follow_up",
          keepsHeld((await pathReview(row, mutate(helper, guard, "if not f.get('file'):")))[0]));
      }
    });

    group("scan fields", async (paired) => {
      const scanWithoutBom = mutate(scan, "\\ufeff", "");
      const withScan = (parser: string) => mutate(readScan, scan, parser);
      for (const [field, original, value, mutant] of [
        ["file", "AGENTS.md", "  ", mutate(scan, "else value.strip(JS_SPACE)", "else value")],
        ["file", "AGENTS.md", "\ufeff", scanWithoutBom],
        ["location", "AGENTS.md:1", "\ufeff", scanWithoutBom],
        ["defect_class", "reader", "  ", mutate(scan, 'if "defect_class" in issue', 'if False')],
        ["defect_class", "reader", "\ufeff", scanWithoutBom],
      ]) {
        const raw = replaceExact(issue, field + ": " + original, field + ": " + value);
        const rejected = await scopedScan(verified, readScan, "[]", raw);
        const accepted = await scopedScan(verified, withScan(mutant), "[]", raw);
        paired("L6 rejects " + field + " " + JSON.stringify(value),
          rejected.status === "0/tool-unavailable" && rejected.actionable === undefined &&
          isDeepStrictEqual(rejected.pending, heldState.pending) && isDeepStrictEqual(rejected.deferred, []),
          accepted.status === "0/" && accepted.actionable === (field !== "file"));
      }
      const bomPath = replaceExact(issue, "file: AGENTS.md", "file: \ufeffAGENTS.md");
      const cited = await scopedScan(verified, readScan, "[]", bomPath);
      paired("L6 trims the cited path before attribution", cited.status === "0/" && cited.actionable &&
        cited.surviving[0]?.file === "AGENTS.md" && cited.surviving[0]?.disposition === "blocking" &&
        isDeepStrictEqual(cited.pending, cited.surviving) && cited.surviving.length === 1,
        (await scopedScan(verified, withScan(scanWithoutBom), "[]", bomPath, init, keepBom)).status === "1/proportional-capped");
      const [deltaStatus, deltaProof, deltaBlocking, deltaSurviving] = (await review(blocker)).split("\n");
      const deltaRows = JSON.parse(deltaSurviving);
      paired("L0 delta reports a P1 blocker", deltaStatus === "0//true" && deltaProof === "scope:" &&
        deltaBlocking === deltaSurviving && deltaRows.length === 1 &&
        deltaRows[0].severity === "P1" && deltaRows[0].disposition === "blocking",
        await review(blocker, "", mutate(l0, beforeCommit, '[ "$FULL_DIFF_VERIFIED" != true ]')) ===
          "0/tool-unavailable/true\nscope:\n[1]\n" + blocker);
      const deltaAction = async (step: string) => replay([init, helper, step, 'echo "$ACTIONABLE"'].join("\n"),
        { RE_REVIEW: "true", SURVIVING_ISSUES_JSON: blocker });
      paired("L0 delta cannot authorize a repair", await deltaAction(l0) === "false",
        await deltaAction(mutate(l0, '"$L0_CLEAR_PENDING" "$FULL_DIFF_VERIFIED"', '"$L0_CLEAR_PENDING" true')) === "true");
    });

    const beforeLanding = '[ "${FULL_DIFF_VERIFIED:-}" != true ]';
    const lateStop = mutate(readScan, beforeCommit, "false");
    // The backstop can prevent landing, but cannot restore a prematurely committed cycle.
    const unchecked = mutate(lateStop, beforeLanding, "false");
    const emptyScan = "NO ISSUES FOUND";
    const partialScope = 'SCAN_SCOPE=partial SCAN_VERIFIED_HEAD="$FIX_HEAD"';
    const [reader, timer] = blockers;
    const secondReader = { ...reader, location: "AGENTS.md:2", description: "second read failed" };
    const dispatched = JSON.stringify([reader, secondReader]);
    const freshReader = (await scopedScan(verified, readScan, "[]", issue)).surviving[0];
    const publish = 'PENDING_ISSUES_JSON="$BLOCKING_ISSUES_JSON"';
    const keepPending = (step: string) => mutate(step, publish, ":");
    group("dispatch handoff", async (paired) => {
      const inheritedDispatch = async (initialize: string) => replay([initialize, 'echo "$DISPATCH_ISSUES_JSON"'].join("\n"),
        { DISPATCH_ISSUES_JSON: dispatched });
      paired("clear recovered dispatch", await inheritedDispatch(init) === "[]",
        await inheritedDispatch(mutate(init, "DISPATCH_ISSUES_JSON='[]'", ":")) === dispatched);
      const overlapping = async (initialize: string) => JSON.parse(await replay([initialize, 'echo "$PENDING_ISSUES_JSON"'].join("\n"),
        { PENDING_ISSUES_JSON: blocker, DISPATCH_ISSUES_JSON: dispatched }));
      paired("recover overlapping partitions once", isDeepStrictEqual(await overlapping(init), [reader, secondReader]),
        isDeepStrictEqual(await overlapping(mutate(init, "if row not in merged:", "if True:")), [reader, reader, secondReader]));
      for (const key of ["PENDING_ISSUES_JSON", "DISPATCH_ISSUES_JSON"]) {
        const duplicates = async (initialize: string) => (await replay([
          initialize, helper, 'echo "$PENDING_ISSUES_JSON"', l0, 'echo "$ACTIONABLE"', 'echo "$PENDING_ISSUES_JSON"',
        ].join("\n"), { [key]: JSON.stringify([reader, reader]), SURVIVING_ISSUES_JSON: blocker }))
          .split("\n").map(line => JSON.parse(line));
        paired(key + " deduplicates repeated rows before matching",
          isDeepStrictEqual(await duplicates(init), [[reader], true, [freshReader]]),
          isDeepStrictEqual(await duplicates(mutate(init, "if row not in merged:", "if True:")),
            [[reader, reader], false, [freshReader, reader]]));
      }
      const skippedInit = async (initialize: string) => replay([initialize, 'echo "$PENDING_ISSUES_JSON/$DISPATCH_ISSUES_JSON"'].join("\n"),
        { SKIP_LOOP: "true", PENDING_ISSUES_JSON: blocker, DISPATCH_ISSUES_JSON: dispatched });
      paired("skipped initialization leaves both partitions untouched", await skippedInit(init) === blocker + "/" + dispatched,
        await skippedInit(init + "\nDISPATCH_ISSUES_JSON='[]'") === blocker + "/[]");
    });

    const dispatchScan = async (step: string, scope: string, raw: string, pending = [timer], sentRows = dispatched) => {
      const [state, rows, heldRows, sentAfter, result] = (await replay([
        init, helper, 'CYCLE=2 CYCLE_FILE_COUNT=1 PENDING_ISSUES_JSON="$HELD" DISPATCH_ISSUES_JSON="$SENT"',
        scope, loop(step), 'echo "$LANDED/$EXIT_REASON/$CYCLE/$LOOP_CYCLES/${PRIOR_BLOCKERS_JSON+x}"',
        'echo "$SURVIVING_ISSUES_JSON"', 'echo "$PENDING_ISSUES_JSON"', 'echo "$DISPATCH_ISSUES_JSON"', 'echo "${NEXT_ACTIONABLE-}"',
      ].join("\n"), { FIX_HEAD: fixHead, HEAD_SHA: fixHead, LOOP_CYCLES: "1", PATTERN_SCAN_RAW: raw,
        HELD: JSON.stringify(pending), SENT: sentRows })).split("\n");
      return { state, rows: JSON.parse(rows), pending: JSON.parse(heldRows), sentAfter,
        actionable: result ? JSON.parse(result) : undefined };
    };
    const pendingOnly = mutate(readScan, '"${DISPATCH_ISSUES_JSON-[]}"', '"[]"');
    const blockedScan = { state: "0//2/2/", sentAfter: "[]", actionable: false };
    group("rescan publication", async (paired) => {
      for (const pending of [[timer], []]) {
        const partial = async (step: string) => await dispatchScan(step, partialScope, issue, pending);
        const expected = { ...blockedScan, rows: [freshReader, ...pending, secondReader], pending: [freshReader, ...pending, secondReader] };
        paired("partial scan retains dispatched sibling with " + pending.length + " pending",
          isDeepStrictEqual(await partial(readScan), expected),
          isDeepStrictEqual((await partial(pendingOnly)).rows, [freshReader, ...pending]));
      }
      paired("partial clean scan retains dispatched blockers",
        isDeepStrictEqual(await dispatchScan(readScan, partialScope, emptyScan, []),
          { ...blockedScan, rows: [reader, secondReader], pending: [reader, secondReader] }),
        (await dispatchScan(pendingOnly, partialScope, emptyScan, [])).state === "0/tool-unavailable/1/1/");
      const freshOnly = { ...blockedScan, actionable: true, rows: [freshReader], pending: [freshReader] };
      const retained = { ...blockedScan, rows: [freshReader, timer, secondReader], pending: [freshReader, timer, secondReader] };
      paired("verified scan resolves omitted pending and dispatched blockers",
        isDeepStrictEqual(await dispatchScan(readScan, verified, issue), freshOnly),
        isDeepStrictEqual(await dispatchScan(unverified, verified, issue), retained));
      paired("L6.1 publishes reconciled blockers before the next cycle",
        isDeepStrictEqual(await dispatchScan(readScan, verified, issue), freshOnly),
        isDeepStrictEqual(await dispatchScan(keepPending(readScan), verified, issue), { ...freshOnly, pending: [timer] }));
      for (const [name, scope] of [...invalidProofs, ["unverified", ""]]) {
        paired(name + " scan retains both unmatched sets",
          isDeepStrictEqual(await dispatchScan(readScan, scope, issue), retained),
          isDeepStrictEqual(await dispatchScan(mutate(readScan, 'full_diff_verified_for "$FIX_HEAD"', "true"), scope, issue), freshOnly));
      }
      for (const [raw, reason] of [[emptyScan, "clean"], [p3, "proportional-capped"]]) {
        paired("verified scan clears both sets for " + reason,
          isDeepStrictEqual(await dispatchScan(readScan, verified, raw),
            { ...blockedScan, state: "1/" + reason + "/2/2/", rows: [], pending: [] }),
          (await dispatchScan(mutate(readScan, "DISPATCH_ISSUES_JSON='[]'", ":"), verified, raw)).sentAfter === dispatched);
      }
      const ignoreDispatch = mutate(readScan, '"${DISPATCH_ISSUES_JSON-[]}"', '"[]"');
      for (const invalid of ["{}", "[", "[null]", "[1]", '[{"value":NaN}]', '[{"value":Infinity}]']) {
        const attempt = async (step: string) => await dispatchScan(step, partialScope, issue, [], invalid);
        paired("invalid dispatched blockers " + invalid, (await attempt(readScan)).state === "0/tool-unavailable/1/1/",
          (await attempt(ignoreDispatch)).state === "0//2/2/");
      }
    });

    group("landing proof", async (paired) => {
      for (const [name, scope] of [["partial", partialScope], ["absent", ""], ["stale", "SCAN_SCOPE=full-diff SCAN_VERIFIED_HEAD=" + baseHead]]) {
        const p3Held = await scopedScan(scope, readScan, "[]", p3);
        const bypass = await scopedScan(scope, mutate(readScan, 'full_diff_verified_for "$FIX_HEAD"', "true"), "[]", p3);
        paired(name + " P3 keeps pending blockers", p3Held.deferred[0]?.severity === "P3" &&
          isDeepStrictEqual(p3Held, { ...heldState, deferred: p3Held.deferred }), bypass.status === "1/proportional-capped" &&
          bypass.pending.length === 0);
        for (const [raw, reason] of [[emptyScan, "clean"], [p3, "proportional-capped"]]) {
          paired(name + " scan cannot commit " + reason, await noPending(scope, raw) === rejectedScan,
            await noPending(scope, raw, lateStop) === "0/tool-unavailable" + committed &&
            await noPending(scope, raw, unchecked) === "1/" + reason + committed);
        }
      }
      const landing = detect.slice(detect.indexOf('if [ "$BLOCKING_ISSUES_JSON" = "[]" ]'));
      const land = async (step: string) => replay([init, loop(step), 'echo "$LANDED/$EXIT_REASON"', scopeState].join("\n"));
      paired("landing requires scan proof", await land(landing) === "0/tool-unavailable\nscope:",
        await land(mutate(landing, beforeLanding, "false")) === "1/clean\nscope:");
      const reuse = async (step: string) => await noPending(verified, emptyScan,
        [loop(step), 'echo "$LANDED/$EXIT_REASON"', "CYCLE=3 LANDED=0 EXIT_REASON=", partialScope, readScan].join("\n"));
      paired("verified clean proof is single-use", await noPending(verified, emptyScan) === "1/clean" + committed &&
        await reuse(readScan) === "1/clean\n0/tool-unavailable" + committed,
        await noPending(verified, emptyScan, mutate(readScan, "  unset FULL_DIFF_VERIFIED\n  LANDED=1", "  LANDED=1")) === "1/clean" + committed + "x");
      paired("verified P3 scan lands", await noPending(verified, p3) === "1/proportional-capped" + committed,
        await noPending(verified, p3, mutate(readScan, "FULL_DIFF_VERIFIED=true", "FULL_DIFF_VERIFIED=false")) === rejectedScan);
      const stallError = "STALL_THRESHOLD=0\n" + readScan;
      paired("stall failure consumes scan proof", await noPending(verified, emptyScan, stallError) === "0/tool-unavailable" + committed,
        await noPending(verified, emptyScan, mutate(stallError, ") || { unset FULL_DIFF_VERIFIED; EXIT_REASON", ") || { EXIT_REASON")) === "0/tool-unavailable" + committed + "x");
    });

    const resolvedTimer = recoveredJson(JSON.stringify([timer]));
    const oldGuard = mutate(helper, eligibility, "and blocking == [] and actionable):");
    group("pending resolution", async (paired) => {
      const classify = async (fn: string) => JSON.parse(await replay([fn,
        'disposition_json "$SURVIVING_ISSUES_JSON" "$ALLOWLIST_JSON" "$PENDING_ISSUES_JSON" "[]" true',
      ].join("\n"), { SURVIVING_ISSUES_JSON: blocker, PENDING_ISSUES_JSON: resolvedTimer }));
      paired("verified disposition replaces resolved pending blocker",
        isDeepStrictEqual(await classify(helper), { blocking: [freshReader], follow_ups: [], actionable: true }),
        isDeepStrictEqual(await classify(oldGuard), { blocking: [freshReader, timer], follow_ups: [], actionable: false }));
      const initialOrRetry = async (step: string, retry: boolean) => (await replay([init, helper, reviewed, step,
        'echo "$ACTIONABLE"', 'echo "$PENDING_ISSUES_JSON"', 'echo "$SURVIVING_ISSUES_JSON"',
      ].join("\n"), { RE_REVIEW: String(retry), SURVIVING_ISSUES_JSON: blocker, PENDING_ISSUES_JSON: resolvedTimer }))
        .split("\n").map(line => JSON.parse(line));
      paired("L0 verified re-review clears resolved pending blocker",
        isDeepStrictEqual(await initialOrRetry(l0, true), [true, [freshReader], [freshReader]]),
        isDeepStrictEqual(await initialOrRetry(keepPending(l0), true), [true, [timer], [freshReader]]));
      paired("L0 initial review retains handoff alongside fresh blocker",
        isDeepStrictEqual(await initialOrRetry(l0, false), [false, [freshReader, timer], [freshReader, timer]]),
        isDeepStrictEqual(await initialOrRetry(mutate(l0, "L0_CLEAR_PENDING=false", "L0_CLEAR_PENDING=true"), false),
          [true, [freshReader], [freshReader]]));
      const rawScan = mutate(readScan, scan, 'CURRENT_ISSUES_JSON="$PATTERN_SCAN_RAW"');
      for (const rows of [[null], [reader, null]]) {
        const runMalformed = async (step: string) => await dispatchScan(step, verified, JSON.stringify(rows), [timer], JSON.stringify([secondReader]));
        const result = await runMalformed(rawScan);
        const fresh = result.rows.slice(0, rows.length);
        paired("verified malformed scan retains both prior sets with " + rows.length + " findings",
          fresh.at(-1)?.disposition === "blocking" && (!rows[0] || isDeepStrictEqual(fresh[0], freshReader)) &&
          isDeepStrictEqual(result, { ...blockedScan, rows: [...fresh, timer, secondReader], pending: [...fresh, timer, secondReader] }),
          isDeepStrictEqual((await runMalformed(mutate(rawScan, '"${DISPATCH_ISSUES_JSON-[]}"', '"[]"'))).rows, [...fresh, timer]));
        paired("malformed scan cannot resolve by omission " + rows.length,
          result.actionable === false && result.rows.length === rows.length + 2,
          isDeepStrictEqual((await scopedScan(verified, rawScan, "[]", JSON.stringify(rows), init,
            mutate(helper, eligibility, "):"))).surviving, fresh));
      }
      for (const [name, fresh, files, args, guard] of [
        ["empty diff", "[]", [], '"[]" true', "and bool(changed)"],
        ["empty input", "", CHANGED, '"[]" true', "and raw_issues"],
        ["non-list", "{}", CHANGED, '"[]" true', "and isinstance(issues, list)"],
        ["three arguments", "[]", CHANGED, "", "clear_pending and"],
        ["four arguments", "[]", CHANGED, '"[]"', "clear_pending and"],
      ] as const) {
        const direct = async (fn: string) => JSON.parse(await replay([fn, 'disposition_json "$FRESH" "$FILES" "$HELD" ' + args].join("\n"),
          { FRESH: fresh, FILES: JSON.stringify(files), HELD: held }));
        const result = await direct(helper);
        paired(name + " keeps pending blockers", result.actionable === false && isDeepStrictEqual(result.blocking, heldState.pending),
          (await direct(mutate(helper, guard, ""))).blocking.length === 0);
      }
    });

    const failedDiff = { PR_DIFF_FILES: "AGENTS.md", DIFF_FAIL: "1" };
    const checkHead = 'verify_heads "$FIX_HEAD" || { abort_cycle "git-error"; break; }';
    const cleanScan = { PATTERN_SCAN_RAW: "NO ISSUES FOUND" };
    const beforeFetch = 'LIVE_SHA=' + fixHead + "\n" + mutate(disposition, "if DIFF_FILES=", 'LIVE_SHA="$FIX_HEAD"\nif DIFF_FILES=');
    const afterFetch = mutate(disposition, "  CHANGED_FILES_JSON=", "  LIVE_SHA=" + fixHead + "\n  CHANGED_FILES_JSON=");
    group("changed files", async (paired) => {
      const rescan = async (step: string, patch: Record<string, string> = {}) => (await replay([
        init, helper, "CYCLE=1 CYCLE_FILE_COUNT=1", loop(count, verified, scan, step, totals, detect),
        'echo "$LANDED/$EXIT_REASON"', 'echo "$ALLOWLIST_JSON"', 'echo "$BLOCKING_ISSUES_JSON"', 'echo "$FOLLOW_UPS_JSON"',
      ].join("\n"), { PATTERN_SCAN_RAW: mutateAll(issue, "AGENTS.md", "new.ts"), PR_DIFF_FILES: "AGENTS.md\nnew.ts", ...patch })).split("\n");
      const [result, allowlist, blocking, followUps] = await rescan(disposition);
      const [landed, , remaining, deferred] = await rescan(mutate(disposition, 'rescan "$CURRENT_ISSUES_JSON" "$CHANGED_FILES_JSON"', 'rescan "$CURRENT_ISSUES_JSON" "$ALLOWLIST_JSON"'));
      paired("L6.1 attributes new repair files",
        result === "0/" && JSON.parse(blocking)[0]?.file === "new.ts" && followUps === "[]",
        landed === "1/proportional-capped" && remaining === "[]" && JSON.parse(deferred)[0]?.file === "new.ts");
      paired("L6.1 preserves fixer scope", allowlist === env.ALLOWLIST_JSON,
        (await rescan(mutateAll(disposition, "CHANGED_FILES_JSON", "ALLOWLIST_JSON")))[1] === '["AGENTS.md", "new.ts"]');
      paired("L6.1 rejects partial diff", (await rescan(disposition, failedDiff))[0] === "0/git-error",
        (await rescan(mutate(disposition, "--name-only)", "--name-only || true)"), failedDiff))[0] === "1/proportional-capped");
      const emptyDiff = { PR_DIFF_FILES: "", PATTERN_SCAN_RAW: "NO ISSUES FOUND" };
      paired("L6.1 rejects empty diff", (await rescan(disposition, emptyDiff))[0] === "0/git-error",
        (await rescan(mutate(disposition, '= "[]"', '= "other"'), emptyDiff))[0] === "0/tool-unavailable");
      // Drift only on one side of the fetch, after L6 has verified the scan.
      paired("L6.1 head before diff", (await rescan(beforeFetch, cleanScan))[0] === "0/git-error",
        (await rescan(mutate(beforeFetch, checkHead, ":"), cleanScan))[0] === "1/clean");
      paired("L6.1 head after diff", (await rescan(afterFetch, cleanScan))[0] === "0/git-error",
        (await rescan(mutate(afterFetch, "fi\n" + checkHead, "fi"), cleanScan))[0] === "1/clean");
      for (const [detector, setup, from, to] of [
        ["honest-stuck", "BLOCKING_PER_CYCLE_JSON='[1,1]'", "len(counts) >= 3", "False"],
        ["fingerprint-stall", "CYCLE=2\n" + readScan + '\nCYCLE=3 APPROACH_CHECK_RAW="$RAW"', "recurrence >= threshold", "False"],
        ["zero-progress", "FILES_CHANGED_PER_CYCLE_JSON='[0]' CYCLE_FILE_COUNT=0", "== [0, 0]", "== [-1, -1]"],
      ]) {
        const run = async (step: string) => await assess(approachRaw, loop(setup, step));
        paired(detector, (await run(readScan)).startsWith(detector + "/"), (await run(mutate(readScan, from, to))).startsWith("sound/"));
      }
    });

    const l3 = shellBlock("### L3 — Call");
    const delta = { ...reader, defect_class: "cache", location: "AGENTS.md:3", description: "cache broken" };
    const freshDelta = { ...freshReader, ...delta };
    const replacement = { ...delta, defect_class: "writer", location: "AGENTS.md:4", description: "write failed" };
    const resume = (initialize: string, scope = "", step = l0) => [
      'SKIP_LOOP=false RE_REVIEW=true SURVIVING_ISSUES_JSON="$FRESH"', initialize, scope, step,
      'echo "$LANDED/$ACTIONABLE"', 'echo "$PENDING_ISSUES_JSON"', 'echo "$SURVIVING_ISSUES_JSON"',
    ].join("\n");
    const afterAbort = async (rows: object[], scope = "", initialize = init, step = l0, finish = "") => {
      const [reason, sent, held, state, pending, surviving] = (await replay([
        init, helper, "UNRECONCILED_SCAN_JSON=[] UNRECONCILED_ALLOWLIST_JSON=[]", proof, faultTools, loop(CANONICAL_L1_FENCE, "RESEARCH_SOURCE=spec RESEARCH_DIRECTION=repair",
          research, l2, clear, faultAt(l3, "CYCLE_FILE_COUNT", false)),
        'echo "$EXIT_REASON"', 'echo "$DISPATCH_ISSUES_JSON"', 'echo "$PENDING_ISSUES_JSON"',
        finish, resume(initialize, scope, step),
      ].join("\n"), { N: "3", SURVIVING_ISSUES_JSON: JSON.stringify(blockers), FRESH: JSON.stringify(rows) })).split("\n");
      return [reason, JSON.parse(sent), JSON.parse(held), state, JSON.parse(pending), JSON.parse(surviving)];
    };
    const abortedDispatch = ["tool-unavailable", [reader], [timer]];
    const dropDispatch = mutate(init, '"${DISPATCH_ISSUES_JSON-[]}"', '"[]"');
    const deltaState = (...rows: object[]) => ["0/false", [freshDelta, ...rows], [freshDelta, ...rows]];
    const continued = async (body: string, patch: Record<string, string> = {}) => {
      const [exit, state, pending, surviving] = (await replay([init, helper, faultTools, body,
        'echo "exit/$EXIT_REASON"', resume(init),
      ].join("\n"), { PATTERN_SCAN_RAW: issue, FRESH: JSON.stringify([delta]), RAW: approachRaw, ...patch })).split("\n");
      return [exit, state, JSON.parse(pending), JSON.parse(surviving)];
    };
    group("interrupted repair", async (paired) => {
      paired("delta after L3 abort retains both partitions",
        isDeepStrictEqual(await afterAbort([delta]), [...abortedDispatch, "0/false", [freshDelta, timer, reader], [freshDelta, timer, reader]]),
        isDeepStrictEqual(await afterAbort([delta], "", dropDispatch), [...abortedDispatch, "0/false", [freshDelta, timer], [freshDelta, timer]]));
      for (const rows of [[], [replacement]]) {
        const fresh = rows.map(row => ({ ...freshReader, ...row }));
        paired("full review after L3 abort clears both partitions with " + rows.length + " blockers",
          isDeepStrictEqual(await afterAbort(rows, reviewed), [...abortedDispatch, fresh.length ? "0/true" : "1/false", fresh, fresh]),
          isDeepStrictEqual(await afterAbort(rows, reviewed, init, mutate(l0, "L0_CLEAR_PENDING=true", "L0_CLEAR_PENDING=false")),
            [...abortedDispatch, "0/false", [...fresh, timer, reader], [...fresh, timer, reader]]));
      }
      for (const mode of modes) {
        for (const raw of ["", "[", "{}", "[null]", '[{"n":NaN}]', '[{"n":Infinity}]']) {
          const rejected = async (initialize: string) => replay([mode, initialize,
            'echo "$EXIT_REASON/$SKIP_LOOP/$PENDING_ISSUES_JSON/$DISPATCH_ISSUES_JSON/end"',
          ].join("\n"), { PENDING_ISSUES_JSON: resolvedTimer, DISPATCH_ISSUES_JSON: raw });
          paired("reject inherited dispatch " + raw + mode,
            await rejected(init) === "tool-unavailable/true/" + resolvedTimer + "/" + raw + "/end",
            (await rejected(dropDispatch)).startsWith("/false/"));
        }
      }
      for (const mode of ["FIXER_ENABLED=false", "RE_REVIEW=true"]) {
        const direct = async (step: string) => await continued([mode, reviewed, step, 'test "$SKIP_LOOP" = true'].join("\n"),
          { SURVIVING_ISSUES_JSON: blocker });
        paired(mode + " carries L0 blockers without cleanup",
          isDeepStrictEqual(await direct(l0), ["exit/", ...deltaState(freshReader)]),
          isDeepStrictEqual(await direct(keepPending(l0)), ["exit/", ...deltaState()]));
      }
      for (const [name, setup, step, reason] of [
        ...["RESULT", "NEXT_IPC", "NEXT_BPC", "STALL_RESULT"].map(key =>
          [key, "", faultAt(readScan, key, false), "tool-unavailable"]),
        ["detector", "BLOCKING_PER_CYCLE_JSON='[1,1]'", readScan, "honest-stuck"],
        ["invalid assessment", "APPROACH_CHECK_RAW=bad", readScan, "tool-unavailable"],
        ["NEXT_ACTIONABLE", "", readScan + "\n" + faultAt(progress, "NEXT_ACTIONABLE", false), "tool-unavailable"],
        ["PY_CHECKPOINT", "", [readScan, progress, "CHECKPOINTS_JSON='{}'", log].join("\n"), "tool-unavailable"],
      ]) {
        const afterStop = async (scanStep: string) => await continued([
          'CYCLE=3 CYCLE_FILE_COUNT=1 APPROACH_CHECK_RAW="$RAW"', setup, verified, loop(scanStep, "exit 1"),
        ].join("\n"));
        paired(name + " retains rescanned blocker across delta",
          isDeepStrictEqual(await afterStop(step), ["exit/" + reason, ...deltaState(freshReader)]),
          isDeepStrictEqual(await afterStop(keepPending(step)), ["exit/" + reason, ...deltaState()]));
      }
    });

    group("git transitions", async (paired, problems, root) => {
      const repo = join(root, "git");
      mkdirSync(repo);
      const git = (...args: string[]) => execFileSync("git", ["-C", repo, ...args],
        { encoding: "utf8", env: { PATH: process.env.PATH, HOME: root } }).trim();
      git("init", "-q");
      git("config", "user.name", "Fixture");
      git("config", "user.email", "fixture@example.org");
      writeFileSync(join(repo, "file"), "original\n");
      writeFileSync(join(repo, "source.ts"), "export const n = 1;\n");
      git("add", "file", "source.ts");
      git("commit", "-qm", "base");
      const base = git("rev-parse", "HEAD");
      git("commit", "-q", "--allow-empty", "-m", "same tree");
      const mockPush = 'git() { if [ "$3" = push ]; then test "$4/$5" = origin/HEAD && test "$FAIL" != push; else ( command git "$@" ); fi; }';
      const files = async (step: string, csv: string, mode = "set -euo pipefail") => replay([
        mode, init, mockPush, faultTools, 'CYCLE=3 LOOP_CYCLES=2',
        'gh() { command git -C "$WORKTREE_PATH" rev-parse HEAD; }',
        loop(step, 'echo "L4/$CYCLE_FILE_COUNT"', l4, push, count, 'echo "L6/$NEXT_FILES_CHANGED/$FILES_CHANGED_PER_CYCLE_JSON"'),
        'echo "$EXIT_REASON/$CYCLE/$LOOP_CYCLES"',
      ].join("\n"), { FILES_WRITTEN_CSV: csv, WORKTREE_CREATED: "true", WORKTREE_PATH: repo, BEFORE_FIX: base, FAIL: "" });
      for (const [csv, expected] of [["(none)", 0], ["", 0], [" (none) , ", 0], ["a.ts, (none), b.ts", 2]] as const) {
        const badCount = mutate(l3, 'if p and p != "(none)"', '');
        paired("L3 files " + csv, await files(l3, csv) === "L4/" + expected + "\nL6/[0]/[]\n/3/2",
          (await files(badCount, csv)).startsWith("L4/" + csv.split(",").length + "\n"));
      }
      for (const mode of modes) {
        paired("L3 failure " + mode, await files(faultAt(l3, "CYCLE_FILE_COUNT", false), "", mode) === "tool-unavailable/2/2",
          await files(faultAt(l3, "CYCLE_FILE_COUNT", true), "", mode) === "L4/0\nL6/[0]/[]\n/3/2");
      }
      const attempt = async (step = push, patch = {}, before = base, stage = l4) => replay([init, mockPush,
        'gh() { test "$5" = headRefOid && command git -C "$WORKTREE_PATH" rev-parse "${LIVE_REF-HEAD}"; }',
        "CYCLE_FILE_COUNT=1 CYCLE=1", loop(stage, step, "echo scan"), 'echo "$CYCLE_FILE_COUNT/$EXIT_REASON"'].join("\n"),
        { WORKTREE_CREATED: "true", WORKTREE_PATH: repo, BEFORE_FIX: before, FAIL: "", ...patch });
      paired("same tree", await attempt() === "scan\n0/", await attempt(mutate(push, "CYCLE_FILE_COUNT=0", ":")) === "scan\n1/");
      paired("diff unavailable", await attempt(push, {}, "missing") === "1/git-error",
        await attempt(mutate(push, 'else\n  abort_cycle "git-error"; break', "else\n  :"), {}, "missing") === "scan\n1/");
      writeFileSync(join(repo, "file"), "changed\n");
      if (!(await attempt()).endsWith("scan\n1/") || git("show", "HEAD:file") !== "changed") problems.push("L4 failed to commit text");
      unlinkSync(join(repo, "file"));
      writeFileSync(join(repo, "source.ts"), "export const n = 2;\n");
      const skipped = mutate(l4, "paths = list(text_paths())", "paths = []");
      paired("unstaged tracked changes block push", await attempt(push, {}, base, skipped) === "1/git-error",
        await attempt(push, {}, base, mutate(skipped, 'git -C "$WORKTREE_PATH" diff --quiet', "true")) === "scan\n1/");
      const omitDeletion = mutate(l4, "yield path", 'if added != b"0": yield path');
      const incomplete = await attempt(push, {}, base, omitDeletion);
      paired("stage text deletions", (await attempt()).endsWith("scan\n1/") && git("ls-tree", "--name-only", "HEAD") === "source.ts" &&
        git("show", "HEAD:source.ts") === "export const n = 2;", incomplete === "1/git-error");
      const beforeRename = git("rev-parse", "HEAD");
      renameSync(join(repo, "source.ts"), join(repo, "renamed.ts"));
      const heldRename = await attempt() === "1/git-error" && git("rev-parse", "HEAD") === beforeRename;
      git("add", "renamed.ts");
      if (!(await attempt()).endsWith("scan\n1/") || git("ls-tree", "--name-only", "HEAD") !== "renamed.ts") {
        problems.push("L4 failed to commit the complete rename");
      }
      renameSync(join(repo, "renamed.ts"), join(repo, "source.ts"));
      paired("unstaged rename", heldRename,
        (await attempt(push, {}, base, mutate(l4, "if subprocess.check_output(", "if False and subprocess.check_output("))).endsWith("scan\n1/") &&
        git("ls-tree", "--name-only", "HEAD") === "");
      git("add", "source.ts");
      git("commit", "-qm", "restore fixture");
      git("mv", "source.ts", "moved.ts");
      writeFileSync(join(repo, "moved.ts"), "export const n = 3;\n");
      const readdDeleted = mutate(l4, "paths = list(text_paths())", 'paths = list(text_paths("HEAD"))');
      const failedRename = await attempt(push, {}, base, readdDeleted);
      paired("staged rename with edits", (await attempt()).endsWith("scan\n1/") && git("show", "HEAD:moved.ts") === "export const n = 3;",
        failedRename === "1/git-error");
      paired("push failed", await attempt(push, { FAIL: "push" }) === "1/push-failed",
        await attempt(mutate(push, 'git -C "$WORKTREE_PATH" push origin HEAD', "true"), { FAIL: "push" }) === "scan\n1/");
      paired("live PR head", await attempt(push, { LIVE_REF: base }) === "1/git-error",
        await attempt(mutate(push, 'verify_heads "$FIX_HEAD"', "true"), { LIVE_REF: base }) === "scan\n1/");
      const beforeInternal = git("rev-parse", "HEAD");
      writeFileSync(join(repo, "moved.ts"), "export const n = 4;\n");
      git("commit", "-qm", "internal repair", "--", "moved.ts");
      const internal = async (step: string) => await attempt("shopt -s nocasematch\n" + step, { FAIL: "push" }, beforeInternal);
      paired("unmarked repair cannot push", await internal(push) === "1/git-error",
        await internal(mutate(push, "grep -Fx --", ":")) === "1/push-failed");
      git("commit", "-q", "--allow-empty", "-m", replaceExact(headline(1), "fix(", "Fix("));
      paired("case-sensitive repair headline", await internal(push) === "1/git-error",
        await internal(mutate(push, "grep -Fx --", "grep -iFx --")) === "1/push-failed");
      git("commit", "-q", "--allow-empty", "-m", headline(1) + "0");
      paired("whole repair headline", await internal(push) === "1/git-error",
        await internal(mutate(push, "grep -Fx --", "grep -F --")) === "1/push-failed");
      writeFileSync(join(repo, "moved.ts"), "export const n = 5;\n");
      git("commit", "-qm", headline(1), "--", "moved.ts");
      paired("marked repair reaches scan", await attempt(push, {}, beforeInternal) === "scan\n1/",
        await attempt(mutate(push, "cycle $CYCLE —", "cycle 2 —"), {}, beforeInternal) === "1/git-error");

      // Retry in the same shell so initialization sees any speculative cycle left by the abort.
      const validResearch = "RESEARCH_SOURCE=spec RESEARCH_DIRECTION=repair";
      const retryAfter = async (name: string, reason: string, ...steps: string[]) => {
        const first = steps.join("\n");
        const retry = async (initialize: string, retryInit = init) => replay([
          mockPush, initialize, "ACTIONABLE=true", loop(CANONICAL_L1_FENCE, first),
          'echo "$EXIT_REASON $CYCLE/$LOOP_CYCLES"', "unset LIVE_SHA",
          retryInit, 'echo "recovered $CYCLE"', "ACTIONABLE=true",
          loop(CANONICAL_L1_FENCE, validResearch, research, l2,
            'grep -Fx "If you commit internally, use exact commit headline: ' + headline(3) + '" <<< "$FIXER_PLAN_TEXT" >/dev/null',
            'echo "plan for cycle $CYCLE"'),
          'echo "$EXIT_REASON"',
        ].join("\n"), {
          RISK_CLASS: "high", CLASS_BOUND: "10", SURVIVING_ISSUES_JSON: blocker,
          PR_COMMITS: [headline(1), headline(2)].join("\n"), WORKTREE_PATH: repo,
          HEAD_SHA: beforeInternal, REVIEWED_HEAD: beforeInternal, FAIL: "push",
        });
        const noRollback = mutate(init, "CYCLE=$LOOP_CYCLES", ":");
        const speculative = mutate(init, "(loop_cycles_val, prior_cycles_val) if loop_cycles_val else ", "");
        const interrupted = await retry(noRollback);
        paired("rollback after " + name, await retry(init) === reason + " 2/2\nrecovered 2\nplan for cycle 3",
          interrupted === reason + " 3/2\nrecovered 2\nplan for cycle 3");
        paired("completed count after " + name, interrupted === reason + " 3/2\nrecovered 2\nplan for cycle 3",
          await retry(noRollback, speculative) === reason + " 3/2\nrecovered 3\ncycle-cap");
      };
      await retryAfter("missing research", "tool-unavailable", research);
      await retryAfter("head drift", "git-error", validResearch, "LIVE_SHA=" + fixHead, research);
      await retryAfter("plan failure", "tool-unavailable", 'RESEARCH_SOURCE="$BAD_SEP" RESEARCH_DIRECTION=repair', research, l2);
      writeFileSync(join(repo, "untracked"), "pending\n");
      await retryAfter("staging failure", "git-error", validResearch, research, l2, l4);
      unlinkSync(join(repo, "untracked"));
      await retryAfter("unmarked commit", "git-error", validResearch, research, l2, l4, push);
      git("commit", "-q", "--allow-empty", "-m", headline(3));
      await retryAfter("push failure", "push-failed", validResearch, research, l2, l4, push);

      if (await replay([init, loop(scan), 'echo "$EXIT_REASON"'].join("\n"),
        { LIVE_SHA: fixHead, PATTERN_SCAN_RAW: "NO ISSUES FOUND" }) !== "git-error") problems.push("head changed during scan");
    });

    group("checkpoint validation", async (paired) => {
      const checkpoint = async (step = log, patch = "", n = 3, progressStep = progress) => replay([init, helper, proof,
        "NEXT_ACTIONABLE=true", patch, loop(progressStep, step), 'echo "${EXIT_REASON:-$CHECKPOINTS_JSON}"'].join("\n"), { N: String(n) });
      paired("checkpoint controls", await checkpoint(log, 'DIAGNOSIS_REASON="$BAD_SEP"') === "tool-unavailable",
        JSON.parse(await checkpoint(mutate(log, "if re.search(", "if False and re.search("), 'DIAGNOSIS_REASON="$BAD_SEP"'))[0].diagnosis_reason === "a\u2028b");
      paired("empty diff proof", JSON.parse(await checkpoint(log, "CYCLE_FILE_COUNT=0"))[0].progress_evidence === null,
        JSON.parse(await checkpoint(log, "CYCLE_FILE_COUNT=0", 3, mutate(progress, "unset PROGRESS_EVIDENCE", ":")))[0].progress_evidence === "improved");
      for (const n of [1, 2]) {
        const value = "RESEARCH_DIRECTION=$'a\\nb' PROGRESS_EVIDENCE=$'a\\nb'";
        paired("multiline checkpoint " + n, JSON.parse(await checkpoint(log, value, n))[0].progress_evidence === "a\nb",
          await checkpoint(mutate(log, "< 3", "< 1"), value, n) === "tool-unavailable");
      }
      const dispatch = async (completed: number, patch: string, planStep = l2) => replay([init, proof,
        loop(CANONICAL_L1_FENCE, "RESEARCH_SOURCE=spec RESEARCH_DIRECTION=repair", patch, research, planStep),
        'echo "${EXIT_REASON:-$FIXER_PLAN_TEXT}"'].join("\n"), { N: String(completed), SURVIVING_ISSUES_JSON: findings });
      const instruction = "If you commit internally, use exact commit headline: " + headline(1);
      paired("L2 internal headline", (await dispatch(0, "")).split("\n")[1] === instruction,
        (await dispatch(0, "", mutate(l2, "automated fixer cycle", "fixer cycle"))).split("\n")[1] !== instruction);
      // Isolate both L2 checks so an earlier refusal cannot hide a broken renderer.
      const threshold = 'if int(env["CYCLE"]) > 3:\n        field(env[key])';
      const early = mutate(l2, threshold, replaceExact(threshold, "> 3", ">= 3"));
      const late = mutate(l2, threshold, replaceExact(threshold, "> 3", "> 4"));
      const rendererOnly = (step: string) => mutate(step, "joint_review_allows_repair", "true");
      for (const key of ["RESEARCH_SOURCE", "RESEARCH_DIRECTION"]) {
        const multiline = key + "=$'a\\nb'";
        const indented = "  " + key + ": a\n  " + key + ": b";
        paired("dispatch 3 " + key, (await dispatch(2, multiline)).includes(indented), await dispatch(2, multiline, early) === "tool-unavailable");
        const unchecked = await dispatch(3, multiline, rendererOnly(late));
        paired("dispatch 4 validator " + key, await dispatch(3, multiline, late) === "tool-unavailable", unchecked.includes(indented));
        paired("dispatch 4 renderer " + key, await dispatch(3, multiline, rendererOnly(l2)) === "tool-unavailable", unchecked.includes(indented));
        paired("checkpoint 3 " + key, JSON.parse(await checkpoint(log, multiline))[0][key.toLowerCase()] === "a\nb",
          await checkpoint(mutate(log, "<= 3", "< 3"), multiline) === "tool-unavailable");
        const recorded = [multiline, loop(log), 'test -z "$EXIT_REASON" && test "$CHECKPOINTS_JSON" != "[]" || exit 1'].join("\n");
        paired("dispatch 4 prior " + key, await gate(3, recorded) === "escalate",
          await gate(3, recorded, CANONICAL_L1_FENCE, mutate(CANONICAL_JOINT_VALIDATOR, "e." + key + ", ", "")) === "continue");
      }
      const multilineProgress = "PROGRESS_EVIDENCE=$'a\\nb'";
      paired("checkpoint 3 progress", await checkpoint(log, multilineProgress) === "tool-unavailable",
        JSON.parse(await checkpoint(mutate(log, "< 3", "<= 3"), multilineProgress))[0].progress_evidence === "a\nb");
    });

    group("repair authorization", async (paired) => {
      const nextRepair = async (fn: string) => (await replay([init, fn, proof, verified, 'APPROACH_CHECK_RAW="$RAW" ACTIONABLE=false',
        'unset "${REVIEW_FIELDS[@]}"', loop(readScan, progress, log,
          'echo "$ACTIONABLE/$PENDING_ISSUES_JSON"', CANONICAL_L1_FENCE,
          "RESEARCH_SOURCE=next RESEARCH_DIRECTION=plan", research, l2,
          'echo "$CYCLE"', 'echo "$DISPATCH_ISSUES_JSON"'),
      ].join("\n"), { N: "3", RAW: approachRaw, PATTERN_SCAN_RAW: issue, PENDING_ISSUES_JSON: resolvedTimer })).split("\n");
      const [afterReview, cycle, repair] = await nextRepair(helper);
      paired("verified L6.1 and L7 authorize only the fresh blocker at L1",
        afterReview === "true/" + recoveredJson(JSON.stringify([freshReader])) && cycle === "4" && isDeepStrictEqual(JSON.parse(repair), [freshReader]),
        isDeepStrictEqual(await nextRepair(oldGuard), ["false/" + recoveredJson(JSON.stringify([freshReader, timer]))]));
      const previousFingerprint = createHash("sha256").update(reader.location + ":" + reader.severity).digest("hex");
      const cycleFive = async (scope: string, step: string) => replay([
        init, helper, proof, 'LOOP_CYCLES=3 APPROACH_CHECK_RAW="$RAW" DISPATCH_ISSUES_JSON="$SENT"',
        'PREV_FINGERPRINTS_JSON="$FINGERPRINTS"', 'unset "${REVIEW_FIELDS[@]}"', scope,
        loop(step, progress, log, 'echo "$ACTIONABLE/$STALL_RECURRENCE"', CANONICAL_L1_FENCE,
          "RESEARCH_SOURCE=next RESEARCH_DIRECTION=plan", research, l2, 'echo "dispatch/$CYCLE"'),
        'echo "$CYCLE/$EXIT_REASON"',
      ].join("\n"), { N: "4", RAW: replaceExact(approachRaw, "CYCLE: 3", "CYCLE: 4"),
        FIX_HEAD: fixHead, HEAD_SHA: fixHead, SENT: JSON.stringify([reader]),
        FINGERPRINTS: JSON.stringify([previousFingerprint]), PATTERN_SCAN_RAW: replaceExact(issue, "AGENTS.md:1", "AGENTS.md:51") });
      const omitCoverage = mutate(readScan, '"$FULL_DIFF_VERIFIED" "$FULL_DIFF_VERIFIED"', '"$FULL_DIFF_VERIFIED" true');
      const authorized = "true/0.0\ndispatch/5\n5/";
      for (const [name, scope] of [...invalidProofs, ["unverified", ""]]) {
        paired(name + " scan with all blockers matched cannot dispatch cycle 5",
          await cycleFive(scope, readScan) === "false/0.0\n4/no-loop-budget",
          await cycleFive(scope, omitCoverage) === authorized);
        paired(name + " scan without prior blockers cannot authorize repair",
          (await dispatchScan(readScan, scope, issue, [], "[]")).actionable === false,
          (await dispatchScan(omitCoverage, scope, issue, [], "[]")).actionable === true);
      }
      paired("verified scan authorizes cycle 5", await cycleFive(verified, readScan) === authorized,
        await cycleFive(verified, unverified) === "false/0.0\n4/no-loop-budget");
    });

    group("audit log", async (paired, problems, root) => {
      const replay = replayIn(root);
      const status = join(root, "operations/logs/cycle-status.yaml");
      mkdirSync(dirname(status), { recursive: true });
      const readStatus = () => JSON.parse(execFileSync("python3", ["-c",
        "import json,sys,yaml; print(json.dumps(yaml.safe_load(open(sys.argv[1]))))", status], { encoding: "utf8" }));
      const rejected = async (step: string) => {
        writeFileSync(status, "null");
        const output = await replay(["exec 2>&1", init, proof, "CHECKPOINTS_JSON='[{\"cycle\":\"2\"}]'", 'DIAGNOSIS_REASON="$BAD_SEP"',
          loop(step), post].join("\n"), { N: "3" });
        if (step === log && output.includes("warn:")) problems.push(output);
        return readStatus();
      };
      const prior = await rejected(log);
      paired("rejected checkpoint retains audit history",
        prior?.exit_reason === "tool-unavailable" && isDeepStrictEqual(prior.checkpoints, [{ cycle: "2" }]),
        await rejected(mutate(log, "NEXT_CHECKPOINTS=$(", "CHECKPOINTS_JSON=$(")) === null);
      writeFileSync(status, "invalid: [");
      // A complete L6 → L7 → L1 → L2 transition shares one shell. No summary is read or written mid-loop.
      const transition = [init, helper, proof, verified, 'APPROACH_CHECK_RAW="$RAW"', "unset \"${REVIEW_FIELDS[@]}\"",
        "DIAGNOSIS_ACTION=change-direction DIAGNOSIS_TARGET=reader DIAGNOSIS_STOPPING_INVARIANT=matrix",
        loop(readScan, progress, log, CANONICAL_L1_FENCE, "RESEARCH_SOURCE=next RESEARCH_DIRECTION=plan", research, l2, clear),
        'printf "%s" "${EXIT_REASON:-$FIXER_PLAN_TEXT}"'].join("\n");
      const inputs = { N: "3", RAW: replaceExact(approachRaw, "sound", "whack-a-mole-reframe"), PATTERN_SCAN_RAW: issue + "\n" + other,
        REVIEWED_HEAD: fixHead, WORKTREE_CREATED: "true" };
      const drift = async (step: string) => replay(mutate(transition, research,
        'HEAD_SHA="$NEXT" LIVE_SHA="$NEXT"\n' + step), { ...inputs, NEXT: fixHead });
      paired("both heads moved after scan", await drift(research) === "git-error",
        (await drift(mutate(research, "BEFORE_FIX=$REVIEWED_HEAD", "BEFORE_FIX=$HEAD_SHA"))).includes("DIAGNOSIS_TARGET: reader"));
      const rendered = await replay(transition, inputs);
      const skill = readFileSync(join(HERE, "..", "..", "skills", "code-review", "SKILL.md"), "utf8");
      // Scope each pin so a matching instruction elsewhere cannot mask a narrowed review.
      const section = (source: string, start: string, end: string) =>
        source.split(start)[1]?.split(end)[0].replace(/\s+/g, " ") ?? "";
      const step = section(skill, "2. **Re-review**:", "3. **Stuckness detection");
      const cleanExit = section(skill, "**Clean exit conditions**", "**FORBIDDEN");
      const forbidden = section(skill, "**FORBIDDEN — these bypass", "### Step 6.5");
      const smart = section(skill, "## Smart Re-Review (", "**Step A");
      const nested = section(md, "### L6 — Update count", "### L6.1 — Finding disposition");
      const pin = (name: string, body: string, rule: string, regression: string) => {
        const required = (text: string) => text.includes(rule);
        paired(name, required(body), required(body) && !required(mutate(body, rule, regression)));
      };
      const deltaOnly = "Review only the delta for fixes touching four or fewer files.";
      pin("Gate Loop Step 2 full diff", step,
        "on the full `gh pr diff $PR_NUMBER` at `$FIX_HEAD` for every fix, regardless of file count.", deltaOnly);
      pin("Gate Loop Step 2 verified head", step,
        'After verifying full coverage, set `SCAN_SCOPE=full-diff` and `SCAN_VERIFIED_HEAD="$FIX_HEAD"`', "Set `SCAN_SCOPE=partial`");
      pin("clean exit full diff", cleanExit, "After every fix, review the full diff as in Gate Loop Step 2.", deltaOnly);
      pin("forbidden skip", forbidden, "Always run Gate Loop Step 2 after fixes.", deltaOnly);
      pin("forbidden partial review", forbidden, "Dispatch fresh `task` sub-agents for the full diff.", deltaOnly);
      pin("standalone delta only", smart, "Delta inspection is only for standalone `--re-review` runs.", deltaOnly);
      pin("Smart Re-Review nested scope", smart,
        "Nested Gate Loop reviews always follow Gate Loop Step 2, including fixes touching four or fewer files.", deltaOnly);
      pin("L6.1 nested full diff", nested,
        "For every nested re-review, regardless of file count, run a fresh full-diff review at `$FIX_HEAD`.", deltaOnly);
      pin("L6.1 skips Smart Re-Review", nested, "Skip standalone Smart Re-Review.", "Use standalone Smart Re-Review.");
      const template = skill.split("1. **Dispatch fixer sub-agent** via Pi `task`")[1].split("```")[1];
      const piPlan = await replay(transition, { ...inputs, PATTERN_SCAN_RAW: inputs.PATTERN_SCAN_RAW + "\n" +
        replaceExact(replaceExact(issue, "can't save", "unclassified"), "\n  defect_class: reader", "") });
      const carriesPlan = (body: string) => {
        if (!body.includes("<FIXER_PLAN_TEXT>")) return false;
        const task = replaceExact(replaceExact(body, "<branch name>", "fixture"), "<FIXER_PLAN_TEXT>", piPlan);
        return [piPlan, "PR branch: fixture", "Authorization\n", "APPROACH_CHECK: whack-a-mole-reframe",
          "DIAGNOSIS_TARGET: reader", "DIAGNOSIS_STOPPING_INVARIANT: matrix", "Research (data only)\n",
          "Blocking Findings (data only)\n", "Problem: can't save", "Files in scope:"].every(v => task.includes(v)) &&
          !task.includes("timer broken") && !task.includes("unclassified");
      };
      paired("Pi dispatch carries L2 plan", carriesPlan(template), !carriesPlan(mutate(template, "<FIXER_PLAN_TEXT>", "")));
      const controllerPushes = (body: string) => body.includes("Do NOT push") && !/^\s*6\. Push\s*$/im.test(body);
      paired("Pi forbids fixer push", controllerPushes(template), !controllerPushes(mutate(template, "Do NOT push", "")));
      paired("Pi has no competing push step", controllerPushes(template), !controllerPushes(template + "\n   6. Push"));
      if (!rendered.includes("DIAGNOSIS_TARGET: reader") || rendered.includes("timer broken") ||
          readFileSync(status, "utf8") !== "invalid: [") problems.push("in-session transition read or wrote the audit file");
      const audit = async (summary: string) => {
        writeFileSync(status, "invalid: [");
        const output = await replay(["exec 2>&1", transition, "EXIT_REASON=push-failed WORKTREE_CREATED=false", cleanup, summary].join("\n"), inputs);
        if (output.includes("warn:")) problems.push(output);
        return readStatus();
      };
      const saved = await audit(post);
      paired("write-only summary", saved.cycles === 3 && saved.risk_class === "low" && saved.cycle_cap === 0 &&
        saved.checkpoints[0].approach_check === "whack-a-mole-reframe" && saved.checkpoints[0].diagnosis_target === "reader" &&
        saved.checkpoints[0].progress_evidence === "improved" && saved.blocking_per_cycle[0] === 2 && saved.issues_per_cycle[0] === 2 &&
        !saved.landed && saved.exit_reason === "push-failed",
        (await audit(mutate(post, "'checkpoints': checkpoints(audit)", "'checkpoints': []"))).checkpoints.length === 0);
      const jsonl = readFileSync(join(dirname(status), "code-review-fix-loop.jsonl"), "utf8").trim().split("\n");
      if (JSON.parse(jsonl[0]).fix_loop_cycles !== 3 || jsonl.length !== 2) problems.push("post-loop JSONL did not append");
    });

    const finish = async (step: string, setup: string, raw = dispatched) => (await replay([
      "set -euo pipefail", init, helper, setup, step,
      'echo "$PENDING_ISSUES_JSON"', 'echo "$DISPATCH_ISSUES_JSON"', 'echo "$LANDED/end"',
    ].join("\n"), { SENT: raw, HELD: resolvedTimer, CURRENT: JSON.stringify([secondReader, delta]),
      SURVIVING_ISSUES_JSON: blocker })).split("\n");
    const union = 'UNRECONCILED_SCAN_JSON=[] UNRECONCILED_ALLOWLIST_JSON=[] PENDING_ISSUES_JSON="$HELD" DISPATCH_ISSUES_JSON="$SENT" BLOCKING_ISSUES_JSON="$CURRENT"';
    const handoffRows = async (step: string, setup = union) => {
      const [pending, sent, state] = await finish(step, setup);
      return [JSON.parse(pending), JSON.parse(sent), state];
    };
    const resurrect = mutate(mutate(mutate(cleanup, '"${DISPATCH_ISSUES_JSON-[]}"',
      '"${DISPATCH_ISSUES_JSON-[]}" "${BLOCKING_ISSUES_JSON-[]}"'), "pending, sent, prefix = inputs()",
      "pending, sent, stale, prefix = inputs()"), "valid_findings(sent)", "valid_findings(sent) + valid_findings(stale)");
    const follow = (row: object, reason: string) => ({ ...row, disposition: "follow_up", disposition_reason: reason });
    group("unlanded handoff", async (paired) => {
      paired("unlanded cleanup ignores stale blocking rows",
        isDeepStrictEqual(await handoffRows(cleanup), [[timer, reader, secondReader], [], "0/end"]),
        isDeepStrictEqual(await handoffRows(resurrect), [[timer, reader, secondReader, delta], [], "0/end"]));
    });

    const skipHandoff = mutate(cleanup, '[ "${LANDED:-0}" != 1 ]', "false");
    const historyFailure = mutate(init, "if ! read_fixer_history; then", "read_fixer_history() { return 1; }\n  if ! read_fixer_history; then");
    const unavailableReason = "the changed-file set is UNAVAILABLE - attribution cannot be checked (fail closed)";
    const staged = (row: object) => ({ ...row, disposition: "blocking", disposition_reason: unavailableReason });
    const newRow = { ...reader, file: "new.ts", location: "new.ts:15" };
    const committedRow = { ...freshReader, ...newRow };
    const suggestion = { ...reader, severity: "P3" };
    const none = { ...reader, outcome: "none" };
    const savedP3 = follow(suggestion, "P3 - recorded, never blocking");
    const savedNone = follow(none, "outcome: none - a suggestion, recorded");
    const codeAnnotation = { ...reader, origin: "annotation", file: "extensions/loop-enforcer/termination.ts" };
    const savedAnnotation = follow(codeAnnotation, "internal annotation - P3 by category; resolve by DELETION");
    const bothSaved = [savedP3, savedNone];
    const retryFiles = JSON.stringify([...CHANGED, "new.ts"]);
    const snapshot = [
      'echo "$EXIT_REASON/$LANDED"', 'echo "${PENDING_ISSUES_JSON-[]}"', 'echo "$FOLLOW_UPS_JSON"',
      'echo "${UNRECONCILED_SCAN_JSON-[]}"',
    ].join("\n");
    const retry = [
      'SKIP_LOOP=false LIVE_SHA="$HEAD_SHA" SURVIVING_ISSUES_JSON="${RETRY_ROWS-[]}" ALLOWLIST_JSON="$RETRY_FILES"',
      init, 'if [ "$FULL" = true ]; then RE_REVIEW=true; ' + reviewed + "; fi", l0, snapshot,
    ].join("\n");
    const roundTrip = async (rows: readonly unknown[], {
      first = historyFailure, step = l0, finish = cleanup, full = false, patch = {}, fn = helper, retryInit = init,
    }: { first?: string; step?: string; finish?: string; full?: boolean; patch?: Record<string, string>;
         fn?: string; retryInit?: string } = {}) => {
      const again = retryInit === init ? retry : mutate(retry, init, retryInit);
      const lines = (await replay([first, fn, step, finish, snapshot, again].join("\n"), {
        RETRY_FILES: retryFiles, FULL: String(full), SURVIVING_ISSUES_JSON: JSON.stringify(rows), ...patch,
      })).split("\n");
      const state = (i: number) => ({
        exit: lines[i], pending: JSON.parse(lines[i + 1]), follow: JSON.parse(lines[i + 2]), raw: JSON.parse(lines[i + 3]),
      });
      return { before: state(0), after: state(4) };
    };
    const discard = cleanup + "\nunset UNRECONCILED_SCAN_JSON";
    const loseScan = "UNRECONCILED_SCAN_JSON=[]\n" + cleanup;
    const movedHead = { LIVE_SHA: fixHead, ALLOWLIST_JSON: '["other.ts"]' };
    group("unpublished repair dispatch", async (paired) => {
      const repair = loop(CANONICAL_L1_FENCE, "RESEARCH_SOURCE=spec RESEARCH_DIRECTION=repair", research, l2);
      const dispatch = async (full: boolean, rows: object[], fn: string,
        { steps = repair, published, scans = [[reader]], startup = init, repeat = false }: {
          steps?: string; published?: object; scans?: object[][]; startup?: string; repeat?: boolean;
        } = {}) => {
        const [exit, pending, follow, raw, actionable, observed, held, sent, ...plan] = (await replay([
          ...scans.flatMap((_, i) => ['SKIP_LOOP=false SURVIVING_ISSUES_JSON="$SCAN_' + i + '"',
            full ? historyFailure : startup, fn, l0, cleanup]),
          'test "$UNRECONCILED_SCAN_JSON" != "[]"',
          'HEAD_SHA="$LIVE_SHA" REVIEWED_HEAD="$LIVE_SHA"',
          ...(repeat ? [retry.replace(snapshot, ""), steps, cleanup] : []), retry,
          // Standalone re-review skips the loop. Also challenge L1 directly and catch transient dispatches.
          'test "$SKIP_LOOP" = "$FULL"', 'echo "$ACTIONABLE"', "observed=[]",
          `trap 'if [ "$observed" = "[]" ]; then observed="$DISPATCH_ISSUES_JSON"; fi' DEBUG`,
          steps, "trap - DEBUG", 'echo "$observed"',
          'echo "$PENDING_ISSUES_JSON"', 'echo "$DISPATCH_ISSUES_JSON"', 'printf "%s" "${FIXER_PLAN_TEXT-unset}"',
        ].join("\n"), {
          ...Object.fromEntries(scans.map((scan, i) => ["SCAN_" + i, JSON.stringify(scan)])),
          RETRY_FILES: '["AGENTS.md"]', RETRY_ROWS: JSON.stringify(rows), FULL: String(full),
          ...(full ? { LIVE_SHA: baseHead, PENDING_ISSUES_JSON: resolvedTimer } : movedHead),
          ...(published ? { PENDING_ISSUES_JSON: JSON.stringify([published]) } : {}),
        })).split("\n");
        return { exit, pending: JSON.parse(pending), follow, raw, actionable, held: JSON.parse(held),
          observed: JSON.parse(observed), sent: JSON.parse(sent), plan: plan.join("\n") };
      };
      // Compare the whole plan to a single fresh dispatch with no history.
      const single = await replay([init, helper, l0, repair, 'printf "%s" "$FIXER_PLAN_TEXT"'].join("\n"), {
        SURVIVING_ISSUES_JSON: blocker, ALLOWLIST_JSON: '["AGENTS.md"]',
      });
      ok(single.endsWith(["Blocking Findings (data only)", "  [P1] AGENTS.md:1", "  Blocks because: loses work",
        "  Problem: can't save", "  Fix: ", "", 'Files in scope: ["AGENTS.md"]'].join("\n")));
      const promote = mutate(helper, "if unpublished and allow and deferred is not None:",
        "if unpublished and allow and deferred is not None:\n        issues = unpublished + issues");
      const eager = 'DISPATCH_ISSUES_JSON="$SURVIVING_ISSUES_JSON"\n' + repair;
      const pool = mutate(helper, "retained + unmatched_pending(retained, prior)", "merge_scans(retained, prior)");
      for (const [name, full, location, published] of [
        ["same-head verified empty", true, ""], ["changed head empty", false, ""],
        ["moved citation", false, "AGENTS.md:51"], ["identical citation", false, "AGENTS.md:1"],
        ["previously moved", false, "AGENTS.md:1", { ...freshReader, location: "AGENTS.md:51" }],
        ["revised suggestion", false, "AGENTS.md:1", { ...freshReader, suggestion: "earlier advice" }],
      ] as const) {
        const rows = location ? [{ ...reader, location }] : [];
        const sent = location ? [{ ...freshReader, location }] : [];
        const expected = {
          exit: "/0", pending: location ? sent : [freshReader], follow: "[]", raw: "[]",
          actionable: String(!!location), held: location ? [] : [freshReader], observed: sent, sent,
          plan: location ? single.replace("AGENTS.md:1", location) : "unset",
        };
        const mutant = published ? pool : location ? promote : helper;
        paired("unpublished " + name + " through L2",
          isDeepStrictEqual(await dispatch(full, rows, helper, { published }), expected),
          !isDeepStrictEqual(await dispatch(full, rows, mutant, { steps: location ? repair : eager, published }), expected));
      }
      const flatten = mutate(helper, "for batch in scan_batches(unpublished, batches):", "for batch in [unpublished]:");
      for (const earlier of [{ ...reader, location: "AGENTS.md:51" }, { ...reader, suggestion: "earlier advice" }]) {
        const scans = [[earlier], [reader]];
        const confirmed = await dispatch(false, [reader], helper, { scans });
        const distinct = await dispatch(false, [reader], helper, { scans: [[reader, earlier]] });
        const unresolved = [freshReader, { ...freshReader, ...earlier }];
        paired("separate interrupted scans versus two occurrences " + JSON.stringify(earlier),
          isDeepStrictEqual(confirmed, { exit: "/0", pending: [freshReader], follow: "[]", raw: "[]", actionable: "true",
            observed: [freshReader], held: [], sent: [freshReader], plan: single }) &&
          isDeepStrictEqual(distinct, { exit: "/0", pending: unresolved, follow: "[]", raw: "[]", actionable: "false",
            observed: [], held: unresolved, sent: [], plan: "unset" }),
          (await dispatch(false, [reader], flatten, { scans })).actionable === "false");
      }
      const moved = { ...reader, location: "AGENTS.md:51" };
      const both = [freshReader, { ...freshReader, ...moved }];
      const joint = (last: object[], startup = init) => dispatch(false, [reader], helper,
        { scans: [[reader], [moved], last], startup });
      const held = { exit: "/0", pending: both, follow: "[]", raw: "[]", actionable: "false",
        observed: [], held: both, sent: [], plan: "unset" };
      paired("a later scan reporting both citations keeps both regardless of order",
        isDeepStrictEqual(await joint([reader, moved]), held) && isDeepStrictEqual(await joint([moved, reader]), held),
        (await joint([reader, moved], mutate(init, "(not batches or fresh != batches[-1])", "prior_scan != before"))).actionable === "true");
      const { description, ...plain } = reader;
      const { disposition, disposition_reason } = freshReader;
      const skipRow = mutate(helper, "edges.append((p_idx, f_idx, 'row', 6))", "edges.append((p_idx, f_idx, 'citation', 4))");
      for (const fields of [{ description }, { description: "" }, {}]) {
        const current = { ...plain, ...fields };
        const advice = { ...current, suggestion: "earlier advice" };
        const separate = [current, advice].map(row => ({ ...row, disposition, disposition_reason }));
        const repeat = (scan: object[], fn: string) => dispatch(false, [current], fn, { scans: [scan], repeat: true });
        const expected = { ...held, pending: separate, held: separate };
        paired("cleanup preserves both suggestions in either order on retry " + JSON.stringify(fields),
          isDeepStrictEqual(await repeat([advice, current], helper), expected) &&
          isDeepStrictEqual(await repeat([current, advice], helper), expected),
          (await repeat([advice, current], skipRow)).actionable === "true");
      }
      const freshPlan = async (rows: object[]) => await replay(
        [init, helper, l0, repair, 'printf "%s" "$FIXER_PLAN_TEXT"'].join("\n"),
        { SURVIVING_ISSUES_JSON: JSON.stringify(rows), ALLOWLIST_JSON: '["AGENTS.md"]' },
      );
      const withDisp = (row: object) => ({ ...row, disposition, disposition_reason });
      const dropForced = mutate(helper, "if forced_moves:", "if False:");
      const acceptAmbig = mutate(helper, " and scc[p_node[p_idx]] != scc[f_node[f_idx]]", "");
      const dispA = { ...reader, description: "desc A" };
      const dispB = { ...reader, description: "desc B" };
      const dispBRew = { ...reader, description: "desc B reworded" };
      const dispA51 = { ...dispA, location: "AGENTS.md:51" };
      for (const priors of [[dispA, dispB], [dispB, dispA]]) {
        for (const fresh of [[dispBRew, dispA51], [dispA51, dispBRew]]) {
          const sentRows = fresh.map(withDisp);
          const expected = { exit: "/0", pending: sentRows, follow: "[]", raw: "[]", actionable: "true",
            held: [], observed: sentRows, sent: sentRows, plan: await freshPlan(fresh) };
          paired(`L2 forward move ${priors.map(r => r.description).join(",")} -> ${fresh.map(r => r.location).join(",")}`,
            isDeepStrictEqual(await dispatch(false, fresh, helper, { scans: [priors] }), expected),
            (await dispatch(false, fresh, dropForced, { scans: [priors] })).actionable === "false");
        }
      }
      const dispAOld = { ...reader, description: "desc A old" };
      const dispANew = { ...reader, description: "desc A new" };
      const dispB51 = { ...dispB, location: "AGENTS.md:51" };
      for (const priors of [[dispAOld, dispB51], [dispB51, dispAOld]]) {
        for (const fresh of [[dispANew, dispB], [dispB, dispANew]]) {
          const sentRows = fresh.map(withDisp);
          const expected = { exit: "/0", pending: sentRows, follow: "[]", raw: "[]", actionable: "true",
            held: [], observed: sentRows, sent: sentRows, plan: await freshPlan(fresh) };
          paired(`L2 reverse move ${priors.map(r => r.location).join(",")} -> ${fresh.map(r => r.location).join(",")}`,
            isDeepStrictEqual(await dispatch(false, fresh, helper, { scans: [priors] }), expected),
            (await dispatch(false, fresh, dropForced, { scans: [priors] })).actionable === "false");
        }
      }
      for (const priors of [[dispA51, dispB], [dispB, dispA51]]) {
        for (const fresh of [[dispA, dispBRew], [dispBRew, dispA]]) {
          const sentRows = fresh.map(withDisp);
          const expected = { exit: "/0", pending: sentRows, follow: "[]", raw: "[]", actionable: "true",
            held: [], observed: sentRows, sent: sentRows, plan: await freshPlan(fresh) };
          paired(`L2 required reverse move ${priors.map(r => r.location).join(",")} -> ${fresh.map(r => r.location).join(",")}`,
            isDeepStrictEqual(await dispatch(false, fresh, helper, { scans: [priors] }), expected),
            (await dispatch(false, fresh, dropForced, { scans: [priors] })).actionable === "false");
        }
      }
      const amb49 = { ...dispA, location: "AGENTS.md:49" };
      const amb50 = { ...dispA, location: "AGENTS.md:50" };
      const amb51 = { ...dispA, location: "AGENTS.md:51" };
      const amb52 = { ...dispA, location: "AGENTS.md:52" };
      for (const priors of [[amb49, amb50], [amb50, amb49]]) {
        const fresh = [amb51, amb52];
        const expectedRows = [...fresh, ...priors].map(withDisp);
        const expected = { exit: "/0", pending: expectedRows, follow: "[]", raw: "[]", actionable: "false",
          observed: [], held: expectedRows, sent: [], plan: "unset" };
        paired(`L2 ambiguous symmetric shift fails closed ${priors.map(r => r.location).join(",")}`,
          isDeepStrictEqual(await dispatch(false, fresh, helper, { scans: [priors] }), expected),
          (await dispatch(false, fresh, acceptAmbig, { scans: [priors] })).actionable === "true");
      }
    });
    group("unpublished inputs", async (paired) => {
      const first = ['python3() { return 7; }', init, 'unset -f python3'].join("\n");
      const opts = { first, full: true, patch: { PENDING_ISSUES_JSON: resolvedTimer } };
      const result = await roundTrip([newRow], opts);
      const fold = mutate(helper, "retained = unmatched_pending(rows, retained) + rows", "prior = rows + prior");
      paired("same-head empty full retry clears only published blockers",
        isDeepStrictEqual(result.before, { exit: "tool-unavailable/0", pending: [staged(newRow), timer], follow: [], raw: [newRow] }) &&
        isDeepStrictEqual(result.after, { exit: "/0", pending: [committedRow], follow: [], raw: [] }),
        (await roundTrip([newRow], { ...opts, fn: fold })).after.exit === "clean/1");

      const truncated = issue + "\nISSUE:\n  severity: P1";
      const recoverQueue = async (finish: string) => (await replay([
        init, helper, 'UNRECONCILED_INPUTS=("P$RAW") UNRECONCILED_ALLOWLIST_JSON="$ALLOWLIST_JSON"',
        finish, 'if [ "${UNRECONCILED_INPUTS[0]-}" = "P$RAW" ]; then echo held; else echo lost; fi',
        'echo "$UNRECONCILED_SCAN_JSON"', 'echo "$PENDING_ISSUES_JSON"', retry,
      ].join("\n"), { SURVIVING_ISSUES_JSON: blocker, RAW: truncated, RETRY_FILES: retryFiles, FULL: "true" })).split("\n");
      const [queue, saved, pending, exit] = await recoverQueue(cleanup);
      const lost = await recoverQueue(mutate(cleanup, '"held" if rejected else "ready"', '"ready"'));
      paired("truncated ISSUE after complete P1 holds raw input and prevents publication",
        queue === "held" && isDeepStrictEqual(JSON.parse(saved), [reader]) &&
        isDeepStrictEqual(JSON.parse(pending), [staged(reader)]) && exit === "tool-unavailable/0",
        lost[0] === "lost" && lost[1] === "[]" && lost[3] === "clean/1");
    });

    group("changed filename bytes", async (paired) => {
      const file = "new.ts\u0085";
      const row = { ...correctness, file, severity: "P1" };
      const files = ["other.ts ", file];
      const run = async (pre: string) => (await replay([
        pre, initialize, 'CURRENT_ISSUES_JSON="$SURVIVING_ISSUES_JSON"', l0,
        'echo "$ALLOWLIST_JSON"', 'echo "$LANDED/$PENDING_ISSUES_JSON"',
        "CYCLE=1 LANDED=0", verified, loop(disposition, totals, detect),
        'echo "$CHANGED_FILES_JSON"', 'echo "$LANDED/$PENDING_ISSUES_JSON"',
      ].join("\n"), { PR_DIFF_FILES: files.join("\r\n") + "\r\n", SURVIVING_ISSUES_JSON: JSON.stringify([row]) })).split("\n");
      const good = await run(setup);
      const stripped = await run(mutate(setup, 'line[:-1] if line.endswith("\\r") else line', "line.rstrip()"));
      for (const [i, phase] of [[0, "L0"], [2, "L6.1"]] as const) {
        paired(phase + " preserves final U+0085",
          real.dispositionOf(row, files).verdict === "blocking" && isDeepStrictEqual(JSON.parse(good[i]), files) &&
          good[i + 1].startsWith("0/") && JSON.parse(good[i + 1].slice(2))[0]?.file === file,
          stripped[i + 1] === "1/[]");
      }
    });

    group("finite cycle histories", async (paired) => {
      const permissive = mutate(mutate(mutate(count, "cycle_counts(files)", "json.loads(files)"),
        "json_text(", "json.dumps("), "cycle_counts(sys.stdin.read())", "json.load(sys.stdin)");
      const unchecked = mutate(log, "history = checkpoints(sys.stdin.read())", "history = json.load(sys.stdin)");
      const cases = ["NaN", "Infinity", "-Infinity", "1e400", "true", '"1"'];
      const exercise = async (key: string, step: string) => (await replay([
        init, "for value in " + cases.map(v => "'" + v + "'").join(" ") + "; do", 'CYCLE=1 CYCLE_FILE_COUNT=1 EXIT_REASON=""',
        key + '="[$value]"', loop(step, 'echo accepted; continue 2'),
        'echo "$EXIT_REASON/$LOOP_CYCLES/$LANDED"', 'done',
      ].join("\n"))).split("\n");
      for (const [key, step, weak] of [
        ["FILES_CHANGED_PER_CYCLE_JSON", count, permissive],
        ["CHECKPOINTS_JSON", count, mutate(count, "checkpoints(audit)", "pass")],
        ["CHECKPOINTS_JSON", log, mutate(unchecked, "json_text(history)", "json.dumps(history)")],
      ]) {
        const rejected = await exercise(key, step);
        const accepted = await exercise(key, weak);
        cases.forEach((value, i) => paired((step === log ? "L7 " : "L6 ") + key + " " + value,
          rejected[i] === "tool-unavailable/0/0", accepted[i] === "accepted"));
      }
      const overwritten = async (fn: string) => replay([
        init, fn, "CYCLE=1 CYCLE_FILE_COUNT=1", 'CHECKPOINTS_JSON=\'[{"cycle":"1","prior":1e400,"prior":null}]\'',
        verified, loop(readScan), 'echo "$EXIT_REASON/$LOOP_CYCLES/$LANDED"',
      ].join("\n"), { PATTERN_SCAN_RAW: emptyScan });
      paired("overflow before a repeated key cannot land a clean cycle",
        await overwritten(helper) === "tool-unavailable/0/0",
        await overwritten(mutate(helper, "parse_float=finite_float, ", "")) === "clean/1/1");
    });

    group("pre-L0 recovery", async (paired) => {
      for (const [name, first, patch] of [["history", historyFailure, {}], ["head", init, movedHead]] as const) {
        const options = { first, patch };
        const { before, after } = await roundTrip([newRow], options);
        paired(name + " keeps new.ts:15 through an ordinary retry",
          isDeepStrictEqual(before, { exit: "git-error/0", pending: [staged(newRow)], follow: [], raw: [newRow] }) &&
          isDeepStrictEqual(after, { exit: "/0", pending: [committedRow], follow: [], raw: [] }),
          (await roundTrip([newRow], { ...options, finish: loseScan })).after.exit === "clean/1");
        const stale = mutate(first, "UNRECONCILED_ALLOWLIST_JSON='[]'", 'UNRECONCILED_ALLOWLIST_JSON="$ALLOWLIST_JSON"');
        paired(name + " cannot bind unverified scope", after.pending.length === 1,
          (await roundTrip([newRow], { first: stale, patch: movedHead })).after.exit === "proportional-capped/1");
        const annotation = await roundTrip([codeAnnotation], { ...options, full: true });
        paired(name + " preserves the internal annotation", isDeepStrictEqual(annotation.before.follow, [savedAnnotation]) &&
          isDeepStrictEqual(annotation.after.follow, [savedAnnotation]) && annotation.after.exit === "proportional-capped/1",
          (await roundTrip([codeAnnotation], { ...options, full: true, finish: loseScan })).after.exit === "clean/1");
      }
      const inherited = { UNRECONCILED_SCAN_JSON: "[]", UNRECONCILED_ALLOWLIST_JSON: '["other.ts"]' };
      paired("inherited allowlist cannot demote P1",
        isDeepStrictEqual((await roundTrip([newRow], { patch: inherited })).after.pending, [committedRow]),
        (await roundTrip([newRow], { patch: inherited, first: mutate(historyFailure, "UNRECONCILED_ALLOWLIST_JSON='[]'", ":") })).after.exit === "proportional-capped/1");
      const repeated = { PENDING_ISSUES_JSON: JSON.stringify([freshReader]) };
      paired("repeated blocker reconciles once",
        isDeepStrictEqual((await roundTrip([reader], { patch: repeated })).after.pending, [freshReader]),
        (await roundTrip([reader], { patch: repeated, fn: mutate(helper, "if row in staged:", "if False:") })).after.pending.length === 2);
      const doc = { ...reader, origin: "annotation" };
      paired("executable annotation remains pending",
        isDeepStrictEqual((await roundTrip([doc])).after.pending, [{ ...freshReader, origin: "annotation" }]),
        (await roundTrip([doc], { finish: loseScan })).after.exit === "clean/1");
    });

    group("reclassify provisional blockers", async (paired) => {
      const suggestions = [suggestion, none];
      const late = [l0, "CYCLE=1 DIFF_FAIL=1", loop(scan, disposition)].join("\n");
      const raw = [p3, mutate(issue, "loses work", "none")].join("\n");
      for (const [name, first, patch, rows] of [
        ["history", historyFailure, {}, suggestions],
        ["pre-L0", init, { ALLOWLIST_JSON: "[]", LIVE_SHA: fixHead }, suggestions],
        ["pre-L6.1", init, { PATTERN_SCAN_RAW: raw }, [reader]],
      ] as const) {
        const options = { first, step: name === "pre-L6.1" ? late : l0, patch: patch as Record<string, string>, full: true };
        const { before, after } = await roundTrip(rows, options);
        const expected = suggestions.map(staged);
        if (name === "pre-L6.1") expected.push(freshReader);
        paired(name + " fails closed then preserves both suggestions",
          isDeepStrictEqual(before, { exit: "git-error/0", pending: expected, follow: [], raw: suggestions }) &&
          isDeepStrictEqual(after, { exit: "proportional-capped/1", pending: [], follow: bothSaved, raw: [] }),
          (await roundTrip(rows, { ...options, finish: discard })).after.exit === "clean/1");
      }
      const mixed = [reader, suggestion, none];
      const ordinary = await roundTrip(mixed);
      paired("ordinary retry removes only unavailable placeholders",
        isDeepStrictEqual(ordinary.after, { exit: "/0", pending: [freshReader], follow: bothSaved, raw: [] }),
        isDeepStrictEqual((await roundTrip(mixed, { fn: mutate(helper, "if row in staged:", "if False:") })).after.pending,
          [freshReader, staged(suggestion), staged(none)]));
      const existing = { ...staged(suggestion), description: "different blocker" };
      const patch = { PENDING_ISSUES_JSON: JSON.stringify([existing]) };
      paired("unrelated pending citation survives", isDeepStrictEqual((await roundTrip([suggestion], { patch })).after.pending, [existing]),
        (await roundTrip([suggestion], { patch, fn: mutate(helper, "staged.remove(row)", "staged.clear(); held.clear()") })).after.exit === "proportional-capped/1");
      const identical = { PENDING_ISSUES_JSON: JSON.stringify([staged(suggestion)]) };
      const collision = await roundTrip([suggestion], { patch: identical });
      const collapse = mutate(init, "pending[:size] + unique(pending[size:] + dispatched)", "unique(pending + dispatched)");
      paired("consume only the staged copy of an identical pending row",
        isDeepStrictEqual(collision.before.pending, [staged(suggestion), staged(suggestion)]) &&
        isDeepStrictEqual(collision.after, { exit: "/0", pending: [staged(suggestion)], follow: [savedP3], raw: [] }),
        (await roundTrip([suggestion], { patch: identical, retryInit: collapse })).after.exit === "proportional-capped/1");
      const failedStage = mutate(cleanup, '") &&\n       IFS=', '"; exit 7) &&\n       IFS=');
      paired("a failed staging attempt owns no pending rows",
        isDeepStrictEqual((await roundTrip([suggestion], { patch: identical, finish: failedStage })).after.pending, [staged(suggestion)]),
        (await roundTrip([suggestion], { patch: identical, finish: failedStage + "\nUNRECONCILED_PREFIX=1" })).after.pending.length === 0);
      const multiple = { UNRECONCILED_SCAN_JSON: JSON.stringify(mixed) };
      const merged = await roundTrip([newRow], { first: init, patch: { ...multiple, ...movedHead } });
      paired("consecutive interruptions preserve both scans", isDeepStrictEqual(merged.before.raw, [...mixed, newRow]) &&
        isDeepStrictEqual(merged.after.pending, [freshReader, committedRow]) && isDeepStrictEqual(merged.after.follow, bothSaved),
        (await roundTrip([newRow], { first: mutate(historyFailure, "unmatched + fresh", "fresh"), patch: multiple })).after.follow.length === 0);
      const prior = { FOLLOW_UPS_JSON: JSON.stringify([savedP3, savedAnnotation, savedNone]) };
      const repeated = [...suggestions, ...suggestions];
      const combined = await roundTrip(repeated, { full: true, patch: prior });
      paired("deduplicate fresh suggestions at publication", isDeepStrictEqual(combined.after.follow, [...bothSaved, savedAnnotation]),
        (await roundTrip(repeated, { full: true, fn: mutate(helper, "unique(follow_ups + history)", "follow_ups + history") })).after.follow.length === 4);
      paired("preserve prior follow-ups", combined.after.follow.length === 3,
        (await roundTrip(repeated, { full: true, patch: prior, finish: cleanup + "\nFOLLOW_UPS_JSON=[]" })).after.follow.length === 2);
    });

    group("canonical follow-ups", async (paired) => {
      for (const [name, row, reason] of [
        ["null severity", { ...none, severity: null }, savedNone.disposition_reason],
        ["process suggestion", { ...none, origin: "process", file: null }, "about the change own process prose - resolve by DELETION"],
        ["process", { ...reader, origin: "process" }, "about the change own process prose - resolve by DELETION"],
        ["pre-existing", { ...reader, origin: "pre-existing" }, "pre-existing code the change does not touch - file an issue"],
        ["out of diff", { ...reader, file: "outside.ts" }, "not attributable to this change - file an issue"],
      ] as const) {
        const { after } = await roundTrip([row], { full: true });
        paired("pre-L0 routes " + name, after.exit === "proportional-capped/1" && isDeepStrictEqual(after.follow, [follow(row, reason)]),
          (await roundTrip([row], { full: true, finish: loseScan })).after.exit === "clean/1");
      }
      for (const [name, row, reason] of [
        ["malformed P3", { ...suggestion, file: null }, "blank, null, or dot/slash-only diff path (malformed - treated as blocking)"],
        ["non-object", 123, "non-object finding (malformed - treated as blocking)"],
      ] as const) {
        const finding = typeof row === "number" ? { malformed_value: row } : row;
        const { before, after } = await roundTrip([row]);
        paired(name + " remains pending", isDeepStrictEqual(after.pending, [{ ...finding, disposition: "blocking", disposition_reason: reason }]) &&
          isDeepStrictEqual(before.pending, after.pending), (await roundTrip([row], { finish: loseScan })).after.exit === "clean/1");
      }
    });

    group("corrupt partitions", async (paired) => {
      for (const [key, invalid] of [["PENDING_ISSUES_JSON", "["], ["DISPATCH_ISSUES_JSON", "[null]"],
        ...["", "{}", "[", "[null]"].map(raw => ["FOLLOW_UPS_JSON", raw])]) {
        const run = async (finish: string) => (await replay([
          init, helper, l0, finish, 'echo "$EXIT_REASON/$LANDED"', 'echo "${UNRECONCILED_SCAN_JSON-[]}"',
          'echo "saved/$' + key + '"', 'echo "${PENDING_ISSUES_JSON-[]}"', "SKIP_LOOP=false", init,
          'echo "$EXIT_REASON/$SKIP_LOOP"', key + "=[]", retry,
        ].join("\n"), { [key]: invalid, SURVIVING_ISSUES_JSON: blocker, FULL: "false", RETRY_FILES: retryFiles })).split("\n");
        const [exit, raw, saved, pending, rejected, state, recovered] = await run(cleanup);
        paired(key + " " + invalid + " retains scan until repaired", exit === "tool-unavailable/0" &&
          saved === "saved/" + invalid && isDeepStrictEqual(JSON.parse(raw), [reader]) && rejected === "tool-unavailable/true" &&
          (key !== "FOLLOW_UPS_JSON" || isDeepStrictEqual(JSON.parse(pending), [staged(reader)])) &&
          state === "/0" && isDeepStrictEqual(JSON.parse(recovered), [freshReader]),
          (await run(discard))[1] === "[]");
      }
      for (const raw of ["[", '{"a":1}', "[NaN]", "[Infinity]", "[".repeat(30000), '[{"n":1e400}]']) {
        const run = async (finish: string) => (await replay([
          init, helper, l0, finish, 'echo "$EXIT_REASON/$LANDED"', 'echo "$PENDING_ISSUES_JSON"',
          'echo "$UNRECONCILED_SCAN_JSON"', 'test "${UNRECONCILED_INPUTS[0]-}" = "J$SURVIVING_ISSUES_JSON"',
          'UNRECONCILED_INPUTS=("J[]")', retry,
        ].join("\n"), { SURVIVING_ISSUES_JSON: raw, UNRECONCILED_SCAN_JSON: JSON.stringify([newRow]),
          PENDING_ISSUES_JSON: resolvedTimer, DISPATCH_ISSUES_JSON: blocker, RETRY_FILES: retryFiles, FULL: "false" })).split("\n");
        const [exit, pending, saved, state, recovered] = await run(cleanup);
        paired("bad new scan cannot poison inherited recovery " + raw.slice(0, 12),
          exit === "tool-unavailable/0" && isDeepStrictEqual(JSON.parse(pending), [staged(newRow), timer, reader]) &&
          isDeepStrictEqual(JSON.parse(saved), [newRow]) && state === "/0" &&
          isDeepStrictEqual(JSON.parse(recovered), [committedRow, timer, reader]),
          isDeepStrictEqual(JSON.parse((await run(skipHandoff))[1]), [timer]));
      }
    });

    group("finite JSON", async (paired) => {
      const overflow = '[{"n":1e400}]';
      const unsafe = (fn: string) => mutate(mutate(fn, "parse_float=finite_float, ", ""),
        "allow_nan=False, **options", "allow_nan=True, **options");
      for (const key of ["PENDING_ISSUES_JSON", "DISPATCH_ISSUES_JSON", "FOLLOW_UPS_JSON", "SURVIVING_ISSUES_JSON", "UNRECONCILED_SCAN_JSON"]) {
        const inputs = { [key]: overflow };
        paired("finite " + key, await recovery(inputs) === "tool-unavailable/true", await recovery(inputs, unsafe(init)) === "/false");
      }
      const invalid = 'UNRECONCILED_SCAN_JSON=\'' + overflow + '\' UNRECONCILED_ALLOWLIST_JSON="$ALLOWLIST_JSON"';
      const recover = (fn: string) => replay([init, fn, invalid, cleanup, 'echo "$UNRECONCILED_SCAN_JSON"'].join("\n"));
      paired("recovery rejects non-finite raw scan", await recover(helper) === overflow,
        await recover(unsafe(helper)) === "[]");
      const badFollow = 'FOLLOW_UPS_JSON=\'' + overflow + "'";
      for (const [stage, body] of [["L0", l0], ["L6.1", loop(verified, scan, disposition)]]) {
        const run = (fn: string) => replay([init, fn, "CYCLE=1", badFollow, body, 'echo "$EXIT_REASON/$LANDED"'].join("\n"),
          { PATTERN_SCAN_RAW: issue, SURVIVING_ISSUES_JSON: blocker });
        paired(stage + " rejects nonfinite history", await run(helper) === "tool-unavailable/0",
          await run(unsafe(helper)) === "/0");
      }
    });

    group("input custody before validation", async (paired) => {
      const fail = 'python3() { command python3 "$@"; return 7; }';
      const restore = 'unset -f python3';
      const patch = { SURVIVING_ISSUES_JSON: JSON.stringify([newRow]), RETRY_FILES: retryFiles, FULL: "false" };
      for (const mode of modes) {
        const run = async (first: string, repair: string, finish = cleanup) => (await replay([
          mode, first, helper, l0, finish, 'echo "$EXIT_REASON/$LANDED"', repair, retry,
        ].join("\n"), patch)).split("\n");
        for (const [name, first, repair] of [
          ["corrupt inherited scan", "UNRECONCILED_SCAN_JSON='['\n" + init, "UNRECONCILED_SCAN_JSON=[]"],
          ["overflowing inherited scan", `UNRECONCILED_SCAN_JSON='[{"n":1e400}]'\n` + init, "UNRECONCILED_SCAN_JSON=[]"],
          ["failed initializer", [fail, init, restore].join("\n"), ":"],
          ["failure through cleanup", fail + "\n" + init, restore],
        ]) {
          const [failure, state, rows] = await run(first, repair);
          paired(name + " preserves valid new input " + mode,
            failure === "tool-unavailable/0" && state === "/0" && isDeepStrictEqual(JSON.parse(rows), [committedRow]),
            (await run(first, repair, "unset UNRECONCILED_INPUTS\n" + cleanup))[1] === "clean/1");
        }
        const received = async (fault: string, finish: string, restoreTool: string) => (await replay([
          mode, init, helper, l0, "CYCLE=1", fault, loop(scan), finish, restoreTool,
          'echo "$EXIT_REASON/$LANDED"', 'LIVE_SHA="$HEAD_SHA"', retry,
        ].join("\n"), { ...patch, ALLOWLIST_JSON: retryFiles, PATTERN_SCAN_RAW: [issue, p3].join("\n") })).split("\n");
        for (const [reason, fault, restoreTool] of [
          ["git-error", "LIVE_SHA=" + fixHead, ":"], ["tool-unavailable", fail, restore],
        ]) {
          const [failure, state, rows, follow] = await received(fault, cleanup, restoreTool);
          paired("received L6 input survives " + reason + mode,
            failure === reason + "/0" && state === "/0" && isDeepStrictEqual(JSON.parse(rows), [freshReader, committedRow]) &&
            isDeepStrictEqual(JSON.parse(follow), [savedP3]),
            (await received(fault, "unset UNRECONCILED_INPUTS\n" + loseScan, restoreTool))[3] === "[]");
        }
      }
    });

    group("streaming and recovery status", async (paired) => {
      const large = [
        'python3() { local arg; for arg in "$@"; do [ "${#arg}" -lt 131072 ] || return 7; done; command python3 "$@"; }',
        'description=$(printf "%066000d" 0)',
        'SURVIVING_ISSUES_JSON=$(printf \'[{"severity":"P1","origin":"diff","file":"new.ts","location":"new.ts:15","description":"%s","outcome":"loss"},{"severity":"P1","origin":"diff","file":"new.ts","location":"new.ts:16","description":"%s","outcome":"loss"}]\' "$description" "$description")',
      ].join("\n");
      const run = async (finish: string) => (await replay([large, historyFailure, helper, l0, finish, snapshot, retry].join("\n"),
        { RETRY_FILES: retryFiles, FULL: "false" })).split("\n");
      const largeResult = await run(cleanup);
      paired("two 66 KB findings survive recovery and publication",
        largeResult[0] === "git-error/0" && largeResult[4] === "/0" && largeResult[7] === "[]" &&
        [1, 3, 5].every(i => isDeepStrictEqual(JSON.parse(largeResult[i]).map((row: typeof reader) =>
          [row.location, row.description.length]), [["new.ts:15", 66000], ["new.ts:16", 66000]])),
        (await run(mutate(cleanup, "recovered=$(review_findings", 'recovered=$(python3 -c "pass" "$UNRECONCILED_SCAN_JSON" && review_findings')))[1] === "[]");
      const startup = (before: string, after: string) => replay([
        "set -euo pipefail", 'export SURVIVING_ISSUES_JSON result=""', large, before, after, l0,
        'if [[ $(export -p) == *" result="* ]]; then echo leaked; exit; fi',
        cleanup, 'echo "$EXIT_REASON/$LANDED/${#PENDING_ISSUES_JSON}"',
      ].join("\n"), { PR_DIFF_FILES: "new.ts" });
      // Detect a leak portably even on systems without a per-string exec limit.
      const late = mutate(setup, guard, 'if [[ $(export -p) == *" SURVIVING_ISSUES_JSON="* ]]; then echo leaked; exit; fi\n');
      const started = await startup(setup, initialize);
      paired("large exported scan is safe before the first setup command and through cleanup",
        started.startsWith("/0/") && Number(started.split("/")[2]) > 132000,
        await startup(late, guard + initialize) === "leaked");
      paired("large disposition result stays local", started.startsWith("/0/"),
        await startup(mutate(setup, "result init_out", "init_out"), initialize) === "leaked");
      const inherited = (initialize: string) => replay([large,
        'export PRIOR_UNRECONCILED_JSON="[]" UNRECONCILED_ALLOWLIST_JSON="[]"',
        'UNRECONCILED_SCAN_JSON="$SURVIVING_ISSUES_JSON" SURVIVING_ISSUES_JSON="[]"',
        initialize, helper, l0, 'echo "$EXIT_REASON/$LANDED"',
        'export -p | grep -E " (PRIOR_UNRECONCILED_JSON|UNRECONCILED_ALLOWLIST_JSON)=" >/dev/null && echo leaked || :',
      ].join("\n"), { ALLOWLIST_JSON: retryFiles });
      const leak = mutate(init, "PRIOR_UNRECONCILED_JSON UNRECONCILED_ALLOWLIST_JSON CHANGED_FILES_JSON", "CHANGED_FILES_JSON");
      paired("inherited exports cannot put large scans in child environments",
        await inherited(init) === "/0", await inherited(leak) !== "/0");
      const failure = mutate(cleanup, '") &&\n       IFS=', '"; exit 7) &&\n       IFS=');
      const verifiedAbort = mutate(l0, "result=$(review_findings", "result=$(false");
      const opts = { first: init, step: verifiedAbort, patch: { ALLOWLIST_JSON: retryFiles } };
      const stage = 'print(scan, batches, "held" if rejected else "ready", sep="\\t")';
      const failedStage = 'UNRECONCILED_INPUTS=("J$QUEUED")\n' + mutate(cleanup, stage, stage + "\n    raise SystemExit(7)");
      const queued = { ...opts, patch: { ...opts.patch, QUEUED: JSON.stringify([suggestion]) } };
      const pendingStage = await roundTrip([newRow], { ...queued, finish: failedStage });
      paired("a failed queued input cannot publish an older scan against verified scope",
        isDeepStrictEqual(pendingStage.before.raw, [newRow]) && isDeepStrictEqual(pendingStage.before.pending, [staged(newRow)]) &&
        isDeepStrictEqual(pendingStage.after, { exit: "/0", pending: [committedRow], follow: [savedP3], raw: [] }),
        (await roundTrip([newRow], { ...queued, finish: mutate(failedStage, "UNRECONCILED_ALLOWLIST_JSON='[]'", ":") })).before.raw.length === 0);
      const failed = await roundTrip([newRow], { ...opts, finish: failure });
      paired("nonzero recovery status retains raw P1 despite complete stdout",
        isDeepStrictEqual(failed.before, { exit: "tool-unavailable/0", raw: [newRow], pending: [], follow: [] }) &&
        isDeepStrictEqual(failed.after.pending, [committedRow]),
        (await roundTrip([newRow], { ...opts, finish: failure + "\nunset UNRECONCILED_SCAN_JSON" })).after.exit === "clean/1");
      const success = await roundTrip([newRow], opts);
      paired("verified recovery publishes and consumes raw scan",
        isDeepStrictEqual(success.before, { exit: "tool-unavailable/0", raw: [], pending: [committedRow], follow: [] }),
        (await roundTrip([newRow], { ...opts, finish: mutate(cleanup, '[ "$publication" = verified ]', "false") })).before.raw.length === 1);
    });
    group("handoff after landing", async (paired) => {
      for (const mode of ["FIXER_ENABLED=false", "RE_REVIEW=true"]) {
        const exit = (step: string) => [mode, reviewed, step, 'test "$SKIP_LOOP" = true'].join("\n");
        paired("cleanup retains L0 blocker after " + mode,
          isDeepStrictEqual(await handoffRows(cleanup, exit(l0)), [[freshReader], [], "0/end"]),
          isDeepStrictEqual(await handoffRows(cleanup, exit(keepPending(l0))), [[], [], "0/end"]));
      }
      const landedSetup = 'LANDED=1 UNRECONCILED_SCAN_JSON=[] UNRECONCILED_ALLOWLIST_JSON=[] DISPATCH_ISSUES_JSON="$SENT"';
      paired("landed cleanup ignores stale rows", isDeepStrictEqual(await handoffRows(cleanup, landedSetup), [[], [reader, secondReader], "1/end"]),
        isDeepStrictEqual(await handoffRows(mutate(cleanup, '[ "${LANDED:-0}" != 1 ]', "true"), landedSetup),
          [[reader, secondReader], [], "1/end"]));
      paired("cleanup recovers L3 abort before initialization",
        isDeepStrictEqual(await afterAbort([delta], "", dropDispatch, l0, cleanup), [...abortedDispatch, ...deltaState(timer, reader)]),
        isDeepStrictEqual(await afterAbort([delta], "", dropDispatch, l0, skipHandoff), [...abortedDispatch, ...deltaState(timer)]));
    });

    group("interrupted scan", async (paired) => {
      const oldDispatch = { ...reader, file: "old.ts", location: "old.ts:10" };
      const newFinding = { ...reader, file: "new.ts", location: "new.ts:15" };
      const unverifiedNew = { ...newFinding, disposition: "blocking",
        disposition_reason: "the changed-file set is UNAVAILABLE - attribution cannot be checked (fail closed)" };
      const verifiedNew = { ...freshReader, ...newFinding };
      const newIssue = mutateAll(mutate(issue, "AGENTS.md:1", "new.ts:15"), "AGENTS.md", "new.ts");
      const interruptedScan = async (parse: string, reconcile: string, patch: Record<string, string> = {}) => {
        const [exit, held, sent, deferred] = (await replay([
          init, helper, l0, 'DISPATCH_ISSUES_JSON="$PENDING_ISSUES_JSON" PENDING_ISSUES_JSON="[]" CYCLE=1', faultTools,
          loop(parse, reconcile), cleanup, 'echo "$EXIT_REASON/$LANDED"', 'echo "$PENDING_ISSUES_JSON"',
          'echo "$DISPATCH_ISSUES_JSON"', 'echo "$FOLLOW_UPS_JSON"',
        ].join("\n"), { SURVIVING_ISSUES_JSON: JSON.stringify([oldDispatch]), ALLOWLIST_JSON: '["old.ts"]',
          PATTERN_SCAN_RAW: newIssue, PR_DIFF_FILES: "old.ts\nnew.ts", ...patch })).split("\n");
        return [exit, JSON.parse(held), JSON.parse(sent), JSON.parse(deferred)];
      };
      const heldOld = { ...freshReader, ...oldDispatch };
      const interrupted = ["git-error/0", [unverifiedNew, heldOld], [], []];
      const missingScan = mutate(scan, 'UNRECONCILED_SCAN_JSON="$CURRENT_ISSUES_JSON"', ":");
      for (const [name, reconcile, patch] of [
        ["failed diff", disposition, failedDiff], ["head before diff", beforeFetch, {}], ["head after diff", afterFetch, {}],
      ] as const) {
        paired("L6.1 " + name + " retains new.ts:15 and dispatched old.ts:10",
          isDeepStrictEqual(await interruptedScan(scan, reconcile, patch), interrupted),
          isDeepStrictEqual(await interruptedScan(missingScan, reconcile, patch), ["git-error/0", [heldOld], [], []]));
      }
      const staleScope = mutate(scan, "UNRECONCILED_ALLOWLIST_JSON='[]'", 'UNRECONCILED_ALLOWLIST_JSON="$ALLOWLIST_JSON"');
      paired("interrupted L6 never attributes new files against pre-fix scope",
        isDeepStrictEqual(await interruptedScan(scan, disposition, failedDiff), interrupted),
        isDeepStrictEqual(await interruptedScan(staleScope, disposition, failedDiff),
          ["git-error/0", [heldOld], [], [follow(newFinding, "not attributable to this change - file an issue")]]));
      for (const [name, failure] of [["prior", mutate(disposition, '"${DISPATCH_ISSUES_JSON-[]}"', '"["')],
        ["classification", mutate(disposition, "result=$(review_findings", "result=$(false")]]) {
        paired("L6.1 " + name + " failure uses verified changed files",
          isDeepStrictEqual(await interruptedScan(scan, failure), ["tool-unavailable/0", [verifiedNew, heldOld], [], []]),
          isDeepStrictEqual(await interruptedScan(scan, mutate(failure, 'UNRECONCILED_ALLOWLIST_JSON="$CHANGED_FILES_JSON"', ":")),
            ["tool-unavailable/0", [unverifiedNew, heldOld], [], []]));
      }
    });

    group("superseded citations", async (paired) => {
      for (const [file, from, to] of [["src/a.ts", "10", "11"], ["AGENTS.md", "1", "51"]]) {
        const old = { ...freshReader, file, location: file + ":" + from };
        const moved = { ...old, location: file + ":" + to };
        const patch = { PENDING_ISSUES_JSON: JSON.stringify([old]), SURVIVING_ISSUES_JSON: JSON.stringify([moved]),
          PR_DIFF_FILES: file, ALLOWLIST_JSON: JSON.stringify([file]), OLD: JSON.stringify([old]),
          PATTERN_SCAN_RAW: replaceExact(file === "AGENTS.md" ? issue : replaceExact(issue, "file: AGENTS.md", "file: " + file),
            "AGENTS.md:1", moved.location),
          FRESH: "[]" };
        for (const [stage, step] of [
          ["L0", "RE_REVIEW=true\n" + l0],
          ["L6.1", ["UNRECONCILED_SCAN_JSON=[] UNRECONCILED_ALLOWLIST_JSON=[] CYCLE=2 CYCLE_FILE_COUNT=1", partialScope, loop(readScan)].join("\n")],
        ]) {
          const shift = async (finish: string) => await continued([step, 'BLOCKING_ISSUES_JSON="$OLD" SURVIVING_ISSUES_JSON="$OLD"', finish].join("\n"), patch);
          const published = async (body: string) => replay([init, helper, body,
            'echo "$UNRECONCILED_SCAN_JSON/$UNRECONCILED_ALLOWLIST_JSON"'].join("\n"), patch);
          paired(stage + " clears the reconciled scan " + old.location, await published(step) === "[]/[]",
            await published(mutate(step, "UNRECONCILED_SCAN_JSON='[]'", ":")) !== "[]/[]");
          paired(stage + " excludes superseded surviving citation " + old.location,
            isDeepStrictEqual(await shift(cleanup), ["exit/", "0/false", [moved], [moved]]),
            isDeepStrictEqual(await shift('UNRECONCILED_SCAN_JSON="$SURVIVING_ISSUES_JSON" UNRECONCILED_ALLOWLIST_JSON="$ALLOWLIST_JSON"\n' + cleanup),
              ["exit/", "0/false", [old], [old]]));
          paired(stage + " keeps only " + moved.location + " across cleanup and delta",
            isDeepStrictEqual(await shift(cleanup), ["exit/", "0/false", [moved], [moved]]),
            isDeepStrictEqual(await shift(resurrect), ["exit/", "0/false", [moved, old], [moved, old]]));
        }
      }
      const ignoreMalformed = mutate(cleanup, '"${DISPATCH_ISSUES_JSON-[]}"', '"[]"');
      for (const raw of ["", "[", "{}", "[null]", '[{"n":NaN}]', '[{"n":Infinity}]']) {
        paired("malformed cleanup preserves inputs " + raw,
          isDeepStrictEqual(await finish(cleanup, union, raw), [resolvedTimer, raw, "0/end"]),
          (await finish(ignoreMalformed, union, raw))[1] === "[]");
      }
    });

    group("file count audit", async (paired, _, root) => {
      const replay = replayIn(root);
      const status = join(root, "operations/logs/cycle-status.yaml");
      mkdirSync(dirname(status), { recursive: true });
      const readStatus = () => JSON.parse(execFileSync("python3", ["-c",
        "import json,sys,yaml; print(json.dumps(yaml.safe_load(open(sys.argv[1]))))", status], { encoding: "utf8" }));
      const fileAudit = async (step: string, patch: Record<string, string> = {}, zero = false) => {
        writeFileSync(status, "null");
        await replay([init, helper, verified, faultTools, 'CYCLE=3 CYCLE_FILE_COUNT=1 FILES_CHANGED_PER_CYCLE_JSON="[1,2]"',
          zero ? 'CYCLE=2 CYCLE_FILE_COUNT=0 FILES_CHANGED_PER_CYCLE_JSON="[0]"' : "",
          loop(step), 'test -z "${NEXT_FILES_CHANGED+x}"', cleanup, post].join("\n"),
        { LOOP_CYCLES: zero ? "1" : "2", PATTERN_SCAN_RAW: emptyScan, ...patch });
        const summary = readStatus();
        return [summary.exit_reason, summary.cycles, summary.files_changed_per_cycle];
      };
      const eager = (step: string) => mutate(step, 'if [ "$ZERO_PROGRESS" = "true" ]; then',
        'FILES_CHANGED_PER_CYCLE_JSON="$NEXT_FILES_CHANGED"\nif [ "$ZERO_PROGRESS" = "true" ]; then');
      for (const [name, step, patch, reason] of [
        ["NEXT_ACTIONABLE", faultAt(readScan, "NEXT_ACTIONABLE", false), {}, "tool-unavailable"],
        ["DISPOSITION", mutate(readScan, "result=$(review_findings", "result=$(false"), {}, "tool-unavailable"],
        ["PY_SCAN", readScan, { PATTERN_SCAN_RAW: "invalid" }, "tool-unavailable"],
        ["gh pr diff", readScan, failedDiff, "git-error"],
      ] as const) {
        paired(name + " failure preserves audited file counts",
          isDeepStrictEqual(await fileAudit(step, patch), [reason, 2, [1, 2]]),
          isDeepStrictEqual(await fileAudit(eager(step), patch), [reason, 2, [1, 2, 1]]));
      }
      paired("zero progress records both empty attempts",
        isDeepStrictEqual(await fileAudit(readScan, {}, true), ["zero-progress", 1, [0, 0]]),
        isDeepStrictEqual(await fileAudit(mutate(readScan, '  FILES_CHANGED_PER_CYCLE_JSON="$NEXT_FILES_CHANGED"', "  :"), {}, true),
          ["zero-progress", 1, [0]]));
    });

    group("counter audit", async (paired, _, root) => {
      const replay = replayIn(root);
      const status = join(root, "operations/logs/cycle-status.yaml");
      mkdirSync(dirname(status), { recursive: true });
      const readStatus = () => JSON.parse(execFileSync("python3", ["-c",
        "import json,sys,yaml; print(json.dumps(yaml.safe_load(open(sys.argv[1]))))", status], { encoding: "utf8" }));
      const report = async (step: string, counters: string) => replay([
        "set -euo pipefail", counters, unavailable, init, helper, step, post,
        'echo "$EXIT_REASON/${CYCLE-unset}/${LOOP_CYCLES-unset}/$FIXER_ISSUES_AFTER"',
      ].join("\n"));
      paired("post-loop speculative counter", await report(cleanup, "CYCLE=3 LOOP_CYCLES=2") === "git-error/2/2/1",
        await report(mutate(cleanup, 'CYCLE="$LOOP_CYCLES"', ":"), "CYCLE=3 LOOP_CYCLES=2") === "git-error/3/2/1");
      paired("post-loop uninitialized counters", await report(cleanup, "unset CYCLE LOOP_CYCLES") === "git-error/unset/unset/1" &&
        readStatus().cycles === 0, await report(mutate(cleanup, 'if [ -n "${LOOP_CYCLES:-}" ]; then CYCLE="$LOOP_CYCLES"; fi',
          'CYCLE="${LOOP_CYCLES:-0}"'), "unset CYCLE LOOP_CYCLES") === "git-error/0/unset/1");
      const auditPath = join(dirname(status), "code-review-fix-loop.jsonl");
      const missingAudit = async (step: string) => replay([
        "set +e", "(", "set -euo pipefail", "unset SURVIVING_ISSUES_JSON", init, helper, l0, step, post,
        'echo "$EXIT_REASON/$LANDED/$CYCLE/$LOOP_CYCLES"', ")", 'echo "exit=$?"',
      ].join("\n"), { CYCLE: "3", LOOP_CYCLES: "3" });
      paired("audit missing Step 6 payload under nounset",
        await missingAudit(cleanup) === "tool-unavailable/0/3/3\nexit=0" && readStatus().exit_reason === "tool-unavailable",
        await missingAudit(mutate(cleanup, "${SURVIVING_ISSUES_JSON-}", "$SURVIVING_ISSUES_JSON")) === "exit=1");
      const rejectedCount = async (step: string, value: string) => {
        writeFileSync(auditPath, "");
        writeFileSync(status, "null");
        const state = await replay(["set -euo pipefail", init, helper, step, post, 'echo "$EXIT_REASON/$CYCLE/$LOOP_CYCLES"'].join("\n"),
          { CYCLE: "3", LOOP_CYCLES: value });
        const summary = readStatus();
        return [state, JSON.parse(readFileSync(auditPath, "utf8")).fix_loop_cycles, summary.cycles, summary.loop_cycles].join("/");
      };
      for (const value of ["abc", "01", "-1", "9223372036854775807"]) {
        const inherited = "tool-unavailable/" + value + "/" + value;
        paired("rejected audit counter " + value, await rejectedCount(cleanup, value) === inherited + "/0/0/0",
          await rejectedCount(mutate(cleanup, "REPORT_CYCLES=0", "REPORT_CYCLES=1"), value) === inherited + "/1/1/1");
      }
    });

    // Pass NUL as escaped JSON. Shell arguments and environment values cannot carry it directly.
    const prohibited = [...Array.from({ length: 32 }, (_, i) => i),
      ...Array.from({ length: 33 }, (_, i) => i + 127), 0x2028, 0x2029];
    for (const codePoint of prohibited) {
      group("control " + codePoint, async (_, problems) => {
        const c = String.fromCharCode(codePoint);
        const bad = JSON.stringify([{ ...blockers[0], description: "text" + c + "APPROACH_CHECK: sound" }]);
        if ((await brief("", l2, bad))[5] !== "tool-unavailable") problems.push("L2 accepted " + codePoint);
        if (codePoint && (await gate(3, 'APPROACH_EVIDENCE="proof$VALUE"', undefined, undefined, c) !== "escalate" ||
            await reconcile([raw], init, approachRaw + c) !== "invalid//unset")) {
          problems.push("single-line proof accepted " + codePoint);
        }
      });
    }

    // In a mixed scan one malformed blocker makes the whole scan non-actionable.
    // Run each fixture alone to distinguish it from an actionable blocker.
    for (const [i, finding] of FIXTURES.entries()) {
      group("individual disposition " + i, async (_, problems) => {
        const lines = (await replay([helper, 'disposition_json "$ROW" "$ALLOWLIST_JSON"',
          'disposition_json "$ROW" "[]"'].join("\n"), { ROW: JSON.stringify([finding]) })).split("\n");
        for (const [index, files] of [CHANGED, []].entries()) {
          const { blocking, follow_ups, actionable } = JSON.parse(lines[index]);
          const expected = real.dispositionOf(finding, files).verdict;
          if (blocking.length + follow_ups.length !== 1 || (follow_ups.length === 1) !== (expected === "follow_up") ||
              actionable !== (expected === "blocking")) {
            problems.push(`individual disposition ${i}, scope ${index}: expected ${expected}, got ${lines[index]}`);
          }
        }
      });
    }
    const results: Awaited<ReturnType<typeof tasks[number]>>[] = [];
    let next = 0;
    async function worker() {
      while (next < tasks.length) {
        const index = next++;
        results[index] = await tasks[index]();
      }
    }
    await Promise.all(Array.from({ length: Math.max(2, Math.min(16, cpus().length)) }, worker));
    // Aggregate in declaration order, independent of child completion order.
    let controls = 0;
    for (const result of results) {
      controls += result.controls;
      problems.push(...result.errors);
    }
    const paired: Pair = (label, correct, bypassed) => {
      if (correct && bypassed) controls++;
      else problems.push(label);
    };
    // Compare decision fields including file presence. Malformed rows carry their original JSON value.
    const keyOf = (row: ReviewFinding & { malformed_value?: unknown }) => {
      const f = row && typeof row === "object" && "malformed_value" in row ? row.malformed_value : row;
      if (f === null || typeof f !== "object" || Array.isArray(f)) return JSON.stringify([typeof f, f]);
      const finding = f as ReviewFinding;
      return JSON.stringify([finding.severity, finding.origin, finding.file !== undefined, finding.file, finding.outcome]);
    };
    const keys = (rows: ReviewFinding[]) => rows.map(keyOf).sort();
    const parity = (output: string, files: readonly string[] = CHANGED) => {
      const expected = {
        blocking: keys(FIXTURES.filter(f => real.dispositionOf(f, files).verdict !== "follow_up")),
        follow_ups: keys(FIXTURES.filter(f => real.dispositionOf(f, files).verdict === "follow_up")),
      };
      const parsed = JSON.parse(output);
      return isDeepStrictEqual({ blocking: keys(parsed.blocking), follow_ups: keys(parsed.follow_ups) }, expected);
    };
    const dropString = mutate(helper, "if not isinstance(f, dict):",
      "if not isinstance(f, dict):\n            if f is not None: continue");
    const missingString = twin(FIXTURES, CHANGED, dropString);
    paired("twin preserves each finding including the malformed string and null", parity(stdout), !parity(missingString));
    paired("empty scope stays fail-closed in both twins", parity(twin(FIXTURES, []), []),
      !parity(twin(FIXTURES, [], mutateAll(helper, "elif not changed:", "elif False:")), []));
    const emptyScope = ["", "./", "/", "\ufeff"];
    paired("normalization cannot manufacture verified scope", parity(twin(FIXTURES, emptyScope), emptyScope),
      !parity(twin(FIXTURES, emptyScope, mutate(helper, "filter(bool, map(norm_path, allow))", "map(norm_path, allow)")), emptyScope));
    const duplicate = [processProse, processProse];
    const suggestionCount = (fn: string) => JSON.parse(twin(duplicate, CHANGED, fn)).follow_ups.length;
    paired("public twin returns one verdict per duplicate suggestion",
      suggestionCount(helper) === duplicate.filter(f => real.dispositionOf(f, CHANGED).verdict === "follow_up").length,
      suggestionCount(mutate(helper, "if mode == 'json':", "if False:")) === 1);
    const expectedControls = 592;
    console.log(`  in-session mutation controls caught: ${controls}/${expectedControls} (24 Unicode whitespace cases, C.UTF-8)`);
    if (controls !== expectedControls) problems.push("in-session mutation control count changed");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
  return problems;
}

// ── (iv) NON-VACUITY — mutations of the module must turn the suite red ────────────
  //
  // A case that only proves the acceptance path would let the ceiling be deleted and stay
  // green. Each mutant is a SYNTACTIC edit of the real module (a scratch copy beside the
  // original, so `./termination.ts` still resolves), re-run through the SAME suite.

  const HERE = dirname(fileURLToPath(import.meta.url));
  const SOURCE = readFileSync(join(HERE, "review-scale.ts"), "utf-8");

  interface Mutant {
    id: string;
    description: string;
    from: string;
    to: string;
    /** The cases that MUST go red when this mutant is applied. */
    mustFail: string[];
  }

  const MUTANTS: Mutant[] = [
    {
      id: "M40", description: "accept invalid cycle counts",
      from: " || !Number.isSafeInteger(input.cyclesUsed) || input.cyclesUsed < 0", to: "",
      mustFail: ["-1", "NaN", "1.5", "Infinity", "9007199254740992", "1"].map(n => "round:invalid-cycles-" + n),
    },
    {
      id: "M39", description: "allow a change of direction without a target",
      from: "hasSingleLineText(diagnosis.target)", to: "true",
      mustFail: ["joint:no-target", "joint:sound-no-target"],
    },
    {
      id: "M38", description: "allow evidence without a refutation",
      from: "hasSingleLineText(diagnosis.refutation)", to: "true",
      mustFail: ["joint:no-refutation"],
    },
    {
      id: "M37", description: "ignore explicit malformed paths",
      from: "return file !== undefined &&", to: "return false &&",
      mustFail: ["path:diff:null", "path:annotation:null"],
    },
    {
      id: "M34", description: "reject only NEL among C1 controls",
      from: String.raw`\u0000-\u001f\u007f-\u009f`, to: String.raw`\u0000-\u001f\u007f\u0085`,
      mustFail: ["c1:128", "c1:155", "c1:159"],
    },
    {
      id: "M35", description: "reject LF before the joint gate",
      from: "joint ? hasSingleLineText : hasText", to: "hasSingleLineText",
      mustFail: ["early:1-10", "early:2-10"],
    },
    {
      id: "M36", description: "accept C1 in early progress",
      from: String.raw`\u000b-\u001f\u007f-\u009f`, to: String.raw`\u000b-\u001f\u007f`,
      mustFail: ["early:1-155", "early:2-155"],
    },
    {
      id: "M20", description: "dispatch other classes",
      from: "if (!joint || matches)", to: "if (true)", mustFail: ["dispatch:mixed", "dispatch:wrong"],
    },
    {
      id: "M21", description: "drop pending blockers",
      from: "else pendingBlocking.push(blocker);", to: "", mustFail: ["dispatch:mixed"],
    },
    {
      id: "M22", description: "allow a repair with no assessed blockers",
      from: "dispatchedBlocking.length > 0", to: "true", mustFail: ["dispatch:missing", "dispatch:wrong"],
    },
    {
      id: "M23", description: "ignore case when binding the assessment",
      from: "name === input.approachCheck?.defectClass",
      to: "name.toLowerCase() === input.approachCheck?.defectClass.toLowerCase()", mustFail: ["dispatch:casing"],
    },
    {
      id: "M24", description: "dispatch blockers after escalation",
      from: "const held = { dispatchedBlocking: []", to: "const held = { dispatchedBlocking: blocking",
      mustFail: ["dispatch:abort"],
    },
    {
      id: "M25", description: "allow multi-line evidence",
      from: String.raw`&& !/[\u0000-\u001f\u007f-\u009f\u2028\u2029]/.test(value)`, to: "",
      mustFail: ["line:approachCheck.evidence-injection", "line:diagnosis.cause-ps", "record:control"],
    },
    {
      id: "M26", description: "allow forged research lines",
      from: "joint ? hasSingleLineText : hasText", to: "hasText", mustFail: ["line:research.source-injection"],
    },
    {
      id: "M27", description: "print unchecked optional fields",
      from: "value === undefined || hasSingleLineText(value)", to: "true", mustFail: ["line:diagnosis.target-tab"],
    },
    {
      id: "M28", description: "accept duplicate or conflicting keys",
      from: "fields.has(key)", to: "false", mustFail: ["record:duplicate", "record:conflict"],
    },
    {
      id: "M29", description: "accept extra fields",
      from: "fields.size !== 4", to: "false", mustFail: ["record:unknown"],
    },
    {
      id: "M30", description: "allow missing evidence under a substituted key",
      from: "|| !defectClass || !evidence", to: "|| !evidence", mustFail: ["record:wrongKey"],
    },
    {
      id: "M31", description: "allow zero or negative reviewer cycles",
      from: "!/^[1-9][0-9]*$/.test(cycle)", to: "false", mustFail: ["record:zero", "record:negative"],
    },
    {
      id: "M32", description: "allow inexact reviewer cycles",
      from: "!Number.isSafeInteger(Number(cycle))", to: "false", mustFail: ["record:unsafe"],
    },
    {
      id: "M33", description: "permit any verdict when parsing",
      from: '(verdict !== "sound" && verdict !== "whack-a-mole-reframe")', to: "false",
      mustFail: ["record:uppercase", "record:unknownVerdict"],
    },
    {
      id: "M11", description: "defer joint review until the tier checkpoint",
      from: "cyclesUsed >= APPROACH_CYCLE || cyclesUsed >= cap", to: "cyclesUsed >= cap",
      mustFail: ["joint:approachCheck-3", "joint:diagnosis-9"],
    },
    {
      id: "M12", description: "accept stale reviewer evidence",
      from: "approachCheck?.cycle === cyclesUsed", to: "approachCheck != null",
      mustFail: ["reviewer:cycle"],
    },
    {
      id: "M13", description: "allow an unrefuted local patch",
      from: "hasSingleLineText(diagnosis.refutationEvidence)", to: "true",
      mustFail: ["joint:unsupported"],
    },
    {
      id: "M14", description: "authorize unbounded redesign",
      from: "hasSingleLineText(diagnosis.stoppingInvariant)", to: "true",
      mustFail: ["joint:no-stop", "joint:sound-no-stop"],
    },
    {
      id: "M15", description: "accept a different defect class",
      from: "diagnosis.defectClass === approachCheck.defectClass", to: "true",
      mustFail: ["diagnosis:defectClass", "reviewer:defectClass"],
    },
    {
      id: "M16", description: "skip class research",
      from: "hasSingleLineText(diagnosis.alternative)", to: "true",
      mustFail: ["diagnosis:alternative"],
    },
    {
      id: "M17", description: "accept two unspecified defect classes",
      from: 'typeof value === "string" && value.trim().length > 0 && !',
      to: 'typeof value === "string" && !',
      mustFail: ["joint:blank-class"],
    },
    {
      id: "M18", description: "accept any nonblank reviewer verdict",
      from: 'approachCheck.verdict === "sound" || approachCheck.verdict === "whack-a-mole-reframe"',
      to: "hasText(approachCheck.verdict)",
      mustFail: ["reviewer:verdict"],
    },
    {
      id: "M19", description: "treat an unknown action as a local repair",
      from: 'diagnosis.action === "continue" || diagnosis.action === "change-direction"',
      to: 'diagnosis.action !== "stop"',
      mustFail: ["joint:bad-action"],
    },
    {
      id: "M9",
      description: "ignore the long-review decision",
      from: 'diagnosis.action === "continue" || diagnosis.action === "change-direction"',
      to: 'true',
      mustFail: ["diagnosis:action"],
    },
    {
      id: "M10",
      description: "restore the unconditional declared-threat ceiling",
      from: "if (known && actionable &&",
      to: "if (!input.adversarial && known && actionable &&",
      mustFail: ["checkpoint:extend-high-2", "checkpoint:extend-low-medium-37"],
    },
    {
      id: "M8",
      description: "extend High on research alone, with no evidence of improvement",
      from: "[research.source, research.direction, research.progress]",
      to: "[research.source, research.direction]",
      mustFail: ["checkpoint:progress"],
    },
    {
      id: "M1",
      description: "the ceiling check deleted — nothing stops a non-blocking round from looping",
      from: "  if (blocking.length === 0 && (input.cyclesUsed ?? 0) >= 1) {",
      to: "  if (false) {",
      mustFail: ["round:p2-only-lands", "round:process-prose-lands", "round:clean-lands"],
    },
    {
      id: "M2",
      description: "every class flattened to the widest cap — the ceiling is no longer proportional",
      from:
        'const CAP_BY_CLASS: Record<RiskClass, number> = { low: REVIEW_CYCLE_CAPS.skip, "low-medium": REVIEW_CYCLE_CAPS.lowMedium, "medium-high": REVIEW_CYCLE_CAPS.mediumHigh, high: REVIEW_CYCLE_CAPS.high };',
      to:
        'const CAP_BY_CLASS: Record<RiskClass, number> = { low: 10, "low-medium": 10, "medium-high": 10, high: 10 };',
      mustFail: ["cap:row-values", "cap:adversarial-never-widens", "round:low-class-escalates-immediately"],
    },
    {
      id: "M3",
      description: "the outcome field ignored — every attributable finding blocks (the pre-#1537 treadmill)",
      from: '  if (String(outcome).trim().toLowerCase() === "none") {',
      to: "  if (false) {",
      mustFail: ["severity:comment-precision-non-blocking", "round:p2-only-lands"],
    },
    {
      id: "M4",
      description: "the scope check deleted — a finding may claim the diff for a file it never touches",
      from: "  if (!changed.has(normalisePath(claimed))) {",
      to: "  if (false) {",
      mustFail: ["scope:file-not-in-diff-reclassified"],
    },
    {
      id: "M6",
      description: "the annotation class never falls through to the executable-doc rule — every annotation is a nit, contracts included",
      from: "    if (!isExecutableDocPath(claimed)) {",
      to: "    if (true) {",
      mustFail: ["annotation:executable-doc-blocks", "annotation:root-agents-md-blocks", "annotation:docs-ops-blocks"],
    },
    {
      id: "M7",
      description: "traversal hygiene deleted — a path that climbs out of the tree is graded by what it normalises to",
      from: "    if (hasTraversalHygieneFailure(claimed)) {",
      to: "    if (false) {",
      mustFail: ["annotation:traversal-malformed"],
    },
    {
      id: "M5",
      description: "fail-open on an absent field — an unstated origin is treated as a nit",
      from: '  if (!origin) {\n    return {\n      finding,\n      verdict: "malformed-blocking",',
      to: '  if (!origin) {\n    return {\n      finding,\n      verdict: "follow_up",',
      mustFail: ["failclosed:no-origin"],
    },
  ];

  const twinProblems = await twinEquivalence();
  if (twinProblems.length > 0) {
    for (const p of twinProblems) console.error(`  ❌ [twin] ${p}`);
  } else {
    console.log("  ✅ [twin] the fixer-loop.md disposition_json() helper returns the same disposition as dispositionOf() on every fixture");
  }
  const twinFailures = twinProblems.length;

  let mutantFailures = 0;
  for (const m of MUTANTS) {
    if (!SOURCE.includes(m.from)) {
      mutantFailures++;
      console.error(`  ❌ [${m.id}] MUTATION DID NOT APPLY — the anchor text is gone from review-scale.ts: ${m.from}`);
      continue;
    }
    const mutated = replaceExact(SOURCE, m.from, m.to);
    const file = join(HERE, `.review-scale.mutant-${randomUUID()}-${m.id}.ts`);
    writeFileSync(file, mutated, "utf-8");
    try {
      const mod = (await import(pathToFileURL(file).href)) as Api;
      const results = runSuite(mod);
      const red = new Set(results.filter((r) => !r.ok).map((r) => r.id));
      const missing = m.mustFail.filter((id) => !red.has(id));
      if (missing.length > 0) {
        mutantFailures++;
        console.error(
          `  ❌ [${m.id}] SURVIVED (vacuous test) — ${m.description}; these cases stayed GREEN and should not have: ${missing.join(", ")}`,
        );
      } else {
        console.log(
          `  ✅ [${m.id}] caught: ${m.description} → ${m.mustFail.join(", ")} went RED (${red.size} case(s) red in total)`,
        );
      }
    } finally {
      try {
        unlinkSync(file);
      } catch {
        /* the scratch copy is outside the index either way */
      }
    }
  }

  // The suite's own floor: a silently-shrunk case list would let the mutants "pass" by
  // pinning nothing. Keep this in step with the case list above.
  const EXPECTED_CASES = 335;
  let floorFailures = 0;
  if (base.length !== EXPECTED_CASES) {
    floorFailures++;
    console.error(`  ❌ case-count pin: expected ${EXPECTED_CASES} cases, ran ${base.length} — a case was silently dropped`);
  } else {
    console.log(`  ✅ case-count pin: ${base.length} cases ran`);
  }

  const totalFailed = failed + twinFailures + mutantFailures + floorFailures;
  console.log(
    `\n${base.length - failed} passed, ${failed} failed; ${MUTANTS.length - mutantFailures}/${MUTANTS.length} mutants caught\n`,
  );
  if (totalFailed > 0) {
    console.error(`FAILED (${totalFailed})`);
    process.exit(1);
  }
  console.log("ALL PASSED");
}

main();
