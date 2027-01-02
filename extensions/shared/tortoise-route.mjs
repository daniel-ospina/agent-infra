/**
 * Repo-scoped Tortoise graph routing (#5127).
 *
 * A repo declares its graph in `.tortoise.json` (Tortoise's secret-less project
 * routing convention). This module is the ONE JS reader of that file for
 * agent-infra's own clients: the mcp-client extension and the REST research
 * client. `agent-infra` is pinned to the dedicated `Agent Infra` graph and
 * fails CLOSED on a missing, malformed or conflicting route — it never falls
 * back to the workspace default graph.
 *
 * Python's farmed graph client (`scripts/tortoise_graph_client.py`) mirrors
 * this contract because that file is farmed flat to ~/.pi/agent/scripts with no
 * sibling module; tests/tortoise-graph-client/. Keep the two in step.
 */
import fs from "node:fs";
import path from "node:path";

export const AGENT_INFRA_GRAPH = "g_21f41bcd658a4886b6f4ba7939";
export const HOSTED_TORTOISE_URL = "https://api.premiselabs.co/mcp/";
export const HEADER_ORG = "X-Tortoise-Org";
export const HEADER_WRITE_GRAPH = "X-Tortoise-Write-Graph";
export const HEADER_READ_GRAPHS = "X-Tortoise-Read-Graphs";
export const WRITE_GRAPH_NONE = "__none__";
export const READ_GRAPHS_NONE = "__none__";
export const AGENT_INFRA_KEY_ENV = "TORTOISE_AGENT_INFRA_API_KEY";

/** Tortoise project_routing.GRAPH_ARGUMENT_EXCLUDED (#9340) — these never take `graph`. */
export const GRAPH_ARGUMENT_EXCLUDED = new Set([
  "configure_workspace_source",
  "list_workspace_sources",
]);

/** Tortoise project_routing.GRAPH_WRITE_TOOL_NAMES — write tier vs read tier. */
export const GRAPH_WRITE_TOOL_NAMES = new Set([
  "tortoise_ingest", "tortoise_write_tool", "tortoise_admin_tool",
  "create_entity", "link_entities", "link_evidence", "link_provenance",
  "annotate_evidence", "update_entity", "retract_entity", "supersede_entity",
  "delete_entity", "manage_choices", "adjust_relevance", "conclude_decision",
  "register_source", "capture_session", "configure_workspace_source",
  "set_source_trust",
]);

const DISPATCHER_TOOLS = new Set([
  "tortoise_read_tool", "tortoise_write_tool", "tortoise_admin_tool",
]);

const ALLOWED_ROUTING_KEYS = new Set(["org", "write_graph", "read_graphs"]);
const MAX_ROUTING_BYTES = 64 * 1024;
const MAX_GIT_FILE_BYTES = 8192;

function safeText(value) {
  if (typeof value !== "string" || value.length === 0) return false;
  for (let i = 0; i < value.length; i++) {
    const code = value.charCodeAt(i);
    if (code < 0x20 || code > 0x7e) return false;
  }
  return true;
}

function reservedHeaderValue(value) {
  return value.includes(",") || value === "*" || value === WRITE_GRAPH_NONE || value === READ_GRAPHS_NONE;
}

function readSmallFile(file, maxBytes) {
  try {
    const st = fs.lstatSync(file);
    if (st.isSymbolicLink() || !st.isFile() || st.size > maxBytes) return null;
    return fs.readFileSync(file, "utf8");
  } catch {
    return null;
  }
}

/**
 * Nearest checkout root and, for a linked worktree, its main checkout root.
 * Mirrors Tortoise project_routing.checkout_roots (no symlinked `.git`).
 */
