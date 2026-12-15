/**
 * check-untested-modules.test.mjs — CLI integration tests for
 * scripts/check-untested-modules.cjs (#4680)
 *
 * Runs the real CLI over temporary git repositories and asserts:
 * - conventional nested __tests__/<stem>.test|spec.<ext> resolution for .ts/.tsx
 * - legacy paths and full candidate precedence
 * - exactness negatives, exemptions, symlink aliasing, strict/--warn codes,
 *   JSON counts/details, and the preserved success summary after JSON
 * - mutation proof: removing the two new candidate lines fails matching tests
 *
 * Zero dependencies beyond Node built-ins and a local git binary.
 * Run: node scripts/check-untested-modules.test.mjs
 */

import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const TEST_DIR = path.dirname(fileURLToPath(import.meta.url));
const REAL_CLI = path.join(TEST_DIR, "check-untested-modules.cjs");
const CLI = process.env.CHECK_UNTESTED_MODULES_CLI || REAL_CLI;
const MUTATION_CHILD = process.env.CHECK_UNTESTED_MODULES_MUTATION_CHILD === "1";

let passed = 0;
let failed = 0;
const failures = [];

function test(name, fn) {
  try {
    fn();
    passed++;
    console.log(`  ✅ ${name}`);
  } catch (err) {
    failed++;
    failures.push(`${name}: ${err.message}`);
    console.log(`  ❌ ${name}: ${err.message}`);
  }
}

function section(name) {
  console.log(`\n${name}:`);
}

const MODULE_BODY = [
  "import { seed } from './dep';",
  "const prefix = 'x';",
  "",
  "export function run(input) {",
  "  const next = prefix + input;",
  "  return next;",
  "}",
  "",
].join("\n");

function git(repo, args) {
  const res = spawnSync("git", args, { cwd: repo, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
  if (res.status !== 0) {
    throw new Error(`git ${args.join(" ")} failed (status ${res.status}): ${res.stderr || res.stdout}`);
  }
  return res.stdout.trim();
}

function writeFile(repo, rel, content) {
  const full = path.join(repo, rel);
  fs.mkdirSync(path.dirname(full), { recursive: true });
  fs.writeFileSync(full, content, "utf8");
}

function makeFixture({ files = {}, symlinks = {} }, fn) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "check-untested-modules-test-"));
  try {
    const repo = path.join(root, "repo");
    fs.mkdirSync(repo, { recursive: true });
    git(repo, ["init", "-q", "-b", "main"]);
    git(repo, ["config", "user.email", "test@example.invalid"]);
    git(repo, ["config", "user.name", "test"]);
    writeFile(repo, "README.md", "base\n");
    git(repo, ["add", "README.md"]);
    git(repo, ["commit", "-q", "-m", "base"]);
    git(repo, ["checkout", "-q", "-b", "feat"]);
    for (const [rel, content] of Object.entries(files)) writeFile(repo, rel, content);
    for (const [rel, target] of Object.entries(symlinks)) {
      const full = path.join(repo, rel);
      fs.mkdirSync(path.dirname(full), { recursive: true });
      fs.symlinkSync(target, full);
    }
    git(repo, ["add", "-A"]);
    git(repo, ["commit", "-q", "-m", "feat"]);
    return fn(repo);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
}

function runCli(cliPath, args) {
  return spawnSync(process.execPath, [cliPath, ...args], {
    encoding: "utf8",
    stdio: ["ignore", "pipe", "pipe"],
    env: process.env,
  });
}

function parseJsonPrefix(stdout) {
  let depth = 0;
  let inStr = false;
  let esc = false;
  let start = -1;
  for (let i = 0; i < stdout.length; i++) {
    const ch = stdout[i];
    if (inStr) {
      if (esc) esc = false;
      else if (ch === "\\") esc = true;
      else if (ch === '"') inStr = false;
      continue;
    }
    if (ch === '"') {
      inStr = true;
      continue;
    }
    if (ch === "{") {
      if (depth === 0) start = i;
      depth++;
    } else if (ch === "}") {
      depth--;
      if (depth === 0 && start >= 0) {
        const json = JSON.parse(stdout.slice(start, i + 1));
        return { json, tail: stdout.slice(i + 1) };
      }
    }
  }
  throw new Error(`no JSON object found in stdout: ${stdout}`);
}

