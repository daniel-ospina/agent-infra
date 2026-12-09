// Regression tests for the #3243 census's OWN trust model (PR #4367, review
// P1-1 + P1-2): the census must never print a number it cannot stand behind.
//
// The instrument is `census-body-3243.mjs`; this suite drives the SHIPPED file as
// a child process (no imports of its internals) against hermetic fixtures, because
// the defects were all in what the process DOES, not in a function it exports:
//
//   P1-1 — the file-based hatch (~/.pi/agent/.allow-main-edits). Deleting the two
//     env hatches was never the whole hatch surface: the marker returns BEFORE the
//     whole bash arm, and `PI_SESSION_ID` is INHERITED from the pi session, so a
//     census re-run inside its own marker window measured ALLOW-by-bypass verdicts
//     and printed a plausible-looking count with no warning. Now: an ACTIVE window
//     is exit 2 and NO artifact, a marker that MOVES mid-leg is exit 2, and a
//     marker that appears between the two legs is drift (exit 1).
//   P1-2 — degrade detection was WARNING-based, so a classify-git that LOADS but
//     is short/stale substituted inert stubs, kept `classifierLoaded = true`, and
//     warned about nothing. Now: the export surface is asserted AND a known-positive
//     canary must be caught; either failing is exit 2.
//
// Every case below is a two-direction pair: the refusal must fire, and the clean
// state must still MEASURE (a census that refuses healthy is useless too).
//
// Run: node extensions/main-worktree-guard/test-census-3243.mjs
import { spawnSync, execFileSync } from "node:child_process";
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync, copyFileSync, rmSync, symlinkSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { reportVerdict } from "../shared/verdict.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
const CENSUS = join(HERE, "census-body-3243.mjs");
const SID = "census-test-session-id";

let pass = 0, fail = 0, skip = 0;
function expectTrue(label, cond, detail = "") {
  if (cond) { pass++; console.log(`  ✅ ${label}`); }
  else { fail++; console.log(`  ❌ ${label}${detail ? ` — ${detail}` : ""}`); }
}

/** A committed-`*.sh` repo to measure. One script is inert, one is a working-tree
 *  discard — the latter is what the discard gate must catch, so a healthy census
 *  has a nonzero count and a hatched one is visibly different. */
function fixtureRepo(root) {
  const repo = join(root, "repo");
  mkdirSync(repo, { recursive: true });
  const git = (...args) => execFileSync("git", args, { cwd: repo, stdio: "pipe", encoding: "utf8" });
  git("init", "-q", "-b", "main", ".");
  git("config", "user.email", "t@t.t");
  git("config", "user.name", "t");
  writeFileSync(join(repo, "inert.sh"), "#!/bin/bash\necho hello\n");
  writeFileSync(join(repo, "discard.sh"), "#!/bin/bash\ngit reset --hard HEAD\n");
  git("add", "-A");
  git("commit", "-qm", "init");
  // dirty a tracked file IN A LINKED WORKTREE: the geometry the census really runs
  // in, where the worktree exemptions apply and the discard gate is the catcher.
  git("worktree", "add", "-q", "../wt", "-b", "feature");
  writeFileSync(join(root, "wt", "inert.sh"), "#!/bin/bash\necho modified\n");
  return join(root, "wt");
}

function runCensus(repo, args, env = {}) {
  const r = spawnSync(process.execPath, [CENSUS, "--repo", repo, ...args], {
    encoding: "utf8",
    env: { ...process.env, PI_SESSION_ID: SID, ...env },
  });
  return { code: r.status, out: `${r.stdout ?? ""}${r.stderr ?? ""}` };
}

/** A HOME holding an ACTIVE marker for this process's (injected) session id. */
function hatchedHome(root, { sessionId = SID, age = null } = {}) {
  const home = join(root, `home-${Math.random().toString(36).slice(2, 8)}`);
  mkdirSync(join(home, ".pi", "agent"), { recursive: true });
  const marker = join(home, ".pi", "agent", ".allow-main-edits");
  writeFileSync(marker, JSON.stringify({ session_id: sessionId, reason: "test", ts: new Date().toISOString() }) + "\n");
  if (age !== null) {
    const t = new Date(Date.now() - age);
    execFileSync("touch", ["-d", t.toISOString(), marker], { encoding: "utf8" });
  }
  return home;
}

