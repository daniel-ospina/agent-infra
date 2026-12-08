/**
 * index.verdict-readback.test.ts — a FAIL verdict must be READABLE BY THE CALLER (agent-infra#4335).
 *
 * WHY THIS FILE EXISTS. Measured on two lanes, 2026-12-07: 22 lane-hours, 0 commits, killed by the
 * task hard cap. Their captured stderr carried
 *
 *     [verification-gate] ❌ Verifier returned FAIL: [object Object]; [object Object]; [object Object]
 *
 * `isValidResult` has only ever required `Array.isArray(failures)`, while the terminal FAIL path
 * rendered them with `.join("; ")` — correct only for strings. A verifier that answers with the
 * shape models actually emit (`[{"path":"a.ts","reason":"no null check"}]`, the same object keys as
 * `verified_files`) therefore reached the renderer as objects, and `String({})` is `[object Object]`.
 *
 * ⛔ AND THE VISIBLE STRING WAS THE SMALLER HALF. That `console.error` runs inside the task CHILD,
 * so it lands in the child's process stderr — which the child agent never reads (only the parent
 * does, after the child is dead). The artifact the child DOES read on its next attempt is the
 * blocked git op's `reason`, and there the same datum was missing entirely: `fail-verdict`'s remedy
 * says "address the failures it listed" and listed nothing. So the child could neither read the
 * reason nor learn it existed, and re-dispatching was the only move available — the loop.
 *
 * WHAT THIS FILE PINS
 *   (a) the RENDERER is total over any JSON value: object entries become `path[:line]: reason`,
 *       unrecognised objects become their JSON, and `[object Object]` is unreachable. A string
 *       entry (the shape the type declares) renders unchanged — the fix must not change it.
 *   (b) the CALLER-FACING refusal carries the failures, end-to-end through the real plugin: stage →
 *       block → dispatch a JSON FAIL with OBJECT failures → retry → the refusal names them.
 *   (c) the note belongs to ITS DISPATCH and ITS ROOT: a later dispatch must not resurrect a
 *       superseded verdict, and a verdict for another worktree must not describe this root's block.
 *   (d) a task sub-agent repeating the SAME refusal is TOLD to surface — the only bound that
 *       existed for a child was the 21600s hard cap, which kills the lane instead of surfacing it —
 *       and the child is still BLOCKED (no auto-bypass appears where #825 refuses it).
 *   (b2) a verdict delivered as PROSE (`FAIL: …`) reaches the caller too — that arm files no
 *       `failures` array, so it used to record the class while attaching nothing.
 *
 * MUTATION ATTRIBUTION — every mutant below was RUN against THIS 15-case file, and every count is the
 * number of cases that went red, RE-MEASURED after the case set last changed (two counts were stale
 * below their own governing sentence until the round-4 review caught it — M5 and M6 — and one claim
 * was refuted outright, M11's mechanism). A count here that has not been re-taken is the bug this
 * paragraph exists to prevent, so if you add or rename a case, re-run the table.
 *   M1 revert the terminal FAIL path to `result.failures.join("; ")` (drop `renderVerifierFailures`)
 *      → 1 red: (b) caller-facing leg. ⚠ Only ONE, and that is the honest number: cases (a) call the
 *        renderer directly, so they cannot red from this mutant. The `[object Object]` the finding
 *        quotes is fixed by the renderer, but the CALLER-READABLE half is fixed by M2 — which is
 *        why neither is sufficient alone.
 *   M2 drop the `lastVerifierFailures = …` assignment (keep the stderr render) → 1 red: (b). The
 *      discriminator for the SECOND reader: the visible `[object Object]` is gone and the child
 *      still cannot act, which is exactly the shape a stderr-only fix would ship.
 *   M3 drop the per-dispatch `lastVerifierFailures = null` reset in `beginVerdictDispatch` → 1 red:
 *      (c) stale-dispatch. The case uses a `background: true` dispatch on purpose: it records NO
 *      outcome class, so `lastDispatchClass` stays `fail-verdict` and the class gate cannot mask a
 *      stale note. A dispatch that records a class reds nothing (the gate already suppresses it),
 *      and a case built on one would pass for the wrong reason — measured, not assumed.
 *   M4 drop the `note.root !== normalizeWorktreeRoot(root)` guard → 1 red: (c) foreign-root.
 *   M5 mute `repeatRefusalLines` (return "" unconditionally) → 3 red: (d) unit threshold, (d) e2e,
 *      and (d2) — whose PRECONDITION asserts `/SAME REFUSAL 3×/`, so a muted escalation reds it too.
 *      (Re-measured after the case set grew; the earlier "2" was taken at 12 cases and is false here.)
 *   M6 restore the pre-#4335 scope (a task child's block attempts are not counted at all) → 2 red:
 *      (d) e2e and (d2)'s precondition — the child never reaches the threshold, so the escalation is
 *      unreachable for the caller it exists for. (Also re-measured at the 15-case tree; was "1".)
 *   ⛔ M7–M9 answer findings a FRESH reviewer raised against the first cut; M7 does NOT red its case —
 *   see its own bullet for the measurement and the reason it is stated rather than pinned:
 *   M7 ⛔ NOT PINNED, MEASURED 0 RED on this tree (round-3 review caught the header claiming 1): drop
 *      the `repeatAttempts.delete` on the ALLOW path (`index.ts`, the `changedFiles` loop). It is
 *      redundant by construction once M12's MERGE-site delete exists — `(d2)`'s PASS goes through
 *      `mergeVerifiedFiles`, which zeroes the count before the allow path runs, so the later asserts
 *      are post-conditions, not discriminators. The allow-path delete is kept (it mirrors a line that
 *      must stay a pair, and a partially-staged file reaches it where the merge does not), and the
 *      header says so instead of certifying a discriminator it does not have. Deleting the line reds
 *      NOTHING here; do not add a case for it — that would pin implementation shape.
 *   M8 drop the note filed by the PROSE FAIL arm (`hasFail`) → 1 red: (b2). `hasFail` catches the
 *      common markdown FAIL and files no `failures` array, so that arm recorded the class while
 *      attaching nothing — the same loop, one arm over.
 *   M9 restore `else if (where !== "") text = where;` (drop the object fallback when a subject key
 *      matched but the body is unusable) → 1 red: (a) unusable-body. Otherwise
 *      `{path:"a.ts", extra:"the real problem"}` renders as `a.ts` — the datum present and unreadable.
 *
 * ⛔ ROUND 2 found the round-1 fixes insufficient in two places, and both are now mutants (M10–M12,
 *   each RUN):
 *   M10 restore the loose `/PASS|FAIL/i` prose selector → 1 red: (b2). That filter matches `password`,
 *      `bypass` and `passing`, so with three such lines ahead of the verdict the FAIL line fell out of
 *      the 3-line window and unrelated prose was presented as "the failures the verifier named" — the
 *      round-1 P1 returning in a narrower shape. The case now puts the noise lines FIRST (the round-1
 *      case put `FAIL:` first, so it passed with the loose selector — a case that passed for the wrong
 *      reason, which is why it was rewritten rather than kept).
 *   M11 prefer the whole entry over a present body key → 1 red: (a) unusable-body, on its ORDERING
 *      assert (`indexOf("the actual reason") < 40`) — the payload goes first, so the reason sits at
 *      offset 47 of the 300-char window. ⛔ Not `FAILURE_ENTRY_MAX` truncation: measured, the reason
 *      survives the cap at this fixture size. An earlier cut of this line claimed the cap ate it; the
 *      round-4 review refuted that, and the claim is corrected here rather than reworded away.
 *   M12 drop the `repeatAttempts.delete` at the MERGE site (`mergeVerifiedFiles`) → 1 red: (d2). The
 *      count has to clear WHERE THE FILE IS RECORDED, not only where the next op happens to include
 *      it: a file verified by a PASS but absent from the next allowed op's `changedFiles` is ordinary
 *      git use (partial staging), and the stale count would render `SAME REFUSAL 4× … STOP now` on a
 *      fresh cycle. (d2) therefore asserts after the PASS dispatch AND after the allowed commit.
 *   ⛔ AND THE ALLOW-PATH HALF OF THE COUNTER-CLEARING IS DELIBERATELY UNPINNED (M7 above): it is
 *      redundant where a PASS merges, and the shape where it is NOT redundant — a file verified by a
 *      PASS but absent from the next allowed op's `changedFiles` — cannot be constructed in this
 *      harness (it asks the gate for a verdict and never executes the command). Stated, not pretended.
 *   ⛔ MEASURED COST OF THE OBVIOUS-SIMPLER DESIGN, kept here so it is not re-tried: counting the
 *      child in the EXISTING `blockAttempts` map (one map, one counter) turned
 *      `index.e2e.test.ts` scenario 1265a red — N child-mode refusals accumulated toward an
 *      INTERACTIVE auto-bypass in the same process. The modes are mutually exclusive per process in
 *      production, so it is a harness-visible shape, not a production bug — but a counter whose
 *      meaning depends on which mode reads it is exactly the state that later bypasses in the wrong
 *      direction, so the child's count lives in its own map (`repeatAttempts`) and feeds messaging
 *      only. No case here pins that separation; the e2e suite does.
 *   ⛔ AND ONE THING THIS FILE CANNOT PIN, stated rather than implied: the clearing in (d2) is asserted
 *      through a read-only seam (`repeatAttemptCount`). Any e2e shape of "resolved, then blocked
 *      again on the same file" was measured to be unconstructible in these gate harnesses — they ask
 *      the gate for a VERDICT and never execute the command, so the #7574 post-commit re-hash
 *      re-blesses the new bytes before the second block can happen. A case built on it would pass for
 *      the wrong reason; the seam does not.
 *   NOT mutation-pinned, deliberately: the truncation caps and the non-object fallback arm render a
 *   shape no case here produces; they are stated rather than pretended, and adding a case that only
 *   exercises them would be an assertion about the implementation, not about a behaviour.
 *
 * Hermetic: HOME is redirected to a temp dir before the plugin is imported (the bridge and the audit
 * log are HOME-derived) and every case gets its own throwaway git repo.
 *
 * Run: npx tsx extensions/verification-gate/index.verdict-readback.test.ts
 */