function byFile(a, b) {
  return a.file < b.file ? -1 : a.file > b.file ? 1 : 0;
}

function jsonRun(repo, extra = [], cliPath = CLI) {
  const res = runCli(cliPath, ["--repo", repo, "--base-branch", "main", "--json", ...extra]);
  const { json, tail } = parseJsonPrefix(res.stdout);
  return { status: res.status, json, tail, stderr: res.stderr, stdout: res.stdout };
}

function nestedPositivesFixture() {
  return {
    files: {
      "src/a.ts": MODULE_BODY,
      "src/__tests__/a.test.ts": "export const ok = true;\n",
      "src/b.ts": MODULE_BODY,
      "src/__tests__/b.spec.ts": "export const ok = true;\n",
      "src/c.tsx": MODULE_BODY,
      "src/__tests__/c.test.tsx": "export const ok = true;\n",
      "src/d.tsx": MODULE_BODY,
      "src/__tests__/d.spec.tsx": "export const ok = true;\n",
    },
  };
}

function oldLegacyFixture() {
  return {
    files: {
      "old/sibling.ts": MODULE_BODY,
      "old/sibling.test.ts": "export const ok = true;\n",
      "old/sibling-spec.tsx": MODULE_BODY,
      "old/sibling-spec.spec.tsx": "export const ok = true;\n",
      "old/bare.ts": MODULE_BODY,
      "old/__tests__/bare.ts": "export const ok = true;\n",
    },
  };
}

function fullChainFixture() {
  return {
    files: {
      "chain1.ts": MODULE_BODY,
      "chain1.test.ts": "export const ok = true;\n",
      "chain1.spec.ts": "export const ok = true;\n",
      "__tests__/chain1.ts": "export const ok = true;\n",
      "__tests__/chain1.test.ts": "export const ok = true;\n",
      "__tests__/chain1.spec.ts": "export const ok = true;\n",

      "chain2.tsx": MODULE_BODY,
      "chain2.spec.tsx": "export const ok = true;\n",
      "__tests__/chain2.tsx": "export const ok = true;\n",
      "__tests__/chain2.test.tsx": "export const ok = true;\n",
      "__tests__/chain2.spec.tsx": "export const ok = true;\n",

      "chain3.ts": MODULE_BODY,
      "__tests__/chain3.ts": "export const ok = true;\n",
      "__tests__/chain3.test.ts": "export const ok = true;\n",
      "__tests__/chain3.spec.ts": "export const ok = true;\n",

      "chain4.tsx": MODULE_BODY,
      "__tests__/chain4.test.tsx": "export const ok = true;\n",
      "__tests__/chain4.spec.tsx": "export const ok = true;\n",

      "chain5.ts": MODULE_BODY,
      "__tests__/chain5.spec.ts": "export const ok = true;\n",
    },
  };
}

section("check-untested-modules CLI");

test("nested __tests__ positives resolve for ts/tsx test/spec and preserve success JSON + summary", () => {
  makeFixture(nestedPositivesFixture(), (repo) => {
    const strict = jsonRun(repo);
    assert.equal(strict.status, 0);
    assert.equal(strict.json.new_files, 8);
    assert.equal(strict.json.tested, 4);
    assert.equal(strict.json.untested, 0);
    assert.equal(strict.json.exempt, 0);
    assert.deepEqual(strict.json.details.tested.slice().sort(byFile), [
      { file: "src/a.ts", test_file: "src/__tests__/a.test.ts" },
      { file: "src/b.ts", test_file: "src/__tests__/b.spec.ts" },
      { file: "src/c.tsx", test_file: "src/__tests__/c.test.tsx" },
      { file: "src/d.tsx", test_file: "src/__tests__/d.spec.tsx" },
    ]);
    assert.deepEqual(strict.json.details.untested, []);
    assert.deepEqual(strict.json.details.exempt, []);
    assert.match(strict.tail, /✅ All 4 new module\(s\) have test files\./);
    assert.equal(strict.stderr.trim(), "");

    const warn = jsonRun(repo, ["--warn"]);
    assert.equal(warn.status, 0);
    assert.equal(warn.json.tested, 4);
    assert.match(warn.tail, /✅ All 4 new module\(s\) have test files\./);
  });
});

