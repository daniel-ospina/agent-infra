/**
 * test-tortoise-skills-loader.mjs — S4 Pi resource loader verification (#4672).
 *
 * Compares `scripts/sync-tortoise-skills.mjs --status` against an independent
 * `DefaultResourceLoader` (from the installed `@earendil-works/pi-coding-agent`)
 * on reload and in a fresh Node subprocess.
 *
 * Honors PI_REQUIRE_REAL_LOADER=1 to fail closed when a real Pi build is required.
 */

import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(HERE, '..', '..');
const CLI = path.join(REPO_ROOT, 'scripts', 'sync-tortoise-skills.mjs');
const REQUIRE_REAL = process.env.PI_REQUIRE_REAL_LOADER === '1';

function sha256(text) {
  return createHash('sha256').update(text).digest('hex');
}

function writeFile(p, content) {
  fs.mkdirSync(path.dirname(p), { recursive: true });
  fs.writeFileSync(p, content);
}

function makeSkill(version, body) {
  return [
    '---',
    'name: tortoise-decide',
    'description: Decision workflow test skill.',
    'domain: capability',
    'subjects.team: organisation-design-team',
    'type: Workflow',
    'status: live',
    `updated: ${version}`,
    'allowed-tools: read write bash grep',
    '---',
    '> ⛔ **This skill MUST be read in full — not skimmed.**',
    '',
    `# tortoise-decide (${version})`,
    body,
    '',
    '---',
    '> Continue following the workflow as mandated by this skill. Do not skip steps.',
    '',
  ].join('\n');
}

