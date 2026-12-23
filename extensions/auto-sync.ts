// auto-sync.ts — Level-1 machine sync for agent-infra (session_start)
//
// On session start, if AGENT_INFRA_PATH is set:
//   - ANY unmerged index entry → LOUD banner with the offending paths + a
//     code-aware remedy, in every mode, and no pull attempt (#1661). The banner
//     distinguishes a live merge/rebase/cherry-pick/revert (finish or abort it)
//     from the abandoned index-only state the issue measured — a rebase INVERTS
//     --ours/--theirs, so a blanket --theirs is unsafe there.
//   - fetch origin and compare HEAD vs origin/main
//   - behind → AGENT_SYNC_MODE=auto  : run sync.sh (pull --ff-only + refresh config)
//   - behind → AGENT_SYNC_MODE=warn  : print a hint to run `cd "$AGENT_INFRA_PATH" && ./sync.sh`
//   - behind ≥ AGENT_SYNC_STALE_COMMITS (default 25) → staleness banner (#1661)
//   - print mode → never pulls, but traces staleness instead of returning
//     silently, so a sub-agent's environment is not invisibly stale (#1661)
//   - ahead  → report unpushed commits + push hint (informational; never pushes)
//   - diverged → surface git status/log guidance + next step (ff blocked)
//   - current → silent
//
// Safety: only ever pulls (never pushes). sync.sh fails loudly on divergence.
// Secrets never sync: auth.json and env vars stay machine-local by design.

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { existsSync, lstatSync, readFileSync, readlinkSync, readdirSync, realpathSync, rmSync, statSync } from "node:fs";
import { createHash } from "node:crypto";
import { dirname, join, resolve } from "node:path";
import { execSync, execFileSync } from "node:child_process";
import { isPrintMode } from "./shared/print-mode.js";
import { repoKey, acquireRepoLock, releaseRepoLock } from "./shared/branch-ownership.mjs";

export function shortHead(repo: string, ref = "HEAD"): string {
  try {
    // ⛔ STDERR IS SWALLOWED (review round 2, finding 2). `execSync` inherits the child's stderr, and
    // the new deployed-tree arms call this on paths that are DELIBERATELY absent (`<home>/harness` on
    // a non-deploying box, a pin root that is not a git repo) — so every session start on exactly the
    // box this change fixes printed `fatal: cannot change to …`. The false banner was replaced by a
    // `fatal:` on the same line of the same session start: same user-visible defect, new spelling.
    // `stdio: ["ignore","pipe","ignore"]` keeps stdout (the sha) and drops the diagnostics; it is
    // already this file's idiom (`stdio: "ignore"` at the sync/auto paths).
    return execSync(`git -C "${repo}" rev-parse --short ${ref}`, {
      encoding: "utf-8",
      stdio: ["ignore", "pipe", "ignore"],
    }).trim();
  } catch {
    return "?";
  }
}

export interface ManagedSkillsSetupStatus {
  incomplete: boolean;
  status: string;
  moved: boolean | string;
  actualHead: string;
  skillOutcome: string;
  scriptsPhase: string;
  cause: string | null;
  statusCmd: string;
  pendingJournal: boolean;
  suppressed: boolean;
}

function shellSingleQuote(value: string): string {
  return `'${value.replace(/'/g, "'\\''")}'`;
}

function canonicalizePathPreservingTail(target: string): string {
  const abs = resolve(target);
  const suffix: string[] = [abs.slice(dirname(abs).length).replace(/^\/+/, "")];
  let cur = dirname(abs);
  while (cur !== dirname(cur)) {
    try {
      const real = realpathSync(cur);
      return join(real, ...suffix.reverse());
    } catch {
      suffix.push(cur.slice(dirname(cur).length).replace(/^\/+/, ""));
      cur = dirname(cur);
    }
  }
  return abs;
}

export function readManagedSkillsSetupStatus(
  infraPath: string,
  home: string = process.env.HOME ?? "",
  stateDirOverride?: string,
): ManagedSkillsSetupStatus | null {
  if (!home && !stateDirOverride) return null;
  const destSkills = resolve(join(home, ".pi", "agent", "skills"));
  const canonical = canonicalizePathPreservingTail(destSkills);
  const stateRoot = stateDirOverride
    ? resolve(stateDirOverride)
    : process.env.TORTOISE_SKILLS_STATE_DIR
      ? resolve(process.env.TORTOISE_SKILLS_STATE_DIR)
      : join(dirname(canonical), "state", "tortoise-skills-managed");
  const key = createHash("sha256").update(canonical).digest("hex");
  const pState = join(stateRoot, "destinations", key);
  const statusCmd = `node ${shellSingleQuote(join(infraPath, "scripts", "sync-tortoise-skills.mjs"))} --status ${shellSingleQuote(destSkills)}`;
  const hasJournal = existsSync(join(pState, "journal.json"));
  let raw: Record<string, unknown> | null = null;
  try {
    const sp = join(pState, "setup-status.json");
    if (existsSync(sp)) raw = JSON.parse(readFileSync(sp, "utf-8"));
  } catch {
    return {
      incomplete: true,
      status: "unreadable",
      moved: "unknown",
      actualHead: "unknown",
      skillOutcome: "unknown",
      scriptsPhase: "unknown",
      cause: "setup-status.json could not be parsed",
      statusCmd,
      pendingJournal: hasJournal,
      suppressed: false,
    };
  }
  let suppressed = false;
  try {
    const supPath = join(pState, "suppressed.json");
    if (existsSync(supPath)) {
      const sup = JSON.parse(readFileSync(supPath, "utf-8"));
      suppressed = Boolean(sup && typeof sup === "object" && Object.keys(sup).length > 0);
    }
  } catch {
    suppressed = false;
  }
  const st = typeof raw?.status === "string" ? raw.status : "none";
  const incomplete = hasJournal || st === "pending" || st === "incomplete" || st === "failed";
  if (!incomplete && !suppressed) return null;
  return {
    incomplete,
    status: hasJournal && st === "none" ? "pending-recovery" : st,
    moved: (raw?.moved as boolean | string | undefined) ?? "unknown",
    actualHead: typeof raw?.actualHead === "string" ? raw.actualHead : "unknown",
    skillOutcome: typeof raw?.skillOutcome === "string" ? raw.skillOutcome : "unknown",
    scriptsPhase: typeof raw?.scriptsPhase === "string" ? raw.scriptsPhase : "unknown",
    cause: typeof raw?.cause === "string" ? raw.cause : null,
    statusCmd,
    pendingJournal: hasJournal,
    suppressed,
  };
}

/**
 * The commit this box is PINNED to, as `<sha12>` (`~/.pi/agent/state/HARNESS-PIN`), or "" when the
 * record is absent, unreadable or not a sha. Empty means UNKNOWN, never "no pin" — the caller must
 * keep its plain wording in that case rather than invent a pin claim (agent-infra#10114).
 */
export function pinnedSha(home: string = process.env.HOME ?? ""): string {
  if (home === "") return "";
  try {
    const raw = readFileSync(join(home, ".pi", "agent", "state", "HARNESS-PIN"), "utf-8").trim();
    return /^[0-9a-f]{7,40}$/i.test(raw) ? raw.slice(0, 12) : "";
  } catch {
    return "";
  }
}

/**
 * The directories this box materialises pinned harness trees under, in the order a box names them:
 * `HARNESS_PIN_DIR` (what the installer, the units and the checker all read), then the historical
 * `<home>/harness` default. Used only to answer "is this pin a record about a tree that EXISTS here"
 * — never to decide WHICH tree runs (that is `check-deployed-drift.sh`'s job, from process argv).
 */
export function pinTreeRoots(home: string = process.env.HOME ?? ""): string[] {
  const roots: string[] = [];
  const env = process.env.HARNESS_PIN_DIR;
  if (env) roots.push(env);
  if (home !== "") roots.push(join(home, "harness"));
  return roots;
}

/**
 * Is this pin a record about a deployed tree this box ACTUALLY CARRIES? Used to keep
 * `pinMismatchLines` from claiming a deployment on a box that has none (agent-infra#10114).
 *
 * ⛔ ALL THREE SHAPES THE FLEET ITSELF ENUMERATES, NOT JUST THE ONE THIS CHANGE WAS CHASING (review
 * finding 1, verified against `harness-refresh.sh:394-398,500-507` and `cloud-cell-bringup.sh:996-998`).
 * A first revision accepted only `<root>/<pin12>`, which SILENCED two real deployments and so lost
 * the #10114 warning on exactly the boxes that carry it:
 *   1. `<root>/<sha12…>` — the per-commit child `apply` creates (the common shape);
 *   2. `<root>` ITSELF — "the legacy flat pin: the ROOT is the worktree";
 *   3. the directory `HARNESS_PIN_FILE` names — "the only record that can name a READ dir OUTSIDE the
 *      pin root" (the #2216 shape).
 * ⛔ AND A PREFIX, NOT AN EQUALITY (review finding 2): `pinnedSha` accepts a 7-char record and slices
 * to 12, so a short record could never equal a `<sha12>` directory name. Matching by prefix in both
 * directions makes the two agree about what "the same tree" means.
 */
