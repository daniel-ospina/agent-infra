// Regression tests for the #3243 census's OWN trust model (PR #4367; review
// P1-1 + P1-2, then cycle-2 P2/P3). The census is the INSTRUMENT that refuses the
// regression this PR reports, so a hole in its trust model is a hole in the
// evidence — and a suite that cannot FAIL is itself the "gate that silently does
// nothing" shape these cases exist to pin.
//
// The census is driven as a CHILD PROCESS (the shipped file, no internals), because
// every defect here was in what the process DOES, not in a function it exports:
//
//   P1-1 — the file-based hatch (~/.pi/agent/.allow-main-edits) returns BEFORE the
//     whole bash arm, and `PI_SESSION_ID` is INHERITED from the pi session, so a
//     census re-run inside its own marker window measured ALLOW-by-bypass verdicts
//     and printed a plausible-looking count with no warning. Now: an ACTIVE window
//     is exit 2 and NO artifact; a window that MOVES mid-leg is exit 2; a marker
//     that appears between the two legs is drift (exit 1); and `PI_SESSION_ID` is
//     stripped AND asserted, because the strip is the only thing covering the
//     window between the two boundary samples (cycle-2 P2, measured: without it a
//     mint→remove inside one leg produced 228 of 400 REFUSED, exit 0).
//   P1-2 — degrade detection was WARNING-based, so a classify-git that LOADS but is
//     short/stale substituted inert stubs, kept `classifierLoaded = true`, and
//     warned about nothing. Now: the export surface every typeof guard in index.ts
//     consumes is asserted (E2 pins THAT assertion specifically — a shim that keeps
//     the canary's own binding and drops only the #709 pair), AND a known-positive
//     canary must be caught (E3).
//
// Every case runs BOTH directions: the refusal must fire, and a clean/sibling/
// expired state must still MEASURE (a census that refuses healthy is useless too).
//
// Run: node extensions/main-worktree-guard/test-census-3243.mjs
import { spawnSync, spawn, execFileSync } from "node:child_process";
import {
  mkdtempSync, mkdirSync, writeFileSync, existsSync, copyFileSync, rmSync, symlinkSync, utimesSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const CENSUS = join(HERE, "census-body-3243.mjs");
const SID = "census-test-session-id";

let pass = 0, fail = 0, skip = 0;
function expectTrue(label, cond, detail = "") {
  if (cond) { pass++; console.log(`  ✅ ${label}`); }
  else { fail++; console.log(`  ❌ ${label}${detail ? ` — ${detail}` : ""}`); }
}
/** One section's fixture failure must not cancel the sections after it — a throw
 *  used to abort the whole run and silently drop the last two cases (cycle-2 P3). */
async function section(label, fn) {
  console.log(`\n${label}`);
  try { await fn(); }
  catch (e) { expectTrue(`${label} ran without throwing`, false, String(e?.stack ?? e).slice(0, 300)); }
}

/** A committed-`*.sh` repo to measure, plus a LINKED WORKTREE with one dirty
 *  tracked file — the census's real geometry, where the worktree exemptions apply
 *  and the #709 discard gate is the only catcher, so a healthy census has a
 *  nonzero count and a hatched one is visibly different. */
function fixtureRepo(root, { extras = 0 } = {}) {
  const repo = join(root, "repo");
  mkdirSync(repo, { recursive: true });
  const git = (...args) => execFileSync("git", args, { cwd: repo, stdio: "pipe", encoding: "utf8" });
  git("init", "-q", "-b", "main", ".");
  git("config", "user.email", "t@t.t");
  git("config", "user.name", "t");
  writeFileSync(join(repo, "inert.sh"), "#!/bin/bash\necho hello\n");
  writeFileSync(join(repo, "discard.sh"), "#!/bin/bash\ngit reset --hard HEAD\n");
  for (let i = 0; i < extras; i++) writeFileSync(join(repo, `pad-${String(i).padStart(3, "0")}.sh`), `#!/bin/bash\necho ${i}\n`);
  git("add", "-A");
  git("commit", "-qm", "init");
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

/** A HOME holding a marker for this process's (injected) session id, optionally
 *  back-dated past the TTL. `utimesSync`, not `touch -d` — the latter is GNU-only
 *  and aborted the whole suite on a BSD/macOS `touch` (cycle-2 P3, measured);
 *  every sibling suite in this directory back-dates portably. */
function homeWithMarker(root, { sessionId = SID, ageMs = null } = {}) {
  const home = join(root, `home-${Math.random().toString(36).slice(2, 8)}`);
  mkdirSync(join(home, ".pi", "agent"), { recursive: true });
  const marker = join(home, ".pi", "agent", ".allow-main-edits");
  writeFileSync(marker, JSON.stringify({ session_id: sessionId, reason: "test", ts: new Date().toISOString() }) + "\n");
  if (ageMs !== null) {
    const t = (Date.now() - ageMs) / 1000;
    utimesSync(marker, t, t);
  }
  return home;
}

/** A COPY of the files the census needs, plus a SHIM classify-git.mjs that LOADS
 *  but is short — the exact `classifierLoaded = true` + inert-stub shape. Copies,
 *  not symlinks: Node realpaths a module URL, so a symlinked census would resolve
 *  HERE back to the real tree and never see the shim. `drops` names the exports the
 *  shim overrides to `undefined` (an explicit local export wins over `export *`). */
function shimTree(root, drops) {
  const tree = join(root, `shim-${drops.join("-").slice(0, 24)}`);
  const guard = join(tree, "extensions", "main-worktree-guard");
  mkdirSync(guard, { recursive: true });
  for (const f of ["index.ts", "module-load-hooks.mjs", "census-body-3243.mjs"]) {
    copyFileSync(join(HERE, f), join(guard, f));
  }
  try { symlinkSync(join(HERE, "..", "shared"), join(tree, "extensions", "shared"), "dir"); }
  catch { return { ok: false }; }
  const real = pathToFileURL(join(HERE, "classify-git.mjs")).href;
  writeFileSync(join(guard, "classify-git.mjs"),
    `export * from ${JSON.stringify(real)};\n` +
    drops.map((d) => `export const ${d} = undefined;\n`).join(""));
  return { ok: true, census: join(guard, "census-body-3243.mjs"), guard };
}

function runShimmed(shim, repo, args, env = {}) {
  const r = spawnSync(process.execPath, [shim.census, "--repo", repo, ...args], {
    encoding: "utf8",
    env: { ...process.env, PI_SESSION_ID: SID, ...env },
  });
  return { code: r.status, out: `${r.stdout ?? ""}${r.stderr ?? ""}` };
}

async function main() {
  const root = mkdtempSync(join(tmpdir(), "census-3243-"));
  try {
    const repo = fixtureRepo(root);
    const cleanHome = join(root, "clean-home");
    mkdirSync(cleanHome, { recursive: true });
    const baseline = join(root, "base.json");

    // ── A. HEALTHY: the census must still MEASURE, and prove its premises ──────
    await section("A. healthy guard — measures, and says so", () => {
      const a1 = runCensus(repo, ["--write", baseline], { HOME: cleanHome });
      expectTrue("A1 exit 0 (a measurement, not a refusal)", a1.code === 0, a1.out.slice(0, 400));
      expectTrue("A2 baseline artifact written", existsSync(baseline));
      expectTrue("A3 the canary was CAUGHT in the healthy run", /canary=CAUGHT/.test(a1.out), a1.out.slice(0, 400));
      expectTrue("A4 a real count was printed (not zero-of-zero)", /\d+ of \d+ committed \*\.sh REFUSED/.test(a1.out), a1.out.slice(0, 400));
      const a5 = runCensus(repo, ["--baseline", baseline], { HOME: cleanHome });
      expectTrue("A5 the pair still computes (exit 0)", a5.code === 0 && /POLARITY:/.test(a5.out), a5.out.slice(0, 400));
    });

    // ── B. P1-1: an ACTIVE marker is a refusal, and writes no artifact ─────────
    await section("B. P1-1 — an active file-based hatch", () => {
      const artifact = join(root, "hatched.json");
      const b1 = runCensus(repo, ["--write", artifact], { HOME: homeWithMarker(root) });
      expectTrue("B1 exit 2 (never 0)", b1.code === 2, b1.out.slice(0, 400));
      expectTrue("B2 the refusal names the hatch", /HATCHED/.test(b1.out), b1.out.slice(0, 400));
      expectTrue("B3 NO baseline was written", !existsSync(artifact));
    });

    // ── C. The other direction: inert markers must NOT refuse ──────────────────
    await section("C. P1-1 — a SIBLING session's marker is inert, not a hatch", () => {
      const c1 = runCensus(repo, ["--write", join(root, "sibling.json")], {
        HOME: homeWithMarker(root, { sessionId: "a-sibling-session" }),
      });
      expectTrue("C1 exit 0 — measures, does not refuse", c1.code === 0, c1.out.slice(0, 400));
      expectTrue("C2 the canary was CAUGHT under a sibling marker", /canary=CAUGHT/.test(c1.out), c1.out.slice(0, 400));
    });
    await section("C3. P1-1 — an EXPIRED marker does not over-block", () => {
      const c3 = runCensus(repo, ["--write", join(root, "expired.json")], {
        HOME: homeWithMarker(root, { ageMs: 60 * 60 * 1000 }),
      });
      expectTrue("C3 exit 0 — measures", c3.code === 0, c3.out.slice(0, 400));
    });

    // ── D. Between-legs drift: a marker minted BETWEEN legs must refuse to pair
    await section("D. P1-1 — the marker appears BETWEEN legs", () => {
      const driftHome = join(root, "drift-home");
      mkdirSync(driftHome, { recursive: true });
      const driftBase = join(root, "drift-base.json");
      const d0 = runCensus(repo, ["--write", driftBase], { HOME: driftHome });
      expectTrue("D0 leg 1 with no marker → exit 0", d0.code === 0, d0.out.slice(0, 300));
      mkdirSync(join(driftHome, ".pi", "agent"), { recursive: true });
      const marker = join(driftHome, ".pi", "agent", ".allow-main-edits");
      writeFileSync(marker, JSON.stringify({ session_id: "someone-else", ts: new Date().toISOString() }) + "\n");
      const t = (Date.now() - 3600_000) / 1000;
      utimesSync(marker, t, t); // EXPIRED: inert, but the CONDITIONS moved
      const d2 = runCensus(repo, ["--baseline", driftBase], { HOME: driftHome });
      expectTrue("D1 a marker added between legs is drift (exit 1, never 0 or 2)", d2.code === 1, d2.out.slice(0, 500));
      expectTrue("D2 the drift names the marker", /marker:/.test(d2.out), d2.out.slice(0, 500));
    });

    // ── E. A marker appearing/vanishing INSIDE one leg (cycle-2 P3-4) ─────────
    await section("E. P1-1 — the marker MOVES mid-leg", async () => {
      const slow = fixtureRepo(join(root, "slow"), { extras: 200 });
      const midHome = join(root, "mid-home");
      mkdirSync(midHome, { recursive: true });
      const out = join(root, "midleg.json");
      const child = spawn(process.execPath, [CENSUS, "--repo", slow, "--write", out], {
        env: { ...process.env, PI_SESSION_ID: SID, HOME: midHome },
        stdio: ["ignore", "pipe", "pipe"],
      });
      let outStr = "";
      let injected = false;
      const inject = () => {
        if (injected) return;
        injected = true;
        mkdirSync(join(midHome, ".pi", "agent"), { recursive: true });
        writeFileSync(join(midHome, ".pi", "agent", ".allow-main-edits"),
          JSON.stringify({ session_id: "a-sibling-session", ts: new Date().toISOString() }) + "\n");
      };
      // ⛔ INJECT ON THE GUARD'S OWN FIRST LINE, not on a timer: index.ts prints
      // `[main-worktree-guard] ✅ Loaded` during import, i.e. BEFORE the corpus
      // loop runs, so the mint lands mid-leg on any box. A bare timer was
      // measured skipping this case entirely when the leg finished first — a
      // vacuous pin (cycle-2 follow-up).
      const onData = (d) => { outStr += d; inject(); };
      child.stdout.on("data", onData);
      child.stderr.on("data", onData);
      const code = await new Promise((res) => child.on("close", res));
      // ⛔ SKIP ONLY WHEN MID-LEG CANNOT BE ESTABLISHED — never on the exit code.
      // Keying the skip on `code === 0` made this case VACUOUS under exactly the
      // mutation it exists to catch (disable the comparison → exit 0 → "skipped",
      // measured three runs in a row). What proves mid-leg is that the guard had
      // already announced itself (`Loaded`, printed during import, BEFORE the
      // corpus loop) and our mint therefore existed for the rest of the leg.
      if (!(injected && /Loaded/.test(outStr))) {
        skip++;
        console.log(`  ⏭  E skipped — could not establish that the mint landed mid-leg (injected=${injected})`);
      } else {
        expectTrue("E1 a mid-leg mint is exit 2", code === 2, outStr.slice(0, 500));
        expectTrue("E2 the refusal says the state MOVED", /MOVED mid-leg/.test(outStr), outStr.slice(0, 500));
        expectTrue("E3 NO artifact was written", !existsSync(out));
      }
    });

    // ── F. P1-2: the asserted EXPORT SURFACE, specifically (cycle-2 P2) ────────
    // The canary's own binding (`unresolvableDeleteTargets`) is LEFT INTACT here, so
    // the canary cannot explain the refusal: only the export assertion can.
    await section("F. P1-2 — classify-git loads but is short (#709 pair only)", () => {
      const shim = shimTree(root, ["extractWorkingTreeDiscards", "discardDestroysWip"]);
      if (!shim.ok) { skip++; console.log("  ⏭  F skipped — this platform cannot symlink ../shared into the copy"); return; }
      const out = join(root, "short709.json");
      const f1 = runShimmed(shim, repo, ["--write", out], { HOME: cleanHome });
      expectTrue("F1 exit 2 (never 0)", f1.code === 2, f1.out.slice(0, 500));
      expectTrue("F2 the refusal is the EXPORT SURFACE one, not the canary",
        /SHORT\/STALE/.test(f1.out) && /extractWorkingTreeDiscards/.test(f1.out), f1.out.slice(0, 600));
      expectTrue("F3 NO artifact was written", !existsSync(out));
    });

    // ── G. P1-2: the canary's own binding, i.e. the behavioural proof ──────────
    await section("G. P1-2 — classify-git loads but the canary's binding is dead", () => {
      const shim = shimTree(root, ["unresolvableDeleteTargets"]);
      if (!shim.ok) { skip++; console.log("  ⏭  G skipped — this platform cannot symlink ../shared into the copy"); return; }
      const out = join(root, "shortcanary.json");
      const g1 = runShimmed(shim, repo, ["--write", out], { HOME: cleanHome });
      expectTrue("G1 exit 2 (never 0)", g1.code === 2, g1.out.slice(0, 500));
      expectTrue("G2 NO artifact was written", !existsSync(out));
    });
  } catch (e) {
    expectTrue("the suite ran without throwing", false, String(e?.stack ?? e).slice(0, 400));
  } finally {
    try { rmSync(root, { recursive: true, force: true }); } catch { /* best-effort */ }
  }
}

await main();
console.log(`\n${fail === 0 ? "✅" : "❌"} test-census-3243: ${pass} passed, ${fail} failed, ${skip} skipped`);
process.exit(fail === 0 ? 0 : 1);
