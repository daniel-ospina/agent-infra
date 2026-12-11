// Regression tests for extensions/shared/branch-ownership.mjs (#265).
// Plain node (matches the CI glob `extensions/*/test*.mjs` — the filename MUST
// start with `test` or CI silently never runs it; verified ci-main.yml:31).
// Real throwaway git repos, no mocks.
// Run: node extensions/shared/test-branch-ownership.mjs  (from any checkout)
import { execSync, spawnSync } from "node:child_process";
import { resolve, join } from "node:path";
import { mkdtempSync, mkdirSync, writeFileSync, rmSync, existsSync } from "node:fs";
import { tmpdir, homedir } from "node:os";
import { createHash } from "node:crypto";
import {
  repoKey, readBranchState, localBranchExists, tokenize, extractGitInvocation, resolveEffectiveRepo,
  resolveRepoFromInv,
  classifyBranchOp, parseRefspecDst, decideM1, decideM2, decideM3, ownershipAllowed,
  syncEffectAllowed, fastForwardOntoUpstreamProof,
  acquireRepoLock, releaseRepoLock, lockDir,
} from "./branch-ownership.mjs";

let pass = 0, fail = 0;
function ok(name, cond, extra = "") {
  console.log(`${cond ? "✅" : "❌"} ${name}${cond ? "" : ` — ${extra}`}`);
  cond ? pass++ : fail++;
}

// ── Scratch repos (main + worktree) ────────────────────────────────────────
const ROOT = mkdtempSync(resolve(tmpdir(), "bo-265-"));
// #4413 (split from #2833 Comment 1a): isolate repo locks inside ROOT so this
// test suite (and its spawned child process) never touches or removes live
// ~/.pi/agent/locks.
const PREV_AGENT_LOCKS_DIR = process.env.AGENT_LOCKS_DIR;
const TEST_LOCKS_DIR = join(ROOT, "locks");
mkdirSync(TEST_LOCKS_DIR, { recursive: true });
process.env.AGENT_LOCKS_DIR = TEST_LOCKS_DIR;
process.on("exit", () => {
  if (PREV_AGENT_LOCKS_DIR === undefined) delete process.env.AGENT_LOCKS_DIR;
  else process.env.AGENT_LOCKS_DIR = PREV_AGENT_LOCKS_DIR;
});
const MAIN = join(ROOT, "main");
function git(repo, args, opts = {}) {
  return execSync(`git ${args}`, { encoding: "utf-8", cwd: repo, ...opts }).trim();
}
execSync(`mkdir -p "${MAIN}"`, { stdio: "ignore" });
execSync("git init -q -b main", { cwd: MAIN, stdio: "ignore" });
git(MAIN, "config user.email t@bo.local");
git(MAIN, "config user.name bo-test");
writeFileSync(join(MAIN, "file.txt"), "seed\n");
git(MAIN, "add -A && git commit -qm seed");
git(MAIN, "branch side");
// worktree:
const WT = join(ROOT, "wt-feat");
git(MAIN, `worktree add -q -b feat/wt "${WT}"`);

// ── repoKey stability ──────────────────────────────────────────────────────
const mainKey = repoKey(MAIN);
const wtKey = repoKey(WT);
ok("repoKey: main checkout", mainKey !== null, String(mainKey));
ok("repoKey: worktree shares common dir → same key", mainKey === wtKey, `${mainKey} vs ${wtKey}`);
// same basename, different repo:
const OTHER = join(ROOT, "other");
execSync(`mkdir -p "${OTHER}"`, { stdio: "ignore" });
execSync("git init -q -b main", { cwd: OTHER, stdio: "ignore" });
execSync("git config user.email t@bo.local", { cwd: OTHER, stdio: "ignore" });
execSync("git config user.name bo-test", { cwd: OTHER, stdio: "ignore" });
git(OTHER, "commit --allow-empty -qm seed"); // real HEAD for the #591 copy probe
const otherKey = repoKey(OTHER);
// bare repo fixture (#591 round-2: resolveEffectiveRepo must expose bareness so
// decideM3's benign-force carve-out — premise: a worktree protects the branch —
// is refused where git would actually move the ref rc 0).
const BARE = join(ROOT, "bare.git");
execSync(`git clone -q --bare "${MAIN}" "${BARE}"`, { stdio: "ignore" });
ok("repoKey: same-basename different repo → different key", otherKey !== mainKey, `${otherKey} vs ${mainKey}`);
ok("repoKey: non-git dir → null", repoKey("/nonexistent/xyz") === null);

// ── readBranchState ────────────────────────────────────────────────────────
const mainState = readBranchState(MAIN);
ok("readBranchState: branch", mainState && mainState.branch === "main", JSON.stringify(mainState));
ok("readBranchState: head", mainState && /^[0-9a-f]{40}$/.test(mainState.head), String(mainState?.head));
const wtState = readBranchState(WT);
ok("readBranchState: worktree branch", wtState && wtState.branch === "feat/wt", JSON.stringify(wtState));
ok("readBranchState: worktree gitDir contains /worktrees/", !!wtState && wtState.gitDir.includes("/worktrees/"), String(wtState?.gitDir));
git(MAIN, "checkout -q --detach HEAD");
const detachState = readBranchState(MAIN);
ok("readBranchState: detached → branch null", detachState && detachState.branch === null, JSON.stringify(detachState));
git(MAIN, "checkout -q main");

// ── #2218: an UNBORN HEAD is a READABLE repo, not an unverifiable one ──────
// The single combined probe (`rev-parse --git-dir HEAD --abbrev-ref HEAD`)
// exits 128 on a ZERO-COMMIT repo — `HEAD` is an ambiguous argument — so
// readBranchState read a perfectly healthy fresh repo as unreadable, M2's
// session-cwd fallback returned null too, and the FIRST commit in any fresh
// repo was refused fail-closed (#265's message). A scratch/fixture/hermetic-hub
// repo is exactly the shape that hits this, and the documented workaround — the
// 15-minute escape marker — disables M2/M3 for real work. Every assertion here
// fails on the pre-#2218 module.
const FRESH = join(ROOT, "fresh-2218");
execSync(`mkdir -p "${FRESH}"`, { stdio: "ignore" });
execSync("git init -q -b main", { cwd: FRESH, stdio: "ignore" });
execSync("git config user.email t@bo.local && git config user.name bo-test", { cwd: FRESH, stdio: "ignore" });
writeFileSync(join(FRESH, "README.md"), "seed\n");
execSync("git add -A", { cwd: FRESH, stdio: "ignore" });
// Precondition: the repo IS readable and staging DID work — only HEAD is unborn.
// (Without this the assertions below cannot distinguish "repo broken" from
// "probe broken", which is the whole point of the issue.)
ok("#2218 precondition: the zero-commit repo is readable (status rc 0)",
  git(FRESH, "status --porcelain") === "A  README.md", git(FRESH, "status --porcelain"));

const freshState = readBranchState(FRESH);
ok("#2218 readBranchState: unborn HEAD returns a state, not null",
  freshState !== null, String(freshState));
ok("#2218 readBranchState: unborn branch name is read",
  freshState?.branch === "main", JSON.stringify(freshState));
ok("#2218 readBranchState: unborn head is null (no commit yet, not unknown)",
  freshState?.head === null, JSON.stringify(freshState));
ok("#2218 readBranchState: unborn gitDir is git's resolved admin dir",
  freshState != null && freshState.gitDir === repoKey(FRESH), `${freshState?.gitDir} vs ${repoKey(FRESH)}`);
ok("#2218 readBranchState: unborn HEAD with an explicit --git-dir override",
  readBranchState(FRESH, join(FRESH, ".git"))?.branch === "main",
  JSON.stringify(readBranchState(FRESH, join(FRESH, ".git"))));
ok("#2218 readBranchState: a genuinely unreadable path is still null (fail-closed)",
  readBranchState("/nonexistent/xyz-2218") === null);

// The commit path resolves the repo through these two entry points; both used
// to return null on the unborn probe and hand M2 an indeterminate target.
const freshEff = resolveEffectiveRepo("git commit -qm base", FRESH, "commit");
ok("#2218 resolveEffectiveRepo: a commit in a zero-commit repo resolves",
  freshEff !== null, String(freshEff));
ok("#2218 resolveEffectiveRepo: unborn repo is a MAIN checkout on its branch",
  !!freshEff && freshEff.isWorktree === false && freshEff.isBare === false &&
  freshEff.currentBranch === "main" && freshEff.repoKey === repoKey(FRESH) &&
  freshEff.unresolvedTarget === false, JSON.stringify(freshEff));
ok("#2218 resolveRepoFromInv: the classifier's hints resolve the unborn repo",
  (() => {
    const r = resolveRepoFromInv({ cdChain: [], cHints: [FRESH], gitDirHint: null, vars: {} }, MAIN);
    return r != null && r.currentBranch === "main" && r.repoKey === repoKey(FRESH) && r.effectiveCwd === FRESH;
  })());

// M2 decisions on that state: the reported symptom is a SCRATCH repo (not the
// session's own), which must be admitted; and the gate must still refuse the
// same repo when it is off its recorded baseline.
const freshBaseline = { repoKey: repoKey(FRESH), branch: "main", head: null, original: "main" };
const m2Scratch = decideM2({
  effectiveRepo: freshEff, baseline: null, currentBranch: freshEff?.currentBranch ?? null,
  pushDst: null, pushTargets: null, verdict: "block:commit", allowActive: false,
  sessionRepoKey: mainKey, effectiveIsAgentInfra: false,
});
ok("#2218 decideM2: a scratch zero-commit repo is ALLOWED (the reported block)",
  m2Scratch === null, JSON.stringify(m2Scratch));
ok("#2218 decideM2: on-baseline commit in the zero-commit repo is ALLOWED",
  decideM2({
    effectiveRepo: freshEff, baseline: freshBaseline, currentBranch: freshEff?.currentBranch ?? null,
    pushDst: null, pushTargets: null, verdict: "block:commit", allowActive: false,
  }) === null);
const m2OffBase = decideM2({
  effectiveRepo: freshEff, baseline: freshBaseline, currentBranch: "feat/someone-else",
  pushDst: null, pushTargets: null, verdict: "block:commit", allowActive: false,
});
ok("#2218 decideM2: OFF-baseline commit in the zero-commit repo is still BLOCKED (no loosening)",
  m2OffBase?.block === true, JSON.stringify(m2OffBase));

// `git checkout --orphan <new>` is the OTHER way to reach an unborn HEAD in a
// repo that HAS commits: the branch is named, the commit is gone. It must read
// the same way — a named branch + null head — never as unreadable.
git(OTHER, "checkout -q --orphan feat/orphan-2218");
const orphanState = readBranchState(OTHER);
ok("#2218 readBranchState: `checkout --orphan` reads branch + null head",
  orphanState != null && orphanState.branch === "feat/orphan-2218" && orphanState.head === null,
  JSON.stringify(orphanState));
const orphanEff = resolveEffectiveRepo("git commit -qm x", OTHER, "commit");
ok("#2218 resolveEffectiveRepo: orphaned HEAD resolves to the orphan branch",
  orphanEff?.currentBranch === "feat/orphan-2218", JSON.stringify(orphanEff));
const m2Orphan = decideM2({
  effectiveRepo: orphanEff, baseline: { repoKey: repoKey(OTHER), branch: "main", head: null, original: "main" },
  currentBranch: orphanEff?.currentBranch ?? null,
  pushDst: null, pushTargets: null, verdict: "block:commit", allowActive: false,
});
ok("#2218 decideM2: an orphaned HEAD off its baseline is still BLOCKED",
  m2Orphan?.block === true, JSON.stringify(m2Orphan));
git(OTHER, "checkout -q -f main");
ok("#2218 regression: the born repo still reports its head sha after restore",
  /^[0-9a-f]{40}$/.test(String(readBranchState(OTHER)?.head)), JSON.stringify(readBranchState(OTHER)));

// ── resolveEffectiveRepo (git-faithful matrix) ─────────────────────────────
const wtGitDir = git(WT, "rev-parse --git-dir"); // absolute: <main>/.git/worktrees/wt-feat
ok("resolveEffectiveRepo: plain commit in main", (() => {
  const r = resolveEffectiveRepo("git commit -m x", MAIN);
  return r && !r.isWorktree && r.repoKey === mainKey && r.currentBranch === "main";
})(), "plain");

ok("resolveEffectiveRepo: -C worktree → isWorktree", (() => {
  const r = resolveEffectiveRepo(`git -C "${WT}" commit -m x`, MAIN);
  return r && r.isWorktree === true && r.repoKey === mainKey && r.currentBranch === "feat/wt";
})(), "-C wt");

ok("resolveEffectiveRepo: cd into worktree", (() => {
  const r = resolveEffectiveRepo(`cd "${WT}" && git commit -m x`, MAIN);
  return r && r.isWorktree === true;
})(), "cd wt");

// #337: a `cd $WT` whose target is a shell variable must resolve from a
// same-command `VAR=value` assignment (the literal `$WT` path used to make the
// ownership `git read` fail → fail-closed block). Unresolvable vars fall back
// to the session cwd (conservative — the known hub reference point).
ok("resolveEffectiveRepo: VAR= cd into worktree", (() => {
  const r = resolveEffectiveRepo(`WT="${WT}" cd "$WT" && git commit -m x`, MAIN);
  return r && r.isWorktree === true && r.currentBranch === "feat/wt";
})(), "VAR cd");

ok("resolveEffectiveRepo: ${VAR} cd into worktree", (() => {
  const r = resolveEffectiveRepo('WT="' + WT + '" cd "${WT}" && git commit -m x', MAIN);
  return r && r.isWorktree === true;
})(), "${VAR} cd");

ok("resolveEffectiveRepo: unresolvable $VAR cd → session cwd fallback", (() => {
  const r = resolveEffectiveRepo(`cd $UNRESOLVED_WT && git commit -m x`, MAIN);
  return r && r.isWorktree === false && r.currentBranch === "main" && r.repoKey === mainKey;
})(), "unresolvable VAR cd");

// cycle-4 adversarial: -C wt --git-dir=<main>/.git operates on the MAIN repo
ok("resolveEffectiveRepo: -C wt --git-dir=main → NOT worktree (main repo)", (() => {
  const r = resolveEffectiveRepo(`git -C "${WT}" --git-dir="${join(MAIN, ".git")}" checkout -f side`, MAIN);
  return r && r.isWorktree === false && r.currentBranch === "main" && r.repoKey === mainKey;
})(), "adversarial -C/--git-dir");

// mirror: -C main --git-dir=<wt gitdir> commits into the worktree
ok("resolveEffectiveRepo: -C main --git-dir=wt → worktree", (() => {
  const r = resolveEffectiveRepo(`git -C "${MAIN}" --git-dir="${wtGitDir}" commit -m x`, MAIN);
  return r && r.isWorktree === true && r.currentBranch === "feat/wt";
})(), "mirror -C/--git-dir");

// --git-dir relative to FINAL cwd (after -C): from ROOT, -C main --git-dir=.git
ok("resolveEffectiveRepo: --git-dir resolves against final cwd", (() => {
  const r = resolveEffectiveRepo(`git -C "${MAIN}" --git-dir=.git status`, ROOT);
  return r && r.repoKey === mainKey && r.isWorktree === false;
})(), "git-dir rel");

// GIT_DIR env prefix
ok("resolveEffectiveRepo: GIT_DIR env prefix", (() => {
  const r = resolveEffectiveRepo(`GIT_DIR="${join(MAIN, ".git")}" git status`, ROOT);
  return r && r.repoKey === mainKey;
})(), "GIT_DIR env");

// compound cd chain resolves sequentially (relative to the previous)
ok("resolveEffectiveRepo: compound cd chain resolves sequentially", (() => {
  const r = resolveEffectiveRepo(`cd "${ROOT}" && cd main && git status`, MAIN);
  return r && r.effectiveCwd === MAIN;
})(), "cd chain");

// multi -C chain relative to previous
ok("resolveEffectiveRepo: multi -C chain", (() => {
  const r = resolveEffectiveRepo(`git -C "${ROOT}" -C main status`, MAIN);
  return r && r.effectiveCwd === MAIN;
})(), "-C chain");