export function pinTreeDeployed(pin: string, home: string = process.env.HOME ?? ""): boolean {
  if (pin === "") return false;
  const sameCommit = (dir: string): boolean => {
    const h = shortHead(dir);
    return h !== "?" && h !== "" && (pin.startsWith(h) || h.startsWith(pin));
  };
  for (const root of pinTreeRoots(home)) {
    // 1. the per-commit children. `startsWith` in both directions, because the record may be shorter
    //    than the directory name or (defensively) longer.
    try {
      for (const name of readdirSync(root)) {
        // ⛔ A SHA-SHAPED NAME, MATCHED IN BOTH DIRECTIONS (review round 3, findings 1-3 — this
        // corrects round 2's over-narrowing). The thing that was actually WRONG was the bare
        // `pin.startsWith(name)`: with no shape test, a directory literally named `0` (or `a`, or
        // `0123`) matched every pin and declared a deployment on a box that has none — the exact false
        // positive this function exists to prevent. The fix for that is the SHAPE TEST, not the loss of
        // the reverse arm: the record is written FULL-LENGTH (`harness-refresh.sh` `write_pin "$TIP"`,
        // `harness-apply-pass.sh` `$TREE_SHA`) and `pinnedSha` slices to 12, while a directory can be
        // named from a SHORTER abbreviation. An 8-character child was MEASURED on three cells
        // (2026-10-16; `pin_name_ok` in cloud-cell-supervisor.sh records it and widens the convention
        // to 7..40). Forward-only misses that pair, and the miss is silent: `pinTreeDeployed` says no
        // tree, so `pinMismatchLines` says nothing — silencing the #10114 warning on exactly the boxes
        // that carry a deployed harness.
        // 7..40 is the fleet's own convention for a pin directory name (`pin_name_ok`), and its lower
        // bound is also what closes `0` / `a` / `0123`: they are shorter than git's minimum
        // abbreviation, so no pin can start with one. `<pin12>-old` / `<pin12>.bak` never matched by
        // the REVERSE arm (the pin is shorter than they are); what closes them is this regex — they
        // are not pure hex.
        if (!/^[0-9a-f]{7,40}$/i.test(name) || !(name.startsWith(pin) || pin.startsWith(name))) continue;
        try {
          if (statSync(join(root, name)).isDirectory()) return true;
        } catch {
          /* raced or unreadable child — keep looking */
        }
      }
    } catch {
      /* absent or unreadable root — try the next */
    }
    // 2. the legacy flat pin: the ROOT itself is the worktree, so it is identified by its own HEAD.
    if (sameCommit(root)) return true;
  }
  // 3. the tree the PATH record names, which may live outside every pin root.
  const records: string[] = [];
  const envFile = process.env.HARNESS_PIN_FILE;
  if (envFile) records.push(envFile);
  if (home !== "") records.push(join(home, ".harness-path"));
  for (const rec of records) {
    try {
      const named = readFileSync(rec, "utf-8").split("\n")[0].trim();
      if (named !== "" && sameCommit(named)) return true;
    } catch {
      /* absent or unreadable record — try the next */
    }
  }
  return false;
}

/**
 * agent-infra#10114: `cd <checkout> && ./sync.sh` is the advertised repair command, and it is a TRAP
 * when `AGENT_INFRA_PATH` names a checkout that is not the pin — it fast-forwards THAT tree, and the
 * deployed harness keeps running the old code. Measured: the advertised command synced from an Aug-7
 * checkout (HEAD 3b9a41562) while the pin named a different commit, so following the instructions
 * changed nothing the box executes. Returns the correction lines (possibly empty) — EMPTY whenever
 * the pin is unknown, OR the checkout already IS the pin, OR the pin describes NO TREE THIS BOX
 * CARRIES, so the normal case stays quiet.
 *
 * ⛔ THE THIRD CONDITION IS A FIX, NOT A WIDENING (measured, 2026-11-02). A leftover
 * `~/.pi/agent/state/HARNESS-PIN` — a record from an earlier harness era, or a Mac that never
 * deployed a harness at all — made this function assert, on every session start, that "the box
 * EXECUTES" a tree that does not exist on that box. `harness/<pin12>` is the only evidence a pin
 * names a real deployment; without it the record describes nothing, and the honest answer is the
 * empty one this function already documents as its normal case. ⛔ ONE PREDICATE PER FACT (#1178):
 * "a live controller executes a GONE tree" is `check-deployed-drift.sh`'s `executes:` token, read
 * from process argv — NOT this banner, which reads a record. Reporting that fact from a record is
 * how a healthy box came to read as drifted.
 */
export function pinMismatchLines(repo: string, home: string = process.env.HOME ?? ""): string[] {
  const pin = pinnedSha(home);
  const head = shortHead(repo);
  if (pin === "" || head === "?" || head === "") return [];
  if (pin.startsWith(head) || head.startsWith(pin)) return [];
  // A pin that names no deployed tree on THIS box is not a claim about anything the box executes.
  if (!pinTreeDeployed(pin, home)) return [];
  return [
    `[auto-sync]    ⛔ this checkout is at ${head} but the PIN is ${pin} — ./sync.sh advances THIS tree, not the harness the box EXECUTES.`,
    `[auto-sync]    To advance the deployed harness: scripts/harness-apply-pass.sh (or cloud-cell-supervisor.sh apply --force --pin-only), then restart the controller from the pinned tree.`,
  ];
}

/** Commits HEAD is ahead of origin/main (0 when undetermined). */
export function aheadCount(repo: string): number {
  try {
    const out = execSync(`git -C "${repo}" rev-list --count origin/main..HEAD`, { encoding: "utf-8" }).trim();
    const n = Number(out);
    return Number.isInteger(n) ? n : 0;
  } catch {
    return 0;
  }
}

/** Commits origin/<branch> has that HEAD lacks (0 when undetermined). */
export function behindCount(repo: string, branch = "main"): number {
  try {
    const out = execSync(`git -C "${repo}" rev-list --count HEAD..origin/${branch}`, { encoding: "utf-8", timeout: 10_000 }).trim();
    const n = Number(out);
    return Number.isInteger(n) && n >= 0 ? n : 0;
  } catch {
    return 0;
  }
}

/** #1661: at or above this many commits behind origin/main the pin is reported
 * as a banner, not a one-line hint. Override with AGENT_SYNC_STALE_COMMITS. */
export const DEFAULT_STALE_COMMITS = 25;

/** #1663/#1664 (review): the branch HEAD is on, or "" when it cannot be read.
 * `git rev-parse --abbrev-ref HEAD` prints the literal `HEAD` on a detached
 * checkout — which is not a branch, and sync.sh's branch-ownership guard
 * refuses there too (#265), so the caller treats it as "not main". */
export function currentBranch(repo: string): string {
  try {
    return execSync(`git -C "${repo}" rev-parse --abbrev-ref HEAD`, { encoding: "utf-8", timeout: 5_000 }).trim();
  } catch {
    return "";
  }
}

export function stalenessThreshold(env: Record<string, string | undefined> = process.env): number {
  const raw = Number(env.AGENT_SYNC_STALE_COMMITS);
  return Number.isInteger(raw) && raw > 0 ? raw : DEFAULT_STALE_COMMITS;
}

/**
 * #1661 (2): the "your tooling is old" banner. EMPTY below `threshold` — a
 * one-commit-behind checkout is normal and must stay quiet. Above it, the
 * magnitude of the pin (the thing that was invisible) is stated explicitly.
 * Deterministic for a given repo — it SHELLS OUT to `git rev-parse
 * --abbrev-ref HEAD` (via `currentBranch`) and to `git rev-parse --short HEAD`
 * (via `shortHead`), so it is not pure; pass a real repo in tests.
 */
