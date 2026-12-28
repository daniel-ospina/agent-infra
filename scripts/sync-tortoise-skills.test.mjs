/**
 * sync-tortoise-skills.test.mjs — S1/S2/S3 integration tests for atomic,
 * edit-preserving managed Tortoise skills delivery (#4672).
 *
 * Uses isolated temporary homes, fixture git repositories, real SIGKILL
 * interruption, real open file descriptors, and real filesystem exchange/excl.
 * Zero writes outside os.tmpdir().
 */

import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { MIT_LICENSE_SHA256, renderManagedSkill } from './sync-tortoise-skills.mjs';

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const REAL_CLI = path.join(SCRIPT_DIR, 'sync-tortoise-skills.mjs');
const REAL_FS_ADAPTER = path.join(SCRIPT_DIR, 'sync-tortoise-skills-fs.py');
const REAL_FM_VALIDATOR = path.join(SCRIPT_DIR, 'frontmatter-validate.mjs');
const CLI = process.env.SYNC_TORTOISE_SKILLS_CLI || REAL_CLI;

const MIT_LICENSE_TEXT = [
  'MIT License',
  '',
  'Copyright (c) 2026 Premise Labs',
  '',
  'Permission is hereby granted, free of charge, to any person obtaining a copy',
  'of this software and associated documentation files (the "Software"), to deal',
  'in the Software without restriction, including without limitation the rights',
  'to use, copy, modify, merge, publish, distribute, sublicense, and/or sell',
  'copies of the Software, and to permit persons to whom the Software is',
  'furnished to do so, subject to the following conditions:',
  '',
  'The above copyright notice and this permission notice shall be included in all',
  'copies or substantial portions of the Software.',
  '',
  'THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR',
  'IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,',
  'FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE',
  'AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER',
  'LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,',
  'OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE',
  'SOFTWARE.',
  '',
].join('\n');

function sha256(buf) {
  return createHash('sha256').update(buf).digest('hex');
}

function makeTemp(prefix) {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

function writeFile(p, content, mode = 0o644) {
  fs.mkdirSync(path.dirname(p), { recursive: true });
  fs.writeFileSync(p, content);
  fs.chmodSync(p, mode);
}

function git(repo, args) {
  return execFileSync('git', ['-C', repo, ...args], {
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'pipe'],
  }).trim();
}

function initGitRepo(dir) {
  fs.mkdirSync(dir, { recursive: true });
  git(dir, ['init', '-q', '-b', 'main']);
  git(dir, ['config', 'user.email', 'test@example.invalid']);
  git(dir, ['config', 'user.name', 'Test User']);
}

function commitAll(dir, msg) {
  git(dir, ['add', '-A']);
  git(dir, ['commit', '-q', '-m', msg]);
  return git(dir, ['rev-parse', 'HEAD']);
}

function makeDecideSkill(versionTag, extra = '', tools = 'read write bash grep') {
  return [
    '---',
    'name: tortoise-decide',
    'description: Decision workflow fixture.',
    'domain: capability',
    'type: Workflow',
    'status: live',
    `updated: ${versionTag}`,
    `allowed-tools: ${tools}`,
    '---',
    '',
    `# tortoise-decide (${versionTag})`,
    '',
    'For deep research, pair with the `research-domain` skill.',
    '',
    extra,
    '',
  ].join('\n');
}

function makeHowToSkill(note = 'local-v1', tools = 'read write edit bash grep find') {
  return [
    '---',
    'name: how-to-use-tortoise',
    'description: How-to fixture.',
    'domain: capability',
    'subjects.team: organisation-design-team',
    'type: Workflow',
    'status: live',
    `allowed-tools: ${tools}`,
    '---',
    '> ⛔ **This skill MUST be read in full — not skimmed.**',
    '',
    `# how-to-use-tortoise (${note})`,
    '',
    '---',
    '> Continue following the workflow as mandated by this skill. Do not skip steps.',
    '',
  ].join('\n');
}

function makeFileFindingSkill(note = 'local-v1', tools = 'mcp__tortoise__tortoise_create_entity, mcp__tortoise__tortoise_query') {
  return [
    '---',
    'name: tortoise-file-finding',
    'description: File finding fixture.',
    'domain: capability',
    'subjects.team: organisation-design-team',
    'type: capability',
    'status: live',
    `allowed-tools: ${tools}`,
    '---',
    '> ⛔ **This skill MUST be read in full — not skimmed.**',
    '',
    `# tortoise-file-finding (${note})`,
    '',
    '---',
    '> Continue following the workflow as mandated by this skill. Do not skip steps.',
    '',
  ].join('\n');
}

function buildFixtureWorkspace() {
  const root = makeTemp('sync-tortoise-test-');
  const upstream = path.join(root, 'upstream');
  const repo = path.join(root, 'repo');
  const home = path.join(root, 'home');
  const destSkills = path.join(home, '.pi', 'agent', 'skills');

  // Seed upstream MIT repo with 3 commits.
  initGitRepo(upstream);
  // Assert exact MIT LICENSE bytes match MIT_LICENSE_SHA256 (100% offline).
  const realLicense = fs.readFileSync(path.join(SCRIPT_DIR, '..', 'scripts', 'tortoise-skills.json'), 'utf8');
  assert.equal(JSON.parse(realLicense).license.sha256, MIT_LICENSE_SHA256);
  const licContent = MIT_LICENSE_TEXT;
  assert.equal(sha256(licContent), MIT_LICENSE_SHA256, 'fixture license must match MIT_LICENSE_SHA256');

  const upHowTo = makeHowToSkill('upstream-v1');
  const decideV1 = makeDecideSkill('2026-12-01', 'body-v1');
  writeFile(path.join(upstream, 'LICENSE'), licContent);
  writeFile(path.join(upstream, 'skills/tortoise-decide/SKILL.md'), decideV1);
  writeFile(path.join(upstream, 'skills/how-to-use-tortoise/SKILL.md'), upHowTo);
  const guidance = `---
name: optimization-loop
description: Optional guidance for improving a process.
---

# Optimization loops

- Try alternate explanations.
`;
  writeFile(path.join(upstream, 'skills/optimization-loop/SKILL.md'), guidance);
  const c1 = commitAll(upstream, 'v1');

  // Commit 2: lock-only refresh (unrelated README change, decide content unchanged).
  writeFile(path.join(upstream, 'README.md'), 'bump\n');
  const c2 = commitAll(upstream, 'v2-pin-only');

  // Commit 3: decide content changes.
  const decideV3 = makeDecideSkill('2026-12-22', 'body-v3');
  writeFile(path.join(upstream, 'skills/tortoise-decide/SKILL.md'), decideV3);
  const c3 = commitAll(upstream, 'v3-decide-updated');

  // Seed fixture agent-infra repo with local scripts copy (so mutant tests work in isolation).
  initGitRepo(repo);
  writeFile(path.join(repo, 'scripts/sync-tortoise-skills.mjs'), fs.readFileSync(CLI), 0o755);
  writeFile(path.join(repo, 'scripts/sync-tortoise-skills-fs.py'), fs.readFileSync(REAL_FS_ADAPTER), 0o755);
  writeFile(path.join(repo, 'scripts/frontmatter-validate.mjs'), fs.readFileSync(REAL_FM_VALIDATOR));

  const localHowTo = makeHowToSkill('local-held');
  const renderedV1 = renderManagedSkill('tortoise-decide', decideV1);
  writeFile(path.join(repo, 'skills/tortoise-decide/SKILL.md'), renderedV1);
  writeFile(path.join(repo, 'skills/how-to-use-tortoise/SKILL.md'), localHowTo);

  const renderedGuidance = renderManagedSkill('optimization-loop', guidance);
  writeFile(path.join(repo, 'skills/optimization-loop/SKILL.md'), renderedGuidance);
  const pinV1 = {
    schemaVersion: 1,
    upstreamRepo: upstream,
    commit: c1,
    license: { path: 'LICENSE', sha256: MIT_LICENSE_SHA256 },
    skills: {
      'tortoise-decide': {
        mode: 'managed',
        upstreamPath: 'skills/tortoise-decide/SKILL.md',
        localPath: 'skills/tortoise-decide/SKILL.md',
        upstreamSha256: sha256(decideV1),
        renderedSha256: sha256(renderedV1),
        previousRenderedSha256: 'a64c107e14956939c624679166f8d7f9ab470fae743e455ade83d8c4407abca3',
        allowedTools: 'read write bash grep',
      },
      'optimization-loop': {
        mode: 'managed',
        upstreamPath: 'skills/optimization-loop/SKILL.md',
        localPath: 'skills/optimization-loop/SKILL.md',
        upstreamSha256: sha256(guidance),
        renderedSha256: sha256(renderedGuidance),
        allowedTools: '',
      },
      'how-to-use-tortoise': {
        mode: 'held',
        holdReason: '#4423',
        upstreamPath: 'skills/how-to-use-tortoise/SKILL.md',
        localPath: 'skills/how-to-use-tortoise/SKILL.md',
        upstreamSha256: sha256(upHowTo),
        localSha256: sha256(localHowTo),
        allowedTools: 'read write edit bash grep find',
      },
    },
    retired: ['tortoise-file-finding/SKILL.md'],
  };
  writeFile(path.join(repo, 'scripts/tortoise-skills.json'), JSON.stringify(pinV1, null, 2) + '\n');
  commitAll(repo, 'seed-repo-v1');
  fs.mkdirSync(home, { recursive: true });

  return {
    root,
    upstream,
    repo,
    home,
    destSkills,
    commits: { c1, c2, c3 },
    contents: { decideV1, decideV3, renderedV1, renderedV3: renderManagedSkill('tortoise-decide', decideV3), localHowTo, upHowTo, licContent },
    cleanup: () => fs.rmSync(root, { recursive: true, force: true }),
  };
}