import { ok, equal } from "node:assert/strict";
import { execSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtempSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const TEST_ROOT = mkdtempSync(join(tmpdir(), "vgate-verdict-readback-"));
process.env.HOME = TEST_ROOT;
const TEST_GITCONFIG = join(TEST_ROOT, ".gitconfig");
writeFileSync(TEST_GITCONFIG, "[user]\n\tname = vgate-readback\n\temail = lane@test\n");
process.env.GIT_CONFIG_GLOBAL = TEST_GITCONFIG;
process.env.GIT_CONFIG_SYSTEM = "/dev/null";
for (const k of [
  "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL",
  "EMAIL", "GIT_AUTHOR_DATE", "GIT_COMMITTER_DATE",
]) delete process.env[k];
// The gate under test must be ACTIVE.
delete process.env.ELDATO_SKIP_VGATE;
// ⛔ The mode a LANE runs in (`pi -p` via the task tool). Interactive mode has the #5724 fail-open
// and a #7591 auto-bypass that a child does not, so a child-mode case cannot be written in it.
process.env.PI_MODE = "print";
process.env.TASK_HEARTBEAT = "1";

function git(repo: string, args: string) {
  return execSync(`git ${args}`, { cwd: repo, encoding: "utf-8", timeout: 20000 }).trim();
}

/** sha256 of the bytes ON DISK — the digest a verifier has to transcribe for a PASS to merge. */
function sha256(path: string): string {
  return createHash("sha256").update(readFileSync(path)).digest("hex");
}

const handlers = new Map<string, ((event: any, ctx: any) => any)[]>();
const fakePi: any = {
  on(evt: string, h: (event: any, ctx: any) => any) {
    if (!handlers.has(evt)) handlers.set(evt, []);
    handlers.get(evt)!.push(h);
  },
};
async function fire(evt: string, event: any, ctx: any = {}): Promise<any> {
  let result: any = undefined;
  for (const h of handlers.get(evt) ?? []) {
    const r = await h(event, ctx);
    if (r !== undefined) result = r;
  }
  return result;
}

let passed = 0;
let failed = 0;
const queue: { name: string; fn: () => void | Promise<void> }[] = [];
function test(name: string, fn: () => void | Promise<void>) { queue.push({ name, fn }); }
async function runAll() {
  for (const { name, fn } of queue) {
    try { await fn(); passed++; console.log(`  ✅ ${name}`); }
    catch (err: any) { failed++; console.log(`  ❌ ${name}: ${err.message}`); }
  }
}

let repoSeq = 0;
/** A fresh repo with one file staged, and the gate already blocking a commit on it. */
async function blockedRepo(): Promise<{ repo: string; block: any }> {
  const repo = join(TEST_ROOT, `repo-${++repoSeq}`);
  mkdirSync(repo, { recursive: true });
  git(repo, "init -b main");
  writeFileSync(join(repo, "f.py"), "1\n");
  git(repo, "add f.py");
  git(repo, "commit -m baseline");
  await fire("session_start", {});
  writeFileSync(join(repo, "f.py"), "2\n");
  git(repo, "add f.py");
  const block = await fire("tool_call", {
    type: "tool_call", toolName: "bash", input: { command: "git commit -m 'c'", cwd: repo },
  });
  if (!block || block.block !== true) throw new Error("harness precondition failed: the staged change was not blocked");
  return { repo, block };
}

/** Dispatch one [VGATE] verifier reply and return the verdict of the retried commit. */
async function commitAfterVerifier(repo: string, reply: string): Promise<any> {
  await fire("tool_result", {
    toolName: "task",
    input: { prompt: `[VGATE] verify files: f.py. Classification: backend. Project root: ${repo}` },
    content: [{ type: "text", text: reply }],
  });
  return fire("tool_call", {
    type: "tool_call", toolName: "bash", input: { command: "git commit -m 'c'", cwd: repo },
  });
}

function commitAttempt(repo: string): Promise<any> {
  return fire("tool_call", {
    type: "tool_call", toolName: "bash", input: { command: "git commit -m 'c'", cwd: repo },
  });
}

async function main() {
  // Load the plugin AFTER HOME + mode are set (BRIDGE_DIR is computed at module load).
  const mod = await import("./index.js");
  (mod as any).default(fakePi);

  console.log("\n(a) the renderer is total over any JSON value — `[object Object]` is unreachable:");

  test("(a) an object entry renders its path and reason", async () => {
    equal(
      mod.renderVerifierFailures([{ path: "src/a.ts", reason: "no null check on the response body" }]),
      "src/a.ts: no null check on the response body",
    );
  });
  test("(a) a string entry renders unchanged (the declared shape must not move)", async () => {
    equal(mod.renderVerifierFailures(["two tests are red", "and a third"]), "two tests are red; and a third");
  });
  test("(a) a line number rides on the subject", async () => {
    equal(
      mod.renderVerifierFailures([{ file: "src/b.ts", line: 42, message: "unhandled rejection" }]),
      "src/b.ts:42: unhandled rejection",
    );
  });
  test("(a) an object with no recognised key renders as JSON, never `[object Object]`", async () => {
    const out = mod.renderVerifierFailures([{ widget: "spindle", torque: 3 }]);
    ok(out.includes('"widget":"spindle"'), `the entry itself is the message; got: ${out}`);
    ok(!out.includes("[object Object]"), `never the stringified placeholder; got: ${out}`);
  });
  test("(a) an object with a subject but an UNUSABLE body still carries the reason", async () => {
    // Review P2: the JSON fallback used to be reachable only when NO key matched, so a matched subject
    // with a non-string body rendered as the bare subject — a file name where the reason should be.
    const out = mod.renderVerifierFailures([{ path: "a.ts", extra: "the real problem" }]);
    ok(out.includes("the real problem"), `the reason must survive an unrecognised body key; got: ${out}`);
    const nested = mod.renderVerifierFailures([{ file: "b.ts", reason: { line: 4, msg: "no null check" } }]);
    ok(nested.includes("no null check"), `a nested reason object must still be readable; got: ${nested}`);
    // Review r2 P2: a nested body used to append the WHOLE entry, so a large payload could push the
    // reason past the 300-char cap and cut it away. The present body key must come FIRST.
    const big = mod.renderVerifierFailures([{
      path: "src/c.ts", reason: { msg: "the actual reason" }, actual: "x".repeat(400),
    }]);
    ok(big.includes("the actual reason"), `the reason must survive a large payload; got: ${big.slice(0, 200)}`);
    ok(big.indexOf("the actual reason") < 40, `the reason must come BEFORE the payload, or the cap eats it; got: ${big.slice(0, 200)}`);
  });
  test("(a) an empty failures array says so instead of rendering nothing", async () => {
    const out = mod.renderVerifierFailures([]);
    ok(/no failure entries/.test(out), `a bare FAIL must explain itself; got: ${out}`);
  });
  test("(a) the #4335 shape — three object failures — never contains `[object Object]`", async () => {
    const out = mod.renderVerifierFailures([
      { path: "a.ts", reason: "r1" }, { path: "b.ts", reason: "r2" },
      { file: "c.ts", error: "r3" },
    ]);
    ok(!out.includes("[object Object]"), `the measured defect, verbatim; got: ${out}`);
    ok(out.includes("a.ts: r1") && out.includes("c.ts: r3"), `every failure must be named; got: ${out}`);
  });

  console.log("\n(b) the CALLER-FACING refusal carries the verdict (the loop-stopper):");

  test("(b) a JSON FAIL with OBJECT failures is NAMED in the retried commit's refusal", async () => {
    const { repo } = await blockedRepo();
    const res = await commitAfterVerifier(repo, JSON.stringify({
      status: "FAIL",
      failures: [
        { path: "f.py", reason: "the diff adds an unguarded dereference" },
        { path: "f.py", reason: "no test covers the new branch" },
      ],
      verified_files: [],
    }));
    ok(res && res.block === true, "a FAIL verdict must keep blocking");
    const reason = String(res.reason ?? "");
    ok(/FAIL verdict named these failures/.test(reason), `the refusal must introduce the failures; got: ${reason.slice(-900)}`);
    ok(reason.includes("the diff adds an unguarded dereference"), `the FIRST failure must be readable by the caller; got: ${reason.slice(-900)}`);
    ok(reason.includes("no test covers the new branch"), `every failure must be readable; got: ${reason.slice(-900)}`);
    ok(!reason.includes("[object Object]"), `the caller must never receive the placeholder; got: ${reason.slice(-900)}`);
    await fire("session_start", {});
  });

  test("(b2) a PROSE FAIL's own line reaches the caller — and NOISE lines do not stand in for it", async () => {
    // Review r1 P1: `hasFail` catches the common markdown shape and files NO `failures` array, so this
    // arm recorded the class while attaching nothing — the same loop one arm over, in the mode where
    // #285 refuses the fail-open.
    // ⛔ Review r2 P1: the first cut selected lines with a bare /PASS|FAIL/, which matches `password`,
    // `bypass` and `passing`. With three such lines ahead of the verdict, the REASON fell out of the
    // window and the refusal presented unrelated prose as "the failures the verifier named" — the
    // round-1 defect returning in a narrower shape. This reply is that measured shape: the noise
    // lines come FIRST, so a loose selector cannot pass.
    const { repo } = await blockedRepo();
    const res = await commitAfterVerifier(repo, [
      "## Review",
      "I checked that the password reset flow does not bypass validation.",
      "All 12 unit tests are passing on my machine.",
      "FAIL: the retry path dereferences a null response body",
    ].join("\n"));
    ok(res && res.block === true, "a prose FAIL must keep blocking");
    const reason = String(res.reason ?? "");
    ok(/FAIL verdict named these failures/.test(reason), `the prose FAIL must also be introduced; got: ${reason.slice(-900)}`);
    ok(reason.includes("dereferences a null response body"), `the FAIL line is the reason and must reach the caller; got: ${reason.slice(-900)}`);
    ok(!reason.includes("password reset flow"), `a line that merely contains PASS-ish substrings must NOT stand in for the verdict; got: ${reason.slice(-900)}`);
    await fire("session_start", {});
  });

  console.log("\n(c) the note belongs to its DISPATCH and its ROOT:");

  test("(c) a LATER dispatch does not resurrect a superseded FAIL's failures", async () => {
    const { repo } = await blockedRepo();
    // A FAIL, then a dispatch that records NO outcome class at all — a `background: true` [VGATE]
    // dispatch returns early (#1662) and leaves `lastDispatchClass` at `fail-verdict`. That is the
    // shape that makes the per-dispatch reset load-bearing: the class gate below cannot help, so an
    // unreset note would be rendered under the same `fail-verdict` ceremony as if it were this
    // dispatch's verdict.
    await commitAfterVerifier(repo, JSON.stringify({
      status: "FAIL", failures: [{ path: "f.py", reason: "superseded-verdict-marker" }], verified_files: [],
    }));
    await fire("tool_result", {
      toolName: "task",
      input: { prompt: `[VGATE] verify files: f.py. Project root: ${repo}`, background: true },
      details: { background: true },
      content: [{ type: "text", text: '{"status":"FAIL","failures":[{"reason":"later-dispatch-marker"}],"verified_files":[]}' }],
    });
    const res = await commitAttempt(repo);
    ok(res && res.block === true, "the file is still unverified, so the commit must still block");
    const reason = String(res.reason ?? "");
    ok(/fail-verdict/.test(reason), `the fail-verdict ceremony must still render, proving the class survived; got: ${reason.slice(-900)}`);
    ok(!reason.includes("superseded-verdict-marker"), `a superseded verdict must not be presented as this dispatch's; got: ${reason.slice(-900)}`);
    await fire("session_start", {});
  });
  test("(c) a verdict filed for ANOTHER root is not rendered for this one", async () => {
    const { repo } = await blockedRepo();
    const res = await commitAfterVerifier(repo, JSON.stringify({
      status: "FAIL", failures: [{ path: "f.py", reason: "foreign-root-marker" }], verified_files: [],
    }));
    ok(res && res.block === true, "a FAIL verdict must keep blocking");
    const foreign = mod.verifierFailuresDiagnostics(join(TEST_ROOT, "some-other-worktree"));
    ok(!foreign.includes("foreign-root-marker"), `a verdict for another worktree must not describe this block; got: ${foreign}`);
    await fire("session_start", {});
  });

  console.log("\n(d) a child repeating the SAME refusal is told to surface, and is still blocked:");

  test("(d) the escalation is silent below the threshold and names the attempt at it", async () => {
    equal(mod.repeatRefusalLines(1), "");
    equal(mod.repeatRefusalLines(2), "");
    ok(/SAME REFUSAL 3×/.test(mod.repeatRefusalLines(3)), "at the threshold the refusal must say so");
    ok(/STOP now/.test(mod.repeatRefusalLines(3)), "and must say what to do instead of retrying");
  });
  test("(d) an INTERACTIVE session gets no such escalation (it has the auto-bypass)", async () => {
    const saved = { PI_MODE: process.env.PI_MODE, TASK_HEARTBEAT: process.env.TASK_HEARTBEAT };
    delete process.env.PI_MODE; delete process.env.TASK_HEARTBEAT;
    try {
      equal(mod.repeatRefusalLines(5), "");
    } finally {
      for (const [k, v] of Object.entries(saved)) { if (v !== undefined) process.env[k] = v; }
    }
  });
  test("(d) e2e: a child's 3rd identical refusal says `SAME REFUSAL` and is STILL blocked", async () => {
    const { repo } = await blockedRepo();
    const second = await commitAttempt(repo);
    ok(second && second.block === true, "attempt 2 must still block in sub-agent mode (no auto-bypass)");
    ok(!/SAME REFUSAL/.test(String(second.reason ?? "")), "the escalation must not fire before the threshold");
    const third = await commitAttempt(repo);
    ok(third && third.block === true, "attempt 3 must STILL block — a child never auto-bypasses (#825)");
    const reason = String(third.reason ?? "");
    ok(/SAME REFUSAL 3×/.test(reason), `the 3rd identical refusal must surface the loop; got: ${reason.slice(-900)}`);
    ok(/STOP now/.test(reason), `it must tell the child to stop rather than wait out the hard cap; got: ${reason.slice(-900)}`);
    await fire("session_start", {});
  });

  test("(d2) the repeat count CLEARS when the refusal is resolved — no stale STOP on a fresh cycle", async () => {
    // Review P1, measured: `repeatAttempts` had no delete site, so a child that cleared a block and
    // started a NEW change was greeted with `SAME REFUSAL 4× … STOP now` on its FIRST refusal of that
    // cycle — an instruction to abandon work, where the pre-#4335 code said nothing.
    const { repo } = await blockedRepo();
    await commitAttempt(repo);
    const third = await commitAttempt(repo);
    ok(/SAME REFUSAL 3×/.test(String(third.reason ?? "")), "precondition: the escalation must have fired");
    equal(mod.repeatAttemptCount(repo, "f.py"), 3, "precondition: the count reached the threshold");
    // Resolve it in the two places a file becomes verified, and assert after EACH — the count must
    // clear where the file is recorded, not only where the next op happens to include it. (A file
    // verified by a PASS but absent from the next allowed op's `changedFiles` is ordinary git use;
    // the count it keeps would then render `SAME REFUSAL 4× … STOP now` on a fresh cycle — review r2.)
    await fire("tool_result", {
      toolName: "task",
      input: { prompt: `[VGATE] verify files: f.py. Classification: backend. Project root: ${repo}` },
      content: [{ type: "text", text: JSON.stringify({
        status: "PASS", failures: [], verified_files: [{ path: "f.py", hash: sha256(join(repo, "f.py")) }],
      }) }],
    });
    equal(mod.repeatAttemptCount(repo, "f.py"), 0, "the MERGE path must clear the count with `blockAttempts`");
    const passed = await commitAttempt(repo);
    equal(passed, undefined, "precondition: the verified commit must be allowed");
    equal(mod.repeatAttemptCount(repo, "f.py"), 0, "and the ALLOW path must too");
    await fire("session_start", {});
  });

  await runAll();
  console.log(`\n${failed === 0 ? "✅" : "❌"} ${passed} passed, ${failed} failed`);
  process.exit(failed === 0 ? 0 : 1);
}

main().catch((err) => { console.error(err); process.exit(1); });