test("old legacy paths resolve (sibling test, sibling spec, bare __tests__)", () => {
  makeFixture(oldLegacyFixture(), (repo) => {
    const res = jsonRun(repo);
    assert.equal(res.status, 0);
    assert.equal(res.json.new_files, 6);
    assert.equal(res.json.tested, 3);
    assert.equal(res.json.untested, 0);
    assert.equal(res.json.exempt, 0);
    assert.deepEqual(res.json.details.tested.slice().sort(byFile), [
      { file: "old/bare.ts", test_file: "old/__tests__/bare.ts" },
      { file: "old/sibling-spec.tsx", test_file: "old/sibling-spec.spec.tsx" },
      { file: "old/sibling.ts", test_file: "old/sibling.test.ts" },
    ]);
    assert.match(res.tail, /✅ All 3 new module\(s\) have test files\./);
  });
});

test("full candidate precedence chain resolves exactly", () => {
  makeFixture(fullChainFixture(), (repo) => {
    const res = jsonRun(repo);
    assert.equal(res.status, 0);
    assert.equal(res.json.new_files, 20);
    assert.equal(res.json.tested, 5);
    assert.equal(res.json.untested, 0);
    assert.equal(res.json.exempt, 0);
    assert.deepEqual(res.json.details.tested.slice().sort(byFile), [
      { file: "chain1.ts", test_file: "chain1.test.ts" },
      { file: "chain2.tsx", test_file: "chain2.spec.tsx" },
      { file: "chain3.ts", test_file: "__tests__/chain3.ts" },
      { file: "chain4.tsx", test_file: "__tests__/chain4.test.tsx" },
      { file: "chain5.ts", test_file: "__tests__/chain5.spec.ts" },
    ]);
    assert.match(res.tail, /✅ All 5 new module\(s\) have test files\./);
  });
});

