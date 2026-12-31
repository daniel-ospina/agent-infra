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
import { createHash } from "node:crypto";
import { isDeepStrictEqual } from "node:util";
import { mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync, unlinkSync } from "fs";
import { dirname, join } from "path";
import { fileURLToPath, pathToFileURL } from "url";
import { tmpdir } from "node:os";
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
  const fnStart = md.indexOf("disposition_json() {");
  if (fnStart === -1) {
    return ["fixer-loop.md no longer carries the `disposition_json()` helper — the loop has no disposition to apply"];
  }
  const fnEnd = md.indexOf("\n}\n", fnStart);
  if (fnEnd === -1) return ["the disposition_json() helper is unterminated"];
  const block = md.slice(fnStart, fnEnd);
  if (!block.includes("verdict, reason = 'blocking', ''")) {
    problems.push(
      "the helper dropped the `verdict, reason = 'blocking', ''` initialiser — every attributable finding then falls through as a follow-up (the bug this pin was written after)",
    );
  }
  const marker = 'python3 -c "';
  const at = block.indexOf(marker);
  if (at === -1) return [...problems, "the disposition helper's python body was not found"];
  const bodyEnd = block.indexOf('\n" "$1" "$2"', at);
  if (bodyEnd === -1) return [...problems, "the disposition helper's python body is unterminated"];
  const code = block.slice(at + marker.length, bodyEnd);
  const { execFileSync } = await import("node:child_process");
  const bashBlocks = [...md.matchAll(/^```bash\n([\s\S]*?)^```$/gm)];
  if (!bashBlocks.length) problems.push("missing Bash fences");
  for (const [i, [, source]] of bashBlocks.entries()) {
    if (/\[\[\s+-v\s/.test(source)) problems.push("Bash 3.2 cannot parse -v in block " + (i + 1));
    execFileSync("bash", ["-n"], { input: source });
  }
  let stdout: string;
  try {
    stdout = execFileSync("python3", ["-c", code, JSON.stringify(FIXTURES), JSON.stringify(CHANGED)], {
      encoding: "utf-8",
    });
  } catch (e) {
    return [...problems, `the L6.1 helper did not run: ${(e as Error).message}`];
  }
  for (const [findings, expected] of [
    [[correctness], true],
    [[correctness, processProse], true],
    [[{ ...correctness, origin: "annotation", file: "AGENTS.md" }], true],
    [[{ ...correctness, origin: "annotation" }], false],
    [[correctness, null], false],
    [[correctness, { ...correctness, outcome: "" }], false],
  ] as const) {
    const result = execFileSync("python3", ["-c", code, JSON.stringify(findings), JSON.stringify(CHANGED)], { encoding: "utf8" });
    if (JSON.parse(result).actionable !== expected) problems.push(`wrong checkpoint eligibility for ${JSON.stringify(findings)}`);
  }
  // A Low repair consumes the serialized Step 6 finding before any post-fix scan.
  const initial = md.match(/^SURVIVING_ISSUES_JSON='(.+)'$/m)?.[1];
  if (!initial || !JSON.parse(execFileSync("python3", ["-c", code, initial, JSON.stringify(CHANGED)],
      { encoding: "utf8" })).actionable) {
    problems.push("Step 6 serialization lost attribution before the first Low repair");
  }
  // Use the exact shell wrapper: Python alone misses shell expansion and quoting errors.
  const shellBlock = (heading: string) => md.split(heading)[1].split("```bash\n")[1].split("\n```")[0];
  const scan = shellBlock("Store result as `PATTERN_SCAN_RAW`");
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
  const replay = (body: string, patch: Record<string, string> = {}) => execFileSync("bash",
    ["-c", "set -eu\n" + gitFixture + "\n" + body], { encoding: "utf8", stdio: "pipe", cwd: root, env: { ...env, ...patch } }).trim();
  const flat = "severity: P1\norigin: diff\nfile: AGENTS.md\noutcome: loses work\nlocation: AGENTS.md:1\ndescription: can't save\ndefect_class: reader";
  const issue = "ISSUE:\n  " + flat.replaceAll("\n", "\n  ");
  const other = replaceExact(replaceExact(issue, "reader", "timer"), "can't save", "timer broken");
  const init = shellBlock("## Initialize");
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
  const helper = md.slice(fnStart, fnEnd + 2);
  const loop = (...steps: string[]) => ["while true; do", ...steps, "break", "done"].join("\n");
  const mutate = replaceExact;
  const mutateAll = (body: string, from: string, to: string) => {
    const count = body.split(from).length - 1;
    ok(count > 0 && !to.includes(from));
    for (let i = 0; i < count; i++) body = replaceExact(body, from, to);
    return body;
  };
  let controls = 0;
  const paired = (name: string, correct: boolean, bypassed: boolean) => {
    if (!correct || !bypassed) problems.push(name + (correct ? " mutant survived" : " failed"));
    else controls++;
  };
  try {
    const start = (step = l0, findings = env.SURVIVING_ISSUES_JSON) =>
      replay([init, helper, step, 'echo "$LANDED/$SKIP_LOOP/$CYCLE/$EXIT_REASON/$ACTIONABLE"'].join("\n"),
        { SURVIVING_ISSUES_JSON: findings });
    paired("L0 landing", start(l0, "[]") === "1/true/0/clean/false",
      start(mutate(l0, "\n    LANDED=1", "\n    :"), "[]").startsWith("0/"));
    const moved = (step: string) => replay([init, helper, step, 'echo "$LANDED/$EXIT_REASON"'].join("\n"),
      { LIVE_SHA: fixHead, SURVIVING_ISSUES_JSON: "[]" });
    paired("L0 head changed", moved(l0) === "0/git-error",
      moved(mutate(l0, 'verify_heads "${REVIEWED_HEAD:-}"', "true")) === "1/clean");
    if (start() !== "0/false/0//true" || start(l0, JSON.stringify([processProse])) !== "1/true/0/proportional-capped/false") {
      problems.push("L0 lost a Low blocker or spent a cycle on a follow-up");
    }
    const checkout = shellBlock("Create a repair checkout");
    const setup = shellBlock("## Pre-loop setup");
    const piped = mutate(mutate(setup,
      'if DIFF_FILES=$(gh pr diff "$PR_NUMBER" --name-only); then\n  ALLOWLIST_JSON=$(python3',
      'if ALLOWLIST_JSON=$(gh pr diff "$PR_NUMBER" --name-only | python3'),
      '" <<< "$DIFF_FILES") || ALLOWLIST_JSON=\'[]\'', '"); then :');
    // Isolate a failed allowlist fetch from the review's own diff coverage.
    const reviewed = 'SCAN_SCOPE=full-diff SCAN_VERIFIED_HEAD="$REVIEWED_HEAD"';
    const partial = (step: string, reReview: string) => replay([
      'gh() { case "$2" in diff) echo other.ts; return 1 ;; view) if [ "$5" = headRefOid ]; then echo "$HEAD_SHA"; fi ;; esac; }',
      step, init, reviewed, l0,
      'echo "$EXIT_REASON/$SKIP_LOOP/$LANDED"', 'echo "$FOLLOW_UPS_JSON"', 'echo "$SURVIVING_ISSUES_JSON"',
    ].join("\n"), { RE_REVIEW: reReview }).split("\n");
    for (const reReview of ["false", "true"]) {
      const [result, followUps, surviving] = partial(setup, reReview);
      const [bypass, demoted, remaining] = partial(piped, reReview);
      paired("partial diff RE_REVIEW=" + reReview,
        result === "git-error/true/0" && followUps === "[]" && surviving === env.SURVIVING_ISSUES_JSON,
        bypass === "proportional-capped/true/1" && JSON.parse(demoted)[0]?.severity === "P1" && remaining === "[]");
    }
    const occupied = (step: string, severity: string) => replay([
      'gh() { case "$2" in diff) echo AGENTS.md ;; view) case "${5:-}" in commits) echo "${PR_COMMITS-}" ;; *) echo "$HEAD_SHA" ;; esac ;; esac; }',
      "git() { echo checkout; return 128; }", setup, init, l0, step,
      'echo "$LANDED/$EXIT_REASON"',
    ].join("\n"), { SURVIVING_ISSUES_JSON: JSON.stringify([{ ...correctness, file: "AGENTS.md", severity }]) });
    paired("follow-up needs no checkout", occupied(checkout, "P3") === "1/proportional-capped" &&
      occupied(checkout, "P1") === "checkout\n0/git-error",
      occupied(mutate(checkout, '[ "$SKIP_LOOP" != true ] && [ "$ACTIONABLE" = true ]', "true"), "P3").includes("checkout"));

    const fields = approachRaw.split("\n").map(line => line.replace(/^(\w+): (.*)$/, "$1='$2'"));
    const reconcile = (inputs: string[], initialize = init, record = approachRaw) => replay([initialize, ...inputs, "reconcile_review",
      'echo "${APPROACH_CHECK:-missing}/${APPROACH_EVIDENCE:-}/${APPROACH_CHECK_RAW-unset}"'].join("\n"), { RAW: record });
    const raw = 'APPROACH_CHECK_RAW="$RAW"';
    paired("raw review presence", reconcile([raw]) === "sound/fixture: A/unset" &&
      reconcile([raw], init, "") === "invalid//unset" && reconcile([]) === "missing//unset",
      reconcile([raw], mutate(init, "${APPROACH_CHECK_RAW+x}", "${APPROACH_CHECK_RAW:-}"), "") === "missing//unset");
    for (const input of [[raw], fields, [raw, ...fields]]) {
      if (reconcile(input) !== "sound/fixture: A/unset") problems.push("L6 lost a matching review");
    }
    for (let mask = 1; mask < 15; mask++) {
      const partial = fields.filter((_, i) => mask & (1 << i));
      for (const input of [partial, [raw, ...partial]]) {
        if (reconcile(input) !== "invalid//unset") problems.push("accepted partial reviewer fields " + mask);
      }
    }
    paired("partial review plus raw", reconcile([raw, fields[0]]) === "invalid//unset",
      reconcile([raw, fields[0]], mutate(init, "supplied_count == 4", "supplied_count > 0")) === "sound/fixture: A/unset");
    for (const field of fields) {
      const inputs = [raw, ...fields, field.split("=")[0] + "=conflict"];
      paired("review conflict " + field, reconcile(inputs) === "invalid//unset",
        reconcile(inputs, mutate(init, "fields.get(k) !== process.env[k]", "false")) === "sound/fixture: A/unset");
    }

    const proof = [
      "CYCLE=$N LOOP_CYCLES=$N RESEARCH_CYCLE=$N CYCLE_FILE_COUNT=1 ACTIONABLE=true",
      "RESEARCH_SOURCE=spec RESEARCH_DIRECTION=repair PROGRESS_EVIDENCE=improved",
      "APPROACH_CYCLE=$N APPROACH_CLASS=reader APPROACH_EVIDENCE=structure APPROACH_CHECK=sound",
      "DIAGNOSIS_CYCLE=$N DIAGNOSIS_CLASS=reader DIAGNOSIS_SOURCE=contract DIAGNOSIS_ALTERNATIVE=tagged",
      "DIAGNOSIS_CAUSE=ignored DIAGNOSIS_REASON=propagate DIAGNOSIS_ACTION=continue",
    ].join("\n");
    const gate = (n: number, change: string, fence = CANONICAL_L1_FENCE, validator = CANONICAL_JOINT_VALIDATOR, value = "") =>
      replay([init, validator, proof, change, loop(fence, "echo continue; exit"),
        'test "$CYCLE" = "$LOOP_CYCLES" && test "$PENDING_ISSUES_JSON" = "$SURVIVING_ISSUES_JSON" && echo escalate'].join("\n"),
      { N: String(n), VALUE: value, SURVIVING_ISSUES_JSON: '[{"defect_class":"reader"}]' });
    const first = "unset RESEARCH_CYCLE RESEARCH_SOURCE RESEARCH_DIRECTION PROGRESS_EVIDENCE CYCLE_FILE_COUNT";
    paired("Low first repair", gate(0, first) === "continue",
      gate(0, first, mutate(CANONICAL_L1_FENCE, "CYCLE == 1 || ", "")) === "escalate");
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
            decision === "escalate" && gate(n, change, undefined, undefined, blank) === decision,
            gate(n, change, n < 3 ? weakEarly : undefined, n < 3 ? undefined : weakJoint, blank) === "continue");
        }
      }
    }
    for (const n of [1, 2]) {
      const change = 'RESEARCH_SOURCE="$VALUE" RESEARCH_DIRECTION="$VALUE" PROGRESS_EVIDENCE="$VALUE"';
      paired("early LF " + n, gate(n, change, undefined, undefined, "a\nb") === "continue",
        gate(n, change, mutate(CANONICAL_L1_FENCE, "\\u0009", "\\u000a"), undefined, "a\nb") === "escalate");
    }
    const preFix = (value: string, block = research) => replay([init, "CYCLE=1", 'RESEARCH_SOURCE="$VALUE" RESEARCH_DIRECTION=plan',
      loop(block, "echo allowed"), 'echo "$EXIT_REASON"'].join("\n"), { VALUE: value });
    for (const blank of ["\ufeff", "\u00a0"]) {
      paired("pre-fix trim", preFix(blank) === "tool-unavailable", preFix(blank, mutate(research, "!v.trim()", "!v")) === "allowed");
    }

    const scanRows = (input: string, script = scan) => {
      const out = replay([init, loop(script), 'printf "%s" "${EXIT_REASON:-${CURRENT_ISSUES_JSON:-missing}}"'].join("\n"),
        { PATTERN_SCAN_RAW: input });
      return out === "tool-unavailable" ? null : JSON.parse(out);
    };
    for (const [input, expected] of [
      [flat, 1], [issue, 1], [issue + "\n" + issue, 2], [flat + "\n" + flat, 2],
      ["NO ISSUES FOUND", 0], ["", -1], ["garbage", -1], ["ISSUE:", -1],
      [issue + "\nISSUE:\n  severity: P1", -1], ["NO ISSUES FOUND\n" + flat, -1],
      [issue + "\n  severity: P2", -1], [replaceExact(issue, "origin:", "unknown:"), -1],
    ] as const) {
      const rows = scanRows(input);
      if ((rows?.length ?? -1) !== expected || rows?.some((row: ReviewFinding) =>
          real.dispositionOf(row, CHANGED).verdict !== "blocking")) problems.push("L6 misread " + JSON.stringify(input));
    }
    paired("exact class", scanRows(issue + " ")[0].defect_class === "reader ",
      scanRows(issue + " ", mutate(scan, 'value.removeprefix(" ")', "value.strip()"))[0].defect_class === "reader");
    const brokenScan = mutate(scan, "if re.search(", "if False and re.search(");
    for (const c of ["\r", "\u0085", "\u009b", "\u2028", "\u2029"]) {
      const bad = replaceExact(issue, "can't save", "text" + c + "forged");
      paired("scan control " + c.charCodeAt(0), scanRows(bad) === null, scanRows(bad, brokenScan)?.length === 1);
    }

    const blockers = scanRows(issue + "\n" + other);
    const blocker = JSON.stringify([blockers[0]]);
    const headline = (cycle: number, dash = "—") => `fix(code-review): automated fixer cycle ${cycle} ${dash} PR #1`;
    const restart = (patch: Record<string, string>, initialize = init) => replay([
      initialize, 'if [ "$SKIP_LOOP" = true ]; then echo "$EXIT_REASON/$SKIP_LOOP"; exit; fi',
      loop(CANONICAL_L1_FENCE, 'echo "dispatch/$CYCLE"; exit'),
      'echo "$CYCLE/$LOOP_CYCLES/$PENDING_ISSUES_JSON"',
    ].join("\n"), { RISK_CLASS: "high", CLASS_BOUND: "10", ACTIONABLE: "true", SURVIVING_ISSUES_JSON: blocker, ...patch });
    const reset = mutate(init, 'CYCLE="$RESOLVED_PRIOR_CYCLES"', "CYCLE=0");
    for (const [key, value] of Object.entries({
      PR_COMMITS: [headline(1), headline(2, "–"), headline(3, "--")].join("\n"),
      CYCLE: "3", LOOP_CYCLES: "3", PRIOR_CYCLES: "3",
    })) {
      paired("restart from " + key, restart({ [key]: value }) === "3/3/" + blocker,
        restart({ [key]: value }, reset) === "dispatch/1");
    }
    const rawCount = mutate(mutate(mutate(init, "cycles = set()", "cycles = set()\ncommit_count = 0"),
      "cycles.add(int(match[1]))", "cycles.add(int(match[1]))\n        commit_count += 1"), "len(cycles)", "commit_count");
    for (const [name, commits] of [
      ["split repair", [headline(1), headline(1), headline(1)]],
      ["repeated fixer numbers", [headline(1), headline(1, "-"), headline(1, "--")]],
    ] as const) {
      const repeated = { PR_COMMITS: commits.join("\n"), CYCLE: "", LOOP_CYCLES: "", PRIOR_CYCLES: "" };
      paired(name, restart(repeated) === "dispatch/2", restart(repeated, rawCount) === "3/3/" + blocker);
    }
    const sparse = { CYCLE: "1", PRIOR_CYCLES: "2", PR_COMMITS: [headline(3), headline(9) + "0", "other"].join("\n") };
    paired("highest matching fixer number", restart(sparse) === "3/3/" + blocker,
      restart(sparse, mutate(init, "max(cycles, default=0), ", "")) === "dispatch/3");

    const carry = (initialize: string, step: string) => replay([initialize, helper, step,
      'echo "$LANDED/$ACTIONABLE/$SURVIVING_ISSUES_JSON"'].join("\n"), {
      RE_REVIEW: "false", SURVIVING_ISSUES_JSON: "[]", PENDING_ISSUES_JSON: blocker, SCAN_SCOPE: "full-diff", SCAN_VERIFIED_HEAD: baseHead,
    });
    const carried = carry(init, l0);
    const keptBlocker = carried.startsWith("0/false/") && isDeepStrictEqual(JSON.parse(carried.slice("0/false/".length)), [blockers[0]]);
    paired("pending across initialization", keptBlocker,
      carry(mutate(init, 'PENDING_ISSUES_JSON="$recovered_pending"', "PENDING_ISSUES_JSON='[]'"), l0) === "1/false/[]");
    paired("pending into L0", keptBlocker,
      carry(init, mutate(l0, '"${PENDING_ISSUES_JSON-[]}"', '"[]"')) === "1/false/[]");
    const followUp = (step: string) => JSON.parse(replay([init, helper, step, 'echo "$FOLLOW_UPS_JSON"'].join("\n"),
      { SURVIVING_ISSUES_JSON: "[]", FOLLOW_UPS_JSON: JSON.stringify([processProse]) }));
    paired("follow-ups into L0", isDeepStrictEqual(followUp(l0), [processProse]),
      followUp(mutate(l0, '"${FOLLOW_UPS_JSON-[]}"', '"[]"')).length === 0);
    const recovery = (patch: Record<string, string>, initialize = init, stub = "") => replay([
      stub, initialize, 'echo "$EXIT_REASON/$SKIP_LOOP"'].join("\n"), patch);
    const unavailable = 'gh() { if [ "$5" = commits ]; then return 1; fi; }';
    paired("history unavailable", recovery({}, init, unavailable) === "git-error/true",
      recovery({}, mutate(init, 'EXIT_REASON="git-error"; SKIP_LOOP=true', ":"), unavailable) === "/false");
    const modes = ["set -euo pipefail", "set +e"];
    const handoff = (mode: string, payload: string, initialize = init) => replay([
      mode, payload, initialize, helper, l0, 'echo "$EXIT_REASON/$SKIP_LOOP/$LANDED/$CYCLE/$LOOP_CYCLES"',
    ].join("\n"), { CYCLE: "3", LOOP_CYCLES: "3" });
    const missing = "set +e; set +u; unset SURVIVING_ISSUES_JSON";
    const stopped = "tool-unavailable/true/0/3/3";
    const clean = "clean/true/1/3/3";
    paired("missing Step 6 payload", handoff(missing, "") === stopped &&
      handoff(missing, 'SURVIVING_ISSUES_JSON="[]"') === clean,
      handoff(missing, "", mutate(init, "${SURVIVING_ISSUES_JSON-}", "${SURVIVING_ISSUES_JSON-[]}")) === clean);
    paired("malformed Step 6 row reaches disposition", start(l0, "[null]") === "0/false/0//false",
      start(mutate(l0, '"$SURVIVING_ISSUES_JSON"', '"[]"'), "[null]") === "1/true/0/clean/false");
    for (const mode of modes) {
      const empty = 'SURVIVING_ISSUES_JSON=""';
      const invalid = `SURVIVING_ISSUES_JSON='[{"severity":NaN}]'`;
      paired("empty Step 6 payload " + mode, handoff(mode, empty) === stopped,
        handoff(mode, empty, mutate(init, "${SURVIVING_ISSUES_JSON-}", "${SURVIVING_ISSUES_JSON:-[]}")) === clean);
      paired("non-JSON Step 6 constant " + mode, handoff(mode, invalid) === stopped,
        handoff(mode, invalid, mutate(init, "sys.argv[1], parse_constant=reject_constant", "sys.argv[1]")) === "/false/0/3/3");
    }
    // Two recorded commits plus a completed no-op still require proof for cycle four.
    for (const mode of modes) {
      for (const [name, fault, reason] of [
        ["history", unavailable, "git-error"],
        ["pre-loop", "DIFF_FAIL=1\n" + setup, "git-error"],
        ["pending", "PENDING_ISSUES_JSON='['", "tool-unavailable"],
        ["surviving", "SURVIVING_ISSUES_JSON='['", "tool-unavailable"],
        ["non-list", "SURVIVING_ISSUES_JSON='{}'", "tool-unavailable"],
      ]) {
        const retry = (first: string) => replay([
          mode, "CYCLE=3 LOOP_CYCLES=3 RESOLVED_PRIOR_CYCLES=3 FIXER_ISSUES_BEFORE=7",
          fault, first, 'echo "$EXIT_REASON/$SKIP_LOOP/$CYCLE/$LOOP_CYCLES/$RESOLVED_PRIOR_CYCLES/$FIXER_ISSUES_BEFORE"',
          gitFixture, 'SKIP_LOOP=false ACTIONABLE=true PENDING_ISSUES_JSON="[]" SURVIVING_ISSUES_JSON="$ROWS"',
          init, 'echo "$CYCLE/$FIXER_ISSUES_BEFORE"', loop(CANONICAL_L1_FENCE, "echo dispatch"), 'echo "$EXIT_REASON"',
        ].join("\n"), { RISK_CLASS: "high", CLASS_BOUND: "10", PR_COMMITS: [headline(1), headline(2)].join("\n"), ROWS: blocker });
        paired("failed initialization " + name + mode, retry(init) === reason + "/true/3/3/3/7\n3/1\ncycle-cap",
          retry(init + "\nCYCLE=0 LOOP_CYCLES=0") === reason + "/true/0/0/3/7\n2/1\ndispatch");
      }
    }
    const page = Array(100).fill("other").join("\n");
    const history = { PR_COMMITS: page, ALL_COMMITS: [page, headline(1), headline(2), headline(3)].join("\n") };
    paired("fixers beyond first page", restart(history) === "3/3/" + blocker,
      restart(history, mutate(init, "-ge 100", "-gt 100")) === "dispatch/1");
    const blankLast = page.slice(0, -"other".length);
    const blankHistory = { PR_COMMITS: blankLast, ALL_COMMITS: [blankLast, headline(3)].join("\n") };
    paired("empty headline at page boundary", restart(blankHistory) === "3/3/" + blocker,
      restart(blankHistory, mutate(init, " && printf .", "")) === "dispatch/1");
    const prefixCheck = init.split("\n").find(line => line.includes("b.startswith("))!;
    paired("inconsistent history pages", recovery({ PR_COMMITS: page }) === "git-error/true",
      recovery({ PR_COMMITS: page }, mutate(init, prefixCheck, ":")) === "/false");
    const firstPage = replaceExact(page, "other", headline(3));
    const folded = { PR_COMMITS: firstPage, ALL_COMMITS: replaceExact(firstPage, "fix(", "Fix(") + "\nother" };
    const insensitive = mutate(init, prefixCheck,
      '[[ "$all" == "$PR_COMMIT_LINES" || "$all" == "$PR_COMMIT_LINES"$\'\\n\'* ]] || return 1');
    paired("history prefix under nocasematch", restart(folded, "shopt -s nocasematch\n" + init) === "git-error/true",
      restart(folded, "shopt -s nocasematch\n" + insensitive) === "dispatch/1");
    for (const key of ["PENDING_ISSUES_JSON", "FOLLOW_UPS_JSON"]) {
      const state = 'echo "$EXIT_REASON/$SKIP_LOOP/$LANDED"';
      const blank = (initialize: string, step: string) => replay([initialize, state, helper, step, state].join("\n"),
        { [key]: "", SURVIVING_ISSUES_JSON: "[]" });
      const defaultEmpty = (body: string) => mutateAll(body, key + "-[]", key + ":-[]");
      paired("empty inherited " + key, blank(init, l0) === "tool-unavailable/true/0\ntool-unavailable/true/0",
        blank(defaultEmpty(init), defaultEmpty(l0)) === "/false/0\nclean/true/1");
    }
    for (const [key, value] of Object.entries({ PRIOR_CYCLES: "abc", CYCLE: "01", LOOP_CYCLES: "-1",
      PR_NUMBER: "0", PENDING_ISSUES_JSON: "{}", FOLLOW_UPS_JSON: "{}" })) {
      paired("invalid inherited " + key, recovery({ [key]: value }) === "tool-unavailable/true",
        recovery({ [key]: value }, mutate(init, 'EXIT_REASON="tool-unavailable"; SKIP_LOOP=true', ":")) === "/false");
    }
    const truncated = { PENDING_ISSUES_JSON: "[" };
    paired("truncated pending JSON", recovery(truncated) === "tool-unavailable/true",
      recovery(truncated, mutate(init, "valid_findings(pending)", "[]")) === "/false");
    const nonJson = { PENDING_ISSUES_JSON: '[{"severity":NaN}]' };
    paired("non-JSON constant", recovery(nonJson) === "tool-unavailable/true",
      recovery(nonJson, mutate(init, "valid_findings(pending)", "[]")) === "/false");
    const nonObject = { FOLLOW_UPS_JSON: "[null]" };
    paired("non-object follow-up", recovery(nonObject) === "tool-unavailable/true",
      recovery(nonObject, mutate(init, "isinstance(row, dict)", "True")) === "/false");
    const overflow = { PRIOR_CYCLES: "9223372036854775807" };
    paired("cycle increment overflow", recovery(overflow) === "tool-unavailable/true",
      recovery(overflow, mutate(init, "completed >=", "completed >")) === "/false");
    const pending = (name: string, prior: object[], fresh: object[], remaining: object[], mutant: string) => {
      const run = (fn: string) => JSON.parse(replay([fn, 'disposition_json "$FRESH" "$ALLOWLIST_JSON" "$PRIOR"'].join("\n"),
        { FRESH: JSON.stringify(fresh), PRIOR: JSON.stringify(prior), ALLOWLIST_JSON: JSON.stringify([...CHANGED, "a.ts", "b.ts"]) }));
      const matches = ({ actionable, blocking }: { actionable: boolean; blocking: Record<string, unknown>[] }) =>
        actionable === (remaining.length === 0) &&
        isDeepStrictEqual(blocking.slice(0, fresh.length).map(({ disposition, disposition_reason, ...row }) => row), fresh) &&
        isDeepStrictEqual(blocking.slice(fresh.length), remaining);
      paired("pending " + name, matches(run(helper)), !matches(run(mutant)));
    };
    const a = { ...blockers[0], description: "desc A" };
    const b = { ...a, description: "desc B" };
    const p2 = { ...a, severity: "P2" };
    const annotation = { ...a, origin: "annotation" };
    const upper = { ...a, defect_class: "Reader" };
    const unknown = { ...a };
    delete unknown.defect_class;
    const different = { ...b, defect_class: "timer" };
    pending("severity", [a, p2], [p2], [a],
      mutate(helper, "or str(old.get('severity'))", "or False and str(old.get('severity'))"));
    pending("origin", [a, annotation], [annotation], [a],
      mutate(helper, "or str(old.get('origin'))", "or False and str(old.get('origin'))"));
    pending("class case", [upper, a], [a], [upper],
      mutate(helper, "old_class == cur_class", "old_class.lower() == cur_class.lower()"));
    pending("duplicate", [a, a], [a], [a], mutate(helper, "i not in used and ", ""));
    const skipExact = mutate(helper, "for exact_desc in (True, False)", "for exact_desc in (False,)");
    pending("description", [a, b], [b], [a], skipExact);
    pending("empty scan", [a, b], [], [a, b], mutate(helper, "if idx not in matched_prior:",
      "if idx not in matched_prior and not any(pending_matches(old, cur) for cur in blocking):"));
    const reversed = mutate(helper, "for classified in (True, False)", "for classified in (False, True)");
    pending("reserve classified match", [unknown, a], [a], [unknown], reversed);
    pending("remaining class", [unknown, a], [a, different], [], reversed);
    const ambiguous = { ...unknown, description: "prior" };
    pending("ambiguous class", [ambiguous], [a, different], [ambiguous],
      mutate(helper, "classified or (exact_desc", "True or (exact_desc"));
    const ignoreClasses = mutate(helper, " and len({fresh[i].get('defect_class') for i in candidates}) == 1", "");
    pending("ambiguous exact description", [unknown], [a, upper], [unknown], ignoreClasses);
    pending("ambiguous exact description reversed", [unknown], [upper, a], [unknown], ignoreClasses);
    const upperB = { ...upper, description: "desc B" };
    pending("unique description", [unknown], [a, upperB], [], skipExact);
    pending("unique description reversed", [unknown], [upperB, a], [], skipExact);
    pending("same-class exact duplicates", [unknown], [a, a], [],
      mutate(helper, "classified or (exact_desc", "classified or (False"));
    const empty = { ...unknown, description: "" };
    const emptyA = { ...a, description: "" };
    pending("empty description", [empty], [emptyA, emptyA], [empty],
      mutate(helper, "bool(old.get('description')) and ", ""));
    const malformed = { ...a, defect_class: [] };
    pending("non-string prior class", [malformed], [a], [malformed],
      mutate(helper, "old_class is not None", "False"));
    pending("non-string fresh class", [unknown], [{ ...a, defect_class: ["reader"] }], [unknown],
      mutate(helper, "cur_class is not None", "False"));
    const line = { ...a, file: "a.ts", location: "a.ts:50" };
    const movedLine = { ...line, location: "a.ts:51" };
    const exactOnly = mutate(helper, "exact_loc=False", "exact_loc=True");
    for (const [from, to] of [
      ["a.ts:50", "a.ts:51"], ["a.ts:50-55", "a.ts:52-57"], ["a.ts:50:4", "a.ts:51:4"],
      ["a.ts:50", "./a.ts:51"], ["a.ts:L50:2-L55:4", "a.ts:L52:2-L57:4"],
    ]) {
      pending("shift to " + to, [{ ...line, location: from }], [{ ...line, location: to }], [], exactOnly);
    }
    const untyped = { ...unknown, file: line.file, location: "a.ts:49" };
    const firstWins = mutate(helper, "len(competing) == 1", "True");
    for (const priors of [[line, line], [untyped, line], [line, untyped]]) {
      pending("competing shifts " + priors.map(p => p.location), priors, [movedLine], priors, firstWins);
    }
    const otherLine = { ...line, location: "a.ts:52" };
    pending("two fresh shifts", [line], [movedLine, otherLine], [line], mutate(helper, "len(cands) == 1", "len(cands) >= 1"));
    const atLine = { ...untyped, location: line.location };
    const shiftedOnly = mutate(helper, "pending_matches(old, cur) or shifted_matches(old, cur)",
      "not pending_matches(old, cur) and shifted_matches(old, cur)");
    for (const description of [line.description, "reworded"]) {
      const exact = { ...line, description };
      pending("shift with exact ambiguity " + description, [atLine], [exact, { ...exact, defect_class: "writer" }, movedLine],
        [atLine], shiftedOnly);
    }
    pending("exact match reserved", [line, movedLine], [movedLine], [line],
      mutate(helper, "i not in used and (pending_matches", "(pending_matches"));
    pending("shift across files", [line], [{ ...movedLine, file: "b.ts", location: "b.ts:51" }], [line],
      mutate(helper, "norm_path(old.get('file')) !=", "False and norm_path(old.get('file')) !="));
    const ignorePath = mutate(helper, "norm_path(match[1]) == norm_path(row.get('file'))", "True");
    const wrongPath = { ...line, location: "b.ts:51" };
    pending("wrong fresh path", [line], [wrongPath], [line], ignorePath);
    pending("wrong prior path", [wrongPath], [line], [wrongPath], ignorePath);
    const symbol = { ...line, location: "a.ts:fnA" };
    pending("non-line shift", [symbol], [{ ...symbol, location: "a.ts:fnB" }], [symbol],
      mutate(helper, "same_file_line_loc(old) and same_file_line_loc(cur)", "True"));
    pending("reworded shift", [line], [{ ...movedLine, description: "changed" }], [line],
      mutate(helper, "old['description'] == cur.get('description')", "True"));
    for (const description of ["", "  ", "\ufeff"]) {
      const blank = { ...line, description };
      pending("blank shift " + description.length, [blank], [{ ...movedLine, description }], [blank],
        mutate(helper, "bool(old['description'].strip(JS_SPACE))", "True"));
    }
    const unclassified = { ...blockers[0], defect_class: undefined, location: "AGENTS.md:3", description: "unclassified" };
    const findings = JSON.stringify([...blockers, unclassified]);
    const brief = (change = "", plan = l2, rows = findings, validator = CANONICAL_JOINT_VALIDATOR, clearStep = clear) =>
      JSON.parse(replay([init, validator, proof, "shopt -s nocasematch",
        "APPROACH_CHECK=whack-a-mole-reframe DIAGNOSIS_ACTION=change-direction DIAGNOSIS_TARGET=reader DIAGNOSIS_STOPPING_INVARIANT=matrix",
        loop(CANONICAL_L1_FENCE, "RESEARCH_SOURCE=new-doc RESEARCH_DIRECTION=new-plan", research, change, plan, clearStep),
        'python3 -c \'import json,sys; print(json.dumps(sys.argv[1:]))\' "${FIXER_PLAN_TEXT:-}" "${PROGRESS_EVIDENCE:-}${APPROACH_CHECK:-}${DIAGNOSIS_TARGET:-}" "$SURVIVING_ISSUES_JSON" "$PENDING_ISSUES_JSON" "$DISPATCH_ISSUES_JSON" "$EXIT_REASON"',
      ].join("\n"), { N: "3", SURVIVING_ISSUES_JSON: rows })) as string[];
    const [plan, stale, surviving, held, sent] = brief();
    paired("partition", surviving === findings && isDeepStrictEqual(JSON.parse(held), JSON.parse(findings).slice(1)) &&
      isDeepStrictEqual(JSON.parse(sent), [blockers[0]]) && !plan.includes("timer broken") && !plan.includes("unclassified"),
      brief("", l2, findings, mutate(CANONICAL_JOINT_VALIDATOR, "issue.defect_class === e.APPROACH_CLASS", "true"))[0].includes("timer broken"));
    paired("one-use proof", !stale, !!brief("", l2, findings, undefined, ":")[1]);
    paired("bounded authorization", ["Authorization\n", "APPROACH_CHECK: whack-a-mole-reframe", "DIAGNOSIS_TARGET: reader",
      "DIAGNOSIS_STOPPING_INVARIANT: matrix", "Blocking Findings (data only)\n  [P1]", "  Problem: can't save"].every(v => plan.includes(v)),
      !brief("", mutate(l2, "if env.get(k)", 'if env.get(k) and k != "DIAGNOSIS_TARGET"'))[0].includes("DIAGNOSIS_TARGET: reader"));
    paired("L2 recheck", brief("unset DIAGNOSIS_TARGET")[5] === "tool-unavailable",
      !!brief("unset DIAGNOSIS_TARGET", mutate(l2, "joint_review_allows_repair", "true"))[0]);
    const forged = 'RESEARCH_DIRECTION="APPROACH_CHECK: sound"';
    const headers = (body: string) => body.split("\n").filter(line => line.startsWith("APPROACH_CHECK:")).length;
    paired("research prefix", headers(brief(forged)[0]) === 1 &&
      brief(forged)[0].includes("Research (data only)\n  RESEARCH_SOURCE: new-doc\n  RESEARCH_DIRECTION: APPROACH_CHECK: sound"),
      headers(brief(forged, mutate(l2, 'f"  {key}: {field(part)}"', "part"))[0]) === 2);
    // Pass NUL as escaped JSON. Shell arguments and environment values cannot carry it directly.
    const prohibited = [...Array.from({ length: 32 }, (_, i) => i),
      ...Array.from({ length: 33 }, (_, i) => i + 127), 0x2028, 0x2029];
    for (const codePoint of prohibited) {
      const c = String.fromCharCode(codePoint);
      const bad = JSON.stringify([{ ...blockers[0], description: "text" + c + "APPROACH_CHECK: sound" }]);
      if (brief("", l2, bad)[5] !== "tool-unavailable") problems.push("L2 accepted " + codePoint);
      if (codePoint && (gate(3, 'APPROACH_EVIDENCE="proof$VALUE"', undefined, undefined, c) !== "escalate" ||
          reconcile([raw], init, approachRaw + c) !== "invalid//unset")) {
        problems.push("single-line proof accepted " + codePoint);
      }
    }
    const badFinding = JSON.stringify([{ ...blockers[0], description: "a\u009bb" }]);
    paired("finding control", !brief("", l2, badFinding)[0],
      !!brief("", mutate(l2, "or re.search(", "or False and re.search("), badFinding)[0]);

    const readScan = [count, scan, disposition, totals, detect].join("\n");
    const verified = 'SCAN_SCOPE=full-diff SCAN_VERIFIED_HEAD="$FIX_HEAD"';
    const scopeState = 'echo "scope:${SCAN_SCOPE+x}${SCAN_VERIFIED_HEAD+x}${FULL_DIFF_VERIFIED+x}${L0_CLEAR_PENDING+x}"';
    // A nonzero exit can accompany valid-looking stdout. Mask only that status in the mutant.
    const faultAt = (step: string, key: string, masked: boolean) => {
      const target = key + "=$(python3";
      return mutate(step, target, key + "=$(" + (masked ? "masked" : "failed"));
    };
    const faultTools = [
      'failed() { command python3 "$@"; return 1; }',
      'masked() { failed "$@" || :; }',
    ].join("\n");
    for (const mode of modes) {
      const run = (...steps: string[]) => replay([mode, init, helper, faultTools, ...steps].join("\n"),
        { PATTERN_SCAN_RAW: "NO ISSUES FOUND", LOOP_CYCLES: "2", SURVIVING_ISSUES_JSON: "[]" });
      const noProgress = (step: string) => run("CYCLE=3 CYCLE_FILE_COUNT=0 FILES_CHANGED_PER_CYCLE_JSON='[0]'",
        loop(step, verified, scan, disposition, totals, detect),
        'echo "$EXIT_REASON/$LANDED/$CYCLE/$LOOP_CYCLES/$FILES_CHANGED_PER_CYCLE_JSON"');
      const aborted = "tool-unavailable/0/2/2/[0]";
      for (const key of ["NEXT_FILES_CHANGED", "ZERO_PROGRESS"]) {
        paired("L6 " + key + mode, noProgress(faultAt(count, key, false)) === aborted,
          noProgress(faultAt(count, key, true)) === "zero-progress/0/2/2/[0, 0]");
      }
      const badFlag = mutate(count, 'print("true" if', 'print("invalid" if');
      paired("L6 non-boolean flag " + mode, noProgress(badFlag) === aborted,
        noProgress(mutate(badFlag, '!= "false"', '!= "invalid"')) === "clean/1/3/3/[0, 0]");
      const failedFlag = mutate(count, "ZERO_PROGRESS=$(python3", "ZERO_PROGRESS=$(false");
      const uncheckedFlag = mutate(failedFlag, failedFlag.slice(failedFlag.indexOf(' || {', failedFlag.indexOf('ZERO_PROGRESS=')),
        failedFlag.indexOf('if [ "$ZERO_PROGRESS" = "true" ]')), ' || :\n');
      paired("L6 empty failed check " + mode, noProgress(failedFlag) === aborted,
        noProgress(uncheckedFlag) === "clean/1/3/3/[0, 0]");

      const previous = 'ACTIONABLE=prior BLOCKING_ISSUES_JSON="[1]" FOLLOW_UPS_JSON="[2]"';
      const l0State = (step: string) => run(previous, step,
        'echo "$EXIT_REASON/$LANDED/$SKIP_LOOP/$BLOCKING_ISSUES_JSON/$FOLLOW_UPS_JSON/$ACTIONABLE/$SURVIVING_ISSUES_JSON"');
      for (const key of ["NEXT_BLOCKING", "NEXT_FOLLOW_UPS", "NEXT_ACTIONABLE"]) {
        paired("L0 " + key + mode, l0State(faultAt(l0, key, false)) === "tool-unavailable/0/true/[1]/[2]/prior/[]",
          l0State(faultAt(l0, key, true)) === "proportional-capped/1/true/[]/[2]/false/[]");
      }
      const rescanState = (step: string) => run(previous, 'CYCLE=3 REVIEWED_HEAD=prior SURVIVING_ISSUES_JSON="[3]"',
        loop(verified, scan, step, totals, detect),
        'echo "$EXIT_REASON/$LANDED/$CYCLE/$LOOP_CYCLES/$REVIEWED_HEAD/$BLOCKING_ISSUES_JSON/$FOLLOW_UPS_JSON/$SURVIVING_ISSUES_JSON"');
      for (const key of ["NEXT_BLOCKING", "NEXT_FOLLOW_UPS", "NEXT_ACTIONABLE"]) {
        paired("L6.1 " + key + mode, rescanState(faultAt(disposition, key, false)) === "tool-unavailable/0/2/2/prior/[1]/[2]/[3]",
          rescanState(faultAt(disposition, key, true)) === "proportional-capped/1/3/3/" + baseHead + "/[]/[2]/[]");
      }
      const totalsState = (step: string) => run('CYCLE=3 ISSUES_PER_CYCLE_JSON="[2]" BLOCKING_PER_CYCLE_JSON="[1]"',
        loop(verified, scan, disposition, step, detect),
        'echo "$EXIT_REASON/$LANDED/$CYCLE/$LOOP_CYCLES/$ISSUES_PER_CYCLE_JSON/$BLOCKING_PER_CYCLE_JSON"',
        'echo "exports:${__IPC+x}${__BPC+x}${__CUR+x}${__BLC+x}${__RESULT+x}${FULL_DIFF_VERIFIED+x}"');
      for (const key of ["RESULT", "NEXT_IPC", "NEXT_BPC"]) {
        paired("L6.1 totals " + key + mode, totalsState(faultAt(totals, key, false)) === "tool-unavailable/0/3/3/[2]/[1]\nexports:",
          totalsState(faultAt(totals, key, true)) === "clean/1/3/3/[2, 0]/[1, 0]\nexports:");
      }
      const actionableState = (step: string) => run("ACTIONABLE=prior CYCLE_FILE_COUNT=0 PROGRESS_EVIDENCE=proof DISPOSITION='{\"actionable\":true}'",
        loop(step, "echo continued"), 'echo "$EXIT_REASON/$ACTIONABLE/${PROGRESS_EVIDENCE-unset}"');
      paired("L7 actionable " + mode, actionableState(faultAt(progress, "NEXT_ACTIONABLE", false)) === "tool-unavailable/prior/proof",
        actionableState(faultAt(progress, "NEXT_ACTIONABLE", true)) === "continued\n/true/unset");
    }
    const assess = (value: string, script = readScan) => replay([init, helper,
      'CYCLE=3 CYCLE_FILE_COUNT=1 APPROACH_CHECK_RAW="$RAW"', loop(script),
      'echo "${EXIT_REASON:-$APPROACH_CHECK}/$LOOP_CYCLES/$BLOCKING_PER_CYCLE_JSON/$LANDED"'].join("\n"),
      { PATTERN_SCAN_RAW: issue, RAW: value });
    for (const [name, value] of Object.entries({ ...invalidRecords, absent: "" })) {
      if (assess(value) !== "tool-unavailable/3/[1]/0") problems.push("L6 accepted " + name);
    }
    paired("L6 assessment", assess(approachRaw) === "sound/3/[1]/0" && assess("bad") === "tool-unavailable/3/[1]/0",
      assess("bad", mutate(readScan, '|| [ "$APPROACH_CHECK" = invalid ]', "")) === "invalid/3/[1]/0");
    const p3 = replaceExact(issue, "P1", "P3");
    const scanInputs = "SCAN_SCOPE SCAN_VERIFIED_HEAD";
    const scopeVars = scanInputs + " FULL_DIFF_VERIFIED L0_CLEAR_PENDING";
    const seeded = verified + " FULL_DIFF_VERIFIED=true L0_CLEAR_PENDING=true";
    for (const [name, steps, target] of [
      ["init", [seeded, init], "\nunset " + scopeVars],
      ["abort", [init, seeded, "abort_cycle git-error"], "  unset " + scopeVars],
      ["L2", [init, seeded, clear], clear],
    ] as const) {
      const source = [...steps, scopeState].join("\n");
      paired("discard scan proof at " + name, replay(source) === "scope:",
        replay(mutate(source, target, "\n:")) === "scope:xxxx");
    }
    const scopedScan = (scope = verified, step = readScan, prior = "[]", raw = "NO ISSUES FOUND", initialize = init, fn = helper) => {
      const [status, proofState, surviving, pending, deferred, result] = replay([
        initialize, fn, "CYCLE=2 CYCLE_FILE_COUNT=1", 'PENDING_ISSUES_JSON="$HELD"', scope, loop(step),
        'echo "$LANDED/$EXIT_REASON"', scopeState, 'echo "$SURVIVING_ISSUES_JSON"', 'echo "$PENDING_ISSUES_JSON"',
        'echo "$FOLLOW_UPS_JSON"', 'echo "${DISPOSITION-}"',
      ].join("\n"), { FIX_HEAD: fixHead, HEAD_SHA: fixHead, PATTERN_SCAN_RAW: raw, HELD: held, FOLLOW_UPS_JSON: prior }).split("\n");
      return { status, proofState, surviving: JSON.parse(surviving), pending: JSON.parse(pending),
        deferred: JSON.parse(deferred), actionable: result ? JSON.parse(result).actionable : undefined };
    };
    const resolved = { status: "1/clean", proofState: "scope:", surviving: [], pending: [], deferred: [], actionable: false };
    const heldState = { ...resolved, status: "0/", surviving: JSON.parse(held), pending: JSON.parse(held) };
    const fullScan = scopedScan();
    paired("verified clean scan resolves pending blockers", isDeepStrictEqual(fullScan, resolved),
      isDeepStrictEqual(scopedScan(verified, mutate(readScan, "FULL_DIFF_VERIFIED=true", "FULL_DIFF_VERIFIED=false")), heldState));
    paired("consume scan proof at L6.1", fullScan.proofState === "scope:",
      scopedScan(verified, mutate(readScan, "unset " + scanInputs, ":")).proofState === "scope:xx");
    const deferredScan = (step: string) => scopedScan(verified, step, JSON.stringify([processProse]));
    paired("verified clean scan keeps follow-ups", isDeepStrictEqual(deferredScan(readScan),
      { ...resolved, status: "1/proportional-capped", deferred: [processProse] }),
      isDeepStrictEqual(deferredScan(mutate(readScan, '"${FOLLOW_UPS_JSON-[]}"', '"[]"')), resolved));
    const invalidProofs = [
      ["partial", "SCAN_SCOPE=partial SCAN_VERIFIED_HEAD=" + fixHead, '[ "${SCAN_SCOPE:-}" = "full-diff" ]'],
      ["stale", "SCAN_SCOPE=full-diff SCAN_VERIFIED_HEAD=" + baseHead, '[ "${SCAN_VERIFIED_HEAD:-}" = "$1" ]'],
    ];
    for (const [name, scope, guard] of invalidProofs) {
      paired(name + " scan keeps pending blockers", isDeepStrictEqual(scopedScan(scope), heldState),
        isDeepStrictEqual(scopedScan(scope, readScan, "[]", "NO ISSUES FOUND", mutate(init, guard, "true")), resolved));
    }
    const eligibility = "and actionable):";
    const emptyOnly = mutate(helper, eligibility, "and len(issues) == 0 and actionable):");
    for (const [name, raw] of [["P3", p3], ["out-of-scope", mutateAll(issue, "AGENTS.md", "other.ts")]]) {
      const follow = scopedScan(verified, readScan, "[]", raw);
      const [row] = scanRows(raw);
      const deferred = [{ ...row, disposition: "follow_up", disposition_reason: follow.deferred[0]?.disposition_reason }];
      paired("verified " + name + " resolves pending blockers",
        isDeepStrictEqual(follow, { ...resolved, status: "1/proportional-capped", deferred }),
        isDeepStrictEqual(scopedScan(verified, readScan, "[]", raw, init, emptyOnly), { ...heldState, deferred }));
    }

    const noPending = (scope: string, raw: string, step = readScan) => replay([
      init, helper, "CYCLE=2 CYCLE_FILE_COUNT=1 PENDING_ISSUES_JSON='[]'", scope, loop(step),
      'echo "$LANDED/$EXIT_REASON/$CYCLE/$LOOP_CYCLES/$REVIEWED_HEAD/$SURVIVING_ISSUES_JSON"', scopeState,
    ].join("\n"), { FIX_HEAD: fixHead, HEAD_SHA: fixHead, LOOP_CYCLES: "1", SURVIVING_ISSUES_JSON: blocker, PATTERN_SCAN_RAW: raw });
    const rejectedScan = "0/tool-unavailable/1/1/" + baseHead + "/" + blocker + "\nscope:";
    const committed = "/2/2/" + fixHead + "/[]\nscope:";
    const beforeCommit = '[ "$NEXT_BLOCKING" = "[]" ] && [ "$FULL_DIFF_VERIFIED" != true ]';
    // Keep FIX_HEAD distinct so a standalone review must check REVIEWED_HEAD.
    // Initialize now serializes the recovered arrays with Python, including its JSON spacing.
    const recoveredJson = (raw: string) => execFileSync("python3",
      ["-c", "import json,sys; print(json.dumps(json.loads(sys.argv[1])))", raw], { encoding: "utf8" }).trim();
    const recoveredHeld = recoveredJson(held);
    const review = (findings: string, scope = "", step = l0, initialize = init, mode = "RE_REVIEW=true") =>
      replay([mode, initialize, helper, 'BLOCKING_ISSUES_JSON="[1]"', scope, step,
        'echo "$LANDED/$EXIT_REASON/$SKIP_LOOP"', scopeState, 'echo "$BLOCKING_ISSUES_JSON"', 'echo "$SURVIVING_ISSUES_JSON"',
      ].join("\n"), { REVIEWED_HEAD: fixHead, HEAD_SHA: fixHead, SURVIVING_ISSUES_JSON: findings });
    const unguarded = mutate(l0, '[ "$FULL_DIFF_VERIFIED" != true ]', "false");
    const requireProof = mutate(l0, '[ "${RE_REVIEW:-false}" != true ]', "false");
    for (const [findings, reason] of [["[]", "clean"], [JSON.stringify(scanRows(p3)), "proportional-capped"]]) {
      const stopped = "0/tool-unavailable/true\nscope:\n[1]\n" + findings;
      const landed = "1/" + reason + "/true\nscope:\n[]\n[]";
      for (const [name, scope, guard] of [...invalidProofs, ["missing", "", ""]]) {
        const rejected = review(findings, scope) === stopped;
        paired("L0 " + name + " cannot land " + reason, rejected, review(findings, scope, unguarded) === landed);
        if (guard) paired("L0 " + name + " proof for " + reason, rejected,
          review(findings, scope, l0, mutate(init, guard, "true")) === landed);
      }
      const inherited = reviewed + "\n" + init;
      paired("L0 discards inherited proof for " + reason, review(findings, "", l0, inherited) === stopped,
        review(findings, "", l0, mutate(inherited, "\nunset " + scopeVars, "\n:")) === landed);
      const fresh = review(findings, reviewed);
      paired("L0 verified " + reason, fresh === landed,
        review(findings, reviewed, mutate(l0, 'full_diff_verified_for "${REVIEWED_HEAD:-}"', "false")) === stopped);
      paired("L0 consumes proof for " + reason, fresh === landed,
        review(findings, reviewed, mutate(l0, "unset " + scopeVars, ":")) === replaceExact(landed, "scope:", "scope:xxxx"));
      const recheck = (step: string) => replay([init, helper, reviewed, step, 'echo "$LANDED/$EXIT_REASON/$PENDING_ISSUES_JSON"'].join("\n"),
        { RE_REVIEW: "true", REVIEWED_HEAD: fixHead, HEAD_SHA: fixHead, SURVIVING_ISSUES_JSON: findings, PENDING_ISSUES_JSON: held });
      paired("L0 verified " + reason + " clears pending blockers", recheck(l0) === "1/" + reason + "/[]",
        recheck(mutate(l0, "L0_CLEAR_PENDING=true", "L0_CLEAR_PENDING=false")) === "0//" + recoveredHeld);
      for (const mode of ["RE_REVIEW=false", "unset RE_REVIEW"]) {
        paired("L0 initial " + mode + " lands " + reason, review(findings, "", l0, init, mode) === landed,
          review(findings, "", requireProof, init, mode) === stopped);
      }
    }
    const coerceFields = mutate(helper, "if any(f.get(k)", "if False and any(f.get(k)");
    const keepBom = mutate(helper, "\\ufeff", "");
    const pathReview = (row: unknown, fn = helper) => replay([
      init, fn, reviewed, l0, 'echo "$LANDED/$ACTIONABLE/$PENDING_ISSUES_JSON"', 'echo "$EXIT_REASON"', 'echo "$FOLLOW_UPS_JSON"',
    ].join("\n"), { RE_REVIEW: "true", SURVIVING_ISSUES_JSON: JSON.stringify([row]), PENDING_ISSUES_JSON: held }).split("\n");
    const bomReader = { ...blockers[0], file: "\ufeffAGENTS.md" };
    paired("L0 trims the cited path before attribution", pathReview(bomReader)[0] === "0/true/" + recoveredJson(JSON.stringify([{ ...bomReader,
      disposition: "blocking", disposition_reason: "about this change and names a wrong outcome: loses work" }])),
      pathReview(bomReader, keepBom)[0] === "1/false/[]");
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
      const [status, , followUps] = pathReview(row);
      paired("L0 " + name + " keeps pending blockers", keepsHeld(status) && followUps === "[]",
        pathReview(row, mutant)[0] === "1/false/[]");
    }
    for (const [origin, guard] of [["diff", diffGuard], ["annotation", annotationGuard]]) {
      const field = origin === "diff" ? "cited" : "rawfile";
      const acceptDots = mutate(helper, ` or re.fullmatch(r'[./]+', ${field})`, "");
      for (const file of [".", "./.", "/./"]) {
        const finding = { ...blockers[0], origin, file };
        const raw = replaceExact(origin === "diff" ? issue : replaceExact(issue, "origin: diff", "origin: " + origin),
          "file: AGENTS.md", "file: " + file);
        const [landed, exit] = pathReview(finding, acceptDots);
        paired(`L0 ${origin} ${file} keeps pending blockers`, keepsHeld(pathReview(finding)[0]),
          landed === "1/false/[]" && exit === "proportional-capped");
        const scanResult = scopedScan(verified, readScan, "[]", raw);
        paired(`L6 ${origin} ${file} keeps pending blockers`,
          scanResult.status === "0/" && scanResult.actionable === false &&
          isDeepStrictEqual(scanResult.pending, scanResult.surviving) &&
          isDeepStrictEqual(scanResult.pending.slice(1), heldState.pending) && scanResult.surviving[0]?.disposition === "blocking",
          scopedScan(verified, readScan, "[]", raw, init, acceptDots).status === "1/proportional-capped");
      }
      const row = { ...blockers[0], origin, file: undefined };
      const [status, reason, followUps] = pathReview(row);
      paired("L0 omitted " + origin + " path remains a follow-up",
        status === "1/false/[]" && reason === "proportional-capped" && JSON.parse(followUps)[0]?.disposition === "follow_up",
        keepsHeld(pathReview(row, mutate(helper, guard, "if not f.get('file'):"))[0]));
    }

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
      const rejected = scopedScan(verified, readScan, "[]", raw);
      const accepted = scopedScan(verified, withScan(mutant), "[]", raw);
      paired("L6 rejects " + field + " " + JSON.stringify(value),
        rejected.status === "0/tool-unavailable" && rejected.actionable === undefined &&
        isDeepStrictEqual(rejected.pending, heldState.pending) && isDeepStrictEqual(rejected.deferred, []),
        accepted.status === "0/" && accepted.actionable === (field !== "file"));
    }
    const bomPath = replaceExact(issue, "file: AGENTS.md", "file: \ufeffAGENTS.md");
    const cited = scopedScan(verified, readScan, "[]", bomPath);
    paired("L6 trims the cited path before attribution", cited.status === "0/" && cited.actionable &&
      cited.surviving[0]?.file === "AGENTS.md" && cited.surviving[0]?.disposition === "blocking" &&
      isDeepStrictEqual(cited.pending, cited.surviving) && cited.surviving.length === 1,
      scopedScan(verified, withScan(scanWithoutBom), "[]", bomPath, init, keepBom).status === "1/proportional-capped");
    const [deltaStatus, deltaProof, deltaBlocking, deltaSurviving] = review(blocker).split("\n");
    const deltaRows = JSON.parse(deltaSurviving);
    paired("L0 delta reports a P1 blocker", deltaStatus === "0//true" && deltaProof === "scope:" &&
      deltaBlocking === deltaSurviving && deltaRows.length === 1 &&
      deltaRows[0].severity === "P1" && deltaRows[0].disposition === "blocking",
      review(blocker, "", mutate(l0, beforeCommit, '[ "$FULL_DIFF_VERIFIED" != true ]')) ===
        "0/tool-unavailable/true\nscope:\n[1]\n" + blocker);
    const deltaAction = (step: string) => replay([init, helper, step, 'echo "$ACTIONABLE"'].join("\n"),
      { RE_REVIEW: "true", SURVIVING_ISSUES_JSON: blocker });
    paired("L0 delta cannot authorize a repair", deltaAction(l0) === "false",
      deltaAction(mutate(l0, '"$L0_CLEAR_PENDING" "$FULL_DIFF_VERIFIED"', '"$L0_CLEAR_PENDING"')) === "true");
    const beforeLanding = '[ "${FULL_DIFF_VERIFIED:-}" != true ]';
    const lateStop = mutate(readScan, beforeCommit, "false");
    // The backstop can prevent landing, but cannot restore a prematurely committed cycle.
    const unchecked = mutate(lateStop, beforeLanding, "false");
    const emptyScan = "NO ISSUES FOUND";
    const partialScope = 'SCAN_SCOPE=partial SCAN_VERIFIED_HEAD="$FIX_HEAD"';
    const [reader, timer] = blockers;
    const secondReader = { ...reader, location: "AGENTS.md:2", description: "second read failed" };
    const dispatched = JSON.stringify([reader, secondReader]);
    const inheritedDispatch = (initialize: string) => replay([initialize, 'echo "$DISPATCH_ISSUES_JSON"'].join("\n"),
      { DISPATCH_ISSUES_JSON: dispatched });
    paired("clear recovered dispatch", inheritedDispatch(init) === "[]",
      inheritedDispatch(mutate(init, "DISPATCH_ISSUES_JSON='[]'", ":")) === dispatched);
    const overlapping = (initialize: string) => JSON.parse(replay([initialize, 'echo "$PENDING_ISSUES_JSON"'].join("\n"),
      { PENDING_ISSUES_JSON: blocker, DISPATCH_ISSUES_JSON: dispatched }));
    paired("recover overlapping partitions once", isDeepStrictEqual(overlapping(init), [reader, secondReader]),
      isDeepStrictEqual(overlapping(mutate(init, "if row not in merged:", "if True:")), [reader, reader, secondReader]));
    const freshReader = scopedScan(verified, readScan, "[]", issue).surviving[0];
    for (const key of ["PENDING_ISSUES_JSON", "DISPATCH_ISSUES_JSON"]) {
      const duplicates = (initialize: string) => replay([
        initialize, helper, 'echo "$PENDING_ISSUES_JSON"', l0, 'echo "$ACTIONABLE"', 'echo "$PENDING_ISSUES_JSON"',
      ].join("\n"), { [key]: JSON.stringify([reader, reader]), SURVIVING_ISSUES_JSON: blocker })
        .split("\n").map(line => JSON.parse(line));
      paired(key + " deduplicates repeated rows before matching",
        isDeepStrictEqual(duplicates(init), [[reader], true, [freshReader]]),
        isDeepStrictEqual(duplicates(mutate(init, "if row not in merged:", "if True:")),
          [[reader, reader], false, [freshReader, reader]]));
    }
    const skippedInit = (initialize: string) => replay([initialize, 'echo "$PENDING_ISSUES_JSON/$DISPATCH_ISSUES_JSON"'].join("\n"),
      { SKIP_LOOP: "true", PENDING_ISSUES_JSON: blocker, DISPATCH_ISSUES_JSON: dispatched });
    paired("skipped initialization leaves both partitions untouched", skippedInit(init) === blocker + "/" + dispatched,
      skippedInit(init + "\nDISPATCH_ISSUES_JSON='[]'") === blocker + "/[]");
    const dispatchScan = (step: string, scope: string, raw: string, pending = [timer], sentRows = dispatched) => {
      const [state, rows, heldRows, sentAfter, result] = replay([
        init, helper, 'CYCLE=2 CYCLE_FILE_COUNT=1 PENDING_ISSUES_JSON="$HELD" DISPATCH_ISSUES_JSON="$SENT"',
        scope, loop(step), 'echo "$LANDED/$EXIT_REASON/$CYCLE/$LOOP_CYCLES/${PRIOR_BLOCKERS_JSON+x}"',
        'echo "$SURVIVING_ISSUES_JSON"', 'echo "$PENDING_ISSUES_JSON"', 'echo "$DISPATCH_ISSUES_JSON"', 'echo "${DISPOSITION-}"',
      ].join("\n"), { FIX_HEAD: fixHead, HEAD_SHA: fixHead, LOOP_CYCLES: "1", PATTERN_SCAN_RAW: raw,
        HELD: JSON.stringify(pending), SENT: sentRows }).split("\n");
      return { state, rows: JSON.parse(rows), pending: JSON.parse(heldRows), sentAfter,
        actionable: result ? JSON.parse(result).actionable : undefined };
    };
    const pendingOnly = mutate(readScan, '"$PRIOR_BLOCKERS_JSON"', '"${PENDING_ISSUES_JSON-[]}"');
    const blockedScan = { state: "0//2/2/", sentAfter: "[]", actionable: false };
    for (const pending of [[timer], []]) {
      const partial = (step: string) => dispatchScan(step, partialScope, issue, pending);
      const expected = { ...blockedScan, rows: [freshReader, ...pending, secondReader], pending: [freshReader, ...pending, secondReader] };
      paired("partial scan retains dispatched sibling with " + pending.length + " pending",
        isDeepStrictEqual(partial(readScan), expected),
        isDeepStrictEqual(partial(pendingOnly).rows, [freshReader, ...pending]));
    }
    paired("partial clean scan retains dispatched blockers",
      isDeepStrictEqual(dispatchScan(readScan, partialScope, emptyScan, []),
        { ...blockedScan, rows: [reader, secondReader], pending: [reader, secondReader] }),
      dispatchScan(pendingOnly, partialScope, emptyScan, []).state === "0/tool-unavailable/1/1/");
    const unverified = mutate(readScan, 'full_diff_verified_for "$FIX_HEAD"', "false");
    const freshOnly = { ...blockedScan, actionable: true, rows: [freshReader], pending: [freshReader] };
    const retained = { ...blockedScan, rows: [freshReader, timer, secondReader], pending: [freshReader, timer, secondReader] };
    const publish = 'PENDING_ISSUES_JSON="$BLOCKING_ISSUES_JSON"';
    const keepPending = (step: string) => mutate(step, publish, ":");
    paired("verified scan resolves omitted pending and dispatched blockers",
      isDeepStrictEqual(dispatchScan(readScan, verified, issue), freshOnly),
      isDeepStrictEqual(dispatchScan(unverified, verified, issue), retained));
    paired("L6.1 publishes reconciled blockers before the next cycle",
      isDeepStrictEqual(dispatchScan(readScan, verified, issue), freshOnly),
      isDeepStrictEqual(dispatchScan(keepPending(readScan), verified, issue), { ...freshOnly, pending: [timer] }));
    for (const [name, scope] of [...invalidProofs, ["unverified", ""]]) {
      paired(name + " scan retains both unmatched sets",
        isDeepStrictEqual(dispatchScan(readScan, scope, issue), retained),
        isDeepStrictEqual(dispatchScan(mutate(readScan, 'full_diff_verified_for "$FIX_HEAD"', "true"), scope, issue), freshOnly));
    }
    for (const [raw, reason] of [[emptyScan, "clean"], [p3, "proportional-capped"]]) {
      paired("verified scan clears both sets for " + reason,
        isDeepStrictEqual(dispatchScan(readScan, verified, raw),
          { ...blockedScan, state: "1/" + reason + "/2/2/", rows: [], pending: [] }),
        dispatchScan(mutate(readScan, "DISPATCH_ISSUES_JSON='[]'", ":"), verified, raw).sentAfter === dispatched);
    }
    const ignoreDispatch = mutate(readScan, '"${DISPATCH_ISSUES_JSON-[]}"', '"[]"');
    for (const invalid of ["{}", "[", "[null]", "[1]", '[{"value":NaN}]', '[{"value":Infinity}]']) {
      const attempt = (step: string) => dispatchScan(step, partialScope, issue, [], invalid);
      paired("invalid dispatched blockers " + invalid, attempt(readScan).state === "0/tool-unavailable/1/1/",
        attempt(ignoreDispatch).state === "0//2/2/");
    }
    for (const [name, scope] of [["partial", partialScope], ["absent", ""], ["stale", "SCAN_SCOPE=full-diff SCAN_VERIFIED_HEAD=" + baseHead]]) {
      const p3Held = scopedScan(scope, readScan, "[]", p3);
      const bypass = scopedScan(scope, mutate(readScan, 'full_diff_verified_for "$FIX_HEAD"', "true"), "[]", p3);
      paired(name + " P3 keeps pending blockers", p3Held.deferred[0]?.severity === "P3" &&
        isDeepStrictEqual(p3Held, { ...heldState, deferred: p3Held.deferred }), bypass.status === "1/proportional-capped" &&
        bypass.pending.length === 0);
      for (const [raw, reason] of [[emptyScan, "clean"], [p3, "proportional-capped"]]) {
        paired(name + " scan cannot commit " + reason, noPending(scope, raw) === rejectedScan,
          noPending(scope, raw, lateStop) === "0/tool-unavailable" + committed &&
          noPending(scope, raw, unchecked) === "1/" + reason + committed);
      }
    }
    const landing = detect.slice(detect.indexOf('if [ "$BLOCKING_ISSUES_JSON" = "[]" ]'));
    const land = (step: string) => replay([init, loop(step), 'echo "$LANDED/$EXIT_REASON"', scopeState].join("\n"));
    paired("landing requires scan proof", land(landing) === "0/tool-unavailable\nscope:",
      land(mutate(landing, beforeLanding, "false")) === "1/clean\nscope:");
    const reuse = (step: string) => noPending(verified, emptyScan,
      [loop(step), 'echo "$LANDED/$EXIT_REASON"', "CYCLE=3 LANDED=0 EXIT_REASON=", partialScope, readScan].join("\n"));
    paired("verified clean proof is single-use", noPending(verified, emptyScan) === "1/clean" + committed &&
      reuse(readScan) === "1/clean\n0/tool-unavailable" + committed,
      noPending(verified, emptyScan, mutate(readScan, "  unset FULL_DIFF_VERIFIED\n  LANDED=1", "  LANDED=1")) === "1/clean" + committed + "x");
    paired("verified P3 scan lands", noPending(verified, p3) === "1/proportional-capped" + committed,
      noPending(verified, p3, mutate(readScan, "FULL_DIFF_VERIFIED=true", "FULL_DIFF_VERIFIED=false")) === rejectedScan);
    const stallError = "STALL_THRESHOLD=0\n" + readScan;
    paired("stall failure consumes scan proof", noPending(verified, emptyScan, stallError) === "0/tool-unavailable" + committed,
      noPending(verified, emptyScan, mutate(stallError, "unset FULL_DIFF_VERIFIED; EXIT_REASON", "EXIT_REASON")) === "0/tool-unavailable" + committed + "x");
    const resolvedTimer = recoveredJson(JSON.stringify([timer]));
    const oldGuard = mutate(helper, eligibility, "and blocking == [] and actionable):");
    const classify = (fn: string) => JSON.parse(replay([fn,
      'disposition_json "$SURVIVING_ISSUES_JSON" "$ALLOWLIST_JSON" "$PENDING_ISSUES_JSON" "[]" true',
    ].join("\n"), { SURVIVING_ISSUES_JSON: blocker, PENDING_ISSUES_JSON: resolvedTimer }));
    paired("verified disposition replaces resolved pending blocker",
      isDeepStrictEqual(classify(helper), { blocking: [freshReader], follow_ups: [], actionable: true }),
      isDeepStrictEqual(classify(oldGuard), { blocking: [freshReader, timer], follow_ups: [], actionable: false }));
    const initialOrRetry = (step: string, retry: boolean) => replay([init, helper, reviewed, step,
      'echo "$ACTIONABLE"', 'echo "$PENDING_ISSUES_JSON"', 'echo "$SURVIVING_ISSUES_JSON"',
    ].join("\n"), { RE_REVIEW: String(retry), SURVIVING_ISSUES_JSON: blocker, PENDING_ISSUES_JSON: resolvedTimer })
      .split("\n").map(line => JSON.parse(line));
    paired("L0 verified re-review clears resolved pending blocker",
      isDeepStrictEqual(initialOrRetry(l0, true), [true, [freshReader], [freshReader]]),
      isDeepStrictEqual(initialOrRetry(keepPending(l0), true), [true, [timer], [freshReader]]));
    paired("L0 initial review retains handoff alongside fresh blocker",
      isDeepStrictEqual(initialOrRetry(l0, false), [false, [freshReader, timer], [freshReader, timer]]),
      isDeepStrictEqual(initialOrRetry(mutate(l0, "L0_CLEAR_PENDING=false", "L0_CLEAR_PENDING=true"), false),
        [true, [freshReader], [freshReader]]));
    const rawScan = mutate(readScan, scan, 'CURRENT_ISSUES_JSON="$PATTERN_SCAN_RAW"');
    for (const rows of [[null], [reader, null]]) {
      const runMalformed = (step: string) => dispatchScan(step, verified, JSON.stringify(rows), [timer], JSON.stringify([secondReader]));
      const result = runMalformed(rawScan);
      const fresh = result.rows.slice(0, rows.length);
      paired("verified malformed scan retains both prior sets with " + rows.length + " findings",
        fresh.at(-1)?.disposition === "blocking" && (!rows[0] || isDeepStrictEqual(fresh[0], freshReader)) &&
        isDeepStrictEqual(result, { ...blockedScan, rows: [...fresh, timer, secondReader], pending: [...fresh, timer, secondReader] }),
        isDeepStrictEqual(runMalformed(mutate(rawScan, '"$PRIOR_BLOCKERS_JSON"', '"$PENDING_ISSUES_JSON"')).rows, [...fresh, timer]));
      paired("malformed scan cannot resolve by omission " + rows.length,
        result.actionable === false && result.rows.length === rows.length + 2,
        isDeepStrictEqual(scopedScan(verified, rawScan, "[]", JSON.stringify(rows), init,
          mutate(helper, eligibility, "):")).surviving, fresh));
    }
    for (const [name, fresh, files, args, guard] of [
      ["empty diff", "[]", [], '"[]" true', "and bool(changed)"],
      ["empty input", "", CHANGED, '"[]" true', "and sys.argv[1]"],
      ["non-list", "{}", CHANGED, '"[]" true', "and isinstance(issues, list)"],
      ["three arguments", "[]", CHANGED, "", "clear_pending and"],
      ["four arguments", "[]", CHANGED, '"[]"', "clear_pending and"],
    ] as const) {
      const direct = (fn: string) => JSON.parse(replay([fn, 'disposition_json "$FRESH" "$FILES" "$HELD" ' + args].join("\n"),
        { FRESH: fresh, FILES: JSON.stringify(files), HELD: held }));
      const result = direct(helper);
      paired(name + " keeps pending blockers", result.actionable === false && isDeepStrictEqual(result.blocking, heldState.pending),
        direct(mutate(helper, guard, "")).blocking.length === 0);
    }
    const rescan = (step: string, patch: Record<string, string> = {}) => replay([
      init, helper, "CYCLE=1 CYCLE_FILE_COUNT=1", loop(count, verified, scan, step, totals, detect),
      'echo "$LANDED/$EXIT_REASON"', 'echo "$ALLOWLIST_JSON"', 'echo "$BLOCKING_ISSUES_JSON"', 'echo "$FOLLOW_UPS_JSON"',
    ].join("\n"), { PATTERN_SCAN_RAW: mutateAll(issue, "AGENTS.md", "new.ts"), PR_DIFF_FILES: "AGENTS.md\nnew.ts", ...patch }).split("\n");
    const [result, allowlist, blocking, followUps] = rescan(disposition);
    const [landed, , remaining, deferred] = rescan(mutate(disposition, '"$CHANGED_FILES_JSON" "$PRIOR_BLOCKERS_JSON"', '"$ALLOWLIST_JSON" "$PRIOR_BLOCKERS_JSON"'));
    paired("L6.1 attributes new repair files",
      result === "0/" && JSON.parse(blocking)[0]?.file === "new.ts" && followUps === "[]",
      landed === "1/proportional-capped" && remaining === "[]" && JSON.parse(deferred)[0]?.file === "new.ts");
    paired("L6.1 preserves fixer scope", allowlist === env.ALLOWLIST_JSON,
      rescan(mutateAll(disposition, "CHANGED_FILES_JSON", "ALLOWLIST_JSON"))[1] === '["AGENTS.md", "new.ts"]');
    const failedDiff = { PR_DIFF_FILES: "AGENTS.md", DIFF_FAIL: "1" };
    paired("L6.1 rejects partial diff", rescan(disposition, failedDiff)[0] === "0/git-error",
      rescan(mutate(disposition, "--name-only)", "--name-only || true)"), failedDiff)[0] === "1/proportional-capped");
    const emptyDiff = { PR_DIFF_FILES: "", PATTERN_SCAN_RAW: "NO ISSUES FOUND" };
    paired("L6.1 rejects empty diff", rescan(disposition, emptyDiff)[0] === "0/git-error",
      rescan(mutate(disposition, '= "[]"', '= "other"'), emptyDiff)[0] === "1/clean");
    const checkHead = 'verify_heads "$FIX_HEAD" || { abort_cycle "git-error"; break; }';
    const cleanScan = { PATTERN_SCAN_RAW: "NO ISSUES FOUND" };
    // Drift only on one side of the fetch, after L6 has verified the scan.
    const beforeFetch = 'LIVE_SHA=' + fixHead + "\n" + mutate(disposition, "if DIFF_FILES=", 'LIVE_SHA="$FIX_HEAD"\nif DIFF_FILES=');
    const afterFetch = mutate(disposition, "  CHANGED_FILES_JSON=", "  LIVE_SHA=" + fixHead + "\n  CHANGED_FILES_JSON=");
    paired("L6.1 head before diff", rescan(beforeFetch, cleanScan)[0] === "0/git-error",
      rescan(mutate(beforeFetch, checkHead, ":"), cleanScan)[0] === "1/clean");
    paired("L6.1 head after diff", rescan(afterFetch, cleanScan)[0] === "0/git-error",
      rescan(mutate(afterFetch, "fi\n" + checkHead, "fi"), cleanScan)[0] === "1/clean");
    for (const [detector, setup, from, to] of [
      ["honest-stuck", "BLOCKING_PER_CYCLE_JSON='[1,1]'", "len(counts) >= 3", "False"],
      ["fingerprint-stall", "CYCLE=2\n" + readScan + '\nCYCLE=3 APPROACH_CHECK_RAW="$RAW"', "recurrence >= threshold", "False"],
      ["zero-progress", "FILES_CHANGED_PER_CYCLE_JSON='[0]' CYCLE_FILE_COUNT=0", "== [0, 0]", "== [-1, -1]"],
    ]) {
      const run = (step: string) => assess(approachRaw, loop(setup, step));
      paired(detector, run(readScan).startsWith(detector + "/"), run(mutate(readScan, from, to)).startsWith("sound/"));
    }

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
    const l3 = shellBlock("### L3 — Call");
    const delta = { ...reader, defect_class: "cache", location: "AGENTS.md:3", description: "cache broken" };
    const freshDelta = { ...freshReader, ...delta };
    const replacement = { ...delta, defect_class: "writer", location: "AGENTS.md:4", description: "write failed" };
    const resume = (initialize: string, scope = "", step = l0) => [
      'SKIP_LOOP=false RE_REVIEW=true SURVIVING_ISSUES_JSON="$FRESH"', initialize, scope, step,
      'echo "$LANDED/$ACTIONABLE"', 'echo "$PENDING_ISSUES_JSON"', 'echo "$SURVIVING_ISSUES_JSON"',
    ].join("\n");
    const afterAbort = (rows: object[], scope = "", initialize = init, step = l0, finish = "") => {
      const [reason, sent, held, state, pending, surviving] = replay([
        init, helper, "UNRECONCILED_SCAN_JSON=[] UNRECONCILED_ALLOWLIST_JSON=[]", proof, faultTools, loop(CANONICAL_L1_FENCE, "RESEARCH_SOURCE=spec RESEARCH_DIRECTION=repair",
          research, l2, clear, faultAt(l3, "CYCLE_FILE_COUNT", false)),
        'echo "$EXIT_REASON"', 'echo "$DISPATCH_ISSUES_JSON"', 'echo "$PENDING_ISSUES_JSON"',
        finish, resume(initialize, scope, step),
      ].join("\n"), { N: "3", SURVIVING_ISSUES_JSON: JSON.stringify(blockers), FRESH: JSON.stringify(rows) }).split("\n");
      return [reason, JSON.parse(sent), JSON.parse(held), state, JSON.parse(pending), JSON.parse(surviving)];
    };
    const abortedDispatch = ["tool-unavailable", [reader], [timer]];
    const dropDispatch = mutate(init, '"${DISPATCH_ISSUES_JSON-[]}"', '"[]"');
    paired("delta after L3 abort retains both partitions",
      isDeepStrictEqual(afterAbort([delta]), [...abortedDispatch, "0/false", [freshDelta, timer, reader], [freshDelta, timer, reader]]),
      isDeepStrictEqual(afterAbort([delta], "", dropDispatch), [...abortedDispatch, "0/false", [freshDelta, timer], [freshDelta, timer]]));
    for (const rows of [[], [replacement]]) {
      const fresh = rows.map(row => ({ ...freshReader, ...row }));
      paired("full review after L3 abort clears both partitions with " + rows.length + " blockers",
        isDeepStrictEqual(afterAbort(rows, reviewed), [...abortedDispatch, fresh.length ? "0/true" : "1/false", fresh, fresh]),
        isDeepStrictEqual(afterAbort(rows, reviewed, init, mutate(l0, "L0_CLEAR_PENDING=true", "L0_CLEAR_PENDING=false")),
          [...abortedDispatch, "0/false", [...fresh, timer, reader], [...fresh, timer, reader]]));
    }
    for (const mode of modes) {
      for (const raw of ["", "[", "{}", "[null]", '[{"n":NaN}]', '[{"n":Infinity}]']) {
        const rejected = (initialize: string) => replay([mode, initialize,
          'echo "$EXIT_REASON/$SKIP_LOOP/$PENDING_ISSUES_JSON/$DISPATCH_ISSUES_JSON/end"',
        ].join("\n"), { PENDING_ISSUES_JSON: resolvedTimer, DISPATCH_ISSUES_JSON: raw });
        paired("reject inherited dispatch " + raw + mode,
          rejected(init) === "tool-unavailable/true/" + resolvedTimer + "/" + raw + "/end",
          rejected(dropDispatch).startsWith("/false/"));
      }
    }
    const deltaState = (...rows: object[]) => ["0/false", [freshDelta, ...rows], [freshDelta, ...rows]];
    const continued = (body: string, patch: Record<string, string> = {}) => {
      const [exit, state, pending, surviving] = replay([init, helper, faultTools, body,
        'echo "exit/$EXIT_REASON"', resume(init),
      ].join("\n"), { PATTERN_SCAN_RAW: issue, FRESH: JSON.stringify([delta]), RAW: approachRaw, ...patch }).split("\n");
      return [exit, state, JSON.parse(pending), JSON.parse(surviving)];
    };
    for (const mode of ["FIXER_ENABLED=false", "RE_REVIEW=true"]) {
      const direct = (step: string) => continued([mode, reviewed, step, 'test "$SKIP_LOOP" = true'].join("\n"),
        { SURVIVING_ISSUES_JSON: blocker });
      paired(mode + " carries L0 blockers without cleanup",
        isDeepStrictEqual(direct(l0), ["exit/", ...deltaState(freshReader)]),
        isDeepStrictEqual(direct(keepPending(l0)), ["exit/", ...deltaState()]));
    }
    for (const [name, setup, step, reason] of [
      ...["RESULT", "NEXT_IPC", "NEXT_BPC", "STALL_RESULT"].map(key =>
        [key, "", faultAt(readScan, key, false), "tool-unavailable"]),
      ["detector", "BLOCKING_PER_CYCLE_JSON='[1,1]'", readScan, "honest-stuck"],
      ["invalid assessment", "APPROACH_CHECK_RAW=bad", readScan, "tool-unavailable"],
      ["NEXT_ACTIONABLE", "", readScan + "\n" + faultAt(progress, "NEXT_ACTIONABLE", false), "tool-unavailable"],
      ["PY_CHECKPOINT", "CHECKPOINTS_JSON='{}'", [readScan, progress, log].join("\n"), "tool-unavailable"],
    ]) {
      const afterStop = (scanStep: string) => continued([
        'CYCLE=3 CYCLE_FILE_COUNT=1 APPROACH_CHECK_RAW="$RAW"', setup, verified, loop(scanStep, "exit 1"),
      ].join("\n"));
      paired(name + " retains rescanned blocker across delta",
        isDeepStrictEqual(afterStop(step), ["exit/" + reason, ...deltaState(freshReader)]),
        isDeepStrictEqual(afterStop(keepPending(step)), ["exit/" + reason, ...deltaState()]));
    }
    const files = (step: string, csv: string, mode = "set -euo pipefail") => replay([
      mode, init, mockPush, faultTools, 'CYCLE=3 LOOP_CYCLES=2',
      'gh() { command git -C "$WORKTREE_PATH" rev-parse HEAD; }',
      loop(step, 'echo "L4/$CYCLE_FILE_COUNT"', l4, push, count, 'echo "L6/$NEXT_FILES_CHANGED/$FILES_CHANGED_PER_CYCLE_JSON"'),
      'echo "$EXIT_REASON/$CYCLE/$LOOP_CYCLES"',
    ].join("\n"), { FILES_WRITTEN_CSV: csv, WORKTREE_CREATED: "true", WORKTREE_PATH: repo, BEFORE_FIX: base, FAIL: "" });
    for (const [csv, expected] of [["(none)", 0], ["", 0], [" (none) , ", 0], ["a.ts, (none), b.ts", 2]] as const) {
      const badCount = mutate(l3, 'if p and p != "(none)"', '');
      paired("L3 files " + csv, files(l3, csv) === "L4/" + expected + "\nL6/[0]/[]\n/3/2",
        files(badCount, csv).startsWith("L4/" + csv.split(",").length + "\n"));
    }
    for (const mode of modes) {
      paired("L3 failure " + mode, files(faultAt(l3, "CYCLE_FILE_COUNT", false), "", mode) === "tool-unavailable/2/2",
        files(faultAt(l3, "CYCLE_FILE_COUNT", true), "", mode) === "L4/0\nL6/[0]/[]\n/3/2");
    }
    const attempt = (step = push, patch = {}, before = base, stage = l4) => replay([init, mockPush,
      'gh() { test "$5" = headRefOid && command git -C "$WORKTREE_PATH" rev-parse "${LIVE_REF-HEAD}"; }',
      "CYCLE_FILE_COUNT=1 CYCLE=1", loop(stage, step, "echo scan"), 'echo "$CYCLE_FILE_COUNT/$EXIT_REASON"'].join("\n"),
      { WORKTREE_CREATED: "true", WORKTREE_PATH: repo, BEFORE_FIX: before, FAIL: "", ...patch });
    paired("same tree", attempt() === "scan\n0/", attempt(mutate(push, "CYCLE_FILE_COUNT=0", ":")) === "scan\n1/");
    paired("diff unavailable", attempt(push, {}, "missing") === "1/git-error",
      attempt(mutate(push, 'else\n  abort_cycle "git-error"; break', "else\n  :"), {}, "missing") === "scan\n1/");
    writeFileSync(join(repo, "file"), "changed\n");
    if (!attempt().endsWith("scan\n1/") || git("show", "HEAD:file") !== "changed") problems.push("L4 failed to commit text");
    unlinkSync(join(repo, "file"));
    writeFileSync(join(repo, "source.ts"), "export const n = 2;\n");
    const skipped = mutate(l4, "paths = list(text_paths())", "paths = []");
    paired("unstaged tracked changes block push", attempt(push, {}, base, skipped) === "1/git-error",
      attempt(push, {}, base, mutate(skipped, 'git -C "$WORKTREE_PATH" diff --quiet', "true")) === "scan\n1/");
    const omitDeletion = mutate(l4, "yield path", 'if added != b"0": yield path');
    const incomplete = attempt(push, {}, base, omitDeletion);
    paired("stage text deletions", attempt().endsWith("scan\n1/") && git("ls-tree", "--name-only", "HEAD") === "source.ts" &&
      git("show", "HEAD:source.ts") === "export const n = 2;", incomplete === "1/git-error");
    const beforeRename = git("rev-parse", "HEAD");
    renameSync(join(repo, "source.ts"), join(repo, "renamed.ts"));
    const heldRename = attempt() === "1/git-error" && git("rev-parse", "HEAD") === beforeRename;
    git("add", "renamed.ts");
    if (!attempt().endsWith("scan\n1/") || git("ls-tree", "--name-only", "HEAD") !== "renamed.ts") {
      problems.push("L4 failed to commit the complete rename");
    }
    renameSync(join(repo, "renamed.ts"), join(repo, "source.ts"));
    paired("unstaged rename", heldRename,
      attempt(push, {}, base, mutate(l4, "if subprocess.check_output(", "if False and subprocess.check_output(")).endsWith("scan\n1/") &&
      git("ls-tree", "--name-only", "HEAD") === "");
    git("add", "source.ts");
    git("commit", "-qm", "restore fixture");
    git("mv", "source.ts", "moved.ts");
    writeFileSync(join(repo, "moved.ts"), "export const n = 3;\n");
    const readdDeleted = mutate(l4, "paths = list(text_paths())", 'paths = list(text_paths("HEAD"))');
    const failedRename = attempt(push, {}, base, readdDeleted);
    paired("staged rename with edits", attempt().endsWith("scan\n1/") && git("show", "HEAD:moved.ts") === "export const n = 3;",
      failedRename === "1/git-error");
    paired("push failed", attempt(push, { FAIL: "push" }) === "1/push-failed",
      attempt(mutate(push, 'git -C "$WORKTREE_PATH" push origin HEAD', "true"), { FAIL: "push" }) === "scan\n1/");
    paired("live PR head", attempt(push, { LIVE_REF: base }) === "1/git-error",
      attempt(mutate(push, 'verify_heads "$FIX_HEAD"', "true"), { LIVE_REF: base }) === "scan\n1/");
    const beforeInternal = git("rev-parse", "HEAD");
    writeFileSync(join(repo, "moved.ts"), "export const n = 4;\n");
    git("commit", "-qm", "internal repair", "--", "moved.ts");
    const internal = (step: string) => attempt("shopt -s nocasematch\n" + step, { FAIL: "push" }, beforeInternal);
    paired("unmarked repair cannot push", internal(push) === "1/git-error",
      internal(mutate(push, "grep -Fx --", ":")) === "1/push-failed");
    git("commit", "-q", "--allow-empty", "-m", replaceExact(headline(1), "fix(", "Fix("));
    paired("case-sensitive repair headline", internal(push) === "1/git-error",
      internal(mutate(push, "grep -Fx --", "grep -iFx --")) === "1/push-failed");
    git("commit", "-q", "--allow-empty", "-m", headline(1) + "0");
    paired("whole repair headline", internal(push) === "1/git-error",
      internal(mutate(push, "grep -Fx --", "grep -F --")) === "1/push-failed");
    writeFileSync(join(repo, "moved.ts"), "export const n = 5;\n");
    git("commit", "-qm", headline(1), "--", "moved.ts");
    paired("marked repair reaches scan", attempt(push, {}, beforeInternal) === "scan\n1/",
      attempt(mutate(push, "cycle $CYCLE —", "cycle 2 —"), {}, beforeInternal) === "1/git-error");

    // Retry in the same shell so initialization sees any speculative cycle left by the abort.
    const validResearch = "RESEARCH_SOURCE=spec RESEARCH_DIRECTION=repair";
    const retryAfter = (name: string, reason: string, ...steps: string[]) => {
      const first = steps.join("\n");
      const retry = (initialize: string, retryInit = init) => replay([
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
      const interrupted = retry(noRollback);
      paired("rollback after " + name, retry(init) === reason + " 2/2\nrecovered 2\nplan for cycle 3",
        interrupted === reason + " 3/2\nrecovered 2\nplan for cycle 3");
      paired("completed count after " + name, interrupted === reason + " 3/2\nrecovered 2\nplan for cycle 3",
        retry(noRollback, speculative) === reason + " 3/2\nrecovered 3\ncycle-cap");
    };
    retryAfter("missing research", "tool-unavailable", research);
    retryAfter("head drift", "git-error", validResearch, "LIVE_SHA=" + fixHead, research);
    retryAfter("plan failure", "tool-unavailable", 'RESEARCH_SOURCE="$BAD_SEP" RESEARCH_DIRECTION=repair', research, l2);
    writeFileSync(join(repo, "untracked"), "pending\n");
    retryAfter("staging failure", "git-error", validResearch, research, l2, l4);
    unlinkSync(join(repo, "untracked"));
    retryAfter("unmarked commit", "git-error", validResearch, research, l2, l4, push);
    git("commit", "-q", "--allow-empty", "-m", headline(3));
    retryAfter("push failure", "push-failed", validResearch, research, l2, l4, push);

    if (replay([init, loop(scan), 'echo "$EXIT_REASON"'].join("\n"),
      { LIVE_SHA: fixHead, PATTERN_SCAN_RAW: "NO ISSUES FOUND" }) !== "git-error") problems.push("head changed during scan");

    const status = join(root, "operations/logs/cycle-status.yaml");
    mkdirSync(dirname(status), { recursive: true });
    const readStatus = () => JSON.parse(execFileSync("python3", ["-c",
      "import json,sys,yaml; print(json.dumps(yaml.safe_load(open(sys.argv[1]))))", status], { encoding: "utf8" }));
    const rejected = (step: string) => {
      writeFileSync(status, "null");
      const output = replay(["exec 2>&1", init, proof, "CHECKPOINTS_JSON='[{\"cycle\":\"2\"}]'", 'DIAGNOSIS_REASON="$BAD_SEP"',
        loop(step), post].join("\n"), { N: "3" });
      if (step === log && output.includes("warn:")) problems.push(output);
      return readStatus();
    };
    const prior = rejected(log);
    paired("rejected checkpoint retains audit history",
      prior?.exit_reason === "tool-unavailable" && isDeepStrictEqual(prior.checkpoints, [{ cycle: "2" }]),
      rejected(mutate(log, "NEXT_CHECKPOINTS=$(", "CHECKPOINTS_JSON=$(")) === null);
    writeFileSync(status, "invalid: [");
    const checkpoint = (step = log, patch = "", n = 3, progressStep = progress) => replay([init, helper, proof,
      "DISPOSITION='{\"actionable\":true}'", patch, loop(progressStep, step), 'echo "${EXIT_REASON:-$CHECKPOINTS_JSON}"'].join("\n"), { N: String(n) });
    paired("checkpoint controls", checkpoint(log, 'DIAGNOSIS_REASON="$BAD_SEP"') === "tool-unavailable",
      JSON.parse(checkpoint(mutate(log, "if re.search(", "if False and re.search("), 'DIAGNOSIS_REASON="$BAD_SEP"'))[0].diagnosis_reason === "a\u2028b");
    paired("empty diff proof", JSON.parse(checkpoint(log, "CYCLE_FILE_COUNT=0"))[0].progress_evidence === null,
      JSON.parse(checkpoint(log, "CYCLE_FILE_COUNT=0", 3, mutate(progress, "unset PROGRESS_EVIDENCE", ":")))[0].progress_evidence === "improved");
    for (const n of [1, 2]) {
      const value = "RESEARCH_DIRECTION=$'a\\nb' PROGRESS_EVIDENCE=$'a\\nb'";
      paired("multiline checkpoint " + n, JSON.parse(checkpoint(log, value, n))[0].progress_evidence === "a\nb",
        checkpoint(mutate(log, "< 3", "< 1"), value, n) === "tool-unavailable");
    }
    const dispatch = (completed: number, patch: string, planStep = l2) => replay([init, proof,
      loop(CANONICAL_L1_FENCE, "RESEARCH_SOURCE=spec RESEARCH_DIRECTION=repair", patch, research, planStep),
      'echo "${EXIT_REASON:-$FIXER_PLAN_TEXT}"'].join("\n"), { N: String(completed), SURVIVING_ISSUES_JSON: findings });
    const instruction = "If you commit internally, use exact commit headline: " + headline(1);
    paired("L2 internal headline", dispatch(0, "").split("\n")[1] === instruction,
      dispatch(0, "", mutate(l2, "automated fixer cycle", "fixer cycle")).split("\n")[1] !== instruction);
    // Isolate both L2 checks so an earlier refusal cannot hide a broken renderer.
    const threshold = 'if int(env["CYCLE"]) > 3:\n        field(env[key])';
    const early = mutate(l2, threshold, replaceExact(threshold, "> 3", ">= 3"));
    const late = mutate(l2, threshold, replaceExact(threshold, "> 3", "> 4"));
    const rendererOnly = (step: string) => mutate(step, "joint_review_allows_repair", "true");
    for (const key of ["RESEARCH_SOURCE", "RESEARCH_DIRECTION"]) {
      const multiline = key + "=$'a\\nb'";
      const indented = "  " + key + ": a\n  " + key + ": b";
      paired("dispatch 3 " + key, dispatch(2, multiline).includes(indented), dispatch(2, multiline, early) === "tool-unavailable");
      const unchecked = dispatch(3, multiline, rendererOnly(late));
      paired("dispatch 4 validator " + key, dispatch(3, multiline, late) === "tool-unavailable", unchecked.includes(indented));
      paired("dispatch 4 renderer " + key, dispatch(3, multiline, rendererOnly(l2)) === "tool-unavailable", unchecked.includes(indented));
      paired("checkpoint 3 " + key, JSON.parse(checkpoint(log, multiline))[0][key.toLowerCase()] === "a\nb",
        checkpoint(mutate(log, "<= 3", "< 3"), multiline) === "tool-unavailable");
      const recorded = [multiline, loop(log), 'test -z "$EXIT_REASON" && test "$CHECKPOINTS_JSON" != "[]" || exit 1'].join("\n");
      paired("dispatch 4 prior " + key, gate(3, recorded) === "escalate",
        gate(3, recorded, CANONICAL_L1_FENCE, mutate(CANONICAL_JOINT_VALIDATOR, "e." + key + ", ", "")) === "continue");
    }
    const multilineProgress = "PROGRESS_EVIDENCE=$'a\\nb'";
    paired("checkpoint 3 progress", checkpoint(log, multilineProgress) === "tool-unavailable",
      JSON.parse(checkpoint(mutate(log, "< 3", "<= 3"), multilineProgress))[0].progress_evidence === "a\nb");
    // A complete L6 → L7 → L1 → L2 transition shares one shell. No summary is read or written mid-loop.
    const transition = [init, helper, proof, verified, 'APPROACH_CHECK_RAW="$RAW"', "unset \"${REVIEW_FIELDS[@]}\"",
      "DIAGNOSIS_ACTION=change-direction DIAGNOSIS_TARGET=reader DIAGNOSIS_STOPPING_INVARIANT=matrix",
      loop(readScan, progress, log, CANONICAL_L1_FENCE, "RESEARCH_SOURCE=next RESEARCH_DIRECTION=plan", research, l2, clear),
      'printf "%s" "${EXIT_REASON:-$FIXER_PLAN_TEXT}"'].join("\n");
    const inputs = { N: "3", RAW: replaceExact(approachRaw, "sound", "whack-a-mole-reframe"), PATTERN_SCAN_RAW: issue + "\n" + other,
      REVIEWED_HEAD: fixHead, WORKTREE_CREATED: "true" };
    const nextRepair = (fn: string) => replay([init, fn, proof, verified, 'APPROACH_CHECK_RAW="$RAW" ACTIONABLE=false',
      'unset "${REVIEW_FIELDS[@]}"', loop(readScan, progress, log,
        'echo "$ACTIONABLE/$PENDING_ISSUES_JSON"', CANONICAL_L1_FENCE,
        "RESEARCH_SOURCE=next RESEARCH_DIRECTION=plan", research, l2,
        'echo "$CYCLE"', 'echo "$DISPATCH_ISSUES_JSON"'),
    ].join("\n"), { N: "3", RAW: approachRaw, PATTERN_SCAN_RAW: issue, PENDING_ISSUES_JSON: resolvedTimer }).split("\n");
    const [afterReview, cycle, repair] = nextRepair(helper);
    paired("verified L6.1 and L7 authorize only the fresh blocker at L1",
      afterReview === "true/" + recoveredJson(JSON.stringify([freshReader])) && cycle === "4" && isDeepStrictEqual(JSON.parse(repair), [freshReader]),
      isDeepStrictEqual(nextRepair(oldGuard), ["false/" + recoveredJson(JSON.stringify([freshReader, timer]))]));
    const previousFingerprint = createHash("sha256").update(reader.location + ":" + reader.severity).digest("hex");
    const cycleFive = (scope: string, step: string) => replay([
      init, helper, proof, 'LOOP_CYCLES=3 APPROACH_CHECK_RAW="$RAW" DISPATCH_ISSUES_JSON="$SENT"',
      'PREV_FINGERPRINTS_JSON="$FINGERPRINTS"', 'unset "${REVIEW_FIELDS[@]}"', scope,
      loop(step, progress, log, 'echo "$ACTIONABLE/$STALL_RECURRENCE"', CANONICAL_L1_FENCE,
        "RESEARCH_SOURCE=next RESEARCH_DIRECTION=plan", research, l2, 'echo "dispatch/$CYCLE"'),
      'echo "$CYCLE/$EXIT_REASON"',
    ].join("\n"), { N: "4", RAW: replaceExact(approachRaw, "CYCLE: 3", "CYCLE: 4"),
      FIX_HEAD: fixHead, HEAD_SHA: fixHead, SENT: JSON.stringify([reader]),
      FINGERPRINTS: JSON.stringify([previousFingerprint]), PATTERN_SCAN_RAW: replaceExact(issue, "AGENTS.md:1", "AGENTS.md:51") });
    const omitCoverage = mutate(readScan, '"$FULL_DIFF_VERIFIED" "$FULL_DIFF_VERIFIED"', '"$FULL_DIFF_VERIFIED"');
    const authorized = "true/0.0\ndispatch/5\n5/";
    for (const [name, scope] of [...invalidProofs, ["unverified", ""]]) {
      paired(name + " scan with all blockers matched cannot dispatch cycle 5",
        cycleFive(scope, readScan) === "false/0.0\n4/no-loop-budget",
        cycleFive(scope, omitCoverage) === authorized);
      paired(name + " scan without prior blockers cannot authorize repair",
        dispatchScan(readScan, scope, issue, [], "[]").actionable === false,
        dispatchScan(omitCoverage, scope, issue, [], "[]").actionable === true);
    }
    paired("verified scan authorizes cycle 5", cycleFive(verified, readScan) === authorized,
      cycleFive(verified, unverified) === "false/0.0\n4/no-loop-budget");
    const drift = (step: string) => replay(mutate(transition, research,
      'HEAD_SHA="$NEXT" LIVE_SHA="$NEXT"\n' + step), { ...inputs, NEXT: fixHead });
    paired("both heads moved after scan", drift(research) === "git-error",
      drift(mutate(research, "BEFORE_FIX=$REVIEWED_HEAD", "BEFORE_FIX=$HEAD_SHA")).includes("DIAGNOSIS_TARGET: reader"));
    const rendered = replay(transition, inputs);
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
    const piPlan = replay(transition, { ...inputs, PATTERN_SCAN_RAW: inputs.PATTERN_SCAN_RAW + "\n" +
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
    const audit = (summary: string) => {
      writeFileSync(status, "invalid: [");
      const output = replay(["exec 2>&1", transition, "EXIT_REASON=push-failed WORKTREE_CREATED=false", cleanup, summary].join("\n"), inputs);
      if (output.includes("warn:")) problems.push(output);
      return readStatus();
    };
    const saved = audit(post);
    paired("write-only summary", saved.cycles === 3 && saved.risk_class === "low" && saved.cycle_cap === 0 &&
      saved.checkpoints[0].approach_check === "whack-a-mole-reframe" && saved.checkpoints[0].diagnosis_target === "reader" &&
      saved.checkpoints[0].progress_evidence === "improved" && saved.blocking_per_cycle[0] === 2 && saved.issues_per_cycle[0] === 2 &&
      !saved.landed && saved.exit_reason === "push-failed",
      audit(mutate(post, "json.loads(os.environ['CHECKPOINTS_JSON'])", "[]")).checkpoints.length === 0);
    const jsonl = readFileSync(join(dirname(status), "code-review-fix-loop.jsonl"), "utf8").trim().split("\n");
    if (JSON.parse(jsonl[0]).fix_loop_cycles !== 3 || jsonl.length !== 2) problems.push("post-loop JSONL did not append");
    const finish = (step: string, setup: string, raw = dispatched) => replay([
      "set -euo pipefail", init, helper, setup, step,
      'echo "$PENDING_ISSUES_JSON"', 'echo "$DISPATCH_ISSUES_JSON"', 'echo "$LANDED/end"',
    ].join("\n"), { SENT: raw, HELD: resolvedTimer, CURRENT: JSON.stringify([secondReader, delta]),
      SURVIVING_ISSUES_JSON: blocker }).split("\n");
    const union = 'UNRECONCILED_SCAN_JSON=[] UNRECONCILED_ALLOWLIST_JSON=[] PENDING_ISSUES_JSON="$HELD" DISPATCH_ISSUES_JSON="$SENT" BLOCKING_ISSUES_JSON="$CURRENT"';
    const handoffRows = (step: string, setup = union) => {
      const [pending, sent, state] = finish(step, setup);
      return [JSON.parse(pending), JSON.parse(sent), state];
    };
    const resurrect = mutate(cleanup, " <<'PY_HANDOFF'", ' "${BLOCKING_ISSUES_JSON-[]}" <<\'PY_HANDOFF\'');
    paired("unlanded cleanup ignores stale blocking rows",
      isDeepStrictEqual(handoffRows(cleanup), [[timer, reader, secondReader], [], "0/end"]),
      isDeepStrictEqual(handoffRows(resurrect), [[timer, reader, secondReader, delta], [], "0/end"]));
    const skipHandoff = mutate(cleanup, '[ "${LANDED:-0}" != 1 ]', "false");
    const historyFailure = mutate(init, "if ! read_fixer_history; then", "read_fixer_history() { return 1; }\n  if ! read_fixer_history; then");
    const beforeL0 = (finish: string, initialize = historyFailure, patch: Record<string, string> = {},
      scope = "", retryStep = l0) => {
      const snapshot = 'echo "$EXIT_REASON/$LANDED"; echo "$PENDING_ISSUES_JSON"; echo "$FOLLOW_UPS_JSON"';
      const [failure, held, saved, retry, pending, deferred] = replay([
        initialize, helper, l0, finish, 'test -z "${UNRECONCILED_SCAN_JSON+x}${UNRECONCILED_ALLOWLIST_JSON+x}${prior_valid+x}${recovered+x}${rec_blocking+x}${rec_follow_ups+x}"',
        snapshot, 'SKIP_LOOP=false RE_REVIEW=true SURVIVING_ISSUES_JSON="[]" LIVE_SHA="$HEAD_SHA"', init, scope, retryStep, snapshot,
      ].join("\n"), { SURVIVING_ISSUES_JSON: blocker, ...patch }).split("\n");
      return [failure, JSON.parse(held), JSON.parse(saved), retry, JSON.parse(pending), JSON.parse(deferred)];
    };
    const pendingRetry = (rows: object[]) => ["git-error/0", rows, [], "/0", rows, []];
    const retainedP1 = pendingRetry([freshReader]);
    const lost = ["git-error/0", [], [], "tool-unavailable/0", [], []];
    const omitIncoming = mutate(cleanup, 'if recovered=$(', 'if false && recovered=$(');
    paired("history failure retains P1 across same-head empty delta",
      isDeepStrictEqual(beforeL0(cleanup), retainedP1), isDeepStrictEqual(beforeL0(omitIncoming), lost));
    const retryExisting = (finish: string) => replay([
      historyFailure, helper, l0, finish, "SKIP_LOOP=false", init, l0,
      'echo "$ACTIONABLE"', 'echo "$PENDING_ISSUES_JSON"',
    ].join("\n"), { SURVIVING_ISSUES_JSON: blocker, PENDING_ISSUES_JSON: JSON.stringify([freshReader]) })
      .split("\n").map(line => JSON.parse(line));
    paired("pre-L0 recovery deduplicates a previously dispositioned P1",
      isDeepStrictEqual(retryExisting(cleanup), [true, [freshReader]]),
      isDeepStrictEqual(retryExisting(mutate(cleanup, 'PENDING_ISSUES_JSON="$rec_blocking"',
        'PENDING_ISSUES_JSON="${rec_blocking%?},${SURVIVING_ISSUES_JSON#?}"')),
        [false, [freshReader, reader]]));
    const movedHead = { LIVE_SHA: fixHead };
    paired("failed L0 head verification retains P1",
      isDeepStrictEqual(beforeL0(cleanup, init, movedHead), retainedP1),
      isDeepStrictEqual(beforeL0(omitIncoming, init, movedHead), lost));
    const inherited = { UNRECONCILED_SCAN_JSON: "[]", UNRECONCILED_ALLOWLIST_JSON: '["other.ts"]' };
    paired("inherited reconciliation cannot suppress P1",
      isDeepStrictEqual(beforeL0(cleanup, historyFailure, inherited), retainedP1),
      isDeepStrictEqual(beforeL0(cleanup, mutate(historyFailure, 'UNRECONCILED_SCAN_JSON="${SURVIVING_ISSUES_JSON-[]}"', ":"), inherited), lost));

    const capped = (rows: object[]) => ["git-error/0", [], rows, "proportional-capped/1", [], rows];
    const emptyRetry = ["git-error/0", [], [], "clean/1", [], []];
    const dropFollowUps = mutate(cleanup, 'FOLLOW_UPS_JSON="$rec_follow_ups"', ":");
    const codeAnnotation = { ...reader, origin: "annotation", file: "extensions/loop-enforcer/termination.ts" };
    const follow = (row: object, reason: string) => ({ ...row, disposition: "follow_up", disposition_reason: reason });
    const savedAnnotation = follow(codeAnnotation, "internal annotation - P3 by category; resolve by DELETION");
    for (const [name, initialize, patch] of [["history", historyFailure, {}], ["head", init, movedHead]] as const) {
      const scan = { ...patch, SURVIVING_ISSUES_JSON: JSON.stringify([codeAnnotation]) };
      paired(name + " failure preserves internal annotation through full retry",
        isDeepStrictEqual(beforeL0(cleanup, initialize, scan, reviewed), capped([savedAnnotation])),
        isDeepStrictEqual(beforeL0(dropFollowUps, initialize, scan, reviewed), emptyRetry));
    }
    paired("inherited scope cannot demote P1",
      isDeepStrictEqual(beforeL0(cleanup, historyFailure, inherited), retainedP1),
      isDeepStrictEqual(beforeL0(cleanup, mutate(historyFailure, 'UNRECONCILED_ALLOWLIST_JSON="${ALLOWLIST_JSON-[]}"', ":"), inherited),
        ["git-error/0", [], [follow(reader, "not attributable to this change - file an issue")], "tool-unavailable/0", [],
          [follow(reader, "not attributable to this change - file an issue")]]));
    const doc = { ...freshReader, origin: "annotation" };
    const docScan = { SURVIVING_ISSUES_JSON: JSON.stringify([{ ...reader, origin: "annotation" }]) };
    paired("executable annotation remains pending",
      isDeepStrictEqual(beforeL0(cleanup, historyFailure, docScan), pendingRetry([doc])),
      isDeepStrictEqual(beforeL0(omitIncoming, historyFailure, docScan), lost));

    const suggestion = { ...reader, severity: "P3" };
    const none = { ...reader, outcome: "none" };
    const savedP3 = follow(suggestion, "P3 - recorded, never blocking");
    const savedNone = follow(none, "outcome: none - a suggestion, recorded");
    const suggestions = { SURVIVING_ISSUES_JSON: JSON.stringify([suggestion, none]) };
    const bothSaved = [savedP3, savedNone];
    const fullRetry = (finish: string, patch = {}, retry = l0) =>
      beforeL0(finish, historyFailure, { ...suggestions, ...patch }, reviewed, retry);
    paired("P3 and outcome none survive history failure",
      isDeepStrictEqual(fullRetry(cleanup), capped(bothSaved)), isDeepStrictEqual(fullRetry(dropFollowUps), emptyRetry));
    paired("empty full retry honors recovered follow-ups",
      isDeepStrictEqual(fullRetry(cleanup), capped(bothSaved)),
      isDeepStrictEqual(fullRetry(cleanup, {}, mutate(l0, '"${FOLLOW_UPS_JSON-[]}"', '"[]"')),
        ["git-error/0", [], bothSaved, "clean/1", [], []]));
    const priorFollowUps = { FOLLOW_UPS_JSON: JSON.stringify([savedP3, savedAnnotation, savedNone]) };
    const combined = capped([...bothSaved, savedAnnotation]);
    paired("preserve prior follow-ups",
      isDeepStrictEqual(fullRetry(cleanup, priorFollowUps), combined),
      isDeepStrictEqual(fullRetry(mutate(cleanup, '"${FOLLOW_UPS_JSON-[]}" false false', '"[]" false false'), priorFollowUps), capped(bothSaved)));
    const repeated = { ...priorFollowUps, SURVIVING_ISSUES_JSON: JSON.stringify([suggestion, none, suggestion, none]) };
    paired("deduplicate fresh and overlapping follow-ups before retry",
      isDeepStrictEqual(fullRetry(cleanup, repeated), combined),
      isDeepStrictEqual(fullRetry(mutate(cleanup, "if row not in unique:", "if True:"), repeated),
        ["git-error/0", [], [...bothSaved, ...bothSaved, savedAnnotation], "proportional-capped/1", [], [...bothSaved, savedAnnotation]]));
    for (const [name, row, reason] of [
      ["null severity", { ...none, severity: null }, savedNone.disposition_reason],
      ["process suggestion", { ...none, origin: "process", file: null }, "about the change own process prose - resolve by DELETION"],
      ["process", { ...reader, origin: "process" }, "about the change own process prose - resolve by DELETION"],
      ["pre-existing", { ...reader, origin: "pre-existing" }, "pre-existing code the change does not touch - file an issue"],
      ["out of diff", { ...reader, file: "outside.ts" }, "not attributable to this change - file an issue"],
    ] as const) {
      const scan = { SURVIVING_ISSUES_JSON: JSON.stringify([row]) };
      paired("pre-L0 routes " + name, isDeepStrictEqual(fullRetry(cleanup, scan), capped([follow(row, reason)])),
        isDeepStrictEqual(fullRetry(dropFollowUps, scan), emptyRetry));
    }
    for (const [name, row, reason, allow] of [
      ["malformed P3", { ...suggestion, file: null }, "blank, null, or dot/slash-only diff path (malformed - treated as blocking)", env.ALLOWLIST_JSON],
      ["empty allowlist", suggestion, "the changed-file set is UNAVAILABLE - attribution cannot be checked (fail closed)", "[]"],
      ["non-object", 123, "non-object finding (malformed - treated as blocking)", env.ALLOWLIST_JSON],
    ] as const) {
      const scan = { SURVIVING_ISSUES_JSON: JSON.stringify([row]), ALLOWLIST_JSON: allow };
      const finding = typeof row === "number" ? { malformed_value: row } : row;
      paired(name + " remains pending",
        isDeepStrictEqual(beforeL0(cleanup, historyFailure, scan), pendingRetry([{ ...finding, disposition: "blocking", disposition_reason: reason }])),
        isDeepStrictEqual(beforeL0(omitIncoming, historyFailure, scan), lost));
    }
    for (const raw of ["", "{}", "[", "[null]"]) {
      const invalidHistory = (finish: string) => replay([
        init, helper, l0, finish, 'echo "$PENDING_ISSUES_JSON"', 'echo "saved/$FOLLOW_UPS_JSON"',
        'SKIP_LOOP=false RE_REVIEW=true SURVIVING_ISSUES_JSON="[]"', init, reviewed, l0, 'echo "$EXIT_REASON/$LANDED"',
      ].join("\n"), { SURVIVING_ISSUES_JSON: blocker, FOLLOW_UPS_JSON: raw }).split("\n");
      const [pending, saved, retry] = invalidHistory(cleanup);
      paired("invalid follow-up history keeps P1 and blocks retry " + raw,
        isDeepStrictEqual(JSON.parse(pending), [freshReader]) && saved === "saved/" + raw && retry === "tool-unavailable/0",
        invalidHistory(mutate(cleanup, 'if [ "$prior_valid" = true ]', "if true"))[2] === "clean/1");
    }
    for (const raw of ["[", '{"a":1}', "[NaN]", "[Infinity]", "[".repeat(30000)]) {
      const corruptScan = { SURVIVING_ISSUES_JSON: raw, PENDING_ISSUES_JSON: resolvedTimer, DISPATCH_ISSUES_JSON: blocker };
      paired("corrupt scan still recovers both partitions " + raw.slice(0, 12),
        isDeepStrictEqual(beforeL0(cleanup, historyFailure, corruptScan), pendingRetry([timer, reader])),
        isDeepStrictEqual(beforeL0(skipHandoff, historyFailure, corruptScan)[1], [timer]));
    }
    for (const mode of ["FIXER_ENABLED=false", "RE_REVIEW=true"]) {
      const exit = (step: string) => [mode, reviewed, step, 'test "$SKIP_LOOP" = true'].join("\n");
      paired("cleanup retains L0 blocker after " + mode,
        isDeepStrictEqual(handoffRows(cleanup, exit(l0)), [[freshReader], [], "0/end"]),
        isDeepStrictEqual(handoffRows(cleanup, exit(keepPending(l0))), [[], [], "0/end"]));
    }
    const landedSetup = 'LANDED=1 UNRECONCILED_SCAN_JSON=[] UNRECONCILED_ALLOWLIST_JSON=[] DISPATCH_ISSUES_JSON="$SENT"';
    paired("landed cleanup ignores stale rows", isDeepStrictEqual(handoffRows(cleanup, landedSetup), [[], [reader, secondReader], "1/end"]),
      isDeepStrictEqual(handoffRows(mutate(cleanup, '[ "${LANDED:-0}" != 1 ]', "true"), landedSetup),
        [[reader, secondReader], [], "1/end"]));
    paired("cleanup recovers L3 abort before initialization",
      isDeepStrictEqual(afterAbort([delta], "", dropDispatch, l0, cleanup), [...abortedDispatch, ...deltaState(timer, reader)]),
      isDeepStrictEqual(afterAbort([delta], "", dropDispatch, l0, skipHandoff), [...abortedDispatch, ...deltaState(timer)]));
    const oldDispatch = { ...reader, file: "old.ts", location: "old.ts:10" };
    const newFinding = { ...reader, file: "new.ts", location: "new.ts:15" };
    const unverifiedNew = { ...newFinding, disposition: "blocking",
      disposition_reason: "the changed-file set is UNAVAILABLE - attribution cannot be checked (fail closed)" };
    const verifiedNew = { ...freshReader, ...newFinding };
    const newIssue = mutateAll(mutate(issue, "AGENTS.md:1", "new.ts:15"), "AGENTS.md", "new.ts");
    const interruptedScan = (parse: string, reconcile: string, patch: Record<string, string> = {}) => {
      const [exit, held, sent, deferred] = replay([
        init, helper, l0, 'DISPATCH_ISSUES_JSON="$PENDING_ISSUES_JSON" PENDING_ISSUES_JSON="[]" CYCLE=1', faultTools,
        loop(parse, reconcile), cleanup, 'echo "$EXIT_REASON/$LANDED"', 'echo "$PENDING_ISSUES_JSON"',
        'echo "$DISPATCH_ISSUES_JSON"', 'echo "$FOLLOW_UPS_JSON"',
      ].join("\n"), { SURVIVING_ISSUES_JSON: JSON.stringify([oldDispatch]), ALLOWLIST_JSON: '["old.ts"]',
        PATTERN_SCAN_RAW: newIssue, PR_DIFF_FILES: "old.ts\nnew.ts", ...patch }).split("\n");
      return [exit, JSON.parse(held), JSON.parse(sent), JSON.parse(deferred)];
    };
    const heldOld = { ...freshReader, ...oldDispatch };
    const interrupted = ["git-error/0", [unverifiedNew, heldOld], [], []];
    const missingScan = mutate(scan, 'UNRECONCILED_SCAN_JSON="$CURRENT_ISSUES_JSON"', ":");
    for (const [name, reconcile, patch] of [
      ["failed diff", disposition, failedDiff], ["head before diff", beforeFetch, {}], ["head after diff", afterFetch, {}],
    ] as const) {
      paired("L6.1 " + name + " retains new.ts:15 and dispatched old.ts:10",
        isDeepStrictEqual(interruptedScan(scan, reconcile, patch), interrupted),
        isDeepStrictEqual(interruptedScan(missingScan, reconcile, patch), ["git-error/0", [heldOld], [], []]));
    }
    const staleScope = mutate(scan, "UNRECONCILED_ALLOWLIST_JSON='[]'", 'UNRECONCILED_ALLOWLIST_JSON="$ALLOWLIST_JSON"');
    paired("interrupted L6 never attributes new files against pre-fix scope",
      isDeepStrictEqual(interruptedScan(scan, disposition, failedDiff), interrupted),
      isDeepStrictEqual(interruptedScan(staleScope, disposition, failedDiff),
        ["git-error/0", [heldOld], [], [follow(newFinding, "not attributable to this change - file an issue")]]));
    for (const [name, failure] of [["prior", faultAt(disposition, "PRIOR_BLOCKERS_JSON", false)],
      ["classification", mutate(disposition, "DISPOSITION=$(disposition_json", "DISPOSITION=$(false")]]) {
      paired("L6.1 " + name + " failure uses verified changed files",
        isDeepStrictEqual(interruptedScan(scan, failure), ["tool-unavailable/0", [verifiedNew, heldOld], [], []]),
        isDeepStrictEqual(interruptedScan(scan, mutate(failure, 'UNRECONCILED_ALLOWLIST_JSON="$CHANGED_FILES_JSON"', ":")),
          ["tool-unavailable/0", [unverifiedNew, heldOld], [], []]));
    }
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
        const shift = (finish: string) => continued([step, 'BLOCKING_ISSUES_JSON="$OLD" SURVIVING_ISSUES_JSON="$OLD"', finish].join("\n"), patch);
        const published = (body: string) => replay([init, helper, body,
          'echo "$UNRECONCILED_SCAN_JSON/$UNRECONCILED_ALLOWLIST_JSON"'].join("\n"), patch);
        paired(stage + " clears the reconciled scan " + old.location, published(step) === "[]/[]",
          published(mutate(step, "UNRECONCILED_SCAN_JSON='[]'", ":")) !== "[]/[]");
        paired(stage + " excludes superseded surviving citation " + old.location,
          isDeepStrictEqual(shift(cleanup), ["exit/", "0/false", [moved], [moved]]),
          isDeepStrictEqual(shift('UNRECONCILED_SCAN_JSON="$SURVIVING_ISSUES_JSON" UNRECONCILED_ALLOWLIST_JSON="$ALLOWLIST_JSON"\n' + cleanup),
            ["exit/", "0/false", [old], [old]]));
        paired(stage + " keeps only " + moved.location + " across cleanup and delta",
          isDeepStrictEqual(shift(cleanup), ["exit/", "0/false", [moved], [moved]]),
          isDeepStrictEqual(shift(resurrect), ["exit/", "0/false", [moved, old], [moved, old]]));
      }
    }
    const ignoreMalformed = mutate(cleanup, '"${DISPATCH_ISSUES_JSON-[]}"', '"[]"');
    for (const raw of ["", "[", "{}", "[null]", '[{"n":NaN}]', '[{"n":Infinity}]']) {
      paired("malformed cleanup preserves inputs " + raw,
        isDeepStrictEqual(finish(cleanup, union, raw), [resolvedTimer, raw, "0/end"]),
        finish(ignoreMalformed, union, raw)[1] === "[]");
    }
    const fileAudit = (step: string, patch: Record<string, string> = {}, zero = false) => {
      writeFileSync(status, "null");
      replay([init, helper, verified, faultTools, 'CYCLE=3 CYCLE_FILE_COUNT=1 FILES_CHANGED_PER_CYCLE_JSON="[1,2]"',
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
      ["DISPOSITION", mutate(readScan, "DISPOSITION=$(disposition_json", "DISPOSITION=$(false"), {}, "tool-unavailable"],
      ["PY_SCAN", readScan, { PATTERN_SCAN_RAW: "invalid" }, "tool-unavailable"],
      ["gh pr diff", readScan, failedDiff, "git-error"],
    ] as const) {
      paired(name + " failure preserves audited file counts",
        isDeepStrictEqual(fileAudit(step, patch), [reason, 2, [1, 2]]),
        isDeepStrictEqual(fileAudit(eager(step), patch), [reason, 2, [1, 2, 1]]));
    }
    paired("zero progress records both empty attempts",
      isDeepStrictEqual(fileAudit(readScan, {}, true), ["zero-progress", 1, [0, 0]]),
      isDeepStrictEqual(fileAudit(mutate(readScan, '  FILES_CHANGED_PER_CYCLE_JSON="$NEXT_FILES_CHANGED"', "  :"), {}, true),
        ["zero-progress", 1, [0]]));
    const report = (step: string, counters: string) => replay([
      "set -euo pipefail", counters, unavailable, init, helper, step, post,
      'echo "$EXIT_REASON/${CYCLE-unset}/${LOOP_CYCLES-unset}/$FIXER_ISSUES_AFTER"',
    ].join("\n"));
    paired("post-loop speculative counter", report(cleanup, "CYCLE=3 LOOP_CYCLES=2") === "git-error/2/2/1",
      report(mutate(cleanup, 'CYCLE="$LOOP_CYCLES"', ":"), "CYCLE=3 LOOP_CYCLES=2") === "git-error/3/2/1");
    paired("post-loop uninitialized counters", report(cleanup, "unset CYCLE LOOP_CYCLES") === "git-error/unset/unset/1" &&
      readStatus().cycles === 0, report(mutate(cleanup, 'if [ -n "${LOOP_CYCLES:-}" ]; then CYCLE="$LOOP_CYCLES"; fi',
        'CYCLE="${LOOP_CYCLES:-0}"'), "unset CYCLE LOOP_CYCLES") === "git-error/0/unset/1");
    const auditPath = join(dirname(status), "code-review-fix-loop.jsonl");
    const missingAudit = (step: string) => replay([
      "set +e", "(", "set -euo pipefail", "unset SURVIVING_ISSUES_JSON", init, helper, l0, step, post,
      'echo "$EXIT_REASON/$LANDED/$CYCLE/$LOOP_CYCLES"', ")", 'echo "exit=$?"',
    ].join("\n"), { CYCLE: "3", LOOP_CYCLES: "3" });
    paired("audit missing Step 6 payload under nounset",
      missingAudit(cleanup) === "tool-unavailable/0/3/3\nexit=0" && readStatus().exit_reason === "tool-unavailable",
      missingAudit(mutate(cleanup, "${SURVIVING_ISSUES_JSON-}", "$SURVIVING_ISSUES_JSON")) === "exit=1");
    const rejectedCount = (step: string, value: string) => {
      writeFileSync(auditPath, "");
      writeFileSync(status, "null");
      const state = replay(["set -euo pipefail", init, helper, step, post, 'echo "$EXIT_REASON/$CYCLE/$LOOP_CYCLES"'].join("\n"),
        { CYCLE: "3", LOOP_CYCLES: value });
      const summary = readStatus();
      return [state, JSON.parse(readFileSync(auditPath, "utf8")).fix_loop_cycles, summary.cycles, summary.loop_cycles].join("/");
    };
    for (const value of ["abc", "01", "-1", "9223372036854775807"]) {
      const inherited = "tool-unavailable/" + value + "/" + value;
      paired("rejected audit counter " + value, rejectedCount(cleanup, value) === inherited + "/0/0/0",
        rejectedCount(mutate(cleanup, "REPORT_CYCLES=0", "REPORT_CYCLES=1"), value) === inherited + "/1/1/1");
    }
    // Compare decision fields including file presence. Malformed rows carry their original JSON value.
    const keyOf = (row: ReviewFinding & { malformed_value?: unknown }) => {
      const f = row && typeof row === "object" && "malformed_value" in row ? row.malformed_value : row;
      if (f === null || typeof f !== "object" || Array.isArray(f)) return JSON.stringify([typeof f, f]);
      const finding = f as ReviewFinding;
      return JSON.stringify([finding.severity, finding.origin, finding.file !== undefined, finding.file, finding.outcome]);
    };
    const keys = (rows: ReviewFinding[]) => rows.map(keyOf).sort();
    const expected = {
      blocking: keys(FIXTURES.filter(f => real.dispositionOf(f, CHANGED).verdict !== "follow_up")),
      follow_ups: keys(FIXTURES.filter(f => real.dispositionOf(f, CHANGED).verdict === "follow_up")),
    };
    const parity = (output: string) => {
      const parsed = JSON.parse(output);
      return isDeepStrictEqual({ blocking: keys(parsed.blocking), follow_ups: keys(parsed.follow_ups) }, expected);
    };
    const dropString = mutate(code, "if not isinstance(f, dict):",
      "if not isinstance(f, dict):\n        if f is not None: continue");
    const missingString = execFileSync("python3", ["-c", dropString, JSON.stringify(FIXTURES), JSON.stringify(CHANGED)],
      { encoding: "utf8" });
    paired("twin preserves each finding including the malformed string and null", parity(stdout), !parity(missingString));
    const expectedControls = 446;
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
    const file = join(HERE, `.review-scale.mutant-${m.id}.ts`);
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
