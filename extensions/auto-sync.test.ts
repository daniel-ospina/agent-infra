/**
 * auto-sync.test.ts — state machine + session_start behavior for extensions/auto-sync.ts
 * Run: npx tsx extensions/auto-sync.test.ts   (from any agent-infra checkout)
 *
 * Uses real throwaway git repos (bare origin + clones) so the state machine is
 * exercised against genuine git semantics, not mocks.
 */
import { execSync, execFileSync, spawn } from "node:child_process";
import { existsSync, mkdtempSync, writeFileSync, rmSync, mkdirSync, readFileSync } from "node:fs";
import { tmpdir, homedir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { createHash } from "node:crypto";
import { ok, equal } from "node:assert/strict";

import autoSync, { syncState, aheadCount, behindCount, tryLosslessRecover, unmergedEntries, unmergedBanner, unmergedOp, stalenessBanner, stalenessThreshold, DEFAULT_STALE_COMMITS, shellQuoteSingle, displayPath, stageSetCode, currentBranch, pinMismatchLines, readManagedSkillsSetupStatus } from "./auto-sync.js";
import { repoKey, lockDir } from "./shared/branch-ownership.mjs";

// ⛔ `sync.sh` is resolved from the CHECKOUT, never from the working directory
// (#1509). A fleet child runs this suite with a cwd inside some other repo's
// lane worktree, where a cwd-relative `cat sync.sh` fails, the fixture
// assertions go red, and the suite's output replaces that child's answer — which
// is how a test fixture came to hijack every dispatch on this box.
function findSyncSh(): string {
  const candidates: string[] = [];
  const infra = process.env.AGENT_INFRA_PATH;
  if (infra) candidates.push(join(infra, "sync.sh"));
  for (let dir = process.cwd(); ; dir = dirname(dir)) {
    candidates.push(join(dir, "sync.sh"));
    if (dir === dirname(dir)) break;
  }
  for (let dir = dirname(fileURLToPath(import.meta.url)); ; dir = dirname(dir)) {
    candidates.push(join(dir, "sync.sh"));
    if (dir === dirname(dir)) break;
  }
  candidates.push(join(homedir(), "Documents", "GitHub", "agent-infra", "sync.sh"));
  for (const candidate of candidates) if (existsSync(candidate)) return candidate;
  throw new Error(`sync.sh not found — set AGENT_INFRA_PATH to an agent-infra checkout`);
}
const SYNC_SH = findSyncSh();
const syncShSource = (): string => readFileSync(SYNC_SH, "utf-8");

let passed = 0, failed = 0;
async function test(name: string, fn: () => void | Promise<void>) {
  try {
    await fn();
    passed++;
    console.log(`  ✅ ${name}`);
  } catch (err: any) {
    failed++;
    console.log(`  ❌ ${name}: ${err.message}`);
  }
}
function section(name: string) { console.log(`\n${name}:`); }

// ── Temp repo helpers ─────────────────────────────────────────────────────
const TMP_DIRS: string[] = [];
const PREV_AGENT_LOCKS_DIR = process.env.AGENT_LOCKS_DIR;
process.on("exit", () => {
  if (PREV_AGENT_LOCKS_DIR === undefined) delete process.env.AGENT_LOCKS_DIR;
  else process.env.AGENT_LOCKS_DIR = PREV_AGENT_LOCKS_DIR;
  for (const d of TMP_DIRS) rmSync(d, { recursive: true, force: true });
});

function tempDir(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  TMP_DIRS.push(dir);
  return dir;
}

// #4413 (split from #2833 Comment 1a): isolate repo locks into a per-run temp
// directory BEFORE any runSession() or tryLosslessRecover() call so this test
// suite never creates, modifies, or deletes live ~/.pi/agent/locks files.
const TEST_LOCKS_DIR = tempDir("auto-sync-locks-");
process.env.AGENT_LOCKS_DIR = TEST_LOCKS_DIR;
function git(repo: string, args: string): string {
  return execSync(`git -C "${repo}" ${args}`, { encoding: "utf-8" });
}
function makeBareOrigin(): string {
  const dir = tempDir("auto-sync-origin-");
  git(dir, "init --bare -b main -q");
  return dir;
}
function makeClone(origin: string): string {
  const dir = tempDir("auto-sync-clone-");
  execSync(`git clone -q "${origin}" "${dir}"`);
  return dir;
}
function commit(repo: string, msg: string, file = "file.txt"): string {
  git(repo, `config user.email test@auto-sync.local`);
  git(repo, `config user.name "auto-sync test"`);
  execSync(`echo change >> "${join(repo, file)}"`);
  git(repo, "add -A");
  git(repo, `commit -q -m "${msg}"`);
  return git(repo, "rev-parse HEAD").trim();
}
function writeStubSync(repo: string, marker: string) {
  writeFileSync(join(repo, "sync.sh"),
    `#!/bin/bash\nset -euo pipefail\ntouch "${marker}"\necho "==> sync complete"\n`,
    { mode: 0o755 });
}
function seededOrigin(): string {
  const o = makeBareOrigin();
  const s = makeClone(o);
  commit(s, "seed commit");
  git(s, "push -q origin main");
  return o;
}

/** #4149: a clone carrying the REAL `sync.sh` plus a stub farm (`pi-bootstrap/setup.sh`) that leaves a
 * marker, so a test can assert both what sync.sh SAID and whether the farm actually RAN — the two
 * facts the issue separates. The clone is BEHIND origin/main by one commit that touches `file.txt`.
 * The caller leaves the working tree exactly as it wants it (the blocking shape edits the INCOMING
 * file, which git refuses to overwrite; a clean one edits nothing) — no option is taken for that,
 * because a parameter no call site reads is a claim about the fixture that nothing keeps true.
 * `diverge` commits a DIFFERENT file locally, which leaves the tree dirty-free and makes the
 * fast-forward impossible for a second, distinct reason. */
function makeFarmFixture(opts: { diverge?: boolean } = {}): { repo: string; marker: string } {
  const origin = seededOrigin();
  const repo = makeClone(origin);
  const marker = join(repo, "FARM_RAN");
  mkdirSync(join(repo, "pi-bootstrap"), { recursive: true });
  writeFileSync(join(repo, "pi-bootstrap", "setup.sh"), `#!/bin/bash\ntouch "${marker}"\n`, { mode: 0o755 });
  writeFileSync(join(repo, "sync.sh"), syncShSource(), { mode: 0o755 });
  const pusher = makeClone(origin);
  commit(pusher, "remote ahead");
  git(pusher, "push -q origin main");
  if (opts.diverge) commit(repo, "local ahead", "sibling.txt");
  return { repo, marker };
}

/** #1661: a checkout in the exact stuck shape — unmerged stage-2/3 entries with
 * NO MERGE_HEAD (an abandoned conflict), so pull --ff-only refuses forever.
 * `keepMergeHead=true` leaves an ACTIVE merge in progress (for op detection). */
function makeStuckConflict(keepMergeHead = false): string {
  const origin = seededOrigin();
  const pusher = makeClone(origin);
  const repo = makeClone(origin); // both at seed BEFORE any push
  writeConflictSide(pusher, "theirs");
  git(pusher, "add -A");
  git(pusher, "commit -q -m theirs");
  git(pusher, "push -q origin main");
  writeConflictSide(repo, "ours");
  git(repo, "add -A");
  git(repo, "commit -q -m ours");
  git(repo, "fetch -q origin");
  try { git(repo, "merge origin/main"); } catch { /* expected conflict */ }
  // Drop MERGE_HEAD: the index-only stuck state the issue measured.
  if (!keepMergeHead) rmSync(join(repo, ".git", "MERGE_HEAD"), { force: true });
  return repo;
}

/** #1661 (review): a checkout that is BOTH behind origin/main AND has an
 * index-only stuck index. The plain stuck fixture above ends up DIVERGED, so a
 * missing session_start early return would not run sync.sh anyway — this
 * fixture is "behind", where mode=auto DOES run sync.sh, so it genuinely pins
 * the early return. Entries are injected with `update-index --index-info` (the
 * same leftover stage-1/2/3 shape, with no MERGE_HEAD) while HEAD stays an
 * ancestor of origin/main. */
function makeBehindStuckConflict(): string {
  const origin = seededOrigin();
  const repo = makeClone(origin);
  const pusher = makeClone(origin);
  commit(pusher, "remote ahead");
  git(pusher, "push -q origin main");
  git(repo, "fetch -q origin");
  const base = git(repo, "rev-parse HEAD:file.txt").trim();
  const ours = execFileSync("git", ["-C", repo, "hash-object", "-w", "--stdin"], { input: "ours\n", encoding: "utf-8" }).trim();
  const theirs = execFileSync("git", ["-C", repo, "hash-object", "-w", "--stdin"], { input: "theirs\n", encoding: "utf-8" }).trim();
  const info = `100644 ${base} 1\tfile.txt\n100644 ${ours} 2\tfile.txt\n100644 ${theirs} 3\tfile.txt\n`;
  execFileSync("git", ["-C", repo, "update-index", "--index-info"], { input: info, encoding: "utf-8" });
  return repo;
}

/** #1661 (review): a real `git am -3` conflict — stage-1/2/3 entries with the
 * `rebase-apply/applying` mode file `git am` writes (as opposed to
 * `rebase-apply/rebasing` for `rebase --apply`). Pins `unmergedOp` to "am"
 * rather than the old mislabel "rebase", whose `git rebase --continue` git
 * refuses while an am is in progress. */
function makeAmConflict(): string {
  const origin = seededOrigin();
  const patcher = makeClone(origin);
  const repo = makeClone(origin);
  git(patcher, "config user.email test@auto-sync.local");
  git(patcher, "config user.name \"auto-sync test\"");
  writeFileSync(join(patcher, "file.txt"), "change\npatch\n");
  git(patcher, "add -A");
  git(patcher, "commit -q -m patched");
  const patch = git(patcher, "format-patch -1 --stdout");
  git(repo, "config user.email test@auto-sync.local");
  git(repo, "config user.name \"auto-sync test\"");
  writeFileSync(join(repo, "0001-patch.patch"), patch);
  writeFileSync(join(repo, "file.txt"), "change\nours\n");
  git(repo, "add -A");
  git(repo, "commit -q -m ours");
  try { git(repo, "am -3 0001-patch.patch"); } catch { /* expected conflict */ }
  return repo;
}

/** Write DIFFERENT content to file.txt on each side (identical additions merge
 * cleanly in git, which would not produce the conflict this fixture needs). */
function writeConflictSide(repo: string, line: string): void {
  git(repo, "config user.email test@auto-sync.local");
  git(repo, "config user.name \"auto-sync test\"");
  writeFileSync(join(repo, "file.txt"), `change\n${line}\n`);
}

// ── session_start harness (fake pi + captured console.log) ────────────────
interface FakePi { on: (event: string, cb: () => Promise<void>) => void; }

async function runSession(infraPath: string, opts: { mode?: string; print?: boolean; env?: Record<string, string | undefined> } = {}): Promise<string[]> {
  const lines: string[] = [];
  const origLog = console.log;
  console.log = (msg?: unknown) => lines.push(String(msg));
  let startCb: (() => Promise<void>) | null = null;
  const pi: FakePi = { on: (event, cb) => { if (event === "session_start") startCb = cb; } };
  try {
    process.env.AGENT_INFRA_PATH = infraPath;
    if (opts.mode !== undefined) process.env.AGENT_SYNC_MODE = opts.mode;
    else delete process.env.AGENT_SYNC_MODE;
    delete process.env.PI_MODE;
    delete process.env.AGENT_SYNC_STALE_COMMITS;
    if (opts.print) process.env.PI_MODE = "print";
    for (const [k, v] of Object.entries(opts.env ?? {})) {
      if (v === undefined) delete process.env[k];
      else process.env[k] = v;
    }
    autoSync(pi as any);
    if (startCb) await startCb();
    return lines;
  } finally {
    console.log = origLog;
    delete process.env.AGENT_SYNC_STALE_COMMITS;
  }
}

async function runSessionNoConfig(): Promise<string[]> {
  const lines: string[] = [];
  const origLog = console.log;
  console.log = (msg?: unknown) => lines.push(String(msg));
  let startCb: (() => Promise<void>) | null = null;
  const pi: FakePi = { on: (event, cb) => { if (event === "session_start") startCb = cb; } };
  try {
    delete process.env.AGENT_INFRA_PATH;
    delete process.env.PI_MODE;
    autoSync(pi as any);
    if (startCb) await startCb();
    return lines;
  } finally {
    console.log = origLog;
  }
}

async function main() {
  // ── Repos for the four states (each state gets its OWN origin so later
  // pushes can't shift another fixture's origin/main) ──────────────────────
  section("setup");

  // current: clone at seed, nothing else
  const repoCurrent = makeClone(seededOrigin());

  // behind: local stays at seed, origin advances to B
  const originBehind = seededOrigin();
  const repoBehind = makeClone(originBehind);
  const pusher = makeClone(originBehind);
  commit(pusher, "remote commit B");
  git(pusher, "push -q origin main");

  // ahead: local commit B is unpushed
  const repoAhead = makeClone(seededOrigin());
  commit(repoAhead, "local unpushed commit");

  // diverged: local commit B + a different remote commit C
  const originDiverged = seededOrigin();
  const repoDiverged = makeClone(originDiverged);
  commit(repoDiverged, "local branch commit");
  const other = makeClone(originDiverged);
  commit(other, "remote branch commit C");
  git(other, "push -q origin main");

  // empty repo, no commits at all → rev-parse fails → must classify current
  const repoEmpty = tempDir("auto-sync-empty-");
  git(repoEmpty, "init -b main -q");
  // #203 stranded fixtures: a feature branch with a commit never on main,
  // working tree byte-identical to origin/main (the squash-merge residue case).
  // Each gets its own origin; the clone fetches so origin/main is current.
  function makeStranded(): { origin: string; repo: string } {
    const origin = seededOrigin();
    const repo = makeClone(origin);
    git(repo, "checkout -q -b stranded");
    commit(repo, "stranded branch commit");          // X: child of seed, tree = seed+1 line
    const pusher = makeClone(origin);
    commit(pusher, "remote main commit");            // B: child of seed, same tree shape
    git(pusher, "push -q origin main");
    git(repo, "fetch -q origin");
    return { origin, repo };
  }
  const strandedOk = makeStranded();
  const strandedRealChange = makeStranded();
  const strandedNewUntracked = makeStranded();
  const strandedIdenticalUntracked = makeStranded();
  // strandedIdenticalUntracked: main gains plan.md; the stranded clone carries
  // the SAME plan.md as an untracked file (lossless — removable).
  writeFileSync(join(strandedIdenticalUntracked.origin, "plan.md"), "plan\n");
  // write into the origin's main via its clone: push plan.md from a pusher clone
  {
    const o = strandedIdenticalUntracked.origin;
    const pp = makeClone(o);
    writeFileSync(join(pp, "plan.md"), "plan\n");
    git(pp, "add -A");
    // CI runners have no global git identity — set it locally before the raw
    // commit (the commit() helper does this; this path bypasses it).
    git(pp, "config user.email test@auto-sync.local");
    git(pp, "config user.name \"auto-sync test\"");
    git(pp, "commit -q -m 'add plan.md'");
    git(pp, "push -q origin main");
    git(strandedIdenticalUntracked.repo, "fetch -q origin");
    writeFileSync(join(strandedIdenticalUntracked.repo, "plan.md"), "plan\n"); // untracked, identical
  }
  // strandedRealChange: append a unique line → tree no longer matches origin/main
  execSync(`echo unique-work >> "${join(strandedRealChange.repo, "file.txt")}"`);
  // strandedNewUntracked: brand-new file not on main → keep
  writeFileSync(join(strandedNewUntracked.repo, "new-work.md"), "x\n");

  console.log("  fixtures ready");

  // ── syncState classification ─────────────────────────────────────────────
  section("syncState");
  await test("current → 'current'", () => {
    git(repoCurrent, "fetch origin --quiet");
    equal(syncState(repoCurrent), "current");
  });
  await test("behind → 'behind'", () => {
    git(repoBehind, "fetch origin --quiet");
    equal(syncState(repoBehind), "behind");
  });
  await test("ahead → 'ahead'", () => {
    git(repoAhead, "fetch origin --quiet");
    equal(syncState(repoAhead), "ahead");
  });
  await test("diverged → 'diverged'", () => {
    git(repoDiverged, "fetch origin --quiet");
    equal(syncState(repoDiverged), "diverged");
  });
  await test("empty repo (can't determine) → 'current' — don't act", () => {
    equal(syncState(repoEmpty), "current");
  });
  await test("aheadCount: behind = 0", () => {
    equal(aheadCount(repoBehind), 0);
  });
  await test("aheadCount: ahead ≥ 1", () => {
    ok(aheadCount(repoAhead) >= 1);
  });

  // ── session_start behavior ───────────────────────────────────────────────
  section("session_start");

  await test("current → silent", async () => {
    const lines = await runSession(repoCurrent);
    equal(lines.length, 0, `expected no output, got: ${lines.join("\n")}`);
  });

  await test("behind + warn → hint uses AGENT_INFRA_PATH, never ~/agent-infra", async () => {
    const lines = await runSession(repoBehind);
    ok(lines.some(l => l.includes(`cd "${repoBehind}" && ./sync.sh`)),
      `expected hint with real path, got: ${lines.join("\n")}`);
    ok(!lines.some(l => l.includes("~/agent-infra")), "must not reference ~/agent-infra");
  });

  await test("behind + auto → runs sync.sh (stub marker created), reports updated", async () => {
    const marker = join(repoBehind, "SYNC_RAN");
    writeStubSync(repoBehind, marker);
    const lines = await runSession(repoBehind, { mode: "auto" });
    ok(existsSync(marker), "sync.sh stub should have run");
    ok(lines.some(l => l.includes("agent-infra updated")),
      `expected update log, got: ${lines.join("\n")}`);
  });

  await test("ahead → reports unpushed commits + push hint, does NOT run sync.sh", async () => {
    const marker = join(repoAhead, "SYNC_RAN");
    writeStubSync(repoAhead, marker);
    const lines = await runSession(repoAhead, { mode: "auto" });
    ok(lines.some(l => l.includes("ahead of origin/main")),
      `expected ahead report, got: ${lines.join("\n")}`);
    ok(lines.some(l => l.includes(`push origin main`)), "expected push hint");
    ok(!existsSync(marker), "sync.sh must not run when ahead");
  });

  await test("diverged → status/log guidance + next step, does NOT run sync.sh", async () => {
    const marker = join(repoDiverged, "SYNC_RAN");
    writeStubSync(repoDiverged, marker);
    const lines = await runSession(repoDiverged, { mode: "auto" });
    ok(lines.some(l => l.includes("diverged")), `expected diverged warning, got: ${lines.join("\n")}`);
    ok(lines.some(l => l.includes("status")), `expected git status guidance, got: ${lines.join("\n")}`);
    ok(lines.some(l => l.includes("log --oneline --left-right")), "expected git log guidance");
    ok(lines.some(l => l.includes(`cd "${repoDiverged}" && ./sync.sh`)), "expected re-run hint");
    ok(!existsSync(marker), "sync.sh must not run when diverged");
  });

  await test("diverged + OFF MAIN → the remedy is branch-aware, not the inert plain command", async () => {
    const { repo, marker } = makeFarmFixture({ diverge: true });
    git(repo, "checkout -q -b feature/4149-diverged");
    const lines = await runSession(repo, { mode: "auto" });
    const joined = lines.join("\n");
    ok(joined.includes("diverged"), `expected the diverged warning, got: ${joined}`);
    // The DIVERGED arm is reachable in BOTH modes (`mutates` is mode-independent), and off main the
    // plain `./sync.sh` is inert: the #265 guard prints its notice, exits 0, and nothing is pulled or
    // farmed — #4149's false PASS, and this arm has no "auto could not run" line to correct it.
    ok(joined.includes('branch "feature/4149-diverged"'),
      `off main the diverged remedy MUST be branch-aware (plain ./sync.sh exits 0 doing nothing), got: ${joined}`);
    ok(joined.includes("git checkout main"), `must tell the reader to switch to main first, got: ${joined}`);
    ok(!existsSync(marker), "a diverged checkout must not run the farm");
  });

  await test("behind + auto: exit 0 carrying farm=NOT-RUN is NOT reported as updated", async () => {
    const origin = seededOrigin();
    const repo = makeClone(origin);
    const pusher = makeClone(origin);
    commit(pusher, "remote ahead");
    git(pusher, "push -q origin main");
    // #265's shape: sync.sh re-derives the branch AFTER `onMain` was read and declines — exit 0.
    writeFileSync(join(repo, "sync.sh"),
      `#!/bin/bash\nset -euo pipefail\necho "⏭️ sync.sh: checkout is not on main — refusing to pull (branch-ownership guard, #265)"\necho "   farm=NOT-RUN reason=not-on-main"\nexit 0\n`,
      { mode: 0o755 });
    const lines = await runSession(repo, { mode: "auto" });
    const joined = lines.join("\n");
    ok(!joined.includes("agent-infra updated"),
      `an exit-0 refusal must NOT be reported as an update — the false PASS #4149 names, got: ${joined}`);
    ok(joined.includes("reason=not-on-main"), `must surface the token sync.sh emitted, got: ${joined}`);
    ok(joined.includes("PRE-sync code"), `must state the consequence, got: ${joined}`);
  });

  // ── #203: tryLosslessRecover ─────────────────────────────
  section("tryLosslessRecover (#203)");
  await test("stranded branch + tree matching origin/main → recovered onto main", async () => {
    const { repo } = strandedOk;
    const r = tryLosslessRecover(repo);
    ok(r.recovered, `expected recovery, got: ${JSON.stringify(r)}`);
    equal(git(repo, "branch --show-current").trim(), "main", "must end on main");
    equal(git(repo, "rev-parse HEAD").trim(), git(repo, "rev-parse origin/main").trim(), "HEAD must equal origin/main");
  });
  await test("real uncommitted change → NOT recovered (lossless guard)", async () => {
    const r = tryLosslessRecover(strandedRealChange.repo);
    ok(!r.recovered, "must refuse recovery with real uncommitted work");
    ok(/differs from origin\/main/.test(r.reason ?? ""), `reason should name the guard, got: ${r.reason}`);
  });
  await test("untracked NEW file (not on main) → NOT recovered", async () => {
    const r = tryLosslessRecover(strandedNewUntracked.repo);
    ok(!r.recovered, "must refuse recovery when untracked work is not on main");
    ok(/not on origin\/main/.test(r.reason ?? ""), `reason should name the file, got: ${r.reason}`);
  });
  await test("untracked file identical to main → recovered (removed, restored by main)", async () => {
    const { repo } = strandedIdenticalUntracked;
    const r = tryLosslessRecover(repo);
    ok(r.recovered, `expected recovery, got: ${JSON.stringify(r)}`);
    equal(git(repo, "branch --show-current").trim(), "main");
    ok(existsSync(join(repo, "plan.md")), "plan.md restored by main after recovery");
  });
  await test("not diverged (current checkout) → NOT recovered", async () => {
    const r = tryLosslessRecover(repoCurrent);
    ok(!r.recovered, "must not touch a current checkout");
    ok(/not diverged/.test(r.reason ?? ""), `reason should say not diverged, got: ${r.reason}`);
  });
  await test("diverged session_start auto-recovers a stranded checkout (no guidance)", async () => {
    // NOTE: no stub sync.sh here — an untracked sync.sh is legitimately
    // "new work not on origin/main", so recovery would (correctly) refuse.
    // The recovery path fast-forwards itself and never reaches sync.sh.
    const s2 = makeStranded();
    const lines = await runSession(s2.repo, { mode: "auto" });
    ok(lines.some(l => l.includes("stranded checkout recovered")), `expected recovery log, got: ${lines.join("\n")}`);
    ok(!lines.some(l => l.includes("has diverged from origin/main")), "guidance must NOT print when recovered");
    equal(git(s2.repo, "branch --show-current").trim(), "main", "session must leave checkout on main");
    equal(git(s2.repo, "rev-parse HEAD").trim(), git(s2.repo, "rev-parse origin/main").trim(), "HEAD must equal origin/main");
  });

  await test("not configured (no AGENT_INFRA_PATH) → silent", async () => {
    const lines = await runSessionNoConfig();
    equal(lines.length, 0, `expected no output, got: ${lines.join("\n")}`);
  });

  // ── #265: repo-lock concurrency (branch-ownership serialization) ──────────
  section("#265 repo-lock concurrency");
  const lockDir265 = lockDir();
  mkdirSync(lockDir265, { recursive: true });
  const lockPathFor = (key: string) => join(lockDir265, `${createHash("sha1").update(key).digest("hex")}.lock`);

  await test("#4413 lock isolation: suite lockDir resolves to per-run temp dir, never live ~/.pi/agent/locks", () => {
    equal(lockDir265, TEST_LOCKS_DIR, `expected isolated lockDir ${TEST_LOCKS_DIR}, got ${lockDir265}`);
    ok(lockDir265 !== join(homedir(), ".pi", "agent", "locks"), "must never target live ~/.pi/agent/locks");
  });

  await test("foreign contention → session skips with warn (never force-switches)", async () => {
    const s = makeStranded();
    // A REAL live foreign pid holds the lock (spawn a sleeper, use its pid).
    const holder = spawn(process.execPath, ["-e", "setInterval(()=>{},1000)"]);
    try {
      writeFileSync(lockPathFor(repoKey(s.repo)), JSON.stringify({ pid: holder.pid, startedAt: Date.now() }));
      const lines = await runSession(s.repo, { mode: "auto" });
      ok(lines.some(l => l.includes("repo lock busy")),
        `expected skip-with-warn, got: ${lines.join("\n")}`);
      ok(!lines.some(l => l.includes("stranded checkout recovered")), "must NOT recover under contention");
      equal(git(s.repo, "branch --show-current").trim(), "stranded", "checkout must be untouched");
    } finally {
      holder.kill();
      rmSync(lockPathFor(repoKey(s.repo)), { force: true });
    }
  });

  await test("dead-pid stale lock → stolen, recovery proceeds", async () => {
    const s = makeStranded();
    const lp = lockPathFor(repoKey(s.repo));
    try {
      writeFileSync(lp, JSON.stringify({ pid: 4194303, startedAt: Date.now() - 60_000 }));
      const lines = await runSession(s.repo, { mode: "auto" });
      ok(lines.some(l => l.includes("stranded checkout recovered")),
        `expected recovery after stale-steal, got: ${lines.join("\n")}`);
      equal(git(s.repo, "branch --show-current").trim(), "main");
    } finally {
      rmSync(lp, { force: true });
    }
  });

  await test("same-pid re-entrant: session-held lock never self-skips recovery", async () => {
    const s = makeStranded();
    // Direct call without lockHeld acquires internally (single-actor path)…
    const r = tryLosslessRecover(s.repo);
    ok(r.recovered, `direct recovery must not self-skip, got: ${JSON.stringify(r)}`);
    equal(git(s.repo, "branch --show-current").trim(), "main");
  });

  await test("lock ops silent on the clean path (current-state session prints 0 lines)", async () => {
    const lines = await runSession(repoCurrent);
    equal(lines.length, 0, `expected no output, got: ${lines.join("\n")}`);
  });

  await test("sync.sh refuses to pull on a non-main branch (#265)", async () => {
    const o = seededOrigin();
    const repo = makeClone(o);
    git(repo, "checkout -q -b feature/xyz");
    const headBefore = git(repo, "rev-parse HEAD").trim();
    writeFileSync(join(repo, "sync.sh"), syncShSource(), { mode: 0o755 });
    const out = execSync(`bash "${join(repo, "sync.sh")}" 2>&1 || true`, { encoding: "utf-8" });
    ok(out.includes("refusing to pull"), `expected guard message, got: ${out}`);
    ok(out.includes("branch-ownership guard, #265"), `expected #265 reference, got: ${out}`);
    equal(git(repo, "rev-parse HEAD").trim(), headBefore, "HEAD must not move");
    equal(git(repo, "branch --show-current").trim(), "feature/xyz", "branch must not switch");
  });

  // ── #4149: a refused sync REPORTS the farm that did not run ─────────────
  section("#4149 a refused sync reports farm=NOT-RUN");

  await test("sync.sh: a dirty tracked file blocks the pull → loud block + token, and the farm did NOT run", async () => {
    const { repo, marker } = makeFarmFixture();
    // The local edit is on the SAME file the incoming commit touches, which is the shape that made
    // `git pull --ff-only` refuse on the cell (#4149) — a dirty file git cannot overwrite.
    writeFileSync(join(repo, "file.txt"), "change\nlocal edit\n");
    let out = "";
    let rc = 0;
    try { out = execSync(`bash "${join(repo, "sync.sh")}" 2>&1`, { encoding: "utf-8" }); }
    catch (e: any) { out = e.stdout?.toString() ?? ""; rc = e.status ?? 1; }
    ok(rc !== 0, `a dirty checkout must fail sync, got rc=${rc}: ${out}`);
    ok(out.includes("THE FARM DID NOT RUN"), `expected the loud banner, got: ${out}`);
    ok(/farm=NOT-RUN reason=dirty-checkout\b/.test(out), `expected the greppable token, got: ${out}`);
    ok(out.includes("M file.txt"), `expected the dirty path named, got: ${out}`);
    ok(!existsSync(marker), "the farm stub must NOT have run — that is the consequence the banner names");
  });

  await test("sync.sh: clean + behind → the farm RUNS and no NOT-RUN token is printed (non-vacuity control)", async () => {
    const { repo, marker } = makeFarmFixture();
    const out = execSync(`bash "${join(repo, "sync.sh")}" 2>&1`, { encoding: "utf-8" });
    ok(existsSync(marker), `the farm stub MUST run on a clean checkout, got: ${out}`);
    ok(!out.includes("farm=NOT-RUN"), `no refusal token on a successful sync, got: ${out}`);
  });

  await test("sync.sh: diverged is classified as diverged, NOT as a dirty checkout", async () => {
    const { repo } = makeFarmFixture({ diverge: true });
    let out = "";
    try { out = execSync(`bash "${join(repo, "sync.sh")}" 2>&1`, { encoding: "utf-8" }); }
    catch (e: any) { out = e.stdout?.toString() ?? ""; }
    ok(/farm=NOT-RUN reason=diverged\b/.test(out), `expected reason=diverged, got: ${out}`);
    ok(!out.includes("reason=dirty-checkout"), `a diverged checkout must not be reported dirty, got: ${out}`);
  });

  await test("sync.sh: DIVERGED + a dirty tracked file → still reason=diverged (the tree did not cause it)", async () => {
    const { repo, marker } = makeFarmFixture({ diverge: true });
    // ⛔ F1 (#4187 review P2): the ONLY diverged fixture is CLEAN by design (see makeFarmFixture), so
    // the row above — the one that NAMES R2, "a diverged checkout is not reported dirty" — was GREEN
    // with the defect present: hoisting the dirty arm above the ancestry probe reddened nothing.
    // Divergence holds INDEPENDENTLY of the tree and `git pull --ff-only` refuses on it FIRST, so an
    // edit to a file the incoming commits never touch must not claim the refusal. Pre-fix this printed
    // `reason=dirty-checkout` over a stash remedy that changed nothing — measured: after following it,
    // the re-run still said "fatal: Not possible to fast-forward, aborting."
    commit(repo, "a file the incoming commits never touch", "untouched.txt");
    writeFileSync(join(repo, "untouched.txt"), "change\nlocal edit\n");
    let out = "";
    let rc = 0;
    try { out = execSync(`bash "${join(repo, "sync.sh")}" 2>&1`, { encoding: "utf-8" }); }
    catch (e: any) { out = e.stdout?.toString() ?? ""; rc = e.status ?? 1; }
    ok(rc !== 0, `a diverged checkout must fail sync, got rc=${rc}: ${out}`);
    ok(/farm=NOT-RUN reason=diverged\b/.test(out), `divergence is the cause that acted, got: ${out}`);
    ok(!out.includes("reason=dirty-checkout"), `…so it must not be classified dirty, got: ${out}`);
    ok(!out.includes("PULL BLOCKED BY A DIRTY CHECKOUT"), `the HEADLINE is what a reader acts on, got: ${out}`);
    // …and the tree still belongs in the report as CONTEXT: the hoisted probe must not suppress it.
    ok(out.includes("M untouched.txt"), `the dirty path stays in the report as context, got: ${out}`);
    ok(!existsSync(marker), "nothing was pulled, so the farm must NOT have run");
  });

  await test("sync.sh: DIVERGED + an untracked collision → still reason=diverged, the collision stays CONTEXT", async () => {
    const { repo } = makeFarmFixture({ diverge: true });
    // The second half of F1: the untracked arm had the same precedence bug. A diverged checkout whose
    // pull is refused by BOTH causes must name the one that can be acted on (integration).
    const origin = git(repo, "remote get-url origin").trim();
    const pusher = makeClone(origin);
    commit(pusher, "incoming adds a path", "incoming.txt");
    git(pusher, "push -q origin main");
    writeFileSync(join(repo, "incoming.txt"), "my own untracked work\n");
    let out = "";
    let rc = 0;
    try { out = execSync(`bash "${join(repo, "sync.sh")}" 2>&1`, { encoding: "utf-8" }); }
    catch (e: any) { out = e.stdout?.toString() ?? ""; rc = e.status ?? 1; }
    ok(rc !== 0, `a diverged checkout must fail sync, got rc=${rc}: ${out}`);
    ok(/farm=NOT-RUN reason=diverged\b/.test(out), `divergence is the cause that acted, got: ${out}`);
    ok(!out.includes("reason=untracked-collision"), `it must not be classified as a collision, got: ${out}`);
    ok(out.includes("An incoming commit adds these paths"), `the second blocker stays as CONTEXT, got: ${out}`);
    ok(out.includes("incoming.txt"), `the colliding path must still be named, got: ${out}`);
  });

  await test("sync.sh: off main keeps exit 0 (#265) AND carries the NOT-RUN token", async () => {
    const { repo, marker } = makeFarmFixture();
    git(repo, "checkout -q -b feature/4149-token");
    const out = execSync(`bash "${join(repo, "sync.sh")}" 2>&1`, { encoding: "utf-8" });
    ok(/farm=NOT-RUN reason=not-on-main\b/.test(out), `expected the token, got: ${out}`);
    ok(!existsSync(marker), "the farm must not run off main — the token is the only honest report");
  });

  await test("session_start: auto mode off main never claims '✅ updated' over a farm that did not run", async () => {
    const origin = seededOrigin();
    const repo = makeClone(origin);
    const pusher = makeClone(origin);
    commit(pusher, "remote ahead");
    git(pusher, "push -q origin main");
    git(repo, "checkout -q -b feature/4149-offmain");
    const marker = join(repo, "SYNC_RAN");
    writeStubSync(repo, marker);
    const lines = await runSession(repo, { mode: "auto" });
    const joined = lines.join("\n");
    ok(!joined.includes("agent-infra updated"), `must NOT report success off main, got: ${joined}`);
    ok(joined.includes('branch "feature/4149-offmain"'), `must name the branch, got: ${joined}`);
    ok(joined.includes("auto mode could NOT run"), `must say auto could not act, got: ${joined}`);
    ok(!existsSync(marker), "sync.sh is inert off main — it must not be run as if it could help");
  });

  await test("sync.sh: a FAILED FETCH does not blame the working tree (the listing is CONTEXT, not a cause)", async () => {
    const { repo, marker } = makeFarmFixture();
    // A dirty tree AND a dead remote: the fetch fails for the network, so the report must not name
    // the edit as the thing that blocked it. Pre-fix this printed `Blocked by 1 modified tracked
    // file(s)` under a `FETCH FAILED` headline — a cause that never acted, and a remedy (stash the
    // edits) that could not unblock anything.
    writeFileSync(join(repo, "file.txt"), "change\nlocal edit\n");
    git(repo, `remote set-url origin "${join(repo, "no-such-remote")}"`);
    let out = "";
    let rc = 0;
    try { out = execSync(`bash "${join(repo, "sync.sh")}" 2>&1`, { encoding: "utf-8" }); }
    catch (e: any) { out = e.stdout?.toString() ?? ""; rc = e.status ?? 1; }
    ok(rc !== 0, `a failed fetch must fail sync, got rc=${rc}: ${out}`);
    ok(/farm=NOT-RUN reason=fetch-failed\b/.test(out), `expected reason=fetch-failed, got: ${out}`);
    ok(!out.includes("Blocked by"), `a fetch failure must not attribute the block to the tree, got: ${out}`);
    ok(out.includes("M file.txt"), `…but the tree still belongs in the report as context, got: ${out}`);
    ok(!existsSync(marker), "the farm stub must NOT have run — nothing was pulled");
  });

  await test("sync.sh: an incoming commit colliding with an UNTRACKED path → reason=untracked-collision, path named", async () => {
    const { repo, marker } = makeFarmFixture();
    // The SECOND refusal shape: git will not overwrite an untracked file an incoming commit adds
    // (`git-checkout(1)`: -f exists to proceed "even if there are untracked files in the way").
    // Pre-fix the classifier read `--untracked-files=no`, found nothing, and reported
    // `reason=pull-refused … dirty=0` — the value sync.sh's own comment calls "nothing blocked the
    // pull" — while never naming the blocking path.
    const origin = git(repo, "remote get-url origin").trim();
    const pusher = makeClone(origin);
    commit(pusher, "incoming adds a path", "incoming.txt");
    git(pusher, "push -q origin main");
    writeFileSync(join(repo, "incoming.txt"), "my own untracked work\n");
    let out = "";
    let rc = 0;
    try { out = execSync(`bash "${join(repo, "sync.sh")}" 2>&1`, { encoding: "utf-8" }); }
    catch (e: any) { out = e.stdout?.toString() ?? ""; rc = e.status ?? 1; }
    ok(rc !== 0, `an untracked collision must fail sync, got rc=${rc}: ${out}`);
    ok(/farm=NOT-RUN reason=untracked-collision\b/.test(out), `expected the collision token, got: ${out}`);
    // ⛔ ASSERT *OUR* LISTING, not the filename: git's own stderr already contains `incoming.txt` on
    // every refusal, so `includes("incoming.txt")` alone is satisfied by the pre-fix code and would
    // make this arm vacuous.
    ok(out.includes("An incoming commit adds these paths"), `the collision must be CLASSIFIED as one, got: ${out}`);
    ok(out.includes("incoming.txt"), `the blocking UNTRACKED path must be named, got: ${out}`);
    ok(!existsSync(marker), "nothing was pulled, so the farm must NOT have run");
  });

  await test("sync.sh: a tracked edit AND an untracked collision → dirty-checkout wins, both named", async () => {
    const { repo } = makeFarmFixture();
    const origin = git(repo, "remote get-url origin").trim();
    const pusher = makeClone(origin);
    commit(pusher, "incoming adds a path", "incoming.txt");
    git(pusher, "push -q origin main");
    writeFileSync(join(repo, "file.txt"), "change\nlocal edit\n");
    writeFileSync(join(repo, "incoming.txt"), "untracked\n");
    let out = "";
    try { out = execSync(`bash "${join(repo, "sync.sh")}" 2>&1`, { encoding: "utf-8" }); }
    catch (e: any) { out = e.stdout?.toString() ?? ""; }
    ok(/farm=NOT-RUN reason=dirty-checkout\b/.test(out), `tracked dirt stays the primary reason, got: ${out}`);
    // Same reason as above: only OUR listing proves the second blocker was reported as context.
    ok(out.includes("An incoming commit adds these paths"), `the untracked blocker must be reported as context, got: ${out}`);
    ok(out.includes("incoming.txt"), `the untracked blocker must be named, got: ${out}`);
  });

  await test("sync.sh: an UNREADABLE working tree reports dirty=UNKNOWN, never dirty=0 (R3)", async () => {
    const { repo, marker } = makeFarmFixture();
    // ⛔ F2 (#4187 review P2): R3 had NO arm at all. The mutant `s/dirty=""; n=UNKNOWN/\ndirty=""; n=0/`
    // — restoring precisely the value sync.sh's own comment calls "the value a reader takes as
    // 'nothing blocked the pull'" — kept the whole suite GREEN. A corrupt `.git/index` is the reachable
    // shape: `git status` fails, so no count exists and the report may not invent one. (This is why the
    // report is asserted by its PROPERTIES — banner, dirty=UNKNOWN, the unreadable sentence — and not by
    // a `reason=` token: which refusal path a corrupt index lands on is git's business, and it changed
    // between `fetch` and `pull` across git versions.)
    writeFileSync(join(repo, ".git", "index"), "CORRUPTED\x00not a git index\n");
    let out = "";
    let rc = 0;
    try { out = execSync(`bash "${join(repo, "sync.sh")}" 2>&1`, { encoding: "utf-8" }); }
    catch (e: any) { out = e.stdout?.toString() ?? ""; rc = e.status ?? 1; }
    ok(rc !== 0, `an unreadable tree must fail sync, got rc=${rc}: ${out}`);
    ok(out.includes("THE FARM DID NOT RUN"), `expected the loud banner, got: ${out}`);
    ok(out.includes("farm=NOT-RUN"), `expected the greppable token, got: ${out}`);
    ok(/dirty=UNKNOWN\b/.test(out), `an unreadable tree must report dirty=UNKNOWN, got: ${out}`);
    ok(!/dirty=0\b/.test(out), `dirty=0 means "nothing blocked the pull" — it must never stand in for an unreadable tree, got: ${out}`);
    ok(out.includes("could not be read"), `the report must SAY the tree was unreadable, got: ${out}`);
    ok(!existsSync(marker), "nothing was pulled, so the farm must NOT have run");
  });

  await test("sync.sh: a git-level refusal on a CLEAN tree → reason=pull-refused, no tree state invented", async () => {
    const { repo, marker } = makeFarmFixture();
    // ⛔ F2's second half: `reason=pull-refused` was asserted by NOTHING (`grep -c pull-refused` in this
    // suite → 0), so the arm could be folded into `diverged` and every row stayed green. It is the
    // DEFENSIVE arm and it is genuinely reachable: a concurrent process holding the repo (the lock a
    // live lane leaves behind — this fleet's own common case) makes `git pull` exit non-zero while the
    // checkout is BEHIND, CLEAN and collision-free, so no arm above fires. The contrast with the arm
    // above is the point: `dirty=0` is the RIGHT answer here and the wrong answer there.
    writeFileSync(join(repo, ".git", "index.lock"), "");
    let out = "";
    let rc = 0;
    try { out = execSync(`bash "${join(repo, "sync.sh")}" 2>&1`, { encoding: "utf-8" }); }
    catch (e: any) { out = e.stdout?.toString() ?? ""; rc = e.status ?? 1; }
    ok(rc !== 0, `a refused pull must fail sync, got rc=${rc}: ${out}`);
    ok(/farm=NOT-RUN reason=pull-refused\b/.test(out), `expected the defensive token, got: ${out}`);
    ok(/dirty=0\b/.test(out), `a readable, clean tree genuinely counts 0 — that is the contrast, got: ${out}`);
    ok(out.includes("neither a modified tracked file nor an untracked collision was found"),
      `the arm must say no tree state was classified, got: ${out}`);
    ok(!existsSync(marker), "nothing was pulled, so the farm must NOT have run");
  });

  // ── #1661: stuck-index + staleness signals ──────────────────────────────
  section("#1661 stuck index + staleness signal");

  await test("unmergedEntries: clean checkout → []", () => {
    equal(unmergedEntries(repoCurrent).length, 0);
  });

  await test("unmergedEntries: index-only conflict (no MERGE_HEAD) → names the path", () => {
    const stuck = makeStuckConflict();
    equal(existsSync(join(stuck, ".git", "MERGE_HEAD")), false, "fixture must have no MERGE_HEAD");
    const entries = unmergedEntries(stuck);
    ok(entries.length >= 1, `expected unmerged entries, got ${JSON.stringify(entries)}`);
    ok(entries.some((e) => e.path === "file.txt"), `expected file.txt, got ${JSON.stringify(entries)}`);
  });

  await test("unmergedBanner: empty for a clean index, names paths + remedy otherwise", () => {
    equal(unmergedBanner(repoCurrent, []).length, 0);
    const lines = unmergedBanner(repoCurrent, [{ path: "docs/x.md", detail: "UU" }]);
    ok(lines.some((l) => l.includes("STUCK MERGE CONFLICT")), "must be loud");
    ok(lines.some((l) => l.includes("docs/x.md")), "must name the path");
    ok(lines.some((l) => l.includes("checkout --theirs")), "must give the one-line remedy");
  });

  await test("displayPath: control characters are escaped, never emitted raw (#1664 review)", () => {
    equal(displayPath("evil\n[auto-sync] rm -rf /"), "evil\\n[auto-sync] rm -rf /");
    equal(displayPath("a\tb"), "a\\tb");
    equal(displayPath("a\u001bb"), "a\\u001bb");
    equal(displayPath("plain/path.txt"), "plain/path.txt");
  });

  await test("unmergedBanner: a newline in a path cannot forge banner lines (#1664 review)", () => {
    // A git filename may contain a newline. Printed raw it terminates the line,
    // so the path forges extra `[auto-sync] …` lines indistinguishable from the
    // remedy lines the banner tells the reader to run (message injection).
    const forged = "ok.md\n[auto-sync]      git -C '/r' rm -rf ~/IMPORTANT  [UU]";
    const lines = unmergedBanner("/r", [{ path: forged, detail: "UU" }]);
    ok(lines.some((l) => l.includes("unmerged path(s)")), `expected the entry list, got: ${JSON.stringify(lines)}`);
    ok(lines.every((l) => !l.includes("\n")),
      `one banner line per array element — a path must not forge extra lines: ${JSON.stringify(lines)}`);
  });

  await test("stuck index → session prints banner, runs NO sync.sh (never pulls)", async () => {
    const stuck = makeStuckConflict();
    const marker = join(stuck, "SYNC_RAN");
    writeStubSync(stuck, marker);
    const headBefore = git(stuck, "rev-parse HEAD").trim();
    const lines = await runSession(stuck, { mode: "auto" });
    ok(lines.some((l) => l.includes("STUCK MERGE CONFLICT")), `expected stuck banner, got: ${lines.join("\n")}`);
    ok(lines.some((l) => l.includes("file.txt")), "banner must name the unmerged path");
    ok(lines.some((l) => l.includes("checkout --theirs")), "banner must carry the remedy");
    ok(!existsSync(marker), "sync.sh must NOT run with a stuck index");
    equal(git(stuck, "rev-parse HEAD").trim(), headBefore, "HEAD must not move");
  });

  await test("stuck index in PRINT mode → banner still surfaces (no silent sub-agent)", async () => {
    const stuck = makeStuckConflict();
    const lines = await runSession(stuck, { print: true });
    ok(lines.some((l) => l.includes("STUCK MERGE CONFLICT")), `print mode must not swallow it, got: ${lines.join("\n")}`);
  });

  await test("sync.sh exits 1 on a stuck index and names the paths + remedy", () => {
    const stuck = makeStuckConflict();
    writeFileSync(join(stuck, "sync.sh"), syncShSource(), { mode: 0o755 });
    let code = 0;
    let out = "";
    try {
      out = execSync(`bash "${join(stuck, "sync.sh")}" 2>&1`, { encoding: "utf-8" });
    } catch (e: any) {
      code = e.status ?? 0;
      out = String(e.stdout ?? e.message);
    }
    equal(code, 1, `expected non-zero exit, got ${code}; output: ${out}`);
    ok(out.includes("STUCK MERGE CONFLICT"), `expected loud banner, got: ${out}`);
    ok(out.includes("file.txt"), `expected the unmerged path, got: ${out}`);
    ok(out.includes("checkout --theirs"), `expected the remedy, got: ${out}`);
  });

  await test("sync.sh: a newline in an unmerged path cannot forge banner lines (#1664 review)", () => {
    const origin = seededOrigin();
    const repo = makeClone(origin);
    const pusher = makeClone(origin);
    const evil = "evil\n[auto-sync]      FORGED";
    git(pusher, "config user.email test@auto-sync.local");
    git(pusher, "config user.name \"auto-sync test\"");
    writeFileSync(join(pusher, evil), "theirs\n");
    git(pusher, "add -A");
    git(pusher, "commit -q -m theirs");
    git(pusher, "push -q origin main");
    git(repo, "config user.email test@auto-sync.local");
    git(repo, "config user.name \"auto-sync test\"");
    writeFileSync(join(repo, evil), "ours\n");
    git(repo, "add -A");
    git(repo, "commit -q -m ours");
    git(repo, "fetch -q origin");
    try { git(repo, "merge origin/main"); } catch { /* expected conflict */ }
    ok(git(repo, "ls-files -u").trim().length > 0, "fixture must have an unmerged newline path");
    writeFileSync(join(repo, "sync.sh"), syncShSource(), { mode: 0o755 });
    let out = "";
    try { out = execSync(`bash "${join(repo, "sync.sh")}" 2>&1`, { encoding: "utf-8" }); }
    catch (e: any) { out = String(e.stdout ?? e.message); }
    // git C-quotes the path on non-`-z` output, so the newline shows as `\n` and
    // the forged text stays INSIDE one line — it must never start one.
    ok(!/^\[auto-sync\]      FORGED/m.test(out), `a path must not start a forged banner line: ${out}`);
    ok(out.includes("FORGED"), `the path itself must still be shown: ${out}`);
  });

  await test("unmergedEntries: benign rename whose old name starts with an unmerged code → no phantom (#1661 review)", () => {
    const origin = seededOrigin();
    const repo = makeClone(origin);
    // "AU"THORS: the old naive parser read the rename's extra original-path
    // record as `XY PATH` and fabricated an unmerged entry "HORS".
    // CI runners have no global git identity — set it locally before the raw
    // commit (the commit() helper does this; this path bypasses it).
    git(repo, "config user.email test@auto-sync.local");
    git(repo, "config user.name \"auto-sync test\"");
    writeFileSync(join(repo, "AUTHORS"), "authors\n");
    git(repo, "add AUTHORS");
    git(repo, "commit -q -m authors");
    git(repo, "mv AUTHORS README.md");
    equal(git(repo, "ls-files -u").trim(), "", "fixture must have a clean index");
    const entries = unmergedEntries(repo);
    equal(entries.length, 0, `a plain rename must not read as unmerged: ${JSON.stringify(entries)}`);
  });

  await test("unmergedOp: active merge → 'merge'; abandoned conflict → 'index-only'", () => {
    const merging = makeStuckConflict(true);
    equal(existsSync(join(merging, ".git", "MERGE_HEAD")), true, "fixture must keep MERGE_HEAD");
    equal(unmergedOp(merging), "merge");
    equal(unmergedOp(makeStuckConflict()), "index-only");
  });

  await test("unmergedBanner: a live merge never claims 'no MERGE_HEAD' and points at merge --abort", () => {
    const lines = unmergedBanner("/repo", [{ path: "file.txt", detail: "UU" }], "merge");
    ok(lines.some((l) => l.includes("MERGE IN PROGRESS")), `expected in-progress wording: ${lines.join("\n")}`);
    ok(!lines.some((l) => l.includes("no MERGE_HEAD")), "must not assert no MERGE_HEAD for a live merge");
    ok(lines.some((l) => l.includes("merge --abort")), "must offer the abort");
    ok(!lines.some((l) => l.includes("STUCK MERGE CONFLICT")), "must not use the index-only banner");
  });

  await test("unmergedBanner: a live rebase never recommends --theirs (rebase inverts it)", () => {
    const lines = unmergedBanner("/repo", [{ path: "f.txt", detail: "UU" }], "rebase");
    ok(lines.some((l) => l.includes("REBASE IN PROGRESS")), `expected rebase wording: ${lines.join("\n")}`);
    ok(!lines.some((l) => l.includes("checkout --theirs")), "rebase inverts --ours/--theirs — a blanket --theirs is unsafe");
    ok(lines.some((l) => l.includes("rebase --abort")), "must offer the abort");
    ok(lines.some((l) => l.includes("rebase --continue")), "must offer the finish");
  });

  await test("unmergedOp: a `git am -3` conflict is 'am', not 'rebase' (#1661 review)", () => {
    const am = makeAmConflict();
    ok(existsSync(join(am, ".git", "rebase-apply", "applying")), "fixture must leave the am mode file");
    ok(unmergedEntries(am).length > 0, "fixture must have unmerged entries");
    equal(unmergedOp(am), "am");
    const lines = unmergedBanner(am, unmergedEntries(am), unmergedOp(am));
    ok(lines.some((l) => l.includes("AM IN PROGRESS")), `expected am wording: ${lines.join("\n")}`);
    ok(lines.some((l) => l.includes("am --continue")), `must offer \`git am --continue\`: ${lines.join("\n")}`);
    ok(lines.some((l) => l.includes("am --abort")), `must offer \`git am --abort\`: ${lines.join("\n")}`);
    ok(!lines.some((l) => l.includes("rebase")), `must not mislabel an am conflict as a rebase: ${lines.join("\n")}`);
  });

  await test("sync.sh in a git-am conflict → names am, not rebase, exits 1", () => {
    const am = makeAmConflict();
    writeFileSync(join(am, "sync.sh"), syncShSource(), { mode: 0o755 });
    let code = 0;
    let out = "";
    try {
      out = execSync(`bash "${join(am, "sync.sh")}" 2>&1`, { encoding: "utf-8" });
    } catch (e: any) {
      code = e.status ?? 0;
      out = String(e.stdout ?? e.message);
    }
    equal(code, 1, `expected non-zero exit, got ${code}; output: ${out}`);
    ok(out.includes("am IN PROGRESS"), `expected am wording, got: ${out}`);
    ok(out.includes("am --abort"), `expected the am abort, got: ${out}`);
    ok(!out.includes("rebase IN PROGRESS"), `must not mislabel an am conflict as a rebase: ${out}`);
  });

  await test("unmergedBanner: only a rebase claims the --ours/--theirs inversion (#1661 review)", () => {
    const rebase = unmergedBanner("/r", [{ path: "f", detail: "UU" }], "rebase");
    ok(rebase.some((l) => l.includes("inverts --ours/--theirs")), `rebase DOES invert: ${rebase.join("\n")}`);
    for (const op of ["merge", "cherry-pick", "revert", "am"] as const) {
      const lines = unmergedBanner("/r", [{ path: "f", detail: "UU" }], op);
      ok(!lines.some((l) => l.includes("inverts --ours/--theirs")), `${op} does NOT invert — must not claim it does: ${lines.join("\n")}`);
      ok(lines.some((l) => l.includes("--ours is your current branch")), `${op} must state the merge convention: ${lines.join("\n")}`);
    }
    // #1661 (review): for `revert`, --theirs is the pre-revert state (the
    // reverted commit is the merge BASE, so --theirs is its parent), NOT the
    // reverted commit itself.
    const rev = unmergedBanner("/r", [{ path: "f", detail: "UU" }], "revert");
    ok(rev.some((l) => l.includes("the state before the reverted commit")), `revert --theirs is the pre-revert state: ${rev.join("\n")}`);
    ok(!rev.some((l) => l.includes("--theirs is the reverted commit")), `must not call --theirs "the reverted commit" (it is its parent): ${rev.join("\n")}`);
  });

  await test("unmergedBanner: a shell-metacharacter path is single-quoted in the printed remedy (#1661 review)", () => {
    // A legal git pathname may contain `"`, `;`, `$` and `#`. The banner prints
    // an executable command, so the path must be quoted for the SHELL — double
    // quotes are not quoting when the path can close them.
    const marker = join(tempDir("auto-sync-inject-"), "PWNED");
    const evil = `a"; touch "${marker}"; #`;
    const line = unmergedBanner("/r", [{ path: evil, detail: "UU" }]).find((l) => l.includes("checkout --theirs"));
    ok(line, "UU must carry a --theirs remedy");
    const cmd = line!.slice(line!.indexOf("git -C"));
    // Execute the emitted command with a no-op `git` shim first on PATH: the
    // ONLY thing that can create the marker is injected shell.
    const shim = tempDir("auto-sync-shim-");
    writeFileSync(join(shim, "git"), "#!/bin/bash\nexit 0\n", { mode: 0o755 });
    execFileSync("bash", ["-c", cmd], { env: { ...process.env, PATH: `${shim}:${process.env.PATH}` }, stdio: "pipe" });
    ok(!existsSync(marker), `emitted remedy executed injected shell: ${cmd}`);
  });

  await test("unmergedBanner: remedy matches the conflict code (no side that does not exist)", () => {
    const ud = unmergedBanner("/r", [{ path: "f", detail: "UD" }]);
    ok(ud.some((l) => l.includes("checkout --ours")), `UD has stage 2 only → --ours: ${ud.join("\n")}`);
    ok(!ud.some((l) => l.includes("checkout --theirs")), "UD has no stage 3 → --theirs would error");
    const dd = unmergedBanner("/r", [{ path: "f", detail: "DD" }]);
    ok(dd.some((l) => l.includes(`git -C ${shellQuoteSingle("/r")} rm ${shellQuoteSingle("f")}`)), `DD has neither side → git rm: ${dd.join("\n")}`);
    ok(!dd.some((l) => l.includes("checkout")), "DD has no stage 2/3 → no checkout");
  });

  await test("stageSetCode: full index-stage set → porcelain conflict code (#1661 review)", () => {
    // The ls-files fallback vocabulary. Verified against live git: a both-sides
    // UU conflict writes stages 1,2,3; AU/UA are stage 2/3 only; DD is stage 1.
    equal(stageSetCode([1]), "DD");
    equal(stageSetCode([2]), "AU");
    equal(stageSetCode([3]), "UA");
    equal(stageSetCode([1, 2]), "UD");
    equal(stageSetCode([1, 3]), "DU");
    equal(stageSetCode([2, 3]), "AA");
    equal(stageSetCode([3, 1, 2]), "UU", "order must not matter");
    equal(stageSetCode([]), undefined);
  });

  await test("unmergedBanner: a bare `stage 1` detail never recommends `git rm` (#1661 review)", () => {
    // Stage 1 exists in UU/UD/DU/AA as well as DD, so a lone "stage 1" cannot
    // prove the path is base-only — the old fallback said "base-only entry:
    // git rm", which on a UU conflict destroys a side the user still wants.
    const lines = unmergedBanner("/r", [{ path: "f.txt", detail: "stage 1" }]);
    ok(!lines.some((l) => l.includes(" rm ")), `a lone stage 1 cannot prove base-only: ${lines.join("\n")}`);
  });

  await test("unmergedEntries: porcelain failure (ENOBUFS) falls back to the REAL code, not `git rm` (#1661 review)", () => {
    // A real index-only both-sides conflict (stages 1/2/3). Then blow past
    // `git status --porcelain -z`'s 1 MiB maxBuffer with long untracked names,
    // so the porcelain pass throws and `git ls-files -u` is the only source.
    const origin = seededOrigin();
    const repo = makeClone(origin);
    const base = git(repo, "rev-parse HEAD:file.txt").trim();
    const ours = execFileSync("git", ["-C", repo, "hash-object", "-w", "--stdin"], { input: "ours\n", encoding: "utf-8" }).trim();
    const theirs = execFileSync("git", ["-C", repo, "hash-object", "-w", "--stdin"], { input: "theirs\n", encoding: "utf-8" }).trim();
    execFileSync("git", ["-C", repo, "update-index", "--index-info"], {
      input: `100644 ${base} 1\tfile.txt\n100644 ${ours} 2\tfile.txt\n100644 ${theirs} 3\tfile.txt\n`,
      encoding: "utf-8",
    });
    git(repo, "config status.showUntrackedFiles all");
    const long = "x".repeat(230);
    for (let i = 0; i < 5000; i++) writeFileSync(join(repo, long + i), "");
    let porcelainFailed = false;
    try { execFileSync("git", ["-C", repo, "status", "--porcelain", "-z"], { encoding: "utf-8", timeout: 15_000 }); }
    catch { porcelainFailed = true; }
    ok(porcelainFailed, "fixture must make the porcelain source throw (ENOBUFS)");
    const entries = unmergedEntries(repo);
    equal(entries.length, 1, `expected one unmerged path, got ${JSON.stringify(entries)}`);
    equal(entries[0].detail, "UU", `stages 1+2+3 is a both-sides conflict, got "${entries[0].detail}"`);
    const remedy = unmergedBanner(repo, entries).filter((l) => l.includes("git -C"));
    ok(remedy.some((l) => l.includes("checkout --theirs")), `UU must offer --theirs: ${remedy.join("\n")}`);
    ok(!remedy.some((l) => l.includes(" rm ")), `must NOT recommend git rm on a both-sides conflict: ${remedy.join("\n")}`);
  });

  await test("stuck index ALSO behind (mode auto) → early return keeps sync.sh from running (#1661 review)", async () => {
    const stuck = makeBehindStuckConflict();
    equal(syncState(stuck), "behind", "fixture must be behind, not diverged");
    ok(unmergedEntries(stuck).length > 0, "fixture must have a stuck index");
    const marker = join(stuck, "SYNC_RAN");
    writeStubSync(stuck, marker);
    const headBefore = git(stuck, "rev-parse HEAD").trim();
    const lines = await runSession(stuck, { mode: "auto" });
    ok(lines.some((l) => l.includes("STUCK MERGE CONFLICT")), `expected stuck banner, got: ${lines.join("\n")}`);
    ok(!existsSync(marker), "sync.sh MUST NOT run on a stuck index even when behind + auto");
    equal(git(stuck, "rev-parse HEAD").trim(), headBefore, "HEAD must not move");
  });

  await test("sync.sh in an active merge → names the merge, not the index-only diagnosis, exits 1", () => {
    const merging = makeStuckConflict(true);
    writeFileSync(join(merging, "sync.sh"), syncShSource(), { mode: 0o755 });
    let code = 0;
    let out = "";
    try {
      out = execSync(`bash "${join(merging, "sync.sh")}" 2>&1`, { encoding: "utf-8" });
    } catch (e: any) {
      code = e.status ?? 0;
      out = String(e.stdout ?? e.message);
    }
    equal(code, 1, `expected non-zero exit, got ${code}; output: ${out}`);
    ok(out.includes("merge IN PROGRESS"), `expected in-progress wording, got: ${out}`);
    ok(out.includes("merge --abort"), `expected the abort, got: ${out}`);
    ok(!out.includes("index-only stuck state"), `must not mislabel a live merge: ${out}`);
  });

  await test("session_start: an active merge is reported as in-progress, not 'STUCK ... no MERGE_HEAD' (#1661 review)", async () => {
    const merging = makeStuckConflict(true);
    const lines = await runSession(merging, { print: true });
    ok(lines.some((l) => l.includes("MERGE IN PROGRESS")), `expected in-progress wording: ${lines.join("\n")}`);
    ok(!lines.some((l) => l.includes("no MERGE_HEAD")), "must not assert no MERGE_HEAD for a live merge");
    ok(!lines.some((l) => l.includes("STUCK MERGE CONFLICT")), "must not mislabel a live merge as the index-only state");
  });

  await test("stalenessBanner: quiet below threshold, loud above", () => {
    equal(stalenessBanner(repoCurrent, DEFAULT_STALE_COMMITS - 1, DEFAULT_STALE_COMMITS).length, 0);
    const lines = stalenessBanner(repoCurrent, 1155, DEFAULT_STALE_COMMITS);
    ok(lines.some((l) => l.includes("1155 commits behind origin/main")), `expected the count, got: ${lines.join("\n")}`);
    ok(lines.some((l) => l.includes("./sync.sh")), "must carry the sync hint");
  });

  // #1664 review: the banner's remedy must not be INERT. sync.sh's
  // branch-ownership guard refuses off main and exits 0 (branch-ownership.mjs
  // / sync.sh, #265), so on a feature branch the default `./sync.sh` line
  // hands the reader a command that does nothing — the same
  // banner-contradicts-behaviour shape this banner was rewritten to remove.
  await test("stalenessBanner: a non-main checkout is told to switch, not handed sync.sh's no-op (#1663)", () => {
    const o = seededOrigin();
    const repo = makeClone(o);
    git(repo, "checkout -q -b feature-x");
    equal(currentBranch(repo), "feature-x", "fixture must be off main");
    const lines = stalenessBanner(repo, 1155, DEFAULT_STALE_COMMITS);
    ok(lines.some((l) => l.includes('branch "feature-x"')), `must name the branch, got: ${lines.join("\n")}`);
    ok(lines.some((l) => l.includes("git checkout main")), `must name the extra step, got: ${lines.join("\n")}`);
    ok(!lines.some((l) => l === `[auto-sync]    Sync: cd "${repo}" && ./sync.sh`),
      `must not present the inert remedy verbatim: ${lines.join("\n")}`);

    // …and on main nothing is added: the plain remedy is the one that works.
    const onMain = makeClone(o);
    equal(currentBranch(onMain), "main", "fixture must be on main");
    const mainLines = stalenessBanner(onMain, 1155, DEFAULT_STALE_COMMITS);
    ok(mainLines.some((l) => l === `[auto-sync]    Sync: cd "${onMain}" && ./sync.sh`),
      `main keeps the plain remedy: ${mainLines.join("\n")}`);
    ok(!mainLines.some((l) => l.includes("not main")), `no warning on main: ${mainLines.join("\n")}`);
  });

  // #1664 review: a branch whose removal would fail no test. Every arm of
  // `unmergedOp`'s marker chain must be named rather than folded into the
  // abandoned-index-only wording — a rebase mislabelled "index-only" is
  // advised `git rm`/`--theirs`, and a rebase INVERTS --ours/--theirs, so that
  // advice discards the side the user still wants.
  await test("unmergedOp: rebase/rebase --apply/cherry-pick/revert markers are named, never 'index-only'", () => {
    const cases: Array<[string, string, (r: string) => void, string]> = [
      ["rebase-merge", "rebase --merge", (r) => mkdirSync(join(r, ".git", "rebase-merge")), "rebase"],
      ["rebase-apply", "rebase --apply", (r) => mkdirSync(join(r, ".git", "rebase-apply")), "rebase"],
      ["CHERRY_PICK_HEAD", "cherry-pick", (r) => writeFileSync(join(r, ".git", "CHERRY_PICK_HEAD"), ""), "cherry-pick"],
      ["REVERT_HEAD", "revert", (r) => writeFileSync(join(r, ".git", "REVERT_HEAD"), ""), "revert"],
    ];
    for (const [marker, label, create, want] of cases) {
      const repo = makeStuckConflict();
      equal(unmergedOp(repo), "index-only", `${label}: fixture must start index-only (no marker yet)`);
      create(repo);
      equal(unmergedOp(repo), want, `${marker} must be detected as '${want}', not folded into 'index-only'`);
      const lines = unmergedBanner(repo, unmergedEntries(repo), unmergedOp(repo));
      ok(lines.some((l) => l.includes(`${want} --continue`)), `${marker}: must offer \`git ${want} --continue\`: ${lines.join("\n")}`);
      ok(lines.some((l) => l.includes(`${want} --abort`)), `${marker}: must offer \`git ${want} --abort\`: ${lines.join("\n")}`);
      ok(!lines.some((l) => l.includes("STUCK MERGE CONFLICT")), `${marker}: must not claim the abandoned index-only state`);
    }
  });

  // #1664 review: the patch-shape coverage half. `remedyCommands` picks a
  // command from the porcelain code, and only UU/UD/DD were ever exercised, so
  // swapping DU's remedy for `keepOurs` (a command git cannot run — DU has no
  // stage 2) changed no test result. Entries are constructed directly: the
  // remedy is a pure function of (detail, path) and this keeps the assertion on
  // the mapping rather than on a git fixture's index plumbing.
  await test("unmergedBanner: each conflict code gets a remedy its own stage set supports", () => {
    const repo = "/tmp/auto-sync remedy fixture";
    const remedy = (detail: string) =>
      unmergedBanner(repo, [{ path: "f.txt", detail }], "index-only").join("\n");
    const du = remedy("DU"), au = remedy("AU"), ua = remedy("UA"), aa = remedy("AA"), dd = remedy("DD");
    // DU = deleted by us, stage 3 only → origin's version is the survivor.
    ok(du.includes("checkout --theirs"), `DU must offer --theirs (stage 3), got: ${du}`);
    ok(!du.includes("checkout --ours"), `DU has NO stage 2 — --ours cannot run, got: ${du}`);
    ok(!du.includes("inspect:"), `DU is a recognised code, not the ambiguous default arm, got: ${du}`);
    // AU = added by us, stage 2 only → ours is the survivor, there is no stage 3.
    ok(au.includes("checkout --ours"), `AU must offer --ours (stage 2), got: ${au}`);
    ok(!au.includes("checkout --theirs"), `AU has NO stage 3 — --theirs cannot run, got: ${au}`);
    // UA = added by them, stage 3 only.
    ok(ua.includes("checkout --theirs"), `UA must offer --theirs (stage 3), got: ${ua}`);
    ok(!ua.includes("checkout --ours"), `UA has NO stage 2 — --ours cannot run, got: ${ua}`);
    // AA = both added, stages 2 and 3 → both sides addressable.
    ok(aa.includes("checkout --theirs") && aa.includes("checkout --ours"), `AA has both stages, got: ${aa}`);
    // DD = deleted on both sides: no stage 2, no stage 3 — only a removal exists.
    ok(dd.includes("rm 'f.txt'"), `DD must advise the removal, got: ${dd}`);
    ok(!dd.includes("checkout --"), `DD has neither side to check out, got: ${dd}`);
    // The ambiguous arm stays reachable for a legacy 'stage N' detail.
    ok(remedy("stage 1").includes("inspect:"), "a bare stage-1 must be inspected, never `git rm`d on a guess");
  });

  await test("stalenessThreshold: env override, junk falls back to default", () => {
    equal(stalenessThreshold({ AGENT_SYNC_STALE_COMMITS: "3" }), 3);
    equal(stalenessThreshold({ AGENT_SYNC_STALE_COMMITS: "nope" }), DEFAULT_STALE_COMMITS);
    equal(stalenessThreshold({}), DEFAULT_STALE_COMMITS);
  });

  await test("behind ≥ threshold → session_start surfaces the pin", async () => {
    const o = seededOrigin();
    const repo = makeClone(o);
    const p = makeClone(o);
    commit(p, "c1"); commit(p, "c2"); commit(p, "c3");
    git(p, "push -q origin main");
    const lines = await runSession(repo, { env: { AGENT_SYNC_STALE_COMMITS: "2" } });
    ok(lines.some((l) => l.includes("3 commits behind origin/main")), `expected staleness banner, got: ${lines.join("\n")}`);
  });

  await test("behind + auto ≥ threshold → no staleness banner that the sync it runs contradicts (#1664 review)", async () => {
    const o = seededOrigin();
    const repo = makeClone(o);
    const p = makeClone(o);
    commit(p, "c1"); commit(p, "c2"); commit(p, "c3");
    git(p, "push -q origin main");
    const marker = join(repo, "SYNC_RAN");
    writeStubSync(repo, marker);
    const lines = await runSession(repo, { mode: "auto", env: { AGENT_SYNC_STALE_COMMITS: "2" } });
    ok(existsSync(marker), "auto sync must still run");
    ok(lines.some((l) => l.includes("agent-infra updated")), `expected the update log, got: ${lines.join("\n")}`);
    // Pre-fix this emitted the "on disk is NOT what origin/main ships" banner two
    // statements before the update that made that very sentence false.
    ok(!lines.some((l) => l.includes("on disk is NOT what origin/main ships")),
      `the "still pinned" banner must not precede the update it contradicts: ${lines.join("\n")}`);
    // …but the pin must not go silent either — the auto path reports its magnitude.
    ok(lines.some((l) => l.includes("3 commit(s) behind origin/main")),
      `the magnitude must still be reported on the auto path: ${lines.join("\n")}`);
  });

  await test("print mode + behind → one-line trace, not silence (#1661 (3))", async () => {
    const o = seededOrigin();
    const repo = makeClone(o);
    const p = makeClone(o);
    commit(p, "c1");
    git(p, "push -q origin main");
    git(repo, "fetch -q origin");
    const lines = await runSession(repo, { print: true });
    ok(lines.some((l) => l.includes("print mode")), `expected print-mode trace, got: ${lines.join("\n")}`);
    ok(lines.some((l) => l.includes("behind origin/main")), `expected the drift count, got: ${lines.join("\n")}`);
  });

  await test("print mode + current → still silent", async () => {
    git(repoCurrent, "fetch -q origin");
    const lines = await runSession(repoCurrent, { print: true });
    equal(lines.length, 0, `expected no output, got: ${lines.join("\n")}`);
  });

  await test("print mode + diverged → NO staleness banner (#1661 review — classify the state, not just behindCount)", async () => {
    // behindCount() is `rev-list --count HEAD..origin/main`, which is non-zero
    // for a diverged checkout too. Reporting that as "behind" hands the
    // sub-agent `./sync.sh`, whose `git pull --ff-only` cannot succeed here.
    const o = seededOrigin();
    const repo = makeClone(o);
    commit(repo, "local branch commit");
    const other = makeClone(o);
    commit(other, "remote branch commit");
    git(other, "push -q origin main");
    git(repo, "fetch -q origin");
    equal(syncState(repo), "diverged", "fixture must be diverged");
    ok(behindCount(repo) > 0, "behindCount is non-zero on a diverged checkout — the trap this pins");
    const lines = await runSession(repo, { print: true });
    ok(!lines.some((l) => l.includes("behind origin/main")), `diverged must not be reported as merely behind: ${lines.join("\n")}`);
  });

  await test("behindCount: current = 0, behind = 3", () => {
    equal(behindCount(repoCurrent), 0);
    const o = seededOrigin();
    const repo = makeClone(o);
    const p = makeClone(o);
    commit(p, "b1"); commit(p, "b2"); commit(p, "b3");
    git(p, "push -q origin main");
    git(repo, "fetch -q origin");
    equal(behindCount(repo), 3, "three pushed commits must read as 3 behind");
  });

  // A repo with a committed HEAD, built the way the rest of this suite builds one:
  // a bare origin plus a clone that carries one commit.
  function seededRepo(): string {
    const origin = makeBareOrigin();
    const r = makeClone(origin);
    commit(r, "seed");
    return r;
  }

  // ── #10114: the pin correction is QUIET unless it is true ────────────────
  // The value of the correction is that it is rare. If it fires when the checkout already IS
  // the pin — or when the pin file is absent, empty or not a sha — it becomes noise on every
  // session start of every box, and an operator learns to skip it. That is how the silent
  // failure this lane fixes survived, so each of those cases is asserted here.
  // ⛔ THE FIXTURES MUST SCRUB THE PIN ENV (review finding 3). `pinMismatchLines`/`pinTreeDeployed`
  // consult `HARNESS_PIN_DIR`/`HARNESS_PIN_FILE` from `process.env` in addition to the injected `home`,
  // so a test that passes `home` is NOT a function of its arguments alone. Reproduced: with a
  // cell-style `HARNESS_PIN_DIR` exported at a root carrying the fixture's `<pin12>`, the silence
  // assertion below returned 2 lines and failed — green only because this developer box leaves the
  // variable unset, which is the "passes here, reds on the box that matters" shape this repo deletes.
  function withoutPinEnv<T>(fn: () => T): T {
    const saved = { dir: process.env.HARNESS_PIN_DIR, file: process.env.HARNESS_PIN_FILE };
    delete process.env.HARNESS_PIN_DIR;
    delete process.env.HARNESS_PIN_FILE;
    try {
      return fn();
    } finally {
      if (saved.dir !== undefined) process.env.HARNESS_PIN_DIR = saved.dir;
      if (saved.file !== undefined) process.env.HARNESS_PIN_FILE = saved.file;
      else delete process.env.HARNESS_PIN_FILE;
    }
  }

  await test("pinMismatchLines is SILENT when the checkout already is the pin", () => {
    const home = mkdtempSync(join(tmpdir(), "auto-sync-pin-"));
    mkdirSync(join(home, ".pi", "agent", "state"), { recursive: true });
    const repo = seededRepo();
    const head = git(repo, "rev-parse HEAD").trim();
    writeFileSync(join(home, ".pi", "agent", "state", "HARNESS-PIN"), `${head}\n`);
    equal(withoutPinEnv(() => pinMismatchLines(repo, home)).length, 0,
      "checkout == pin must produce no correction");
  });

  await test("pinMismatchLines NAMES the pin when the checkout is not it", () => {
    const home = mkdtempSync(join(tmpdir(), "auto-sync-pin-"));
    mkdirSync(join(home, ".pi", "agent", "state"), { recursive: true });
    const repo = seededRepo();
    const pin = "0123456789abcdef0123456789abcdef01234567";
    writeFileSync(join(home, ".pi", "agent", "state", "HARNESS-PIN"), `${pin}\n`);
    // ⛔ THE FIXTURE MUST CARRY THE DEPLOYED TREE. A pin record alone is a RECORD; `harness/<pin12>`
    // is the evidence that it names a deployment this box actually carries. Without it the case this
    // test used to assert is the FALSE POSITIVE (below), not a genuine mismatch (#10114).
    mkdirSync(join(home, "harness", pin.slice(0, 12)), { recursive: true });
    const lines = withoutPinEnv(() => pinMismatchLines(repo, home));
    equal(lines.length, 2, "a genuine mismatch names the trap and the remedy");
    ok(lines[1].includes("--force --pin-only"),
      "the remedy must carry --force: apply REFUSES a live cell without it, and a pin box has a live controller");
  });

  // ⛔ MEASURED FALSE POSITIVE, FIXED HERE (#10114 review finding 10). A leftover
  // `~/.pi/agent/state/HARNESS-PIN` — an earlier harness era, or a Mac that has never deployed a
  // harness — made every session start claim "this checkout is at X but the PIN is Y … the harness the
  // box EXECUTES", on a box that executes no harness at all and whose only sin was carrying `sync.sh`.
  // Before `pinTreeDeployed()`, both cases below returned 2 lines; only the second is a real mismatch.
  await test("pinMismatchLines is SILENT when the pin names NO deployed tree this box carries", () => {
    const home = mkdtempSync(join(tmpdir(), "auto-sync-pin-"));
    mkdirSync(join(home, ".pi", "agent", "state"), { recursive: true });
    const repo = seededRepo();
    writeFileSync(join(home, ".pi", "agent", "state", "HARNESS-PIN"),
      "0123456789abcdef0123456789abcdef01234567\n");
    equal(withoutPinEnv(() => pinMismatchLines(repo, home)).length, 0,
      "a leftover pin record with no harness/<pin12> describes nothing the box executes — it must not " +
      "read as drift on a healthy non-deploying box");
    // …and the SAME record DOES speak up once the deployed tree exists: the fix must not have
    // silenced the true positive. This is the discriminating half — a test that only asserts the
    // silence would pass on a function that returns [] unconditionally.
    mkdirSync(join(home, "harness", "0123456789ab"), { recursive: true });
    equal(withoutPinEnv(() => pinMismatchLines(repo, home)).length, 2,
      "with the deployed tree present the mismatch MUST still fire");
  });

  // ⛔ A SHORT PIN RECORD MUST STILL MATCH A `<sha12>` CHILD (review round 2, finding 4).
  // `pinnedSha` accepts `/^[0-9a-f]{7,40}$/` and slices to 12, so a 7-char record yields a 7-char pin
  // while every deployed child is named from `cut -c1-12`. An EQUALITY match would miss it, and
  // nothing else in this suite uses a pin shorter than 12, so the arm was unpinned.
  await test("pinMismatchLines matches a SHORT pin record against a sha12 child", () => {
    const home = mkdtempSync(join(tmpdir(), "auto-sync-pin-"));
    mkdirSync(join(home, ".pi", "agent", "state"), { recursive: true });
    const pinned = seededRepo();
    const other = seededRepo();
    commit(other, "other");
    const full = git(pinned, "rev-parse HEAD").trim();
    writeFileSync(join(home, ".pi", "agent", "state", "HARNESS-PIN"), `${full.slice(0, 7)}\n`);
    mkdirSync(join(home, "harness", full.slice(0, 12)), { recursive: true });
    equal(withoutPinEnv(() => pinMismatchLines(other, home)).length, 2,
      "a 7-char pin record names the same tree as its sha12 child and must still warn");
  });

  // ⛔ THE OTHER DIRECTION: A LENGTHY RECORD AGAINST A SHORTER CHILD (review round 3, finding 1).
  // The record is written FULL-LENGTH and `pinnedSha` slices to 12, so the pin here is 12 chars while
  // the directory carries an 8-char abbreviation — a shape MEASURED on three cells (2026-10-16), not
  // a hypothetical. Only the reverse prefix arm can join those two names.
  await test("pinMismatchLines matches a LONG record against a SHORTER (8-char) child", () => {
    const home = mkdtempSync(join(tmpdir(), "auto-sync-pin-"));
    mkdirSync(join(home, ".pi", "agent", "state"), { recursive: true });
    const pinned = seededRepo();
    const other = seededRepo();
    commit(other, "other");
    const full = git(pinned, "rev-parse HEAD").trim();
    writeFileSync(join(home, ".pi", "agent", "state", "HARNESS-PIN"), `${full}\n`);
    mkdirSync(join(home, "harness", full.slice(0, 8)), { recursive: true });
    equal(withoutPinEnv(() => pinMismatchLines(other, home)).length, 2,
      "a full-length record and an 8-char child name the same tree; forward-only missed it silently");
  });

  // ⛔ THE FALSE POSITIVES THE SHAPE TEST — NOT THE LOST ARM — HAS TO CLOSE (review round 3, finding
  // 4). `0` / `0123` are real directory-name shapes (a counter, a date), and `<pin12>-old` is what a
  // backup looks like. None may certify a deployment; and a box carrying ONLY such a name must stay
  // silent rather than claim one.
  await test("pinMismatchLines rejects non-sha directory names and stays silent on them", () => {
    const home = mkdtempSync(join(tmpdir(), "auto-sync-pin-"));
    mkdirSync(join(home, ".pi", "agent", "state"), { recursive: true });
    const pinned = seededRepo();
    const other = seededRepo();
    commit(other, "other");
    const full = git(pinned, "rev-parse HEAD").trim();
    writeFileSync(join(home, ".pi", "agent", "state", "HARNESS-PIN"), `${full}\n`);
    for (const junk of ["0", "a", "0123", `${full.slice(0, 12)}-old`, `${full.slice(0, 12)}.bak`]) {
      mkdirSync(join(home, "harness", junk), { recursive: true });
    }
    equal(withoutPinEnv(() => pinMismatchLines(other, home)).length, 0,
      "only junk names are present, so the pin describes NO tree this box carries and the banner is silent");
    mkdirSync(join(home, "harness", full.slice(0, 12)), { recursive: true });
    equal(withoutPinEnv(() => pinMismatchLines(other, home)).length, 2,
      "a real child beside the junk names is still found, so the mismatch still fires");
  });
  // ⛔ THE TWO DEPLOYED SHAPES A `<root>/<pin12>`-ONLY PREDICATE SILENCED (review finding 1). Both are
  // documented in the fleet: `harness-refresh.sh:396` "the legacy flat pin: the ROOT is the worktree",
  // and `:503-507` "the tree HARNESS_PIN_FILE names — the only record that can name a READ dir OUTSIDE
  // the pin root". A false-positive fix that swallows these loses the #10114 warning on real boxes.
  await test("pinMismatchLines fires on the LEGACY FLAT pin (the pin root IS the worktree)", () => {
    const home = mkdtempSync(join(tmpdir(), "auto-sync-pin-"));
    mkdirSync(join(home, ".pi", "agent", "state"), { recursive: true });
    const pinned = seededRepo(); // a real checkout whose HEAD is the pin
    const other = seededRepo(); // a DIFFERENT checkout, so a mismatch is genuine
    // ⛔ `seededRepo()` twice yields the SAME sha (identical empty trees, same message, same second),
    // which would make `other` look like the pin and silently turn this into a no-op test.
    commit(other, "other");
    const pin = git(pinned, "rev-parse HEAD").trim().slice(0, 12);
    writeFileSync(join(home, ".pi", "agent", "state", "HARNESS-PIN"), `${pin}\n`);
    // the pin root is ITSELF the pinned worktree; there is NO <root>/<pin12> child at all
    execSync(`git clone -q "${pinned}" "${join(home, "harness")}"`);
    equal(withoutPinEnv(() => pinMismatchLines(other, home)).length, 2,
      "a legacy flat pin IS a deployed tree and must still warn a non-pin checkout");
  });

  await test("pinMismatchLines fires when HARNESS_PIN_FILE names a tree OUTSIDE the pin root", () => {
    const home = mkdtempSync(join(tmpdir(), "auto-sync-pin-"));
    mkdirSync(join(home, ".pi", "agent", "state"), { recursive: true });
    const pinned = seededRepo();
    const other = seededRepo();
    commit(other, "other"); // see above: identical fixtures share a sha
    const pin = git(pinned, "rev-parse HEAD").trim().slice(0, 12);
    writeFileSync(join(home, ".pi", "agent", "state", "HARNESS-PIN"), `${pin}\n`);
    // the PATH record is the only thing that names this tree — it sits outside <home>/harness, and in
    // production it spells a SUBDIRECTORY (`<tree>/scripts/orchestrator-harness`), so `git -C` must
    // resolve upward to the tree's HEAD rather than to a repo rooted at the subdir.
    mkdirSync(join(pinned, "scripts", "orchestrator-harness"), { recursive: true });
    writeFileSync(join(home, ".harness-path"), `${join(pinned, "scripts", "orchestrator-harness")}\n`);
    equal(withoutPinEnv(() => pinMismatchLines(other, home)).length, 2,
      "a tree named by the PATH record is a deployed tree and must still warn a non-pin checkout");
  });

  await test("pinMismatchLines is SILENT on an absent, empty or non-sha pin record", () => {
    const home = mkdtempSync(join(tmpdir(), "auto-sync-pin-"));
    const repo = seededRepo();
    equal(pinMismatchLines(repo, home).length, 0, "an ABSENT pin record must not invent a pin claim");
    mkdirSync(join(home, ".pi", "agent", "state"), { recursive: true });
    const pinFile = join(home, ".pi", "agent", "state", "HARNESS-PIN");
    writeFileSync(pinFile, "");
    equal(pinMismatchLines(repo, home).length, 0, "an EMPTY pin record is unknown, not a mismatch");
    writeFileSync(pinFile, "not-a-sha\n");
    equal(pinMismatchLines(repo, home).length, 0, "a non-sha pin record is unknown, not a mismatch");
    equal(pinMismatchLines(repo, "").length, 0, "no HOME means no pin claim either");
  });

  // ── #4672: managed skills setup status persists across HEAD-current sessions ──
  await test("readManagedSkillsSetupStatus surfaces incomplete status & stays silent when completed", async () => {
    const home = tempDir("auto-sync-skills-home-");
    const destSkills = join(home, ".pi", "agent", "skills");
    mkdirSync(destSkills, { recursive: true });
    equal(readManagedSkillsSetupStatus(repoCurrent, home), null, "clean profile must stay silent");
    const tool = join(dirname(SYNC_SH), "scripts", "sync-tortoise-skills.mjs");
    execFileSync(process.execPath, [
      tool, "--record-status", "--dest", destSkills,
      "--phase", "sync-incomplete", "--status-value", "incomplete",
      "--moved", "true", "--actual-head", "deadbeef1234",
      "--skill-outcome", "refused", "--scripts-phase", "not-run",
      "--cause", "managed skills bootstrap refused (rc=1)",
    ], { env: { ...process.env, HOME: home } });
    const st = readManagedSkillsSetupStatus(repoCurrent, home);
    ok(st && st.incomplete && st.moved === true && st.scriptsPhase === "not-run", "incomplete state must be surfaced");
    const lines = await runSession(repoCurrent, { mode: "warn", env: { HOME: home } });
    const joined = lines.join("\n");
    ok(joined.includes("setup incomplete") && joined.includes("moved=true") && joined.includes("--status"),
      `HEAD-current session must surface incomplete setup, got: ${lines.join(" | ")}`);
    execFileSync(process.execPath, [tool, "--record-status", "--dest", destSkills, "--clear"], { env: { ...process.env, HOME: home } });
    equal(readManagedSkillsSetupStatus(repoCurrent, home), null, "cleared state must return to silent");
  });

  // ── Summary ──────────────────────────────────────────────────────────────
  console.log(`\n=== Results: ${passed} passed, ${failed} failed ===`);
  if (failed > 0) process.exit(1);
  console.log("✅ ALL TESTS PASSED");
}

main();