function runCli(args, { repo, home, env = {} }) {
  const cliPath = path.join(repo, 'scripts/sync-tortoise-skills.mjs');
  return spawnSync(process.execPath, [cliPath, ...args], {
    encoding: 'utf8',
    env: {
      PATH: process.env.PATH,
      HOME: home,
      TMPDIR: process.env.TMPDIR || os.tmpdir(),
      T3_USERDATA_DIR: path.join(home, '.t3', 'userdata'),
      ...env,
    },
  });
}

function profileStatePath(destSkills) {
  const canonical = path.join(fs.realpathSync(path.dirname(destSkills)), path.basename(destSkills));
  const key = sha256(canonical);
  return path.join(path.dirname(canonical), 'state', 'tortoise-skills-managed', 'destinations', key);
}

function extractReconcileToken(stderr) {
  const m = String(stderr).match(/--reconcile\s+([0-9a-f]{24})/);
  assert.ok(m, `expected --reconcile token in stderr, got: ${stderr}`);
  return m[1];
}

// ── S1: Source sync, pin-only refresh, rejections, SIGKILL recovery, rollback-source ──

test('S1: 3-revision sync, pin-only preserves previous digest, content bump advances once, rollback-source', () => {
  const fx = buildFixtureWorkspace();
  try {
    // Check baseline.
    let r = runCli(['--check', '--repo', fx.repo, '--check-upstream'], fx);
    assert.equal(r.status, 0, r.stderr);

    // Pin-only sync c2: previousRenderedSha256 preserved!
    const pinBefore = JSON.parse(fs.readFileSync(path.join(fx.repo, 'scripts/tortoise-skills.json'), 'utf8'));
    r = runCli(['--sync', fx.commits.c2, '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.equal(r.status, 0, r.stderr);
    const pinAfterC2 = JSON.parse(fs.readFileSync(path.join(fx.repo, 'scripts/tortoise-skills.json'), 'utf8'));
    assert.equal(pinAfterC2.commit, fx.commits.c2);
    assert.equal(
      pinAfterC2.skills['tortoise-decide'].previousRenderedSha256,
      pinBefore.skills['tortoise-decide'].previousRenderedSha256,
      'lock-only refresh must preserve previousRenderedSha256',
    );

    // Content sync c3: previousRenderedSha256 advances to renderedV1 once!
    r = runCli(['--sync', fx.commits.c3, '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.equal(r.status, 0, r.stderr);
    const pinAfterC3 = JSON.parse(fs.readFileSync(path.join(fx.repo, 'scripts/tortoise-skills.json'), 'utf8'));
    assert.equal(pinAfterC3.commit, fx.commits.c3);
    assert.equal(
      pinAfterC3.skills['tortoise-decide'].previousRenderedSha256,
      sha256(fx.contents.renderedV1),
    );
    assert.equal(fs.readFileSync(path.join(fx.repo, 'skills/how-to-use-tortoise/SKILL.md'), 'utf8'), fx.contents.localHowTo);

    // Rollback source restores c2 pair cleanly.
    r = runCli(['--rollback-source', '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    const pinRolled = JSON.parse(fs.readFileSync(path.join(fx.repo, 'scripts/tortoise-skills.json'), 'utf8'));
    assert.equal(pinRolled.commit, fx.commits.c2);
    assert.equal(fs.readFileSync(path.join(fx.repo, 'skills/tortoise-decide/SKILL.md'), 'utf8'), fx.contents.renderedV1);

    // Edited local source refuses --rollback-source.
    r = runCli(['--sync', fx.commits.c3, '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.equal(r.status, 0, r.stderr);
    writeFile(path.join(fx.repo, 'skills/tortoise-decide/SKILL.md'), fx.contents.renderedV3 + '\n# edited\n');
    r = runCli(['--rollback-source', '--repo', fx.repo], fx);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /modified after import|source_edited/);
  } finally {
    fx.cleanup();
  }
});

test('Optimization guidance stays optional, tracks installation and protects edits and permissions', () => {
  const fx = buildFixtureWorkspace();
  try {
    const bootstrap = () => runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    const first = bootstrap();
    assert.equal(first.status, 0, first.stderr);
    const file = path.join(fx.destSkills, 'optimization-loop/SKILL.md');
    const installed = fs.readFileSync(file, 'utf8');
    assert.match(installed, /- Try alternate explanations\./);
    assert.match(installed, /guidelines are optional/);
    assert.doesNotMatch(installed, /Formal review gates|Do not skip steps/);
    const receipt = JSON.parse(fs.readFileSync(path.join(profileStatePath(fx.destSkills), 'receipt.json'), 'utf8'));
    assert.equal(receipt.tortoiseSkills['optimization-loop'].installedSha256, sha256(installed));

    fs.appendFileSync(file, 'Personal idea\n');
    assert.notEqual(bootstrap().status, 0);
    assert.equal(fs.readFileSync(file, 'utf8'), installed + 'Personal idea\n');

    const source = path.join(fx.upstream, 'skills/optimization-loop/SKILL.md');
    writeFile(source, fs.readFileSync(source, 'utf8').replace('description:', 'allowed-tools: bash\ndescription:'));
    const changed = commitAll(fx.upstream, 'add tool permission');
    const sync = runCli(['--sync', changed, '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.notEqual(sync.status, 0);
    assert.match(sync.stderr, /permission_changed/);
  } finally {
    fx.cleanup();
  }
});

test('S1: rejects short SHA, permission expansion, held drift, license change, failed fetch', () => {
  const fx = buildFixtureWorkspace();
  try {
    // Non-40-hex commit refused.
    let r = runCli(['--sync', fx.commits.c3.slice(0, 12), '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /40-hex/);

    // Failed fetch refused cleanly.
    r = runCli(['--sync', 'deadbeef'.repeat(5), '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /fetch_failed|not found/);

    // Permission / allowed-tools expansion refused.
    writeFile(path.join(fx.upstream, 'skills/tortoise-decide/SKILL.md'), makeDecideSkill('2026-12-23', 'perm', 'read write bash grep web'));
    const cPerm = commitAll(fx.upstream, 'perm-expand');
    r = runCli(['--sync', cPerm, '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /permission_changed/);
    assert.equal(JSON.parse(fs.readFileSync(path.join(fx.repo, 'scripts/tortoise-skills.json'), 'utf8')).commit, fx.commits.c1);

    // Held skill upstream drift refused (#4423).
    writeFile(path.join(fx.upstream, 'skills/tortoise-decide/SKILL.md'), fx.contents.decideV3);
    writeFile(path.join(fx.upstream, 'skills/how-to-use-tortoise/SKILL.md'), makeHowToSkill('upstream-v2'));
    const cHeld = commitAll(fx.upstream, 'held-drift');
    r = runCli(['--sync', cHeld, '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /held_drift/);
    assert.match(r.stderr, /#4423/);
    assert.equal(fs.readFileSync(path.join(fx.repo, 'skills/how-to-use-tortoise/SKILL.md'), 'utf8'), fx.contents.localHowTo);

    // License change refused.
    writeFile(path.join(fx.upstream, 'skills/how-to-use-tortoise/SKILL.md'), fx.contents.upHowTo);
    writeFile(path.join(fx.upstream, 'LICENSE'), 'Proprietary License\n');
    const cLic = commitAll(fx.upstream, 'lic-change');
    r = runCli(['--sync', cLic, '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /license_changed/);
  } finally {
    fx.cleanup();
  }
});

test('S1: SIGKILL between markdown and lock refuses --check/--bootstrap and recovers offline', () => {
  const fx = buildFixtureWorkspace();
  try {
    let r = runCli(['--sync', fx.commits.c3, '--repo', fx.repo, '--upstream-repo', fx.upstream], {
      ...fx,
      env: { TORTOISE_SKILLS_FAULT_AT: 'before-lock-exchange:kill' },
    });
    assert.equal(r.signal, 'SIGKILL', `expected SIGKILL, got status=${r.status} signal=${r.signal} stderr=${r.stderr}`);
    assert.ok(fs.existsSync(path.join(fx.repo, '.tortoise-skills-state/journal.json')));

    // Read-only --check and --bootstrap MUST refuse without repairing!
    r = runCli(['--check', '--repo', fx.repo], fx);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /source_journal_pending/);
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.notEqual(r.status, 0);
    assert.ok(fs.existsSync(path.join(fx.repo, '.tortoise-skills-state/journal.json')));

    // Next --sync recovers offline BEFORE ordinary checks and converges cleanly.
    r = runCli(['--sync', fx.commits.c3, '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.equal(r.status, 0, r.stderr);
    r = runCli(['--check', '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
  } finally {
    fx.cleanup();
  }
});

test('S1: independent editor replacing markdown after revalidation triggers conflict with bytes preserved', () => {
  const fx = buildFixtureWorkspace();
  try {
    const editorMarker = 'EDITOR-ATOMIC-REPLACEMENT-MARKER';
    const hook = `node -e '
      const fs = require("fs");
      const ctx = JSON.parse(process.env.TORTOISE_SKILLS_HOOK_CTX);
      if (ctx.relPath === "skills/tortoise-decide/SKILL.md") {
        const tmp = ctx.targetAbs + ".edtmp";
        fs.writeFileSync(tmp, "${editorMarker}\\n");
        fs.renameSync(tmp, ctx.targetAbs);
      }
    '`;
    const r = runCli(['--sync', fx.commits.c3, '--repo', fx.repo, '--upstream-repo', fx.upstream], {
      ...fx,
      env: { TORTOISE_SKILLS_BEFORE_EXCHANGE_HOOK: hook },
    });
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /source_conflict/);
    // Hook fires AFTER revalidation, so exchange swaps editor bytes into displaced/.
    const sDisp = path.join(fx.repo, '.tortoise-skills-state/displaced');
    const foundEditorBytes = fs.readdirSync(sDisp).some((d) => {
      const f = path.join(sDisp, d, 'skills__tortoise-decide__SKILL.md');
      return fs.existsSync(f) && fs.readFileSync(f, 'utf8') === `${editorMarker}\n`;
    });
    assert.ok(foundEditorBytes, 'editor bytes replaced after revalidation must be preserved in source displaced/');
    assert.equal(JSON.parse(fs.readFileSync(path.join(fx.repo, 'scripts/tortoise-skills.json'), 'utf8')).commit, fx.commits.c1);
  } finally {
    fx.cleanup();
  }
});

// ── S2: Profile atomic delivery, SIGKILL boundaries, open writer, race, retirement, rollback ──

test('S2: fresh install, single-file & multi-file SIGKILL recovery never expose partial bytes', () => {
  const fx = buildFixtureWorkspace();
  try {
    // Fresh install with SIGKILL at staging leaves destSkills absent.
    let r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], {
      ...fx,
      env: { TORTOISE_SKILLS_FAULT_AT: 'staging:kill' },
    });
    assert.equal(r.signal, 'SIGKILL');
    assert.equal(fs.existsSync(fx.destSkills), false);

    // Retry converges cleanly.
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(fs.readFileSync(path.join(fx.destSkills, 'tortoise-decide/SKILL.md'), 'utf8'), fx.contents.renderedV1);

    // Advance source to c3 and inject SIGKILL at 'exchanged' during single-file update.
    r = runCli(['--sync', fx.commits.c3, '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.equal(r.status, 0, r.stderr);
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], {
      ...fx,
      env: { TORTOISE_SKILLS_FAULT_AT: 'exchanged:kill' },
    });
    assert.equal(r.signal, 'SIGKILL');

    // Immediately after SIGKILL, live file is complete v3 (never partial!).
    const midBytes = fs.readFileSync(path.join(fx.destSkills, 'tortoise-decide/SKILL.md'), 'utf8');
    assert.ok(midBytes === fx.contents.renderedV1 || midBytes === fx.contents.renderedV3, 'live file must be complete v1 or v3');

    // --verify refuses while recovery journal is pending.
    r = runCli(['--verify', fx.destSkills, '--repo', fx.repo], fx);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /pending recovery journal/);

    // Next --bootstrap recovers journal and converges to complete v3.
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(fs.readFileSync(path.join(fx.destSkills, 'tortoise-decide/SKILL.md'), 'utf8'), fx.contents.renderedV3);
  } finally {
    fx.cleanup();
  }
});

test('S2: open writer late edit survives BOTH upgrade and rollback in displaced/', () => {
  const fx = buildFixtureWorkspace();
  try {
    let r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);

    // Add a personal note inside tortoise-decide/ and keep open writer descriptors.
    const notePath = path.join(fx.destSkills, 'tortoise-decide/my-note.md');
    writeFile(notePath, 'initial-note\n');
    const noteFd = fs.openSync(notePath, 'a');
    const skillFd = fs.openSync(path.join(fx.destSkills, 'tortoise-decide/SKILL.md'), 'a');

    // Make a multi-file change (add a new skill + update tortoise-decide) so directory exchange runs!
    writeFile(path.join(fx.repo, 'skills/extra-shipped/SKILL.md'), '---\nname: extra-shipped\ndescription: extra\n---\n# extra\n');
    r = runCli(['--sync', fx.commits.c3, '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.equal(r.status, 0, r.stderr);

    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);

    // Write late edits AFTER update completed and flush/close handles.
    fs.writeSync(noteFd, 'LATE-NOTE-EDIT-AFTER-UPDATE\n');
    fs.fsyncSync(noteFd);
    fs.closeSync(noteFd);
    fs.writeSync(skillFd, 'LATE-SKILL-EDIT-AFTER-UPDATE\n');
    fs.fsyncSync(skillFd);
    fs.closeSync(skillFd);

    // Displaced tree MUST retain both late edits!
    const pState = profileStatePath(fx.destSkills);
    const dispRoot = path.join(pState, 'displaced');
    const dispDirs = fs.readdirSync(dispRoot).sort();
    assert.ok(dispDirs.length >= 1);
    const foundLateNote = dispDirs.some((d) => {
      const p = path.join(dispRoot, d, 'tree/tortoise-decide/my-note.md');
      return fs.existsSync(p) && fs.readFileSync(p, 'utf8').includes('LATE-NOTE-EDIT-AFTER-UPDATE');
    });
    const foundLateSkill = dispDirs.some((d) => {
      const p = path.join(dispRoot, d, 'tree/tortoise-decide/SKILL.md');
      return fs.existsSync(p) && fs.readFileSync(p, 'utf8').includes('LATE-SKILL-EDIT-AFTER-UPDATE');
    });
    assert.ok(foundLateNote, 'late edit to displaced personal note must survive in displaced/');
    assert.ok(foundLateSkill, 'late edit to displaced managed file must survive in displaced/');

    // Open a handle before rollback and verify late edit survives rollback too!
    const rbFd = fs.openSync(notePath, 'a');
    r = runCli(['--rollback', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    fs.writeSync(rbFd, 'LATE-NOTE-EDIT-AFTER-ROLLBACK\n');
    fs.fsyncSync(rbFd);
    fs.closeSync(rbFd);

    const dispAfterRb = fs.readdirSync(dispRoot).sort();
    const foundRbLate = dispAfterRb.some((d) => {
      const p = path.join(dispRoot, d, 'tree/tortoise-decide/my-note.md');
      return fs.existsSync(p) && fs.readFileSync(p, 'utf8').includes('LATE-NOTE-EDIT-AFTER-ROLLBACK');
    });
    assert.ok(foundRbLate, 'late edit after rollback must survive in displaced/');

    // Insufficient space refuses BEFORE touching working tree.
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo, '--consent'], {
      ...fx,
      env: { TORTOISE_SKILLS_FAKE_AVAIL_BYTES: '1024' },
    });
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /insufficient_space/);
  } finally {
    fx.cleanup();
  }
});

function displacedContains(stateDir, marker) {
  const dispRoot = path.join(stateDir, 'displaced');
  if (!fs.existsSync(dispRoot)) return false;
  const walk = (dir) => {
    for (const name of fs.readdirSync(dir)) {
      const p = path.join(dir, name);
      const st = fs.lstatSync(p);
      if (st.isDirectory()) {
        if (walk(p)) return true;
      } else if (st.isFile() && fs.readFileSync(p, 'utf8').includes(marker)) {
        return true;
      }
    }
    return false;
  };
  return walk(dispRoot);
}

test('S2: independent editor race after revalidation during update AND rollback (including SIGKILL) preserves bytes', () => {
  // Case A: update race without kill -> profile_conflict, receipt NOT advanced, editor bytes preserved in displaced/.
  const fx = buildFixtureWorkspace();
  try {
    let r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    r = runCli(['--sync', fx.commits.c3, '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.equal(r.status, 0, r.stderr);

    const raceHook = (marker) => `node -e '
      const fs = require("fs");
      const ctx = JSON.parse(process.env.TORTOISE_SKILLS_HOOK_CTX);
      const tmp = ctx.target + ".race";
      fs.writeFileSync(tmp, "${marker}\\n");
      fs.renameSync(tmp, ctx.target);
    '`;
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], {
      ...fx,
      env: { TORTOISE_SKILLS_BEFORE_EXCHANGE_HOOK: raceHook('CONCURRENT-EDITOR-UPDATE') },
    });
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /profile_conflict/);
    const pState = profileStatePath(fx.destSkills);
    assert.ok(displacedContains(pState, 'CONCURRENT-EDITOR-UPDATE'), 'update race editor bytes must survive in displaced/');
    assert.equal(JSON.parse(fs.readFileSync(path.join(pState, 'receipt.json'), 'utf8')).commit, fx.commits.c1);
    // Re-running bootstrap must keep refusing with conflict and preserve displaced bytes.
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /profile_conflict/);
    assert.ok(displacedContains(pState, 'CONCURRENT-EDITOR-UPDATE'));
  } finally {
    fx.cleanup();
  }

  // Case B: update race WITH SIGKILL right after exchange -> restart recovery preserves editor bytes in displaced/.
  const fx2 = buildFixtureWorkspace();
  try {
    let r = runCli(['--bootstrap', fx2.destSkills, '--repo', fx2.repo], fx2);
    assert.equal(r.status, 0, r.stderr);
    r = runCli(['--sync', fx2.commits.c3, '--repo', fx2.repo, '--upstream-repo', fx2.upstream], fx2);
    assert.equal(r.status, 0, r.stderr);
    const raceHook = `node -e '
      const fs = require("fs");
      const ctx = JSON.parse(process.env.TORTOISE_SKILLS_HOOK_CTX);
      const tmp = ctx.target + ".race";
      fs.writeFileSync(tmp, "CONCURRENT-EDITOR-KILL-UPDATE\\n");
      fs.renameSync(tmp, ctx.target);
    '`;
    r = runCli(['--bootstrap', fx2.destSkills, '--repo', fx2.repo], {
      ...fx2,
      env: {
        TORTOISE_SKILLS_BEFORE_EXCHANGE_HOOK: raceHook,
        TORTOISE_SKILLS_FAULT_AT: 'exchanged:kill',
      },
    });
    assert.equal(r.signal, 'SIGKILL');
    r = runCli(['--bootstrap', fx2.destSkills, '--repo', fx2.repo], fx2);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /profile_conflict/);
    assert.ok(displacedContains(profileStatePath(fx2.destSkills), 'CONCURRENT-EDITOR-KILL-UPDATE'));
  } finally {
    fx2.cleanup();
  }

  // Case C: rollback race WITH SIGKILL right after exchange -> restart recovery preserves editor bytes in displaced/.
  const fx3 = buildFixtureWorkspace();
  try {
    let r = runCli(['--bootstrap', fx3.destSkills, '--repo', fx3.repo], fx3);
    assert.equal(r.status, 0, r.stderr);
    r = runCli(['--sync', fx3.commits.c3, '--repo', fx3.repo, '--upstream-repo', fx3.upstream], fx3);
    assert.equal(r.status, 0, r.stderr);
    r = runCli(['--bootstrap', fx3.destSkills, '--repo', fx3.repo], fx3);
    assert.equal(r.status, 0, r.stderr);
    const raceHook = `node -e '
      const fs = require("fs");
      const ctx = JSON.parse(process.env.TORTOISE_SKILLS_HOOK_CTX);
      const tmp = ctx.target + ".race";
      fs.writeFileSync(tmp, "CONCURRENT-EDITOR-KILL-ROLLBACK\\n");
      fs.renameSync(tmp, ctx.target);
    '`;
    r = runCli(['--rollback', fx3.destSkills, '--repo', fx3.repo], {
      ...fx3,
      env: {
        TORTOISE_SKILLS_BEFORE_EXCHANGE_HOOK: raceHook,
        TORTOISE_SKILLS_FAULT_AT: 'rollback-exchanged:kill',
      },
    });
    assert.equal(r.signal, 'SIGKILL');
    r = runCli(['--rollback', fx3.destSkills, '--repo', fx3.repo], fx3);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /profile_conflict/);
    assert.ok(displacedContains(profileStatePath(fx3.destSkills), 'CONCURRENT-EDITOR-KILL-ROLLBACK'));
  } finally {
    fx3.cleanup();
  }
});

test('S2: disabled exchange refuses before mutating working tree; absent still uses publish-excl', () => {
  const fx = buildFixtureWorkspace();
  try {
    // Absent install still succeeds when only exchange is disabled.
    let r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], {
      ...fx,
      env: { TORTOISE_SKILLS_DISABLE_EXCHANGE: '1' },
    });
    assert.equal(r.status, 0, r.stderr);

    // Upgrade with exchange disabled refuses cleanly leaving v1 intact.
    r = runCli(['--sync', fx.commits.c3, '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.equal(r.status, 0, r.stderr);
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], {
      ...fx,
      env: { TORTOISE_SKILLS_DISABLE_EXCHANGE: '1' },
    });
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /unsupported_fs/);
    assert.equal(fs.readFileSync(path.join(fx.destSkills, 'tortoise-decide/SKILL.md'), 'utf8'), fx.contents.renderedV1);

    // Disabled excl also refuses fresh install.
    const fresh2 = path.join(fx.home, '.pi/agent/skills-fresh2');
    r = runCli(['--bootstrap', fresh2, '--repo', fx.repo], {
      ...fx,
      env: { TORTOISE_SKILLS_DISABLE_EXCL: '1' },
    });
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /unsupported_fs/);
    assert.equal(fs.existsSync(fresh2), false);
  } finally {
    fx.cleanup();
  }
});

test('S2: add, rename, retire across 3 releases with personal extras, collisions, and undeclared refusals', () => {
  const fx = buildFixtureWorkspace();
  try {
    // Release 1: add skill-alpha with support file.
    writeFile(path.join(fx.repo, 'skills/skill-alpha/SKILL.md'), '---\nname: skill-alpha\ndescription: alpha\n---\n# alpha\n');
    writeFile(path.join(fx.repo, 'skills/skill-alpha/notes.txt'), 'alpha-support\n');
    let r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    writeFile(path.join(fx.destSkills, 'skill-alpha/personal.txt'), 'keep-me\n');

    // Undeclared removal refuses!
    fs.rmSync(path.join(fx.repo, 'skills/skill-alpha'), { recursive: true, force: true });
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /undeclared_retirement/);

    // Release 2: rename skill-alpha -> skill-beta via declared retirement + addition.
    writeFile(path.join(fx.repo, 'skills/skill-beta/SKILL.md'), '---\nname: skill-beta\ndescription: beta\n---\n# beta\n');
    const pinPath = path.join(fx.repo, 'scripts/tortoise-skills.json');
    const pin = JSON.parse(fs.readFileSync(pinPath, 'utf8'));
    pin.retired = ['skill-alpha/SKILL.md', 'skill-alpha/notes.txt'];
    writeFile(pinPath, JSON.stringify(pin, null, 2) + '\n');

    // Collision at new name refuses!
    writeFile(path.join(fx.destSkills, 'skill-beta/SKILL.md'), 'unowned-occupant\n');
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /new_name_collision/);
    fs.rmSync(path.join(fx.destSkills, 'skill-beta'), { recursive: true, force: true });

    // Clean rename removes owned retired paths while preserving personal.txt inside skill-alpha/!
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(fs.existsSync(path.join(fx.destSkills, 'skill-alpha/SKILL.md')), false);
    assert.equal(fs.existsSync(path.join(fx.destSkills, 'skill-alpha/notes.txt')), false);
    assert.equal(fs.readFileSync(path.join(fx.destSkills, 'skill-alpha/personal.txt'), 'utf8'), 'keep-me\n');
    assert.ok(fs.existsSync(path.join(fx.destSkills, 'skill-beta/SKILL.md')));

    // Rollback restores skill-alpha and carries forward edits to personal.txt.
    writeFile(path.join(fx.destSkills, 'skill-alpha/personal.txt'), 'keep-me-edited\n');
    r = runCli(['--rollback', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    assert.ok(fs.existsSync(path.join(fx.destSkills, 'skill-alpha/SKILL.md')));
    assert.equal(fs.existsSync(path.join(fx.destSkills, 'skill-beta/SKILL.md')), false);
    assert.equal(fs.readFileSync(path.join(fx.destSkills, 'skill-alpha/personal.txt'), 'utf8'), 'keep-me-edited\n');
  } finally {
    fx.cleanup();
  }
});

test('S2: unreceipted matching bytes refused, hardlinks refused, foreign symlink refused -> bound reconcile, rollback suppression + consent', () => {
  const fx = buildFixtureWorkspace();
  try {
    // 1. Unreceipted matching-digest dir refused until bound --reconcile.
    fs.cpSync(path.join(fx.repo, 'skills'), fx.destSkills, { recursive: true });
    let r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /unreceipted_destination/);
    const token1 = extractReconcileToken(r.stderr);
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo, '--reconcile', token1], fx);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(JSON.parse(r.stdout).action, 'adopted');
    // Subsequent ordinary --bootstrap must succeed as unchanged without --reconcile (receipt persisted!).
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(JSON.parse(r.stdout).action, 'unchanged');

    // 2. Pre-existing hard link refused.
    const hlTarget = path.join(fx.root, 'outside-link');
    fs.linkSync(path.join(fx.destSkills, 'tortoise-decide/SKILL.md'), hlTarget);
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /hardlink_refused/);
    fs.unlinkSync(hlTarget);

    // 3. Rollback to absence + suppression survives repeat bootstrap until --consent.
    const fresh = path.join(fx.home, '.pi/agent/skills-absent-rb');
    r = runCli(['--bootstrap', fresh, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    r = runCli(['--rollback', fresh, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(fs.existsSync(fresh), false);
    r = runCli(['--bootstrap', fresh, '--repo', fx.repo], fx);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /revision_suppressed/);
    r = runCli(['--bootstrap', fresh, '--repo', fx.repo, '--consent'], fx);
    assert.equal(r.status, 0, r.stderr);
    assert.ok(fs.existsSync(fresh));

    // 4. Foreign symlink refused -> bound --reconcile replaces atomically.
    const linkDest = path.join(fx.home, '.pi/agent/skills-symlink');
    fs.symlinkSync(path.join(fx.root, 'nonexistent-foreign'), linkDest);
    r = runCli(['--bootstrap', linkDest, '--repo', fx.repo], fx);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /foreign_symlink/);
    assert.equal(fs.lstatSync(linkDest).isSymbolicLink(), true);
    const linkTok = extractReconcileToken(r.stderr);
    r = runCli(['--bootstrap', linkDest, '--repo', fx.repo, '--reconcile', linkTok], fx);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(fs.lstatSync(linkDest).isDirectory(), true);
  } finally {
    fx.cleanup();
  }
});

test('S3: --preflight-sync blocks incoming skills/ changes when T3 Antigravity symlink points into repo', () => {
  const fx = buildFixtureWorkspace();
  try {
    // Advance repo origin branch (simulate origin/main moving skills/tortoise-decide).
    const bare = path.join(fx.root, 'origin.git');
    execFileSync('git', ['init', '--bare', '-q', '-b', 'main', bare]);
    git(fx.repo, ['remote', 'add', 'origin', bare]);
    git(fx.repo, ['push', '-q', 'origin', 'main']);

    const pusher = path.join(fx.root, 'pusher');
    execFileSync('git', ['clone', '-q', bare, pusher]);
    git(pusher, ['config', 'user.email', 'test@example.invalid']);
    git(pusher, ['config', 'user.name', 'Test']);
    writeFile(path.join(pusher, 'skills/tortoise-decide/SKILL.md'), fx.contents.renderedV3);
    commitAll(pusher, 'incoming-skills-change');
    git(pusher, ['push', '-q', 'origin', 'main']);
    git(fx.repo, ['fetch', '-q', 'origin']);

    // Create a T3 Antigravity symlink pointing directly into fx.repo/skills/tortoise-decide.
    const t3Skills = path.join(fx.home, '.t3/userdata/providers/antigravity/prof1/config/skills');
    fs.mkdirSync(t3Skills, { recursive: true });
    fs.symlinkSync(path.join(fx.repo, 'skills/tortoise-decide'), path.join(t3Skills, 'tortoise-decide'));

    let r = runCli(['--preflight-sync', '--repo', fx.repo, '--dest', fx.destSkills, '--target-ref', 'origin/main'], fx);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /linked-skills-consumer/);
    assert.match(r.stderr, /t3-antigravity-skill/);

    // --status surfaces the T3 Antigravity link too.
    r = runCli(['--status', fx.destSkills, '--repo', fx.repo, '--json', '--cwd', fx.root], fx);
    assert.equal(r.status, 0, r.stderr);
    const st = JSON.parse(r.stdout);
    assert.equal(st.t3AntigravityLinks.length, 1);
    assert.equal(st.t3AntigravityLinks[0].skill, 'tortoise-decide');

    // Authorized owner opt-in passes preflight.
    r = runCli(['--preflight-sync', '--repo', fx.repo, '--dest', fx.destSkills, '--target-ref', 'origin/main'], {
      ...fx,
      env: { TORTOISE_SKILLS_ALLOW_LINKED_PULL: '1' },
    });
    assert.equal(r.status, 0, r.stderr);
  } finally {
    fx.cleanup();
  }
});

test('S2: rollback of reconciled (adopted) profile preserves personal extras and restores pre-adoption custom bytes', () => {
  const fx = buildFixtureWorkspace();
  try {
    // Pre-existing unreceipted directory with a custom tortoise-decide and a personal extra.
    writeFile(path.join(fx.destSkills, 'tortoise-decide/SKILL.md'), '---\nname: tortoise-decide\ndescription: pre-adopt\n---\n# custom pre-adopt\n');
    writeFile(path.join(fx.destSkills, 'my-personal/SKILL.md'), '---\nname: my-personal\ndescription: personal\n---\n# personal v1\n');

    // Repo also ships a brand-new managed skill so adoption adds a new file.
    writeFile(path.join(fx.repo, 'skills/extra-managed/SKILL.md'), '---\nname: extra-managed\ndescription: shipped\n---\n# shipped\n');

    let r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /unreceipted_destination/);
    const token = extractReconcileToken(r.stderr);

    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo, '--reconcile', token], fx);
    assert.equal(r.status, 0, r.stderr);
    assert.ok(fs.existsSync(path.join(fx.destSkills, 'extra-managed/SKILL.md')));

    // Edit personal extra after adoption.
    writeFile(path.join(fx.destSkills, 'my-personal/SKILL.md'), '---\nname: my-personal\ndescription: personal\n---\n# personal v2\n');

    // Rollback must NOT throw rollback_collision on my-personal/SKILL.md.
    r = runCli(['--rollback', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    assert.match(fs.readFileSync(path.join(fx.destSkills, 'tortoise-decide/SKILL.md'), 'utf8'), /# custom pre-adopt/);
    assert.equal(fs.existsSync(path.join(fx.destSkills, 'extra-managed/SKILL.md')), false);
    assert.match(fs.readFileSync(path.join(fx.destSkills, 'my-personal/SKILL.md'), 'utf8'), /# personal v2/);
  } finally {
    fx.cleanup();
  }
});

test('S2: SIGKILL at rollback-exchanged recovers cleanly for both single-file and directory rollback', () => {
  const fx = buildFixtureWorkspace();
  try {
    // 1. Single-file rollback SIGKILL recovery.
    let r = runCli(['--sync', fx.commits.c2, '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.equal(r.status, 0, r.stderr);
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    const v2Content = fs.readFileSync(path.join(fx.destSkills, 'tortoise-decide/SKILL.md'), 'utf8');

    r = runCli(['--sync', fx.commits.c3, '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.equal(r.status, 0, r.stderr);
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    const v3Content = fs.readFileSync(path.join(fx.destSkills, 'tortoise-decide/SKILL.md'), 'utf8');
    assert.notEqual(v2Content, v3Content);

    r = runCli(['--rollback', fx.destSkills, '--repo', fx.repo], {
      ...fx,
      env: { TORTOISE_SKILLS_FAULT_AT: 'rollback-exchanged:kill' },
    });
    assert.equal(r.signal, 'SIGKILL', `expected SIGKILL, got status=${r.status} stderr=${r.stderr}`);

    // Next read/verify/rollback recovers offline back to v3 without corrupt_backup or profile_conflict.
    r = runCli(['--rollback', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    const parsedSingle = JSON.parse(r.stdout);
    assert.equal(parsedSingle.recovery.recovered, true);
    assert.equal(fs.readFileSync(path.join(fx.destSkills, 'tortoise-decide/SKILL.md'), 'utf8'), v2Content);

    // 2. Directory rollback SIGKILL recovery (multi-file upgrade).
    const fx2 = buildFixtureWorkspace();
    try {
      let r2 = runCli(['--sync', fx2.commits.c2, '--repo', fx2.repo, '--upstream-repo', fx2.upstream], fx2);
      assert.equal(r2.status, 0, r2.stderr);
      r2 = runCli(['--bootstrap', fx2.destSkills, '--repo', fx2.repo], fx2);
      assert.equal(r2.status, 0, r2.stderr);
      writeFile(path.join(fx2.destSkills, 'personal/SKILL.md'), '---\nname: personal\ndescription: p\n---\n# keep\n');

      // Multi-file change in repo: update tortoise-decide AND add shipped-two.
      r2 = runCli(['--sync', fx2.commits.c3, '--repo', fx2.repo, '--upstream-repo', fx2.upstream], fx2);
      assert.equal(r2.status, 0, r2.stderr);
      writeFile(path.join(fx2.repo, 'skills/shipped-two/SKILL.md'), '---\nname: shipped-two\ndescription: s2\n---\n# s2\n');
      r2 = runCli(['--bootstrap', fx2.destSkills, '--repo', fx2.repo], fx2);
      assert.equal(r2.status, 0, r2.stderr);
      assert.ok(fs.existsSync(path.join(fx2.destSkills, 'shipped-two/SKILL.md')));

      r2 = runCli(['--rollback', fx2.destSkills, '--repo', fx2.repo], {
        ...fx2,
        env: { TORTOISE_SKILLS_FAULT_AT: 'rollback-exchanged:kill' },
      });
      assert.equal(r2.signal, 'SIGKILL', `expected SIGKILL, got status=${r2.status} stderr=${r2.stderr}`);

      // Retry rollback recovers cleanly and then completes rollback to v2 (removing shipped-two, keeping personal).
      r2 = runCli(['--rollback', fx2.destSkills, '--repo', fx2.repo], fx2);
      assert.equal(r2.status, 0, r2.stderr);
      const parsedDir = JSON.parse(r2.stdout);
      assert.equal(parsedDir.recovery.recovered, true);
      assert.equal(fs.existsSync(path.join(fx2.destSkills, 'shipped-two/SKILL.md')), false);
      assert.ok(fs.existsSync(path.join(fx2.destSkills, 'personal/SKILL.md')));
    } finally {
      fx2.cleanup();
    }

    // 3. priorAbsent rollback-to-absent SIGKILL recovery (must recover then suppress, never silently reinstall).
    const fx3 = buildFixtureWorkspace();
    try {
      const fresh3 = path.join(fx3.home, '.pi/agent/skills-fresh3');
      let r3 = runCli(['--bootstrap', fresh3, '--repo', fx3.repo], fx3);
      assert.equal(r3.status, 0, r3.stderr);
      r3 = runCli(['--rollback', fresh3, '--repo', fx3.repo], {
        ...fx3,
        env: { TORTOISE_SKILLS_FAULT_AT: 'rollback-exchanged:kill' },
      });
      assert.equal(r3.signal, 'SIGKILL', `expected SIGKILL, got status=${r3.status} stderr=${r3.stderr}`);
      assert.equal(fs.existsSync(fresh3), false);

      // Retry rollback recovers from displaced/, then completes rollback-to-absent and writes suppression.
      r3 = runCli(['--rollback', fresh3, '--repo', fx3.repo], fx3);
      assert.equal(r3.status, 0, r3.stderr);
      const parsedAbsent = JSON.parse(r3.stdout);
      assert.equal(parsedAbsent.recovery.recovered, true);
      assert.equal(parsedAbsent.recovery.action, 'restored-from-displaced');
      assert.equal(parsedAbsent.action, 'rolled-back-to-absent');
      assert.equal(fs.existsSync(fresh3), false);

      // Next ordinary bootstrap MUST refuse with revision_suppressed (never silently reinstall).
      r3 = runCli(['--bootstrap', fresh3, '--repo', fx3.repo], fx3);
      assert.notEqual(r3.status, 0);
      assert.match(r3.stderr, /revision_suppressed/);
    } finally {
      fx3.cleanup();
    }

    // 4. priorIsSymlink rollback SIGKILL recovery (must recover the managed tree, then suppress
    //    and restore the prior symlink; the pre-rollback tree is preserved in displaced/).
    const fx4 = buildFixtureWorkspace();
    try {
      const linkDest = path.join(fx4.home, '.pi/agent/skills-symlink-rb');
      const priorTarget = path.join(fx4.root, 'prior-foreign-target');
      fs.mkdirSync(path.dirname(linkDest), { recursive: true });
      fs.symlinkSync(priorTarget, linkDest);
      let r4 = runCli(['--bootstrap', linkDest, '--repo', fx4.repo], fx4);
      assert.notEqual(r4.status, 0);
      assert.match(r4.stderr, /foreign_symlink/);
      const tok4 = extractReconcileToken(r4.stderr);
      r4 = runCli(['--bootstrap', linkDest, '--repo', fx4.repo, '--reconcile', tok4], fx4);
      assert.equal(r4.status, 0, r4.stderr);
      assert.equal(fs.lstatSync(linkDest).isDirectory(), true);

      r4 = runCli(['--rollback', linkDest, '--repo', fx4.repo], {
        ...fx4,
        env: { TORTOISE_SKILLS_FAULT_AT: 'rollback-exchanged:kill' },
      });
      assert.equal(r4.signal, 'SIGKILL', `expected SIGKILL, got status=${r4.status} stderr=${r4.stderr}`);

      r4 = runCli(['--rollback', linkDest, '--repo', fx4.repo], fx4);
      assert.equal(r4.status, 0, r4.stderr);
      const parsedLink = JSON.parse(r4.stdout);
      assert.equal(parsedLink.recovery.recovered, true);
      assert.equal(parsedLink.recovery.action, 'restored-managed-tree');
      assert.equal(parsedLink.action, 'rolled-back-symlink');
      assert.equal(fs.lstatSync(linkDest).isSymbolicLink(), true);
      assert.equal(fs.readlinkSync(linkDest), priorTarget);
      assert.ok(displacedContains(profileStatePath(linkDest), 'body-v1'));
    } finally {
      fx4.cleanup();
    }
  } finally {
    fx.cleanup();
  }
});

test('S2: rollback after single-file repair of user-deleted managed file removes repaired file cleanly', () => {
  const fx = buildFixtureWorkspace();
  try {
    writeFile(path.join(fx.repo, 'skills/extra-skill/SKILL.md'), '---\nname: extra-skill\ndescription: e\n---\n# e\n');
    let r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    assert.ok(fs.existsSync(path.join(fx.destSkills, 'extra-skill/SKILL.md')));

    // User deletes extra-skill/SKILL.md; bootstrap repairs it via single-file publish-excl.
    fs.unlinkSync(path.join(fx.destSkills, 'extra-skill/SKILL.md'));
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    assert.ok(fs.existsSync(path.join(fx.destSkills, 'extra-skill/SKILL.md')));

    // Rollback must succeed (no corrupt_backup) and remove the repaired file.
    r = runCli(['--rollback', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(fs.existsSync(path.join(fx.destSkills, 'extra-skill/SKILL.md')), false);
  } finally {
    fx.cleanup();
  }
});

test('S1: SIGKILL after absent-source publish-excl recovers to absence instead of stranding a half-sync', () => {
  const fx = buildFixtureWorkspace();
  try {
    // An absent managed source file forces the exclusive-publish branch.
    fs.unlinkSync(path.join(fx.repo, 'skills/tortoise-decide/SKILL.md'));
    let r = runCli(['--sync', fx.commits.c3, '--repo', fx.repo, '--upstream-repo', fx.upstream], {
      ...fx,
      env: { TORTOISE_SKILLS_FAULT_AT: 'after-md-exchange:kill' },
    });
    assert.equal(r.signal, 'SIGKILL', `expected SIGKILL, got status=${r.status} signal=${r.signal} stderr=${r.stderr}`);

    // Recovery (rollback-source recovers before its receipt check) must restore absence and
    // leave the old pin in place, not delete the journal while the new bytes stay live.
    r = runCli(['--rollback-source', '--repo', fx.repo], fx);
    assert.notEqual(r.status, 0);
    assert.equal(fs.existsSync(path.join(fx.repo, 'skills/tortoise-decide/SKILL.md')), false);
    assert.equal(JSON.parse(fs.readFileSync(path.join(fx.repo, 'scripts/tortoise-skills.json'), 'utf8')).commit, fx.commits.c1);
    assert.equal(fs.existsSync(path.join(fx.repo, '.tortoise-skills-state/journal.json')), false);

    r = runCli(['--sync', fx.commits.c3, '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.equal(r.status, 0, r.stderr);
    r = runCli(['--check', '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
  } finally {
    fx.cleanup();
  }
});

test('S1: SIGKILL between source receipt write and commit journal completes the commit', () => {
  const fx = buildFixtureWorkspace();
  try {
    let r = runCli(['--sync', fx.commits.c3, '--repo', fx.repo, '--upstream-repo', fx.upstream], {
      ...fx,
      env: { TORTOISE_SKILLS_FAULT_AT: 'receipt-written:kill' },
    });
    assert.equal(r.signal, 'SIGKILL', `expected SIGKILL, got status=${r.status} signal=${r.signal} stderr=${r.stderr}`);

    // The receipt already describes c3; recovery must keep the tree at c3 so rollback-source
    // still sees the c3 bytes and restores c1 cleanly (a rollback over the new receipt would refuse source_edited).
    r = runCli(['--rollback-source', '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(JSON.parse(fs.readFileSync(path.join(fx.repo, 'scripts/tortoise-skills.json'), 'utf8')).commit, fx.commits.c1);
    assert.equal(fs.readFileSync(path.join(fx.repo, 'skills/tortoise-decide/SKILL.md'), 'utf8'), fx.contents.renderedV1);
    r = runCli(['--check', '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
  } finally {
    fx.cleanup();
  }
});

test('S2: SIGKILL between profile receipt write and commit journal completes the commit', () => {
  const fx = buildFixtureWorkspace();
  try {
    let r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    r = runCli(['--sync', fx.commits.c3, '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.equal(r.status, 0, r.stderr);
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], {
      ...fx,
      env: { TORTOISE_SKILLS_FAULT_AT: 'receipt-written:kill' },
    });
    assert.equal(r.signal, 'SIGKILL', `expected SIGKILL, got status=${r.status} signal=${r.signal} stderr=${r.stderr}`);

    // Live tree and receipt both describe v3; recovery must finish the commit rather than
    // roll back to v1 and then refuse local_edits against the v3 receipt.
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(fs.readFileSync(path.join(fx.destSkills, 'tortoise-decide/SKILL.md'), 'utf8'), fx.contents.renderedV3);
    r = runCli(['--verify', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
  } finally {
    fx.cleanup();
  }
});

test('S2: directory-level upgrade preserves user-created empty directories', () => {
  const fx = buildFixtureWorkspace();
  try {
    writeFile(path.join(fx.repo, 'skills/extra-skill/SKILL.md'), '---\nname: extra-skill\ndescription: e\n---\n# e\n');
    let r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    const userDir = path.join(fx.destSkills, 'tortoise-decide', 'user-empty');
    fs.mkdirSync(userDir);

    // Retire extra-skill and change tortoise-decide together to force a directory-level upgrade.
    fs.rmSync(path.join(fx.repo, 'skills/extra-skill'), { recursive: true, force: true });
    const pinPath = path.join(fx.repo, 'scripts/tortoise-skills.json');
    const pin = JSON.parse(fs.readFileSync(pinPath, 'utf8'));
    pin.retired = ['extra-skill/SKILL.md'];
    writeFile(pinPath, JSON.stringify(pin, null, 2) + '\n');
    r = runCli(['--sync', fx.commits.c3, '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.equal(r.status, 0, r.stderr);
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(fs.existsSync(userDir), true);
    assert.equal(fs.existsSync(path.join(fx.destSkills, 'extra-skill/SKILL.md')), false);
    assert.equal(fs.readFileSync(path.join(fx.destSkills, 'tortoise-decide/SKILL.md'), 'utf8'), fx.contents.renderedV3);
  } finally {
    fx.cleanup();
  }
});

test('S1: renders and syncs all 3 managed skills with Pi fleet notes, banners, and permission refusal', () => {
  const fx = buildFixtureWorkspace();
  try {
    const upHowToHosted = [
      '---',
      'name: how-to-use-tortoise',
      'description: How-to fixture.',
      'domain: capability',
      'type: Workflow',
      'status: live',
      'allowed-tools: read write edit bash grep find',
      '---',
      '',
      '# How to Use Tortoise',
      '',
      '### Hosted (cloud)',
      '',
      'Connect with `TORTOISE_API_KEY`.',
      '',
    ].join('\n');
    const upFFHosted = [
      '---',
      'name: tortoise-file-finding',
      'description: File finding fixture.',
      'domain: capability',
      'type: capability',
      'status: live',
      'allowed-tools: mcp__tortoise__tortoise_create_entity, mcp__tortoise__tortoise_register_source, mcp__tortoise__tortoise_link_entities, mcp__tortoise__tortoise_search_knowledge, mcp__tortoise__tortoise_graph_overview',
      '---',
      '',
      '# tortoise:file-finding',
      '',
      '## Which Tortoise are you on?',
      '',
      '- **Hosted (cloud):** connect with `TORTOISE_API_KEY`.',
      '',
    ].join('\n');

    const renderedHowTo = renderManagedSkill('how-to-use-tortoise', upHowToHosted);
    assert.equal(renderManagedSkill('how-to-use-tortoise', renderedHowTo), renderedHowTo, 'how-to render must be idempotent');
    assert.match(renderedHowTo, /^subjects\.team:\s+organisation-design-team$/m, 'how-to-use-tortoise missing subjects.team');
    assert.match(renderedHowTo, /MUST be read in full/, 'how-to-use-tortoise missing gate banner');
    assert.match(renderedHowTo, /Continue following the workflow/, 'how-to-use-tortoise missing continuity banner');
    assert.match(renderedHowTo, /TORTOISE_MCP_API_KEY/, 'how-to-use-tortoise missing TORTOISE_MCP_API_KEY note');
    assert.match(renderedHowTo, /mcp_load tortoise/, 'how-to-use-tortoise missing mcp_load tortoise note');
    assert.match(renderedHowTo, /tortoise-graph\.sh/);

    // Transition fixture pin to all-managed and sync.
    const pinPath = path.join(fx.repo, 'scripts/tortoise-skills.json');
    const pin = JSON.parse(fs.readFileSync(pinPath, 'utf8'));
    pin.skills['how-to-use-tortoise'] = {
      mode: 'managed',
      upstreamPath: 'skills/how-to-use-tortoise/SKILL.md',
      localPath: 'skills/how-to-use-tortoise/SKILL.md',
      upstreamSha256: sha256(fx.contents.upHowTo),
      renderedSha256: sha256(fx.contents.localHowTo),
      previousRenderedSha256: sha256(fx.contents.localHowTo),
      allowedTools: 'read write edit bash grep find',
    };
    writeFile(pinPath, JSON.stringify(pin, null, 2) + '\n');
    writeFile(path.join(fx.upstream, 'skills/how-to-use-tortoise/SKILL.md'), upHowToHosted);
    const cManaged = commitAll(fx.upstream, 'all-managed-v2');

    let r = runCli(['--sync', cManaged, '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(fs.readFileSync(path.join(fx.repo, 'skills/how-to-use-tortoise/SKILL.md'), 'utf8'), renderedHowTo);
    r = runCli(['--check', '--repo', fx.repo, '--check-upstream'], fx);
    assert.equal(r.status, 0, r.stderr);

    // Permission expansion on how-to-use-tortoise refused.
    writeFile(path.join(fx.upstream, 'skills/how-to-use-tortoise/SKILL.md'), upHowToHosted.replace('grep find', 'grep find web'));
    const cHowToPerm = commitAll(fx.upstream, 'howto-perm-expand');
    r = runCli(['--sync', cHowToPerm, '--repo', fx.repo, '--upstream-repo', fx.upstream], fx);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /permission_changed/);
  } finally {
    fx.cleanup();
  }
});

test('S2: retiring tortoise-file-finding removes unmodified live copy and refuses edited copy', () => {
  const fx = buildFixtureWorkspace();
  try {
    const ffContent = makeFileFindingSkill('pre-retire');
    writeFile(path.join(fx.repo, 'skills/tortoise-file-finding/SKILL.md'), ffContent);
    const pinPath = path.join(fx.repo, 'scripts/tortoise-skills.json');
    const pinBefore = JSON.parse(fs.readFileSync(pinPath, 'utf8'));
    pinBefore.retired = [];
    writeFile(pinPath, JSON.stringify(pinBefore, null, 2) + '\n');

    let r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    const liveFF = path.join(fx.destSkills, 'tortoise-file-finding/SKILL.md');
    assert.equal(fs.readFileSync(liveFF, 'utf8'), ffContent);

    // Now retire tortoise-file-finding/SKILL.md.
    fs.rmSync(path.join(fx.repo, 'skills/tortoise-file-finding'), { recursive: true, force: true });
    pinBefore.retired = ['tortoise-file-finding/SKILL.md'];
    writeFile(pinPath, JSON.stringify(pinBefore, null, 2) + '\n');

    // Edited live copy must refuse removal.
    writeFile(liveFF, ffContent + '\n<!-- local edit -->\n');
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /edited_retired_file/);

    // Unmodified live copy must be removed cleanly.
    writeFile(liveFF, ffContent);
    r = runCli(['--bootstrap', fx.destSkills, '--repo', fx.repo], fx);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(fs.existsSync(liveFF), false);
  } finally {
    fx.cleanup();
  }
});