// #596 (round-2): repo-hint attribution for LATER-segment mutations — the
// preferVerbOccurrence ordinal selects the MUTATING branch-state invocation's
// OWN hints when a benign same-verb lead precedes it (the classifier's
// stateVerbOccurrence). A `-C <wt>` LEAD must not worktree-exempt a MAIN
// mutation (would skip the M3 gate on a shared-checkout force-create/rename),
// and a main lead must not main-gate a `-C <wt>`-scoped mutation (a false
// block on the worktree exemption the single-invocation form enjoys).
ok("resolveEffectiveRepo: -C wt lead + main mutation → occurrence 1 resolves MAIN", (() => {
  const r = resolveEffectiveRepo(`git -C "${WT}" branch side ; git branch -fq feat/other main`, MAIN, "branch", 1);
  return r && r.isWorktree === false && r.currentBranch === "main";
})(), "wt-lead/mutation-main");
ok("resolveEffectiveRepo: main lead + -C wt mutation → occurrence 1 resolves the WORKTREE", (() => {
  const r = resolveEffectiveRepo(`git branch side ; git -C "${WT}" branch -fq feat/other main`, MAIN, "branch", 1);
  return r && r.isWorktree === true && r.currentBranch === "feat/wt";
})(), "main-lead/mutation-wt");
ok("resolveEffectiveRepo: occurrence 0 = the FIRST same-verb invocation (pre-#596 shape)", (() => {
  const r = resolveEffectiveRepo(`git -C "${WT}" branch side ; git branch -fq feat/other main`, MAIN, "branch", 0);
  return r && r.isWorktree === true; // the lead's -C wt — unchanged default
})(), "occ-0 first");
const invOcc = extractGitInvocation(`git -C "${WT}" branch side ; git branch -fq feat/other main`, "branch", 1);
ok("extract: occurrence 1 same-verb → the LATER invocation's hints (no -C)", invOcc && invOcc.cHints.length === 0 && (invOcc.rest[1] ?? "") === "-fq", String(invOcc?.cHints));
ok("extract: occurrence beyond matches → null", extractGitInvocation(`git branch side`, "branch", 1) === null);

// #596 round-4 (F1 — phantom-token ordinal asymmetry): a redirect OPERAND or an
// interpreter `-c` PAYLOAD that is a literal `git` never starts a command
// (classify-git's _walkShell skips redirect op+operand and walks `-c` payloads
// as one opaque nested command, cmdVisible:false). Counting it here as a
// same-verb branch invocation shifts the classifier's stateVerbOccurrence off
// the REAL mutation — a phantom lead ahead of a benign `-C <wt>` segment makes
// occurrence 1 land on the WORKTREE invocation and worktree-exempt a MAIN
// branch-state mutation (round-4 reviewer F1 bypass). Both resolveEffectiveRepo
// occurrences below must land on the MAIN mutation (isWorktree false).
ok("r4 F1: redirect-operand phantom doesn't shift ordinal → occurrence 1 resolves MAIN", (() => {
  const r = resolveEffectiveRepo(`echo x > git branch side ; git -C "${WT}" branch side ; git branch -fq feat/other main`, MAIN, "branch", 1);
  return r && r.isWorktree === false && r.currentBranch === "main";
})(), "redirect-phantom");
ok("r4 F1: unquoted `sh -c git branch side` payload phantom doesn't shift → occurrence 1 resolves MAIN", (() => {
  const r = resolveEffectiveRepo(`sh -c git branch side ; git -C "${WT}" branch side ; git branch -fq feat/other main`, MAIN, "branch", 1);
  return r && r.isWorktree === false && r.currentBranch === "main";
})(), "interp-payload-phantom");
ok("r4 F1: `sh -c git branch side` alone → no visible branch invocation (extractor null at occ 0)", extractGitInvocation(`sh -c git branch side`, "branch", 0) === null, "payload-invisible");
// Round-4 reviewer P1 (post-fix finding) + round-4 reviewer follow-up P1:
// the interpreter's SCRIPT-FILE spelling (`bash git -C <wt> branch side`)
// and the interpreter-word-as-git-ARG spelling (`git add bash ; git branch
// -Mq`) cannot be told apart by branch-ownership's boundary-less tokenizer
// (the `;` is dropped) — ANY extractor rule either phantom-counts the
// script-file words (`bash git` is a script-FILE attempt — bash executing
// the git BINARY errors rc 126, the words never run as `git -C … branch`)
// or consumes a real later git (round-4 reviewer P1 follow-up: shifted the
// ordinal onto a trailing `-C <wt>` invocation → worktree exemption for a
// MAIN mutation). The gates therefore resolve the M3/M2 repo from the
// CLASSIFIER's own boundary-aware walk of the SELECTED invocation
// (stateHints / commitHints / pushHints → resolveRepoFromInv), never from
// this replay's occurrence arithmetic. These pins cover the hints-based
// resolver the exemption decision actually uses.
ok("r4 P1: hints-bridge — selected mutation with NO hints resolves at the session cwd (MAIN)", (() => {
  const r = resolveRepoFromInv({ cdChain: [], cHints: [], gitDirHint: null }, MAIN);
  return r && r.isWorktree === false && r.currentBranch === "main";
})(), "hints-empty-session");
ok("r4 P1: hints-bridge — a -C <wt>-scoped mutation resolves the WORKTREE", (() => {
  const r = resolveRepoFromInv({ cdChain: [], cHints: [WT], gitDirHint: null }, MAIN);
  return r && r.isWorktree === true;
})(), "hints-wt");
ok("r4 P1: hints-bridge — cd into the worktree resolves the WORKTREE", (() => {
  const r = resolveRepoFromInv({ cdChain: [WT], cHints: [], gitDirHint: null }, MAIN);
  return r && r.isWorktree === true;
})(), "hints-cd-wt");
ok("r4 P1: hints-bridge — null hints → null (fail-closed)", resolveRepoFromInv(null, MAIN) === null, "hints-null");
// Documented replay limitation (why the gates no longer use the replay for
// the exemption): `bash git -C <wt> branch side` phantom-counts here.
ok("r4 P1: replay limitation documented — script-file words still phantom-count here", (() => {
  const inv = extractGitInvocation(`bash git -C "${WT}" branch side ; git branch -fq feat/other main`, "branch", 0);
  return inv && inv.cHints[0] === WT; // the phantom -C <wt> invocation — NOT the mutation
})(), "replay-script-file-phantom");
// Interpreter-word-as-git-ARG (`git status bash ; git commit`): classify-git
// does NOT fire interpreter handling inside a preceding git invocation's args
// (probes C7–C9) and this replay walks `bash` as a plain arg, so the real
// commit stays findable for the replay's remaining (no-state-verb) callers.
ok("r4 P1: interpreter as a git ARG never consumes a later real git", (() => {
  const inv = extractGitInvocation(`git status bash ; git commit -m x`, "commit", 0);
  return inv && (inv.rest[0] ?? "") === "commit";
})(), "arg-interp-not-consumed");
// P2 freeze guard (classifier mirror): the classifier's bare-`>&`/`<&` and
// `<<<` operand words are skipped exactly like the extractor skips them (real
// bash: `>& git` = stdout+stderr to the FILE git, `<<< git` = stdin) — so a
// legit own-baseline mutation after such a lead keeps occurrence 0 in BOTH
// layers (no null → no fail-closed block).
ok("r4 P2: bare >& operand not counted → occurrence 0 is the real -fq", extractGitInvocation(`echo x >& git branch side ; git branch -fq feat/other main`, "branch", 0) !== null, ">& operand");
ok("r4 P2: bare <& operand not counted → occurrence 0 is the real -fq", extractGitInvocation(`echo x <& git branch side ; git branch -fq feat/other main`, "branch", 0) !== null, "<& operand");
ok("r4 P2: here-string operand not counted → occurrence 0 is the real -fq", extractGitInvocation(`echo x <<< git branch side ; git branch -fq feat/other main`, "branch", 0) !== null, "<<< operand");

// non-git command → null
ok("resolveEffectiveRepo: non-git → null", resolveEffectiveRepo("npm test", MAIN) === null);
// #591 round-2: bare repos expose isBare so decideM3's benign-force carve-out
// (premise: a worktree protects the current branch) is refused there.
ok("resolveEffectiveRepo: --git-dir=bare → isBare true, not a worktree", (() => {
  const r = resolveEffectiveRepo(`git --git-dir="${BARE}" status`, MAIN);
  return r && r.isBare === true && r.isWorktree === false && r.currentBranch === "main";
})(), "bare");
ok("resolveEffectiveRepo: main checkout → isBare false", (() => {
  const r = resolveEffectiveRepo("git commit -m x", MAIN);
  return r && r.isBare === false;
})(), "main checkout");

// ── extractGitInvocation / tokenize ────────────────────────────────────────
ok("tokenize: quotes", JSON.stringify(tokenize(`git -C "my repo" checkout main`)) === JSON.stringify(["git", "-C", "my repo", "checkout", "main"]), tokenize(`git -C "my repo" checkout main`).join("|"));
ok("tokenize: escaped space", tokenize(`git -C my\\ repo status`).length === 4, tokenize(`git -C my\\ repo status`).join("|"));
const inv = extractGitInvocation(`cd /x && git -c user.name=n -C "${WT}" checkout main`);
ok("extract: verb", inv && inv.verb === "checkout", String(inv?.verb));
ok("extract: cHints", inv && inv.cHints[0] === WT, String(inv?.cHints));
ok("extract: cdChain", inv && inv.cdChain[0] === "/x", String(inv?.cdChain));
const inv2 = extractGitInvocation(`git --git-dir=/r/.git push origin main`);
ok("extract: --git-dir", inv2 && inv2.gitDirHint === "/r/.git", String(inv2?.gitDirHint));
const inv3 = extractGitInvocation(`GIT_DIR=/r/.git GIT_WORK_TREE=/w git status`);
ok("extract: GIT_DIR prefix", inv3 && inv3.gitDirHint === "/r/.git", String(inv3?.gitDirHint));

// ── classifyBranchOp matrix ────────────────────────────────────────────────
const op = (sub, args) => classifyBranchOp(sub, args).op;
ok("branchOp: checkout -b", op("checkout", ["-b", "feat/x"]) === "create-new");
ok("branchOp: switch -c", op("switch", ["-c", "feat/x"]) === "create-new");
ok("branchOp: checkout -B", op("checkout", ["-B", "feat/x"]) === "force-create");
ok("branchOp: checkout --orphan", op("checkout", ["--orphan", "x"]) === "orphan");
// #626 review round-2 (P1): git's ATTACHED/cluster create spellings. Before the
// fix these classified switch-existing (target = the start-point, e.g. "main"),
// so the #376 return-to-original arm re-baselined while git CREATED a branch —
// the #99 hole reopened. Every form must classify create/force-create/orphan.
ok("branchOp #626: checkout -bfoo (attached) → create-new branch foo", (() => { const r = classifyBranchOp("checkout", ["-bfoo", "main"]); return r.op === "create-new" && r.branch === "foo"; })());
ok("branchOp #626: checkout -Bfoo (attached) → force-create branch foo", (() => { const r = classifyBranchOp("checkout", ["-Bfoo", "main"]); return r.op === "force-create" && r.branch === "foo"; })());
ok("branchOp #626: switch -cfoo (attached) → create-new branch foo", (() => { const r = classifyBranchOp("switch", ["-cfoo", "main"]); return r.op === "create-new" && r.branch === "foo"; })());
ok("branchOp #626: switch -Cfoo (attached) → force-create branch foo", (() => { const r = classifyBranchOp("switch", ["-Cfoo", "main"]); return r.op === "force-create" && r.branch === "foo"; })());
ok("branchOp #626: switch --create=foo → create-new (long = form)", (() => { const r = classifyBranchOp("switch", ["--create=foo", "main"]); return r.op === "create-new" && r.branch === "foo"; })());
ok("branchOp #626: switch --create foo → create-new (long space form)", (() => { const r = classifyBranchOp("switch", ["--create", "foo", "main"]); return r.op === "create-new" && r.branch === "foo"; })());
ok("branchOp #626: switch --force-create=foo → force-create", (() => { const r = classifyBranchOp("switch", ["--force-create=foo", "main"]); return r.op === "force-create" && r.branch === "foo"; })());
ok("branchOp #626: checkout -fb foo (cluster, value = next argv) → create-new foo", (() => { const r = classifyBranchOp("checkout", ["-fb", "foo", "main"]); return r.op === "create-new" && r.branch === "foo"; })());
ok("branchOp #626: checkout --orphan=foo → orphan branch foo", (() => { const r = classifyBranchOp("checkout", ["--orphan=foo"]); return r.op === "orphan" && r.branch === "foo"; })());
ok("branchOp #626: switch -d (detach) stays other (no false create)", op("switch", ["-d"]) === "other");
// #626 review round-3 (P0): git's parse-options accepts UNAMBIGUOUS long-option
// PREFIXES (`--cre` ≡ `--create`, `--force-c` ≡ `--force-create`, `--orph` ≡
// `--orphan`; probe-verified git 2.50.1). Matching only the exact names left the
// whole abbreviation family as a bypass.
ok("branchOp #626: switch --cre=foo → create-new (long prefix)", (() => { const r = classifyBranchOp("switch", ["--cre=foo", "main"]); return r.op === "create-new" && r.branch === "foo"; })());
ok("branchOp #626: switch --crea foo → create-new (long prefix, space form)", (() => { const r = classifyBranchOp("switch", ["--crea", "foo", "main"]); return r.op === "create-new" && r.branch === "foo"; })());
ok("branchOp #626: switch --force-c=foo → force-create (long prefix)", (() => { const r = classifyBranchOp("switch", ["--force-c=foo", "main"]); return r.op === "force-create" && r.branch === "foo"; })());
ok("branchOp #626: switch --force-creat main → force-create main", (() => { const r = classifyBranchOp("switch", ["--force-creat", "main"]); return r.op === "force-create" && r.branch === "main"; })());
ok("branchOp #626: checkout --orph=v → orphan branch v", (() => { const r = classifyBranchOp("checkout", ["--orph=v"]); return r.op === "orphan" && r.branch === "v"; })());
ok("branchOp #626: checkout --orp v → orphan branch v", (() => { const r = classifyBranchOp("checkout", ["--orp", "v"]); return r.op === "orphan" && r.branch === "v"; })());
// ...while the EXACT --force flag is the force-switch, NOT force-create.
ok("branchOp #626: switch --force main → force (exact --force is not --force-create)", op("switch", ["--force", "main"]) === "force");
// ...and non-create long options that merely start with c/o stay non-create.
ok("branchOp #626: checkout --conflict=merge main → not create", op("checkout", ["--conflict=merge", "main"]) !== "create-new");
ok("branchOp #626: checkout --no-guess → other (not create)", op("checkout", ["--no-guess"]) === "other");
// #626 review-round-4: the resolver is VERB-AWARE — `git checkout` has NO
// --create/--force-create, so `--f`/`--fo`/`--for`/`--forc` are prefixes of the
// VALID --force and `--c`/`--c=style` resolve to --conflict. Those must NOT be
// classified as creates (git rc 0), or the guard blocks valid commands.
ok("branchOp #626: checkout --f main → not create (git: --force, rc 0)", op("checkout", ["--f", "main"]) !== "create-new" && op("checkout", ["--f", "main"]) !== "force-create");
ok("branchOp #626: checkout --forc main → not create (git: --force, rc 0)", op("checkout", ["--forc", "main"]) !== "create-new" && op("checkout", ["--forc", "main"]) !== "force-create");
ok("branchOp #626: checkout --c=merge main → not create (git: --conflict, rc 0)", op("checkout", ["--c=merge", "main"]) !== "create-new" && op("checkout", ["--c=merge", "main"]) !== "force-create");
ok("branchOp #626: checkout --orph / --orp still orphan (both verbs have --orphan)", op("checkout", ["--orph", "v"]) === "orphan" && op("switch", ["--orp", "v"]) === "orphan");
// #626 review-round-4 (P1): a trailing `--` does NOT neutralize a create option
// that PRECEDES it — `git switch -c foo --` / `git checkout -B foo --` create and
// flip (probe-verified git 2.50.1). The create scan must run BEFORE the `--`
// path-restore early-return, while `--` BEFORE any create option stays a
// path-restore (op "other").
ok("branchOp #626: switch -c ev1 -- → create-new (trailing -- does not neutralize)", (() => { const r = classifyBranchOp("switch", ["-c", "ev1", "--"]); return r.op === "create-new" && r.branch === "ev1"; })());
ok("branchOp #626: checkout -B ev2 -- → force-create", (() => { const r = classifyBranchOp("checkout", ["-B", "ev2", "--"]); return r.op === "force-create" && r.branch === "ev2"; })());
ok("branchOp #626: switch --orphan ev3 -- → orphan", (() => { const r = classifyBranchOp("switch", ["--orphan", "ev3", "--"]); return r.op === "orphan" && r.branch === "ev3"; })());
ok("branchOp #626: checkout -b ev5 -- → create-new", (() => { const r = classifyBranchOp("checkout", ["-b", "ev5", "--"]); return r.op === "create-new" && r.branch === "ev5"; })());
ok("branchOp #626: checkout -- -b q → other (leading -- is a pathspec)", op("checkout", ["--", "-b", "q"]) === "other");
ok("branchOp #626: checkout main -- f.txt → other (path-restore)", op("checkout", ["main", "--", "f.txt"]) === "other");
ok("branchOp: checkout -f", op("checkout", ["-f", "main"]) === "force");
ok("branchOp: checkout --force → force", op("checkout", ["--force", "main"]) === "force");
ok("branchOp: switch --discard-changes → force (never the #376 return)", op("switch", ["--discard-changes", "main"]) === "force");
ok("branchOp: checkout main", op("checkout", ["main"]) === "switch-existing");
ok("branchOp: switch main", op("switch", ["main"]) === "switch-existing");
// #376 security fold-in: tree-ish + pathspec WITHOUT `--` is a PATH-RESTORE
// (git silently discards uncommitted changes) — never a branch switch.
ok("branchOp: checkout main . (restore) → other", op("checkout", ["main", "."]) === "other");
ok("branchOp: checkout main f.txt (restore) → other", op("checkout", ["main", "f.txt"]) === "other");
ok("branchOp: checkout -b x origin/main → create-new (start-point is NOT a pathspec)", op("checkout", ["-b", "feat/x", "origin/main"]) === "create-new");
ok("branchOp: checkout -", op("checkout", ["-"]) === "switch-existing");
ok("branchOp: checkout .", op("checkout", ["."]) === "other");
ok("branchOp: checkout -- path", op("checkout", ["--", "tortoise/sdk.py"]) === "other");
ok("branchOp: checkout main -- path", op("checkout", ["main", "--", "tortoise/sdk.py"]) === "other");
ok("branchOp: checkout --detach", op("checkout", ["--detach"]) === "detach");
ok("branchOp: symbolic-ref HEAD", op("symbolic-ref", ["HEAD", "refs/heads/x"]) === "switch-existing");
ok("branchOp: symbolic-ref origin", op("symbolic-ref", ["refs/remotes/origin/HEAD", "refs/heads/main"]) === "other");
ok("branchOp: update-ref refs/heads", op("update-ref", ["refs/heads/x", "HEAD"]) === "switch-existing");
ok("branchOp: update-ref tag", op("update-ref", ["refs/tags/v1", "HEAD"]) === "other");
// ── #594 Finding 2: the WRITE form, positionally precise ──
// `git symbolic-ref refs/heads/<b> <target>` re-points an existing branch ref
// rc 0 (probe-verified) without touching any checkout — its own op, because
// "switch-existing" would let the #376 return-to-original arm RE-BASELINE the
// session onto a branch it never checked out.
const symRefOp = (args) => classifyBranchOp("symbolic-ref", args);
ok("branchOp #594: symbolic-ref refs/heads/<b> <target> → ref-write(b)", (() => {
  const r = symRefOp(["refs/heads/victim", "refs/heads/main"]);
  return r.op === "ref-write" && r.target === "victim";
})());
ok("branchOp #594: symbolic-ref -d refs/heads/<b> → ref-write(b)", (() => {
  const r = symRefOp(["-d", "refs/heads/victim"]);
  return r.op === "ref-write" && r.target === "victim";
})());
ok("branchOp #594: symbolic-ref --del prefix → ref-write(b)", (() => {
  const r = symRefOp(["--del", "refs/heads/victim"]);
  return r.op === "ref-write" && r.target === "victim";
})());
ok("branchOp #594: symbolic-ref refs/heads/<b> alone is a QUERY → other", op("symbolic-ref", ["refs/heads/main"]) === "other");
ok("branchOp #594: symbolic-ref HEAD alone is a QUERY → other", op("symbolic-ref", ["HEAD"]) === "other");
ok("branchOp #594: `-m <reason>` is a VALUE slot (refs/heads write still ref-write)", (() => {
  const r = symRefOp(["-m", "why", "refs/heads/victim", "refs/heads/main"]);
  return r.op === "ref-write" && r.target === "victim";
})());
ok("branchOp #594: `-m <reason>` HEAD form is a state change, not a query of a ref named 'why'",
  op("symbolic-ref", ["-m", "why", "HEAD", "refs/heads/x"]) === "switch-existing");
