#!/usr/bin/env node
/**
 * check-skill-lint.mjs — agent-infra
 *
 * Skill Lint — frontmatter validation for every SKILL.md.
 *
 * Catches (via scripts/frontmatter-validate.mjs, the dep-free validator that
 * mirrors pi's loader grammar — issue #254):
 *   - unquoted `: ` in description  → "Nested mappings not allowed"
 *   - missing/empty frontmatter     → body parsed as YAML → alias errors
 *   - duplicate keys in one mapping → "Map keys must be unique"
 *   - every enumerated pi-loader throw class (quotes/flow/tabs/aliases/
 *     multi-doc/reserved-starts/block-seq hazards)
 *   - silent truncation at unquoted ` #` (P1 — pi loads the truncated value)
 *   - string-type gate on name/description (pi DROPS non-string descriptions)
 *   - Bounded/Workflow/Routing missing allowed-tools → writing-skills schema
 *   - name != directory name mismatch (shared-<dir> routing wrappers allowed)
 *   - missing subjects.team frontmatter → writing-skills REQUIRED field (#381)
 *   - missing mandatory blocks (gate warning + continuity directive) →
 *     writing-skills Mandatory Blocks — no exceptions (#381)
 *   - the MODEL-VISIBLE skill set drifted from its declared baseline (#4356)
 *
 * Usage:
 *   node scripts/check-skill-lint.mjs --repo /path/to/repo
 *   node scripts/check-skill-lint.mjs --skills-dir /path/to/skills
 *   REPO_PATH=/path/to/repo node scripts/check-skill-lint.mjs
 *   node scripts/check-skill-lint.mjs --emit-baseline   # rewrite the declared set
 *
 * Exit: 0 = clean, 1 = findings (P0 or P1 — any finding fails, D3),
 *       2 = script error. An EXPLICIT --skills-dir pointing at a missing
 *       directory → exit 2 (fail-closed, D9); an implicitly resolved missing
 *       skills dir → exit 0 (the reusable workflow runs on consumer repos
 *       that may have no skills tree — flipping would break every consumer).
 *       A missing baseline FILE is not a finding in a tree that does not OWN
 *       the declaration (consumer repos have none, and are never graded); in
 *       the tree that owns it — skills/ that ships this gate — a missing or
 *       unreadable file is a P0, so `rm` cannot silently turn the check off.
 */

import { readFileSync, readdirSync, existsSync, writeFileSync, realpathSync, statSync } from 'fs';
import { join, basename, dirname, resolve as resolvePath, sep } from 'path';
import { fileURLToPath } from 'url';
import { isMain } from './is-main.mjs';
import { validateFrontmatter } from './frontmatter-validate.mjs';

// ── CLI ────────────────────────────────────────────────────────────────────
export function parseArgs(argv) {
  const args = {
    repo: null,
    skillsDir: null,
    emitBaseline: false,
    help: false,
  };
  for (let i = 0; i < argv.length; i++) {
    switch (argv[i]) {
      case '--repo': {
        const v = argv[++i];
        if (!v || v.startsWith('--')) { console.error('Error: --repo requires a path'); process.exit(2); }
        args.repo = v;
        break;
      }
      case '--skills-dir': {
        const v = argv[++i];
        if (!v || v.startsWith('--')) { console.error('Error: --skills-dir requires a path'); process.exit(2); }
        args.skillsDir = v;
        break;
      }
      case '--emit-baseline':
        args.emitBaseline = true;
        break;
      case '--help':
      case '-h':
        args.help = true;
        break;
      default:
        console.error(`Error: unknown argument "${argv[i]}". Use --help for usage.`);
        process.exit(2);
    }
  }
  return args;
}

export function printHelp() {
  console.log(`check-skill-lint.mjs — validate SKILL.md frontmatter

Usage:
  node check-skill-lint.mjs [--repo <path>] [--skills-dir <dir>] [--emit-baseline]

Options:
  --repo <path>        Repo root. Skills dir defaults to <repo>/operations/skills
  --skills-dir <dir>   Direct path to skills directory (overrides --repo derivation)
  --emit-baseline      Rewrite the NAME list from the tree, preserving the file's header;
                       exit 0 (clean) / 1 (lint issues found) / 2 (this tree does not own
                       a declaration, the write failed, or the emit would EMPTY a
                       declaration that declares something)
  --help, -h           Print this help

Environment:
  REPO_PATH            Fallback repo path if --repo not set

Skills directory resolution order:
  1. --skills-dir <dir>
  2. <--repo>/operations/skills
  3. $REPO_PATH/operations/skills
  4. ./operations/skills (cwd)
  5. .agents/skills (cwd fallback for pi setups)
  6. <--repo>/skills        (agent-infra canonical tree)
  7. ./skills (cwd fallback — agent-infra canonical tree)

Exit codes:
  0  clean
  1  findings found (P0 = pi would drop the skill; P1 = pi loads but the
     value is silently corrupted)
  2  script error (incl. explicit --skills-dir pointing at a missing dir — the
     fail-closed flip, D9; an IMPLICIT no-skills-dir stays exit 0 so consumer
     repos without a skills tree keep passing)

Model-visible registry baseline (#4356):
  In the tree that OWNS the declaration (skills/ shipped alongside this gate),
  the set of skills pi ADVERTISES — every skill whose frontmatter does NOT say
  disable-model-invocation: true, discovered on pi's own rules — must EQUAL the
  names <repo>/scripts/skill-visibility-baseline.tsv declares. A missing or
  unreadable declaration there is a P0, not a pass.
  Landing a new skill HIDDEN costs nothing; landing one VISIBLE changes the
  budget, and the check refuses unless the baseline moves in the same commit —
  so the change is visible and attributable in the diff. It does not and cannot
  verify that a decision was made; the diff is the record.`);
}