export function findCheckoutRoots(startDir) {
  const roots = [];
  let base;
  try {
    base = path.resolve(startDir || process.cwd());
  } catch {
    return roots;
  }
  let dir = base;
  while (true) {
    const marker = path.join(dir, ".git");
    let st;
    try {
      st = fs.lstatSync(marker);
    } catch {
      st = null;
    }
    if (st && !st.isSymbolicLink()) {
      if (st.isDirectory()) {
        roots.push(dir);
        return roots;
      }
      if (st.isFile()) {
        roots.push(dir);
        const raw = readSmallFile(marker, MAX_GIT_FILE_BYTES);
        const m = raw && /^gitdir: (.+)$/m.exec(raw);
        if (m) {
          try {
            const gitDir = path.resolve(dir, m[1].trim());
            const commonRaw = readSmallFile(path.join(gitDir, "commondir"), MAX_GIT_FILE_BYTES);
            if (commonRaw) {
              const commonDir = path.resolve(gitDir, commonRaw.trim());
              if (path.basename(commonDir) === ".git" && path.dirname(gitDir) === path.join(commonDir, "worktrees")) {
                const mainRoot = path.dirname(commonDir);
                if (fs.existsSync(path.join(mainRoot, ".git"))) {
                  if (!roots.includes(mainRoot)) roots.push(mainRoot);
                }
              }
            }
          } catch {
            /* unreadable worktree metadata: keep the nearest root only */
          }
        }
        return roots;
      }
    }
    const parent = path.dirname(dir);
    if (parent === dir) return roots;
    dir = parent;
  }
}

export function isAgentInfraRoot(root) {
  try {
    const pkg = JSON.parse(fs.readFileSync(path.join(root, "package.json"), "utf8"));
    return !!pkg && pkg.name === "agent-infra";
  } catch {
    return false;
  }
}

function parseRoutingObject(data) {
  if (!data || typeof data !== "object" || Array.isArray(data)) {
    return { error: "top-level JSON must be an object" };
  }
  const unknown = Object.keys(data).filter((k) => !ALLOWED_ROUTING_KEYS.has(k));
  let org = null;
  if (Object.prototype.hasOwnProperty.call(data, "org")) {
    const raw = data.org;
    if (typeof raw !== "string" || !raw.trim() || !safeText(raw.trim()) || reservedHeaderValue(raw.trim())) {
      return { error: "'org' must be a non-empty plain-ASCII single-line string without commas or reserved values" };
    }
    org = raw.trim();
  }
  let writeGraphPresent = false;
  let writeGraph = null;
  let readOnly = false;
  if (Object.prototype.hasOwnProperty.call(data, "write_graph")) {
    writeGraphPresent = true;
    const raw = data.write_graph;
    if (raw === null) {
      writeGraph = null;
      readOnly = true;
    } else if (
      typeof raw === "string" &&
      raw.trim() &&
      !reservedHeaderValue(raw.trim()) &&
      safeText(raw.trim())
    ) {
      writeGraph = raw.trim();
    } else {
      return { error: "'write_graph' must be a non-empty plain-ASCII single-line graph id or null" };
    }
  }
  let readGraphsPresent = false;
  let readGraphs = [];
  if (Object.prototype.hasOwnProperty.call(data, "read_graphs")) {
    readGraphsPresent = true;
    const raw = data.read_graphs;
    if (raw === "*") {
      readGraphs = ["*"];
    } else if (Array.isArray(raw)) {
      const normalized = [];
      for (const item of raw) {
        if (typeof item !== "string" || !item.trim() || !safeText(item) || reservedHeaderValue(item.trim())) {
          return { error: "'read_graphs' entries must be non-empty plain-ASCII graph ids without commas or reserved values" };
        }
        const value = item.trim();
        if (!normalized.includes(value)) normalized.push(value);
      }
      readGraphs = normalized;
    } else {
      return { error: "'read_graphs' must be a list of graph ids or \"*\"" };
    }
  }
  return {
    unknown,
    org,
    writeGraphPresent,
    writeGraph,
    readOnly,
    readGraphsPresent,
    readGraphs,
  };
}

/**
 * Resolve the repo-scoped Tortoise route for a caller directory.
 *
 * Returns one of:
 *   { kind: "none" }                          unrelated checkout, no route file
 *   { kind: "route", identity, repoRoot, ... } validated route
 *   { kind: "error", identity, repoRoot, reason } fail-closed refusal
 */
