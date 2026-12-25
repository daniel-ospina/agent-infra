#!/usr/bin/env node
/**
 * sync-tortoise-skills.mjs — atomic, edit-preserving managed delivery for Tortoise skills (#4672).
 *
 * Subcommands:
 *   --check [--repo <dir>] [--check-upstream] [--upstream-repo <url-or-path>]
 *   --sync <40-hex-commit> [--upstream-repo <url-or-path>] [--ack-held <skill>=<sha256> ...] [--repo <dir>]
 *   --rollback-source [--repo <dir>]
 *   --bootstrap <DEST/skills> [--installer <name>] [--reconcile <token>] [--consent] [--repo <dir>]
 *   --rollback <DEST/skills> [--repo <dir>]
 *   --verify <DEST/skills> [--repo <dir>]
 *   --preflight-sync --repo <dir> --dest <DEST/skills> [--target-ref <ref>]
 *   --record-status --dest <DEST/skills> [--phase <p>] [--status-value <s>] [--attempt-id <id>]
 *                   [--previous-head <sha>] [--intended-head <sha>] [--actual-head <sha>]
 *                   [--moved <true|false|unknown>] [--skill-outcome <v>] [--receipt-revision <v>]
 *                   [--scripts-phase <v>] [--cause <msg>] [--next-action <msg>] [--clear]
 *   --read-status --dest <DEST/skills> [--json]
 *   --status <DEST/skills> [--cwd <dir>] [--agent-dir <dir>] [--pi-package <dir>]
 *            [--trust | --untrusted] [--repo <dir>] [--json]
 *
 * Zero dependencies beyond Node built-ins, scripts/frontmatter-validate.mjs,
 * scripts/sync-tortoise-skills-fs.py, and git.
 */

import { createHash, randomBytes } from 'node:crypto';
import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL, fileURLToPath } from 'node:url';
import { validateFrontmatter } from './frontmatter-validate.mjs';

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const DEFAULT_REPO_ROOT = path.resolve(SCRIPT_DIR, '..');
const FS_ADAPTER = path.join(SCRIPT_DIR, 'sync-tortoise-skills-fs.py');

export const MIT_LICENSE_SHA256 = '4cdfda7c00fe80c5a885258300419ccc1a13b60e1783442ba955eba599b23e62';
export const DEFAULT_UPSTREAM_REPO = 'https://github.com/daniel-ospina/tortoise-skills-and-integrations.git';
export const PIN_REL = 'scripts/tortoise-skills.json';
export const SOURCE_STATE_REL = '.tortoise-skills-state';
const COMMIT_SHA_RE = /^[0-9a-f]{40}$/;
const SHA256_RE = /^[0-9a-f]{64}$/;
const SPACE_SAFETY_MARGIN = 65536;
const MANAGED_SKILL_NAMES = ['tortoise-decide', 'how-to-use-tortoise', 'tortoise-file-finding'];
const REQUIRED_GATE_MARKER = 'MUST be read in full';
const REQUIRED_CONTINUITY_MARKER = 'Continue following the workflow';

const DEFAULT_PIN_BASELINE = {
  schemaVersion: 1,
  upstreamRepo: DEFAULT_UPSTREAM_REPO,
  license: {
    path: 'LICENSE',
    sha256: MIT_LICENSE_SHA256,
  },
  skills: {
    'tortoise-decide': {
      mode: 'managed',
      upstreamPath: 'skills/tortoise-decide/SKILL.md',
      localPath: 'skills/tortoise-decide/SKILL.md',
      previousRenderedSha256: 'a64c107e14956939c624679166f8d7f9ab470fae743e455ade83d8c4407abca3',
      allowedTools: 'read write bash grep',
    },
    'how-to-use-tortoise': {
      mode: 'managed',
      upstreamPath: 'skills/how-to-use-tortoise/SKILL.md',
      localPath: 'skills/how-to-use-tortoise/SKILL.md',
      previousRenderedSha256: '2effbc78373e56feb60391f34a77d62665c0479cfa761965c49f32f49fad1da1',
      allowedTools: 'read write edit bash grep find',
    },
    'tortoise-file-finding': {
      mode: 'managed',
      upstreamPath: 'skills/tortoise-file-finding/SKILL.md',
      localPath: 'skills/tortoise-file-finding/SKILL.md',
      previousRenderedSha256: 'a7f52aa7930330b273ad037a4b68a9a5d3645f06e599373c53667006d6df1084',
      allowedTools: 'mcp__tortoise__tortoise_create_entity, mcp__tortoise__tortoise_register_source, mcp__tortoise__tortoise_link_entities, mcp__tortoise__tortoise_search_knowledge, mcp__tortoise__tortoise_graph_overview',
    },
  },
  retired: [],
};

// ── Errors & small helpers ──────────────────────────────────────────────────

class SyncError extends Error {
  constructor(code, message, exitCode = 1, details = null) {
    super(message);
    this.name = 'SyncError';
    this.code = code;
    this.exitCode = exitCode;
    this.details = details;
  }
}

function sha256Hex(input) {
  return createHash('sha256').update(input).digest('hex');
}

function fileSha256(filePath) {
  return sha256Hex(fs.readFileSync(filePath));
}

function stableJson(value) {
  if (Array.isArray(value)) return '[' + value.map(stableJson).join(',') + ']';
  if (value && typeof value === 'object') {
    const keys = Object.keys(value).sort();
    return '{' + keys.map((k) => JSON.stringify(k) + ':' + stableJson(value[k])).join(',') + '}';
  }
  return JSON.stringify(value);
}

function shellQuote(value) {
  return `'${String(value).replace(/'/g, `'\\''`)}'`;
}

function makeTxId(prefix) {
  return `${prefix}-${Date.now()}-${randomBytes(4).toString('hex')}`;
}

function nowIso() {
  return new Date().toISOString();
}

function lstatSafe(target) {
  try {
    return fs.lstatSync(target);
  } catch (err) {
    if (err.code === 'ENOENT' || err.code === 'ENOTDIR') return null;
    throw err;
  }
}

function realpathSafe(target) {
  try {
    return fs.realpathSync(target);
  } catch {
    return null;
  }
}

function readJsonIfExists(filePath) {
  if (!fs.existsSync(filePath)) return null;
  return JSON.parse(fs.readFileSync(filePath, 'utf8'));
}

function writeFileFsync(filePath, content, mode = 0o644) {
  fs.mkdirSync(path.dirname(filePath), { recursive: true });
  const fd = fs.openSync(filePath, 'w', mode);
  try {
    fs.writeFileSync(fd, content);
    fs.fsyncSync(fd);
  } finally {
    fs.closeSync(fd);
  }
}

function atomicWriteJson(filePath, data, mode = 0o600) {
  const dir = path.dirname(filePath);
  fs.mkdirSync(dir, { recursive: true });
  const tmp = path.join(dir, `.${path.basename(filePath)}.tmp.${process.pid}.${randomBytes(3).toString('hex')}`);
  writeFileFsync(tmp, JSON.stringify(data, null, 2) + '\n', mode);
  fs.renameSync(tmp, filePath);
  try {
    const dfd = fs.openSync(dir, 'r');
    try { fs.fsyncSync(dfd); } finally { fs.closeSync(dfd); }
  } catch {
    // Some filesystems do not allow fsync on read-only directory fds; file itself is already fsynced.
  }
}

function normalizeTools(raw) {
  if (raw == null) return '';
  if (Array.isArray(raw)) return raw.map((x) => String(x).trim()).filter(Boolean).join(' ');
  return String(raw).trim().replace(/\s+/g, ' ');
}

function canonicalizeDestArg(destSkills) {
  const abs = path.resolve(destSkills);
  const base = path.basename(abs);
  const suffix = [base];
  let cur = path.dirname(abs);
  while (cur !== path.dirname(cur)) {
    const real = realpathSafe(cur);
    if (real) {
      return path.join(real, ...suffix.reverse());
    }
    suffix.push(path.basename(cur));
    cur = path.dirname(cur);
  }
  return abs;
}

function isNestedPath(a, b) {
  const relAB = path.relative(a, b);
  const relBA = path.relative(b, a);
  const insideAB = relAB === '' || (!relAB.startsWith('..') && !path.isAbsolute(relAB));
  const insideBA = relBA === '' || (!relBA.startsWith('..') && !path.isAbsolute(relBA));
  return insideAB || insideBA;
}

function resolveStateRoot(destSkills) {
  if (process.env.TORTOISE_SKILLS_STATE_DIR) {
    return path.resolve(process.env.TORTOISE_SKILLS_STATE_DIR);
  }
  const canonical = canonicalizeDestArg(destSkills);
  return path.join(path.dirname(canonical), 'state', 'tortoise-skills-managed');
}

function profileStateDir(destSkills) {
  const canonical = canonicalizeDestArg(destSkills);
  return path.join(resolveStateRoot(destSkills), 'destinations', sha256Hex(canonical));
}

function sourceStateDir(repoRoot) {
  return path.join(path.resolve(repoRoot), SOURCE_STATE_REL);
}

function statusCommandFor(repoRoot, destSkills) {
  return `node ${shellQuote(path.join(repoRoot, 'scripts', 'sync-tortoise-skills.mjs'))} --status ${shellQuote(destSkills)}`;
}

function maybeFault(point) {
  const fault = process.env.TORTOISE_SKILLS_FAULT_AT || '';
  if (!fault) return;
  const parts = fault.split(':');
  if (parts[0] !== point) return;
  const mode = parts[1] || 'kill';
  if (mode === 'error') {
    throw new SyncError('fault_injected', `Injected fault at ${point}`, 1);
  }
  if (mode === 'exit') {
    process.exit(99);
  }
  process.kill(process.pid, 'SIGKILL');
}

function maybeBeforeExchangeHook(ctx) {
  const hook = process.env.TORTOISE_SKILLS_BEFORE_EXCHANGE_HOOK;
  if (!hook) return;
  execFileSync('/bin/bash', ['-c', hook], {
    stdio: ['ignore', 'pipe', 'pipe'],
    env: {
      ...process.env,
      TORTOISE_SKILLS_HOOK_CTX: JSON.stringify(ctx),
    },
  });
}

// ── OS adapter bridge ───────────────────────────────────────────────────────

function callFsAdapter(args, { allowError = false } = {}) {
  const pythonBin = process.env.TORTOISE_SKILLS_PYTHON || 'python3';
  try {
    const out = execFileSync(pythonBin, [FS_ADAPTER, ...args], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
      env: process.env,
    });
    return JSON.parse(out.trim());
  } catch (err) {
    const stdout = err.stdout ? String(err.stdout).trim() : '';
    if (allowError && stdout) {
      try {
        return JSON.parse(stdout);
      } catch {
        // fall through
      }
    }
    if (stdout) {
      try {
        const parsed = JSON.parse(stdout);
        throw new SyncError(parsed.error || 'fs_adapter_failed', parsed.message || String(err.message), err.status || 1, parsed);
      } catch (e) {
        if (e instanceof SyncError) throw e;
      }
    }
    const stderr = err.stderr ? String(err.stderr).trim() : '';
    throw new SyncError('fs_adapter_failed', `Filesystem adapter failed (${args[0]}): ${stderr || err.message}`, 1);
  }
}

async function withLocks(lockPaths, fn) {
  const pythonBin = process.env.TORTOISE_SKILLS_PYTHON || 'python3';
  const args = [FS_ADAPTER, 'hold-lock', '--lock', lockPaths[0]];
  if (lockPaths[1]) args.push('--lock2', lockPaths[1]);

  const child = spawn(pythonBin, args, {
    stdio: ['pipe', 'pipe', 'pipe'],
    env: process.env,
  });

  await new Promise((resolve, reject) => {
    let buf = '';
    let stderr = '';
    let settled = false;
    const onErr = (err) => {
      if (!settled) { settled = true; reject(new SyncError('lock_failed', `Unable to spawn lock holder: ${err.message}`, 1)); }
    };
    child.on('error', onErr);
    child.stderr.on('data', (d) => { stderr += String(d); });
    child.stdout.on('data', (d) => {
      buf += String(d);
      const nl = buf.indexOf('\n');
      if (nl !== -1 && !settled) {
        settled = true;
        try {
          const msg = JSON.parse(buf.slice(0, nl));
          if (msg.locked) resolve();
          else reject(new SyncError('lock_failed', msg.message || 'Lock refused', 1));
        } catch {
          reject(new SyncError('lock_failed', `Malformed lock reply: ${buf.slice(0, nl)}`, 1));
        }
      }
    });
    child.on('exit', (code) => {
      if (!settled) {
        settled = true;
        reject(new SyncError('lock_failed', `Lock holder exited early (${code}): ${stderr || buf}`, 1));
      }
    });
  });

  try {
    return await fn();
  } finally {
    await new Promise((resolve) => {
      const done = () => resolve();
      child.once('exit', done);
      try { child.stdin.end(); } catch { resolve(); }
      setTimeout(() => {
        try { child.kill('SIGKILL'); } catch { /* already gone */ }
        resolve();
      }, 2000).unref();
    });
  }
}

// ── Inventory & file copy helpers ───────────────────────────────────────────

function scanTree(rootDir, { rejectHardlinks = false, rejectRootSymlink = true } = {}) {
  const rootSt = lstatSafe(rootDir);
  if (!rootSt) return { exists: false, entries: {}, totalBytes: 0, dirs: [] };
  if (rootSt.isSymbolicLink()) {
    if (rejectRootSymlink) {
      throw new SyncError('symlink_root', `Path is a symlink: ${rootDir}`, 1, { linkTarget: fs.readlinkSync(rootDir) });
    }
    return {
      exists: true,
      isSymlink: true,
      linkTarget: fs.readlinkSync(rootDir),
      entries: {},
      totalBytes: 0,
      dirs: [],
    };
  }
  if (!rootSt.isDirectory()) {
    throw new SyncError('not_directory', `Expected a directory at ${rootDir}`, 1);
  }

  const entries = {};
  const dirs = [];
  let totalBytes = 0;

  function walk(absDir, relPrefix) {
    const names = fs.readdirSync(absDir).sort();
    for (const name of names) {
      const abs = path.join(absDir, name);
      const rel = relPrefix ? `${relPrefix}/${name}` : name;
      const st = fs.lstatSync(abs);
      if (st.isDirectory()) {
        dirs.push(rel);
        walk(abs, rel);
      } else if (st.isSymbolicLink()) {
        entries[rel] = {
          type: 'symlink',
          linkTarget: fs.readlinkSync(abs),
          mode: st.mode & 0o777,
        };
      } else if (st.isFile()) {
        if (rejectHardlinks && st.nlink > 1) {
          throw new SyncError(
            'hardlink_refused',
            `Refusing pre-existing hard link (nlink=${st.nlink}) at ${abs}`,
            1,
            { path: abs, rel, nlink: st.nlink },
          );
        }
        const raw = fs.readFileSync(abs);
        totalBytes += raw.length;
        entries[rel] = {
          type: 'file',
          sha256: sha256Hex(raw),
          size: raw.length,
          mode: st.mode & 0o777,
        };
      } else {
        throw new SyncError('non_regular_entry', `Unsupported filesystem entry at ${abs}`, 1);
      }
    }
  }

  walk(rootDir, '');
  return { exists: true, isSymlink: false, entries, totalBytes, dirs };
}

function inventoryDigest(entries) {
  return sha256Hex(stableJson(entries));
}

function entriesEqual(a, b) {
  if (!a && !b) return true;
  if (!a || !b) return false;
  if (a.type !== b.type) return false;
  if (a.mode !== b.mode) return false;
  if (a.type === 'file') return a.sha256 === b.sha256 && a.size === b.size;
  if (a.type === 'symlink') return a.linkTarget === b.linkTarget;
  return false;
}

function copyEntryNoFollow(srcAbs, dstAbs, modeOverride = null) {
  const st = fs.lstatSync(srcAbs);
  fs.mkdirSync(path.dirname(dstAbs), { recursive: true });
  if (st.isSymbolicLink()) {
    fs.symlinkSync(fs.readlinkSync(srcAbs), dstAbs);
  } else if (st.isFile()) {
    const raw = fs.readFileSync(srcAbs);
    const mode = modeOverride !== null ? modeOverride : (st.mode & 0o777);
    const fd = fs.openSync(dstAbs, 'w', mode);
    try {
      fs.writeFileSync(fd, raw);
      fs.fsyncSync(fd);
    } finally {
      fs.closeSync(fd);
    }
    fs.chmodSync(dstAbs, mode);
  } else {
    throw new SyncError('non_regular_entry', `Cannot copy unsupported entry: ${srcAbs}`, 1);
  }
}

function copyTreeNoFollow(srcDir, dstDir) {
  const st = fs.lstatSync(srcDir);
  if (st.isSymbolicLink()) {
    fs.mkdirSync(path.dirname(dstDir), { recursive: true });
    fs.symlinkSync(fs.readlinkSync(srcDir), dstDir);
    return;
  }
  fs.mkdirSync(dstDir, { recursive: true });
  for (const name of fs.readdirSync(srcDir).sort()) {
    const s = path.join(srcDir, name);
    const d = path.join(dstDir, name);
    const cst = fs.lstatSync(s);
    if (cst.isDirectory()) {
      copyTreeNoFollow(s, d);
      fs.chmodSync(d, cst.mode & 0o777);
    } else {
      copyEntryNoFollow(s, d);
    }
  }
  fs.chmodSync(dstDir, st.mode & 0o777);
}

function dirSizeBytes(target) {
  const st = lstatSafe(target);
  if (!st) return 0;
  if (st.isFile()) return st.size;
  if (st.isSymbolicLink()) return st.size;
  if (!st.isDirectory()) return 0;
  let sum = 0;
  for (const name of fs.readdirSync(target)) {
    sum += dirSizeBytes(path.join(target, name));
  }
  return sum;
}

function listDisplacedInfo(stateDir) {
  const dispRoot = path.join(stateDir, 'displaced');
  if (!fs.existsSync(dispRoot)) return { entries: [], totalBytes: 0 };
  const entries = [];
  let totalBytes = 0;
  for (const txId of fs.readdirSync(dispRoot).sort()) {
    const p = path.join(dispRoot, txId);
    const bytes = dirSizeBytes(p);
    totalBytes += bytes;
    const meta = readJsonIfExists(path.join(p, 'meta.json'));
    entries.push({
      txId,
      path: p,
      bytes,
      changedItems: meta?.changedItems || [],
      reason: meta?.reason || 'displaced-backup',
      recordedAt: meta?.recordedAt || null,
    });
  }
  return { entries, totalBytes };
}

function writeDisplacedMeta(dispTxDir, meta) {
  fs.mkdirSync(dispTxDir, { recursive: true });
  atomicWriteJson(path.join(dispTxDir, 'meta.json'), {
    ...meta,
    recordedAt: nowIso(),
  });
}

function removeEmptyDirsUpward(startDir, stopAt) {
  let cur = startDir;
  const stopAbs = path.resolve(stopAt);
  while (path.resolve(cur) !== stopAbs && path.resolve(cur).startsWith(stopAbs + path.sep)) {
    try {
      const items = fs.readdirSync(cur);
      if (items.length > 0) break;
      fs.rmdirSync(cur);
      cur = path.dirname(cur);
    } catch {
      break;
    }
  }
}

function safeRmStaging(stagingPath) {
  if (!stagingPath || !fs.existsSync(stagingPath)) return;
  fs.rmSync(stagingPath, { recursive: true, force: true });
}

function retiredPathSet(pin) {
  const out = new Set();
  const list = Array.isArray(pin?.retired) ? pin.retired : [];
  for (const item of list) {
    const rel = typeof item === 'string' ? item : item?.path;
    if (typeof rel === 'string' && rel.trim()) out.add(rel.trim().replace(/^\/+/, ''));
  }
  return out;
}

function assertNotSymlinkTraversal(rootDir, relPath) {
  const parts = relPath.split('/').filter(Boolean);
  let cur = rootDir;
  for (let i = 0; i < parts.length; i++) {
    cur = path.join(cur, parts[i]);
    const st = lstatSafe(cur);
    if (!st) return;
    if (st.isSymbolicLink()) {
      throw new SyncError(
        'symlink_traversal',
        `Refusing link traversal inside managed path: ${cur} (-> ${fs.readlinkSync(cur)})`,
        1,
      );
    }
  }
}

// ── Skill rendering & validation ────────────────────────────────────────────

const PI_HOW_TO_HOSTED_NOTE = [
  '',
  '> **Pi / fleet boxes (`agent-infra`):**',
  '> - Pi\'s `mcp-client` (`extensions/mcp-client/`) reads `TORTOISE_MCP_API_KEY` verbatim and does **not** fall back to `TORTOISE_API_KEY` (`#3374`).',
  '> - The `tortoise` MCP entry ships `lazy: true` — run `mcp_load tortoise` first (`#3374`).',
  '> - On a fleet box, prefer `~/.pi/agent/scripts/tortoise-graph.sh` (`health`, `search`, `get`, `stats`, `evidence`, `decision`), which reads the key at call time (`#3253`).',
].join('\n');