/** A COPY of the three files the census needs, plus a SHIM classify-git.mjs that
 *  LOADS but is short — the exact `classifierLoaded = true` + inert-stub shape.
 *  (`../shared` is symlinked so index.ts's imports resolve.) Copies, not symlinks:
 *  Node realpaths a module URL, so a symlinked census would resolve HERE back to
 *  the real tree and never see the shim. */
function shortClassifierTree(root) {
  const tree = join(root, "short");
  const guard = join(tree, "extensions", "main-worktree-guard");
  mkdirSync(guard, { recursive: true });
  for (const f of ["index.ts", "module-load-hooks.mjs", "census-body-3243.mjs"]) {
    copyFileSync(join(HERE, f), join(guard, f));
  }
  try { symlinkSync(join(HERE, "..", "shared"), join(tree, "extensions", "shared"), "dir"); }
  catch { /* a platform without symlinks: the case below skips rather than lies */ }
  // `export *` re-exports the real module; a NAMED export of the same name wins,
  // so exactly the two bindings below are inert — the module still LOADS cleanly,
  // and index.ts's typeof guards turn them into no-ops with no warning.
  const real = pathToFileURL(join(HERE, "classify-git.mjs")).href;
  writeFileSync(join(guard, "classify-git.mjs"),
    `export * from ${JSON.stringify(real)};\n` +
    "export const unresolvableDeleteTargets = undefined;   // #653 arm\n" +
    "export const extractWorkingTreeDiscards = undefined;   // #709 arm\n");
  return { census: join(guard, "census-body-3243.mjs"), ok: existsSync(join(tree, "extensions", "shared")) };
}