ok("branchOp #594: `-mwhy` inline value keeps HEAD as pos[0] (state change)",
  op("symbolic-ref", ["-mwhy", "HEAD", "refs/heads/x"]) === "switch-existing");
ok("branchOp #594: update-ref -m <reason> refs/heads/<b> → switch-existing",
  op("update-ref", ["-m", "why", "refs/heads/x", "HEAD"]) === "switch-existing");
ok("branchOp #594: update-ref --stdin names no ref on argv → ref-write(null)", (() => {
  const r = classifyBranchOp("update-ref", ["--stdin"]);
  return r.op === "ref-write" && r.target === null;
})());
ok("branchOp #594: update-ref --stdi / --s (unambiguous --stdin prefixes) → ref-write(null)",
  ["--stdi", "--st", "--std", "--s"].every((f) => classifyBranchOp("update-ref", [f]).op === "ref-write"));
ok("branchOp #594: update-ref --no-stdin is the opposite → other",
  classifyBranchOp("update-ref", ["--no-stdin"]).op === "other");
ok("branchOp #594: symbolic-ref -qd / -dq (clustered delete) → ref-write(b)",
  ["-qd", "-dq"].every((f) => {
    const r = classifyBranchOp("symbolic-ref", [f, "refs/heads/victim"]);
    return r.op === "ref-write" && r.target === "victim";
  }));
ok("branchOp #594: symbolic-ref -md is `-m d` → not a delete cluster (2 positionals still a write)",
  classifyBranchOp("symbolic-ref", ["-md", "refs/heads/sym3", "refs/heads/main"]).op === "ref-write");
ok("branchOp #594: an UNRESOLVED ref operand (`$R`, `$(…)`, the collapsed `$` sentinel) → ref-write(null)",
  [["$R", "refs/heads/main"], ["$(printf refs/heads/v)", "refs/heads/main"], ["$"]].every((args) => {
    const r = classifyBranchOp("symbolic-ref", args);
    return r.op === "ref-write" && r.target === null;
  }));
ok("branchOp #594: update-ref with an unresolved ref operand → ref-write(null)",
  classifyBranchOp("update-ref", ["$R", "HEAD"]).op === "ref-write");
ok("branchOp #594: a LITERAL non-branch ref (myref) keeps today's 'other' (behaviour unchanged)",
  classifyBranchOp("symbolic-ref", ["myref", "refs/heads/main"]).op === "other");
ok("branchOp #594: update-ref -z (stdin NUL mode) → ref-write(null)", (() => {
  const r = classifyBranchOp("update-ref", ["--stdin", "-z"]);
  return r.op === "ref-write" && r.target === null;
})());
ok("branchOp #594: update-ref -m <reason> refs/tags/v1 stays other (control)",
  op("update-ref", ["-m", "why", "refs/tags/v1", "HEAD"]) === "other");
ok("branchOp #594: an opaque alias indirection → alias-opaque", (() => {
  const r = classifyBranchOp("br", [], { aliasOpaque: true });
  return r.op === "alias-opaque" && r.name === "br";
})());

// ── #594 CROSS-LAYER PIN: the CLI classifier and this module must agree ──
// `symbolic-ref`/`update-ref` WRITE detection exists twice on purpose (this
// module must not import classify-git.mjs — #99 degradation contract, stated in
// the module header). The two copies are what determines whether the M3 gate is
// ENTERED at all (classify-git: branchState/stateMutations) and what it then
// DECIDES (this module: classifyBranchOp). A lag in either direction is silent:
// branchState true + op "other" skips the gate, and branchState false never
// reaches it. So the matrix is asserted against BOTH layers.
const cg = await import("../main-worktree-guard/classify-git.mjs");
const REF_MATRIX = [
  ["symbolic-ref", ["refs/heads/victim", "refs/heads/main"], true],
  ["symbolic-ref", ["-m", "why", "refs/heads/victim", "refs/heads/main"], true],
  ["symbolic-ref", ["-d", "refs/heads/victim"], true],
  ["symbolic-ref", ["--del", "refs/heads/victim"], true],
  ["symbolic-ref", ["-m", "why", "HEAD", "refs/heads/x"], true],
  ["symbolic-ref", ["HEAD", "refs/heads/x"], true],
  ["symbolic-ref", ["refs/heads/main"], false],
  ["symbolic-ref", ["HEAD"], false],
  ["symbolic-ref", ["-q", "--short", "HEAD"], false],
  ["symbolic-ref", ["refs/remotes/origin/HEAD", "refs/heads/main"], false],
  ["update-ref", ["refs/heads/x", "HEAD"], true],
  ["update-ref", ["-m", "why", "refs/heads/x", "HEAD"], true],
  ["update-ref", ["-d", "refs/heads/x"], true],
  ["update-ref", ["--stdin"], true],
  ["update-ref", ["--stdin", "-z"], true],
  ["update-ref", ["refs/tags/v1", "HEAD"], false],
  ["update-ref", ["-m", "why", "refs/tags/v1", "HEAD"], false],
  // #594 review round 1 — the five measured shapes the first cut left open.
  ["symbolic-ref", ["-qd", "refs/heads/victim"], true],
  ["symbolic-ref", ["-dq", "refs/heads/victim"], true],
  ["symbolic-ref", ["-md", "refs/heads/sym3", "refs/heads/main"], true],
  ["symbolic-ref", ["$(printf refs/heads/victim)", "refs/heads/main"], true],
  ["symbolic-ref", ["$"], true],
  ["update-ref", ["--stdi"], true],
  ["update-ref", ["--s"], true],
  ["update-ref", ["--no-stdin"], false],
  ["update-ref", ["$R", "HEAD"], true],
  // #594 review round 2 — the clustered `-m` VALUE slot.
  ["symbolic-ref", ["-qm", "why", "refs/heads/victim", "refs/heads/main"], true],
  ["symbolic-ref", ["-qqm", "why", "refs/heads/victim", "refs/heads/main"], true],
  ["symbolic-ref", ["-md", "refs/heads/P3", "refs/heads/main"], true],
  ["update-ref", ["-dm", "why", "refs/heads/victimD", "HEAD"], true],
  // #594 review round 10 (P2) — the NAMESPACE is STATIC even when the LEAF is
  // not: an unreadable `$VAR`/`$(…)` under a READABLE `refs/<ns>/` prefix cannot
  // leave that namespace, so only `heads` (or an unreadable namespace) is branch
  // state. Before this, an opaque operand was `ref-write` in EVERY namespace —
  // an unconditional M3 block that refused `scripts/bg-rescue-wip.sh`'s own
  // printed rescue command (`git -C <wt> update-ref refs/wip-local/<slug> <sha>`).
  ["update-ref", ["refs/wip-local/$SLUG", "$C"], false],
  ["update-ref", ["refs/tags/$T", "$SHA"], false],
  ["update-ref", ["refs/notes/$N", "$SHA"], false],
  ["update-ref", ["refs/remotes/origin/$BR", "$SHA"], false],
  ["update-ref", ["refs/heads/$BR", "$SHA"], true],
  ["update-ref", ["$R", "$SHA"], true],
  ["update-ref", ["refs/$NS/x", "$SHA"], true],
];
const cliWrite = (verb, args) => (verb === "symbolic-ref"
  ? cg.symbolicRefWriteTarget(args)
  : cg.updateRefWriteTarget(args));