function findRealPiPackage() {
  const envDir = process.env.PI_PACKAGE_DIR;
  if (envDir && fs.existsSync(path.join(envDir, 'package.json'))) return path.resolve(envDir);
  try {
    const bin = execFileSync('/bin/sh', ['-c', 'command -v pi'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim();
    if (!bin) return null;
    let cur = path.dirname(fs.realpathSync(bin));
    while (cur !== path.dirname(cur)) {
      const pj = path.join(cur, 'package.json');
      if (fs.existsSync(pj)) {
        const pkg = JSON.parse(fs.readFileSync(pj, 'utf8'));
        const mainPath = path.join(cur, pkg.main || 'dist/index.js');
        if (fs.existsSync(mainPath)) return { dir: cur, mainPath, version: pkg.version || 'unknown' };
      }
      cur = path.dirname(cur);
    }
  } catch {
    return null;
  }
  return null;
}

function runStatus(destSkills, { home, cwd, agentDir, piPackage, trust, extraEnv = {} }) {
  const args = [CLI, '--status', destSkills, '--repo', REPO_ROOT, '--cwd', cwd, '--agent-dir', agentDir, '--json'];
  if (piPackage) args.push('--pi-package', piPackage);
  args.push(trust ? '--trust' : '--untrusted');
  const r = spawnSync(process.execPath, args, {
    encoding: 'utf8',
    env: {
      PATH: process.env.PATH,
      HOME: home,
      TMPDIR: os.tmpdir(),
      T3_USERDATA_DIR: path.join(home, '.t3/userdata'),
      ...extraEnv,
    },
  });
  assert.equal(r.status, 0, `--status failed: ${r.stderr}`);
  return JSON.parse(r.stdout);
}

async function independentLoad(piPkg, { agentDir, cwd, trust, additionalSkillPaths = [] }) {
  const mod = await import(pathToFileURL(piPkg.mainPath).href);
  const loader = new mod.DefaultResourceLoader({
    cwd,
    agentDir,
    settingsManager: mod.SettingsManager.inMemory({}),
    additionalSkillPaths,
    noExtensions: true,
    noPromptTemplates: true,
    noThemes: true,
    noContextFiles: true,
  });
  await loader.reload({ resolveProjectTrust: async () => trust });
  const { skills, diagnostics } = loader.getSkills();
  const hit = skills.find((s) => s.name === 'tortoise-decide');
  if (!hit) return { selection: 'missing', diagnostics };
  const canon = fs.realpathSync(hit.filePath);
  return {
    selection: 'selected',
    canonicalPath: canon,
    sha256: sha256(fs.readFileSync(canon, 'utf8')),
    diagnostics,
  };
}

function freshProcessLoad(piPkg, opts) {
  const script = `
    import fs from 'node:fs';
    import crypto from 'node:crypto';
    import { pathToFileURL } from 'node:url';
    const mod = await import(pathToFileURL(process.argv[1]).href);
    const o = JSON.parse(process.argv[2]);
    const loader = new mod.DefaultResourceLoader({
      cwd: o.cwd,
      agentDir: o.agentDir,
      settingsManager: mod.SettingsManager.inMemory({}),
      additionalSkillPaths: o.additionalSkillPaths || [],
      noExtensions: true, noPromptTemplates: true, noThemes: true, noContextFiles: true,
    });
    await loader.reload({ resolveProjectTrust: async () => Boolean(o.trust) });
    const hit = loader.getSkills().skills.find((s) => s.name === 'tortoise-decide');
    if (!hit) console.log(JSON.stringify({ selection: 'missing' }));
    else {
      const c = fs.realpathSync(hit.filePath);
      console.log(JSON.stringify({ selection: 'selected', canonicalPath: c, sha256: crypto.createHash('sha256').update(fs.readFileSync(c)).digest('hex') }));
    }
  `;
  const r = spawnSync(process.execPath, ['--input-type=module', '-e', script, piPkg.mainPath, JSON.stringify(opts)], {
    encoding: 'utf8',
    env: { PATH: process.env.PATH, HOME: opts.home, TMPDIR: os.tmpdir() },
  });
  assert.equal(r.status, 0, `fresh loader failed: ${r.stderr}`);
  return JSON.parse(r.stdout.trim());
}

test('S4: missing loader reports unknown and missing skill reports missing', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'pi-loader-unknown-'));
  try {
    const home = path.join(root, 'home');
    const agentDir = path.join(home, '.pi/agent');
    const destSkills = path.join(agentDir, 'skills');
    const cwd = path.join(root, 'proj');
    fs.mkdirSync(destSkills, { recursive: true });
    fs.mkdirSync(cwd, { recursive: true });

    // Force missing loader by stripping PATH to a dir with no pi binary.
    const emptyBin = path.join(root, 'empty-bin');
    fs.mkdirSync(emptyBin, { recursive: true });
    const resUnknown = runStatus(destSkills, {
      home,
      cwd,
      agentDir,
      trust: false,
      extraEnv: { PATH: emptyBin, PI_PACKAGE_DIR: '' },
    });
    assert.equal(resUnknown.loader.selection, 'unknown');
    assert.match(resUnknown.observation, /running session unobserved/);

    const piPkg = findRealPiPackage();
    if (!piPkg) {
      assert.ok(!REQUIRE_REAL, 'PI_REQUIRE_REAL_LOADER=1 set but no real Pi package found');
      return;
    }
    const resMissing = runStatus(destSkills, { home, cwd, agentDir, piPackage: piPkg.dir, trust: false });
    assert.equal(resMissing.loader.selection, 'missing');
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('S4: real Pi DefaultResourceLoader agrees with --status across competitors, aliases, swapped roots, trust, and aliased HOME', async (t) => {
  const piPkg = findRealPiPackage();
  if (!piPkg) {
    if (REQUIRE_REAL) assert.fail('PI_REQUIRE_REAL_LOADER=1 set but no real Pi package found');
    t.skip('real Pi package not installed on this host');
    return;
  }

  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'pi-loader-parity-'));
  try {
    const managedText = makeSkill('2026-12-22', 'MANAGED-NEW');
    const olderText = makeSkill('2026-08-23', 'COMPETITOR-OLD');

    const checkParity = async (label, { home, agentDir, cwd, trust, destSkills, expectManaged, expectCompareAction, additionalSkillPaths = [] }) => {
      const diag = runStatus(destSkills, { home, cwd, agentDir, piPackage: piPkg.dir, trust });
      const ind = await independentLoad(piPkg, { agentDir, cwd, trust, additionalSkillPaths });
      const fresh = freshProcessLoad(piPkg, { home, agentDir, cwd, trust, additionalSkillPaths });
      assert.equal(diag.loader.selection, ind.selection, `${label}: --status vs independent reload`);
      assert.equal(diag.loader.selection, fresh.selection, `${label}: --status vs fresh process`);
      if (ind.selection === 'selected') {
        assert.equal(diag.loader.selectedCanonicalPath, ind.canonicalPath, `${label}: canonical path mismatch`);
        assert.equal(diag.loader.selectedSha256, ind.sha256, `${label}: sha256 mismatch`);
        assert.equal(fresh.canonicalPath, ind.canonicalPath, `${label}: fresh canonical path mismatch`);
        assert.equal(fresh.sha256, ind.sha256, `${label}: fresh sha256 mismatch`);
      }
      if (expectManaged !== undefined) {
        assert.equal(diag.loader.isManagedWinner, expectManaged, `${label}: isManagedWinner mismatch`);
      }
      if (expectCompareAction !== undefined) {
        assert.equal(Boolean(diag.loader.comparisonAction), expectCompareAction, `${label}: comparisonAction mismatch`);
      }
    };

    // 1. Clean managed profile.
    const realHome = path.join(root, 'home');
    const agentDir = path.join(realHome, '.pi/agent');
    const destSkills = path.join(agentDir, 'skills');
    const proj = path.join(root, 'proj');
    fs.mkdirSync(proj, { recursive: true });
    writeFile(path.join(destSkills, 'tortoise-decide/SKILL.md'), managedText);
    await checkParity('managed-only', { home: realHome, agentDir, cwd: proj, trust: true, destSkills, expectManaged: true, expectCompareAction: false });

    // 2. Trusted vs untrusted project .agents/skills competitor (preserved intact).
    const projAgentsSkill = path.join(proj, '.agents/skills/tortoise-decide/SKILL.md');
    writeFile(projAgentsSkill, olderText);
    await checkParity('proj-agents-trusted', { home: realHome, agentDir, cwd: proj, trust: true, destSkills, expectManaged: false, expectCompareAction: true });
    await checkParity('proj-agents-untrusted', { home: realHome, agentDir, cwd: proj, trust: false, destSkills, expectManaged: true, expectCompareAction: false });
    assert.equal(fs.readFileSync(projAgentsSkill, 'utf8'), olderText);
    fs.rmSync(path.join(proj, '.agents'), { recursive: true, force: true });

    // 3. Trusted vs untrusted project .pi/skills competitor.
    const projPiSkill = path.join(proj, '.pi/skills/tortoise-decide/SKILL.md');
    writeFile(projPiSkill, olderText);
    await checkParity('proj-pi-trusted', { home: realHome, agentDir, cwd: proj, trust: true, destSkills, expectManaged: false, expectCompareAction: true });
    await checkParity('proj-pi-untrusted', { home: realHome, agentDir, cwd: proj, trust: false, destSkills, expectManaged: true, expectCompareAction: false });

    // 4. Both project roots present with swapped versions (managed bytes in project .pi vs older in .agents).
    writeFile(projAgentsSkill, olderText);
    await checkParity('both-roots-old-pi-vs-old-agents', { home: realHome, agentDir, cwd: proj, trust: true, destSkills, expectManaged: false, expectCompareAction: true });
    writeFile(projPiSkill, managedText); // Same bytes, separate copy -> still requires comparison action!
    await checkParity('same-byte-independent-copy', { home: realHome, agentDir, cwd: proj, trust: true, destSkills, expectManaged: false, expectCompareAction: true });
    fs.rmSync(path.join(proj, '.pi'), { recursive: true, force: true });
    fs.rmSync(path.join(proj, '.agents'), { recursive: true, force: true });

    // 5. Symlink alias to managed target -> isManagedWinner=true, no comparison action.
    fs.mkdirSync(path.join(proj, '.pi/skills'), { recursive: true });
    fs.symlinkSync(path.join(destSkills, 'tortoise-decide'), path.join(proj, '.pi/skills/tortoise-decide'));
    await checkParity('alias-to-managed', { home: realHome, agentDir, cwd: proj, trust: true, destSkills, expectManaged: true, expectCompareAction: false });
    fs.rmSync(path.join(proj, '.pi'), { recursive: true, force: true });

    // 6. Personal .agents/skills with aliased HOME inside non-Git trusted folder (#7729809841).
    const aliasedHome = path.join(root, 'home-alias');
    fs.symlinkSync(realHome, aliasedHome);
    const personalAgentsSkill = path.join(realHome, '.agents/skills/tortoise-decide/SKILL.md');
    writeFile(personalAgentsSkill, olderText);
    await checkParity('personal-agents-aliased-home', { home: aliasedHome, agentDir, cwd: proj, trust: true, destSkills });
    assert.equal(fs.readFileSync(personalAgentsSkill, 'utf8'), olderText);
    fs.rmSync(path.join(realHome, '.agents'), { recursive: true, force: true });

    // 7. Configured additional skill path in project .pi/settings.json.
    const cfgSkills = path.join(root, 'configured-skills');
    writeFile(path.join(cfgSkills, 'tortoise-decide/SKILL.md'), olderText);
    writeFile(path.join(proj, '.pi/settings.json'), JSON.stringify({ skills: [cfgSkills] }));
    const diagCfg = runStatus(destSkills, { home: realHome, agentDir, cwd: proj, piPackage: piPkg.dir, trust: true });
    const indCfg = await independentLoad(piPkg, { agentDir, cwd: proj, trust: true, additionalSkillPaths: [cfgSkills] });
    assert.equal(diagCfg.loader.selectedCanonicalPath, indCfg.canonicalPath);
    assert.equal(diagCfg.loader.selectedSha256, indCfg.sha256);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});