test("mixed fixture reports exact tested/untested/exempt details and strict/warn codes", () => {
  const files = {
    "mixed/ok.ts": MODULE_BODY,
    "mixed/__tests__/ok.test.ts": "export const ok = true;\n",
    "mixed/mismatch-ts.ts": MODULE_BODY,
    "mixed/__tests__/mismatch-ts.test.tsx": "export const ok = true;\n",
    "mixed/mismatch-tsx.tsx": MODULE_BODY,
    "mixed/__tests__/mismatch-tsx.test.ts": "export const ok = true;\n",
    "mixed/unrelated.ts": MODULE_BODY,
    "mixed/__tests__/unrelated-extra.test.ts": "export const ok = true;\n",
    "mixed/shared-a.ts": MODULE_BODY,
    "mixed/shared-b.ts": MODULE_BODY,
    "mixed/__tests__/all.test.ts": "export const ok = true;\n",
    "mixed/subtree.ts": MODULE_BODY,
    "other/__tests__/subtree.test.ts": "export const ok = true;\n",
    "mixed/orphan.ts": MODULE_BODY,
    "mixed/types-only.ts": "export type Only = string;\n",
    "config/settings.ts": MODULE_BODY,
    "config/with-nested.ts": MODULE_BODY,
    "config/__tests__/with-nested.test.ts": "export const ok = true;\n",
    "mixed/barrel.ts": "export { seed } from './dep';\nexport const value = 1;\n",
    "mixed/no-logic.ts": "const x = 1;\nexport { x };\n",
  };
  makeFixture({ files }, (repo) => {
    const expectedUntested = [
      "mixed/mismatch-ts.ts",
      "mixed/mismatch-tsx.tsx",
      "mixed/orphan.ts",
      "mixed/shared-a.ts",
      "mixed/shared-b.ts",
      "mixed/subtree.ts",
      "mixed/unrelated.ts",
    ];
    const expectedExempt = [
      { file: "config/settings.ts", reason: "config/constants/i18n" },
      { file: "config/with-nested.ts", reason: "config/constants/i18n" },
      { file: "mixed/barrel.ts", reason: "pure re-export barrel" },
      { file: "mixed/no-logic.ts", reason: "no executable logic" },
      { file: "mixed/types-only.ts", reason: "type-only file" },
    ];

    const strict = jsonRun(repo);
    assert.equal(strict.status, 1);
    assert.equal(strict.json.new_files, 20);
    assert.equal(strict.json.tested, 1);
    assert.equal(strict.json.untested, 7);
    assert.equal(strict.json.exempt, 5);
    assert.deepEqual(strict.json.details.tested, [
      { file: "mixed/ok.ts", test_file: "mixed/__tests__/ok.test.ts" },
    ]);
    assert.deepEqual(
      strict.json.details.untested.slice().sort(byFile).map((u) => u.file),
      expectedUntested,
    );
    assert.deepEqual(strict.json.details.exempt.slice().sort(byFile), expectedExempt);
    assert.equal(strict.tail.trim(), "");
    assert.match(strict.stderr, /❌ BLOCK — 7 new module\(s\) without tests:/);
    for (const file of expectedUntested) assert.match(strict.stderr, new RegExp(file.replace(/[.]/g, "\\.")));

    // Exempt module with a matching nested test must stay out of tested/untested.
    assert.ok(!strict.json.details.tested.some((t) => t.file === "config/with-nested.ts"));
    assert.ok(!strict.json.details.untested.some((t) => t.file === "config/with-nested.ts"));

    const warn = jsonRun(repo, ["--warn"]);
    assert.equal(warn.status, 0);
    assert.equal(warn.json.new_files, 20);
    assert.equal(warn.json.tested, 1);
    assert.equal(warn.json.untested, 7);
    assert.equal(warn.json.exempt, 5);
    assert.equal(warn.tail.trim(), "");
    assert.match(warn.stderr, /⚠️ WARN — 7 new module\(s\) without tests:/);
  });
});

test("symlink alias is skipped while real target is checked", () => {
  makeFixture(
    {
      files: {
        "src/real-tested.ts": MODULE_BODY,
        "src/__tests__/real-tested.test.ts": "export const ok = true;\n",
        "src/real-untested.ts": MODULE_BODY,
      },
      symlinks: {
        "extensions/alias-tested.ts": "../src/real-tested.ts",
        "extensions/alias-untested.ts": "../src/real-untested.ts",
      },
    },
    (repo) => {
      const res = jsonRun(repo);
      assert.equal(res.status, 1);
      assert.equal(res.json.new_files, 5);
      assert.equal(res.json.tested, 1);
      assert.equal(res.json.untested, 1);
      assert.equal(res.json.exempt, 0);
      assert.deepEqual(res.json.details.tested, [
        { file: "src/real-tested.ts", test_file: "src/__tests__/real-tested.test.ts" },
      ]);
      assert.deepEqual(res.json.details.untested, [{ file: "src/real-untested.ts" }]);
      const allPaths = JSON.stringify(res.json.details);
      assert.ok(!allPaths.includes("extensions/alias-tested.ts"));
      assert.ok(!allPaths.includes("extensions/alias-untested.ts"));
    },
  );
});