const cliSaysWrite = (verb, args) => {
  const w = cliWrite(verb, args);
  if (!w) return false;
  if (verb === "update-ref") return true;
  return w.opaque === true || w.name === "HEAD" || w.branch !== null;
};
const opSaysWrite = (verb, args) => {
  const r = classifyBranchOp(verb, args);
  return r.op === "ref-write" || r.op === "switch-existing";
};
for (const [verb, args, isWrite] of REF_MATRIX) {
  const label = `${verb} ${args.join(" ")}`;
  ok(`#594 cross-pin: classify-git sees a write=${isWrite} for \`${label}\``,
    cliSaysWrite(verb, args) === isWrite);
  ok(`#594 cross-pin: classifyBranchOp agrees (write=${isWrite}) for \`${label}\``,
    opSaysWrite(verb, args) === isWrite);
}
ok("branchOp: branch -f", op("branch", ["-f", "x", "main"]) === "force");
// #591: git merges NOARG shorts into one cluster (`-fq` ≡ `-f -q`; force short
// anywhere in the run) and --force accepts its unambiguous abbreviation --forc.
// classify-git's branch arm (branchState trigger) uses the SAME predicate — a
// lag here would give branchState true + op "other" → index.ts skips M3.
ok("branchOp: branch -fq cluster → force", op("branch", ["-fq", "x", "main"]) === "force");
ok("branchOp: branch -qf cluster (f mid) → force", op("branch", ["-qf", "x", "main"]) === "force");
ok("branchOp: branch -fvq cluster → force", op("branch", ["-fvq", "x", "main"]) === "force");
ok("branchOp: branch -vqf cluster → force", op("branch", ["-vqf", "x", "main"]) === "force");
ok("branchOp: branch --forc abbrev → force", op("branch", ["--forc", "x", "main"]) === "force");
ok("branchOp: branch --force → force", op("branch", ["--force", "x", "main"]) === "force");
ok("branchOp: branch -fq target = first positional", (() => { const r = classifyBranchOp("branch", ["-fq", "x", "main"]); return r.op === "force" && r.branch === "x"; })());
ok("branchOp: branch --for ambiguous → NOT force", op("branch", ["--for", "x", "main"]) === "other");
ok("branchOp: branch --forcfoo unknown → NOT force", op("branch", ["--forcfoo", "x", "main"]) === "other");
ok("branchOp: branch -ufoo u-value → NOT force", op("branch", ["-ufoo", "x"]) === "other");
ok("branchOp: branch -fuDevel conflict → NOT force", op("branch", ["-fuDevel", "x", "main"]) === "other");
// #591 round-2 (mode resolution + carve-out bounds): git's mode letters win
// over -f, so delete/list-composed clusters are NOT the force-create op.
// #592 supersedes the round-2/3 copyOrMove branch-nulling (see below):
// force-composed copy/move mutates the DESTINATION (2nd positional), and #592
// now keys the op on the real mutation target — moves ride the rename arm,
// force-copies classify op "force" with branch = the DST (never the source), so
// the benign carve-out (branch === currentBranch) can misfire on neither a
// current-branch SOURCE (`-f -c main side` clobbers side rc 0 — branch field =
// side → block) nor a foreign dst under a current-branch source.
ok("branchOp: branch -Df delete-composed → other (#587/#543 verdict path)", op("branch", ["-Df", "feat/x"]) === "other");
ok("branchOp: branch -df delete-composed → other", op("branch", ["-df", "feat/x"]) === "other");
ok("branchOp: branch -d --force separated delete → other", op("branch", ["-d", "--force", "feat/x"]) === "other");
ok("branchOp: branch -fl list-mode cluster → other (no false block)", op("branch", ["-fl", "feat/x", "main"]) === "other");
ok("branchOp: branch -lf list-mode cluster → other", op("branch", ["-lf", "feat/x", "main"]) === "other");
ok("branchOp: branch -tf dead (t-value) → other", op("branch", ["-tf", "feat/x", "main"]) === "other");
// #592: the copy family is branch-state tracked (the -fC cluster was the
// #591-deferred #592 bypass — git's -C/-Cq/-cf/-fC all clobber a free dst rc
// 0). -fC = force-copy → op force with branch = the DST (2nd positional).
ok("branchOp: branch -fC force-copy cluster → force + dst branch", (() => { const r = classifyBranchOp("branch", ["-fC", "feat/x", "main"]); return r.op === "force" && r.branch === "main"; })());
ok("branchOp: branch -f -c src dst (force+copy) → force + dst branch", (() => { const r = classifyBranchOp("branch", ["-f", "-c", "main", "side"]); return r.op === "force" && r.branch === "side"; })());
ok("branchOp: branch --force -C src dst → force + dst branch", (() => { const r = classifyBranchOp("branch", ["--force", "-C", "main", "side"]); return r.op === "force" && r.branch === "side"; })());
ok("branchOp: branch -Cq cluster → force + dst", (() => { const r = classifyBranchOp("branch", ["-Cq", "feat/x", "cpY"]); return r.op === "force" && r.branch === "cpY"; })());
ok("branchOp: branch -C 1-pos (copy current) → force + dst = new name", (() => { const r = classifyBranchOp("branch", ["-C", "cpY"]); return r.op === "force" && r.branch === "cpY"; })());
ok("branchOp: branch -c soft copy → other (new-ref-only create)", op("branch", ["-c", "feat/x", "cpX"]) === "other");
ok("branchOp: branch -cq soft cluster → other", op("branch", ["-cq", "cpY"]) === "other");
ok("branchOp: branch --copy soft → other", op("branch", ["--copy", "feat/x", "cpX"]) === "other");
ok("branchOp: branch --cop soft abbrev → other", op("branch", ["--cop", "feat/x", "cpX"]) === "other");
ok("branchOp: branch -mc mixed-mode → other (rc-129 no-op)", op("branch", ["-mc", "feat/x", "bad"]) === "other");
ok("branchOp: branch -mD mixed-mode → other (rc-129 no-op)", op("branch", ["-mD", "feat/x", "bad"]) === "other");
ok("branchOp: branch -ft (terminal t) → force + target", (() => { const r = classifyBranchOp("branch", ["-ft", "feat/x", "main"]); return r.op === "force" && r.branch === "feat/x"; })());
ok("branchOp: branch -fvt (terminal t) → force + target", (() => { const r = classifyBranchOp("branch", ["-fvt", "feat/x", "main"]); return r.op === "force" && r.branch === "feat/x"; })());
// #591 round-3: CREATE-mode NOARG letters are {f,v,q,i} (i does NOT force
// list — only l/a/r do) and f is repeatable — all probe-verified rc 0.
ok("branchOp: branch -fi (i in cluster) → force + target", (() => { const r = classifyBranchOp("branch", ["-fi", "feat/x", "main"]); return r.op === "force" && r.branch === "feat/x"; })());
ok("branchOp: branch -if → force + target", (() => { const r = classifyBranchOp("branch", ["-if", "feat/x", "main"]); return r.op === "force" && r.branch === "feat/x"; })());
ok("branchOp: branch -ff repeatable-f → force + target", (() => { const r = classifyBranchOp("branch", ["-ff", "feat/x", "main"]); return r.op === "force" && r.branch === "feat/x"; })());
ok("branchOp: branch -i alone (plain create) → other", op("branch", ["-i", "feat/x", "main"]) === "other");
// #592 supersedes the #591 round-3 copy/move long-abbrev nulling: moves now
// ride the rename arm (own-baseline-from → decideM3 reBaseline carve-out;
// foreign → block) and force-copies classify force + dst branch — see the
// mode-resolution comment above. `-f --mov main side` (≡ -M) is op rename
// from=main to=side; `-f --cop main side` is a force-COPY (source stays) → op
// force branch=side.
ok("branchOp: branch -f --mov src dst → rename (force move, #592)", (() => { const r = classifyBranchOp("branch", ["-f", "--mov", "main", "side"]); return r.op === "rename" && r.from === "main" && r.to === "side"; })());
ok("branchOp: branch -f --cop src dst → force + dst branch (#592)", (() => { const r = classifyBranchOp("branch", ["-f", "--cop", "main", "side"]); return r.op === "force" && r.branch === "side"; })());
ok("branchOp: branch --force --cop src dst → force + dst branch", (() => { const r = classifyBranchOp("branch", ["--force", "--cop", "main", "side"]); return r.op === "force" && r.branch === "side"; })());
// #592: rename/move cluster + long-form closure (mode letter anywhere in the
// NOARG cluster; --move/--mo/--mov git-valid; --m ambiguous rc 129 excluded).
ok("branchOp: branch -Mq cluster → rename", (() => { const r = classifyBranchOp("branch", ["-Mq", "feat/a", "feat/b"]); return r.op === "rename" && r.from === "feat/a" && r.to === "feat/b"; })());
ok("branchOp: branch -mv cluster → rename", (() => { const r = classifyBranchOp("branch", ["-mv", "feat/a", "feat/b"]); return r.op === "rename" && r.from === "feat/a" && r.to === "feat/b"; })());
ok("branchOp: branch -Mq 1-pos (rename current) → rename from null", (() => { const r = classifyBranchOp("branch", ["-Mq", "feat/b"]); return r.op === "rename" && r.from === null && r.to === "feat/b"; })());
ok("branchOp: branch --move long → rename", (() => { const r = classifyBranchOp("branch", ["--move", "feat/a", "feat/b"]); return r.op === "rename" && r.from === "feat/a" && r.to === "feat/b"; })());
ok("branchOp: branch --mov abbrev → rename", op("branch", ["--mov", "feat/a", "feat/b"]) === "rename");
ok("branchOp: branch --mo abbrev → rename", op("branch", ["--mo", "feat/a", "feat/b"]) === "rename");
ok("branchOp: branch --m ambiguous → other (rc 129)", op("branch", ["--m", "feat/a", "feat/b"]) === "other");
ok("branchOp: branch --movefoo unknown → other (rc 129)", op("branch", ["--movefoo", "feat/a", "feat/b"]) === "other");
ok("branchOp: branch --co ambiguous → other (rc 129)", op("branch", ["--co", "feat/a", "cpX"]) === "other");
// #592 round-2 (adversarial review fold-in): --sort/--format consume the NEXT
// argv as their value in copy/move/force-create mode rc 0, so the dst/from/to
// extraction must drop the consumed value (a naive non-dash filter would read
// branch="key"/from="key" and misfire the benign carve-out on a foreign ref
// overwrite).
ok("branchOp: branch -C --sort <v> src dst → force + dst (value swallowed)", (() => { const r = classifyBranchOp("branch", ["-C", "--sort", "key", "main", "topic2"]); return r.op === "force" && r.branch === "topic2"; })());
ok("branchOp: branch -C --format <v> src dst → force + dst", (() => { const r = classifyBranchOp("branch", ["-C", "--format", "zz", "main", "topic2"]); return r.op === "force" && r.branch === "topic2"; })());
ok("branchOp: branch -C dst --sort <v> (flag after pos) → force + dst", (() => { const r = classifyBranchOp("branch", ["-C", "topic2", "--sort", "main"]); return r.op === "force" && r.branch === "topic2"; })());
ok("branchOp: branch -C --sort <baseline> dst → force + dst (no carve-out misfire)", (() => { const r = classifyBranchOp("branch", ["-C", "--sort", "main", "topic2"]); return r.op === "force" && r.branch === "topic2"; })());
ok("branchOp: branch -m --sort <v> old new → rename old→new", (() => { const r = classifyBranchOp("branch", ["-m", "--sort", "main", "victim", "topic2new"]); return r.op === "rename" && r.from === "victim" && r.to === "topic2new"; })());
ok("branchOp: branch -f --sort <v> target → force + target (value swallowed)", (() => { const r = classifyBranchOp("branch", ["-f", "--sort", "key", "victim"]); return r.op === "force" && r.branch === "victim"; })());
ok("branchOp: branch -C --sort=x attached → force + dst (no next-argv swallow)", (() => { const r = classifyBranchOp("branch", ["-C", "--sort=key", "main", "topic2"]); return r.op === "force" && r.branch === "topic2"; })());
// Round-3 fold (review P0): git accepts ANY unambiguous long prefix — --so
// (minimal; --show-current diverges at --sh) and --forma swallow identically.
ok("branchOp: branch -C --so <v> src dst → force + dst (value swallowed)", (() => { const r = classifyBranchOp("branch", ["-C", "--so", "key", "main", "topic2"]); return r.op === "force" && r.branch === "topic2"; })());
ok("branchOp: branch -C --forma <v> src dst → force + dst", (() => { const r = classifyBranchOp("branch", ["-C", "--forma", "zz", "main", "topic2"]); return r.op === "force" && r.branch === "topic2"; })());
ok("branchOp: branch -M --so <v> old new → rename old→new", (() => { const r = classifyBranchOp("branch", ["-M", "--so", "key", "victim", "rnX"]); return r.op === "rename" && r.from === "victim" && r.to === "rnX"; })());
ok("branchOp: branch -f --so <v> target → force + target", (() => { const r = classifyBranchOp("branch", ["-f", "--so", "key", "victim"]); return r.op === "force" && r.branch === "victim"; })());
ok("branchOp: branch -C --s ambiguous → NOT modeled (rc 129)", (() => { const r = classifyBranchOp("branch", ["-C", "--s", "key", "main", "topic2"]); return r.op === "force" && r.branch === "main"; })());
// remaining f-composed spellings (review P2-1)
ok("branchOp: branch -fc reversed copy cluster → force + dst", (() => { const r = classifyBranchOp("branch", ["-fc", "feat/x", "side"]); return r.op === "force" && r.branch === "side"; })());
ok("branchOp: branch -Cf reversed force-copy → force + dst", (() => { const r = classifyBranchOp("branch", ["-Cf", "feat/x", "side"]); return r.op === "force" && r.branch === "side"; })());
ok("branchOp: branch -mf force-move cluster → rename", (() => { const r = classifyBranchOp("branch", ["-mf", "feat/a", "feat/b"]); return r.op === "rename" && r.from === "feat/a" && r.to === "feat/b"; })());
ok("branchOp: branch -fM force-move cluster → rename", op("branch", ["-fM", "feat/a", "feat/b"]) === "rename");
ok("branchOp: branch -Mf force-move cluster → rename", op("branch", ["-Mf", "feat/a", "feat/b"]) === "rename");
// #591 round-3 fold: a NON-TERMINAL t consumes the token REST as its --track
// directive VALUE — git accepts exactly direct/inherit (rc-0 force-CREATEs, so
// these are op force with the FIRST positional as target), while value letters
// never read as mode letters (-ftdirect's "direct" is NOT a delete/copy) and
// invalid remainders (-ftq, -tqf, -tfoo, -ftVerbose) are rc-129 no-ops → other.
ok("branchOp: branch -ftinherit → force + target", (() => { const r = classifyBranchOp("branch", ["-ftinherit", "feat/x", "main"]); return r.op === "force" && r.branch === "feat/x"; })());
ok("branchOp: branch -fitinherit → force + target", (() => { const r = classifyBranchOp("branch", ["-fitinherit", "feat/x", "main"]); return r.op === "force" && r.branch === "feat/x"; })());
ok("branchOp: branch -fqtdirect → force + target (no delete misroute)", (() => { const r = classifyBranchOp("branch", ["-fqtdirect", "feat/x", "main"]); return r.op === "force" && r.branch === "feat/x"; })());
ok("branchOp: branch -ftdirect → force + target (value 'direct' not delete/copy)", (() => { const r = classifyBranchOp("branch", ["-ftdirect", "feat/x", "main"]); return r.op === "force" && r.branch === "feat/x"; })());
ok("branchOp: branch -qftdirect → force + target", (() => { const r = classifyBranchOp("branch", ["-qftdirect", "feat/x", "main"]); return r.op === "force" && r.branch === "feat/x"; })());
ok("branchOp: branch -ftq dead → other (not force)", (() => classifyBranchOp("branch", ["-ftq", "feat/x", "main"]).op === "other")());
ok("branchOp: branch -tqf dead → other", (() => classifyBranchOp("branch", ["-tqf", "feat/x", "main"]).op === "other")());
ok("branchOp: branch -ftVerbose dead → other", (() => classifyBranchOp("branch", ["-ftVerbose", "feat/x", "main"]).op === "other")());
ok("branchOp: branch -Dftdirect → other (delete mode, D in flag run)", (() => classifyBranchOp("branch", ["-Dftdirect", "stale"]).op === "other")());
ok("branchOp: branch -Dt → other (delete + terminal track)", (() => classifyBranchOp("branch", ["-Dt", "stale"]).op === "other")());
ok("branchOp: branch -m", op("branch", ["-m", "feat/a", "feat/b"]) === "rename");
ok("branchOp: branch -M bare rename", op("branch", ["-M", "feat/b"]) === "rename");
ok("branchOp: branch create", op("branch", ["feat/c"]) === "other");

// ── parseRefspecDst matrix ─────────────────────────────────────────────────
ok("refspec: empty → null", parseRefspecDst("") === null);
ok("refspec: HEAD → null", parseRefspecDst("HEAD") === null);
ok("refspec: src:dst", parseRefspecDst("feat/1:feat/2") === "feat/2");
ok("refspec: HEAD:refs/heads/other", parseRefspecDst("HEAD:refs/heads/other") === "other");
ok("refspec: no-colon src", parseRefspecDst("feat/1") === "feat/1");
ok("refspec: no-colon main", parseRefspecDst("main") === "main");
ok("refspec: full ref", parseRefspecDst("refs/heads/x:refs/heads/y") === "y");

// ── decideM1 ───────────────────────────────────────────────────────────────
ok("M1: same branch → null", decideM1("main", "main") === null);
ok("M1: deviation → warn", (() => { const d = decideM1("main", "feat/1"); return d?.warn && d.from === "feat/1" && d.to === "main"; })());
ok("M1: no baseline → null", decideM1("main", null) === null);
ok("M1: detached → warn", (() => { const d = decideM1(null, "feat/1"); return d?.warn; })());

// ── decideM2 ───────────────────────────────────────────────────────────────
const baseline = { repoKey: mainKey, branch: "feat/1" };
const effMain = resolveEffectiveRepo("git commit -m x", MAIN); // on main
const effWt = resolveEffectiveRepo(`git -C "${WT}" commit -m x`, MAIN);
ok("M2: worktree exempt", decideM2({ effectiveRepo: effWt, baseline, currentBranch: effWt.currentBranch, verdict: "block:commit" }) === null);
ok("M2: commit off-baseline blocks", (() => { const d = decideM2({ effectiveRepo: effMain, baseline, currentBranch: effMain.currentBranch, verdict: "block:commit" }); return d?.block === true; })());
// #626 review fold-in: the recovery text offers the #376 return ONLY when an
// original baseline was recorded (contended/detached starts store original null
// → that switch is itself blocked, so the message must fail over to worktree).
ok("M2: recovery offers #376 return + names the original when recorded", (() => {
  const d = decideM2({ effectiveRepo: effMain, baseline: { ...baseline, original: "main" }, currentBranch: "feat/other", verdict: "block:commit" });
  return d?.block === true && d.reason.includes("git checkout main") && d.reason.includes("#376");
})());
ok("M2: no original (contended/detached) → no switch hint, worktree recovery", (() => {
  const d = decideM2({ effectiveRepo: effMain, baseline: { ...baseline, original: null }, currentBranch: "feat/other", verdict: "block:commit" });
  return d?.block === true && !d.reason.includes("git checkout main") && d.reason.includes("using-git-worktrees");
})());
ok("M2: commit on-baseline passes", decideM2({ effectiveRepo: effMain, baseline, currentBranch: "feat/1", verdict: "block:commit" }) === null);
ok("M2: push foreign blocks", (() => { const d = decideM2({ effectiveRepo: effMain, baseline, currentBranch: "feat/1", pushDst: "main", pushTargets: ["main"], verdict: "block:push" }); return d?.block === true; })());
ok("M2: push own passes", decideM2({ effectiveRepo: effMain, baseline, currentBranch: "feat/1", pushDst: "feat/1", pushTargets: ["feat/1"], verdict: "block:push" }) === null);
ok("M2: bare push passes (dst=current)", decideM2({ effectiveRepo: effMain, baseline, currentBranch: "feat/1", pushDst: null, pushTargets: [], verdict: "block:push" }) === null);
ok("M2: force-with-lease own passes", decideM2({ effectiveRepo: effMain, baseline, currentBranch: "feat/1", pushDst: null, pushTargets: [], verdict: "block:force-push" }) === null);
ok("M2: multi-refspec foreign blocks", (() => { const d = decideM2({ effectiveRepo: effMain, baseline, currentBranch: "feat/1", pushDst: null, pushTargets: ["feat/1", "other/2"], verdict: "block:force-push" }); return d?.block === true; })());
ok("M2: allowActive bypasses", decideM2({ effectiveRepo: effMain, baseline, currentBranch: effMain.currentBranch, verdict: "block:commit", allowActive: true }) === null);
ok("M2: different repo allows", decideM2({ effectiveRepo: (() => { const r = resolveEffectiveRepo(`git -C "${OTHER}" commit`, MAIN); return r; })(), baseline, currentBranch: "main", verdict: "block:commit" }) === null);