export function stalenessBanner(repo: string, behind: number, threshold: number): string[] {
  if (behind < threshold) return [];
  return [
    `[auto-sync] 🐌 your loaded extensions are ${behind} commits behind origin/main — this checkout is pinned at ${shortHead(repo)}.`,
    `[auto-sync]    extensions/ on disk is NOT what origin/main ships; a bug you are chasing may already be fixed there.`,
    syncRemedy(repo),
    // ⛔ THE PIN CORRECTION IS PRINTED AT THE HINT SITE, NOT HERE (review P2). The banner and the
    // `update available — run: …` hint both fire on the warn path, so carrying it in both showed the
    // reader the trap, the correction, the same trap, the same correction at every session start.
    // ⛔ EVERY SITE THAT RECOMMENDS A SYNC PRINTS `syncRemedy()` (review P2). It is printed at THREE
    // sites — the warn hint, DIVERGED and the auto-sync FAILED path — plus the two unmerged-conflict
    // remedies; only the WARN-HINT arm appends `pinLines`, because the pin correction answers a
    // different question (is this checkout the pin?) and the other arms already print their own cause.
    // Keeping the plain `cd <dir> && ./sync.sh` at ANY one of them re-opens #4149 AT THAT SITE: off
    // main the command is inert (exit 0, nothing pulled, nothing farmed) and the reader has no way to
    // tell. (History: this comment said "one site", true of the correction and false of the command —
    // review round 12, finding 6.)
  ];
}

/** #1663 / #1664 / #4149: the remedy line for a BEHIND checkout, branch-aware.
 *
 * sync.sh is INERT off main — its branch-ownership guard prints a notice and exits 0
 * (sync.sh, "checkout is not on main", #265). Handing that guard's own no-op to the
 * reader is the banner-contradicts-behaviour defect #1664 removed from the banner, so
 * the branch-aware form lives here and EVERY site that recommends a sync uses it — a
 * single site keeping the plain form re-opens the hole for that site (#4149: the
 * session_start `auto` path ran sync.sh off main, took its exit 0, and printed
 * `✅ agent-infra updated` over a farm that never ran).
 * An UNREADABLE branch keeps the plain remedy: an unread value must not invent a claim
 * about which branch we are on. */
export function syncRemedy(repo: string): string {
  const branch = currentBranch(repo);
  return branch !== "" && branch !== "main"
    ? `[auto-sync]    Sync: this checkout is on branch "${branch}", not main — ./sync.sh refuses there (branch-ownership guard, #265). Switch first: cd "${repo}" && git checkout main && ./sync.sh`
    : `[auto-sync]    Sync: cd "${repo}" && ./sync.sh`;
}

/** Unmerged porcelain codes — the `U*`/`AA`/`DD` conflict shapes (#1661). */
const UNMERGED_CODES = new Set(["DD", "AU", "UD", "UA", "DU", "AA", "UU"]);

/** #1661 (review): index STAGE SET → porcelain conflict code. The `git ls-files
 * -u` half of `unmergedEntries` is the fallback when `git status --porcelain -z`
 * throws (it exceeds its 1 MiB maxBuffer — ENOBUFS — on a large working tree),
 * and a single stage record is not enough: stage 1 appears in `DD` (base only)
 * AND in every both-sides shape (`UU`/`UD`/`DU`/`AA`), so recording only the
 * first record made a real `UU` look like "stage 1" and `remedyCommands`
 * recommended `git rm` — deleting a path that still had a live side. Each
 * stage-set → code mapping below was verified against live git output:
 * `UU`={1,2,3} `UD`={1,2} `DU`={1,3} `AA`={2,3} `AU`={2} `UA`={3} `DD`={1}. */
const STAGE_SET_CODES: Record<string, string> = {
  "1": "DD",
  "2": "AU",
  "3": "UA",
  "1,2": "UD",
  "1,3": "DU",
  "2,3": "AA",
  "1,2,3": "UU",
};

/** Map a path's full index-stage set to its porcelain conflict code (undefined
 * for an unrecognised set). Exported for direct unit testing. */
export function stageSetCode(stages: Iterable<number>): string | undefined {
  return STAGE_SET_CODES[[...stages].sort((a, b) => a - b).join(",")];
}

export interface UnmergedEntry { path: string; detail: string }

/**
 * #1661 (1): unmerged index entries — leftover stage-1/2/3 entries that make
 * every `git pull --ff-only` fail forever, whether they come from the abandoned
 * index-only state (no MERGE_HEAD) or a live merge/rebase/cherry-pick/revert
 * (caller distinguishes via `unmergedOp`). `git status --porcelain` supplies the
 * reader-friendly code (`UU`, `AA`, `DD`, …) and `git ls-files -u` the
 * authoritative stage list; they are UNIONED so a shape either source misses is
 * still caught. Never throws — this is a diagnostic, not a gate, so an
 * unreadable repo yields [] (no false alarm) rather than breaking session start.
 */
export function unmergedEntries(repo: string): UnmergedEntry[] {
  const found = new Map<string, string>();
  try {
    const recs = execFileSync("git", ["-C", repo, "status", "--porcelain", "-z"], { encoding: "utf-8", timeout: 15_000 }).split("\0");
    for (let i = 0; i < recs.length; i++) {
      const rec = recs[i];
      if (rec.length < 4) continue;
      const code = rec.slice(0, 2);
      // #1661 (review): porcelain-v1 -z emits an EXTRA NUL record after a
      // rename/copy — the ORIGINAL path (`R  <new>\0<old>\0`). Re-reading it as
      // `XY PATH` turns a benign `git mv` whose old name starts with an unmerged
      // code (e.g. "AUTHORS" → "AU") into a phantom entry with a truncated path
      // ("HORS"); session_start would then print the STUCK banner and return
      // while sync.sh's `git ls-files -u` is clean, freezing sync for the whole
      // session. Consume the original-path record.
      if (code[0] === "R" || code[0] === "C" || code[1] === "R" || code[1] === "C") {
        i++;
        continue;
      }
      if (UNMERGED_CODES.has(code)) found.set(rec.slice(3), code);
    }
  } catch { /* git unavailable / not a repo — no signal */ }
  try {
    // #1661 (review): collect the FULL stage set per path, then map it to the
    // porcelain code — see `STAGE_SET_CODES`. Reading only the first record
    // (stages are emitted ascending, so always "stage 1") downgraded a
    // both-sides conflict to a base-only one and recommended `git rm`.
    const stages = new Map<string, Set<number>>();
    for (const rec of execFileSync("git", ["-C", repo, "ls-files", "-u", "-z"], { encoding: "utf-8", timeout: 15_000 }).split("\0")) {
      const tab = rec.indexOf("\t");
      if (tab === -1) continue;
      const path = rec.slice(tab + 1);
      if (!path) continue;
      const stage = Number(rec.slice(0, tab).trim().split(/\s+/).pop());
      if (!Number.isInteger(stage)) continue;
      const set = stages.get(path) ?? new Set<number>();
      set.add(stage);
      stages.set(path, set);
    }
    for (const [path, set] of stages) {
      if (found.has(path)) continue; // porcelain's code wins when it is available
      found.set(path, stageSetCode(set) ?? `stages ${[...set].sort((a, b) => a - b).join(",")}`);
    }
  } catch { /* ignore */ }
  return [...found.entries()]
    .sort((a, b) => a[0].localeCompare(b[0]))
    .map(([path, detail]) => ({ path, detail }));
}

/**
 * #1661 (review): what, if anything, is mid-flight in the checkout. The
 * abandoned conflict the issue is about has NO sequencer state ("index-only");
 * a live merge/rebase/am/cherry-pick/revert leaves MERGE_HEAD / CHERRY_PICK_HEAD /
 * REVERT_HEAD or a rebase-merge|rebase-apply directory. The distinction matters
 * because the banner must not assert "no MERGE_HEAD" for a live merge, and a
 * rebase INVERTS --ours/--theirs relative to a merge, so the old blanket
 * `checkout --theirs` remedy could silently discard the user's commit. `git am`
 * is separated from `rebase` because it shares `.git/rebase-apply` yet its
 * remedy is `git am --continue`/`--abort`, not `git rebase ...` (git refuses).
 */
export type UnmergedOp = "index-only" | "merge" | "rebase" | "am" | "cherry-pick" | "revert";

export function unmergedOp(repo: string): UnmergedOp {
  let gitDir: string;
  try {
    // `--git-path` is cwd-relative (and a linked worktree's .git is a FILE), so
    // resolve the absolute per-worktree git dir once and join names onto it.
    gitDir = execFileSync("git", ["-C", repo, "rev-parse", "--absolute-git-dir"], { encoding: "utf-8", timeout: 5_000 }).trim();
  } catch {
    return "index-only";
  }
  const has = (name: string): boolean => gitDir.length > 0 && existsSync(join(gitDir, name));
  if (has("rebase-merge")) return "rebase";
  if (has("rebase-apply")) {
    // #1661 (review): `git am` shares .git/rebase-apply with `rebase --apply`.
    // The mode file discriminates: `applying` = am, `rebasing` = rebase
    // --apply. Labelling an am conflict "rebase" offered `git rebase
    // --continue`, which git refuses ("It looks like 'git am' is in
    // progress. Cannot rebase.").
    return has("rebase-apply/applying") ? "am" : "rebase";
  }
  if (has("CHERRY_PICK_HEAD")) return "cherry-pick";
  if (has("REVERT_HEAD")) return "revert";
  if (has("MERGE_HEAD")) return "merge";
  return "index-only";
}