if (!MUTATION_CHILD) {
  test("mutation proof: removing the two new candidates fails matching nested tests and keeps legacy paths passing", () => {
    const newTestLine = "path.join(dir, '__tests__', base.replace(/\\.(ts|tsx)$/, '.test.$1')),";
    const newSpecLine = "path.join(dir, '__tests__', base.replace(/\\.(ts|tsx)$/, '.spec.$1')),";
    const oldLines = [
      "path.join(dir, base.replace(/\\.(ts|tsx)$/, '.test.$1')),",
      "path.join(dir, base.replace(/\\.(ts|tsx)$/, '.spec.$1')),",
      "path.join(dir, '__tests__', base),",
    ];
    const source = fs.readFileSync(REAL_CLI, "utf8");
    const lines = source.split("\n");
    const idxTest = lines.findIndex((line) => line.trim() === newTestLine);
    const idxSpec = lines.findIndex((line) => line.trim() === newSpecLine);
    assert.notEqual(idxTest, -1, "missing nested .test candidate line in source");
    assert.notEqual(idxSpec, -1, "missing nested .spec candidate line in source");
    assert.notEqual(idxTest, idxSpec);
    assert.equal(lines.filter((line) => line.trim() === newTestLine).length, 1);
    assert.equal(lines.filter((line) => line.trim() === newSpecLine).length, 1);
    for (const oldLine of oldLines) {
      assert.equal(lines.filter((line) => line.trim() === oldLine).length, 1, `missing/duplicated legacy candidate: ${oldLine}`);
    }

    const mutantLines = lines.filter((_, i) => i !== idxTest && i !== idxSpec);
    assert.equal(lines.length - mutantLines.length, 2);
    const mutant = mutantLines.join("\n");
    for (const oldLine of oldLines) assert.ok(mutant.includes(oldLine), "mutant must retain legacy candidates");
    assert.ok(!mutant.includes(newTestLine), "mutant must remove nested .test candidate");
    assert.ok(!mutant.includes(newSpecLine), "mutant must remove nested .spec candidate");

    const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), "check-untested-modules-mutant-"));
    try {
      const mutantPath = path.join(tempRoot, "check-untested-modules.cjs");
      fs.writeFileSync(mutantPath, mutant, "utf8");

      makeFixture(nestedPositivesFixture(), (repo) => {
        const nested = jsonRun(repo, [], mutantPath);
        assert.equal(nested.status, 1);
        assert.equal(nested.json.new_files, 8);
        assert.equal(nested.json.tested, 0);
        assert.equal(nested.json.untested, 4);
        assert.deepEqual(
          nested.json.details.untested.slice().sort(byFile).map((u) => u.file),
          ["src/a.ts", "src/b.ts", "src/c.tsx", "src/d.tsx"],
        );
      });

      makeFixture(oldLegacyFixture(), (repo) => {
        const legacy = jsonRun(repo, [], mutantPath);
        assert.equal(legacy.status, 0);
        assert.equal(legacy.json.tested, 3);
        assert.equal(legacy.json.untested, 0);
      });

      const child = spawnSync(process.execPath, [fileURLToPath(import.meta.url)], {
        encoding: "utf8",
        stdio: ["ignore", "pipe", "pipe"],
        env: {
          ...process.env,
          CHECK_UNTESTED_MODULES_CLI: mutantPath,
          CHECK_UNTESTED_MODULES_MUTATION_CHILD: "1",
        },
      });
      assert.notEqual(child.status, 0, "child suite against mutant must exit non-zero");
      assert.match(child.stdout, /✅ old legacy paths resolve/, "legacy assertions must still pass against mutant");
      assert.match(child.stdout, /❌ nested __tests__ positives/, "nested positives must fail against mutant");
      assert.match(child.stdout, /❌ full candidate precedence chain/, "nested precedence must fail against mutant");
    } finally {
      fs.rmSync(tempRoot, { recursive: true, force: true });
    }
  });
}

console.log(`\ncheck-untested-modules.test.mjs: ${passed} passed, ${failed} failed`);
if (failed > 0) {
  console.log("Failures:");
  for (const f of failures) console.log(`  - ${f}`);
  process.exit(1);
}