// ── #805: fail-closed holes (bare push / unverifiable target / no baseline) ─
// The gate must REFUSE when ownership cannot be proven. These are the #805
// regression pins: before the fix each of the first four returned null
// (ALLOW), and the fifth fell open on an empty target list.
ok("M2 #805: no recorded baseline + MAIN checkout → BLOCK (fail-closed)", (() => {
  const d = decideM2({ effectiveRepo: effMain, baseline: undefined, currentBranch: "feat/1", verdict: "block:commit" });
  return d?.block === true;
})());
ok("M2 #805: no recorded baseline + push in MAIN checkout → BLOCK", (() => {
  const d = decideM2({ effectiveRepo: effMain, baseline: undefined, currentBranch: "feat/1", pushDst: "feat/1", pushTargets: ["feat/1"], verdict: "block:push" });
  return d?.block === true;
})());
ok("M2 #805: no baseline + worktree is still exempt (worktree sessions have no baseline)",
  decideM2({ effectiveRepo: effWt, baseline: undefined, currentBranch: "feat/wt", verdict: "block:commit" }) === null);
ok("M2 #805: unresolvable target (unresolvedTarget) → BLOCK", (() => {
  const d = decideM2({ effectiveRepo: { ...effMain, unresolvedTarget: true }, baseline, currentBranch: "feat/1", verdict: "block:commit" });
  return d?.block === true;
})());
ok("M2 #805: unparseable push target (no refspec + no current branch) → BLOCK", (() => {
  const d = decideM2({ effectiveRepo: effMain, baseline, currentBranch: null, pushDst: null, pushTargets: [], verdict: "block:push" });
  return d?.block === true;
})());
ok("M2 #805: null effectiveRepo → BLOCK (fail-closed)", (() => {
  const d = decideM2({ effectiveRepo: null, baseline, currentBranch: "feat/1", verdict: "block:commit" });
  return d?.block === true;
})());
// Regression guards — the fix must NOT tighten the ordinary on-baseline paths.
ok("M2 #805: on-baseline bare push still passes (regression guard)",
  decideM2({ effectiveRepo: effMain, baseline, currentBranch: "feat/1", pushDst: null, pushTargets: [], verdict: "block:push" }) === null);
ok("M2 #805: on-baseline commit still passes (regression guard)",
  decideM2({ effectiveRepo: effMain, baseline, currentBranch: "feat/1", verdict: "block:commit" }) === null);

// ── #805 P1: no-baseline refusal is scoped to the SESSION's own checkout ────
// "No baseline" is true for EVERY worktree session, so the original #805 arm
// refused a worktree session committing in an UNRELATED repo too — work that
// pre-#805 allowed (an over-blocking regression). `sessionRepoKey` (the session
// cwd's repoKey; an explicit null = the cwd is not in any repo) plus
// `effectiveIsAgentInfra` scope the refusal to the two targets this session
// could be contaminating: its own shared checkout and the agent-infra hub.
const effOther = resolveEffectiveRepo(`git -C "${OTHER}" commit -m x`, MAIN);
ok("M2 #805 P1: no baseline + session's OWN main checkout (repoKey matches) → BLOCK", (() => {
  const d = decideM2({ effectiveRepo: effMain, baseline: undefined, currentBranch: "main", verdict: "block:commit", sessionRepoKey: mainKey });
  return d?.block === true;
})());
ok("M2 #805 P1: no baseline + OWN checkout push → BLOCK", (() => {
  const d = decideM2({ effectiveRepo: effMain, baseline: undefined, currentBranch: "main", pushDst: "main", pushTargets: ["main"], verdict: "block:push", sessionRepoKey: mainKey });
  return d?.block === true;
})());
ok("M2 #805 P1: no baseline + UNRELATED repo's main checkout → ALLOW (no over-block)",
  decideM2({ effectiveRepo: effOther, baseline: undefined, currentBranch: "main", verdict: "block:commit", sessionRepoKey: mainKey }) === null);
ok("M2 #805 P1: no baseline + UNRELATED repo push → ALLOW (no over-block)",
  decideM2({ effectiveRepo: effOther, baseline: undefined, currentBranch: "main", pushDst: "main", pushTargets: ["main"], verdict: "block:push", sessionRepoKey: mainKey }) === null);
ok("M2 #805 P1: no baseline + session cwd in NO repo (explicit null) + non-infra target → ALLOW",
  decideM2({ effectiveRepo: effOther, baseline: undefined, currentBranch: "main", verdict: "block:commit", sessionRepoKey: null }) === null);
ok("M2 #805 P1: no baseline + agent-infra target from a FOREIGN session repo → BLOCK", (() => {
  const d = decideM2({ effectiveRepo: effOther, baseline: undefined, currentBranch: "main", verdict: "block:commit", sessionRepoKey: mainKey, effectiveIsAgentInfra: true });
  return d?.block === true;
})());
ok("M2 #805 P1: no baseline + caller supplied NO session repo identity → BLOCK (fail closed)", (() => {
  const d = decideM2({ effectiveRepo: effOther, baseline: undefined, currentBranch: "main", verdict: "block:commit" });
  return d?.block === true;
})());
ok("M2 #805 P1: no baseline + target repoKey unreadable → BLOCK (fail closed)", (() => {
  const d = decideM2({ effectiveRepo: { ...effOther, repoKey: null }, baseline: undefined, currentBranch: "main", verdict: "block:commit", sessionRepoKey: mainKey });
  return d?.block === true;
})());
// resolveRepoFromInv: the unresolved-target flag is the fail-closed signal.
ok("resolveRepoFromInv #805: unknown $VAR cd → unresolvedTarget flag + session-cwd fallback", (() => {
  const r = resolveRepoFromInv({ cdChain: ["$BO805_NOPE"], cHints: [], gitDirHint: null, vars: {} }, MAIN);
  return r && r.unresolvedTarget === true && r.isWorktree === false && r.currentBranch === "main";
})());
ok("resolveRepoFromInv #805: env-var cd target resolves faithfully (no false unresolved)", (() => {
  const saved = process.env.BO805_WT;
  process.env.BO805_WT = WT;
  try {
    const r = resolveRepoFromInv({ cdChain: ["$BO805_WT"], cHints: [], gitDirHint: null, vars: {} }, MAIN);
    return r && r.unresolvedTarget === false && r.isWorktree === true && r.currentBranch === "feat/wt";
  } finally {
    if (saved === undefined) delete process.env.BO805_WT; else process.env.BO805_WT = saved;
  }
})());
ok("resolveRepoFromInv #805: classify-git -C sentinel → unresolvedTarget (no bogus path)", (() => {
  const r = resolveRepoFromInv({ cdChain: [], cHints: ["\u0000"], gitDirHint: null, vars: {} }, MAIN);
  return r && r.unresolvedTarget === true;
})());