export function resolveTortoiseRoute(startDir) {
  let base;
  try {
    base = path.resolve(startDir || process.cwd());
  } catch (err) {
    return { kind: "error", identity: "generic", repoRoot: null, reason: `cannot resolve caller cwd: ${String((err && err.message) || err)}` };
  }
  const roots = findCheckoutRoots(base);
  const repoRoot = roots[0] || base;
  const identity = isAgentInfraRoot(repoRoot) ? "agent-infra" : "generic";
  const searchDirs = [];
  for (const d of [base, ...roots]) {
    if (!searchDirs.includes(d)) searchDirs.push(d);
  }

  let routeFile = null;
  let raw = null;
  let fileError = null;
  for (const dir of searchDirs) {
    const candidate = path.join(dir, ".tortoise.json");
    let st;
    try {
      st = fs.lstatSync(candidate);
    } catch (err) {
      if (err && err.code === "ENOENT") continue;
      fileError = `cannot inspect ${candidate}`;
      routeFile = candidate;
      break;
    }
    routeFile = candidate;
    if (st.isSymbolicLink()) { fileError = `symlinked .tortoise.json refused (${candidate})`; break; }
    if (!st.isFile()) { fileError = `not a regular file (${candidate})`; break; }
    if (st.size > MAX_ROUTING_BYTES) { fileError = `file exceeds ${MAX_ROUTING_BYTES} bytes (${candidate})`; break; }
    try { raw = fs.readFileSync(candidate, "utf8"); } catch { fileError = `cannot read ${candidate}`; }
    break;
  }

  if (fileError) {
    return { kind: "error", identity, repoRoot, routeFile, reason: fileError };
  }
  if (raw === null) {
    if (identity === "agent-infra") {
      return {
        kind: "error",
        identity,
        repoRoot,
        routeFile,
        reason: `agent-infra checkout ${repoRoot} has no .tortoise.json — refusing to use the workspace default graph`,
      };
    }
    return { kind: "none", identity, repoRoot };
  }

  let data;
  try {
    data = JSON.parse(raw);
  } catch {
    return { kind: "error", identity, repoRoot, routeFile, reason: `malformed JSON in ${routeFile} — ignoring route` };
  }
  const parsed = parseRoutingObject(data);
  if (parsed.error) {
    return { kind: "error", identity, repoRoot, routeFile, reason: `${parsed.error} in ${routeFile}` };
  }
  if (identity === "agent-infra" && parsed.unknown.length > 0) {
    return {
      kind: "error",
      identity,
      repoRoot,
      routeFile,
      reason: `forbidden key(s) ${parsed.unknown.join(", ")} in ${routeFile} — .tortoise.json may only declare org, write_graph and read_graphs`,
    };
  }
  if (identity === "agent-infra") {
    const read = parsed.readGraphsPresent ? parsed.readGraphs : [];
    const singleRead = parsed.readGraphsPresent && read.length === 1 && read[0] === AGENT_INFRA_GRAPH;
    if (!parsed.writeGraphPresent || parsed.writeGraph !== AGENT_INFRA_GRAPH || !singleRead) {
      return {
        kind: "error",
        identity,
        repoRoot,
        routeFile,
        reason:
          `agent-infra route in ${routeFile} must pin write_graph and read_graphs to ` +
          `${AGENT_INFRA_GRAPH} (got write_graph=${JSON.stringify(parsed.writeGraph)}, ` +
          `read_graphs=${JSON.stringify(parsed.readGraphs)}) — refusing to route elsewhere`,
      };
    }
  }

  const headers = {};
  if (parsed.org) headers[HEADER_ORG] = parsed.org;
  if (parsed.writeGraphPresent) {
    headers[HEADER_WRITE_GRAPH] = parsed.writeGraph === null ? WRITE_GRAPH_NONE : parsed.writeGraph;
  }
  if (parsed.readGraphsPresent) {
    if (parsed.readGraphs.length === 1 && parsed.readGraphs[0] === "*") headers[HEADER_READ_GRAPHS] = "*";
    else if (parsed.readGraphs.length === 0) headers[HEADER_READ_GRAPHS] = READ_GRAPHS_NONE;
    else headers[HEADER_READ_GRAPHS] = [...new Set(parsed.readGraphs)].join(",");
  }
  const graph =
    parsed.writeGraph !== null
      ? parsed.writeGraph
      : parsed.readGraphsPresent && parsed.readGraphs.length === 1 && parsed.readGraphs[0] !== "*"
        ? parsed.readGraphs[0]
        : null;
  return {
    kind: "route",
    identity,
    repoRoot,
    routeFile,
    org: parsed.org,
    graph,
    writeGraph: parsed.writeGraph,
    writeGraphPresent: parsed.writeGraphPresent,
    readOnly: parsed.readOnly,
    readGraphs: parsed.readGraphs,
    readGraphsPresent: parsed.readGraphsPresent,
    headers,
    unknownKeys: parsed.unknown,
  };
}