const PI_FILE_FINDING_HOSTED_NOTE = [
  '',
  '> **Pi / fleet boxes (`agent-infra`):** Pi\'s `mcp-client` (`extensions/mcp-client/`) requires `TORTOISE_MCP_API_KEY` verbatim with no `TORTOISE_API_KEY` fallback, and the `tortoise` MCP entry ships `lazy: true` — run `mcp_load tortoise` first (`#3374`).',
].join('\n');

export function renderManagedSkill(name, upstreamRaw) {
  if (!MANAGED_SKILL_NAMES.includes(name)) {
    throw new SyncError('unsupported_managed_skill', `No renderer for skill: ${name}`, 1);
  }
  let text = String(upstreamRaw).replace(/\r\n/g, '\n');
  if (!text.startsWith('---\n')) {
    throw new SyncError('invalid_frontmatter', `${name} is missing opening YAML frontmatter delimiter`, 1);
  }
  const endIdx = text.indexOf('\n---\n', 4);
  if (endIdx === -1) {
    throw new SyncError('invalid_frontmatter', `${name} is missing closing YAML frontmatter delimiter`, 1);
  }
  let frontmatter = text.slice(4, endIdx);
  let body = text.slice(endIdx + 5);

  if (!/^subjects\.team:/m.test(frontmatter)) {
    if (/^domain:[^\n]*$/m.test(frontmatter)) {
      frontmatter = frontmatter.replace(/^(domain:[^\n]*)$/m, '$1\nsubjects.team: organisation-design-team');
    } else {
      frontmatter += '\nsubjects.team: organisation-design-team';
    }
  }

  if (name === 'tortoise-decide') {
    // Keep upstream semantics while noting Pi's installed `research` skill equivalent.
    body = body.replace(
      /pair with the `research-domain` skill/g,
      'pair with the `research` skill (Pi equivalent of `research-domain`)',
    );
    body = body.replace(
      /## Researching the decision \(`research-domain`\)/g,
      '## Researching the decision (`research` / `research-domain`)',
    );
  } else if (name === 'how-to-use-tortoise') {
    if (!body.includes('TORTOISE_MCP_API_KEY') && /(### Hosted \(cloud\)\n\n[^\n]+)/.test(body)) {
      body = body.replace(/(### Hosted \(cloud\)\n\n[^\n]+)/, `$1\n${PI_HOW_TO_HOSTED_NOTE}`);
    }
  } else if (name === 'tortoise-file-finding') {
    if (!body.includes('TORTOISE_MCP_API_KEY') && /(- \*\*Hosted \(cloud\):\*\*[^\n]+)/.test(body)) {
      body = body.replace(/(- \*\*Hosted \(cloud\):\*\*[^\n]+)/, `$1\n${PI_FILE_FINDING_HOSTED_NOTE}`);
    }
  }

  if (!body.includes(REQUIRED_GATE_MARKER)) {
    const gateBlock = [
      '> ⛔ **This skill MUST be read in full — not skimmed.** Formal review gates depend on its workflow.',
      '> Skipping steps silently bypasses quality checks. Missing gates = undetected breakages.',
      '',
    ].join('\n');
    body = gateBlock + body.replace(/^\n+/, '');
  }

  if (!body.includes(REQUIRED_CONTINUITY_MARKER)) {
    body = body.replace(/\s+$/, '') + '\n\n---\n> Continue following the workflow as mandated by this skill. Do not skip steps.\n';
  } else if (!body.endsWith('\n')) {
    body += '\n';
  }

  return `---\n${frontmatter}\n---\n${body}`;
}

function validateSkillContent(name, content, expectedAllowedTools = null) {
  if (!content || !content.trim()) {
    throw new SyncError('empty_skill', `Skill ${name} content is empty`, 1);
  }
  const fm = validateFrontmatter(content);
  if (!fm.ok || !fm.yamlString) {
    const msg = fm.findings.map((f) => `${f.class}: ${f.message}`).join('; ');
    throw new SyncError('invalid_frontmatter', `Skill ${name} frontmatter failed validation: ${msg}`, 1);
  }
  const p0s = fm.findings.filter((f) => f.severity === 'P0');
  if (p0s.length > 0) {
    throw new SyncError(
      'invalid_frontmatter',
      `Skill ${name} has P0 frontmatter findings: ${p0s.map((f) => f.message).join('; ')}`,
      1,
    );
  }
  if (fm.data.name !== name) {
    throw new SyncError('name_mismatch', `Skill ${name} frontmatter name mismatch: ${fm.data.name}`, 1);
  }
  const actualTools = normalizeTools(fm.data['allowed-tools']);
  if (expectedAllowedTools !== null && actualTools !== normalizeTools(expectedAllowedTools)) {
    throw new SyncError(
      'permission_changed',
      `Permission/allowed-tools change refused for ${name}: expected "${expectedAllowedTools}", got "${actualTools}"`,
      1,
      { skill: name, expected: expectedAllowedTools, actual: actualTools },
    );
  }
  return { fm, actualTools };
}

function validateRenderedPiSkill(name, content, expectedAllowedTools) {
  const { fm, actualTools } = validateSkillContent(name, content, expectedAllowedTools);
  if (typeof fm.data['subjects.team'] !== 'string' || !fm.data['subjects.team'].trim()) {
    throw new SyncError('missing_subjects_team', `Rendered skill ${name} is missing subjects.team`, 1);
  }
  if (!content.includes(REQUIRED_GATE_MARKER)) {
    throw new SyncError('missing_gate_banner', `Rendered skill ${name} is missing gate warning banner`, 1);
  }
  if (!content.includes(REQUIRED_CONTINUITY_MARKER)) {
    throw new SyncError('missing_continuity_banner', `Rendered skill ${name} is missing continuity directive`, 1);
  }
  return { fm, actualTools };
}

// ── Pin validation & upstream git access ────────────────────────────────────

function loadPin(repoRoot) {
  const pinPath = path.join(repoRoot, PIN_REL);
  if (!fs.existsSync(pinPath)) {
    throw new SyncError('missing_pin', `Pin file missing: ${pinPath}`, 1);
  }
  let pin;
  try {
    pin = JSON.parse(fs.readFileSync(pinPath, 'utf8'));
  } catch (err) {
    throw new SyncError('invalid_pin', `Pin file is not valid JSON (${pinPath}): ${err.message}`, 1);
  }
  validatePinSchema(pin);
  return pin;
}

function validatePinSchema(pin) {
  if (!pin || pin.schemaVersion !== 1) {
    throw new SyncError('invalid_pin', 'Pin schemaVersion must be 1', 1);
  }
  if (!COMMIT_SHA_RE.test(pin.commit || '')) {
    throw new SyncError('invalid_pin', `Pin commit must be a 40-hex SHA, got: ${pin.commit}`, 1);
  }
  if (!pin.license || pin.license.sha256 !== MIT_LICENSE_SHA256) {
    throw new SyncError(
      'license_mismatch',
      `Pin license digest mismatch: expected ${MIT_LICENSE_SHA256}, got ${pin?.license?.sha256}`,
      1,
    );
  }
  if (!pin.skills || typeof pin.skills !== 'object') {
    throw new SyncError('invalid_pin', 'Pin missing skills map', 1);
  }
  for (const name of MANAGED_SKILL_NAMES) {
    const rec = pin.skills[name];
    if (!rec || typeof rec !== 'object') {
      throw new SyncError('invalid_pin', `Pin missing record for ${name}`, 1);
    }
    if (!SHA256_RE.test(rec.upstreamSha256 || '')) {
      throw new SyncError('invalid_pin', `Pin ${name}.upstreamSha256 invalid`, 1);
    }
    if (rec.mode === 'managed') {
      if (!SHA256_RE.test(rec.renderedSha256 || '')) {
        throw new SyncError('invalid_pin', `Pin ${name}.renderedSha256 invalid`, 1);
      }
      if (rec.previousRenderedSha256 && !SHA256_RE.test(rec.previousRenderedSha256)) {
        throw new SyncError('invalid_pin', `Pin ${name}.previousRenderedSha256 invalid`, 1);
      }
    } else if (rec.mode === 'held') {
      if (!SHA256_RE.test(rec.localSha256 || '')) {
        throw new SyncError('invalid_pin', `Pin ${name}.localSha256 invalid`, 1);
      }
    } else {
      throw new SyncError('invalid_pin', `Pin ${name}.mode must be managed or held`, 1);
    }
  }
  if (!Array.isArray(pin.retired)) {
    throw new SyncError('invalid_pin', 'Pin retired must be an array', 1);
  }
}

function readUpstreamFiles(repoRoot, upstreamUrl, commitSha) {
  if (!COMMIT_SHA_RE.test(commitSha)) {
    throw new SyncError('invalid_commit', `Commit must be an exact 40-hex SHA, got: ${commitSha}`, 1);
  }
  const sDir = sourceStateDir(repoRoot);
  const mirrorDir = path.join(sDir, 'upstream-cache');
  fs.mkdirSync(sDir, { recursive: true });

  const localPathCandidate = !/^([a-z]+:\/\/|git@)/i.test(upstreamUrl) ? path.resolve(upstreamUrl) : null;
  const isLocalRepo = localPathCandidate && fs.existsSync(localPathCandidate);

  let gitDir = mirrorDir;
  if (isLocalRepo) {
    gitDir = localPathCandidate;
    // Verify commit exists locally without mutating refs.
    try {
      execFileSync('git', ['-C', gitDir, 'cat-file', '-e', `${commitSha}^{commit}`], { stdio: 'ignore' });
    } catch {
      throw new SyncError('fetch_failed', `Commit ${commitSha} not found in upstream repo ${upstreamUrl}`, 1);
    }
  } else {
    try {
      if (!fs.existsSync(path.join(mirrorDir, 'HEAD'))) {
        fs.mkdirSync(mirrorDir, { recursive: true });
        execFileSync('git', ['init', '--bare', '--quiet', mirrorDir], { stdio: ['ignore', 'pipe', 'pipe'] });
      }
      let haveCommit = false;
      try {
        execFileSync('git', ['--git-dir', mirrorDir, 'cat-file', '-e', `${commitSha}^{commit}`], { stdio: 'ignore' });
        haveCommit = true;
      } catch {
        haveCommit = false;
      }
      if (!haveCommit) {
        execFileSync('git', ['--git-dir', mirrorDir, 'fetch', '--depth', '1', upstreamUrl, commitSha], {
          stdio: ['ignore', 'pipe', 'pipe'],
          timeout: 60000,
        });
      }
    } catch (err) {
      throw new SyncError(
        'fetch_failed',
        `Failed to fetch reviewed commit ${commitSha} from ${upstreamUrl}: ${err.stderr ? String(err.stderr).trim() : err.message}`,
        1,
      );
    }
  }

  const readBlob = (relPath) => {
    try {
      const cmdArgs = isLocalRepo
        ? ['-C', gitDir, 'show', `${commitSha}:${relPath}`]
        : ['--git-dir', mirrorDir, 'show', `${commitSha}:${relPath}`];
      return execFileSync('git', cmdArgs, { maxBuffer: 8 * 1024 * 1024 });
    } catch (err) {
      throw new SyncError('upstream_missing_file', `Missing ${relPath} at ${commitSha}: ${err.message}`, 1);
    }
  };

  return {
    license: readBlob('LICENSE'),
    'tortoise-decide': readBlob('skills/tortoise-decide/SKILL.md'),
    'how-to-use-tortoise': readBlob('skills/how-to-use-tortoise/SKILL.md'),
    'tortoise-file-finding': readBlob('skills/tortoise-file-finding/SKILL.md'),
  };
}

// ── Source transaction recovery, --check, --sync, --rollback-source ─────────

function checkSource(repoRoot, { checkUpstream = false, upstreamRepo = null } = {}) {
  const sDir = sourceStateDir(repoRoot);
  const journalPath = path.join(sDir, 'journal.json');
  if (fs.existsSync(journalPath)) {
    throw new SyncError(
      'source_journal_pending',
      `Unresolved source transaction journal exists at ${journalPath}; run --sync or --rollback-source to recover offline`,
      1,
    );
  }
  const pin = loadPin(repoRoot);
  const issues = [];

  for (const name of MANAGED_SKILL_NAMES) {
    const rec = pin.skills[name];
    const abs = path.join(repoRoot, rec.localPath);
    const st = lstatSafe(abs);
    if (!st || !st.isFile() || st.isSymbolicLink()) {
      issues.push(`missing or non-regular local file: ${rec.localPath}`);
      continue;
    }
    const content = fs.readFileSync(abs, 'utf8');
    const actualSha = sha256Hex(content);
    if (rec.mode === 'managed') {
      if (actualSha !== rec.renderedSha256) {
        issues.push(`${name} rendered sha256 mismatch: expected ${rec.renderedSha256}, got ${actualSha}`);
      }
      try {
        validateRenderedPiSkill(name, content, rec.allowedTools);
      } catch (err) {
        issues.push(`${name} validation failed: ${err.message}`);
      }
    } else if (actualSha !== rec.localSha256) {
      issues.push(`held skill ${name} local sha256 mismatch: expected ${rec.localSha256}, got ${actualSha}`);
    }
  }

  if (checkUpstream) {
    const upstreamUrl = upstreamRepo || process.env.TORTOISE_SKILLS_UPSTREAM_REPO || pin.upstreamRepo || DEFAULT_UPSTREAM_REPO;
    const blobs = readUpstreamFiles(repoRoot, upstreamUrl, pin.commit);
    const licSha = sha256Hex(blobs.license);
    if (licSha !== pin.license.sha256) {
      issues.push(`upstream LICENSE sha256 mismatch: expected ${pin.license.sha256}, got ${licSha}`);
    }
    for (const name of MANAGED_SKILL_NAMES) {
      const rec = pin.skills[name];
      const upSha = sha256Hex(blobs[name]);
      if (upSha !== rec.upstreamSha256) {
        issues.push(`upstream ${name} sha256 mismatch: expected ${rec.upstreamSha256}, got ${upSha}`);
      }
    }
  }

  if (issues.length > 0) {
    throw new SyncError('source_check_failed', `Source check failed:\n  - ${issues.join('\n  - ')}`, 1, { issues });
  }
  return pin;
}

function recoverSourceJournal(repoRoot) {
  const sDir = sourceStateDir(repoRoot);
  const journalPath = path.join(sDir, 'journal.json');
  const journal = readJsonIfExists(journalPath);
  if (!journal) return { recovered: false };

  if (journal.phase === 'committed' || journal.phase === 'committing') {
    // 'committing' is the crash window between journal decision and receipt write;
    // the pending receipt makes the commit idempotent instead of rolling back over it.
    if (journal.pendingReceipt) {
      atomicWriteJson(path.join(sourceStateDir(repoRoot), 'receipt.json'), journal.pendingReceipt);
    }
    safeRmStaging(journal.stageDir);
    fs.unlinkSync(journalPath);
    return {
      recovered: true,
      action: journal.phase === 'committing' ? 'completed-commit' : 'cleared-committed',
      txId: journal.txId,
    };
  }

  if (journal.phase === 'staging' || journal.phase === 'journaled') {
    safeRmStaging(journal.stageDir);
    fs.unlinkSync(journalPath);
    return { recovered: true, action: 'aborted-before-publish', txId: journal.txId };
  }

  if (journal.phase === 'conflict') {
    throw new SyncError(
      'source_conflict',
      `Source transaction ${journal.txId} is in conflict; preserve files and reconcile manually (journal: ${journalPath})`,
      1,
    );
  }

  // Restore any published files in reverse order if they still match expectedNew.
  const dispTxDir = path.join(sDir, 'displaced', journal.txId);
  fs.mkdirSync(dispTxDir, { recursive: true });
  const steps = [...(journal.steps || [])].reverse();
  const conflicts = [];

  for (const step of steps) {
    const targetAbs = path.join(repoRoot, step.relPath);
    const liveSt = lstatSafe(targetAbs);
    const liveSha = liveSt && liveSt.isFile() ? fileSha256(targetAbs) : null;

    if (step.oldExists) {
      if (step.stagePath && fs.existsSync(step.stagePath)) {
        const capStaged = path.join(dispTxDir, `interrupted-staged-${path.basename(step.relPath)}-${randomBytes(2).toString('hex')}`);
        const stagedSha = fileSha256(step.stagePath);
        callFsAdapter(['capture-to-absent', '--target', step.stagePath, '--capture', capStaged]);
        if (stagedSha !== step.oldSha256 && stagedSha !== step.newSha256) {
          conflicts.push(`${step.relPath}: displaced bytes in staging (${stagedSha}) mismatch old=${step.oldSha256} and new=${step.newSha256}; preserved at ${capStaged}`);
          continue;
        }
      }
      if (liveSha === step.oldSha256) {
        continue; // Already at prior state.
      }
      if (liveSha !== step.newSha256) {
        conflicts.push(`${step.relPath}: live sha256=${liveSha} matches neither old=${step.oldSha256} nor new=${step.newSha256}`);
        continue;
      }
      const backupFile = path.join(journal.backupDir, step.relPath);
      if (!fs.existsSync(backupFile) || fileSha256(backupFile) !== step.oldSha256) {
        conflicts.push(`${step.relPath}: backup missing or corrupt at ${backupFile}`);
        continue;
      }
      const restoreStage = path.join(sDir, 'stage', `${journal.txId}-restore-${path.basename(step.relPath)}`);
      copyEntryNoFollow(backupFile, restoreStage, step.oldMode);
      callFsAdapter(['fsync-tree', '--path', restoreStage]);
      maybeBeforeExchangeHook({ kind: 'source-recovery', relPath: step.relPath, targetAbs });
      callFsAdapter(['exchange', '--a', targetAbs, '--b', restoreStage]);
      const dispDest = path.join(dispTxDir, `recovered-${path.basename(step.relPath)}-${randomBytes(2).toString('hex')}`);
      callFsAdapter(['capture-to-absent', '--target', restoreStage, '--capture', dispDest]);
      if (fileSha256(dispDest) !== step.newSha256) {
        conflicts.push(`${step.relPath}: displaced bytes during recovery mismatched expected new=${step.newSha256}; preserved at ${dispDest}`);
      }
    } else if (liveSha === step.newSha256) {
      const capDest = path.join(dispTxDir, `recovered-absent-${path.basename(step.relPath)}-${randomBytes(2).toString('hex')}`);
      callFsAdapter(['capture-to-absent', '--target', targetAbs, '--capture', capDest]);
    } else if (liveSt) {
      conflicts.push(`${step.relPath}: expected absent or new=${step.newSha256}, found ${liveSha}`);
    }
  }

  if (conflicts.length > 0) {
    journal.phase = 'conflict';
    journal.conflicts = conflicts;
    atomicWriteJson(journalPath, journal);
    writeDisplacedMeta(dispTxDir, { reason: 'source-recovery-conflict', changedItems: conflicts });
    throw new SyncError(
      'source_conflict',
      `Source recovery conflict preserved all files:\n  - ${conflicts.join('\n  - ')}`,
      1,
    );
  }

  safeRmStaging(journal.stageDir);
  fs.unlinkSync(journalPath);
  return { recovered: true, action: 'rolled-back-interrupted', txId: journal.txId };
}

function runSourceTransaction(repoRoot, kind, fileUpdates, nextReceiptExtra = {}) {
  const sDir = sourceStateDir(repoRoot);
  fs.mkdirSync(sDir, { recursive: true });
  const probe = callFsAdapter(['probe', '--dir', repoRoot]);
  if (!probe.flock) {
    throw new SyncError('unsupported_fs', 'Source filesystem does not support flock', 2);
  }

  const needsExchange = fileUpdates.some((u) => lstatSafe(path.join(repoRoot, u.relPath)) !== null);
  const needsExcl = fileUpdates.some((u) => lstatSafe(path.join(repoRoot, u.relPath)) === null);
  if (needsExchange && !probe.rename_exchange) {
    throw new SyncError('unsupported_fs', `Source filesystem lacks atomic exchange for: ${fileUpdates.map((u) => u.relPath).join(', ')}`, 2);
  }
  if (needsExcl && !probe.rename_excl) {
    throw new SyncError('unsupported_fs', `Source filesystem lacks exclusive rename for: ${fileUpdates.map((u) => u.relPath).join(', ')}`, 2);
  }

  const txId = makeTxId(kind);
  const stageDir = path.join(sDir, 'stage', txId);
  const backupDir = path.join(sDir, 'backups', txId);
  const dispTxDir = path.join(sDir, 'displaced', txId);
  const journalPath = path.join(sDir, 'journal.json');

  const steps = [];
  let requiredBytes = 0;

  for (const upd of fileUpdates) {
    const abs = path.join(repoRoot, upd.relPath);
    const st = lstatSafe(abs);
    if (st && st.isSymbolicLink()) {
      throw new SyncError('symlink_source', `Refusing symlink at source path: ${abs}`, 1);
    }
    if (st && st.nlink > 1) {
      throw new SyncError('hardlink_refused', `Refusing hard-linked source file (nlink=${st.nlink}): ${abs}`, 1);
    }
    const oldExists = Boolean(st);
    const oldSha256 = oldExists ? fileSha256(abs) : null;
    const oldMode = oldExists ? (st.mode & 0o777) : null;
    const newSha256 = sha256Hex(upd.content);
    const newMode = upd.mode !== undefined ? upd.mode : (oldMode !== null ? oldMode : 0o644);
    requiredBytes += upd.content.length + (oldExists ? st.size : 0);
    steps.push({
      relPath: upd.relPath,
      oldExists,
      oldSha256,
      oldMode,
      newSha256,
      newMode,
      stagePath: path.join(stageDir, upd.relPath),
      published: false,
    });
  }

  const retained = listDisplacedInfo(sDir);
  if (probe.availBytes < requiredBytes + retained.totalBytes + SPACE_SAFETY_MARGIN) {
    throw new SyncError(
      'insufficient_space',
      `Insufficient space for source update: need ${requiredBytes + retained.totalBytes + SPACE_SAFETY_MARGIN} bytes (retained=${retained.totalBytes}), available ${probe.availBytes}`,
      1,
    );
  }

  // Stage files and backups.
  for (let i = 0; i < fileUpdates.length; i++) {
    const upd = fileUpdates[i];
    const step = steps[i];
    writeFileFsync(step.stagePath, upd.content, step.newMode);
    if (step.oldExists) {
      copyEntryNoFollow(path.join(repoRoot, step.relPath), path.join(backupDir, step.relPath), step.oldMode);
    }
  }
  const sourceReceiptPath = path.join(sDir, 'receipt.json');
  const prevSourceReceipt = readJsonIfExists(sourceReceiptPath);
  if (prevSourceReceipt) {
    atomicWriteJson(path.join(backupDir, '__source_receipt.json'), prevSourceReceipt);
  }
  callFsAdapter(['fsync-tree', '--path', stageDir]);
  if (fs.existsSync(backupDir)) callFsAdapter(['fsync-tree', '--path', backupDir]);
  maybeFault('source-staging');

  const journal = {
    txId,
    kind,
    phase: 'journaled',
    stageDir,
    backupDir,
    steps,
    startedAt: nowIso(),
  };
  atomicWriteJson(journalPath, journal);
  maybeFault('source-journaled');

  // Revalidate before publishing each file (markdown first, pin last).
  const conflicts = [];
  for (let idx = 0; idx < steps.length; idx++) {
    const step = steps[idx];
    const targetAbs = path.join(repoRoot, step.relPath);
    fs.mkdirSync(path.dirname(targetAbs), { recursive: true });
    const nowSt = lstatSafe(targetAbs);
    const nowSha = nowSt && nowSt.isFile() ? fileSha256(targetAbs) : null;
    if (step.oldExists) {
      if (!nowSt || nowSt.isSymbolicLink() || nowSha !== step.oldSha256) {
        conflicts.push(`${step.relPath}: changed before exchange (expected ${step.oldSha256}, got ${nowSha})`);
        break;
      }
      journal.phase = step.relPath === PIN_REL ? 'before-lock-exchange' : 'exchanging';
      atomicWriteJson(journalPath, journal);
      maybeBeforeExchangeHook({ kind: `source-${kind}`, relPath: step.relPath, targetAbs, stepIndex: idx });
      callFsAdapter(['exchange', '--a', targetAbs, '--b', step.stagePath]);
      step.published = true;

      fs.mkdirSync(dispTxDir, { recursive: true });
      const dispFile = path.join(dispTxDir, step.relPath.replace(/\//g, '__'));
      callFsAdapter(['capture-to-absent', '--target', step.stagePath, '--capture', dispFile]);
      const dispSha = fileSha256(dispFile);
      const liveSha = fileSha256(targetAbs);
      if (dispSha !== step.oldSha256) {
        conflicts.push(`${step.relPath}: displaced bytes mismatch expected old=${step.oldSha256}, got ${dispSha} (preserved at ${dispFile})`);
        break;
      }
      if (liveSha !== step.newSha256) {
        conflicts.push(`${step.relPath}: live bytes mismatch expected new=${step.newSha256}, got ${liveSha}`);
        break;
      }
      if (step.relPath !== PIN_REL) {
        maybeFault('after-md-exchange');
        maybeFault('before-lock-exchange');
      } else {
        maybeFault('after-lock-exchange');
      }
    } else {
      if (nowSt) {
        conflicts.push(`${step.relPath}: occupied before exclusive publish`);
        break;
      }
      journal.phase = step.relPath === PIN_REL ? 'before-lock-exchange' : 'exchanging';
      atomicWriteJson(journalPath, journal);
      maybeBeforeExchangeHook({ kind: `source-${kind}`, relPath: step.relPath, targetAbs, stepIndex: idx });
      callFsAdapter(['publish-excl', '--src', step.stagePath, '--dst', targetAbs]);
      step.published = true;
      if (fileSha256(targetAbs) !== step.newSha256) {
        conflicts.push(`${step.relPath}: live bytes mismatch after publish-excl`);
        break;
      }
      if (step.relPath !== PIN_REL) {
        maybeFault('after-md-exchange');
        maybeFault('before-lock-exchange');
      } else {
        maybeFault('after-lock-exchange');
      }
    }
  }

  if (conflicts.length > 0) {
    journal.phase = 'conflict';
    journal.conflicts = conflicts;
    atomicWriteJson(journalPath, journal);
    writeDisplacedMeta(dispTxDir, { reason: `source-${kind}-conflict`, changedItems: conflicts });
    throw new SyncError(
      'source_conflict',
      `Source ${kind} detected concurrent modification; displaced bytes preserved:\n  - ${conflicts.join('\n  - ')}`,
      1,
      { txId, conflicts },
    );
  }

  if (fs.existsSync(dispTxDir)) {
    writeDisplacedMeta(dispTxDir, {
      reason: `source-${kind}`,
      changedItems: steps.map((s) => s.relPath),
    });
  }

  const receipt = {
    txId,
    kind,
    committedAt: nowIso(),
    backupDir,
    steps: steps.map((s) => ({
      relPath: s.relPath,
      oldExists: s.oldExists,
      oldSha256: s.oldSha256,
      oldMode: s.oldMode,
      newSha256: s.newSha256,
      newMode: s.newMode,
    })),
    ...nextReceiptExtra,
  };
  journal.phase = 'committing';
  journal.pendingReceipt = receipt;
  atomicWriteJson(journalPath, journal);
  maybeFault('committing');
  atomicWriteJson(sourceReceiptPath, receipt);
  maybeFault('receipt-written');
  journal.phase = 'committed';
  atomicWriteJson(journalPath, journal);
  maybeFault('post-commit');
  safeRmStaging(stageDir);
  fs.unlinkSync(journalPath);
  return { txId, backupDir, steps: receipt.steps };
}

async function cmdSync(args) {
  const repoRoot = path.resolve(args.repo || DEFAULT_REPO_ROOT);
  const commitSha = args.commit;
  if (!COMMIT_SHA_RE.test(commitSha || '')) {
    throw new SyncError('invalid_commit', `--sync requires an exact 40-hex commit SHA, got: ${commitSha}`, 1);
  }
  const sDir = sourceStateDir(repoRoot);
  fs.mkdirSync(sDir, { recursive: true });

  return withLocks([path.join(sDir, 'source.lock')], async () => {
    const recovery = recoverSourceJournal(repoRoot);
    const pinPath = path.join(repoRoot, PIN_REL);
    const hasExistingPin = fs.existsSync(pinPath);
    const currentPin = hasExistingPin ? loadPin(repoRoot) : null;
    const upstreamUrl = args.upstreamRepo || process.env.TORTOISE_SKILLS_UPSTREAM_REPO || currentPin?.upstreamRepo || DEFAULT_UPSTREAM_REPO;

    const blobs = readUpstreamFiles(repoRoot, upstreamUrl, commitSha);
    const licenseSha = sha256Hex(blobs.license);
    if (licenseSha !== MIT_LICENSE_SHA256) {
      throw new SyncError('license_changed', `Upstream LICENSE digest changed: expected ${MIT_LICENSE_SHA256}, got ${licenseSha}`, 1);
    }

    const baseSkills = currentPin ? currentPin.skills : DEFAULT_PIN_BASELINE.skills;
    const nextSkills = {};
    const fileUpdates = [];

    for (const name of MANAGED_SKILL_NAMES) {
      const prevRec = baseSkills[name];
      const upRaw = blobs[name].toString('utf8');
      const upSha = sha256Hex(blobs[name]);
      const { actualTools } = validateSkillContent(name, upRaw, prevRec.mode === 'managed' ? prevRec.allowedTools : null);

      if (prevRec.mode === 'managed') {
        const rendered = renderManagedSkill(name, upRaw);
        const renderedSha = sha256Hex(rendered);
        validateRenderedPiSkill(name, rendered, prevRec.allowedTools);

        const prevRenderedSha = prevRec.renderedSha256 || DEFAULT_PIN_BASELINE.skills[name].previousRenderedSha256;
        const previousRenderedSha256 = renderedSha !== prevRenderedSha
          ? prevRenderedSha
          : (prevRec.previousRenderedSha256 || prevRenderedSha);

        nextSkills[name] = {
          mode: 'managed',
          upstreamPath: prevRec.upstreamPath,
          localPath: prevRec.localPath,
          upstreamSha256: upSha,
          renderedSha256: renderedSha,
          previousRenderedSha256,
          allowedTools: actualTools,
        };

        const localAbs = path.join(repoRoot, prevRec.localPath);
        const onDiskSha = lstatSafe(localAbs)?.isFile() ? fileSha256(localAbs) : null;
        if (onDiskSha !== renderedSha) {
          fileUpdates.push({
            relPath: prevRec.localPath,
            content: Buffer.from(rendered, 'utf8'),
            mode: 0o644,
          });
        }
      } else {
        // Held skill: never overwrite local file; refuse unacknowledged upstream drift.
        const ackedSha = args.ackHeld[name];
        if (upSha !== prevRec.upstreamSha256 && ackedSha !== upSha) {
          throw new SyncError(
            'held_drift',
            `Held skill ${name} (${prevRec.holdReason}) changed upstream: pinned ${prevRec.upstreamSha256}, upstream ${upSha}. Re-review and pass --ack-held ${name}=${upSha} to record drift without overwriting local file.`,
            1,
            { skill: name, pinned: prevRec.upstreamSha256, upstream: upSha, holdReason: prevRec.holdReason },
          );
        }
        const localAbs = path.join(repoRoot, prevRec.localPath);
        const localSha = lstatSafe(localAbs)?.isFile() ? fileSha256(localAbs) : null;
        if (localSha !== prevRec.localSha256) {
          throw new SyncError(
            'held_local_mismatch',
            `Held skill ${name} local file changed: pinned ${prevRec.localSha256}, actual ${localSha}`,
            1,
          );
        }
        nextSkills[name] = {
          ...prevRec,
          upstreamSha256: upSha,
          allowedTools: prevRec.allowedTools,
        };
      }
    }

    const nextPin = {
      schemaVersion: 1,
      upstreamRepo: upstreamUrl,
      commit: commitSha,
      license: { path: 'LICENSE', sha256: licenseSha },
      skills: nextSkills,
      retired: currentPin ? currentPin.retired : [],
    };
    validatePinSchema(nextPin);

    const nextPinBuf = Buffer.from(JSON.stringify(nextPin, null, 2) + '\n', 'utf8');
    const prevPinSha = fs.existsSync(pinPath) ? fileSha256(pinPath) : null;
    if (sha256Hex(nextPinBuf) !== prevPinSha) {
      // Pin MUST be published last.
      fileUpdates.push({
        relPath: PIN_REL,
        content: nextPinBuf,
        mode: 0o644,
      });
    }

    if (fileUpdates.length === 0) {
      return { ok: true, action: 'unchanged', commit: commitSha, recovery };
    }

    const tx = runSourceTransaction(repoRoot, 'sync', fileUpdates, { commit: commitSha });
    return { ok: true, action: 'synced', commit: commitSha, txId: tx.txId, updatedFiles: fileUpdates.map((u) => u.relPath), recovery };
  });
}

async function cmdRollbackSource(args) {
  const repoRoot = path.resolve(args.repo || DEFAULT_REPO_ROOT);
  const sDir = sourceStateDir(repoRoot);
  fs.mkdirSync(sDir, { recursive: true });

  return withLocks([path.join(sDir, 'source.lock')], async () => {
    const recovery = recoverSourceJournal(repoRoot);
    const receiptPath = path.join(sDir, 'receipt.json');
    const receipt = readJsonIfExists(receiptPath);
    if (!receipt || !receipt.steps || !receipt.backupDir) {
      throw new SyncError('no_source_backup', 'No prior local --sync source transaction is available to roll back', 1);
    }

    const updates = [];
    for (const step of receipt.steps) {
      const targetAbs = path.join(repoRoot, step.relPath);
      const liveSt = lstatSafe(targetAbs);
      const liveSha = liveSt && liveSt.isFile() ? fileSha256(targetAbs) : null;
      if (liveSha !== step.newSha256) {
        throw new SyncError(
          'source_edited',
          `Refusing --rollback-source: ${step.relPath} was modified after import (expected ${step.newSha256}, got ${liveSha})`,
          1,
        );
      }
      if (!step.oldExists) {
        throw new SyncError(
          'rollback_initial_unsupported',
          `Refusing --rollback-source: ${step.relPath} did not exist before the initial import`,
          1,
        );
      }
      const backupFile = path.join(receipt.backupDir, step.relPath);
      if (!fs.existsSync(backupFile) || fileSha256(backupFile) !== step.oldSha256) {
        throw new SyncError('corrupt_backup', `Source backup missing or corrupt for ${step.relPath}: ${backupFile}`, 1);
      }
      updates.push({
        relPath: step.relPath,
        content: fs.readFileSync(backupFile),
        mode: step.oldMode,
      });
    }

    const tx = runSourceTransaction(repoRoot, 'rollback-source', updates, { rolledBackTx: receipt.txId });
    return { ok: true, action: 'rolled-back-source', txId: tx.txId, rolledBack: receipt.txId, recovery };
  });
}

// ── Profile recovery, ownership, bootstrap, rollback, verify ────────────────

function computeReconcileToken({ canonicalDest, targetCommit, targetTreeDigest, stateDigest }) {
  return sha256Hex(stableJson({
    dest: canonicalDest,
    targetCommit,
    targetTreeDigest,
    stateDigest,
  })).slice(0, 24);
}

function buildTargetInventory(srcTree) {
  return srcTree.entries;
}

function diffInventories(oldInv, newInv) {
  const keys = [...new Set([...Object.keys(oldInv || {}), ...Object.keys(newInv || {})])].sort();
  const added = [];
  const removed = [];
  const modified = [];
  for (const k of keys) {
    const a = oldInv?.[k];
    const b = newInv?.[k];
    if (!a && b) added.push(k);
    else if (a && !b) removed.push(k);
    else if (!entriesEqual(a, b)) modified.push(k);
  }
  return { added, removed, modified };
}

function loadSuppression(stateDir) {
  const p = path.join(stateDir, 'suppressed.json');
  return readJsonIfExists(p) || {};
}

function isRevisionSuppressed(stateDir, pinCommit, targetTreeDigest) {
  const sup = loadSuppression(stateDir);
  return Object.values(sup).some(
    (entry) => entry && entry.commit === pinCommit && entry.treeDigest === targetTreeDigest,
  );
}

function recordSuppression(stateDir, canonicalDest, pinCommit, treeDigest) {
  const sup = loadSuppression(stateDir);
  const key = `${pinCommit}:${treeDigest}`;
  sup[key] = {
    dest: canonicalDest,
    commit: pinCommit,
    treeDigest,
    suppressedAt: nowIso(),
  };
  atomicWriteJson(path.join(stateDir, 'suppressed.json'), sup);
}

function clearSuppression(stateDir, pinCommit, treeDigest) {
  const sup = loadSuppression(stateDir);
  const key = `${pinCommit}:${treeDigest}`;
  if (key in sup) {
    delete sup[key];
    atomicWriteJson(path.join(stateDir, 'suppressed.json'), sup);
  }
}

function recoverProfileJournal(destSkills, stateDir) {
  const journalPath = path.join(stateDir, 'journal.json');
  const journal = readJsonIfExists(journalPath);
  if (!journal) return { recovered: false };

  if (journal.phase === 'committed' || journal.phase === 'committing') {
    // 'committing' is the crash window between journal decision and receipt write;
    // the pending receipt makes the commit idempotent instead of rolling back over it.
    if (journal.pendingReceipt) {
      atomicWriteJson(path.join(stateDir, 'receipt.json'), journal.pendingReceipt);
    }
    safeRmStaging(journal.stageDir);
    fs.unlinkSync(journalPath);
    return {
      recovered: true,
      action: journal.phase === 'committing' ? 'completed-commit' : 'cleared-committed',
      txId: journal.txId,
    };
  }

  if (journal.phase === 'staging' || journal.phase === 'journaled') {
    safeRmStaging(journal.stageDir);
    fs.unlinkSync(journalPath);
    return { recovered: true, action: 'aborted-before-publish', txId: journal.txId };
  }

  if (journal.phase === 'conflict') {
    throw new SyncError(
      'profile_conflict',
      `Profile transaction ${journal.txId} is in conflict; preserve live and displaced files (${path.join(stateDir, 'displaced', journal.txId)}) and reconcile explicitly.`,
      1,
    );
  }

  const dispTxDir = path.join(stateDir, 'displaced', journal.txId);
  fs.mkdirSync(dispTxDir, { recursive: true });

  if (journal.mode === 'single-file') {
    const liveFile = path.join(destSkills, journal.relPath);
    const liveSt = lstatSafe(liveFile);
    const liveSha = liveSt && liveSt.isFile() ? fileSha256(liveFile) : null;
    if (journal.oldExists) {
      const stagedSingle = journal.stageFile || path.join(journal.stageDir, 'single-file');
      if (fs.existsSync(stagedSingle)) {
        const capStaged = path.join(dispTxDir, `interrupted-staged-${journal.relPath.replace(/\//g, '__')}-${randomBytes(2).toString('hex')}`);
        const stagedSha = fileSha256(stagedSingle);
        if (stagedSha !== journal.oldSha256 && stagedSha !== journal.newSha256) {
          callFsAdapter(['capture-to-absent', '--target', stagedSingle, '--capture', capStaged]);
          journal.phase = 'conflict';
          journal.conflicts = [`${journal.relPath}: displaced bytes in staging (${stagedSha}) mismatch old=${journal.oldSha256} and new=${journal.newSha256}; preserved at ${capStaged}`];
          atomicWriteJson(journalPath, journal);
          writeDisplacedMeta(dispTxDir, { reason: 'profile-recovery-conflict', changedItems: journal.conflicts });
          throw new SyncError('profile_conflict', `Profile recovery conflict: ${journal.conflicts.join('; ')}`, 1);
        }
        callFsAdapter(['capture-to-absent', '--target', stagedSingle, '--capture', capStaged]);
      }
      if (liveSha === journal.oldSha256) {
        safeRmStaging(journal.stageDir);
        fs.unlinkSync(journalPath);
        return { recovered: true, action: 'already-restored', txId: journal.txId };
      }
      if (journal.newExists === false) {
        if (!liveSt) {
          const backupFile = path.join(journal.backupDir, journal.relPath);
          if (!fs.existsSync(backupFile) || fileSha256(backupFile) !== journal.oldSha256) {
            throw new SyncError('corrupt_backup', `Backup missing/corrupt during recovery: ${backupFile}`, 1);
          }
          fs.mkdirSync(journal.stageDir, { recursive: true });
          const restoreStage = path.join(journal.stageDir, 'restore-file');
          copyEntryNoFollow(backupFile, restoreStage, journal.oldMode);
          callFsAdapter(['fsync-tree', '--path', restoreStage]);
          fs.mkdirSync(path.dirname(liveFile), { recursive: true });
          maybeBeforeExchangeHook({ kind: 'profile-recovery-single', relPath: journal.relPath, target: liveFile });
          callFsAdapter(['publish-excl', '--src', restoreStage, '--dst', liveFile]);
          if (fileSha256(liveFile) !== journal.oldSha256) {
            journal.phase = 'conflict';
            journal.conflicts = [`${journal.relPath}: restored file digest mismatch after publish-excl`];
            atomicWriteJson(journalPath, journal);
            throw new SyncError('profile_conflict', journal.conflicts[0], 1);
          }
          safeRmStaging(journal.stageDir);
          fs.unlinkSync(journalPath);
          return { recovered: true, action: 'restored-single-file', txId: journal.txId };
        }
        journal.phase = 'conflict';
        journal.conflicts = [`${journal.relPath}: live sha256=${liveSha} unexpectedly present during absent-target rollback recovery`];
        atomicWriteJson(journalPath, journal);
        writeDisplacedMeta(dispTxDir, { reason: 'profile-recovery-conflict', changedItems: journal.conflicts });
        throw new SyncError('profile_conflict', `Profile recovery conflict: ${journal.conflicts.join('; ')}`, 1);
      }
      if (liveSha !== journal.newSha256) {
        journal.phase = 'conflict';
        journal.conflicts = [`${journal.relPath}: live sha256=${liveSha} matches neither old=${journal.oldSha256} nor new=${journal.newSha256}`];
        atomicWriteJson(journalPath, journal);
        writeDisplacedMeta(dispTxDir, { reason: 'profile-recovery-conflict', changedItems: journal.conflicts });
        throw new SyncError('profile_conflict', `Profile recovery conflict: ${journal.conflicts.join('; ')}`, 1);
      }
      const backupFile = path.join(journal.backupDir, journal.relPath);
      if (!fs.existsSync(backupFile) || fileSha256(backupFile) !== journal.oldSha256) {
        throw new SyncError('corrupt_backup', `Backup missing/corrupt during recovery: ${backupFile}`, 1);
      }
      fs.mkdirSync(journal.stageDir, { recursive: true });
      const restoreStage = path.join(journal.stageDir, 'restore-file');
      copyEntryNoFollow(backupFile, restoreStage, journal.oldMode);
      callFsAdapter(['fsync-tree', '--path', restoreStage]);
      maybeBeforeExchangeHook({ kind: 'profile-recovery-single', relPath: journal.relPath, target: liveFile });
      callFsAdapter(['exchange', '--a', liveFile, '--b', restoreStage]);
      const dispCap = path.join(dispTxDir, `recovered-${journal.relPath.replace(/\//g, '__')}`);
      if (!fs.existsSync(dispCap)) {
        callFsAdapter(['capture-to-absent', '--target', restoreStage, '--capture', dispCap]);
      } else {
        callFsAdapter(['capture-to-absent', '--target', restoreStage, '--capture', `${dispCap}-${randomBytes(2).toString('hex')}`]);
      }
    } else if (liveSha === journal.newSha256) {
      const cap = path.join(dispTxDir, `recovered-absent-${journal.relPath.replace(/\//g, '__')}`);
      callFsAdapter(['capture-to-absent', '--target', liveFile, '--capture', cap]);
    } else if (liveSt) {
      journal.phase = 'conflict';
      atomicWriteJson(journalPath, journal);
      throw new SyncError('profile_conflict', `Profile recovery conflict: ${journal.relPath} unexpectedly modified`, 1);
    }
    safeRmStaging(journal.stageDir);
    fs.unlinkSync(journalPath);
    return { recovered: true, action: 'restored-single-file', txId: journal.txId };
  }

  // Directory-level transaction recovery (multi-file / absent / symlink).
  const liveSt = lstatSafe(destSkills);
  if (journal.op === 'rollback-symlink') {
    // A rollback that restores a prior symlink. Recovery UNDOES the exchange so the managed
    // tree is back at dest and the receipt stays valid (a retried --rollback then runs the
    // normal arm); the pre-rollback tree — or the restored symlink — is kept in displaced/.
    const restoreLink = path.join(journal.stageDir, 'restore-link');
    const dispTarget = path.join(dispTxDir, 'tree');
    if (liveSt && liveSt.isSymbolicLink() && fs.readlinkSync(destSkills) === journal.priorLinkTarget) {
      if (fs.existsSync(restoreLink) && !fs.existsSync(dispTarget)) {
        // Crash between exchange and capture: the pre-rollback tree is still staged.
        callFsAdapter(['exchange', '--a', destSkills, '--b', restoreLink]);
        callFsAdapter(['capture-to-absent', '--target', restoreLink, '--capture', dispTarget]);
      } else if (fs.existsSync(dispTarget)) {
        // Crash after capture: displaced/tree holds the pre-rollback tree — swap it back.
        callFsAdapter(['exchange', '--a', destSkills, '--b', dispTarget]);
      } else {
        journal.phase = 'conflict';
        journal.conflicts = [`Rollback-symlink at ${destSkills} was interrupted with no pre-rollback tree staged or displaced`];
        atomicWriteJson(journalPath, journal);
        writeDisplacedMeta(dispTxDir, { reason: 'profile-recovery-conflict', changedItems: journal.conflicts });
        throw new SyncError('profile_conflict', journal.conflicts[0], 1);
      }
      writeDisplacedMeta(dispTxDir, { reason: 'recovered-interrupted-rollback-symlink', changedItems: [journal.priorLinkTarget] });
      safeRmStaging(journal.stageDir);
      fs.unlinkSync(journalPath);
      return { recovered: true, action: 'restored-managed-tree', txId: journal.txId };
    }
    const liveTreeNow = liveSt
      ? scanTree(destSkills, { rejectRootSymlink: false })
      : { exists: false, isSymlink: false, entries: {} };
    const liveDigestNow = liveTreeNow.exists && !liveTreeNow.isSymlink ? inventoryDigest(liveTreeNow.entries) : null;
    if (liveDigestNow === journal.expectedOldDigest) {
      safeRmStaging(journal.stageDir);
      fs.unlinkSync(journalPath);
      return { recovered: true, action: 'aborted-before-exchange', txId: journal.txId };
    }
    journal.phase = 'conflict';
    journal.conflicts = [`Rollback-symlink recovery conflict at ${destSkills}: live is neither the restored symlink nor the pre-rollback tree`];
    atomicWriteJson(journalPath, journal);
    writeDisplacedMeta(dispTxDir, { reason: 'profile-recovery-conflict', changedItems: journal.conflicts });
    throw new SyncError('profile_conflict', journal.conflicts[0], 1);
  }
  if (journal.priorAbsent) {
    if (!liveSt) {
      safeRmStaging(journal.stageDir);
      fs.unlinkSync(journalPath);
      return { recovered: true, action: 'already-absent', txId: journal.txId };
    }
    const liveTree = scanTree(destSkills, { rejectRootSymlink: false });
    if (inventoryDigest(liveTree.entries) === journal.expectedNewDigest) {
      const cap = path.join(dispTxDir, `recovered-absent-tree-${randomBytes(2).toString('hex')}`);
      callFsAdapter(['capture-to-absent', '--target', destSkills, '--capture', cap]);
      writeDisplacedMeta(dispTxDir, { reason: 'recovered-prior-absent', changedItems: ['(whole skills tree)'] });
      safeRmStaging(journal.stageDir);
      fs.unlinkSync(journalPath);
      return { recovered: true, action: 'restored-absence', txId: journal.txId };
    }
    journal.phase = 'conflict';
    atomicWriteJson(journalPath, journal);
    throw new SyncError('profile_conflict', `Recovery conflict: ${destSkills} differs from expected published tree`, 1);
  }

  if (journal.priorIsSymlink) {
    if (liveSt && liveSt.isSymbolicLink() && fs.readlinkSync(destSkills) === journal.priorLinkTarget) {
      safeRmStaging(journal.stageDir);
      fs.unlinkSync(journalPath);
      return { recovered: true, action: 'already-restored-symlink', txId: journal.txId };
    }
    const liveTree = scanTree(destSkills, { rejectRootSymlink: false });
    if (!liveTree.isSymlink && inventoryDigest(liveTree.entries) === journal.expectedNewDigest) {
      fs.mkdirSync(journal.stageDir, { recursive: true });
      const restoreLink = path.join(journal.stageDir, 'restore-link');
      fs.symlinkSync(journal.priorLinkTarget, restoreLink);
      callFsAdapter(['exchange', '--a', destSkills, '--b', restoreLink]);
      const cap = path.join(dispTxDir, `recovered-tree-${randomBytes(2).toString('hex')}`);
      callFsAdapter(['capture-to-absent', '--target', restoreLink, '--capture', cap]);
      safeRmStaging(journal.stageDir);
      fs.unlinkSync(journalPath);
      return { recovered: true, action: 'restored-symlink', txId: journal.txId };
    }
    journal.phase = 'conflict';
    atomicWriteJson(journalPath, journal);
    throw new SyncError('profile_conflict', `Recovery conflict: ${destSkills} changed before symlink restore`, 1);
  }

  // Check if displaced tree already exists in dispTxDir or stageDir.
  const dispTreePath = path.join(dispTxDir, 'tree');
  const stageNextPath = path.join(journal.stageDir, 'next-skills');
  const liveTree = liveSt ? scanTree(destSkills, { rejectRootSymlink: false }) : { exists: false, entries: {} };
  const liveDigest = liveTree.exists && !liveTree.isSymlink ? inventoryDigest(liveTree.entries) : null;

  if (liveDigest === journal.expectedOldDigest) {
    safeRmStaging(journal.stageDir);
    fs.unlinkSync(journalPath);
    return { recovered: true, action: 'already-at-old', txId: journal.txId };
  }

  // If stageNextPath still holds the displaced old tree (crash between exchange and capture), capture it now.
  if (fs.existsSync(stageNextPath) && !fs.existsSync(dispTreePath)) {
    const stagedTree = scanTree(stageNextPath, { rejectRootSymlink: false });
    const stagedDigest = stagedTree.exists && !stagedTree.isSymlink ? inventoryDigest(stagedTree.entries) : null;
    if (stagedDigest === journal.expectedOldDigest && liveDigest === journal.expectedNewDigest) {
      // Restore old tree atomically by exchanging back.
      callFsAdapter(['exchange', '--a', destSkills, '--b', stageNextPath]);
      callFsAdapter(['capture-to-absent', '--target', stageNextPath, '--capture', dispTreePath]);
      writeDisplacedMeta(dispTxDir, { reason: 'recovered-interrupted-exchange', changedItems: journal.changedItems || [] });
      safeRmStaging(journal.stageDir);
      fs.unlinkSync(journalPath);
      return { recovered: true, action: 'restored-old-tree', txId: journal.txId };
    }
    // Preserve displaced object outside staging before refusing.
    callFsAdapter(['capture-to-absent', '--target', stageNextPath, '--capture', dispTreePath]);
    journal.phase = 'conflict';
    journal.conflicts = [`Displaced or live tree diverged after exchange (live=${liveDigest}, displaced=${stagedDigest}, expectedOld=${journal.expectedOldDigest}, expectedNew=${journal.expectedNewDigest}); both preserved.`];
    atomicWriteJson(journalPath, journal);
    writeDisplacedMeta(dispTxDir, { reason: 'profile-recovery-conflict', changedItems: journal.conflicts });
    throw new SyncError('profile_conflict', journal.conflicts[0], 1);
  }

  if (journal.expectedNewDigest === null && !liveSt && fs.existsSync(dispTreePath)) {
    const dTree = scanTree(dispTreePath, { rejectRootSymlink: false });
    if (inventoryDigest(dTree.entries) === journal.expectedOldDigest) {
      fs.mkdirSync(journal.stageDir, { recursive: true });
      const restoreDir = path.join(journal.stageDir, 'restore-tree');
      copyTreeNoFollow(dispTreePath, restoreDir);
      callFsAdapter(['fsync-tree', '--path', restoreDir]);
      maybeBeforeExchangeHook({ kind: 'profile-recovery-dir', target: destSkills });
      callFsAdapter(['publish-excl', '--src', restoreDir, '--dst', destSkills]);
      const restoredTree = scanTree(destSkills, { rejectRootSymlink: false });
      if (inventoryDigest(restoredTree.entries) !== journal.expectedOldDigest) {
        journal.phase = 'conflict';
        journal.conflicts = [`Restored tree digest mismatch after rollback-to-absent recovery at ${destSkills}`];
        atomicWriteJson(journalPath, journal);
        throw new SyncError('profile_conflict', journal.conflicts[0], 1);
      }
      safeRmStaging(journal.stageDir);
      fs.unlinkSync(journalPath);
      return { recovered: true, action: 'restored-from-displaced', txId: journal.txId };
    }
  }

  if (liveDigest === journal.expectedNewDigest && fs.existsSync(journal.backupDir)) {
    const backupTreePath = path.join(journal.backupDir, 'tree');
    if (fs.existsSync(backupTreePath)) {
      const bTree = scanTree(backupTreePath, { rejectRootSymlink: false });
      if (inventoryDigest(bTree.entries) === journal.expectedOldDigest) {
        fs.mkdirSync(journal.stageDir, { recursive: true });
        const restoreDir = path.join(journal.stageDir, 'restore-tree');
        copyTreeNoFollow(backupTreePath, restoreDir);
        callFsAdapter(['fsync-tree', '--path', restoreDir]);
        maybeBeforeExchangeHook({ kind: 'profile-recovery-dir', target: destSkills });
        callFsAdapter(['exchange', '--a', destSkills, '--b', restoreDir]);
        const cap = path.join(dispTxDir, `recovered-new-${randomBytes(2).toString('hex')}`);
        callFsAdapter(['capture-to-absent', '--target', restoreDir, '--capture', cap]);
        writeDisplacedMeta(dispTxDir, { reason: 'recovered-from-backup', changedItems: journal.changedItems || [] });
        safeRmStaging(journal.stageDir);
        fs.unlinkSync(journalPath);
        return { recovered: true, action: 'restored-from-backup', txId: journal.txId };
      }
    }
  }

  journal.phase = 'conflict';
  atomicWriteJson(journalPath, journal);
  throw new SyncError('profile_conflict', `Profile recovery conflict for tx ${journal.txId}: live=${liveDigest}, expectedOld=${journal.expectedOldDigest}, expectedNew=${journal.expectedNewDigest}`, 1);
}

function buildPlannedDirectoryState(destSkills, liveTree, receipt, targetTree, retiredSet) {
  const plan = {};
  const changedItems = [];
  const personalEntries = {};
  const prevInv = receipt?.inventory || {};
  const targetInv = targetTree.entries;

  const allPaths = [...new Set([...Object.keys(liveTree.entries), ...Object.keys(prevInv), ...Object.keys(targetInv)])].sort();
  for (const rel of allPaths) {
    const live = liveTree.entries[rel];
    const prev = prevInv[rel];
    const target = targetInv[rel];

    if (target) {
      plan[rel] = { origin: 'target', entry: target };
      if (!live || !entriesEqual(live, target)) changedItems.push(rel);
    } else if (prev) {
      // Previously shipped, absent from target.
      if (retiredSet.has(rel)) {
        if (live && entriesEqual(live, prev)) {
          changedItems.push(`retire:${rel}`);
          continue; // Omit declared, unchanged retired file.
        }
        if (live) {
          throw new SyncError('edited_retired_file', `Refusing to retire locally edited file: ${rel}`, 1);
        }
      } else {
        throw new SyncError('undeclared_retirement', `Path removed from shipped set without declaration in retired[]: ${rel}`, 1);
      }
    } else if (live) {
      // Personal/unowned extra file: preserve verbatim (even inside retired directories).
      plan[rel] = { origin: 'live', entry: live };
      personalEntries[rel] = live;
    }
  }
  return { plan, changedItems, personalEntries };
}

function materializePlannedTree(srcDir, destSkills, plan, targetDirs, liveDirs, outDir) {
  fs.mkdirSync(outDir, { recursive: true });
  // Create empty dirs that contain personal files, target dirs, or preserved empty dirs.
  const keptDirs = new Set([...targetDirs, ...liveDirs]);
  for (const rel of Object.keys(plan)) {
    let dir = path.dirname(rel);
    while (dir && dir !== '.') {
      keptDirs.add(dir);
      dir = path.dirname(dir);
    }
  }
  for (const d of [...keptDirs].sort()) {
    fs.mkdirSync(path.join(outDir, d), { recursive: true });
  }
  for (const [rel, spec] of Object.entries(plan)) {
    const srcAbs = spec.origin === 'target' ? path.join(srcDir, rel) : path.join(destSkills, rel);
    const dstAbs = path.join(outDir, rel);
    copyEntryNoFollow(srcAbs, dstAbs, spec.entry.mode);
  }
}

async function cmdBootstrap(args) {
  const repoRoot = path.resolve(args.repo || DEFAULT_REPO_ROOT);
  const srcSkills = path.join(repoRoot, 'skills');
  const destSkills = path.resolve(args.dest);
  const canonicalDest = canonicalizeDestArg(destSkills);
  const srcReal = fs.realpathSync(srcSkills);

  if (isNestedPath(srcReal, canonicalDest)) {
    throw new SyncError('nested_roots', `Refusing nested or identical source/destination: src=${srcReal}, dest=${canonicalDest}`, 1);
  }

  const sDir = sourceStateDir(repoRoot);
  const pState = profileStateDir(destSkills);
  fs.mkdirSync(sDir, { recursive: true });
  fs.mkdirSync(pState, { recursive: true });

  // Lock ordering invariant: source lock FIRST, profile lock SECOND.
  return withLocks([path.join(sDir, 'source.lock'), path.join(pState, 'profile.lock')], async () => {
    const pin = checkSource(repoRoot);
    const srcTree = scanTree(srcReal, { rejectHardlinks: false, rejectRootSymlink: true });
    const targetInv = buildTargetInventory(srcTree);
    const targetTreeDigest = inventoryDigest(targetInv);
    const retiredSet = retiredPathSet(pin);

    // Same-checkout symlink farm stays read-only.
    const destSt = lstatSafe(destSkills);
    if (destSt && destSt.isSymbolicLink()) {
      const targetReal = realpathSafe(destSkills);
      if (targetReal && targetReal === srcReal) {
        return {
          ok: true,
          action: 'kept-symlink-farm',
          dest: destSkills,
          target: targetReal,
          commit: pin.commit,
          treeDigest: targetTreeDigest,
        };
      }
      // Foreign or broken symlink: refuse unless matching bound reconcile token supplied.
      const rawLinkTarget = fs.readlinkSync(destSkills);
      const token = computeReconcileToken({
        canonicalDest,
        targetCommit: pin.commit,
        targetTreeDigest,
        stateDigest: sha256Hex(`symlink:${rawLinkTarget}`),
      });
      if (args.reconcile !== token) {
        throw new SyncError(
          'foreign_symlink',
          `Refusing to replace foreign or broken skills symlink ${destSkills} -> ${rawLinkTarget}. To back up the link record and install managed files explicitly, re-run with --reconcile ${token}. Status: ${statusCommandFor(repoRoot, destSkills)}`,
          1,
          { linkTarget: rawLinkTarget, reconcileToken: token },
        );
      }
    }

    // Recover any interrupted transaction BEFORE ordinary ownership/digest checks.
    const recovery = recoverProfileJournal(destSkills, pState);

    // Check rollback suppression (keyed outside restorable receipt).
    if (isRevisionSuppressed(pState, pin.commit, targetTreeDigest)) {
      if (!args.consent) {
        throw new SyncError(
          'revision_suppressed',
          `Revision ${pin.commit.slice(0, 12)} (${targetTreeDigest.slice(0, 12)}) was previously rolled back for ${destSkills} and is suppressed. Pass --consent to reapply explicitly.`,
          1,
          { commit: pin.commit, treeDigest: targetTreeDigest },
        );
      }
      clearSuppression(pState, pin.commit, targetTreeDigest);
    }

    const receiptPath = path.join(pState, 'receipt.json');
    const receipt = readJsonIfExists(receiptPath);
    const curDestSt = lstatSafe(destSkills);
    const priorIsSymlink = Boolean(curDestSt && curDestSt.isSymbolicLink());
    const priorLinkTarget = priorIsSymlink ? fs.readlinkSync(destSkills) : null;
    const priorAbsent = !curDestSt;

    // Validate destination tree if it is a real directory.
    let liveTree = { exists: false, isSymlink: false, entries: {}, totalBytes: 0, dirs: [] };
    if (curDestSt && !priorIsSymlink) {
      liveTree = scanTree(destSkills, { rejectHardlinks: true, rejectRootSymlink: false });
      for (const rel of Object.keys(targetInv)) {
        assertNotSymlinkTraversal(destSkills, rel);
      }
    }

    // Check ownership & edits.
    if (!priorAbsent && !priorIsSymlink) {
      if (!receipt || !receipt.inventory) {
        const diff = diffInventories(liveTree.entries, targetInv);
        const token = computeReconcileToken({
          canonicalDest,
          targetCommit: pin.commit,
          targetTreeDigest,
          stateDigest: `unreceipted:${inventoryDigest(liveTree.entries)}`,
        });
        if (args.reconcile !== token) {
          throw new SyncError(
            'unreceipted_destination',
            `Refusing to overwrite existing unreceipted skills directory ${destSkills} (even if bytes match). Added=${diff.added.length}, modified=${diff.modified.length}, extra=${diff.removed.length}. To back up and adopt explicitly, re-run with --reconcile ${token}. Status: ${statusCommandFor(repoRoot, destSkills)}`,
            1,
            { diff, reconcileToken: token },
          );
        }
      } else {
        // Verify managed files match receipt (missing shipped files are repairable).
        const editedManaged = [];
        const collisions = [];
        const undeclaredRetire = [];
        const editedRetired = [];

        for (const [rel, recEntry] of Object.entries(receipt.inventory)) {
          const liveEntry = liveTree.entries[rel];
          const targetEntry = targetInv[rel];
          if (targetEntry) {
            if (liveEntry && !entriesEqual(liveEntry, recEntry)) {
              editedManaged.push(rel);
            }
          } else {
            if (!retiredSet.has(rel)) {
              undeclaredRetire.push(rel);
            } else if (liveEntry && !entriesEqual(liveEntry, recEntry)) {
              editedRetired.push(rel);
            }
          }
        }
        for (const rel of Object.keys(targetInv)) {
          if (!receipt.inventory[rel] && liveTree.entries[rel]) {
            collisions.push(rel);
          }
        }

        if (undeclaredRetire.length > 0) {
          throw new SyncError(
            'undeclared_retirement',
            `Refusing bootstrap: shipped file(s) removed without retired[] declaration: ${undeclaredRetire.join(', ')}`,
            1,
            { undeclaredRetire },
          );
        }
        if (editedRetired.length > 0) {
          throw new SyncError(
            'edited_retired_file',
            `Refusing bootstrap: retired file(s) edited locally: ${editedRetired.join(', ')}`,
            1,
            { editedRetired },
          );
        }
        if (collisions.length > 0) {
          throw new SyncError(
            'new_name_collision',
            `Refusing bootstrap: incoming shipped path(s) collide with existing unowned file(s): ${collisions.join(', ')}`,
            1,
            { collisions },
          );
        }
        if (editedManaged.length > 0) {
          const token = computeReconcileToken({
            canonicalDest,
            targetCommit: pin.commit,
            targetTreeDigest,
            stateDigest: `edited:${inventoryDigest(liveTree.entries)}`,
          });
          if (args.reconcile !== token) {
            throw new SyncError(
              'local_edits',
              `Refusing to overwrite locally edited managed skill(s) in ${destSkills}: ${editedManaged.join(', ')}. To back up and replace explicitly, re-run with --reconcile ${token}. Status: ${statusCommandFor(repoRoot, destSkills)}`,
              1,
              { editedManaged, reconcileToken: token },
            );
          }
        }
      }
    }

    // Reconcile-adopted unreceipted tree: treat existing files not in targetInv as personal extras.
    const effectiveReceipt = receipt || { inventory: {} };
    let planned;
    if (priorAbsent || priorIsSymlink) {
      const plan = {};
      for (const [rel, entry] of Object.entries(targetInv)) {
        plan[rel] = { origin: 'target', entry };
      }
      planned = { plan, changedItems: Object.keys(targetInv).sort(), personalEntries: {} };
    } else if (!receipt) {
      const plan = {};
      const changedItems = [];
      const personalEntries = {};
      for (const [rel, entry] of Object.entries(targetInv)) {
        plan[rel] = { origin: 'target', entry };
        if (!liveTree.entries[rel] || !entriesEqual(liveTree.entries[rel], entry)) changedItems.push(rel);
      }
      for (const [rel, entry] of Object.entries(liveTree.entries)) {
        if (!targetInv[rel]) {
          plan[rel] = { origin: 'live', entry };
          personalEntries[rel] = entry;
        }
      }
      planned = { plan, changedItems, personalEntries };
    } else {
      planned = buildPlannedDirectoryState(destSkills, liveTree, effectiveReceipt, srcTree, retiredSet);
    }

    // Unchanged check: preserve existing backup; adopt unreceipted matching bytes; refresh provenance only if commit/digest differs.
    if (!priorAbsent && !priorIsSymlink && planned.changedItems.length === 0) {
      if (!receipt) {
        const adoptTxId = makeTxId('adopt');
        const adoptBackupDir = path.join(pState, 'backups', adoptTxId);
        fs.mkdirSync(adoptBackupDir, { recursive: true });
        copyTreeNoFollow(destSkills, path.join(adoptBackupDir, 'tree'));
        callFsAdapter(['fsync-tree', '--path', adoptBackupDir]);
        const adoptReceipt = {
          schemaVersion: 1,
          installer: args.installer || 'sync-tortoise-skills',
          destination: destSkills,
          canonicalDestination: canonicalDest,
          harnessRevision: getRepoHead(repoRoot),
          commit: pin.commit,
          treeDigest: targetTreeDigest,
          priorAbsent: false,
          priorIsSymlink: false,
          priorLinkTarget: null,
          priorLiveDigest: inventoryDigest(liveTree.entries),
          singleFileTx: null,
          previousBackupDir: adoptBackupDir,
          previousReceipt: null,
          txId: adoptTxId,
          committedAt: nowIso(),
          inventory: targetInv,
          tortoiseSkills: Object.fromEntries(
            MANAGED_SKILL_NAMES.map((name) => [name, {
              mode: pin.skills[name].mode,
              upstreamSha256: pin.skills[name].upstreamSha256,
              installedSha256: pin.skills[name].mode === 'managed' ? pin.skills[name].renderedSha256 : pin.skills[name].localSha256,
            }]),
          ),
        };
        atomicWriteJson(receiptPath, adoptReceipt);
        return {
          ok: true,
          action: 'adopted',
          dest: destSkills,
          commit: pin.commit,
          treeDigest: targetTreeDigest,
          recovery,
        };
      }
      if (receipt.commit !== pin.commit || receipt.treeDigest !== targetTreeDigest) {
        const updatedReceipt = {
          ...receipt,
          commit: pin.commit,
          treeDigest: targetTreeDigest,
          provenanceUpdatedAt: nowIso(),
          installer: args.installer || receipt.installer || 'sync-tortoise-skills',
          inventory: targetInv,
        };
        atomicWriteJson(receiptPath, updatedReceipt);
        return {
          ok: true,
          action: 'provenance-updated',
          dest: destSkills,
          commit: pin.commit,
          treeDigest: targetTreeDigest,
          recovery,
        };
      }
      return {
        ok: true,
        action: 'unchanged',
        dest: destSkills,
        commit: pin.commit,
        treeDigest: targetTreeDigest,
        recovery,
      };
    }

    // Probe filesystem capabilities and check disk space before touching working tree.
    fs.mkdirSync(path.dirname(destSkills), { recursive: true });
    const probe = callFsAdapter(['probe', '--dir', path.dirname(destSkills)]);
    if (!probe.flock) {
      throw new SyncError('unsupported_fs', `Destination filesystem does not support flock: ${destSkills}`, 2);
    }

    const retained = listDisplacedInfo(pState);
    const estStageBytes = srcTree.totalBytes + liveTree.totalBytes;
    const estBackupBytes = priorAbsent ? 0 : liveTree.totalBytes;
    const requiredBytes = estStageBytes + estBackupBytes + retained.totalBytes + SPACE_SAFETY_MARGIN;
    if (probe.availBytes < requiredBytes) {
      throw new SyncError(
        'insufficient_space',
        `Insufficient space for managed skills update at ${destSkills}: required=${requiredBytes} bytes (staged+backup=${estStageBytes + estBackupBytes}, retained=${retained.totalBytes}), available=${probe.availBytes} bytes`,
        1,
        { requiredBytes, availableBytes: probe.availBytes, retainedBytes: retained.totalBytes },
      );
    }

    // Determine single-file vs multi-file directory transition.
    const singleCandidates = planned.changedItems.filter((c) => !c.startsWith('retire:'));
    const canSingleFile = !priorAbsent
      && !priorIsSymlink
      && receipt !== null
      && planned.changedItems.length === 1
      && singleCandidates.length === 1
      && targetInv[singleCandidates[0]]?.type === 'file'
      && (!liveTree.entries[singleCandidates[0]] || liveTree.entries[singleCandidates[0]].type === 'file');

    if ((priorAbsent || (canSingleFile && !liveTree.entries[singleCandidates[0]])) && !probe.rename_excl) {
      throw new SyncError(
        'unsupported_fs',
        `Destination filesystem does not support atomic exclusive rename for ${destSkills}; refusing before touching working tree`,
        2,
        { affected: planned.changedItems },
      );
    }
    const needsDirExchange = (!priorAbsent && !canSingleFile) || priorIsSymlink;
    const needsSingleExchange = canSingleFile && Boolean(liveTree.entries[singleCandidates[0]]);
    if ((needsDirExchange && !probe.rename_exchange_dir) || (needsSingleExchange && !probe.rename_exchange)) {
      throw new SyncError(
        'unsupported_fs',
        `Destination filesystem does not support atomic exchange for ${destSkills}; refusing before touching working tree`,
        2,
        { affected: planned.changedItems },
      );
    }

    const txId = makeTxId('bootstrap');
    const stageDir = path.join(pState, 'stage', txId);
    const backupDir = path.join(pState, 'backups', txId);
    const dispTxDir = path.join(pState, 'displaced', txId);
    const journalPath = path.join(pState, 'journal.json');

    fs.mkdirSync(stageDir, { recursive: true });
    fs.mkdirSync(backupDir, { recursive: true });
    if (receipt) atomicWriteJson(path.join(backupDir, 'receipt.json'), receipt);

    // Build expected next inventory (managed + preserved personal files).
    const expectedNewInv = {};
    for (const [rel, spec] of Object.entries(planned.plan)) expectedNewInv[rel] = spec.entry;
    const expectedNewDigest = inventoryDigest(expectedNewInv);
    const expectedOldDigest = priorAbsent || priorIsSymlink ? null : inventoryDigest(liveTree.entries);

    if (canSingleFile) {
      const rel = singleCandidates[0];
      const liveFile = path.join(destSkills, rel);
      const srcFile = path.join(srcReal, rel);
      const stagedFile = path.join(stageDir, 'single-file');
      const oldEntry = liveTree.entries[rel] || null;
      const newEntry = targetInv[rel];

      copyEntryNoFollow(srcFile, stagedFile, newEntry.mode);
      if (oldEntry) {
        copyEntryNoFollow(liveFile, path.join(backupDir, rel), oldEntry.mode);
      }
      callFsAdapter(['fsync-tree', '--path', stageDir]);
      callFsAdapter(['fsync-tree', '--path', backupDir]);
      maybeFault('staging');

      const journal = {
        txId,
        mode: 'single-file',
        phase: 'journaled',
        stageDir,
        backupDir,
        relPath: rel,
        oldExists: Boolean(oldEntry),
        oldSha256: oldEntry?.sha256 || null,
        oldMode: oldEntry?.mode ?? null,
        newSha256: newEntry.sha256,
        newMode: newEntry.mode,
        expectedOldDigest,
        expectedNewDigest,
        changedItems: planned.changedItems,
        startedAt: nowIso(),
      };
      atomicWriteJson(journalPath, journal);
      maybeFault('journaled');

      fs.mkdirSync(path.dirname(liveFile), { recursive: true });

      const curFileSt = lstatSafe(liveFile);
      if (oldEntry) {
        if (!curFileSt || !curFileSt.isFile() || curFileSt.isSymbolicLink() || curFileSt.nlink > 1 || fileSha256(liveFile) !== oldEntry.sha256) {
          journal.phase = 'conflict';
          journal.conflicts = [`${rel} changed before exchange`];
          atomicWriteJson(journalPath, journal);
          throw new SyncError('profile_conflict', `Refusing single-file update: ${rel} changed immediately before exchange`, 1);
        }
        journal.phase = 'exchanged';
        atomicWriteJson(journalPath, journal);
        maybeBeforeExchangeHook({ kind: 'bootstrap-single', relPath: rel, target: liveFile, destSkills });
        callFsAdapter(['exchange', '--a', liveFile, '--b', stagedFile]);
        maybeFault('exchanged');

        fs.mkdirSync(dispTxDir, { recursive: true });
        const dispFile = path.join(dispTxDir, rel.replace(/\//g, '__'));
        callFsAdapter(['capture-to-absent', '--target', stagedFile, '--capture', dispFile]);
        const dispSha = fileSha256(dispFile);
        const liveSha = fileSha256(liveFile);
        if (dispSha !== oldEntry.sha256 || liveSha !== newEntry.sha256) {
          journal.phase = 'conflict';
          journal.conflicts = [`${rel}: displaced=${dispSha} (expected ${oldEntry.sha256}), live=${liveSha} (expected ${newEntry.sha256})`];
          atomicWriteJson(journalPath, journal);
          writeDisplacedMeta(dispTxDir, { reason: 'bootstrap-single-conflict', changedItems: journal.conflicts });
          throw new SyncError('profile_conflict', `Concurrent replacement detected on ${rel}; displaced bytes preserved at ${dispFile}`, 1);
        }
        writeDisplacedMeta(dispTxDir, { reason: 'bootstrap-single', changedItems: [rel] });
        maybeFault('verifying');
      } else {
        if (curFileSt) {
          journal.phase = 'conflict';
          atomicWriteJson(journalPath, journal);
          throw new SyncError('profile_conflict', `File appeared at ${liveFile} before exclusive publish`, 1);
        }
        journal.phase = 'exchanged';
        atomicWriteJson(journalPath, journal);
        maybeBeforeExchangeHook({ kind: 'bootstrap-single', relPath: rel, target: liveFile, destSkills });
        callFsAdapter(['publish-excl', '--src', stagedFile, '--dst', liveFile]);
        maybeFault('exchanged');
        if (fileSha256(liveFile) !== newEntry.sha256) {
          journal.phase = 'conflict';
          atomicWriteJson(journalPath, journal);
          throw new SyncError('profile_conflict', `Verification failed after publishing missing ${rel}`, 1);
        }
        maybeFault('verifying');
      }
    } else {
      // Directory-level atomic transition (absent, symlink replace, or multi-file / retirement / rename).
      const nextDir = path.join(stageDir, 'next-skills');
      const emptyLiveDirs = liveTree.dirs.filter(
        (d) => !Object.keys(liveTree.entries).some((rel) => rel.startsWith(`${d}/`)),
      );
      materializePlannedTree(srcReal, destSkills, planned.plan, srcTree.dirs, emptyLiveDirs, nextDir);

      // Verify staged tree contains valid Tortoise skills and matches expected inventory.
      const stagedCheck = scanTree(nextDir, { rejectRootSymlink: true });
      if (inventoryDigest(stagedCheck.entries) !== expectedNewDigest) {
        throw new SyncError('stage_mismatch', 'Staged tree inventory did not match planned inventory', 1);
      }
      for (const name of MANAGED_SKILL_NAMES) {
        const rec = pin.skills[name];
        const sPath = path.join(nextDir, name, 'SKILL.md');
        const expectedSha = rec.mode === 'managed' ? rec.renderedSha256 : rec.localSha256;
        if (!fs.existsSync(sPath) || fileSha256(sPath) !== expectedSha) {
          throw new SyncError('stage_invalid', `Staged ${name}/SKILL.md missing or digest mismatch`, 1);
        }
      }

      if (priorIsSymlink) {
        atomicWriteJson(path.join(backupDir, 'symlink.json'), { linkTarget: priorLinkTarget });
      } else if (!priorAbsent) {
        copyTreeNoFollow(destSkills, path.join(backupDir, 'tree'));
      }
      callFsAdapter(['fsync-tree', '--path', nextDir]);
      callFsAdapter(['fsync-tree', '--path', backupDir]);
      maybeFault('staging');

      const journal = {
        txId,
        mode: 'directory',
        phase: 'journaled',
        stageDir,
        backupDir,
        priorAbsent,
        priorIsSymlink,
        priorLinkTarget,
        expectedOldDigest,
        expectedNewDigest,
        changedItems: planned.changedItems,
        startedAt: nowIso(),
      };
      atomicWriteJson(journalPath, journal);
      maybeFault('journaled');

      if (priorAbsent) {
        if (lstatSafe(destSkills)) {
          journal.phase = 'conflict';
          atomicWriteJson(journalPath, journal);
          throw new SyncError('profile_conflict', `Path appeared at ${destSkills} before exclusive publish`, 1);
        }
        journal.phase = 'exchanged';
        atomicWriteJson(journalPath, journal);
        maybeBeforeExchangeHook({ kind: 'bootstrap-dir', target: destSkills, priorAbsent, priorIsSymlink });
        callFsAdapter(['publish-excl', '--src', nextDir, '--dst', destSkills]);
        maybeFault('exchanged');
        const afterTree = scanTree(destSkills, { rejectRootSymlink: true });
        if (inventoryDigest(afterTree.entries) !== expectedNewDigest) {
          journal.phase = 'conflict';
          atomicWriteJson(journalPath, journal);
          throw new SyncError('profile_conflict', `Published tree mismatch at ${destSkills}`, 1);
        }
        maybeFault('verifying');
      } else {
        // Revalidate immediately before exchange.
        const nowSt = lstatSafe(destSkills);
        if (!nowSt) {
          journal.phase = 'conflict';
          atomicWriteJson(journalPath, journal);
          throw new SyncError('profile_conflict', `${destSkills} disappeared before atomic exchange`, 1);
        }
        if (priorIsSymlink) {
          if (!nowSt.isSymbolicLink() || fs.readlinkSync(destSkills) !== priorLinkTarget) {
            journal.phase = 'conflict';
            atomicWriteJson(journalPath, journal);
            throw new SyncError('profile_conflict', `Symlink ${destSkills} changed before atomic exchange`, 1);
          }
        } else {
          const recheckTree = scanTree(destSkills, { rejectHardlinks: true, rejectRootSymlink: true });
          if (inventoryDigest(recheckTree.entries) !== expectedOldDigest) {
            journal.phase = 'conflict';
            atomicWriteJson(journalPath, journal);
            throw new SyncError('profile_conflict', `${destSkills} changed immediately before atomic exchange`, 1);
          }
        }

        journal.phase = 'exchanged';
        atomicWriteJson(journalPath, journal);
        maybeBeforeExchangeHook({ kind: 'bootstrap-dir', target: destSkills, priorAbsent, priorIsSymlink });
        callFsAdapter(['exchange', '--a', destSkills, '--b', nextDir]);
        maybeFault('exchanged');

        fs.mkdirSync(dispTxDir, { recursive: true });
        const dispTarget = path.join(dispTxDir, priorIsSymlink ? 'symlink' : 'tree');
        callFsAdapter(['capture-to-absent', '--target', nextDir, '--capture', dispTarget]);

        const afterLive = scanTree(destSkills, { rejectRootSymlink: true });
        if (priorIsSymlink) {
          const dSt = lstatSafe(dispTarget);
          if (!dSt || !dSt.isSymbolicLink() || fs.readlinkSync(dispTarget) !== priorLinkTarget) {
            journal.phase = 'conflict';
            journal.conflicts = [`Displaced symlink mismatch at ${dispTarget}`];
            atomicWriteJson(journalPath, journal);
            writeDisplacedMeta(dispTxDir, { reason: 'bootstrap-dir-conflict', changedItems: journal.conflicts });
            throw new SyncError('profile_conflict', journal.conflicts[0], 1);
          }
        } else {
          const dispTree = scanTree(dispTarget, { rejectRootSymlink: true });
          if (inventoryDigest(dispTree.entries) !== expectedOldDigest) {
            journal.phase = 'conflict';
            journal.conflicts = [`Displaced tree diverged from expected pre-exchange snapshot (preserved at ${dispTarget})`];
            atomicWriteJson(journalPath, journal);
            writeDisplacedMeta(dispTxDir, { reason: 'bootstrap-dir-conflict', changedItems: journal.conflicts });
            throw new SyncError('profile_conflict', journal.conflicts[0], 1);
          }
        }
        if (inventoryDigest(afterLive.entries) !== expectedNewDigest) {
          journal.phase = 'conflict';
          journal.conflicts = [`Live tree diverged from expected staged snapshot at ${destSkills}`];
          atomicWriteJson(journalPath, journal);
          writeDisplacedMeta(dispTxDir, { reason: 'bootstrap-dir-conflict', changedItems: journal.conflicts });
          throw new SyncError('profile_conflict', journal.conflicts[0], 1);
        }
        writeDisplacedMeta(dispTxDir, { reason: 'bootstrap-dir', changedItems: planned.changedItems });
        maybeFault('verifying');
      }
    }

    // Verify retired owned paths are absent and new shipped paths exist.
    for (const rel of Object.keys(targetInv)) {
      if (!lstatSafe(path.join(destSkills, rel))) {
        throw new SyncError('post_verify_failed', `Shipped path missing after publication: ${rel}`, 1);
      }
    }
    for (const rel of retiredSet) {
      if (receipt?.inventory?.[rel] && !targetInv[rel] && lstatSafe(path.join(destSkills, rel))) {
        throw new SyncError('post_verify_failed', `Retired owned path still present after publication: ${rel}`, 1);
      }
    }

    const nextReceipt = {
      schemaVersion: 1,
      installer: args.installer || 'sync-tortoise-skills',
      destination: destSkills,
      canonicalDestination: canonicalDest,
      harnessRevision: getRepoHead(repoRoot),
      commit: pin.commit,
      treeDigest: targetTreeDigest,
      priorAbsent,
      priorIsSymlink,
      priorLinkTarget,
      priorLiveDigest: expectedOldDigest,
      singleFileTx: canSingleFile ? { rel: singleCandidates[0], oldExists: Boolean(liveTree.entries[singleCandidates[0]]) } : null,
      previousBackupDir: backupDir,
      previousReceipt: receipt ? path.join(backupDir, 'receipt.json') : null,
      txId,
      committedAt: nowIso(),
      inventory: targetInv,
      tortoiseSkills: Object.fromEntries(
        MANAGED_SKILL_NAMES.map((name) => [name, {
          mode: pin.skills[name].mode,
          upstreamSha256: pin.skills[name].upstreamSha256,
          installedSha256: pin.skills[name].mode === 'managed' ? pin.skills[name].renderedSha256 : pin.skills[name].localSha256,
        }]),
      ),
    };
    const committingJournal = readJsonIfExists(journalPath);
    if (committingJournal) {
      committingJournal.phase = 'committing';
      committingJournal.pendingReceipt = nextReceipt;
      atomicWriteJson(journalPath, committingJournal);
      maybeFault('committing');
    }
    atomicWriteJson(receiptPath, nextReceipt);
    maybeFault('receipt-written');
    if (committingJournal) {
      committingJournal.phase = 'committed';
      atomicWriteJson(journalPath, committingJournal);
    }
    maybeFault('post-commit');
    safeRmStaging(stageDir);
    if (fs.existsSync(journalPath)) fs.unlinkSync(journalPath);

    return {
      ok: true,
      action: priorAbsent ? 'installed' : (priorIsSymlink ? 'replaced-symlink' : (canSingleFile ? 'updated-single' : 'updated-dir')),
      dest: destSkills,
      commit: pin.commit,
      treeDigest: targetTreeDigest,
      txId,
      changedItems: planned.changedItems,
      recovery,
    };
  });
}

async function cmdRollback(args) {
  const repoRoot = path.resolve(args.repo || DEFAULT_REPO_ROOT);
  const destSkills = path.resolve(args.dest);
  const canonicalDest = canonicalizeDestArg(destSkills);
  const sDir = sourceStateDir(repoRoot);
  const pState = profileStateDir(destSkills);
  fs.mkdirSync(sDir, { recursive: true });
  fs.mkdirSync(pState, { recursive: true });

  return withLocks([path.join(sDir, 'source.lock'), path.join(pState, 'profile.lock')], async () => {
    const recovery = recoverProfileJournal(destSkills, pState);
    const receiptPath = path.join(pState, 'receipt.json');
    const receipt = readJsonIfExists(receiptPath);
    if (!receipt || !receipt.inventory) {
      throw new SyncError('no_receipt', `No managed receipt exists for ${destSkills}; nothing to roll back`, 1);
    }

    const curSt = lstatSafe(destSkills);
    if (!curSt || curSt.isSymbolicLink()) {
      throw new SyncError('rollback_owner_changed', `Destination ${destSkills} is missing or now a symlink; refusing rollback`, 1);
    }
    const liveTree = scanTree(destSkills, { rejectHardlinks: true, rejectRootSymlink: true });

    // Refuse if any current managed file was edited since commit.
    const edited = [];
    for (const [rel, recEntry] of Object.entries(receipt.inventory)) {
      const liveEntry = liveTree.entries[rel];
      if (!liveEntry || !entriesEqual(liveEntry, recEntry)) edited.push(rel);
    }
    if (edited.length > 0) {
      throw new SyncError(
        'rollback_edited',
        `Refusing rollback: managed file(s) changed since commit in ${destSkills}: ${edited.join(', ')}`,
        1,
        { edited },
      );
    }

    const probe = callFsAdapter(['probe', '--dir', path.dirname(destSkills)]);
    if (!probe.flock) {
      throw new SyncError('unsupported_fs', 'Filesystem does not support flock', 2);
    }

    const txId = makeTxId('rollback');
    const stageDir = path.join(pState, 'stage', txId);
    const rollbackBackupDir = path.join(pState, 'backups', `${txId}-pre-rollback`);
    const dispTxDir = path.join(pState, 'displaced', txId);
    const journalPath = path.join(pState, 'journal.json');
    const retained = listDisplacedInfo(pState);

    // Original absence case: keep personal extras, move unchanged managed tree outside discovery.
    if (receipt.priorAbsent) {
      const personalKeys = Object.keys(liveTree.entries).filter((k) => !receipt.inventory[k]);
      if (personalKeys.length === 0) {
        if (!probe.rename_excl) {
          throw new SyncError('unsupported_fs', 'Filesystem lacks exclusive rename needed for rollback to absence', 2);
        }
        if (probe.availBytes < retained.totalBytes + SPACE_SAFETY_MARGIN) {
          throw new SyncError('insufficient_space', 'Insufficient space for rollback', 1);
        }
        fs.mkdirSync(dispTxDir, { recursive: true });
        const dispTarget = path.join(dispTxDir, 'tree');
        const journal = {
          txId,
          mode: 'directory',
          phase: 'journaled',
          stageDir,
          backupDir: dispTxDir,
          priorAbsent: false,
          expectedOldDigest: inventoryDigest(liveTree.entries),
          expectedNewDigest: null,
          changedItems: Object.keys(receipt.inventory).sort(),
          startedAt: nowIso(),
        };
        atomicWriteJson(journalPath, journal);
        journal.phase = 'exchanged';
        atomicWriteJson(journalPath, journal);
        maybeBeforeExchangeHook({ kind: 'rollback-to-absent', target: destSkills });
        callFsAdapter(['capture-to-absent', '--target', destSkills, '--capture', dispTarget]);
        maybeFault('rollback-exchanged');
        writeDisplacedMeta(dispTxDir, { reason: 'rollback-to-absent', changedItems: journal.changedItems });
        recordSuppression(pState, canonicalDest, receipt.commit, receipt.treeDigest);
        fs.unlinkSync(receiptPath);
        fs.unlinkSync(journalPath);
        return { ok: true, action: 'rolled-back-to-absent', dest: destSkills, suppressedCommit: receipt.commit, recovery };
      }
      // Personal additions exist: exchange with a tree holding ONLY personal additions!
      if (!probe.rename_exchange_dir) {
        throw new SyncError('unsupported_fs', 'Filesystem lacks atomic directory exchange for rollback preserving personal extras', 2);
      }
      if (probe.availBytes < (2 * liveTree.totalBytes) + retained.totalBytes + SPACE_SAFETY_MARGIN) {
        throw new SyncError('insufficient_space', 'Insufficient space for rollback', 1);
      }
      fs.mkdirSync(rollbackBackupDir, { recursive: true });
      copyTreeNoFollow(destSkills, path.join(rollbackBackupDir, 'tree'));
      callFsAdapter(['fsync-tree', '--path', rollbackBackupDir]);
      const nextDir = path.join(stageDir, 'next-skills');
      fs.mkdirSync(nextDir, { recursive: true });
      for (const rel of personalKeys) {
        copyEntryNoFollow(path.join(destSkills, rel), path.join(nextDir, rel), liveTree.entries[rel].mode);
      }
      callFsAdapter(['fsync-tree', '--path', nextDir]);
      const expectedOldDigest = inventoryDigest(liveTree.entries);
      const expectedNewDigest = inventoryDigest(scanTree(nextDir, { rejectRootSymlink: true }).entries);
      const journal = {
        txId,
        mode: 'directory',
        phase: 'journaled',
        stageDir,
        backupDir: rollbackBackupDir,
        priorAbsent: false,
        expectedOldDigest,
        expectedNewDigest,
        changedItems: Object.keys(receipt.inventory).sort(),
        startedAt: nowIso(),
      };
      atomicWriteJson(journalPath, journal);
      const recheckKeep = scanTree(destSkills, { rejectHardlinks: true, rejectRootSymlink: true });
      if (inventoryDigest(recheckKeep.entries) !== expectedOldDigest) {
        journal.phase = 'conflict';
        atomicWriteJson(journalPath, journal);
        throw new SyncError('profile_conflict', `${destSkills} changed immediately before rollback exchange`, 1);
      }
      journal.phase = 'exchanged';
      atomicWriteJson(journalPath, journal);
      maybeBeforeExchangeHook({ kind: 'rollback-dir', target: destSkills });
      callFsAdapter(['exchange', '--a', destSkills, '--b', nextDir]);
      maybeFault('rollback-exchanged');
      fs.mkdirSync(dispTxDir, { recursive: true });
      const dispTarget = path.join(dispTxDir, 'tree');
      callFsAdapter(['capture-to-absent', '--target', nextDir, '--capture', dispTarget]);
      const dispKeep = scanTree(dispTarget, { rejectRootSymlink: true });
      const liveKeep = scanTree(destSkills, { rejectRootSymlink: true });
      if (inventoryDigest(dispKeep.entries) !== expectedOldDigest || inventoryDigest(liveKeep.entries) !== expectedNewDigest) {
        journal.phase = 'conflict';
        journal.conflicts = [`Rollback displaced or live mismatch; displaced preserved at ${dispTarget}`];
        atomicWriteJson(journalPath, journal);
        writeDisplacedMeta(dispTxDir, { reason: 'rollback-dir-conflict', changedItems: journal.conflicts });
        throw new SyncError('profile_conflict', journal.conflicts[0], 1);
      }
      writeDisplacedMeta(dispTxDir, { reason: 'rollback-keep-extras', changedItems: journal.changedItems });
      recordSuppression(pState, canonicalDest, receipt.commit, receipt.treeDigest);
      fs.unlinkSync(receiptPath);
      safeRmStaging(stageDir);
      fs.unlinkSync(journalPath);
      if (fs.existsSync(rollbackBackupDir)) fs.rmSync(rollbackBackupDir, { recursive: true, force: true });
      return { ok: true, action: 'rolled-back-keep-extras', dest: destSkills, suppressedCommit: receipt.commit, preservedExtras: personalKeys, recovery };
    }

    // Standard rollback to previous backup snapshot.
    if (!receipt.previousBackupDir || !fs.existsSync(receipt.previousBackupDir)) {
      throw new SyncError('corrupt_backup', `Previous backup directory missing: ${receipt.previousBackupDir}`, 1);
    }
    const prevReceipt = receipt.previousReceipt && fs.existsSync(receipt.previousReceipt)
      ? readJsonIfExists(receipt.previousReceipt)
      : null;

    if (receipt.priorIsSymlink) {
      if (!probe.rename_exchange) {
        throw new SyncError('unsupported_fs', 'Filesystem lacks atomic exchange for symlink rollback', 2);
      }
      const restoreLink = path.join(stageDir, 'restore-link');
      fs.mkdirSync(stageDir, { recursive: true });
      fs.symlinkSync(receipt.priorLinkTarget, restoreLink);
      const journal = {
        txId,
        mode: 'directory',
        op: 'rollback-symlink',
        phase: 'journaled',
        stageDir,
        backupDir: dispTxDir,
        priorAbsent: false,
        priorIsSymlink: true,
        priorLinkTarget: receipt.priorLinkTarget,
        expectedOldDigest: inventoryDigest(liveTree.entries),
        expectedNewDigest: null,
        changedItems: Object.keys(receipt.inventory).sort(),
        startedAt: nowIso(),
      };
      atomicWriteJson(journalPath, journal);
      journal.phase = 'exchanged';
      atomicWriteJson(journalPath, journal);
      maybeBeforeExchangeHook({ kind: 'rollback-symlink', target: destSkills });
      callFsAdapter(['exchange', '--a', destSkills, '--b', restoreLink]);
      maybeFault('rollback-exchanged');
      fs.mkdirSync(dispTxDir, { recursive: true });
      callFsAdapter(['capture-to-absent', '--target', restoreLink, '--capture', path.join(dispTxDir, 'tree')]);
      writeDisplacedMeta(dispTxDir, { reason: 'rollback-symlink', changedItems: [receipt.priorLinkTarget] });
      recordSuppression(pState, canonicalDest, receipt.commit, receipt.treeDigest);
      fs.unlinkSync(receiptPath);
      safeRmStaging(stageDir);
      fs.unlinkSync(journalPath);
      return { ok: true, action: 'rolled-back-symlink', dest: destSkills, suppressedCommit: receipt.commit, recovery };
    }

    const backupTreePath = path.join(receipt.previousBackupDir, 'tree');
    let restoreInv = {};
    let useSingleFromBackup = false;
    if (fs.existsSync(backupTreePath)) {
      restoreInv = scanTree(backupTreePath, { rejectRootSymlink: true }).entries;
    } else if (prevReceipt?.inventory) {
      restoreInv = prevReceipt.inventory;
      useSingleFromBackup = true;
    } else {
      throw new SyncError('corrupt_backup', `Previous backup snapshot incomplete at ${receipt.previousBackupDir}`, 1);
    }

    // Carry forward personal extras and later edits to personal extras; refuse unowned occupant at former retired path.
    const nextPlan = {};
    const expectedOldDigest = inventoryDigest(liveTree.entries);
    if (useSingleFromBackup) {
      if (receipt.singleFileTx && !receipt.singleFileTx.oldExists) {
        const rel = receipt.singleFileTx.rel;
        if (liveTree.entries[rel]) {
          if (!probe.rename_excl) {
            throw new SyncError('unsupported_fs', `Filesystem lacks exclusive rename for rollback of repaired ${rel}`, 2);
          }
          if (probe.availBytes < liveTree.entries[rel].size + retained.totalBytes + SPACE_SAFETY_MARGIN) {
            throw new SyncError('insufficient_space', 'Insufficient space for rollback', 1);
          }
          const liveFile = path.join(destSkills, rel);
          fs.mkdirSync(rollbackBackupDir, { recursive: true });
          copyEntryNoFollow(liveFile, path.join(rollbackBackupDir, rel), liveTree.entries[rel].mode);
          callFsAdapter(['fsync-tree', '--path', rollbackBackupDir]);
          const journal = {
            txId,
            mode: 'single-file',
            phase: 'journaled',
            stageDir,
            backupDir: rollbackBackupDir,
            relPath: rel,
            oldExists: true,
            oldSha256: liveTree.entries[rel].sha256,
            oldMode: liveTree.entries[rel].mode,
            newExists: false,
            newSha256: null,
            newMode: null,
            expectedOldDigest,
            changedItems: [rel],
            startedAt: nowIso(),
          };
          atomicWriteJson(journalPath, journal);
          if (fileSha256(liveFile) !== liveTree.entries[rel].sha256) {
            journal.phase = 'conflict';
            atomicWriteJson(journalPath, journal);
            throw new SyncError('profile_conflict', `${rel} changed immediately before rollback removal`, 1);
          }
          journal.phase = 'exchanged';
          atomicWriteJson(journalPath, journal);
          fs.mkdirSync(dispTxDir, { recursive: true });
          const dispFile = path.join(dispTxDir, rel.replace(/\//g, '__'));
          maybeBeforeExchangeHook({ kind: 'rollback-single', relPath: rel, target: liveFile });
          callFsAdapter(['capture-to-absent', '--target', liveFile, '--capture', dispFile]);
          maybeFault('rollback-exchanged');
          if (fileSha256(dispFile) !== liveTree.entries[rel].sha256 || lstatSafe(liveFile)) {
            journal.phase = 'conflict';
            journal.conflicts = [`Rollback capture conflict on ${rel}; displaced preserved at ${dispFile}`];
            atomicWriteJson(journalPath, journal);
            writeDisplacedMeta(dispTxDir, { reason: 'rollback-single-conflict', changedItems: journal.conflicts });
            throw new SyncError('profile_conflict', journal.conflicts[0], 1);
          }
          writeDisplacedMeta(dispTxDir, { reason: 'rollback-single', changedItems: [rel] });
        }
      } else {
        const changedKeys = Object.keys(restoreInv).filter(
          (rel) => !liveTree.entries[rel] || !entriesEqual(liveTree.entries[rel], restoreInv[rel]),
        );
        if (changedKeys.length !== 1) {
          throw new SyncError('corrupt_backup', `Single-file backup cannot restore ${changedKeys.length} changed entries`, 1);
        }
        const rel = changedKeys[0];
        const bFile = path.join(receipt.previousBackupDir, rel);
        if (!fs.existsSync(bFile) || fileSha256(bFile) !== restoreInv[rel].sha256) {
          throw new SyncError('corrupt_backup', `Backup file missing or corrupt: ${bFile}`, 1);
        }
        if (!probe.rename_exchange) {
          throw new SyncError('unsupported_fs', `Filesystem lacks atomic exchange for rollback of ${rel}`, 2);
        }
        if (probe.availBytes < restoreInv[rel].size + liveTree.entries[rel].size + retained.totalBytes + SPACE_SAFETY_MARGIN) {
          throw new SyncError('insufficient_space', 'Insufficient space for rollback', 1);
        }
        const liveFile = path.join(destSkills, rel);
        fs.mkdirSync(rollbackBackupDir, { recursive: true });
        copyEntryNoFollow(liveFile, path.join(rollbackBackupDir, rel), liveTree.entries[rel].mode);
        callFsAdapter(['fsync-tree', '--path', rollbackBackupDir]);
        const stagedFile = path.join(stageDir, 'single-file');
        copyEntryNoFollow(bFile, stagedFile, restoreInv[rel].mode);
        callFsAdapter(['fsync-tree', '--path', stageDir]);
        const journal = {
          txId,
          mode: 'single-file',
          phase: 'journaled',
          stageDir,
          stageFile: stagedFile,
          backupDir: rollbackBackupDir,
          relPath: rel,
          oldExists: true,
          oldSha256: liveTree.entries[rel].sha256,
          oldMode: liveTree.entries[rel].mode,
          newExists: true,
          newSha256: restoreInv[rel].sha256,
          newMode: restoreInv[rel].mode,
          expectedOldDigest,
          changedItems: [rel],
          startedAt: nowIso(),
        };
        atomicWriteJson(journalPath, journal);
        if (fileSha256(liveFile) !== liveTree.entries[rel].sha256) {
          journal.phase = 'conflict';
          atomicWriteJson(journalPath, journal);
          throw new SyncError('profile_conflict', `${rel} changed immediately before rollback exchange`, 1);
        }
        journal.phase = 'exchanged';
        atomicWriteJson(journalPath, journal);
        maybeBeforeExchangeHook({ kind: 'rollback-single', relPath: rel, target: liveFile });
        callFsAdapter(['exchange', '--a', liveFile, '--b', stagedFile]);
        maybeFault('rollback-exchanged');
        fs.mkdirSync(dispTxDir, { recursive: true });
        const dispFile = path.join(dispTxDir, rel.replace(/\//g, '__'));
        callFsAdapter(['capture-to-absent', '--target', stagedFile, '--capture', dispFile]);
        if (fileSha256(dispFile) !== liveTree.entries[rel].sha256 || fileSha256(liveFile) !== restoreInv[rel].sha256) {
          journal.phase = 'conflict';
          journal.conflicts = [`Rollback exchange conflict on ${rel}; displaced preserved at ${dispFile}`];
          atomicWriteJson(journalPath, journal);
          writeDisplacedMeta(dispTxDir, { reason: 'rollback-single-conflict', changedItems: journal.conflicts });
          throw new SyncError('profile_conflict', journal.conflicts[0], 1);
        }
        writeDisplacedMeta(dispTxDir, { reason: 'rollback-single', changedItems: [rel] });
      }
    } else {
      if (!probe.rename_exchange_dir) {
        throw new SyncError('unsupported_fs', 'Filesystem lacks atomic directory exchange for rollback', 2);
      }
      if (receipt.priorLiveDigest && inventoryDigest(restoreInv) !== receipt.priorLiveDigest) {
        throw new SyncError('corrupt_backup', `Backup snapshot digest mismatch at ${backupTreePath}`, 1);
      }
      const changedItems = Object.keys(prevReceipt?.inventory || receipt.inventory).sort();
      if (prevReceipt?.inventory) {
        const prevManagedInv = prevReceipt.inventory;
        for (const rel of Object.keys(prevManagedInv)) {
          if (!restoreInv[rel]) {
            if (!receipt.priorLiveDigest) {
              throw new SyncError('corrupt_backup', `Backup missing previously managed file: ${rel}`, 1);
            }
            continue;
          }
          // Check for unowned new occupant at a former retired path.
          if (!receipt.inventory[rel] && liveTree.entries[rel]) {
            throw new SyncError('rollback_collision', `Refusing rollback: unowned occupant exists at former retired path ${rel}`, 1);
          }
          nextPlan[rel] = { origin: 'backup', entry: restoreInv[rel] };
        }
        // Preserve personal extras (including later edits to extras made after upgrade!).
        for (const [rel, entry] of Object.entries(liveTree.entries)) {
          if (!receipt.inventory[rel] && !prevManagedInv[rel]) {
            nextPlan[rel] = { origin: 'live', entry };
          }
        }
      } else {
        // Adopted (--reconcile) profile: restore pre-adoption bytes only for managed paths,
        // drop newly added managed files, and preserve personal extras (including later edits).
        for (const rel of Object.keys(receipt.inventory)) {
          if (restoreInv[rel]) {
            nextPlan[rel] = { origin: 'backup', entry: restoreInv[rel] };
          }
        }
        for (const [rel, entry] of Object.entries(liveTree.entries)) {
          if (!receipt.inventory[rel]) {
            nextPlan[rel] = { origin: 'live', entry };
          }
        }
      }

      const estBytes = (2 * liveTree.totalBytes) + dirSizeBytes(backupTreePath);
      if (probe.availBytes < estBytes + retained.totalBytes + SPACE_SAFETY_MARGIN) {
        throw new SyncError('insufficient_space', 'Insufficient space for rollback', 1);
      }

      fs.mkdirSync(rollbackBackupDir, { recursive: true });
      copyTreeNoFollow(destSkills, path.join(rollbackBackupDir, 'tree'));
      callFsAdapter(['fsync-tree', '--path', rollbackBackupDir]);

      const nextDir = path.join(stageDir, 'next-skills');
      fs.mkdirSync(nextDir, { recursive: true });
      for (const [rel, spec] of Object.entries(nextPlan)) {
        const srcAbs = spec.origin === 'backup' ? path.join(backupTreePath, rel) : path.join(destSkills, rel);
        copyEntryNoFollow(srcAbs, path.join(nextDir, rel), spec.entry.mode);
      }
      callFsAdapter(['fsync-tree', '--path', nextDir]);
      const expectedNewDigest = inventoryDigest(scanTree(nextDir, { rejectRootSymlink: true }).entries);
      const journal = {
        txId,
        mode: 'directory',
        phase: 'journaled',
        stageDir,
        backupDir: rollbackBackupDir,
        priorAbsent: false,
        expectedOldDigest,
        expectedNewDigest,
        changedItems,
        startedAt: nowIso(),
      };
      atomicWriteJson(journalPath, journal);

      const recheck = scanTree(destSkills, { rejectHardlinks: true, rejectRootSymlink: true });
      if (inventoryDigest(recheck.entries) !== expectedOldDigest) {
        journal.phase = 'conflict';
        atomicWriteJson(journalPath, journal);
        throw new SyncError('profile_conflict', `${destSkills} changed immediately before rollback exchange`, 1);
      }

      journal.phase = 'exchanged';
      atomicWriteJson(journalPath, journal);
      maybeBeforeExchangeHook({ kind: 'rollback-dir', target: destSkills });
      callFsAdapter(['exchange', '--a', destSkills, '--b', nextDir]);
      maybeFault('rollback-exchanged');

      fs.mkdirSync(dispTxDir, { recursive: true });
      const dispTarget = path.join(dispTxDir, 'tree');
      callFsAdapter(['capture-to-absent', '--target', nextDir, '--capture', dispTarget]);

      const dispTree = scanTree(dispTarget, { rejectRootSymlink: true });
      const liveAfter = scanTree(destSkills, { rejectRootSymlink: true });
      if (inventoryDigest(dispTree.entries) !== expectedOldDigest || inventoryDigest(liveAfter.entries) !== expectedNewDigest) {
        journal.phase = 'conflict';
        journal.conflicts = [`Rollback displaced or live mismatch; displaced preserved at ${dispTarget}`];
        atomicWriteJson(journalPath, journal);
        writeDisplacedMeta(dispTxDir, { reason: 'rollback-dir-conflict', changedItems: journal.conflicts });
        throw new SyncError('profile_conflict', journal.conflicts[0], 1);
      }
      writeDisplacedMeta(dispTxDir, { reason: 'rollback-dir', changedItems: journal.changedItems });
    }

    recordSuppression(pState, canonicalDest, receipt.commit, receipt.treeDigest);
    if (prevReceipt) {
      atomicWriteJson(receiptPath, prevReceipt);
    } else {
      fs.unlinkSync(receiptPath);
    }
    safeRmStaging(stageDir);
    if (fs.existsSync(journalPath)) fs.unlinkSync(journalPath);
    if (fs.existsSync(rollbackBackupDir)) fs.rmSync(rollbackBackupDir, { recursive: true, force: true });

    return {
      ok: true,
      action: 'rolled-back',
      dest: destSkills,
      suppressedCommit: receipt.commit,
      restoredCommit: prevReceipt?.commit || null,
      recovery,
    };
  });
}

function cmdVerify(args) {
  const repoRoot = path.resolve(args.repo || DEFAULT_REPO_ROOT);
  const srcSkills = path.join(repoRoot, 'skills');
  const destSkills = path.resolve(args.dest);
  const pState = profileStateDir(destSkills);
  const pin = checkSource(repoRoot);
  const srcSkillsReal = fs.realpathSync(srcSkills);
  const srcTree = scanTree(srcSkillsReal, { rejectHardlinks: false, rejectRootSymlink: true });
  const targetInv = buildTargetInventory(srcTree);
  const targetTreeDigest = inventoryDigest(targetInv);

  const issues = [];
  if (fs.existsSync(path.join(pState, 'journal.json'))) {
    issues.push('pending recovery journal exists');
  }
  const setupStatus = readJsonIfExists(path.join(pState, 'setup-status.json'));
  if (setupStatus && (setupStatus.status === 'pending' || setupStatus.status === 'incomplete' || setupStatus.status === 'failed')) {
    issues.push(`setup status is ${setupStatus.status}: ${setupStatus.cause || 'see --status'}`);
  }
  if (isRevisionSuppressed(pState, pin.commit, targetTreeDigest)) {
    issues.push(`revision ${pin.commit.slice(0, 12)} is suppressed after rollback`);
  }

  const destSt = lstatSafe(destSkills);
  if (!destSt) {
    issues.push(`skills directory missing: ${destSkills}`);
  } else if (destSt.isSymbolicLink()) {
    const targetReal = realpathSafe(destSkills);
    if (!targetReal || targetReal !== fs.realpathSync(srcSkills)) {
      issues.push(`skills symlink points elsewhere: ${fs.readlinkSync(destSkills)}`);
    }
  } else {
    const receipt = readJsonIfExists(path.join(pState, 'receipt.json'));
    if (!receipt || !receipt.inventory) {
      issues.push('managed ownership receipt is missing');
    } else {
      const liveTree = scanTree(destSkills, { rejectRootSymlink: true });
      for (const [rel, entry] of Object.entries(targetInv)) {
        if (!liveTree.entries[rel] || !entriesEqual(liveTree.entries[rel], entry)) {
          issues.push(`managed content mismatch: ${rel}`);
        }
      }
      const retiredSet = retiredPathSet(pin);
      for (const rel of Object.keys(receipt.inventory)) {
        if (!targetInv[rel] && !retiredSet.has(rel)) {
          issues.push(`undeclared retired file in receipt: ${rel}`);
        }
        if (retiredSet.has(rel) && !targetInv[rel] && liveTree.entries[rel]) {
          issues.push(`retired file still present on disk: ${rel}`);
        }
      }
    }
  }

  if (issues.length > 0) {
    throw new SyncError('verify_failed', `Managed skills verify failed for ${destSkills}:\n  - ${issues.join('\n  - ')}`, 1, { issues });
  }
  return { ok: true, dest: destSkills, commit: pin.commit, treeDigest: targetTreeDigest };
}

// ── Setup status & preflight-sync ───────────────────────────────────────────

function getRepoHead(repoRoot) {
  try {
    return execFileSync('git', ['-C', repoRoot, 'rev-parse', 'HEAD'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim();
  } catch {
    return 'unknown';
  }
}

function discoverLinkedT3AntigravitySkills(repoRoot) {
  const srcSkillsReal = realpathSafe(path.join(repoRoot, 'skills'));
  if (!srcSkillsReal) return [];
  const t3Root = process.env.T3_USERDATA_DIR || path.join(os.homedir(), '.t3', 'userdata');
  const agRoot = path.join(t3Root, 'providers', 'antigravity');
  if (!fs.existsSync(agRoot)) return [];

  const found = [];
  for (const profile of fs.readdirSync(agRoot)) {
    const skillsDir = path.join(agRoot, profile, 'config', 'skills');
    if (!fs.existsSync(skillsDir)) continue;
    for (const entry of fs.readdirSync(skillsDir)) {
      const p = path.join(skillsDir, entry);
      const st = lstatSafe(p);
      if (!st || !st.isSymbolicLink()) continue;
      const targetReal = realpathSafe(p);
      if (!targetReal) continue;
      const rel = path.relative(srcSkillsReal, targetReal);
      if (rel === '' || (!rel.startsWith('..') && !path.isAbsolute(rel))) {
        const skillMd = path.join(targetReal, 'SKILL.md');
        let sha = null;
        let updated = null;
        if (fs.existsSync(skillMd)) {
          const text = fs.readFileSync(skillMd, 'utf8');
          sha = sha256Hex(text);
          const m = text.match(/^updated:\s*(.+)$/m);
          updated = m ? m[1].trim() : null;
        }
        found.push({
          path: p,
          skill: entry,
          linkTarget: fs.readlinkSync(p),
          canonicalTarget: targetReal,
          relUnderSkills: rel,
          sha256: sha,
          updated,
        });
      }
    }
  }
  return found;
}

function cmdPreflightSync(args) {
  const repoRoot = path.resolve(args.repo || DEFAULT_REPO_ROOT);
  const destSkills = path.resolve(args.dest);
  const targetRef = args.targetRef || 'origin/main';
  const sDir = sourceStateDir(repoRoot);

  if (fs.existsSync(path.join(sDir, 'journal.json'))) {
    throw new SyncError(
      'skills-source-pending',
      `Unresolved managed skills source journal at ${path.join(sDir, 'journal.json')}; recover before pulling`,
      1,
      { reason: 'skills-source-pending' },
    );
  }

  let changedPaths = [];
  try {
    const out = execFileSync('git', ['-C', repoRoot, 'diff', '--name-only', `HEAD..${targetRef}`, '--', 'skills/'], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    changedPaths = out.split('\n').map((l) => l.trim()).filter(Boolean);
  } catch (err) {
    throw new SyncError('preflight_diff_failed', `Could not inspect incoming skills diff: ${err.message}`, 1, { reason: 'preflight-diff-failed' });
  }

  if (changedPaths.length === 0) {
    return { ok: true, incomingSkillsChanges: 0, linkedConsumers: [] };
  }

  const srcSkillsReal = realpathSafe(path.join(repoRoot, 'skills'));
  const linkedConsumers = [];

  const destSt = lstatSafe(destSkills);
  if (destSt && destSt.isSymbolicLink() && srcSkillsReal) {
    const destReal = realpathSafe(destSkills);
    if (destReal === srcSkillsReal) {
      linkedConsumers.push({ kind: 'pi-skills-farm', path: destSkills, canonicalTarget: destReal, affected: changedPaths });
    }
  }

  for (const ag of discoverLinkedT3AntigravitySkills(repoRoot)) {
    const prefix = ag.relUnderSkills ? `skills/${ag.relUnderSkills}/` : 'skills/';
    const affected = changedPaths.filter((p) => p.startsWith(prefix) || p === `skills/${ag.relUnderSkills}`);
    if (affected.length > 0) {
      linkedConsumers.push({ kind: 't3-antigravity-skill', path: ag.path, canonicalTarget: ag.canonicalTarget, affected });
    }
  }

  if (linkedConsumers.length > 0 && process.env.TORTOISE_SKILLS_ALLOW_LINKED_PULL !== '1') {
    const summary = linkedConsumers.map((c) => `${c.kind}: ${c.path} (${c.affected.slice(0, 3).join(', ')})`).join('; ');
    throw new SyncError(
      'linked-skills-consumer',
      `Refusing pull: incoming commits modify skills/ reached by live linked consumer(s): ${summary}. Keep HEAD and links intact until consumers are paused/migrated or authorized owner sets TORTOISE_SKILLS_ALLOW_LINKED_PULL=1.`,
      1,
      { reason: 'linked-skills-consumer', linkedConsumers, changedPaths },
    );
  }

  return { ok: true, incomingSkillsChanges: changedPaths.length, linkedConsumers };
}

function cmdRecordStatus(args) {
  const destSkills = path.resolve(args.dest);
  const pState = profileStateDir(destSkills);
  fs.mkdirSync(pState, { recursive: true });
  const statusPath = path.join(pState, 'setup-status.json');
  const existing = readJsonIfExists(statusPath) || {};

  if (args.clear) {
    const cleared = {
      ...existing,
      destination: destSkills,
      status: 'completed',
      cause: null,
      nextAction: null,
      updatedAt: nowIso(),
    };
    if (args.actualHead) cleared.actualHead = args.actualHead;
    if (args.receiptRevision) cleared.receiptRevision = args.receiptRevision;
    if (args.scriptsPhase) cleared.scriptsPhase = args.scriptsPhase;
    if (args.skillOutcome) cleared.skillOutcome = args.skillOutcome;
    if (args.moved !== undefined) cleared.moved = args.moved === 'true' ? true : args.moved === 'false' ? false : args.moved;
    atomicWriteJson(statusPath, cleared);
    return { ok: true, statusPath, record: cleared };
  }

  const record = {
    attemptId: args.attemptId || existing.attemptId || makeTxId('setup'),
    destination: destSkills,
    phase: args.phase || existing.phase || 'unknown',
    status: args.status || existing.status || 'pending',
    previousHead: args.previousHead ?? existing.previousHead ?? 'unknown',
    intendedHead: args.intendedHead ?? existing.intendedHead ?? 'unknown',
    actualHead: args.actualHead ?? existing.actualHead ?? 'unknown',
    moved: args.moved !== undefined
      ? (args.moved === 'true' ? true : args.moved === 'false' ? false : args.moved)
      : (existing.moved ?? 'unknown'),
    skillOutcome: args.skillOutcome ?? existing.skillOutcome ?? 'unknown',
    receiptRevision: args.receiptRevision ?? existing.receiptRevision ?? null,
    scriptsPhase: args.scriptsPhase ?? existing.scriptsPhase ?? 'unknown',
    cause: args.cause ?? existing.cause ?? null,
    nextAction: args.nextAction ?? existing.nextAction ?? null,
    updatedAt: nowIso(),
  };
  atomicWriteJson(statusPath, record);
  return { ok: true, statusPath, record };
}

function cmdReadStatus(args) {
  const destSkills = path.resolve(args.dest);
  const pState = profileStateDir(destSkills);
  const setupStatus = readJsonIfExists(path.join(pState, 'setup-status.json'));
  const journal = readJsonIfExists(path.join(pState, 'journal.json'));
  const receipt = readJsonIfExists(path.join(pState, 'receipt.json'));
  return {
    ok: true,
    dest: destSkills,
    stateDir: pState,
    setupStatus,
    pendingJournal: journal ? { txId: journal.txId, phase: journal.phase } : null,
    receiptCommit: receipt?.commit || null,
    incomplete: Boolean(
      journal || (setupStatus && ['pending', 'incomplete', 'failed'].includes(setupStatus.status)),
    ),
  };
}

// ── Pi loader diagnostic (--status) ─────────────────────────────────────────

function findPiPackageDir(explicitDir) {
  const candidates = [];
  if (explicitDir) candidates.push(path.resolve(explicitDir));
  if (process.env.PI_PACKAGE_DIR) candidates.push(path.resolve(process.env.PI_PACKAGE_DIR));

  if (!explicitDir && !process.env.PI_PACKAGE_DIR) {
    try {
      const piBin = execFileSync('/bin/sh', ['-c', 'command -v pi'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim();
      if (piBin) {
        let cur = path.dirname(realpathSafe(piBin) || piBin);
        while (cur !== path.dirname(cur)) {
          const pkgJson = path.join(cur, 'package.json');
          if (fs.existsSync(pkgJson)) {
            candidates.push(cur);
            break;
          }
          cur = path.dirname(cur);
        }
      }
    } catch {
      // pi not on PATH
    }
  }

  for (const dir of candidates) {
    const pkgPath = path.join(dir, 'package.json');
    if (!fs.existsSync(pkgPath)) continue;
    try {
      const pkg = JSON.parse(fs.readFileSync(pkgPath, 'utf8'));
      const mainPath = path.join(dir, pkg.main || 'dist/index.js');
      if (fs.existsSync(mainPath)) {
        return { dir, version: pkg.version || 'unknown', mainPath };
      }
    } catch {
      // continue
    }
  }
  return null;
}

function readLocalSettingsSafe(filePath, unrepresentedInputs) {
  if (!fs.existsSync(filePath)) return {};
  try {
    const raw = JSON.parse(fs.readFileSync(filePath, 'utf8'));
    if (!raw || typeof raw !== 'object') return {};
    const safe = { ...raw };
    // Never let reload() fetch remote packages or execute untrusted extension code.
    delete safe.extensions;
    if (Array.isArray(safe.packages)) {
      const localPkgs = [];
      for (const p of safe.packages) {
        const src = typeof p === 'string' ? p : p?.source;
        if (typeof src === 'string' && !/^(npm:|git:|https?:|ssh:)/i.test(src) && path.isAbsolute(src)) {
          localPkgs.push(p);
        } else if (src) {
          unrepresentedInputs.push(`remote/non-absolute package in ${filePath}: ${src}`);
        }
      }
      safe.packages = localPkgs;
    }
    return safe;
  } catch (err) {
    unrepresentedInputs.push(`unreadable settings ${filePath}: ${err.message}`);
    return {};
  }
}

async function probePiSelection({ agentDir, cwd, managedSkillsDir, skillName, piPackageDir, trustMode }) {
  const pkg = findPiPackageDir(piPackageDir);
  if (!pkg) {
    return {
      observation: 'fresh discovery (running session unobserved)',
      selection: 'unknown',
      reason: 'Pi resource loader package not found',
      piVersion: null,
      skill: skillName,
      diagnostics: [],
      unrepresentedInputs: [],
    };
  }

  const unrepresentedInputs = [];
  const globalSettings = readLocalSettingsSafe(path.join(agentDir, 'settings.json'), unrepresentedInputs);
  const projectSettings = readLocalSettingsSafe(path.join(cwd, '.pi', 'settings.json'), unrepresentedInputs);

  const additionalSkillPaths = [];
  for (const sList of [globalSettings.skills, projectSettings.skills]) {
    if (Array.isArray(sList)) {
      for (const sp of sList) {
        if (typeof sp !== 'string') continue;
        const resolved = path.isAbsolute(sp) ? sp : path.resolve(cwd, sp);
        additionalSkillPaths.push(resolved);
      }
    }
  }
  const safeSettings = {
    ...globalSettings,
    skills: [],
  };

  try {
    const mod = await import(pathToFileURL(pkg.mainPath).href);
    if (typeof mod.DefaultResourceLoader !== 'function' || typeof mod.SettingsManager?.inMemory !== 'function') {
      return {
        observation: 'fresh discovery (running session unobserved)',
        selection: 'unknown',
        reason: `Pi package at ${pkg.dir} does not export DefaultResourceLoader/SettingsManager.inMemory`,
        piVersion: pkg.version,
        skill: skillName,
        diagnostics: [],
        unrepresentedInputs,
      };
    }

    const settingsManager = mod.SettingsManager.inMemory(safeSettings);
    const loader = new mod.DefaultResourceLoader({
      cwd,
      agentDir,
      settingsManager,
      additionalSkillPaths,
      noExtensions: true,
      noPromptTemplates: true,
      noThemes: true,
      noContextFiles: true,
    });

    await loader.reload({
      resolveProjectTrust: async () => trustMode === true,
    });

    const { skills, diagnostics } = loader.getSkills();
    const match = skills.find((s) => s.name === skillName);
    const relevantDiag = (diagnostics || []).filter(
      (d) => (d.message || '').includes(skillName) || d.collision?.name === skillName,
    );

    if (!match) {
      return {
        observation: 'fresh discovery (running session unobserved)',
        selection: 'missing',
        piVersion: pkg.version,
        skill: skillName,
        diagnostics: relevantDiag,
        unrepresentedInputs,
      };
    }

    const selectedPath = match.filePath;
    const selectedCanonicalPath = realpathSafe(selectedPath) || selectedPath;
    const managedTarget = path.join(managedSkillsDir, skillName, 'SKILL.md');
    const managedCanonical = realpathSafe(managedTarget);
    const isAliasToManaged = Boolean(managedCanonical && selectedCanonicalPath === managedCanonical);

    let selectedSha256 = null;
    let selectedVersion = null;
    if (fs.existsSync(selectedCanonicalPath)) {
      const content = fs.readFileSync(selectedCanonicalPath, 'utf8');
      selectedSha256 = sha256Hex(content);
      const m = content.match(/^updated:\s*(.+)$/m);
      selectedVersion = m ? m[1].trim() : null;
    }

    const comparisonAction = (!isAliasToManaged && managedCanonical && fs.existsSync(managedCanonical))
      ? `diff -u ${shellQuote(managedCanonical)} ${shellQuote(selectedCanonicalPath)}`
      : null;

    return {
      observation: 'fresh discovery (running session unobserved)',
      selection: 'selected',
      piVersion: pkg.version,
      skill: skillName,
      selectedPath,
      selectedCanonicalPath,
      selectedSha256,
      selectedVersion,
      managedCanonicalPath: managedCanonical,
      isManagedWinner: isAliasToManaged,
      comparisonAction,
      diagnostics: relevantDiag,
      unrepresentedInputs,
    };
  } catch (err) {
    return {
      observation: 'fresh discovery (running session unobserved)',
      selection: 'unknown',
      reason: `Pi resource loader failed: ${err.message}`,
      piVersion: pkg.version,
      skill: skillName,
      diagnostics: [],
      unrepresentedInputs,
    };
  }
}

async function cmdStatus(args) {
  const repoRoot = path.resolve(args.repo || DEFAULT_REPO_ROOT);
  const destSkills = path.resolve(args.dest);
  const requestedAgentDir = path.dirname(destSkills);
  const activeAgentDir = path.resolve(args.agentDir || process.env.PI_CODING_AGENT_DIR || path.join(os.homedir(), '.pi', 'agent'));
  const cwd = path.resolve(args.cwd || process.cwd());
  const pState = profileStateDir(destSkills);
  const sDir = sourceStateDir(repoRoot);

  let pin = null;
  let pinError = null;
  try {
    pin = loadPin(repoRoot);
  } catch (err) {
    pinError = err.message;
  }

  const receipt = readJsonIfExists(path.join(pState, 'receipt.json'));
  const setupStatus = readJsonIfExists(path.join(pState, 'setup-status.json'));
  const journal = readJsonIfExists(path.join(pState, 'journal.json'));
  const sourceJournal = readJsonIfExists(path.join(sDir, 'journal.json'));
  const suppressed = loadSuppression(pState);
  const displaced = listDisplacedInfo(pState);
  const t3Links = discoverLinkedT3AntigravitySkills(repoRoot);
  const probe = await probePiSelection({
    agentDir: activeAgentDir,
    cwd,
    managedSkillsDir: destSkills,
    skillName: 'tortoise-decide',
    piPackageDir: args.piPackage || null,
    trustMode: args.trustMode,
  });

  const holds = pin
    ? Object.entries(pin.skills)
      .filter(([, rec]) => rec.mode === 'held')
      .map(([name, rec]) => ({ skill: name, holdReason: rec.holdReason, localSha256: rec.localSha256, upstreamSha256: rec.upstreamSha256 }))
    : [];

  return {
    ok: true,
    observation: probe.observation,
    dest: destSkills,
    requestedAgentDir,
    activeAgentDir,
    agentDirMismatch: path.resolve(requestedAgentDir) !== path.resolve(activeAgentDir),
    cwd,
    managedCommit: pin?.commit || null,
    pinError,
    receiptCommit: receipt?.commit || null,
    receiptTreeDigest: receipt?.treeDigest || null,
    setupStatus,
    pendingJournal: journal ? { txId: journal.txId, phase: journal.phase } : null,
    pendingSourceJournal: sourceJournal ? { txId: sourceJournal.txId, phase: sourceJournal.phase } : null,
    suppressed,
    holds,
    displaced,
    t3AntigravityLinks: t3Links,
    loader: probe,
  };
}

// ── CLI parser ──────────────────────────────────────────────────────────────

function parseCli(argv) {
  const opts = { ackHeld: {}, trustMode: false };
  const positional = [];
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    switch (a) {
      case '--check': opts.mode = 'check'; break;
      case '--check-upstream': opts.checkUpstream = true; break;
      case '--sync': opts.mode = 'sync'; opts.commit = argv[++i]; break;
      case '--rollback-source': opts.mode = 'rollback-source'; break;
      case '--bootstrap': opts.mode = 'bootstrap'; opts.dest = argv[++i]; break;
      case '--rollback': opts.mode = 'rollback'; opts.dest = argv[++i]; break;
      case '--verify': opts.mode = 'verify'; opts.dest = argv[++i]; break;
      case '--preflight-sync': opts.mode = 'preflight-sync'; break;
      case '--record-status': opts.mode = 'record-status'; break;
      case '--read-status': opts.mode = 'read-status'; break;
      case '--status': opts.mode = 'status'; opts.dest = argv[++i]; break;
      case '--repo': opts.repo = argv[++i]; break;
      case '--dest': opts.dest = argv[++i]; break;
      case '--upstream-repo': opts.upstreamRepo = argv[++i]; break;
      case '--installer': opts.installer = argv[++i]; break;
      case '--reconcile': opts.reconcile = argv[++i]; break;
      case '--consent': opts.consent = true; break;
      case '--target-ref': opts.targetRef = argv[++i]; break;
      case '--cwd': opts.cwd = argv[++i]; break;
      case '--agent-dir': opts.agentDir = argv[++i]; break;
      case '--pi-package': opts.piPackage = argv[++i]; break;
      case '--trust': opts.trustMode = true; break;
      case '--untrusted': opts.trustMode = false; break;
      case '--json': opts.json = true; break;
      case '--phase': opts.phase = argv[++i]; break;
      case '--status-value': opts.status = argv[++i]; break;
      case '--state': opts.status = argv[++i]; break;
      case '--attempt-id': opts.attemptId = argv[++i]; break;
      case '--previous-head': opts.previousHead = argv[++i]; break;
      case '--intended-head': opts.intendedHead = argv[++i]; break;
      case '--actual-head': opts.actualHead = argv[++i]; break;
      case '--moved': opts.moved = argv[++i]; break;
      case '--skill-outcome': opts.skillOutcome = argv[++i]; break;
      case '--receipt-revision': opts.receiptRevision = argv[++i]; break;
      case '--scripts-phase': opts.scriptsPhase = argv[++i]; break;
      case '--cause': opts.cause = argv[++i]; break;
      case '--next-action': opts.nextAction = argv[++i]; break;
      case '--clear': opts.clear = true; break;
      case '--ack-held': {
        const kv = argv[++i] || '';
        const eq = kv.indexOf('=');
        if (eq <= 0) throw new SyncError('bad_args', `--ack-held expects <skill>=<sha256>, got: ${kv}`, 2);
        opts.ackHeld[kv.slice(0, eq)] = kv.slice(eq + 1);
        break;
      }
      case '--help':
      case '-h': opts.mode = 'help'; break;
      default:
        if (a.startsWith('-')) throw new SyncError('bad_args', `Unknown flag: ${a}`, 2);
        positional.push(a);
    }
  }
  if (!opts.dest && positional.length > 0 && ['bootstrap', 'rollback', 'verify', 'status', 'read-status', 'record-status'].includes(opts.mode)) {
    opts.dest = positional[0];
  }
  return opts;
}

function printHumanStatus(res) {
  console.log(`Managed Tortoise skills status — ${res.observation}`);
  console.log(`  dest:               ${res.dest}`);
  console.log(`  requested agentDir: ${res.requestedAgentDir}`);
  console.log(`  active agentDir:    ${res.activeAgentDir}${res.agentDirMismatch ? ' (MISMATCH!)' : ''}`);
  console.log(`  cwd:                ${res.cwd}`);
  console.log(`  source pin commit:  ${res.managedCommit || `ERROR (${res.pinError})`}`);
  console.log(`  installed receipt:  ${res.receiptCommit || 'none'}`);
  if (res.pendingSourceJournal) {
    console.log(`  source journal:     PENDING (${res.pendingSourceJournal.txId}, phase=${res.pendingSourceJournal.phase})`);
  }
  if (res.pendingJournal) {
    console.log(`  profile journal:    PENDING (${res.pendingJournal.txId}, phase=${res.pendingJournal.phase})`);
  }
  if (res.setupStatus) {
    console.log(`  setup status:       ${res.setupStatus.status} (moved=${res.setupStatus.moved}, skill=${res.setupStatus.skillOutcome}, scripts=${res.setupStatus.scriptsPhase})`);
    if (res.setupStatus.cause) console.log(`    cause:            ${res.setupStatus.cause}`);
    if (res.setupStatus.nextAction) console.log(`    next action:      ${res.setupStatus.nextAction}`);
  }
  const supKeys = Object.keys(res.suppressed || {});
  if (supKeys.length > 0) console.log(`  suppressed:         ${supKeys.join(', ')}`);
  if (res.holds.length > 0) {
    console.log(`  active holds:       ${res.holds.map((h) => `${h.skill} (${h.holdReason})`).join(', ')}`);
  }
  if (res.displaced.entries.length > 0) {
    console.log(`  retained displaced: ${res.displaced.entries.length} item(s), ${res.displaced.totalBytes} bytes`);
    for (const d of res.displaced.entries) {
      console.log(`    - ${d.path} (${d.bytes} B, reason=${d.reason})`);
    }
  }
  if (res.t3AntigravityLinks.length > 0) {
    console.log(`  T3 Antigravity links pointing to repo skills/:`);
    for (const l of res.t3AntigravityLinks) {
      console.log(`    - ${l.path} -> ${l.canonicalTarget} (updated=${l.updated || 'unknown'}, sha256=${l.sha256?.slice(0, 12) || 'unknown'})`);
    }
  }
  const l = res.loader;
  console.log(`  Pi selection (${l.skill}): ${l.selection} (pi=${l.piVersion || 'unavailable'})`);
  if (l.selection === 'selected') {
    console.log(`    selected path:    ${l.selectedCanonicalPath}`);
    console.log(`    version/sha256:   ${l.selectedVersion || 'unknown'} / ${l.selectedSha256 || 'unknown'}`);
    console.log(`    managed winner:   ${l.isManagedWinner ? 'yes' : 'no'}`);
    if (l.comparisonAction) console.log(`    compare action:   ${l.comparisonAction}`);
  } else if (l.reason) {
    console.log(`    reason:           ${l.reason}`);
  }
  if (l.unrepresentedInputs?.length > 0) {
    console.log(`    unrepresented:    ${l.unrepresentedInputs.join('; ')}`);
  }
}

async function main() {
  const opts = parseCli(process.argv.slice(2));
  if (!opts.mode || opts.mode === 'help') {
    console.log('Usage: sync-tortoise-skills.mjs --check|--sync <sha>|--rollback-source|--bootstrap <dest>|--rollback <dest>|--verify <dest>|--preflight-sync|--record-status|--read-status|--status <dest>');
    return;
  }

  let res;
  switch (opts.mode) {
    case 'check':
      res = { ok: true, commit: checkSource(path.resolve(opts.repo || DEFAULT_REPO_ROOT), opts).commit };
      break;
    case 'sync':
      res = await cmdSync(opts);
      break;
    case 'rollback-source':
      res = await cmdRollbackSource(opts);
      break;
    case 'bootstrap':
      if (!opts.dest) throw new SyncError('bad_args', '--bootstrap requires <DEST/skills>', 2);
      res = await cmdBootstrap(opts);
      break;
    case 'rollback':
      if (!opts.dest) throw new SyncError('bad_args', '--rollback requires <DEST/skills>', 2);
      res = await cmdRollback(opts);
      break;
    case 'verify':
      if (!opts.dest) throw new SyncError('bad_args', '--verify requires <DEST/skills>', 2);
      res = cmdVerify(opts);
      break;
    case 'preflight-sync':
      if (!opts.dest) throw new SyncError('bad_args', '--preflight-sync requires --dest <DEST/skills>', 2);
      res = cmdPreflightSync(opts);
      break;
    case 'record-status':
      if (!opts.dest) throw new SyncError('bad_args', '--record-status requires --dest <DEST/skills>', 2);
      res = cmdRecordStatus(opts);
      break;
    case 'read-status':
      if (!opts.dest) throw new SyncError('bad_args', '--read-status requires --dest <DEST/skills>', 2);
      res = cmdReadStatus(opts);
      break;
    case 'status':
      if (!opts.dest) throw new SyncError('bad_args', '--status requires <DEST/skills>', 2);
      res = await cmdStatus(opts);
      if (!opts.json) {
        printHumanStatus(res);
        return;
      }
      break;
    default:
      throw new SyncError('bad_args', `Unknown mode: ${opts.mode}`, 2);
  }

  console.log(JSON.stringify(res, null, opts.json ? 2 : 0));
}

const isEntrypoint = process.argv[1]
  && (realpathSafe(process.argv[1]) || path.resolve(process.argv[1]))
    === (realpathSafe(fileURLToPath(import.meta.url)) || fileURLToPath(import.meta.url));
if (isEntrypoint) {
  main().catch((err) => {
    const code = err instanceof SyncError ? err.code : 'unexpected_error';
    const exitCode = err instanceof SyncError ? err.exitCode : 1;
    console.error(`[sync-tortoise-skills] ERROR (${code}): ${err.message}`);
    process.exit(exitCode);
  });
}