// ── decideM3 ───────────────────────────────────────────────────────────────
ok("M3: create-new agent-infra BLOCKS in main (#626)", (() => { const d = decideM3({ branchOp: { op: "create-new", branch: "feat/2" }, isAgentInfra: true, baseline }); return d?.block === true && d.reason.includes("worktree"); })());
ok("M3: create-new non-infra blocks", (() => { const d = decideM3({ branchOp: { op: "create-new", branch: "feat/2" }, isAgentInfra: false, baseline }); return d?.block === true; })());
ok("M3: switch-existing blocks", (() => { const d = decideM3({ branchOp: { op: "switch-existing", target: "main" }, isAgentInfra: false, baseline }); return d?.block === true; })());
ok("M3: force blocks", (() => { const d = decideM3({ branchOp: { op: "force" }, isAgentInfra: true, baseline }); return d?.block === true; })());
// #591: force-CREATE (branch -f family) mutates the TARGET ref — foreign / stale
// / detached targets block; a target equal to the checkout's OWN current branch
// is git-refused ("cannot force update the branch '…' used by worktree", rc 128
// — real-git pins below) so the benign own-branch ceremony passes through to
// git's refusal instead of a guard block. Checkout-force (op "force", no branch
// field) stays blocked — it discards uncommitted work.
ok("M3 #591: foreign force-create (target ≠ own branch) blocks", (() => { const d = decideM3({ branchOp: { op: "force", branch: "other" }, isAgentInfra: true, baseline, currentBranch: "feat/1" }); return d?.block === true; })());
ok("M3 #591: force-create of checkout's OWN branch → allowed (git refuses it)", decideM3({ branchOp: { op: "force", branch: "feat/1" }, isAgentInfra: true, baseline, currentBranch: "feat/1" }) === null);
ok("M3 #591: own-branch force-create in NON-infra → allowed (git refuses it)", decideM3({ branchOp: { op: "force", branch: "feat/1" }, isAgentInfra: false, baseline, currentBranch: "feat/1" }) === null);
ok("M3 #591: detached main (currentBranch null) → force-create blocks", (() => { const d = decideM3({ branchOp: { op: "force", branch: "feat/1" }, isAgentInfra: true, baseline, currentBranch: null }); return d?.block === true; })());
ok("M3 #591: checkout-force (no branch field) still blocks", (() => { const d = decideM3({ branchOp: { op: "force" }, isAgentInfra: true, baseline, currentBranch: "feat/1" }); return d?.block === true; })());
// #591 round-2 bounds (review fold-ins): the benign own-branch carve-out
// requires a worktree-protected (non-bare) repo and a command whose ONLY state
// mutation is the own-branch attempt — in a bare repo git moves the ref rc 0
// (no worktree refuses it), and in a `;`-compound a later segment's foreign
// force-create would launder through the benign first segment.
ok("M3 #591: BARE repo own-branch force-create → still blocked (git succeeds rc 0)", (() => { const d = decideM3({ branchOp: { op: "force", branch: "feat/1" }, isAgentInfra: true, baseline, currentBranch: "feat/1", isBare: true }); return d?.block === true; })());
ok("M3 #591: multi-state compound own-branch force-create → blocked (no launder)", (() => { const d = decideM3({ branchOp: { op: "force", branch: "feat/1" }, isAgentInfra: true, baseline, currentBranch: "feat/1", stateOpCount: 2 }); return d?.block === true; })());
ok("M3 #591: own-branch force-create + hiddenStateSubst → blocked (substitution launder)", (() => { const d = decideM3({ branchOp: { op: "force", branch: "feat/1" }, isAgentInfra: true, baseline, currentBranch: "feat/1", stateOpCount: 1, hiddenStateSubst: true }); return d?.block === true; })());
ok("M3 #591: force+copy composition (no branch field) still blocks", (() => { const d = decideM3({ branchOp: { op: "force" }, isAgentInfra: true, baseline, currentBranch: "feat/1" }); return d?.block === true; })());
// Real-git property backing the carve-out's safety: git refuses force-updating
// the branch checked out in the current repo (rc 128 — nothing can move), while
// a NON-checked-out target force-resets rc 0 (the dangerous case M3 blocks).
{
  const own = spawnSync("git", ["branch", "-fq", "main"], { cwd: MAIN, encoding: "utf-8" });
  ok("M3 #591 real-git: force-create of own checked-out branch refused (rc 128)", own.status === 128, String(own.status));
  const ownLong = spawnSync("git", ["branch", "--force", "main"], { cwd: MAIN, encoding: "utf-8" });
  ok("M3 #591 real-git: --force own checked-out branch refused (rc 128)", ownLong.status === 128, String(ownLong.status));
  const foreign = spawnSync("git", ["branch", "-fq", "side", "main"], { cwd: MAIN, encoding: "utf-8" });
  ok("M3 #591 real-git: NON-checked-out force-create succeeds rc 0 (why M3 blocks)", foreign.status === 0, String(foreign.status));
  // round-2: in a BARE repo there is no worktree to refuse the update, so git
  // moves the (symbolic-HEAD) branch rc 0 — the carve-out must be refused.
  const bareOwn = spawnSync("git", ["branch", "-fq", "main", "HEAD"], { cwd: BARE, encoding: "utf-8" });
  ok("M3 #591 real-git: BARE own-HEAD force-create succeeds rc 0 (why carve-out needs isBare)", bareOwn.status === 0, String(bareOwn.status));
  // round-2: force composed with copy mutates the DESTINATION rc 0 — the
  // benign carve-out (branch === currentBranch on the SOURCE) must not fire.
  // Run in OTHER (single-branch repo): advance main, force-copy main→dest,
  // assert dest was force-overwritten to main's new hash.
  git(OTHER, "branch dest HEAD");
  git(OTHER, "commit --allow-empty -qm bump");
  const copyComp = spawnSync("git", ["branch", "-f", "-c", "main", "dest"], { cwd: OTHER, encoding: "utf-8" });
  ok("M3 #591 real-git: force+copy moves destination rc 0 (why branch field is null)", copyComp.status === 0 && git(OTHER, "rev-parse dest") === git(OTHER, "rev-parse main"), String(copyComp.status));
  // round-2 FP guard: list-mode cluster with f mutates nothing (rc 0 list).
  const listFp = spawnSync("git", ["branch", "-fl"], { cwd: MAIN, encoding: "utf-8" });
  ok("M3 #591 real-git: -fl LIST-mode runs rc 0 (no ref mutation → not force-create)", listFp.status === 0, String(listFp.status));  // round-3: i-cluster and repeatable-f force-creates are REAL (rc 0 moves a
  // non-checked-out branch) — the M3 block is why they must classify force.
  const iForce = spawnSync("git", ["branch", "-fi", "side", "main"], { cwd: MAIN, encoding: "utf-8" });
  ok("M3 #591 real-git: -fi force-creates rc 0 (why i ∈ create-mode letters)", iForce.status === 0, String(iForce.status));
  const ffForce = spawnSync("git", ["branch", "-ff", "side", "main"], { cwd: MAIN, encoding: "utf-8" });
  ok("M3 #591 real-git: -ff repeatable-f force-creates rc 0", ffForce.status === 0, String(ffForce.status));
  // round-3: --cop long-abbreviation copy under force mutates the destination
  // rc 0 (carve-out must not fire on the source==current case). Create dst2 at
  // main's PARENT so the copy is discriminating.
  git(OTHER, "branch dst2 HEAD~1");
  const copComp = spawnSync("git", ["branch", "-f", "--cop", "main", "dst2"], { cwd: OTHER, encoding: "utf-8" });
  ok("M3 #591 real-git: -f --cop moves destination rc 0 (why branch field is null)", copComp.status === 0 && git(OTHER, "rev-parse dst2") === git(OTHER, "rev-parse main"), String(copComp.status));
  // round-3 fold: the tracking-directive family force-creates rc 0 (a NON-
  // TERMINAL t consumes the token rest as --track's directive; only
  // direct/inherit are valid) — the M3 block is why they must classify force,
  // and value letters must not misroute them to delete/copy. victim starts at
  // HEAD~1 so a move is discriminating.
  git(OTHER, "branch victim HEAD~1");
  const tDirect = spawnSync("git", ["branch", "-ftdirect", "victim", "main"], { cwd: OTHER, encoding: "utf-8" });
  ok("M3 #591 real-git: -ftdirect force-creates rc 0 (t consumes directive)", tDirect.status === 0 && git(OTHER, "rev-parse victim") === git(OTHER, "rev-parse main"), String(tDirect.status));
  const tInherit = spawnSync("git", ["branch", "-qftinherit", "victim", "main"], { cwd: OTHER, encoding: "utf-8" });
  ok("M3 #591 real-git: -qftinherit force-creates rc 0", tInherit.status === 0 && git(OTHER, "rev-parse victim") === git(OTHER, "rev-parse main"), String(tInherit.status));
  const tDead = spawnSync("git", ["branch", "-ftq", "victim", "main"], { cwd: OTHER, encoding: "utf-8" });
  ok("M3 #591 real-git: -ftq invalid directive dead rc 129 (nothing created)", tDead.status === 129, String(tDead.status));
  const tDead2 = spawnSync("git", ["branch", "-tfoo", "victim", "main"], { cwd: OTHER, encoding: "utf-8" });
  ok("M3 #591 real-git: -tfoo invalid directive dead rc 129", tDead2.status === 129, String(tDead2.status));
  // #592 round-2 (adversarial fold-in): --sort/--format swallow the NEXT argv
  // as their REQUIRED value even in copy/move/force-create mode (rc 0 + real
  // ref mutation) — the M3 block is why the positional extraction must be
  // value-aware (a naive non-dash filter would read the value as dst/src and
  // misfire the benign carve-out on a foreign overwrite).
  git(OTHER, "branch -D victim 2>/dev/null; git branch victim HEAD~1");
  const swSort = spawnSync("git", ["branch", "-C", "--sort", "key", "main", "victim"], { cwd: OTHER, encoding: "utf-8" });
  ok("M3 #592 real-git: -C --sort <v> swallows the value and CLOBBERS the free dst rc 0", swSort.status === 0 && git(OTHER, "rev-parse victim") === git(OTHER, "rev-parse main"), String(swSort.status));
  git(OTHER, "branch -D victim 2>/dev/null; git branch victim HEAD~1");
  const swFormat = spawnSync("git", ["branch", "-C", "--format", "zz", "main", "victim"], { cwd: OTHER, encoding: "utf-8" });
  ok("M3 #592 real-git: -C --format <v> swallows and clobbers rc 0", swFormat.status === 0 && git(OTHER, "rev-parse victim") === git(OTHER, "rev-parse main"), String(swFormat.status));
  git(OTHER, "branch -D victim 2>/dev/null; git branch victim HEAD~1");
  const swFlagAfter = spawnSync("git", ["branch", "-C", "victim", "--sort", "main"], { cwd: OTHER, encoding: "utf-8" });
  ok("M3 #592 real-git: -C dst --sort <v> (flag after pos) clobbers rc 0", swFlagAfter.status === 0 && git(OTHER, "rev-parse victim") === git(OTHER, "rev-parse main"), String(swFlagAfter.status));
  const swOwn = spawnSync("git", ["branch", "-C", "--sort", "key", "victim", "main"], { cwd: OTHER, encoding: "utf-8" });
  ok("M3 #592 real-git: -C --sort <v> onto CURRENT branch refused rc 128 (carve-out premise holds)", swOwn.status === 128, String(swOwn.status));
  // Round-3 fold (review P0): the unambiguous-prefix spellings --so/--forma
  // swallow identically (rc 0 + clobber) — the block above is why the prefix
  // closure must be modeled, and the current-branch refusal still holds.
  git(OTHER, "branch -D victim 2>/dev/null; git branch victim HEAD~1");
  const swSo = spawnSync("git", ["branch", "-C", "--so", "key", "main", "victim"], { cwd: OTHER, encoding: "utf-8" });
  ok("M3 #592 real-git: -C --so <v> swallows and CLOBBERS rc 0", swSo.status === 0 && git(OTHER, "rev-parse victim") === git(OTHER, "rev-parse main"), String(swSo.status));
  git(OTHER, "branch -D victim 2>/dev/null; git branch victim HEAD~1");
  const swForma = spawnSync("git", ["branch", "-C", "--forma", "zz", "main", "victim"], { cwd: OTHER, encoding: "utf-8" });
  ok("M3 #592 real-git: -C --forma <v> swallows and CLOBBERS rc 0", swForma.status === 0 && git(OTHER, "rev-parse victim") === git(OTHER, "rev-parse main"), String(swForma.status));
  git(OTHER, "branch -D victim 2>/dev/null; git branch victim HEAD~1");
  const swSoOwn = spawnSync("git", ["branch", "-C", "--so", "key", "victim", "main"], { cwd: OTHER, encoding: "utf-8" });
  ok("M3 #592 real-git: -C --so <v> onto CURRENT refused rc 128 (premise holds)", swSoOwn.status === 128, String(swSoOwn.status));
}
ok("M3: orphan blocks", (() => { const d = decideM3({ branchOp: { op: "orphan" }, isAgentInfra: true, baseline }); return d?.block === true; })());
ok("M3: own rename re-baselines", (() => { const d = decideM3({ branchOp: { op: "rename", from: "feat/1", to: "feat/2" }, isAgentInfra: false, baseline, currentBranch: "feat/1", repoKey: mainKey }); return d?.reBaseline === "feat/2"; })());
ok("M3: foreign rename blocks", (() => { const d = decideM3({ branchOp: { op: "rename", from: "other", to: "x" }, isAgentInfra: false, baseline }); return d?.block === true; })());
// ── decideM3 #598: forced-rename dst-clobber gate ──────────────────────────
// The #265/#592 own-baseline rename carve-out (from === baseline.branch →
// reBaseline) is SAFE only onto a FREE name — git renames the own checkout
// branch rc 0 without touching a second ref. A forced rename onto an EXISTING
// branch (renameDstExists — the index.ts adapter probes the resolved repo via
// localBranchExists) that is NOT the branch being renamed and NOT owned by
// this session (ownedBranches — the #543/#588 ownership check) CLOBBERS that
// foreign ref rc 0 → refuse the reBaseline, block. The 1-pos form (rename
// current: from null → currentBranch substitution below) runs the old-name
// check against the CURRENT branch. Real-git clobber/refusal backing pins
// follow.
ok("M3 #598: own-baseline rename onto FREE dst → reBaseline (carve-out intact)", (() => { const d = decideM3({ branchOp: { op: "rename", from: "feat/1", to: "feat/new" }, isAgentInfra: true, baseline, currentBranch: "feat/1", repoKey: mainKey, renameDstExists: false }); return d?.reBaseline === "feat/new" && !d?.block; })());
ok("M3 #598: own-baseline rename onto EXISTING foreign dst → BLOCK (no clobber)", (() => { const d = decideM3({ branchOp: { op: "rename", from: "feat/1", to: "victim" }, isAgentInfra: true, baseline, currentBranch: "feat/1", repoKey: mainKey, renameDstExists: true }); return d?.block === true; })());
ok("M3 #598: 1-pos own rename (from null → current) onto EXISTING foreign → BLOCK", (() => { const d = decideM3({ branchOp: { op: "rename", from: null, to: "victim" }, isAgentInfra: true, baseline, currentBranch: "feat/1", repoKey: mainKey, renameDstExists: true }); return d?.block === true; })());
ok("M3 #598: 1-pos own rename onto FREE dst → reBaseline (1-pos carve-out intact)", (() => { const d = decideM3({ branchOp: { op: "rename", from: null, to: "feat/new" }, isAgentInfra: true, baseline, currentBranch: "feat/1", repoKey: mainKey, renameDstExists: false }); return d?.reBaseline === "feat/new" && !d?.block; })());
ok("M3 #598: existing dst OWNED (Set) → reBaseline (session consolidates own refs)", (() => { const d = decideM3({ branchOp: { op: "rename", from: "feat/1", to: "victim" }, isAgentInfra: true, baseline, currentBranch: "feat/1", repoKey: mainKey, renameDstExists: true, ownedBranches: new Set(["victim"]) }); return d?.reBaseline === "victim" && !d?.block; })());
ok("M3 #598: existing dst OWNED (array form) → reBaseline", (() => { const d = decideM3({ branchOp: { op: "rename", from: "feat/1", to: "victim" }, isAgentInfra: true, baseline, currentBranch: "feat/1", repoKey: mainKey, renameDstExists: true, ownedBranches: ["victim"] }); return d?.reBaseline === "victim" && !d?.block; })());
ok("M3 #598: dst == branch being renamed (self-rename) → reBaseline (no second ref; git no-ops rc 0)", (() => { const d = decideM3({ branchOp: { op: "rename", from: "feat/1", to: "feat/1" }, isAgentInfra: true, baseline, currentBranch: "feat/1", repoKey: mainKey, renameDstExists: true }); return d?.reBaseline === "feat/1" && !d?.block; })());
ok("M3 #598: FOREIGN-from rename onto existing dst → still blocks (unchanged)", (() => { const d = decideM3({ branchOp: { op: "rename", from: "other", to: "victim" }, isAgentInfra: true, baseline, currentBranch: "feat/1", repoKey: mainKey, renameDstExists: true }); return d?.block === true; })());
ok("M3 #598: own-baseline rename onto existing dst in NON-infra → still blocks", (() => { const d = decideM3({ branchOp: { op: "rename", from: "feat/1", to: "victim" }, isAgentInfra: false, baseline, currentBranch: "feat/1", repoKey: mainKey, renameDstExists: true }); return d?.block === true; })());
// Round-1 review fold-in (both reviewers): the own-baseline carve-out is
// scoped to the repo that recorded the baseline (baseline.repoKey === repoKey
// — the #376 discipline). A rename in a DIFFERENT clone whose checked-out
// branch merely shares the baseline NAME must not re-baseline the session
// (name-collision), nor consult the baseline repo's owned set against another
// repo's refs (cross-clone false-ownership on a clobber dst).
ok("M3 #598: rename in a DIFFERENT repo (repoKey mismatch) → blocks (no cross-clone reBaseline)", (() => { const d = decideM3({ branchOp: { op: "rename", from: "feat/1", to: "feat/new" }, isAgentInfra: true, baseline, currentBranch: "feat/1", repoKey: otherKey, renameDstExists: false }); return d?.block === true; })());
ok("M3 #598: cross-clone rename onto EXISTING dst → blocks (owned set of the other repo never consulted)", (() => { const d = decideM3({ branchOp: { op: "rename", from: "feat/1", to: "victim" }, isAgentInfra: true, baseline, currentBranch: "feat/1", repoKey: otherKey, renameDstExists: true, ownedBranches: new Set(["victim"]) }); return d?.block === true; })());
// Round-3/4 review fold-in: a DETACHED session makes a 1-pos rename's
// from-substitution null — git REFUSES any detached rename rc 128 ("cannot
// rename the current branch while not on any"), so decideM3 passes through
// benignly (null — the #591 pass-to-git-refusal class) instead of
// re-baselining onto a phantom name (the pre-#598 null===null collision) or
// blocking with a misleading reason.
ok("M3 #598: detached 1-pos rename (free dst) → pass-through null (git refuses rc 128; no phantom reBaseline)", decideM3({ branchOp: { op: "rename", from: null, to: "freeX" }, isAgentInfra: true, baseline: { repoKey: mainKey, branch: null }, currentBranch: null, repoKey: mainKey, renameDstExists: false }) === null);
ok("M3 #598: detached 1-pos rename (existing dst) → pass-through null (git refuses rc 128 either way)", decideM3({ branchOp: { op: "rename", from: null, to: "victim" }, isAgentInfra: true, baseline: { repoKey: mainKey, branch: null }, currentBranch: null, repoKey: mainKey, renameDstExists: true }) === null);
// ── localBranchExists tri-state probe ──────────────────────────────────────
ok("M3 #598: localBranchExists existing branch → true", localBranchExists(MAIN, "side") === true, String(localBranchExists(MAIN, "side")));
ok("M3 #598: localBranchExists free name → false", localBranchExists(MAIN, "no-such-598") === false, String(localBranchExists(MAIN, "no-such-598")));
ok("M3 #598: localBranchExists non-repo cwd → null (unknown — caller fails closed)", localBranchExists("/nonexistent/xyz", "main") === null);
ok("M3 #598: localBranchExists empty name → null", localBranchExists(MAIN, "") === null);
// Real-git backing for the gate's premises (dedicated scratch repos so ref
// state never entangles the MAIN/OTHER fixtures). Each repo: on own/1 (the
// would-be session baseline) with main advanced past it and a FOREIGN victim/
// victim2 branch sitting at main's newer commit — a discriminating setup.
{
  // Each repo: own/1 (the would-be session baseline) holds a commit main
  // never saw; the FOREIGN names are created at main's NEWER commit while
  // main is checked out (in fresh598) — a discriminating setup where a
  // clobber observably moves the foreign ref, and a soft -m refusal leaves
  // both refs at their own commits.
  const fresh598 = (name, foreign = []) => {
    const p = join(ROOT, name);
    execSync(`mkdir -p "${p}"`, { stdio: "ignore" });
    execSync("git init -q -b main", { cwd: p, stdio: "ignore" });
    execSync("git config user.email t@bo.local", { cwd: p, stdio: "ignore" });
    execSync("git config user.name bo-test", { cwd: p, stdio: "ignore" });
    git(p, "commit --allow-empty -qm m0");
    git(p, "branch own/1");
    git(p, "checkout -q own/1");
    git(p, "commit --allow-empty -qm own1");
    git(p, "checkout -q main");
    git(p, "commit --allow-empty -qm m1");
    for (const f of foreign) git(p, `branch ${f}`); // foreign refs @ m1 ≠ own/1
    git(p, "checkout -q own/1");
    return p;
  };
  const A = fresh598("r598-a", ["victim"]);
  const OWN_A = git(A, "rev-parse own/1");
  const softM = spawnSync("git", ["branch", "-m", "own/1", "victim"], { cwd: A, encoding: "utf-8" });
  ok("M3 #598 real-git: soft -m onto EXISTING dst refused rc 128 (no clobber possible)", softM.status === 128, String(softM.status));
  ok("M3 #598 real-git: soft refusal leaves both refs intact", git(A, "rev-parse own/1") === OWN_A && git(A, "rev-parse victim") !== OWN_A, "state");
  const clobber = spawnSync("git", ["branch", "-M", "own/1", "victim"], { cwd: A, encoding: "utf-8" });
  ok("M3 #598 real-git: -M <own-current> <existing-foreign> CLOBBERS rc 0 (why it must block)", clobber.status === 0 && git(A, "rev-parse victim") === OWN_A, String(clobber.status));
  ok("M3 #598 real-git: clobber moved HEAD onto the dst (own/1 gone)", git(A, "branch --show-current") === "victim", "head");
  ok("M3 #598 real-git: localBranchExists true after clobber / false for the consumed name", localBranchExists(A, "victim") === true && localBranchExists(A, "own/1") === false, String(localBranchExists(A, "own/1")));
  const B = fresh598("r598-b", ["victim"]);
  const OWN_B = git(B, "rev-parse own/1");
  const onePos = spawnSync("git", ["branch", "-M", "victim"], { cwd: B, encoding: "utf-8" });
  ok("M3 #598 real-git: 1-pos -M <existing-foreign> (rename current) CLOBBERS rc 0", onePos.status === 0 && git(B, "rev-parse victim") === OWN_B, String(onePos.status));
  const C = fresh598("r598-c", ["victim"]);
  const OWN_C = git(C, "rev-parse own/1");
  const swallow = spawnSync("git", ["branch", "-M", "--so", "key", "victim"], { cwd: C, encoding: "utf-8" });
  ok("M3 #598 real-git: -M --so <v> <existing-foreign> (value-swallow 1-pos) CLOBBERS rc 0", swallow.status === 0 && git(C, "rev-parse victim") === OWN_C, String(swallow.status));
  const D = fresh598("r598-d", ["victim2"]);
  const OWN_D = git(D, "rev-parse own/1");
  // free-name carve-out control first (rename there and back — brandnew is free)
  const freeRen = spawnSync("git", ["branch", "-M", "own/1", "brandnew"], { cwd: D, encoding: "utf-8" });
  ok("M3 #598 real-git: -M <own-current> <FREE name> renames rc 0 (the safe carve-out case)", freeRen.status === 0 && git(D, "rev-parse brandnew") === OWN_D && git(D, "branch --show-current") === "brandnew", String(freeRen.status));
  spawnSync("git", ["branch", "-M", "brandnew", "own/1"], { cwd: D, encoding: "utf-8" }); // restore
  const swallow2 = spawnSync("git", ["branch", "-M", "--so", "key", "own/1", "victim2"], { cwd: D, encoding: "utf-8" });
  ok("M3 #598 real-git: -M --so <v> <own> <existing> (2-pos swallow) CLOBBERS rc 0", swallow2.status === 0 && git(D, "rev-parse victim2") === OWN_D, String(swallow2.status));
  // Round-1 reviewer P2 (gitDir anchoring): the probe must read the repo git
  // will WRITE (the mutation's resolved gitDir), never the cwd repo — a
  // `--git-dir=<other>` mutation must not be checked against local refs.
  // victim2 exists ONLY in D; probing from A's cwd with D's gitDir must
  // resolve it (A's own refs do not contain it).
  ok("M3 #598 real-git: gitDir-anchored probe reads the --git-dir repo (not the cwd repo)", localBranchExists(A, "victim2") === false && localBranchExists(A, "victim2", join(D, ".git")) === true, String(localBranchExists(A, "victim2")));
  // Round-2 reviewer P2 (broken-but-present refs): a DANGLING symref makes
  // rev-parse --verify exit 1 — a naive rc-1→absent mapping would read the
  // dst as FREE and let the carve-out clobber a real (already-broken) foreign
  // ref rc 0. The rc-1 loose-ref fallback must report EXISTS → the gate
  // blocks; a corrupt-TARGET loose ref (valid sha, missing object) actually
  // resolves rc 0 → EXISTS via the primary probe.
  spawnSync("git", ["symbolic-ref", "refs/heads/symDangle", "refs/heads/ghost"], { cwd: D, encoding: "utf-8" });
  ok("M3 #598 real-git: dangling-symref dst reads EXISTS (rc-1 loose-ref fallback)", localBranchExists(D, "symDangle") === true, String(localBranchExists(D, "symDangle")));
  const dangleClobber = spawnSync("git", ["branch", "-M", "symDangle"], { cwd: D, encoding: "utf-8" });
  ok("M3 #598 real-git: git -M current → dangling-symref dst clobbers rc 0 (why EXISTS must block)", dangleClobber.status === 0, String(dangleClobber.status));
  writeFileSync(join(D, ".git", "refs", "heads", "corruptT"), "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef\n");
  ok("M3 #598 real-git: corrupt-target loose ref resolves (rc 0) → reads EXISTS", localBranchExists(D, "corruptT") === true, String(localBranchExists(D, "corruptT")));
  // A loose ref whose CONTENT is not a valid object name is the other rc-1
  // broken-present form (only dangling symrefs and this reach the fallback —
  // the fallback-discriminating pin: pre-fallback this read FREE → allow).
  writeFileSync(join(D, ".git", "refs", "heads", "garbageT"), "not-a-valid-sha\n");
  ok("M3 #598 real-git: invalid-content loose ref reads EXISTS (rc-1 loose-ref fallback)", localBranchExists(D, "garbageT") === true, String(localBranchExists(D, "garbageT")));
}

