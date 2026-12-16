/**
 * shared/test-disposable-home.ts — TEST-ONLY side-effect isolation for the
 * extension suites (#1868 incident, comment 7736778864).
 *
 * Import this LITERALLY FIRST, before any module that captures the home
 * directory at load: `review-enforcer`'s `NEUTRAL_GH_SHIM_DIR` and
 * `sequence-enforcer`'s `BRIDGE_DIR` both resolve from `os.homedir()` at module
 * evaluation. A prior run of the composed #1868 regression reused the real
 * account home, so the shared neutral `~/.pi/agent/shims/gh` symlink was
 * temporarily replaced by a test fixture. This module redirects every
 * home/config/state/tmp path into a mkdtemp root and strips live shim/lane paths
 * and overrides from the environment BEFORE those captures happen, then removes
 * the root synchronously on exit / error / signal.
 *
 * NEVER import this from production code.
 */
import * as fs from "node:fs";
import * as os from "node:os";
import { delimiter, join } from "node:path";

export const DISPOSABLE_MARKER_ENV = "PI_TEST_DISPOSABLE_ROOT";

export interface DisposableHomePaths {
  root: string;
  home: string;
  agentDir: string;
  neutralShimDir: string;
}

function isOurs(candidate: string | undefined): candidate is string {
  if (!candidate) return false;
  const base = candidate.replace(/[\\/]+$/, "").split(/[\\/]/).pop() ?? "";
  if (!base.startsWith("pi-test-home-")) return false;
  try {
    return fs.statSync(candidate).isDirectory();
  } catch {
    return false;
  }
}

function pathsFor(root: string): DisposableHomePaths {
  const home = join(root, "home");
  const agentDir = join(home, ".pi", "agent");
  return { root, home, agentDir, neutralShimDir: join(agentDir, "shims") };
}

let paths: DisposableHomePaths;
const inheritedRoot = process.env[DISPOSABLE_MARKER_ENV];

if (isOurs(inheritedRoot)) {
  // A child process that imported this module under a parent's disposable env
  // reuses that root instead of nesting a second disposable tree.
  paths = pathsFor(inheritedRoot);
} else {
  const realHome = (() => {
    try {
      return os.homedir();
    } catch {
      return process.env.HOME ?? "";
    }
  })();
  const baseTmp = (() => {
    try {
      return os.tmpdir();
    } catch {
      return "/tmp";
    }
  })();
  const root = fs.mkdtempSync(join(baseTmp, "pi-test-home-"));
  paths = pathsFor(root);
  for (const d of [
    paths.home,
    join(paths.home, ".config"),
    join(paths.home, ".local", "share"),
    join(paths.home, ".cache"),
    join(paths.home, ".local", "state"),
    paths.agentDir,
    join(root, "tmp"),
    join(root, "run"),
  ]) {
    fs.mkdirSync(d, { recursive: true });
  }

  process.env[DISPOSABLE_MARKER_ENV] = root;
  process.env.PI_TEST_DISPOSABLE_HOME = paths.home;
  process.env.HOME = paths.home;
  process.env.USERPROFILE = paths.home;
  process.env.HOMEDRIVE = "";
  process.env.HOMEPATH = paths.home;
  process.env.APPDATA = join(paths.home, ".config");
  process.env.LOCALAPPDATA = join(paths.home, ".local", "share");
  process.env.XDG_CONFIG_HOME = join(paths.home, ".config");
  process.env.XDG_DATA_HOME = join(paths.home, ".local", "share");
  process.env.XDG_CACHE_HOME = join(paths.home, ".cache");
  process.env.XDG_STATE_HOME = join(paths.home, ".local", "state");
  process.env.XDG_RUNTIME_DIR = join(root, "run");
  process.env.TMPDIR = join(root, "tmp");
  process.env.TEMP = join(root, "tmp");
  process.env.TMP = join(root, "tmp");
  process.env.PI_CODING_AGENT_DIR = paths.agentDir;
  process.env.NODE_ENV = "test";

  // Drop live shim / quota-layer entries from PATH (subprocesses inherit PATH).
  const liveDirs = new Set<string>();
  if (realHome) {
    liveDirs.add(join(realHome, ".pi", "agent", "shims"));
    liveDirs.add(join(realHome, "orchestrator", "gh-limit"));
    liveDirs.add(join(realHome, "orchestrator", "gh-rest"));
  }
  const liveO = process.env.O;
  if (liveO) {
    liveDirs.add(join(liveO, "gh-limit"));
    liveDirs.add(join(liveO, "gh-rest"));
  }
  const inheritedShim = process.env.AGENT_GH_SHIM_DIR;
  if (inheritedShim) liveDirs.add(inheritedShim);
  const kept = (process.env.PATH ?? "")
    .split(delimiter)
    .filter((seg) => {
      if (!seg) return false;
      const norm = seg.replace(/[\\/]+$/, "");
      if (liveDirs.has(norm)) return false;
      if (/[\\/]\.pi[\\/]agent[\\/]shims([\\/]|$)/.test(norm)) return false;
      if (/[\\/]gh-(limit|rest)([\\/]|$)/.test(norm)) return false;
      return true;
    });
  process.env.PATH = kept.length > 0 ? kept.join(delimiter) : "/usr/local/bin:/usr/bin:/bin";

  // Clear inherited lane/gate/shim overrides so each test sets what it means.
  for (const key of Object.keys(process.env)) {
    if (key.startsWith("PARALLEL_CHECK_")) delete process.env[key];
  }
  for (const key of [
    "AGENT_GH_SHIM_DIR",
    "AGENT_GH_LIMIT_DIR",
    "AGENT_GH_SHIM",
    "AGENT_GH_LIMIT",
    "O",
    "PI_ENFORCER_MODE",
    "AGENT_SEQUENCE_MODE",
    "ELDATO_SEQUENCE_MODE",
    "AGENT_SKIP_REVIEW_GATE",
    "ELDATO_SKIP_REVIEW_GATE",
    "AGENT_ADMIN_MERGE_OVERRIDE",
    "ELDATO_ADMIN_MERGE_OVERRIDE",
    "AGENT_ALLOW_MAIN_EDITS",
    "ELDATO_ALLOW_MAIN_EDITS",
    "KIND",
    "PI_MODE",
    "TASK_HEARTBEAT",
  ]) {
    delete process.env[key];
  }

  let cleaned = false;
  const cleanup = () => {
    if (cleaned) return;
    cleaned = true;
    try {
      fs.rmSync(root, { recursive: true, force: true });
    } catch {
      /* best-effort */
    }
  };
  process.on("exit", cleanup);
  process.once("SIGINT", () => {
    cleanup();
    process.exit(130);
  });
  process.once("SIGTERM", () => {
    cleanup();
    process.exit(143);
  });
}