// ── Resolve skills directory ────────────────────────────────────────────────
export function resolveSkillsDir(args, cwd = process.cwd()) {
  if (args.skillsDir) return args.skillsDir;

  // If repo is set, try repo/operations/skills
  if (args.repo) {
    for (const candidate of [
      join(args.repo, 'operations', 'skills'),
      join(args.repo, '.agents', 'skills'),
      join(args.repo, 'skills'), // agent-infra canonical tree
    ]) {
      if (existsSync(candidate)) return candidate;
    }
  }

  // Try cwd-relative candidates in the same order
  for (const candidate of [
    join(cwd, 'operations', 'skills'),
    join(cwd, '.agents', 'skills'),
    join(cwd, 'skills'), // agent-infra canonical tree
  ]) {
    if (existsSync(candidate)) return candidate;
  }

  return null;
}

// ── Skill file discovery ────────────────────────────────────────────────────
export function findSkillFiles(dir) {
  const out = [];
  for (const e of readdirSync(dir, { withFileTypes: true })) {
    if (e.name.startsWith('_') || e.name.startsWith('.')) continue;
    const full = join(dir, e.name);
    if (e.isDirectory()) out.push(...findSkillFiles(full));
    else if (e.name === 'SKILL.md') out.push(full);
  }
  return out;
}

// ── model-visible registry baseline (#4356) ────────────────────────────────
// A skill's `description` and `location` are emitted into EVERY request's system
// prompt, so the advertised set is a recurring token cost, not a one-off. Nothing
// reported that it changed: the owner's #412 decision (2026-09-02) pinned 76
// visible / 42 hidden, and by 2026-12-07 the farm read 103 visible / 47 hidden
// (+26 skills, none triaged). Both writers are additive by construction
// (pi-bootstrap/setup.sh copies with "local extras preserved" and never prunes;
// skill-registry.ts rule 2 is additive-only by design), so the population can only
// grow and visibility was a one-time manual pass. This asserts the OTHER side of
// that decision: landing a skill HIDDEN costs nothing, landing one VISIBLE must
// update the baseline in the same commit, so the PR has to say which side it lands
// on. It is enforcement of an existing decision, not a new policy — the only
// in-decision lever remains `disable-model-invocation: true` (#412 option 2,
// per-repo allowlists, was REJECTED by the owner and is not reintroduced here).

export const BASELINE_NAME = 'skill-visibility-baseline.tsv';

/**
 * The files pi LOADS as skills. Mirrors `loadSkillsFromDirInternal`
 * (pi dist/core/skills.js:123-200), because a walker that disagrees with the
 * loader measures a set pi never advertises — in either direction:
 *   - a directory that has its own SKILL.md IS a skill, and pi returns without
 *     descending (line 137-159), so nested SKILL.md files under it are NOT
 *     skills. Three such files exist today (skills/post-deploy-verify/{desktop-
 *     clickthrough,infra-verify,web-clickthrough}/SKILL.md); a walker that
 *     recursed would demand a baseline line for, or count, a skill pi never
 *     shows a model.
 *   - `.`-prefixed entries and `node_modules` are skipped, symlinked dirs are
 *     followed.
 *   - a DIRECT `*.md` child of the skills root is a skill (`includeRootFiles`,
 *     pi's second loop lines 161-176), so `skills/foo.md` is advertised exactly
 *     like `skills/foo/SKILL.md`. It is a DIRECT-child rule only: pi does not
 *     pick up `.md` files further down, and neither does this walker. Left out,
 *     the flat layout — the shape most agent-skills distributions ship — would
 *     grow the advertised set with no baseline line and no finding (#4356
 *     review finding 1). A root `.md` that is not a skill is harmless here: it
 *     fails the description test in `visibleSet` and is never demanded.
 * NOT modelled: pi also honours .gitignore rules (`addIgnoreRules`). A skills
 * tree whose SKILL.md files are gitignored is out of reach of a dep-free check.
 */