// ── decideM3 #376: ceremony return-to-original-baseline carve-out ──────────
// Post-ceremony session state: started on main (baseline.original — IMMUTABLE).
// In the #615 worktree model the create-new re-baseline no longer happens in
// the hub (in-hub create-new is blocked since #626); the mid-ceremony state
// (baseline re-based off main) arises from a RENAME of the session's own
// baseline or a legacy/hatch ceremony. `git checkout main` remains the
// sanctioned return-to-original: the target is provably the session's OWN
// recorded starting state, so #265's parallel-agent hazard doesn't apply.
// Non-infra repos and foreign targets stay blocked.
const ceremony = { repoKey: mainKey, branch: "feat/2", original: "main" };
ok("M3 #376: agent-infra switch-existing to ORIGINAL baseline → allowed (reBaseline)", (() => {
  const d = decideM3({ branchOp: { op: "switch-existing", target: "main" }, isAgentInfra: true, baseline: ceremony, repoKey: mainKey });
  return d?.reBaseline === "main" && !d?.block;
})());
ok("M3 #376: foreign target (≠ original) still blocks in agent-infra", (() => {
  const d = decideM3({ branchOp: { op: "switch-existing", target: "feat/other" }, isAgentInfra: true, baseline: ceremony, repoKey: mainKey });
  return d?.block === true;
})());
ok("M3 #376: ORIGINAL-baseline switch still blocks in NON-infra repos (worktrees only)", (() => {
  const d = decideM3({ branchOp: { op: "switch-existing", target: "main" }, isAgentInfra: false, baseline: ceremony, repoKey: mainKey });
  return d?.block === true;
})());
ok("M3 #376: original-baseline switch in a DIFFERENT repo (repoKey mismatch) blocks", (() => {
  const d = decideM3({ branchOp: { op: "switch-existing", target: "main" }, isAgentInfra: true, baseline: ceremony, repoKey: "other-repo-key" });
  return d?.block === true;
})());
ok("M3 #376: no recorded original → switch-existing blocks (fail-closed)", (() => {
  const d = decideM3({ branchOp: { op: "switch-existing", target: "main" }, isAgentInfra: true, baseline: { repoKey: mainKey, branch: "feat/2" }, repoKey: mainKey });
  return d?.block === true;
})());
ok("M3 #376: detached start (original null) → switch-existing blocks", (() => {
  const d = decideM3({ branchOp: { op: "switch-existing", target: "main" }, isAgentInfra: true, baseline: { repoKey: mainKey, branch: "feat/2", original: null }, repoKey: mainKey });
  return d?.block === true;
})());
ok("M3 #376: contended-start record (original null fallback) → switch-existing blocks", (() => {
  // _recordBaseline (pendingBaseline path) stores original: null — the tree may
  // already sit on another session's branch, so the return must fail closed.
  const d = decideM3({ branchOp: { op: "switch-existing", target: "main" }, isAgentInfra: true, baseline: { repoKey: mainKey, branch: "feat/2", head: "x", original: null }, repoKey: mainKey });
  return d?.block === true;
})());
ok("M3 #376: target-less switch-existing (symbolic-ref/update-ref) still blocks", (() => {
  const d = decideM3({ branchOp: { op: "switch-existing" }, isAgentInfra: true, baseline: ceremony, repoKey: mainKey });
  return d?.block === true;
})());
ok("M3 #376: prev-branch '-' never equals the original → blocks", (() => {
  const d = decideM3({ branchOp: { op: "switch-existing", target: "-" }, isAgentInfra: true, baseline: ceremony, repoKey: mainKey });
  return d?.block === true;
})());
ok("M3 #594: ref-write (symbolic-ref refs/heads/<b>) BLOCKS — no carve-out applies", (() => {
  const d = decideM3({ branchOp: { op: "ref-write", target: "main" }, isAgentInfra: true, baseline: ceremony, repoKey: mainKey, currentBranch: "main" });
  return d?.block === true && d?.reBaseline === undefined;
})());
ok("M3 #594: ref-write never re-baselines even when the target IS the original", (() => {
  // `symbolic-ref refs/heads/main HEAD` on a session whose original is `main`
  // must not be mistaken for the #376 return-to-original re-baseline.
  const d = decideM3({ branchOp: { op: "ref-write", target: "main" }, isAgentInfra: true, baseline: { repoKey: mainKey, branch: "feat/2", original: "main" }, repoKey: mainKey, currentBranch: "feat/2" });
  return d?.block === true && d?.reBaseline === undefined;
})());
ok("M3 #594: `update-ref --stdin` ref-write(null) blocks too", (() => {
  const d = decideM3({ branchOp: { op: "ref-write", target: null }, isAgentInfra: true, baseline: ceremony, repoKey: mainKey });
  return d?.block === true;
})());
ok("M3 #594: alias-opaque blocks and names the indirection", (() => {
  const d = decideM3({ branchOp: { op: "alias-opaque", name: "br" }, isAgentInfra: true, baseline: ceremony, repoKey: mainKey });
  return d?.block === true && /git br/.test(d.reason) && /alias/i.test(d.reason);
})());
ok("M3 #376: other branch-state ops stay blocked (agent-infra, force/orphan/detach/force-create)", (() => {
  return ["force", "orphan", "detach", "force-create"]
    .every((op) => decideM3({ branchOp: { op }, isAgentInfra: true, baseline: ceremony, repoKey: mainKey })?.block === true);
})());
ok("M3 #376: sanctioned return does NOT fire M1 deviation (re-baseline silences next M1)", (() => {
  // Mid-ceremony state built directly (create-new can no longer re-baseline in
  // the hub — #626 blocks it; the re-based state now arises from an own-baseline
  // rename or a legacy/hatch ceremony): baseline.branch = feat/2, original = main.
  let s = { repoKey: mainKey, branch: "feat/2", original: "main" };
  if (decideM1("feat/2", s.branch) !== null) return false; // on own branch: no warn
  // sanctioned return to the ORIGINAL baseline → re-baseline back to main
  const r = decideM3({ branchOp: { op: "switch-existing", target: "main" }, isAgentInfra: true, baseline: s, repoKey: mainKey });
  if (r?.reBaseline !== "main" || r?.block) return false;
  s = { ...s, branch: r.reBaseline };
  // post-return: baseline.branch == main == current; original untouched → no M1 warn
  return s.branch === "main" && s.original === "main" && decideM1("main", s.branch) === null;
})());
ok("M3 #376: original is preserved across re-baselines (immutable)", (() => {
  let s = { repoKey: mainKey, branch: "feat/2", original: "main" };
  const r = decideM3({ branchOp: { op: "switch-existing", target: "main" }, isAgentInfra: true, baseline: s, repoKey: mainKey });
  s = { ...s, branch: r.reBaseline }; // spread-style re-baseline mirrors _rebaseline
  return s.branch === "main" && s.original === "main";
})());

// ── ownershipAllowed ───────────────────────────────────────────────────────
// NOTE (#1144): the sync arm (pull/merge/rebase) is EFFECT-gated — it needs an
// `effect` record from the caller and never fires on the verb alone. See the
// #1144 block below for the predicate's own assertions.
ok("allow: merge own branch w/o effect evidence → refused (fail closed)", ownershipAllowed({ opKind: "merge", currentBranch: "feat/1", baselineBranch: "feat/1" }) === false);
ok("allow: merge off-baseline false", ownershipAllowed({ opKind: "merge", currentBranch: "main", baselineBranch: "feat/1" }) === false);
ok("allow: push own target", ownershipAllowed({ opKind: "push", currentBranch: "feat/1", baselineBranch: "feat/1", targets: ["feat/1"] }) === true);
ok("allow: push foreign target false", ownershipAllowed({ opKind: "push", currentBranch: "feat/1", baselineBranch: "feat/1", targets: ["main"] }) === false);
ok("allow: push multi all-own", ownershipAllowed({ opKind: "force-push", currentBranch: "feat/1", baselineBranch: "feat/1", targets: ["feat/1"] }) === true);
ok("allow: push multi with foreign false", ownershipAllowed({ opKind: "force-push", currentBranch: "feat/1", baselineBranch: "feat/1", targets: ["feat/1", "other/2"] }) === false);
ok("allow: push-delete own", ownershipAllowed({ opKind: "push-delete", currentBranch: "feat/1", baselineBranch: "feat/1", targets: ["feat/1"] }) === true);
ok("allow: branch -D own", ownershipAllowed({ opKind: "branch-force-delete", currentBranch: "feat/1", baselineBranch: "feat/1", targets: ["feat/1"] }) === true);
ok("allow: branch -D foreign false", ownershipAllowed({ opKind: "branch-force-delete", currentBranch: "feat/1", baselineBranch: "feat/1", targets: ["other"] }) === false);
// #376 review fold-in: after the sanctioned ceremony return (baseline main
// again), LOCAL delete of the branch THIS session created stays allowed; the
// baseline-only semantics for everything else (incl. pushes) are unchanged.
ok("allow: branch -D pid-owned post-return", ownershipAllowed({ opKind: "branch-force-delete", currentBranch: "main", baselineBranch: "main", targets: ["feat/2"], ownedBranches: ["feat/2"] }) === true);
ok("allow: branch -D not-owned post-return false", ownershipAllowed({ opKind: "branch-force-delete", currentBranch: "main", baselineBranch: "main", targets: ["feat/2"] }) === false);
ok("allow: branch -D owned+baseline mixed all-own", ownershipAllowed({ opKind: "branch-force-delete", currentBranch: "main", baselineBranch: "main", targets: ["main", "feat/2"], ownedBranches: ["feat/2"] }) === true);
// #543: multi-target -D all-targets discipline — git performs PARTIAL deletes
// (`git branch -D main feat/other` refuses the checked-out main but deletes
// feat/other, rc=1), so EVERY target must be ⊆ baseline∪owned: a list whose
// FIRST target is baseline/owned but whose TRAILING target is foreign must
// deny (pre-fix the classifier fed only the first target, letting the foreign
// trailing branch delete unguarded).
ok("allow: branch -D first=baseline trailing=foreign false", ownershipAllowed({ opKind: "branch-force-delete", currentBranch: "main", baselineBranch: "main", targets: ["main", "feat/other"] }) === false);
ok("allow: branch -D first=owned trailing=foreign false", ownershipAllowed({ opKind: "branch-force-delete", currentBranch: "main", baselineBranch: "main", targets: ["feat/2", "feat/other"], ownedBranches: ["feat/2"] }) === false);
ok("allow: branch -D multi all-owned allowed", ownershipAllowed({ opKind: "branch-force-delete", currentBranch: "feat/1", baselineBranch: "feat/1", targets: ["feat/1", "feat/1"] }) === true);
ok("allow: branch -D master protected even if listed owned (never trunk)", ownershipAllowed({ opKind: "branch-force-delete", currentBranch: "main", baselineBranch: "main", targets: ["master"], ownedBranches: ["master"] }) === false);
ok("allow: branch -D owned off-baseline false", ownershipAllowed({ opKind: "branch-force-delete", currentBranch: "feat/1", baselineBranch: "main", targets: ["feat/2"], ownedBranches: ["feat/2"] }) === false);
ok("allow: push of owned branch stays baseline-only", ownershipAllowed({ opKind: "push", currentBranch: "main", baselineBranch: "main", targets: ["feat/2"], ownedBranches: ["feat/2"] }) === false);
// ⛔ #608: the owned set is a per-pid `Set` in index.ts (the live caller hands
// ownershipAllowed the same Set it hands decideM3, whose ownership arm accepts
// Set OR array). These rows pinned nothing here because every row above passes
// an ARRAY — and `(ownedBranches || []).filter(…)` threw
// `TypeError: … .filter is not a function` on the real shape, which pi turns
// into a BLOCK: the #376 post-ceremony delete allowance was refused by a crash
// for every session that had renamed its own baseline in that repo.
ok("allow #608: branch -D pid-owned, Set shape (the live caller's shape) → allowed", ownershipAllowed({ opKind: "branch-force-delete", currentBranch: "main", baselineBranch: "main", targets: ["feat/2"], ownedBranches: new Set(["feat/2"]) }) === true);
ok("allow #608: Set shape, not-owned → false (no accidental union with the baseline)", ownershipAllowed({ opKind: "branch-force-delete", currentBranch: "main", baselineBranch: "main", targets: ["feat/other"], ownedBranches: new Set(["feat/2"]) }) === false);
ok("allow #608: Set shape, multi-target with a trailing foreign branch → false", ownershipAllowed({ opKind: "branch-force-delete", currentBranch: "main", baselineBranch: "main", targets: ["feat/2", "feat/other"], ownedBranches: new Set(["feat/2"]) }) === false);
ok("allow #608: Set shape, trunk stays protected even when listed owned", ownershipAllowed({ opKind: "branch-force-delete", currentBranch: "main", baselineBranch: "main", targets: ["master"], ownedBranches: new Set(["master"]) }) === false);
ok("allow #608: an unexpected shape (neither Set nor array) degrades to empty, never throws", ownershipAllowed({ opKind: "branch-force-delete", currentBranch: "main", baselineBranch: "main", targets: ["feat/2"], ownedBranches: { size: 1 } }) === false);
ok("allow: bare pull own w/o effect evidence → refused (fail closed)", ownershipAllowed({ opKind: "pull", currentBranch: "feat/1", baselineBranch: "feat/1" }) === false);