async function main() {
  const root = mkdtempSync(join(tmpdir(), "census-3243-"));
  try {
    const repo = fixtureRepo(root);

    // ── 1. HEALTHY: the census must still MEASURE, and prove its premises ──────
    console.log("\nA. healthy guard — measures, and says so");
    const baseline = join(root, "base.json");
    const a1 = runCensus(repo, ["--write", baseline], { HOME: join(root, "clean-home") });
    expectTrue("A1 exit 0 (a measurement, not a refusal)", a1.code === 0, a1.out.slice(0, 400));
    expectTrue("A2 baseline artifact written", existsSync(baseline));
    expectTrue("A3 the canary was CAUGHT in the healthy run", /canary=CAUGHT/.test(a1.out), a1.out.slice(0, 400));
    expectTrue("A4 a real count was printed (not zero-of-zero)", /\d+ of \d+ committed \*\.sh REFUSED/.test(a1.out), a1.out.slice(0, 400));
    const a5 = runCensus(repo, ["--baseline", baseline], { HOME: join(root, "clean-home") });
    expectTrue("A5 the pair still computes (exit 0)", a5.code === 0 && /POLARITY:/.test(a5.out), a5.out.slice(0, 400));

    // ── 2. P1-1: an ACTIVE marker is a refusal, and writes no artifact ─────────
    console.log("\nB. P1-1 — an active file-based hatch");
    const hatchArtifact = join(root, "hatched.json");
    const b1 = runCensus(repo, ["--write", hatchArtifact], { HOME: hatchedHome(root) });
    expectTrue("B1 exit 2 (never 0)", b1.code === 2, b1.out.slice(0, 400));
    expectTrue("B2 the refusal names the hatch", /HATCHED/.test(b1.out), b1.out.slice(0, 400));
    expectTrue("B3 NO baseline was written", !existsSync(hatchArtifact));

    // A marker that belongs to ANOTHER session is inert for this reader: it must
    // NOT be refused (over-blocking is its own defect) and it must not over-block.
    console.log("\nC. P1-1 — a marker held by a SIBLING session is inert, not a hatch");
    const c1 = runCensus(repo, ["--write", join(root, "sibling.json")], {
      HOME: hatchedHome(root, { sessionId: "a-sibling-session" }),
    });
    expectTrue("C1 exit 0 — measures, does not refuse", c1.code === 0, c1.out.slice(0, 400));
    expectTrue("C2 the canary was CAUGHT under a sibling marker", /canary=CAUGHT/.test(c1.out), c1.out.slice(0, 400));

    // An EXPIRED marker is inert too — the TTL is not an accusation.
    console.log("\nC3. P1-1 — an EXPIRED marker does not over-block");
    const c3 = runCensus(repo, ["--write", join(root, "expired.json")], {
      HOME: hatchedHome(root, { age: 60 * 60 * 1000 }),
    });
    expectTrue("C3 exit 0 — measures", c3.code === 0, c3.out.slice(0, 400));

    // Between-legs drift: a marker minted BETWEEN legs must refuse to pair — the
    // 15-min TTL vs two multi-minute legs problem, made a refusal instead of a
    // silent change of conditions.
    console.log("\nD. P1-1 — the marker appears BETWEEN legs");
    const driftHome = join(root, "drift-home");
    mkdirSync(driftHome, { recursive: true });
    const driftBase = join(root, "drift-base.json");
    const d0 = runCensus(repo, ["--write", driftBase], { HOME: driftHome });
    expectTrue("D0 leg 1 with no marker → exit 0", d0.code === 0, d0.out.slice(0, 300));
    mkdirSync(join(driftHome, ".pi", "agent"), { recursive: true });
    const driftMarker = join(driftHome, ".pi", "agent", ".allow-main-edits");
    writeFileSync(driftMarker, JSON.stringify({ session_id: "someone-else", ts: new Date().toISOString() }) + "\n");
    execFileSync("touch", ["-d", new Date(Date.now() - 3600_000).toISOString(), driftMarker]);
    const d2 = runCensus(repo, ["--baseline", driftBase], { HOME: driftHome });
    expectTrue("D1 a marker added between legs is drift (exit 1, never 0 or 2)", d2.code === 1, d2.out.slice(0, 400));
    expectTrue("D2 the drift names the marker", /marker:/.test(d2.out), d2.out.slice(0, 400));

    // ── 3. P1-2: a SHORT classifier is a refusal (no warning to rely on) ──────
    console.log("\nE. P1-2 — classify-git LOADS but is short/stale");
    const short = shortClassifierTree(root);
    if (!short.ok) {
      skip++;
      console.log("  ⏭  E skipped — this platform cannot symlink ../shared into the copy");
    } else {
      const e1 = spawnSync(process.execPath, [short.census, "--repo", repo, "--write", join(root, "short.json")], {
        encoding: "utf8",
        env: { ...process.env, PI_SESSION_ID: SID, HOME: join(root, "clean-home") },
      });
      const out = `${e1.stdout ?? ""}${e1.stderr ?? ""}`;
      expectTrue("E1 exit 2 (never 0)", e1.status === 2, out.slice(0, 500));
      expectTrue("E2 the refusal names the inert surface (missing export or uncaught canary)",
        /SHORT\/STALE|canary was NOT CAUGHT/.test(out), out.slice(0, 500));
      expectTrue("E3 NO artifact was written", !existsSync(join(root, "short.json")));
    }
  } catch (e) {
    expectTrue("the suite ran without throwing", false, String(e?.stack ?? e).slice(0, 400));
  } finally {
    try { rmSync(root, { recursive: true, force: true }); } catch { /* best-effort */ }
  }
}

await main();
// ONE attributable aggregate through the shared emitter (#2723). This suite is a
// `ci.yml` step, so the merge rail builds this PR's failing set from this line:
// a hand-rolled `✅/❌ N passed, M failed` carries no `runner::` identity, and the
// rail then refuses the PR BLIND instead of naming the failure. `reportVerdict`
// RETURNS the code and the caller owns `process.exit` (`verdict.mjs`), so the
// exit status stays exactly what it was: a suite that prints ❌ exits non-zero.
const code = reportVerdict("test-census-3243", pass, fail, { skip });
process.exit(code);