export function skillFilesAsPiLoads(dir, includeRootFiles = true) {
  let entries;
  try {
    entries = readdirSync(dir, { withFileTypes: true });
  } catch {
    return [];
  }
  // pi requires SKILL.md to be a FILE here (`entries.find(... e.isFile())`, dist/core/skills.js).
  // Not requiring it made `skills/x/SKILL.md/` a DIRECTORY quietly shadow x's real nested skills:
  // pi advertised `y`, the walker advertised nothing, and the budget never demanded it — the
  // fail-open direction, one predicate wide (#4356 review round 4, finding 3).
  if (entries.some((e) => e.name === 'SKILL.md' && e.isFile())) return [join(dir, 'SKILL.md')];
  const out = [];
  for (const e of entries) {
    if (e.name.startsWith('.') || e.name === 'node_modules') continue;
    const full = join(dir, e.name);
    let isDir = e.isDirectory();
    if (e.isSymbolicLink()) {
      try {
        isDir = statSync(full).isDirectory();
      } catch {
        continue; // broken symlink — pi skips it too
      }
    }
    if (isDir) out.push(...skillFilesAsPiLoads(full, false));
    // Direct child of the ROOT only — pi's `includeRootFiles` does not nest.
    else if (includeRootFiles && e.name.endsWith('.md')) out.push(full);
  }
  return out;
}

/**
 * The advertised set, on pi's own rules (`dist/core/skills.js:225-266`):
 *   - `disableModelInvocation: frontmatter["disable-model-invocation"] === true`,
 *     so a QUOTED `"true"` is a string and does NOT hide — testing truthiness
 *     here would report a skill hidden while pi advertises it (a false green);
 *   - `name = frontmatter.name || parentDirectoryName`, NOT the directory alone:
 *     `skills/planning/shared/research` is the skill `shared-research` while
 *     `skills/research` is `research`, so a directory-keyed set collapses two
 *     different advertised skills into one line;
 *   - a skill with no non-empty string description is DROPPED, not advertised;
 *   - a name collision keeps the FIRST loaded (pi `loadSkills`, else-branch) and
 *     drops the rest, so a second skill can be silently unadvertised. That
 *     ambiguity is reported instead of resolved here.
 */
export function visibleSet(skillsDir) {
  const root = resolvePath(skillsDir); // absolute — pi's filePath is absolute too
  const visible = [];
  const hidden = [];
  const notAdvertised = [];
  const collisions = [];
  const seen = new Map();
  // pi dedupes by CANONICAL PATH before its collision branch (`loadSkills`), so the same
  // skill reached twice — a symlink pointing at a sibling, say — loads ONCE with no
  // diagnostic. Keying by name alone reported that as a collision: a [P0] whose message
  // ("pi advertises only the first it loads") is then factually wrong about pi (#4356
  // review round 2, finding 3). Same path ⇒ silently the same skill; different paths ⇒ a
  // real name collision that pi really does resolve silently.
  const seenPaths = new Set();
  for (const file of skillFilesAsPiLoads(root)) {
    let canonical;
    try {
      canonical = realpathSync(file);
    } catch {
      canonical = file; // unreadable path → lintFile already reports a P0
    }
    if (seenPaths.has(canonical)) continue; // one skill, reached twice
    seenPaths.add(canonical);
    let content;
    try {
      content = readFileSync(file, 'utf-8');
    } catch {
      continue; // unreadable → lintFile already reports a P0
    }
    const data = validateFrontmatter(content).data || {};
    const dirName = basename(dirname(file));
    const name = (typeof data.name === 'string' && data.name) || dirName;
    const description = typeof data.description === 'string' ? data.description : '';
    if (description.trim() === '') {
      notAdvertised.push({ name, filePath: file });
      continue; // pi loads no skill without a description
    }
    const priority = data['disable-model-invocation'] === true ? hidden : visible;
    const entry = { name, description, filePath: file, hidden: priority === hidden };
    if (seen.has(name)) {
      collisions.push({ name, kept: seen.get(name).filePath, dropped: file });
      continue;
    }
    seen.set(name, entry);
    priority.push(entry);
  }
  const byName = (a, b) => a.name.localeCompare(b.name);
  visible.sort(byName);
  hidden.sort(byName);
  return { visible, hidden, notAdvertised, collisions };
}