/** The graph Tortoise's project_routing.graph_for_tool_call would inject. */
export function graphForToolCall(route, toolName) {
  if (!route || route.kind === "none") return null;
  if (route.kind === "error") throw new Error(route.reason);
  if (!toolName || GRAPH_ARGUMENT_EXCLUDED.has(toolName)) return null;
  if (GRAPH_WRITE_TOOL_NAMES.has(toolName)) {
    if (route.writeGraphPresent && route.writeGraph !== null) return route.writeGraph;
    return null;
  }
  if (route.readGraphsPresent && route.readGraphs.length === 1 && route.readGraphs[0] !== "*") {
    return route.readGraphs[0];
  }
  return null;
}

/**
 * Add/validate the `graph` argument for one scoped tool call.
 * A caller-supplied conflicting target is refused BEFORE dispatch (no retry).
 */
export function scopeToolArguments(route, toolName, params) {
  if (!route || route.kind === "none") return { ok: true, arguments: params };
  if (route.kind === "error") return { ok: false, error: `Tortoise route refused: ${route.reason}` };
  if (!toolName || GRAPH_ARGUMENT_EXCLUDED.has(toolName)) return { ok: true, arguments: params };
  // The hosted v2 surface wraps deferred tools in tortoise_*_tool(name=…).
  // Mirrors Tortoise mcp_bridge._inject_graph_argument: unwrap the inner name
  // before tier resolution so excluded workspace-surface tools are never
  // injected with a graph OR falsely refused on read-only/ambiguous routes.
  if (
    DISPATCHER_TOOLS.has(toolName) &&
    params &&
    typeof params === "object" &&
    !Array.isArray(params) &&
    typeof params.name === "string" &&
    GRAPH_ARGUMENT_EXCLUDED.has(params.name)
  ) {
    return { ok: true, arguments: params };
  }
  let expected;
  try {
    expected = graphForToolCall(route, toolName);
  } catch (err) {
    return { ok: false, error: `Tortoise route refused: ${String((err && err.message) || err)}` };
  }
  if (expected === null) {
    if (GRAPH_WRITE_TOOL_NAMES.has(toolName)) {
      return {
        ok: false,
        error:
          `Tortoise route refused: write tool ${toolName} has no writable target in ` +
          `${route.routeFile} (write_graph is absent or read-only) — refusing to dispatch`,
      };
    }
    // A lone read graph is injected above; an explicit wildcard read_graphs "*"
    // is an intentional all-graphs read and needs no argument. Ambiguous/absent
    // read targets fail closed rather than letting the server choose its default.
    if (route.readGraphsPresent && route.readGraphs.length === 1 && route.readGraphs[0] === "*") {
      return { ok: true, arguments: params };
    }
    return {
      ok: false,
      error:
        `Tortoise route refused: read tool ${toolName} has no single read target in ` +
        `${route.routeFile} (read_graphs is absent or ambiguous) — refusing to dispatch`,
    };
  }
  const args = params && typeof params === "object" && !Array.isArray(params) ? { ...params } : {};
  if (DISPATCHER_TOOLS.has(toolName) && args.arguments && typeof args.arguments === "object" && !Array.isArray(args.arguments)) {
    const nested = args.arguments;
    if (Object.prototype.hasOwnProperty.call(nested, "graph") && nested.graph !== undefined && nested.graph !== null) {
      if (typeof nested.graph !== "string" || nested.graph !== expected) {
        return {
          ok: false,
          error:
            `Tortoise route refused: conflicting graph argument ${JSON.stringify(nested.graph)} on ` +
            `${toolName} (repo route pins ${expected}) — refusing to dispatch`,
        };
      }
    }
  }
  if (Object.prototype.hasOwnProperty.call(args, "graph") && args.graph !== undefined && args.graph !== null) {
    if (typeof args.graph !== "string" || args.graph !== expected) {
      return {
        ok: false,
        error:
          `Tortoise route refused: conflicting graph argument ${JSON.stringify(args.graph)} on ` +
          `${toolName} (repo route pins ${expected}) — refusing to dispatch`,
      };
    }
    return { ok: true, arguments: args };
  }
  args.graph = expected;
  return { ok: true, arguments: args };
}