// ── #1144: the sync allowance is EFFECT-shaped, not verb-shaped ────────────
// Live 2026-09-17: `git rebase origin/main` on the SHARED tortoise hub's main
// moved that branch under 11 live sessions with NO hatch, while
// `git reset --hard origin/main` — a comparable branch move — was refused and
// demanded AGENT_ALLOW_MAIN_EDITS=1. The allowance fired on the VERB; it now
// fires only on the EFFECT: own-repo scope + a clean shared tree + a PROVABLE
// fast-forward (which cannot move the tip backwards or rewrite a commit).
const pEff = (verb, over = {}) => ({ verb, ffOnly: false, rebaseEffect: false, leavesDirty: false, ...over });
const syncAllow = (opKind, parsed, over = {}) => ownershipAllowed({
  opKind, currentBranch: "main", baselineBranch: "main",
  effect: { parsedEffect: parsed, onlyGitInvocation: true, scopeOwnRepo: true, treeClean: true, ...over },
});
// B1 — the reported defect: a rebase on the shared baseline branch.
ok("#1144 B1: `rebase` on the shared baseline branch is REFUSED",
  syncAllow("rebase", pEff("rebase", { rebaseEffect: true })) === false);
ok("#1144 B1: `rebase` stays refused with a clean tree + own-repo scope",
  syncAllow("rebase", pEff("rebase", { rebaseEffect: true }), { treeClean: true, scopeOwnRepo: true }) === false);
// The allowance's genuine purpose survives: a provable fast-forward.
ok("#1144: `pull --ff-only` on the own baseline + clean tree is ALLOWED",
  syncAllow("pull", pEff("pull", { ffOnly: true })) === true);
ok("#1144: `merge --ff-only` on the own baseline + clean tree is ALLOWED",
  syncAllow("merge", pEff("merge", { ffOnly: true })) === true);
// B2 — the same rewriting EFFECT reached through another verb spelling.
ok("#1144 B2: `pull --rebase` is REFUSED (rewriting effect via a pull verb)",
  syncAllow("pull", pEff("pull", { ffOnly: true, rebaseEffect: true })) === false);
ok("#1144 B2: bare `pull` is REFUSED (pull.rebase config can make it a rebase)",
  syncAllow("pull", pEff("pull")) === false);
ok("#1144 B2: bare `merge` is REFUSED (a non-ff merge is not a fast-forward)",
  syncAllow("merge", pEff("merge")) === false);
ok("#1144 B2: `merge --squash` is REFUSED (leaves staged state in the shared tree)",
  syncAllow("merge", pEff("merge", { ffOnly: true, leavesDirty: true })) === false);
// B3 — per-repo scope: without it the allowance is repo-agnostic (its comment
// says "agent-infra main" while it fires for ANY repo's main).
ok("#1144 B3: a sync op in a DIFFERENT repo than the baseline is REFUSED",
  syncAllow("pull", pEff("pull", { ffOnly: true }), { scopeOwnRepo: false }) === false);
ok("#1144: a DIRTY shared tree refuses even the fast-forward form",
  syncAllow("pull", pEff("pull", { ffOnly: true }), { treeClean: false }) === false);
// An UNVERIFIABLE flag proof refuses: `--` makes `--ff-only` a path/ref name,
// and a shell expansion is resolved AFTER the guard's read (`$(echo --no-ff)`).
ok("#1144: an UNVERIFIABLE effect (`--` terminator / dynamic token) is REFUSED",
  syncAllow("pull", pEff("pull", { ffOnly: true, unverifiable: true })) === false);
// Compound closure: the parsed record describes the FIRST sync op, so a
// command with ANY other git invocation (e.g. `pull --ff-only && rebase`) must
// not ride the first op's fast-forward evidence.
ok("#1144: a command with another git invocation is REFUSED (first-op evidence is not the command's effect)",
  syncAllow("pull", pEff("pull", { ffOnly: true }), { onlyGitInvocation: false }) === false);
// Fail closed on absent/incomplete evidence — the anti-bypass property: a
// caller that supplies no effect record can never satisfy the sync arm.
ok("#1144: no effect record at all → REFUSED",
  ownershipAllowed({ opKind: "rebase", currentBranch: "main", baselineBranch: "main" }) === false);
ok("#1144: no parsedEffect → REFUSED", syncAllow("pull", null) === false);
ok("#1144: non-object effect → REFUSED",
  ownershipAllowed({ opKind: "pull", currentBranch: "main", baselineBranch: "main", effect: "yes" }) === false);

// ── Lock lifecycle ─────────────────────────────────────────────────────────
ok("#4413 lock isolation: lockDir resolves to per-run temp dir, never live ~/.pi/agent/locks",
  lockDir() === TEST_LOCKS_DIR && lockDir() !== join(homedir(), ".pi", "agent", "locks"),
  `lockDir=${lockDir()}`);
const lockKey = repoKey(MAIN);
const PID = process.pid; // a REAL live pid — the fake-pid stale-steal must not interfere
const L = acquireRepoLock(lockKey, PID, { timeoutMs: 500, retryMs: 50 });
ok("lock: acquired", L.held === true, JSON.stringify(L));
ok("lock: same-pid re-entrant", acquireRepoLock(lockKey, PID, { timeoutMs: 100 }).reentrant === true);
// contention: a DIFFERENT (foreign) pid against a LIVE holder must fail fast
const C = acquireRepoLock(lockKey, 9999, { timeoutMs: 300, retryMs: 50 });
ok("lock: foreign pid contends", C.held === false, JSON.stringify(C));
releaseRepoLock(lockKey, PID);
ok("lock: released", existsSync(L.lockPath) === false);
// stale-steal via age on a LIVE pid (holder alive but lock older than maxAge)
const L2 = acquireRepoLock(lockKey, PID);
ok("lock: re-acquired after release", L2.held === true);
releaseRepoLock(lockKey, PID);
const L3 = acquireRepoLock(lockKey, PID, { maxAgeMs: 1, retryMs: 10 });
ok("lock: age-based stale steal (live pid, old lock)", L3.held === true, JSON.stringify(L3));
releaseRepoLock(lockKey, PID);
// corrupt lock file → stale
writeFileSync(join(lockDir(), `${createHash("sha1").update(lockKey).digest("hex")}.lock`), "not-json");
const L4 = acquireRepoLock(lockKey, 5555, { retryMs: 10 });
ok("lock: corrupt → stale-steal", L4.held === true, JSON.stringify(L4));
releaseRepoLock(lockKey, 5555);
// real second-process contention (spawned child holds)
const child = spawnSync("node", ["-e", `
  import("${join(process.cwd(), "extensions", "shared", "branch-ownership.mjs")}").then(async (m) => {
    const key = ${JSON.stringify(lockKey)};
    const l = m.acquireRepoLock(key, 7777, { timeoutMs: 3000 });
    console.log("CHILD_HELD=" + l.held);
    await new Promise(r => setTimeout(r, 1500));
    m.releaseRepoLock(key, 7777);
  });
`], { encoding: "utf-8", timeout: 10_000 });
ok("lock: child acquired", /CHILD_HELD=true/.test(child.stdout), child.stdout);
const L5 = acquireRepoLock(lockKey, PID, { timeoutMs: 2500, retryMs: 100 });
ok("lock: parent waits for child release then acquires", L5.held === true, JSON.stringify(L5));
releaseRepoLock(lockKey, PID);

// ── #2277: a lane rooted OUTSIDE a repo can advance it, but only on proof ──
// Measured 2026-10-21 on the agent-infra hub: `0 ahead / 76 behind origin/main`,
// clean, and BOTH lossless recovery verbs refused — so the fleet ran a
// 76-commit-stale rail (#2264's `--expect-head` absent from the checkout). The
// allowance required baseline.repoKey === the sync op's repoKey, which a lane
// rooted in another repo can never satisfy. The replacement is a MEASURED
// proof, and these assertions pin every way it can be unearned.
{
  // origin (bare) → seed clone → target clones, so upstream/refs/remotes exist.
  const fOrigin = join(ROOT, "ff-origin.git");
  // #2581 — the bare repo starts EMPTY, so the branch every clone below checks out is named by
  // `init.defaultBranch` from the box's EFFECTIVE config (this suite reads the global channel,
  // `~/.gitconfig`). Where it is unset (a CI runner, a fresh cell) git names it `master` and the
  // fixture's own `git push -q origin main` below dies with `error: src refspec main does not
  // match any` — a message that names the refspec, never the cause. Measured 2026-10-23: this
  // file and main-worktree-guard/test-module-load.mjs were main's only two reds while both were
  // green on a box whose config supplied the value. Name the branch in the FIXTURE (`-b main`,
  // the repo-wide idiom): the suite's verdict is then a function of this commit, not the box.
  git(ROOT, `init -q --bare -b main "${fOrigin}"`);
  const seed = join(ROOT, "ff-seed");
  git(ROOT, `clone -q "${fOrigin}" "${seed}"`);
  git(seed, "config user.email t@bo.local && git config user.name bo-test");
  writeFileSync(join(seed, "a.txt"), "a\n");
  git(seed, "add a.txt && git commit -qm c1 && git push -q origin main");

  const behind = join(ROOT, "ff-behind");
  git(ROOT, `clone -q "${fOrigin}" "${behind}"`);
  git(behind, "config user.email t@bo.local && git config user.name bo-test");
  writeFileSync(join(seed, "b.txt"), "b\n");
  git(seed, "add b.txt && git commit -qm c2 && git push -q origin main");
  git(behind, "fetch -q origin");

  const equal = join(ROOT, "ff-equal");
  git(ROOT, `clone -q "${fOrigin}" "${equal}"`);

  const bare = join(ROOT, "ff-bare");
  // #2581 — unused fixture: created here and never referenced again, so it needs no pin. The set
  // that DOES need one is the EMPTY-bare repos that get CLONED — in this file that is
  // `ff-origin.git` alone (the `bare.git` at the top is a `clone --bare` of a non-empty repo and
  // is used only as a git-dir/cwd target). Annotated because this is the file's second
  // `init --bare`: a reader grepping for "the sites that need a pin" must not add one here or
  // conclude the pin set is incomplete.
  git(ROOT, `init -q --bare "${bare}"`);

  const pBehind = fastForwardOntoUpstreamProof(behind, "main");
  ok("#2277 proof: a clean checkout strictly BEHIND its upstream is proven fast-forwardable",
    pBehind.ok === true, JSON.stringify(pBehind));
  const pEqual = fastForwardOntoUpstreamProof(equal, "main");
  ok("#2277 proof: a checkout already EQUAL to upstream is not admitted (nothing to fast-forward)",
    pEqual.ok === false && /already equals its upstream/.test(pEqual.why ?? ""), JSON.stringify(pEqual));
  const pWrongBranch = fastForwardOntoUpstreamProof(behind, "feat/other");
  ok("#2277 proof: a non-default branch is refused (the hub's default branch is measured, not assumed)",
    pWrongBranch.ok === false && /not its default branch/.test(pWrongBranch.why ?? ""), JSON.stringify(pWrongBranch));
  git(behind, "checkout -q -b feat/ahead && echo local > local.txt && git add local.txt && git commit -qm local");
  const pAhead = fastForwardOntoUpstreamProof(behind, "main");
  ok("#2277 proof: an off-default branch carrying local work is refused",
    pAhead.ok === false, JSON.stringify(pAhead));
  git(behind, "checkout -q main && git merge -q --no-edit feat/ahead");
  const pDiverged = fastForwardOntoUpstreamProof(behind, "main");
  ok("#2277 proof: a DIVERGED default branch is refused (fast-forward cannot apply)",
    pDiverged.ok === false && /diverged or is ahead/.test(pDiverged.why ?? ""), JSON.stringify(pDiverged));
  const noUp = join(ROOT, "ff-no-upstream");
  git(ROOT, `clone -q "${fOrigin}" "${noUp}"`);
  git(noUp, "config user.email t@bo.local && git config user.name bo-test && git branch --unset-upstream");
  const pNoUpstream = fastForwardOntoUpstreamProof(noUp, "main");
  ok("#2277 proof: a branch with NO configured upstream is refused (unknown target)",
    pNoUpstream.ok === false && /no configured upstream/.test(pNoUpstream.why ?? ""), JSON.stringify(pNoUpstream));
  const pWorktree = fastForwardOntoUpstreamProof(WT, "feat/wt");
  ok("#2277 proof: a LINKED WORKTREE is refused (this arm is the shared main checkout only)",
    pWorktree.ok === false && /LINKED WORKTREE/.test(pWorktree.why ?? ""), JSON.stringify(pWorktree));
  const pNoCwd = fastForwardOntoUpstreamProof(null, "main");
  ok("#2277 proof: an unresolvable checkout is refused (fail closed)", pNoCwd.ok === false, JSON.stringify(pNoCwd));

  // ── the predicate: the foreign arm must keep EVERY #1144 condition ──
  const fEff = (parsed, over = {}) => ({
    parsedEffect: { verb: "pull", ffOnly: true, rebaseEffect: false, leavesDirty: false, unverifiable: false, positionals: [], ...parsed },
    onlyGitInvocation: true, scopeOwnRepo: false, treeClean: true, foreignHubFastForward: true, ...over,
  });
  ok("#2277: a PROVEN foreign fast-forward (clean, own default branch, ancestor) is ALLOWED",
    syncEffectAllowed(fEff({})) === true);
  ok("#2277: the foreign arm without the proof is REFUSED (the flag is not a bypass)",
    syncEffectAllowed(fEff({}, { foreignHubFastForward: false })) === false);
  ok("#2277: the foreign arm still requires ffOnly — a bare `pull` is REFUSED",
    syncEffectAllowed(fEff({ ffOnly: false })) === false);
  ok("#2277: the foreign arm still requires a CLEAN tree",
    syncEffectAllowed(fEff({}, { treeClean: false })) === false);
  ok("#2277: the foreign arm still requires the sync to be the ONLY git invocation",
    syncEffectAllowed(fEff({}, { onlyGitInvocation: false })) === false);
  ok("#2277: the foreign arm still refuses a rebase EFFECT",
    syncEffectAllowed(fEff({ rebaseEffect: true })) === false);
  ok("#2277: the foreign arm still refuses an UNVERIFIABLE flag proof",
    syncEffectAllowed(fEff({ unverifiable: true })) === false);
  ok("#2277: the foreign arm still refuses an op that leaves staged state",
    syncEffectAllowed(fEff({ leavesDirty: true })) === false);
  ok("#2277: the foreign arm still fails closed with NO parsed effect",
    syncEffectAllowed({ ...fEff({}), parsedEffect: null }) === false);

  // ownershipAllowed: the proof replaces the session-baseline requirement for a
  // sync op ONLY — a session with no baseline at all is admitted here, which is
  // the defect this issue names.
  ok("#2277: ownershipAllowed admits a proven foreign fast-forward with NO session baseline",
    ownershipAllowed({ opKind: "pull", currentBranch: "main", baselineBranch: null, effect: fEff({}) }) === true);
  ok("#2277: ownershipAllowed still refuses it when the proof flag is absent",
    ownershipAllowed({ opKind: "pull", currentBranch: "main", baselineBranch: null, effect: fEff({}, { foreignHubFastForward: false }) }) === false);
  ok("#2277: the foreign arm does not launder a rewriting op (rebase) into the allowance",
    ownershipAllowed({ opKind: "rebase", currentBranch: "main", baselineBranch: null, effect: fEff({ rebaseEffect: true }) }) === false);
  ok("#2277: the foreign arm does not cover non-sync ops (push) with no baseline",
    ownershipAllowed({ opKind: "push", currentBranch: "main", baselineBranch: null, targets: ["main"], effect: fEff({}) }) === false);
}

// cleanup — ROOT owns TEST_LOCKS_DIR (join(ROOT, "locks")), so removing ROOT
// cleans all test locks without ever touching live ~/.pi/agent/locks (#4413).
rmSync(ROOT, { recursive: true, force: true });

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail > 0 ? 1 : 0);