/**
 * Bytes pi adds to the system prompt for this visible set — the same block
 * `formatSkillsForPrompt` builds (pi dist/core/skills.js), so the printed cost is
 * the real one and not a proxy. REPORT-ONLY: it never fails the gate, because a
 * pi-side format change must not redden a repo whose visible set did not move.
 *
 * ⚠️ NO SINGLE NUMBER IS QUOTABLE ACROSS BOXES. `<location>` is the ABSOLUTE file path,
 * so the figure moves with the length of the repo root this run was started from. With
 * this repo's 79 visible skills the block is
 *
 *     bytes = 38039 - 79 x (81 - len(absolute repo root))
 *
 * i.e. ~1 KB per 13 characters of root. Derive yours instead of trusting one: re-run
 * and read it off the same line that reports the counts —
 *
 *     node scripts/check-skill-lint.mjs --repo .      # "79 visible / N hidden / <bytes> B block"
 *
 * Two anchors, both produced that way and both consistent with the formula: a
 * 41-character root (this worktree, `/home/cmux/agent-infra/.worktrees/fx-4359`) gives
 * 34 879 B, and a 19-character root gives 33 141 B. Quote the figure WITH its root, or
 * quote the formula — a bare number here is a claim no reader can reproduce, which is
 * the #4336 class (#4356 review rounds 2 and 3, finding 2).
 */
export function registryBlockBytes(visible) {
  const xmlEscape = (s) => s
    .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;').replace(/'/g, '&apos;');
  if (visible.length === 0) return 0;
  const lines = [
    '\n\nThe following skills provide specialized instructions for specific tasks.',
    "Use the read tool to load a skill's file when the task matches its description.",
    'When a skill file references a relative path, resolve it against the skill directory (parent of SKILL.md / dirname of the path) and use that absolute path in tool commands.',
    '',
    '<available_skills>',
  ];
  for (const s of visible) {
    lines.push('  <skill>');
    lines.push(`    <name>${xmlEscape(s.name)}</name>`);
    lines.push(`    <description>${xmlEscape(s.description)}</description>`);
    lines.push(`    <location>${xmlEscape(s.filePath)}</location>`);
    lines.push('  </skill>');
  }
  lines.push('</available_skills>');
  return Buffer.byteLength(lines.join('\n'), 'utf-8');
}

/**
 * Where the declaration lives, and whether THIS tree owns it.
 *
 * The declaration lives beside the checker and is resolved from the CHECKER's real
 * location (`<repo>/scripts/`), never from the skills dir — so the path in every
 * message is the path that was read, in both the `skills/` and `operations/skills`
 * layouts.
 *
 * Ownership decides two things that must not be guessed:
 *   - a consumer that symlinks `skills/` and `scripts/` into agent-infra (tortoise and
 *     premise-labs both do) must not be graded against agent-infra's names when its
 *     skills are its OWN; when its `skills/` really resolves into agent-infra, the
 *     declaration is agent-infra's and it does apply.
 *   - in a tree that SHIPS this gate, a missing or unreadable declaration is a P0: it
 *     turns the gate off with one deleted file, and a silent off-switch is the same
 *     defect class (#4356: a flag that records a past state and is never revalidated).
 *
 * ⚠️ LAYOUT ALONE IS NOT OWNERSHIP. `eldato` keeps a real, tracked COPY of this checker
 * (`c8410f930`) beside its own 97-skill `operations/skills` tree, so a layout test made
 * it the "owner" of a declaration it never had and reddened its next reconciliation with
 * an unearnable `[P0] … is missing` (#4356 review round 2, finding 4). A copy of a gate
 * must not be governed by the original's bookkeeping, so ownership also requires the
 * tree to be the repo this gate SHIPS FROM.
 *
 * ⚠️ AND THE MARKER MUST NOT BE A ONE-KEY OFF-SWITCH. `package.json`'s `name` is a
 * declared owner marker, but deleting the file (or just that key) once turned enforcement
 * off silently — the very class this file argues must be a P0, one keystroke away
 * (#4356 review round 4, finding 2). So a READABLE marker is decisive in both directions,
 * and when there is none the DECLARATION BESIDE THE GATE decides: a tree that already
 * ships the declaration owns it. A consumer copy carries neither, so it stays ungraded.
 */
export const OWNER_PACKAGE = 'agent-infra';

/** Is `gateRoot` the repo this gate ships from? Declared, not inferred from layout. */
function shipsFromHere(gateRoot) {
  const declBeside = (function () {
    try {
      return existsSync(join(gateRoot, 'scripts', BASELINE_NAME));
    } catch {
      return false;
    }
  })();
  let name;
  try {
    name = JSON.parse(readFileSync(join(gateRoot, 'package.json'), 'utf-8')).name;
  } catch {
    // No readable package.json — the DECLARATION BESIDE THE GATE decides. A tree that already
    // carries the declaration owns it, so deleting `package.json` cannot turn the gate off:
    // that was a one-file silent off-switch of exactly the class this file argues must be a P0
    // (#4356 review round 4, finding 2).
    return declBeside;
  }
  // An explicit marker is DECISIVE in both directions: a consumer that says who it is is never
  // graded, even if it also carries a copy of the declaration.
  if (typeof name === 'string' && name !== '') return name === OWNER_PACKAGE;
  return declBeside;
}