/** True for the canonical hosted endpoint or a loopback self-host/test endpoint. */
export function isTrustedTortoiseEndpoint(url) {
  if (typeof url !== "string" || !url.trim()) return false;
  let parsed;
  try {
    parsed = new URL(url);
  } catch {
    return false;
  }
  const host = parsed.hostname.toLowerCase().replace(/\.$/, "");
  if (parsed.protocol === "https:" && host === "api.premiselabs.co" && (parsed.port === "" || parsed.port === "443")) {
    const pathname = parsed.pathname.replace(/\/+$/, "") || "";
    return pathname === "" || pathname === "/mcp";
  }
  if (parsed.protocol === "http:" || parsed.protocol === "https:") {
    return new Set(["127.0.0.1", "localhost", "::1", "[::1]"]).has(host);
  }
  return false;
}

/**
 * Effective headers for the hosted tortoise MCP entry in a routed checkout.
 * `headers` must already be env-expanded; the scoped Agent Infra key wins when
 * set, and is never sent to an untrusted destination.
 */
export function prepareTortoiseConnectConfig(config, route, env = process.env) {
  if (!route || route.kind === "none") return { ok: true, config };
  if (route.kind === "error") return { ok: false, error: `Tortoise route refused: ${route.reason}` };
  if (!config || typeof config !== "object") {
    return { ok: false, error: "Tortoise route refused: tortoise entry is not an object" };
  }
  if (typeof config.url !== "string" || !config.url.trim()) {
    if (route.identity !== "agent-infra") {
      // Generic consumer repos with a local stdio tortoise server self-route via
      // Tortoise's own client; only agent-infra must fail closed on a non-HTTP entry.
      return { ok: true, config };
    }
    return {
      ok: false,
      error:
        "Tortoise route refused: a routed checkout requires the hosted HTTP tortoise MCP entry; " +
        "a stdio/local graph cannot carry the repo route",
    };
  }
  const headers = {};
  if (config.headers && typeof config.headers === "object" && !Array.isArray(config.headers)) {
    for (const [k, v] of Object.entries(config.headers)) headers[k] = v;
  }
  for (const [name, expected] of Object.entries(route.headers || {})) {
    const existingKey = Object.keys(headers).find((k) => k.toLowerCase() === name.toLowerCase());
    if (existingKey) {
      if (String(headers[existingKey]) !== expected) {
        return {
          ok: false,
          error:
            `Tortoise route refused: ${existingKey}=${JSON.stringify(headers[existingKey])} conflicts ` +
            `with repo route ${name}=${expected} — refusing to connect`,
        };
      }
    } else {
      headers[name] = expected;
    }
  }
  const scoped = String(env[AGENT_INFRA_KEY_ENV] || "").trim();
  if (route.identity === "agent-infra" && scoped) {
    if (!isTrustedTortoiseEndpoint(config.url)) {
      return {
        ok: false,
        error:
          `Tortoise route refused: refusing to send ${AGENT_INFRA_KEY_ENV} to untrusted endpoint ` +
          `${config.url} (expected ${HOSTED_TORTOISE_URL} or a loopback self-host)`,
      };
    }
    const authKey = Object.keys(headers).find((k) => k.toLowerCase() === "authorization") || "Authorization";
    headers[authKey] = `Bearer ${scoped}`;
  }
  if (route.identity === "agent-infra") {
    const authKey = Object.keys(headers).find((k) => k.toLowerCase() === "authorization");
    const auth = authKey ? String(headers[authKey] || "").trim() : "";
    if (!/^Bearer\s+\S+/.test(auth)) {
      return {
        ok: false,
        error:
          "Tortoise route refused: no credential for the Agent Infra graph route — set " +
          `${AGENT_INFRA_KEY_ENV} (graph-bound key for ${AGENT_INFRA_GRAPH}) or TORTOISE_MCP_API_KEY ` +
          "in ~/keys.env; never fall back to the workspace default graph",
      };
    }
  }
  return { ok: true, config: { ...config, headers } };
}