/**
 * #1661 (review): single-quote a value for safe interpolation into a PRINTED
 * shell command. The banner's whole purpose is to hand the user (or a
 * sub-agent) a command to run, and an unmerged path is attacker-influenceable:
 * git permits `"`, backtick, `$`, `;` and `#` in filenames, so embedding one
 * inside double quotes is not quoting at all. Same shape as
 * `repo-freshness.ts:187` / `verification-gate/index.ts:3024`.
 */
export function shellQuoteSingle(s: string): string {
  return "'" + s.replace(/'/g, "'\\''") + "'";
}

/**
 * #1664 (review): a path safe to PRINT on a single line. Git filenames may
 * contain newlines and other control characters (git permits every byte except
 * `/` and NUL), and `unmergedBanner`'s audience is told to read its lines as
 * instructions — so a raw `\n` in a path forges extra `[auto-sync] …` lines
 * that are indistinguishable from the remedy lines the banner tells the reader
 * to run (message injection). `shellQuoteSingle` already insulates the
 * *executable* string from injection, but the printed form must also stay one
 * line. C-style escaping keeps the path recognisable. Pure.
 */
export function displayPath(p: string): string {
  return p.replace(/[\u0000-\u001f\u007f]/g, (c) => JSON.stringify(c).slice(1, -1));
}

/**
 * #1661 (review): a remedy valid for the entry's conflict shape. `--theirs`
 * needs index stage 3 and `--ours` needs stage 2; DD has neither and AU/UD lack
 * stage 3, DU/UA lack stage 2 — so the old hard-coded `--theirs` errored
 * ("path ... does not have their version") for those codes. The repo/path are
 * single-quote-escaped (see `shellQuoteSingle`) because these strings are
 * printed as commands to run. Pure.
 */
function remedyCommands(repo: string, e: UnmergedEntry): string[] {
  const r = shellQuoteSingle(repo);
  // `displayPath` keeps the printed command on ONE line — a raw newline in the
  // path would otherwise break the command block apart (#1664 review).
  const p = shellQuoteSingle(displayPath(e.path));
  const keepTheirs = `git -C ${r} checkout --theirs ${p} && git -C ${r} add ${p}`;
  const keepOurs = `git -C ${r} checkout --ours ${p} && git -C ${r} add ${p}`;
  const remove = `git -C ${r} rm ${p}`;
  switch (e.detail) {
    case "DD": // deleted on both sides — no stage 2 or 3
      return [`both sides deleted this path: ${remove}`];
    case "UD": // deleted by them — stage 2 only
      return [`origin deleted this path — keep yours: ${keepOurs}`, `or match origin: ${remove}`];
    case "DU": // deleted by us — stage 3 only
      return [`origin has this path and you deleted it — take origin's: ${keepTheirs}`];
    case "AU": // added by us — stage 2 only
      return [`you added this path — keep yours: ${keepOurs}`, `or match origin: ${remove}`];
    case "UA": // added by them — stage 3 only
      return [`origin added this path — take it: ${keepTheirs}`];
    case "UU":
    case "AA":
      return [`keep origin's version: ${keepTheirs}`, `or keep yours: ${keepOurs}`];
    default: // unknown detail (legacy "stage N" shape / unrecognised stage set)
      if (e.detail.includes("2")) return [`keep yours (stage 2): ${keepOurs}`];
      if (e.detail.includes("3")) return [`keep origin's version (stage 3): ${keepTheirs}`];
      // #1661 (review): a bare "stage 1" is NOT proof of a base-only entry —
      // stage 1 also exists in UU/UD/DU/AA, where `git rm` destroys a side the
      // user still wants. `unmergedEntries` now maps the full stage set to a
      // porcelain code (a genuine DD still hits `case "DD"` above), so an
      // ambiguous shape is inspected, never removed on a guess.
      return [`inspect: git -C ${r} status`, `then keep origin's version: ${keepTheirs}`];
  }
}

/**
 * #1661 (1): the LOUD banner for unmerged index entries. `op` (from
 * `unmergedOp`) selects the wording: the abandoned index-only conflict the issue
 * is about, or a live merge/rebase/cherry-pick/revert that must be concluded
 * before syncing. The remedy is chosen per conflict code (see remedyCommands)
 * rather than a blanket `--theirs`. No shell is run here (repo/paths are only
 * interpolated), so this is pure and unit-testable. Empty for a clean index.
 */
export function unmergedBanner(repo: string, entries: UnmergedEntry[], op: UnmergedOp = "index-only"): string[] {
  if (entries.length === 0) return [];
  const list: string[] = [`[auto-sync]    ${entries.length} unmerged path(s):`];
  for (const e of entries.slice(0, 6)) list.push(`[auto-sync]      ${displayPath(e.path)}  [${e.detail}]`);
  if (entries.length > 6) list.push(`[auto-sync]      …and ${entries.length - 6} more (git -C "${repo}" ls-files -u)`);

  if (op !== "index-only") {
    // #1661 (review): ONLY a rebase inverts --ours/--theirs. cherry-pick,
    // revert and am use the merge convention (--ours = HEAD), so the old
    // blanket warning told those users the sides were swapped when they are
    // not — on the one banner whose job is to hand them a correct command.
    const sides = op === "rebase"
      ? "rebase inverts --ours/--theirs relative to a merge — do not blind-apply a keep-theirs command"
      // #1661 (review): for `revert`, `--theirs` is NOT the reverted commit —
      // that commit is the three-way merge BASE, so `--theirs` is its parent
      // (git's own conflict marker reads "parent of <sha>"). Saying "the
      // reverted commit" would send a reader to the pre-revert state believing
      // it was the commit they are undoing.
      : `--ours is your current branch (HEAD); --theirs is ${op === "cherry-pick" ? "the picked commit" : op === "revert" ? "the state before the reverted commit (the reverted commit's parent)" : op === "am" ? "the patch being applied" : "the incoming commit"} (the merge convention)`;
    return [
      `[auto-sync] ⛔ ${op.toUpperCase()} IN PROGRESS with unmerged paths — sync must wait until it is concluded.`,
      ...list,
      `[auto-sync]    Finish: resolve each path, \`git -C "${repo}" add <path>\`, then \`git -C "${repo}" ${op} --continue\`.`,
      `[auto-sync]    Or abort: git -C "${repo}" ${op} --abort`,
      `[auto-sync]    (${sides}.)`,
      syncRemedy(repo),
    ];
  }

  return [
    `[auto-sync] ⛔ STUCK MERGE CONFLICT in agent-infra's index — every sync fails and the extensions you loaded are FROZEN.`,
    `[auto-sync]    (index-only stuck state — no MERGE_HEAD, so a plain sync can never recover.)`,
    ...list,
    `[auto-sync]    Resolve one path at a time, then stage it:`,
    ...remedyCommands(repo, entries[0]).map((c) => `[auto-sync]      ${c}`),
    `[auto-sync]      (a [DD] path must be \`git rm\`d; --theirs needs stage 3, --ours needs stage 2)`,
    syncRemedy(repo),
  ];
}

/**
 * Sync state of the repo vs origin/<branch> (call after `git fetch`):
 *   "current"   HEAD === origin/<branch>
 *   "behind"    origin/<branch> has commits HEAD lacks (ff pull possible)
 *   "ahead"     HEAD has unpushed commits origin/<branch> lacks (ff pull is a no-op)
 *   "diverged"  neither side is an ancestor of the other (ff pull blocked)
 *
 * `branch` defaults to "main" — pass the repo's real default branch (#1245,
 * for repos that are not agent-infra).
 */
export function syncState(repo: string, branch = "main"): "current" | "behind" | "ahead" | "diverged" {
  const remoteRef = `origin/${branch}`;
  let head: string, remote: string;
  try {
    head = execSync(`git -C "${repo}" rev-parse HEAD`, { encoding: "utf-8", timeout: 10_000 }).trim();
    remote = execSync(`git -C "${repo}" rev-parse ${remoteRef}`, { encoding: "utf-8", timeout: 10_000 }).trim();
  } catch {
    return "current"; // can't determine — don't act
  }
  if (head === remote) return "current";
  // HEAD is an ancestor of origin/<branch> → local is behind (equality excluded above).
  try {
    execSync(`git -C "${repo}" merge-base --is-ancestor HEAD ${remoteRef}`, { stdio: "ignore", timeout: 10_000 });
    return "behind";
  } catch {
    /* not behind */
  }
  // origin/<branch> is an ancestor of HEAD → local has unpushed commits.
  try {
    execSync(`git -C "${repo}" merge-base --is-ancestor ${remoteRef} HEAD`, { stdio: "ignore", timeout: 10_000 });
    return "ahead";
  } catch {
    /* neither is an ancestor → true divergence */
  }
  return "diverged";
}

/**
 * Conservative branch-name guard for #1245: recovery interpolates the branch
 * into shell commands, so it refuses anything outside a safe charset rather
 * than shell-quoting a name Git would accept. An exotic (but legal) default
 * branch simply keeps the old report-only behaviour — fail-closed.
 */
export function isSafeBranchName(branch: string): boolean {
  return /^[A-Za-z0-9._/-]+$/.test(branch) && !branch.startsWith("-") && !branch.includes("..");
}

/**
 * #203: lossless recovery for a checkout stranded on a non-default branch.
 * Squash-merged PR work leaves a feature branch with commits that never land
 * on main (its tree is often byte-identical to origin/main) — the checkout
 * then reports "diverged" forever: ff-pull can't help, the main-worktree-guard
 * blocks agent-side resets, and auto-sync warns every session while main
 * drifts further ahead. Recovery is ONLY attempted when provably lossless:
 *   - the tracked working tree is byte-identical to origin/<branch>
 *     (`git diff origin/<branch> --quiet` exits 0), AND
 *   - every untracked file is absent from origin/<branch> (→ abort: new work) or
 *     byte-identical to it (same mode and same blob) — otherwise abort (→ safe to
 *     remove; the branch switch restores it), AND
 *   - the INDEX holds nothing origin/<branch> lacks (a `MM` staged-only edit is
 *     invisible to a worktree diff, yet the switch resets the index), AND
 *   - every index-flagged path (`git ls-files -v`, any tag other than `H`) holds
 *     the same (mode, blob) as origin/<branch> — `assume-unchanged` /
 *     `skip-worktree` are invisible to `git diff`, so the checks above read clean
 *     for pinned local content.
 * On success the checkout ends on `<branch>` at `origin/<branch>` (0 divergence)
 * — the stranded branch itself is left untouched (refs preserved). Never runs
 * in "ahead" state (unpushed commits are real work) and never when the tree
 * holds genuine uncommitted changes.
 *
 * #265: the repo lock serializes recovery-vs-recovery across concurrent pi
 * processes. When called from session_start the lock is ALREADY held (passed
 * via opts.lockHeld) — same-pid re-acquire is re-entrant so recovery never
 * self-skips; direct calls (tests) acquire internally. All lossless checks are
 * RE-VERIFIED under the lock immediately before any mutation (rmSync/checkout)
 * — no rmSync is ever based on pre-lock state.
 *
 * #1245: `opts.branch` generalizes it beyond agent-infra (default "main" keeps
 * every existing call site byte-for-byte identical). repo-freshness.ts calls it
 * for ANY repo — under the same lossless gate, never a weaker one, and never on
 * a busy or foreign-worktree checkout.
 */
export function tryLosslessRecover(
  repo: string,
  opts: { lockHeld?: boolean; branch?: string } = {},
): { recovered: boolean; reason?: string } {
  // #1245 (review): canonicalise to the WORK TREE ROOT before anything else.
  // The checks below run with `-C <root>` and every join() is relative to it,
  // while the mutation (`checkout -f` + `merge --ff-only`) is WORKTREE-WIDE. A
  // caller passing a SUBDIRECTORY would otherwise scope `ls-files` and
  // `diff -- .` to that subtree while still switching the whole worktree — a
  // modification outside the subtree would be invisible and then destroyed.
  // The repo lock is keyed on the root for the same reason.
  let root: string;
  try {
    root = execFileSync("git", ["-C", repo, "rev-parse", "--show-toplevel"], { encoding: "utf-8", timeout: 10_000 }).trim();
  } catch {
    return { recovered: false, reason: "could not resolve the work tree root (fail-closed)" };
  }
  if (!root) return { recovered: false, reason: "not a git work tree — recovery skipped" };
  const key = repoKey(root);
  let lock: { held: boolean } | null = null;
  if (!opts.lockHeld) {
    lock = key ? acquireRepoLock(key, process.pid, { timeoutMs: 3000 }) : { held: false };
    if (!lock.held) {
      return { recovered: false, reason: "repo lock busy — recovery skipped" };
    }
  }
  try {
    return tryLosslessRecoverUnderLock(root, opts.branch ?? "main");
  } finally {
    if (lock && key) releaseRepoLock(key, process.pid);
  }
}

/** #1245: cap on a file we will read in order to compare it. A larger one is
 * refused UNREAD (never pulled into memory) — fail-closed. */
const MAX_COMPARE_BYTES = 64 * 1024 * 1024;

/** What GIT sees at a worktree path — the only faithful input to a lossless
 * comparison, and deliberately NOT `existsSync`/`hash-object -- <path>`, both of
 * which FOLLOW symlinks:
 *   - `existsSync` follows, so a DANGLING symlink reads as "absent" although the
 *     dirent and its target string exist → `lstatSync` is used instead (only
 *     ENOENT is absent);
 *   - `hash-object -- <path>` follows, hashing the POINTEE, while git stores a
 *     symlink as a blob of its TARGET STRING → the bytes are read here and piped
 *     through `hash-object --stdin`, which cannot follow and computes the hash
 *     in the repo's own object format.
 * `mode` is the git mode (100644 / 100755 / 120000). Anything that is neither a
 * bounded regular file nor a symlink is reported `unusable` WITHOUT being
 * opened — reading a FIFO would block forever while holding the repo lock.
 * ONLY `ENOENT` is `absent`: folding EACCES/ENOTDIR/ELOOP onto "absent" would let
 * a caller that treats absent as skippable (step 3b) skip the guard on a path it
 * could not actually inspect — fail-open in a fail-closed check (#873's class).
 * Exported for direct unit testing. */
export type LocalEntryRead =
  | { kind: "absent" }
  | { kind: "unusable"; why: string }
  | { kind: "entry"; mode: string; blob: string };

export function readLocalEntry(repo: string, rel: string): LocalEntryRead {
  const abs = join(repo, rel);
  let st: ReturnType<typeof lstatSync>;
  try {
    st = lstatSync(abs);
  } catch (e) {
    if ((e as NodeJS.ErrnoException)?.code === "ENOENT") return { kind: "absent" };
    return { kind: "unusable", why: `unreadable (${(e as NodeJS.ErrnoException)?.code ?? "unknown error"})` };
  }
  let mode: string;
  let input: string | Buffer;
  try {
    if (st.isSymbolicLink()) {
      mode = "120000";
      input = readlinkSync(abs);
    } else if (st.isFile()) {
      if (st.size > MAX_COMPARE_BYTES) return { kind: "unusable", why: `a ${st.size}-byte file (over the ${MAX_COMPARE_BYTES}-byte comparison cap)` };
      mode = (st.mode & 0o111) !== 0 ? "100755" : "100644";
      input = readFileSync(abs);
    } else {
      return { kind: "unusable", why: "not a regular file or symlink" };
    }
  } catch (e) {
    // A read that fails (EACCES, ENOENT after the lstat, …) must never throw out
    // of here: `freshnessTick` wraps the call, but auto-sync's session_start
    // block has no catch, so a throw becomes a rejected handler.
    return { kind: "unusable", why: `unreadable (${(e as NodeJS.ErrnoException)?.code ?? "unknown error"})` };
  }
  try {
    const blob = execFileSync("git", ["-C", repo, "hash-object", "--stdin"], { input, encoding: "utf-8", timeout: 30_000 }).trim();
    return { kind: "entry", mode, blob };
  } catch {
    return { kind: "unusable", why: "not hashable" };
  }
}

/** The (mode, blob) pair origin holds at `rel`, in ONE `ls-tree` read. Null when
 * origin does not track a BLOB there — absent, a directory (mode 040000), or a
 * gitlink (160000, a submodule). Those are not blobs, so no content comparison
 * is meaningful and the caller must refuse rather than compare a tree id. */
export function readOriginEntry(repo: string, remoteRef: string, rel: string): { mode: string; blob: string } | null {
  try {
    const entry = execFileSync("git", ["-C", repo, "ls-tree", "-z", remoteRef, "--", `:(literal)${rel}`], { encoding: "utf-8", timeout: 10_000 })
      .split("\0").filter(Boolean)[0] ?? "";
    const m = /^(\d{6}) \w+ ([0-9a-f]+)\t/.exec(entry);
    if (!m || (m[1] !== "100644" && m[1] !== "100755" && m[1] !== "120000")) return null;
    return { mode: m[1], blob: m[2] };
  } catch {
    return null;
  }
}

function tryLosslessRecoverUnderLock(repo: string, branch: string): { recovered: boolean; reason?: string } {
  if (!isSafeBranchName(branch)) {
    return { recovered: false, reason: `unsupported default-branch name ${JSON.stringify(branch)} — recovery skipped` };
  }
  if (syncState(repo, branch) !== "diverged") {
    return { recovered: false, reason: "not diverged — recovery not applicable" };
  }
  const remoteRef = `origin/${branch}`;
  // 1. untracked files first — the tracked-diff below must exclude them (a
  //    file present in origin/<branch> but untracked in the working tree reads
  //    as "deleted" in `git diff <commit>`, which would false-positive).
  //    `-z` + NUL split: raw paths, no quotepath escaping and no newline fold,
  //    and NO trim (a leading/trailing space is part of the name).
  let untracked: string[];
  try {
    untracked = execFileSync("git", ["-C", repo, "ls-files", "--others", "--exclude-standard", "-z"], { encoding: "utf-8", timeout: 30_000 })
      .split("\0").filter(Boolean);
  } catch {
    return { recovered: false, reason: "could not list untracked files" };
  }
  // 2. tracked working tree must match origin/<branch> exactly (lossless).
  //    `:(exclude,literal)` — NOT a bare `':(exclude)'+name`: a name containing a
  //    glob metacharacter (an untracked `a*.txt`) would otherwise exclude the
  //    TRACKED `a.txt` from the diff too, hiding a real modification and letting
  //    step 4 overwrite it (verified: `:(exclude)a*.txt` drops `a.txt` from
  //    `ls-files`, the literal form keeps it). Args are an ARRAY, so no shell
  //    quoting is involved and a quote in a name cannot break the pathspec.
  const excludePaths = untracked.map((f) => `:(exclude,literal)${f}`);
  try {
    execFileSync("git", ["-C", repo, "diff", remoteRef, "--quiet", "--", ".", ...excludePaths], { stdio: "ignore", timeout: 30_000 });
  } catch {
    return { recovered: false, reason: `tracked tree differs from origin/${branch} (real uncommitted work — keep)` };
  }
  // 2b. #1245 (review): the INDEX must not hold staged content origin/<branch>
  //     lacks. Step 2 compares the WORKTREE to the ref, so it is blind to an
  //     index-only difference when the worktree file matches origin (the `MM`
  //     shape: stage v3, then write the worktree back to origin's bytes). Tag-'H'
  //     paths are skipped by step 3b on the assumption step 2 covers them, and
  //     step 4's `checkout -f` RESETS the index — so staged-only content was
  //     silently destroyed. `D`-only entries are allowed: origin has a file the
  //     index lacks and the switch restores it, so nothing local is lost — the
  //     same allowance the sibling reset path makes (repo-freshness
  //     dirtySuperseded, #178 L2).
  let staged: string;
  try {
    staged = execFileSync("git", ["-C", repo, "diff", "--cached", "--name-status", remoteRef, "--"], { encoding: "utf-8", timeout: 30_000 });
  } catch {
    return { recovered: false, reason: "could not compare the index to origin (fail-closed)" };
  }
  const stagedOnly = staged.split("\n").filter(Boolean).filter((l) => (l.split("\t")[0] || l) !== "D");
  if (stagedOnly.length > 0) {
    return { recovered: false, reason: `index holds ${stagedOnly.length} staged path(s) not on origin/${branch} (staged-only content — keep)` };
  }
  // 3. untracked files must not collide with origin/<branch> content — EACH
  //    file re-read immediately before removal (never based on pre-lock state).
  //    The comparison is (mode, BLOB BYTES) via readLocalEntry/readOriginEntry:
  //    the old compare decoded BOTH sides as UTF-8 strings, and Node folds every
  //    invalid byte to U+FFFD — so two DIFFERENT binary files compared EQUAL and
  //    step 4 removed local content that was never on origin (VGATE round 4,
  //    reproduced through freshnessTick).
  for (const f of untracked) {
    const local = readLocalEntry(repo, f);
    if (local.kind === "absent") {
      return { recovered: false, reason: `untracked file "${f}" vanished during the check — retry` };
    }
    if (local.kind === "unusable") {
      return { recovered: false, reason: `untracked path "${f}" is ${local.why} — keep (fail-closed)` };
    }
    const origin = readOriginEntry(repo, remoteRef, f);
    if (origin === null) {
      return { recovered: false, reason: `untracked file "${f}" is not on origin/${branch} as a regular file (new work — keep)` };
    }
    if (origin.blob !== local.blob || origin.mode !== local.mode) {
      return { recovered: false, reason: `untracked file "${f}" differs from origin/${branch} — keep` };
    }
  }
  // 3b. #1245 (VGATE, three rounds): `git diff`/`status` are blind to index-FLAGGED
  //     paths — `assume-unchanged` ('h'), `skip-worktree` ('S'), both ('s'), and
  //     any tag this code has never heard of — because the flag tells git to
  //     treat the worktree copy as identical whatever it actually holds. Step 2's
  //     byte-identity test therefore reads CLEAN for a tree holding pinned local
  //     content, and step 4's forced checkout overwrites it. All three rounds are
  //     reproduced defects of one class: destroyed pinned content ('h'), the same
  //     via the defeatable stat cache ('S'), and a RETARGETED or DANGLING SYMLINK
  //     (`hash-object` follows links, so a retarget hashed equal to origin's
  //     symlink blob while `existsSync` called a dangling link 'absent').
  //     Same class as the sibling reset path (repo-freshness dirtySuperseded,
  //     #178 L2).
  //
  //     The check is the INVERSE of an allow-list — every record whose tag is not
  //     'H' is examined, so an unknown flag fails CLOSED — and it compares the
  //     (mode, blob) pair git would restore at the path, through the same
  //     readLocalEntry/readOriginEntry pair as step 3 (lstat, never existsSync;
  //     the target STRING for a symlink; hashed by `hash-object --stdin` so it
  //     cannot follow a link; MODE compared, because a regular file and a symlink
  //     are both 'blob' to cat-file and only 100644/100755 vs 120000 separates
  //     them; a FIFO/directory is refused unread rather than blocking forever).
  let lsf: string;
  try {
    lsf = execFileSync("git", ["-C", repo, "ls-files", "-v", "-z"], { encoding: "utf-8", timeout: 10_000 });
  } catch {
    return { recovered: false, reason: "could not list index-flagged files (fail-closed)" };
  }
  for (const rec of lsf.split("\0").filter(Boolean)) {
    if (rec[0] === "H") continue; // plain cached entry — step 2's diff already covers it
    const tag = rec[0];
    const f = rec.slice(2); // -z emits raw paths, no quotepath C-escaping
    const local = readLocalEntry(repo, f);
    if (local.kind === "absent") continue; // sparse-checkout 'S' entry — no content to destroy
    if (local.kind === "unusable") {
      return { recovered: false, reason: `index-flagged path "${f}" (tag '${tag}') is ${local.why} — refusing (fail-closed)` };
    }
    const origin = readOriginEntry(repo, remoteRef, f);
    if (origin === null) {
      return { recovered: false, reason: `index-flagged path "${f}" (tag '${tag}') is not on origin/${branch} as a regular file — the switch would remove or replace it` };
    }
    if (local.blob !== origin.blob) {
      return { recovered: false, reason: `index-flagged path "${f}" (tag '${tag}') differs from origin/${branch} (pinned local content — keep)` };
    }
    if (local.mode !== origin.mode) {
      return { recovered: false, reason: `index-flagged path "${f}" (tag '${tag}') has local mode ${local.mode} vs origin/${branch} ${origin.mode} (file/symlink/exec-bit change — keep)` };
    }
  }
  // 3c. #1245 (review): the paths the switch can WRITE are the union of the local
  //     <branch> tree and origin/<branch>'s tree — `checkout -f` writes the
  //     former from the index, the ff-merge then moves to the latter. An IGNORED
  //     file sitting at one of those paths (e.g. a gitignored file where the
  //     LOCAL branch still tracks a path origin deleted) is invisible to steps
  //     1-3 and would be destroyed. Files at paths in NEITHER tree (node_modules,
  //     a .env elsewhere) are never written, so they must NOT block recovery.
  //     The collision test is SYMMETRIC: a directory entry collides when a
  //     tracked path sits at or under it, and a FILE entry collides when its own
  //     path is tracked OR a tracked path sits UNDER it — `checkout -f` would
  //     replace that ignored file with a directory, destroying its only copy.
  const written = new Set<string>();
  for (const ref of [branch, remoteRef]) {
    try {
      for (const p of execFileSync("git", ["-C", repo, "ls-tree", "-r", "--name-only", "-z", ref], { encoding: "utf-8", timeout: 30_000 }).split("\0")) {
        if (p) written.add(p);
      }
    } catch {
      return { recovered: false, reason: `could not list the tree of ${ref} (fail-closed)` };
    }
  }
  let statusZ: string;
  try {
    statusZ = execFileSync("git", ["-C", repo, "status", "--porcelain", "-z", "--ignored=traditional"], { encoding: "utf-8", timeout: 30_000 });
  } catch {
    return { recovered: false, reason: "could not list untracked/ignored paths (fail-closed)" };
  }
  const writtenArr = [...written];
  for (const entry of statusZ.split("\0").filter(Boolean)) {
    if (!entry.startsWith("?? ") && !entry.startsWith("!! ")) continue;
    const raw = entry.slice(3);
    const isDir = raw.endsWith("/");
    const p = isDir ? raw.slice(0, -1) : raw;
    const collides = written.has(p) || writtenArr.some((t) => t.startsWith(p + "/"));
    if (!collides) continue;                 // never written by the switch — not a blocker
    if (!isDir && untracked.includes(p)) continue; // already identity-checked in step 3
    return { recovered: false, reason: `untracked/ignored path "${raw}" sits where the switch writes (keep)` };
  }
  // 3d. #1245 (review): the switch is only possible when no OTHER worktree holds
  //     <branch> — `git checkout -f <branch>` aborts with "already checked out"
  //     AFTER step 4 has already deleted the untracked residue. Kept INSIDE the
  //     primitive so the residue is never spent on a switch that cannot happen,
  //     whatever the caller believes: a `prunable` record (directory gone, record
  //     kept) still blocks GIT, so it must block this step even though it must
  //     not block a pull.
  let worktrees: string;
  let toplevel: string;
  try {
    worktrees = execFileSync("git", ["-C", repo, "worktree", "list", "--porcelain"], { encoding: "utf-8", timeout: 10_000 });
    toplevel = execFileSync("git", ["-C", repo, "rev-parse", "--show-toplevel"], { encoding: "utf-8", timeout: 10_000 }).trim();
  } catch {
    return { recovered: false, reason: "could not list worktrees (fail-closed)" };
  }
  const same = (p: string): string => {
    try { return realpathSync(p); } catch { return p; }
  };
  const selfTop = same(toplevel);
  for (const entry of worktrees.split("\n\n")) {
    const lines = entry.split("\n");
    const wtLine = lines.find((l) => l.startsWith("worktree "));
    const branchLine = lines.find((l) => l.startsWith("branch "));
    if (!wtLine || !branchLine) continue;
    if (branchLine.slice("branch ".length).replace(/^refs\/heads\//, "") !== branch) continue;
    if (same(wtLine.slice("worktree ".length)) === selfTop) continue;
    return { recovered: false, reason: `another worktree holds ${branch} — the switch would fail, refusing BEFORE touching any residue` };
  }
  // 3e. #1245 (review): step 4 is `checkout -f <branch>` THEN `merge --ff-only
  //     origin/<branch>`. If the local <branch> is not an ancestor of
  //     origin/<branch>, the merge fails AFTER the checkout has already MOVED the
  //     worktree and the residue was removed — a failed recovery that still moved
  //     the checkout (and overwrote files from the local branch's stale tree).
  //     Verify the fast-forward is possible BEFORE anything is touched.
  try {
    execFileSync("git", ["-C", repo, "merge-base", "--is-ancestor", branch, remoteRef], { stdio: "ignore", timeout: 10_000 });
  } catch {
    return { recovered: false, reason: `local ${branch} is not an ancestor of origin/${branch} — the fast-forward would fail, refusing before any move` };
  }
  // 4. lossless — drop residue, switch to the default branch, fast-forward.
  try {
    for (const f of untracked) rmSync(join(repo, f), { force: true });
    execSync(`git -C "${repo}" checkout -f ${branch}`, { stdio: "ignore", timeout: 30_000 });
    execSync(`git -C "${repo}" merge --ff-only ${remoteRef}`, { stdio: "ignore", timeout: 30_000 });
    return { recovered: true };
  } catch (e: any) {
    return { recovered: false, reason: `switch failed: ${e?.message ?? e}` };
  }
}

/**
 * #195 L3: warn-only orphan sweep — aborted dispatches leave worktrees/branches
 * recorded in the teardown manifest; surface them within a day without ever
 * auto-deleting (scan-orphans.sh --apply is the manual gate). Never throws: a
 * missing/offline scanner is silent (warn-only by design). Extracted so the
 * #1661 stuck-index early return can still run it (see session_start).
 */
function sweepOrphanRecords(infraPath: string): void {
  try {
    const out = execSync(`bash "${infraPath}/scripts/scan-orphans.sh" --repo "${infraPath}" 2>&1`, {
      timeout: 30_000,
      encoding: "utf-8",
    });
    const lines = out.trim().split("\n").filter((l) => l.includes("⚠️") || l.includes("👻") || l.includes("🧹"));
    if (lines.length > 0) {
      console.log(`[auto-sync] 🧹 ${lines.length} orphaned worktree/branch record(s) — inspect:`);
      console.log(lines.slice(0, 5).map((l) => `    ${l.trim()}`).join("\n"));
      console.log(`    Cleanup: bash "${infraPath}/scripts/scan-orphans.sh" --apply`);
    }
  } catch {
    // scanner missing/offline — silent (warn-only by design)
  }
}

export default function (pi: ExtensionAPI) {
  pi.on("session_start", async () => {
    const infraPath = process.env.AGENT_INFRA_PATH;
    if (!infraPath) return;          // not configured — silent
    if (!existsSync(infraPath)) return;

    // #1661 (1): the unmerged-index check runs BEFORE the print-mode return,
    // before the fetch and before any mutation. Leftover unmerged stage-1/2/3
    // entries make `git pull --ff-only` refuse forever, and this used to fail
    // into silence — exactly the state a sub-agent must never be told nothing
    // about. `unmergedOp` distinguishes the abandoned index-only state from a
    // live merge/rebase/cherry-pick/revert so the banner does not misdiagnose it
    // (a rebase inverts --ours/--theirs). Read-only and cheap, so it runs in
    // every mode, and a pull is pointless until the index is resolved.
    const unmerged = unmergedEntries(infraPath);
    if (unmerged.length > 0) {
      for (const line of unmergedBanner(infraPath, unmerged, unmergedOp(infraPath))) console.log(line);
      // #1661 (review): the early return must NOT also silence the #195 orphan
      // sweep for as long as the index stays stuck — a stuck index persists
      // until a human resolves it, so orphan records would go unreported that
      // whole time. Print mode is excluded because the pre-#1661 order returned
      // before the sweep there (the sweep sits after the print-mode return).
      if (!isPrintMode()) sweepOrphanRecords(infraPath);
      return;
    }

    // #1661 (3): sub-agents still never pull — but they no longer return with
    // ZERO signal. A stale toolset is now visible to a print-mode sub-agent
    // (no fetch here: the count uses the last-fetched origin/main ref, a lower
    // bound, so print-mode startup stays network-free).
    if (isPrintMode()) {
      // #1661 (review): `behindCount()` is non-zero for a DIVERGED checkout
      // too, so the state must be classified first — exactly as the interactive
      // path below does (`state === "behind" ? behindCount(...) : 0`). Without
      // this gate, print mode told a diverged sub-agent it was merely "behind"
      // and handed it `./sync.sh`, whose `git pull --ff-only` cannot succeed on
      // a diverged checkout (and on a non-main branch exits 0 after refusing —
      // #1663), so the hinted remedy was inert.
      const state = syncState(infraPath);
      const behind = state === "behind" ? behindCount(infraPath) : 0;
      if (behind > 0) {
        const loud = stalenessBanner(infraPath, behind, stalenessThreshold());
        if (loud.length > 0) for (const line of loud) console.log(line);
        else console.log(`[auto-sync] ⏭️ print mode — no pull; extensions loaded from ${infraPath} @ ${shortHead(infraPath)} (${behind} commit(s) behind origin/main)`);
      }
      return;
    }

    try {
      execSync(`git -C "${infraPath}" fetch origin --quiet`, { timeout: 30_000, stdio: "ignore" });
    } catch {
      return; // offline — silent
    }

    // #195 L3: warn-only orphan sweep (never auto-deletes).
    sweepOrphanRecords(infraPath);

    const state = syncState(infraPath);
    // #10114: the hint below is printed as THE remedy. When this checkout is not the pin, it names a
    // command that cannot deliver that remedy, so say so beside it rather than letting a reader follow
    // it and believe the harness was fixed.
    const pinLines = pinMismatchLines(infraPath);
    const behind = state === "behind" ? behindCount(infraPath) : 0;

    // #265: every MUTATION (lossless recovery, sync.sh run) is serialized by the
    // repo lock — concurrent pi processes never interleave force-switches or
    // ff-pulls. Clean acquire/release logs NOTHING (tests assert zero output on
    // the "current → silent" path); only foreign contention warns (skip —
    // recovery is convenience, never correctness-critical). Resolved BEFORE the
    // staleness banner because the banner must not claim a pin that a sync is
    // about to fix (#1664 review).
    // ⛔ #4149: AUTO-SYNC REQUIRES MAIN, and the reason is not tidiness — `sync.sh`'s branch guard
    // exits 0 off main (#265), so `auto` mode ran the script, took a SUCCESSFUL exit status for a run
    // that pulled nothing and farmed nothing, and printed `✅ agent-infra updated` over it. Measured
    // on a cell: the box was 186 commits behind, its farmed review-pr.sh was 24 patches old, and
    // every session start reported a successful update. Off main the state is now REPORTED below
    // (branch-aware remedy + why auto could not act), never claimed as done.
    const onMain = currentBranch(infraPath) === "main";
    const autoMode = (process.env.AGENT_SYNC_MODE || "warn") === "auto";
    const autoSyncing = state === "behind" && autoMode && onMain;
    const mutates = state === "diverged" || autoSyncing;

    // #1661 (2): surface a LARGE pin. The checkout could sit hundreds of commits
    // behind with nothing but the one-line "update available" hint below.
    // #1664 (review): NOT in auto mode — there the banner ("extensions/ on disk
    // is NOT what origin/main ships") and the "✅ agent-infra updated" line two
    // statements later asserted two contradictory things in one session start.
    // The auto branch reports the same magnitude as the reason for the update.
    if (!autoSyncing) {
      for (const line of stalenessBanner(infraPath, behind, stalenessThreshold())) console.log(line);
    }

    // ahead → nothing to fetch; report unpushed commits so they're not silently skipped.
    if (state === "ahead") {
      const n = aheadCount(infraPath);
      console.log(
        `[auto-sync] ℹ️  agent-infra is ahead of origin/main (local ${shortHead(infraPath)}) — ` +
        (n > 0 ? `${n} unpushed commit(s) on main` : "unpushed local commit(s)")
      );
      console.log(`    Push when ready: git -C "${infraPath}" push origin main`);
      return;
    }

    if (mutates) {
      const key = repoKey(infraPath);
      const lock = key
        ? acquireRepoLock(key, process.pid, { timeoutMs: 3000, retryMs: 200 })
        : { held: false };
      if (!lock.held) {
        console.log(`[auto-sync] ⏭️ repo lock busy — another session is syncing; skipping this start`);
        return;
      }
      try {
        if (state === "diverged") {
          const rec = tryLosslessRecover(infraPath, { lockHeld: true });
          if (rec.recovered) {
            console.log(`[auto-sync] 🔁 stranded checkout recovered — now on main at ${shortHead(infraPath)} (tree matched origin/main losslessly)`);
            return;
          }
          console.log(`[auto-sync] ⚠️  agent-infra has diverged from origin/main — fast-forward sync blocked:`);
          console.log(`    Local : ${shortHead(infraPath)}`);
          console.log(`    Remote: ${shortHead(infraPath, "origin/main")}`);
          console.log(`    Inspect: git -C "${infraPath}" status`);
          console.log(`    History: git -C "${infraPath}" log --oneline --left-right HEAD...origin/main`);
          console.log(`    Next: stash or commit local work, then re-run sync:`);
          // ⛔ BRANCH-AWARE, NOT THE PLAIN COMMAND (review P2). This arm is reachable in BOTH modes —
          // `mutates` is `state === "diverged" || autoSyncing`, so it does not depend on the mode —
          // and on a NON-main checkout the plain command was #4149's false PASS again: sync.sh's #265
          // guard prints its notice, exits 0, and nothing is pulled or farmed. Unlike the `behind`
          // arm this one prints no "auto could not run" line (that statement sits after this return),
          // so this remedy is the ONLY thing the reader gets.
          console.log(syncRemedy(infraPath));
          if (rec.reason) console.log(`    (auto-recovery skipped: ${rec.reason})`);
          return;
        }
        // behind + AGENT_SYNC_MODE=auto → sync.sh under the lock.
        // #1664 (review): the staleness banner above is suppressed on this path
        // (the sync would contradict it). Report the same magnitude here, as the
        // reason for the update: the extensions ALREADY LOADED into this process
        // stay stale until restart, so the pin is real even though the disk is
        // about to become current.
        if (behind >= stalenessThreshold()) {
          console.log(`[auto-sync] 🐌 this session loaded extensions from ${shortHead(infraPath)}, ${behind} commit(s) behind origin/main — syncing now (restart to load the new set)`);
        }
        try {
          const out = execSync(`bash "${infraPath}/sync.sh" 2>&1`, { timeout: 180_000, encoding: "utf-8" });
          // ⛔ EXIT 0 IS NOT PROOF THE FARM RAN (review P3). `onMain` was read BEFORE this child ran,
          // and sync.sh re-derives the branch itself — while the hub's branch belongs to whatever
          // session is on it (#265). A switch in between makes sync.sh take its branch-ownership
          // guard, print `farm=NOT-RUN reason=not-on-main` and exit 0; reading the exit status alone
          // printed `✅ agent-infra updated` over a farm that never ran, which is precisely #4149.
          // The token is the signal this PR introduced, so the consumer reads it.
          const refusal = /\bfarm=NOT-RUN\s+reason=(\S+)/.exec(out);
          // ⛔ `⛔`/`farm=NOT-RUN` ARE SURFACED TOO: the old filter kept only `warning`/`⚠`, so the
          // refusal banner and the token — the two lines that say the farm did not run — were
          // dropped even from the output that IS shown.
          const lines = out.trim().split("\n")
            .filter(l => l.includes("warning") || l.includes("⚠") || l.includes("⛔") || l.includes("farm=NOT-RUN"));
          if (refusal) {
            console.log(`[auto-sync] ⛔ sync.sh refused to farm (reason=${refusal[1]}) — nothing was pulled or deployed, so this box still runs the PRE-sync code.`);
          } else {
            console.log(`[auto-sync] ✅ agent-infra updated to ${shortHead(infraPath)} — config refreshed`);
          }
          if (lines.length) console.log(lines.slice(0, 3).map(l => `    ${l}`).join("\n"));
          if (refusal) console.log(syncRemedy(infraPath));
        } catch (e: any) {
          const err = e as { stdout?: Buffer | string; stderr?: Buffer | string; message?: string };
          const combined = [err.stdout?.toString() || "", err.stderr?.toString() || "", err.message || ""].filter(Boolean).join("\n");
          const lines = combined.split("\n").map(l => l.trim()).filter(Boolean);
          const keyLines = lines.filter(l => /⛔|MANAGED SKILLS|REFUSED|incomplete|moved=|farm=NOT-RUN|ERROR/i.test(l));
          const summary = (keyLines.length ? keyLines : lines).slice(0, 4).join("\n    ");
          const st = readManagedSkillsSetupStatus(infraPath);
          const headNow = shortHead(infraPath);
          console.log(`[auto-sync] ⚠️  update available but auto-sync failed (head=${headNow}):`);
          console.log(`    ${summary}`);
          if (st) {
            console.log(`    setup=${st.status} moved=${String(st.moved)} skills=${st.skillOutcome} scripts=${st.scriptsPhase} actual=${st.actualHead}`);
            console.log(`    Inspect: ${st.statusCmd}`);
          }
          // Branch read at CALL time, not from the `onMain` snapshot taken before the child ran.
          console.log(syncRemedy(infraPath));
        }
        return;
      } finally {
        releaseRepoLock(key, process.pid);
      }
    }

    if (state !== "behind") {
      const pending = readManagedSkillsSetupStatus(infraPath);
      if (pending) {
        const tag = pending.incomplete ? `setup ${pending.status}` : "rolled-back skills revision suppressed";
        console.log(`[auto-sync] ⚠️  ${tag} (moved=${String(pending.moved)}, actual=${pending.actualHead}, skills=${pending.skillOutcome}, scripts=${pending.scriptsPhase})`);
        if (pending.cause) console.log(`    ${pending.cause}`);
        console.log(`    Inspect: ${pending.statusCmd}`);
      }
      return;
    }

    console.log(`[auto-sync] ⚠️  agent-infra update available (${behind} commit(s) behind)`);
    // #4149: when `auto` was REQUESTED and could not run (off main), say so explicitly — the reader
    // asked for a sync and got none, and silence there is the false PASS this arm now avoids.
    if (autoMode && !autoSyncing) {
      console.log(`[auto-sync] ⛔ auto mode could NOT run: the farm only runs from main, so nothing was pulled or deployed.`);
    }
    console.log(syncRemedy(infraPath));
    // #10114: printed beside the warn-mode hint — the DIVERGED, auto-sync and conflict-remedy arms
    // also print the sync line but carry no correction, so this is scoped to the arm that shows it.
    for (const l of pinLines) console.log(l);
  });
}