export function resolveDeclaration(skillsDir) {
  let gateRoot, skillsReal;
  try {
    gateRoot = dirname(realpathSync(dirname(fileURLToPath(import.meta.url))));
    skillsReal = realpathSync(resolvePath(skillsDir));
  } catch {
    return { owned: false, file: null };
  }
  const ownsTree = skillsReal === join(gateRoot, 'skills') || skillsReal.startsWith(gateRoot + sep);
  const owned = ownsTree && shipsFromHere(gateRoot);
  // `copiedGate` drives the printed reason, so it must not conflate "this tree says it is
  // someone else" with "this tree carries no owner marker at all" — saying "ships a COPY" for
  // the second was factually wrong (#4356 review round 4, finding 2).
  let foreignMarker = false;
  try {
    const n = JSON.parse(readFileSync(join(gateRoot, 'package.json'), 'utf-8')).name;
    foreignMarker = typeof n === 'string' && n !== '' && n !== OWNER_PACKAGE;
  } catch { /* no readable marker — the declaration-beside-the-gate rule decided it */ }
  return { owned, file: join(gateRoot, 'scripts', BASELINE_NAME), copiedGate: ownsTree && !owned, foreignMarker };
}

/**
 * The header written when a declaration is created from scratch. It is NOT applied to
 * an existing declaration: `--emit-baseline` preserves whatever header that file already
 * carries (`headerLines`), because regenerating it made the tool's own printed remedy
 * silently revert the reviewed header — re-instating a corrected claim and deleting a
 * disclaimer, buried in ~30 lines of churn (#4356 review round 2, finding 1). One
 * source of truth for a header is the FILE; this is only the seed for a new one.
 */
function defaultHeader() {
  return [
    `# scripts/${BASELINE_NAME} — the MODEL-VISIBLE skill set (agent-infra#4356)`,
    '#',
    '# WHY THIS EXISTS: a skill\'s description and location are emitted into every request\'s',
    '# system prompt, so the advertised set is a recurring token cost. #412 (owner, 2026-09-02)',
    '# pinned 76 visible / 42 hidden; the FARM had drifted to 103 visible / 47 hidden (measured',
    '# 2026-12-07) — 26 skills arrived and none was triaged, because the farm is additive by',
    '# construction and NOTHING reported that the visible set had changed. This file is that',
    '# report. (103/47 is the farm\'s number, which spans skills no repo ships; this file declares',
    '# what THIS repo ships.)',
    '#',
    '# THE RULE: the measured advertised set must EQUAL the names below. Enforced by',
    '# scripts/check-skill-lint.mjs (CI: ci-main.yml `skill-lint`, node-ci.yml `skill-lint`).',
    '#   - a new skill with `disable-model-invocation: true`  → no change here, no ceremony',
    '#   - a new skill WITHOUT it (model-visible)            → update this file in the SAME commit',
    '# Set equality, both directions: hiding or deleting an advertised skill is also a change to',
    '# what a model can discover.',
    '#',
    '# ⚠️ WHAT THIS BUYS: a visible-set change is visible and attributable — it cannot land without',
    '# moving this file, so it shows up in the diff. It does NOT verify that a decision was made:',
    '# `--emit-baseline` rewrites the set in one command, so the record is the diff and the review.',
    '#',
    '# MEASURED ON PI\'S OWN RULES (dist/core/skills.js), not on a plain recursive walk:',
    '#   - a directory that has its own SKILL.md is a skill and is NOT descended into, so the',
    '#     three SKILL.md files under skills/post-deploy-verify/*/ are not skills and cannot',
    '#     appear here;',
    '#   - a DIRECT skills/<name>.md child is a skill too (pi\'s `includeRootFiles`), so the flat',
    '#     layout is measured here like any other — but a nested `.md` is not;',
    '#   - the name is frontmatter `name`, falling back to the directory name;', 
    '#   - a quoted "true" does NOT hide (pi compares `=== true`);',
    '#   - a skill with no description is not advertised, and a duplicate name keeps the first.',
    '#',
    '# ⚠️ THE FARM (`~/.pi/agent/skills`) IS A DIFFERENT POPULATION: skills an external pack',
    '# installs there land in NO repo file, so no repo check can see them (the AWS pack, #4356',
    '# part 3, is exactly that class and is blocked on an owner decision). This file declares',
    '# what THIS repo ships.',
    '#',
    '# FORMAT: one advertised skill name per line, sorted. Rewrite deliberately with:',
    '#   node scripts/check-skill-lint.mjs --emit-baseline',
  ];
}

/**
 * Split an existing declaration into the prose BEFORE the names and the prose AFTER them,
 * preserved verbatim — a rewrite touches the NAMES and nothing else.
 *
 * Two shapes this has to survive, both of which `headerLines` silently destroyed:
 *   - a leading U+FEFF. Testing the UNTRIMMED line made a BOM'd `#` line read as a name
 *     line, so the lead block came back EMPTY and `renderBaseline` wrote names only — the
 *     reviewed rationale deleted by the tool's own printed remedy, with a success message,
 *     on a `.tsv` that a spreadsheet round-trip adds a BOM to (#4359 review round 5,
 *     blocking 2).
 *   - prose AFTER the name list. A leading-block-only reader dropped it (#4359 round 5).
 * The BOM is dropped on re-emit rather than carried: it is an editor artifact, and keeping
 * it would make the emitted bytes differ from the reviewed ones for no reason.
 */