export const DISPOSABLE_PATHS: DisposableHomePaths = paths;

/**
 * Guard: every synthetic path is in force and derived from our disposable
 * root. Call before the first operation that could materialize a shim; the
 * suite-specific guard additionally asserts the module's import-time capture
 * (`NEUTRAL_GH_SHIM_DIR`, `BRIDGE_DIR`) equals the synthetic value.
 */
export function assertDisposableHome(label = "test suite"): DisposableHomePaths {
  const p = DISPOSABLE_PATHS;
  const fail = (what: string): never => {
    throw new Error(`[${label}] disposable-home isolation FAILED: ${what}`);
  };
  if (!isOurs(process.env[DISPOSABLE_MARKER_ENV])) fail("disposable root marker missing");
  if (process.env.HOME !== p.home) fail(`HOME is not synthetic (${String(process.env.HOME)})`);
  if (process.env.USERPROFILE !== p.home) fail("USERPROFILE is not synthetic");
  if (process.env.PI_CODING_AGENT_DIR !== p.agentDir) fail("PI_CODING_AGENT_DIR is not synthetic");
  if (process.env.XDG_CONFIG_HOME !== join(p.home, ".config")) fail("XDG_CONFIG_HOME is not synthetic");
  if (process.env.XDG_DATA_HOME !== join(p.home, ".local", "share")) fail("XDG_DATA_HOME is not synthetic");
  if (process.env.XDG_CACHE_HOME !== join(p.home, ".cache")) fail("XDG_CACHE_HOME is not synthetic");
  if (process.env.XDG_STATE_HOME !== join(p.home, ".local", "state")) fail("XDG_STATE_HOME is not synthetic");
  if (process.env.TMPDIR !== join(p.root, "tmp")) fail("TMPDIR is not synthetic");
  if (!p.home.startsWith(p.root) || !p.agentDir.startsWith(p.root)) fail("paths are not under the disposable root");
  const path = process.env.PATH ?? "";
  for (const seg of path.split(delimiter)) {
    if (/(^|[\\/])\.pi[\\/]agent[\\/]shims([\\/]|$)/.test(seg) || /[\\/]gh-(limit|rest)([\\/]|$)/.test(seg)) {
      fail(`PATH still carries a live shim entry: ${seg}`);
    }
  }
  for (const k of ["AGENT_GH_SHIM_DIR", "AGENT_GH_LIMIT_DIR", "O"]) {
    if (process.env[k]) fail(`${k} is inherited (should be unset at load)`);
  }
  return p;
}