export function splitDeclaration(text) {
  const lines = text.replace(/^\uFEFF/, '').split('\n');
  const isName = (l) => l.trim() !== '' && !l.trimStart().startsWith('#');
  const first = lines.findIndex(isName);
  if (first === -1) {
    // No name lines at all — the whole file is prose (or empty).
    const header = [...lines];
    while (header.length && header[header.length - 1].trim() === '') header.pop();
    return { header, trailer: [] };
  }
  let last = first;
  for (let i = lines.length - 1; i > first; i--) {
    if (isName(lines[i])) {
      last = i;
      break;
    }
  }
  const header = lines.slice(0, first);
  while (header.length && header[header.length - 1].trim() === '') header.pop();
  return { header, trailer: lines.slice(last + 1) };
}

/** The leading comment block of a declaration. Kept as the narrow reader other tools expect. */
export function headerLines(text) {
  return splitDeclaration(text).header;
}

/**
 * Render a declaration: the header (preserved from `existing` when the file is already
 * there, else the seed), a blank line, the measured names, then any trailing prose. `existing`
 * being the file's CURRENT contents is what makes a rewrite idempotent and non-destructive.
 */
export function renderBaseline(visible, existing = null) {
  const { header, trailer } = existing === null
    ? { header: defaultHeader(), trailer: [] }
    : splitDeclaration(existing);
  const tail = trailer.length ? trailer : ['']; // always terminate the file with a newline
  return [...header, '', ...visible.map((s) => s.name), ...tail].join('\n');
}

export function readBaseline(file) {
  return new Set(parseBaselineNames(readFileSync(file, 'utf-8')));
}

/** The name lines of a declaration's TEXT (what `readBaseline` reads off disk). */
export function parseBaselineNames(text) {
  return text
    .split('\n')
    .map((l) => l.trim())
    .filter((l) => l !== '' && !l.startsWith('#'));
}

/** Compare measured vs declared. Both directions — equal sets, not "growth only". */
export function diffVisibleSet(visible, declared) {
  const measured = new Set(visible.map((s) => s.name));
  return {
    added: [...measured].filter((n) => !declared.has(n)).sort(),
    gone: [...declared].filter((n) => !measured.has(n)).sort(),
  };
}

// ── lint one file → issue lines ─────────────────────────────────────────────
function lintFile(file, rel) {
  const issues = [];
  const dirName = basename(dirname(file));

  let content;
  try {
    content = readFileSync(file, 'utf-8');
  } catch (e) {
    issues.push(`[P0] file-read: ${e.message}\n  ${rel}`);
    return issues;
  }

  const fm = validateFrontmatter(content);

  // Internal validator error OR a frontmatter that failed to extract
  // (missing opening/closing `---`, empty) — fm.ok stays true on extract
  // failures but data is the empty default and deriveData never ran. The
  // structural rules below (name != dir, allowed-tools, subjects.team,
  // mandatory blocks) are schema checks over DERIVED frontmatter data — on
  // a data-less file they would stack misleading findings on top of the
  // extraction P0. Emit the root-cause findings and stop, matching the
  // pre-existing defensive behavior of the name/allowed-tools guards.
  if (!fm.ok || !fm.yamlString) {
    for (const f of fm.findings) issues.push(`[P0] frontmatter: ${f.class} — ${f.message}\n  ${rel}`);
    return issues;
  }
  for (const f of fm.findings) {
    issues.push(`[${f.severity}] frontmatter: ${f.class} — ${f.message}\n  ${rel}`);
  }

  // name != dir (shared-<dir> routing-wrapper exemption; non-string names are
  // already flagged by gate-name-* — pi falls back to the dir name)
  if (typeof fm.data.name === 'string' && fm.data.name && fm.data.name !== dirName && fm.data.name !== `shared-${dirName}`) {
    issues.push(`[P0] name: frontmatter name '${fm.data.name}' != directory '${dirName}'\n  ${rel}`);
  }

  // writing-skills frontmatter schema: allowed-tools is required for
  // Bounded/Workflow skills (Routing is the shared-router variant used by
  // planning/shared). reference and typeless skills are exempt.
  if (fm.data.type && ['Bounded', 'Workflow', 'Routing'].includes(fm.data.type) && !('allowed-tools' in fm.data)) {
    issues.push(`[P0] allowed-tools: type '${fm.data.type}' requires allowed-tools (writing-skills frontmatter schema)\n  ${rel}`);
  }

  // writing-skills frontmatter schema: subjects.team is REQUIRED on every
  // SKILL.md — "from issue **Team:** → AGENT_SESSION_TEAM → fallback
  // organisation-design-team" (#381 — 81/97 skills lacked it and no check
  // caught the gap; the linter now enforces presence + non-empty value).
  const subjectsTeam = fm.data['subjects.team'];
  if (typeof subjectsTeam !== 'string' || subjectsTeam.trim() === '') {
    issues.push(`[P0] subjects.team: missing required 'subjects.team' frontmatter key (writing-skills frontmatter schema — REQUIRED; fallback organisation-design-team)\n  ${rel}`);
  }

  // writing-skills Mandatory Blocks — every SKILL.md, no exceptions (#381):
  //   gate warning (⛔ MUST be read in full) after frontmatter, and
  //   continuity directive (Continue following the workflow) at the bottom.
  // Validation mirrors writing-skills' own grep contract verbatim.
  if (!content.includes('MUST be read in full')) {
    issues.push(`[P0] mandatory-blocks: missing '⛔ MUST be read in full' gate warning after frontmatter (writing-skills Mandatory Blocks — no exceptions)\n  ${rel}`);
  }
  if (!content.includes('Continue following the workflow')) {
    issues.push(`[P0] mandatory-blocks: missing 'Continue following the workflow' continuity directive at the bottom (writing-skills Mandatory Blocks — no exceptions)\n  ${rel}`);
  }

  // Catch agents asking forbidden question — AGENTS.md §Batch Implementation
  if (/sequential\s+or\s+parallel/i.test(content)) {
    issues.push(`[P0] forbidden-prompt: "sequential or parallel" — agents must plan parallelism themselves\n  ${rel}`);
  }

  return issues;
}

// ── run() seam (deps injection, load-gate.test.mjs pattern) ────────────────
export function run(argv, deps = {}) {
  const cwd = deps.cwd || process.cwd();
  const args = parseArgs(argv);

  if (args.help) { printHelp(); return 0; }

  const SKILLS_DIR = resolveSkillsDir(args, cwd);

  if (args.skillsDir && SKILLS_DIR && !existsSync(SKILLS_DIR)) {
    // D9 — explicit --skills-dir pointing at a missing dir is a script error
    console.error(`Error: skills directory not found: ${SKILLS_DIR}`);
    return 2;
  }

  if (!SKILLS_DIR || !existsSync(SKILLS_DIR)) {
    // implicit resolution found nothing — consumer repos may have no skills
    // tree; exit 0 (D9 dir-level decision)
    console.log(`ℹ  No skills directory found — nothing to lint.`);
    console.log('   Tried: --skills-dir, --repo/operations/skills, --repo/.agents/skills, --repo/skills, ./operations/skills, ./.agents/skills, ./skills');
    return 0;
  }

  const files = findSkillFiles(SKILLS_DIR);
  const issues = [];
  for (const file of files) {
    const rel = file.startsWith(cwd) ? file.slice(cwd.length + 1) : file;
    issues.push(...lintFile(file, rel));
  }

  // ── model-visible registry baseline (#4356) ──
  const { visible, hidden, notAdvertised, collisions } = visibleSet(SKILLS_DIR);
  const blockBytes = registryBlockBytes(visible);
  const decl = resolveDeclaration(SKILLS_DIR);
  const summary = `${visible.length} visible / ${hidden.length} hidden / ${blockBytes} B block`;
  // ⛔ NOTHING MAY BE PRINTED BEFORE `${files.length} SKILL.md files checked.`
  // The shipped consumer block (skills/post-deploy-verify/infra-verify/SKILL.md) reads the
  // checked count as `n=${out%% *}` — THE FIRST whitespace-delimited token of stdout — and
  // refuses on `*[!0-9]*`. Prepending a report line made that token `Model-visible`, so the
  // consumer's fail-closed arm fired and skill-lint verification went dead in every tree that
  // runs the shipped skill (#4359 review round 5, blocking 1: four #1051 arms red at the PR
  // head, four green on origin/main). Report lines are therefore BUFFERED here and flushed
  // after the count line.
  const reportLines = [];

  if (args.emitBaseline) {
    if (!decl.owned) {
      console.error(
        `Error: this tree does not own a visibility declaration — ${SKILLS_DIR} is not the skills tree of the repo that ships this gate` +
        ` (declaration would be ${decl.file}).`,
      );
      return 2;
    }
    const existingText = existsSync(decl.file) ? readFileSync(decl.file, 'utf-8') : null;
    const existingNames = existingText === null ? [] : parseBaselineNames(existingText);
    // Refuse to EMPTY a declaration that declares something. `--emit-baseline --skills-dir
    // skills/planning` used to write `0` names over the repo-wide declaration and exit 0 — the
    // reviewed artifact destroyed, with a success message (#4356 review round 4, finding 1).
    if (visible.length === 0 && existingNames.length > 0) {
      console.error(
        `Error: refusing to rewrite ${decl.file} — ${SKILLS_DIR} advertises 0 skills, but the declaration` +
        ` declares ${existingNames.length}. A declaration is repo-wide; --skills-dir pointing at a` +
        ` SUBDIRECTORY is the usual cause. Nothing was written.`,
      );
      return 2;
    }
    try {
      writeFileSync(
        decl.file,
        // Preserve the existing header: a rewrite changes the NAMES, nothing else. Regenerating
        // the header reverted reviewed corrections (#4356 review round 2, finding 1).
        renderBaseline(visible, existingText),
      );
    } catch (e) {
      // `--help` documents 2 for a failed write. Uncaught, this threw and node exited 1 — the
      // SAME code as "findings found", so a caller could not tell a write failure from a lint
      // finding (#4356 review round 3, finding 2: a documented exit code the code never returns).
      console.error(`Error: could not write ${decl.file}: ${e.message}`);
      return 2;
    }
    console.log(`Wrote ${decl.file} — ${visible.length} model-visible skill(s), ${blockBytes} B registry block.`);
    return issues.length === 0 ? 0 : 1;
  }

  if (decl.owned) {
    // A tree that ships this gate must declare its budget: a missing or unreadable
    // declaration turns the gate off, and a silent off-switch is a FAIL-OPEN.
    let declared = null;
    if (!existsSync(decl.file)) {
      issues.push(
        `[P0] visibility-baseline: ${decl.file} is missing.\n` +
        `  This repo ships the check, so it must declare what it advertises. Recreate it with:` +
        ` \`node scripts/check-skill-lint.mjs --emit-baseline\` (measured now: ${summary}).`,
      );
    } else {
      try {
        declared = readBaseline(decl.file);
      } catch (e) {
        issues.push(`[P0] visibility-baseline: ${decl.file} is unreadable (${e.message}) — an unreadable declaration is not a pass`);
      }
    }
    if (declared) {
      const { added, gone } = diffVisibleSet(visible, declared);
      reportLines.push(`Model-visible registry: ${summary} (declared: ${declared.size}).`);
      if (added.length || gone.length) {
        const what = [];
        if (added.length) what.push(`newly ADVERTISED (not in the baseline): ${added.join(', ')}`);
        if (gone.length) what.push(`no longer advertised or gone (declared, not measured): ${gone.join(', ')}`);
        issues.push(
          `[P0] visibility-baseline: the model-visible skill set drifted from ${decl.file} — ${what.join('; ')}.\n` +
          `  A skill's description+location is emitted into EVERY request's system prompt, so this is a per-request token cost (#4356).\n` +
          `  Land the skill HIDDEN with \`disable-model-invocation: true\` in its frontmatter (no ceremony), or update the baseline` +
          ` IN THIS COMMIT with \`node scripts/check-skill-lint.mjs --emit-baseline\` and say in the PR body which side it lands on.`,
        );
      }
    }
  } else {
    // Declared population, stated not silent: a run with no enforcement must be
    // distinguishable from a clean run.
    reportLines.push(
      `Model-visible registry: ${summary} — NOT ENFORCED` +
      (decl.copiedGate
        ? decl.foreignMarker
          ? ' (this tree ships a COPY of the gate but is not the repo it ships from; its skills are its own)'
          : ' (no owner marker: package.json does not name this gate\'s repo and no declaration sits beside the gate)'
        : ' (no declaration owned by this tree)'),
    );
  }

  // Both are ambiguities pi resolves silently, so the datum cannot be trusted.
  for (const c of collisions) {
    issues.push(
      `[P0] visibility-baseline: two skills claim the name '${c.name}' — pi advertises only the first it loads` +
      ` (${c.kept}) and drops ${c.dropped}, so this budget cannot be measured. Give one of them a distinct \`name:\`.`,
    );
  }
  if (notAdvertised.length) {
    reportLines.push(
      `ℹ  ${notAdvertised.length} SKILL.md file(s) are not advertised (no description — pi loads no skill without one): ` +
      notAdvertised.map((s) => s.filePath).join(', '),
    );
  }

  // The checked count is stdout's FIRST line — the consumer's parse contract (see `reportLines`).
  console.log(`${files.length} SKILL.md files checked. ${issues.length} issue(s).`);
  for (const line of reportLines) console.log(line);
  if (issues.length === 0) {
    console.log('Clean.');
    return 0;
  }
  for (const i of issues) console.log(`\n${i}`);
  return 1;
}

// #708 — symlink-insensitive. The previous `pathToFileURL(process.argv[1]).href
// === import.meta.url` comparison was false whenever ANY component of the
// invocation path was a symlink (macOS `/var` → `/private/var`; a consumer
// repo's symlinked `scripts/` dir), so this fail-CLOSED #254 gate printed
// nothing and exited 0 — indistinguishable from a clean run.
if (isMain(import.meta.url, process.argv[1])) {
  process.exit(run(process.argv.slice(2)));
}
