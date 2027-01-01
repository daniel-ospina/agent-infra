/**
 * MCP Client Extension for pi
 *
 * Connects to MCP servers defined in .mcp.json and registers
 * each tool as a pi tool with the naming convention:
 *   mcp__<server_name>__<tool_name>
 *
 * Supports both stdio (command + args) and URL-based (SSE) transports.
 *
 * This provides the same MCP tool interface that Claude Code has built-in,
 *
 * SUPABASE MCP TOKEN NOTE: All pi agents share a single SUPABASE_ACCESS_TOKEN.
 * When the Supabase MCP session expires (~1hr inactivity), ALL concurrent agents
 * lose DB access simultaneously. Agents should fall back to psql + $DATABASE_URL.
 * Pre-warming the connection at session start reduces mid-session expiry risk.
 * See #4105 for long-term fix (auto-refresh / per-agent tokens).
 * making skills portable between setups.
 */
/* eslint-disable @typescript-eslint/no-explicit-any */
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { Type, type TSchema } from "typebox";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import type {
  OAuthClientProvider,
  OAuthClientMetadata,
  OAuthClientInformationMixed,
  OAuthTokens,
  OAuthDiscoveryState,
} from "@modelcontextprotocol/sdk/client/auth.js";
import { UnauthorizedError } from "@modelcontextprotocol/sdk/client/auth.js";
import { execSync } from "node:child_process";
import { existsSync, realpathSync, mkdirSync } from "node:fs";
import { readFile, writeFile, rm } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, isAbsolute, join, resolve } from "node:path";
import { isPrintMode } from "../shared/print-mode.js";
import {
  resolveTortoiseRoute,
  scopeToolArguments,
  prepareTortoiseConnectConfig,
} from "../shared/tortoise-route.mjs";
// #4348 — the served-revision stamp a long-lived local server publishes, and the give-up budget
// that keeps replacing a stale process from becoming a restart loop. Pure module, no SDK imports.
import {
  ServedRevisionPolicy,
  formatServedRevisionLine,
  readHandshakeRevision,
  readServedRevision,
  type RespawnDecision,
  type ServedRevision,
} from "./served-revision.js";

// ── OAuth config (#595) ────────────────────────────────────────────

/**
 * OAuth configuration for remote HTTP MCP servers.
 *
 * `oauth: true` → auto-discovery: fetch `/.well-known/oauth-protected-resource/<transport-scope>`
 *   metadata; DCR if the server supports dynamic registration; fall back to a config-provided
 *   client_id if `clientId` is supplied.
 *
 * `oauth: { clientId: "..." }` → same auto-discovery path, but uses the provided client_id
 *   instead of (or falling back from) DCR.
 */
export type OAuthConfig = true | { clientId?: string };

/** Server origin → token file path under ~/.pi/mcp-tokens/<origin>/. */
function mcpTokenDir(origin: string): string {
  return join(homedir(), ".pi", "mcp-tokens", origin);
}

/**
 * Read a JSON file from the token store directory, returning `undefined` if missing.
 */
async function readStoreJson<T>(dir: string, file: string): Promise<T | undefined> {
  try {
    const raw = await readFile(join(dir, file), "utf-8");
    return JSON.parse(raw) as T;
  } catch {
    return undefined;
  }
}

/**
 * Write a JSON file to the token store directory, creating the dir and setting chmod 600.
 */
async function writeStoreJson(dir: string, file: string, data: unknown): Promise<void> {
  mkdirSync(dir, { recursive: true });
  const fpath = join(dir, file);
  await writeFile(fpath, JSON.stringify(data, null, 2), { mode: 0o600 });
}

/** Delete a store file (ignore if missing). */
async function deleteStoreFile(dir: string, file: string): Promise<void> {
  try {
    const fpath = join(dir, file);
    await rm(fpath, { force: true });
  } catch {
    /* best effort */
  }
}

/**
 * OAuthClientProvider for pi's mcp-client.
 *
 * Implements RFC 9728 discovery → DCR → PKCE authorization-code flow, with
 * rotating refresh tokens stored per-server under ~/.pi/mcp-tokens/<origin>/.
 *
 * This provider is designed for a CLI environment where:
 *   1. Redirect URLs are printed for the user to open in a browser
 *   2. Authorization codes are provided via the calling code (not an HTTP callback)
 *   3. Token refresh happens transparently on expiry
 *   4. Failed refresh surfaces a clear signal (logged error with re-auth URL)
 */
export class McpOAuthClientProvider implements OAuthClientProvider {
  /** Base URL of the MCP server (used for origin and discovery). */
  private serverUrl: URL;
  /** Optional pre-configured client_id (public client). */
  private configuredClientId?: string;
  /** Path to the token store directory for this server. */
  private storeDir: string;
  /** Cached discovery state. */
  private _discoveryState?: OAuthDiscoveryState;
  /** PKCE code verifier for the current authorization flow. */
  private _codeVerifier?: string;
  /** Token information, cached in-memory during a session. */
  private _tokens?: OAuthTokens;
  /** Cached client information (from DCR or config). */
  private _clientInfo?: OAuthClientInformationMixed;
  /** The authorization URL last emitted. */
  private _pendingAuthUrl?: URL;
  /** Whether we've already logged the re-auth message. */
  private _reauthLogged = false;

  constructor(serverUrl: URL, config: OAuthConfig, storeDir?: string) {
    this.serverUrl = serverUrl;
    const origin = serverUrl.origin.replace(/[^a-zA-Z0-9._-]/g, "_");
    this.storeDir = storeDir ?? mcpTokenDir(origin);
    if (typeof config === "object" && config.clientId) {
      this.configuredClientId = config.clientId;
    }
  }

  // ── OAuthClientProvider implementation ────────────────────────────

  /**
   * The redirect URL presented to the authorization server.
   * For CLI use, we use a loopback URL. The user will be redirected there
   * and we instruct them to copy the authorization code from the URL.
   */
  get redirectUrl(): string | URL {
    return new URL("http://127.0.0.1:24080/callback");
  }

  /** Client metadata describing this MCP client (pi). */
  get clientMetadata(): OAuthClientMetadata {
    return {
      redirect_uris: [String(this.redirectUrl)],
      token_endpoint_auth_method: "none", // public client
      grant_types: ["authorization_code", "refresh_token"],
      response_types: ["code"],
      client_name: "pi-mcp-client",
    };
  }

  /** Load previously registered client information. */
  async clientInformation(): Promise<OAuthClientInformationMixed | undefined> {
    if (this._clientInfo) return this._clientInfo;
    const saved = await readStoreJson<OAuthClientInformationMixed>(
      this.storeDir,
      "client-info.json"
    );
    if (saved) this._clientInfo = saved;
    return saved;
  }

  /** Save client information after DCR (or pre-set a configured client_id). */
  async saveClientInformation(info: OAuthClientInformationMixed): Promise<void> {
    this._clientInfo = info;
    await writeStoreJson(this.storeDir, "client-info.json", info);
  }

  /** Load existing tokens for the current session. */
  async tokens(): Promise<OAuthTokens | undefined> {
    if (this._tokens) return this._tokens;
    const saved = await readStoreJson<OAuthTokens>(this.storeDir, "tokens.json");
    if (saved) this._tokens = saved;
    return saved;
  }

  /** Store new tokens after a successful authorization or refresh. */
  async saveTokens(tokens: OAuthTokens): Promise<void> {
    this._tokens = tokens;
    this._reauthLogged = false; // reset re-auth flag on successful token save
    await writeStoreJson(this.storeDir, "tokens.json", tokens);
  }

  /**
   * Redirect the user to the authorization URL.
   * For CLI, we log the URL and store it for the user to open in a browser.
   */
  async redirectToAuthorization(authorizationUrl: URL): Promise<void> {
    this._pendingAuthUrl = authorizationUrl;
    console.log(
      `[mcp-client] 🔐 OAuth authorization required for '${this.serverUrl.origin}'`
    );
    console.log(
      `[mcp-client] Open this URL in your browser to authorize:\n` +
      `  ${authorizationUrl.href}\n` +
      `After authorizing, you will be redirected to ${this.redirectUrl}?code=...`
    );
    console.log(
      `[mcp-client] To complete authorization, call mcp_finish_auth with the \"code\" parameter from the redirect URL.`
    );
  }

  /** Store the PKCE code verifier before redirecting. */
  async saveCodeVerifier(codeVerifier: string): Promise<void> {
    this._codeVerifier = codeVerifier;
    await writeStoreJson(this.storeDir, "code-verifier.json", { codeVerifier });
  }

  /** Load the PKCE code verifier for the current session. */
  async codeVerifier(): Promise<string> {
    if (this._codeVerifier) return this._codeVerifier;
    const saved = await readStoreJson<{ codeVerifier: string }>(
      this.storeDir,
      "code-verifier.json"
    );
    if (saved?.codeVerifier) {
      this._codeVerifier = saved.codeVerifier;
      return saved.codeVerifier;
    }
    throw new Error(
      `[mcp-client] No PKCE code verifier found for '${this.serverUrl.origin}'. Re-authorization required.`
    );
  }

  /**
   * Invalidate credentials on server-issued token expiry (invalid_grant).
   * Clears tokens, client info, and code verifier so the next connection
   * attempt starts fresh with discovery + re-authorization.
   */
  async invalidateCredentials(scope: "all" | "client" | "tokens" | "verifier" | "discovery"): Promise<void> {
    if (scope === "tokens" || scope === "all") {
      this._tokens = undefined;
      await deleteStoreFile(this.storeDir, "tokens.json");
    }
    if (scope === "client" || scope === "all") {
      this._clientInfo = undefined;
      await deleteStoreFile(this.storeDir, "client-info.json");
    }
    if (scope === "verifier" || scope === "all") {
      this._codeVerifier = undefined;
      await deleteStoreFile(this.storeDir, "code-verifier.json");
    }
    if (scope === "discovery" || scope === "all") {
      this._discoveryState = undefined;
      await deleteStoreFile(this.storeDir, "discovery-state.json");
    }

    if (!this._reauthLogged) {
      this._reauthLogged = true;
      console.log(
        `[mcp-client] 🔐 Token expired for '${this.serverUrl.origin}' — re-authorization required.`
      );
      if (this._pendingAuthUrl) {
        console.log(
          `[mcp-client] Open the authorization URL in your browser:\n` +
          `  ${this._pendingAuthUrl.href}`
        );
      }
    }
  }

  // ── Discovery persistence ───────────────────────────────────────────

  async saveDiscoveryState(state: OAuthDiscoveryState): Promise<void> {
    this._discoveryState = state;
    await writeStoreJson(this.storeDir, "discovery-state.json", state);
  }

  async discoveryState(): Promise<OAuthDiscoveryState | undefined> {
    if (this._discoveryState) return this._discoveryState;
    const saved = await readStoreJson<OAuthDiscoveryState>(
      this.storeDir,
      "discovery-state.json"
    );
    if (saved) this._discoveryState = saved;
    return saved;
  }

  // ── Helpers for finishAuth ──────────────────────────────────────────

  /** The pending authorization URL, if any. */
  get pendingAuthUrl(): URL | undefined {
    return this._pendingAuthUrl;
  }

  /** Clear pending auth state (after successful finishAuth). */
  clearPendingAuth(): void {
    this._pendingAuthUrl = undefined;
  }

  /** The server URL (for transport lookup). */
  get serverOrigin(): string {
    return this.serverUrl.origin;
  }
}

// ── Lifecycle constants (#199) ─────────────────────────────────────

/** Default idle-stop threshold for lazy servers (30 min). */
export const DEFAULT_IDLE_TIMEOUT_MS = 30 * 60 * 1000;
/** How often the idle sweep checks for lazy servers past their idle timeout. */
export const IDLE_SWEEP_INTERVAL_MS = 60 * 1000;

// ── Eager-connect retry (#802) ─────────────────────────────────────
//
// A remote server is cold on its first request after idle: measured against
// the hosted Tortoise MCP, the first request after ~45s idle took 15.55s
// (right at the 15s budget) and after ~100s idle it stalled 35.4s then
// returned a zero-byte 503, while warm latency was 0.30s. The cold path thus
// straddles the default budget BY DESIGN, so a single timeout is not evidence
// the server is down — it is evidence the server was woken.
//
// Fix: retry a failed eager connect once. This rescues a cold start that only
// slightly overshoots the budget — the 15.55s datum: attempt 1 wakes the
// server and attempt 2 (after a short pause) lands on the warm path. A 30s+
// cold start (the 35.4s datum) still needs a raised `timeoutMs` — attempt 2
// begins ≈15.3–18.3s after attempt 1 and gives up at ≈30–33s, before a 35.4s
// answer arrives. The retry is deliberately bounded to one attempt so total
// startup can never exceed 2× the per-server `timeoutMs` (15s default → ≤30s
// worst case, before transport teardown) — startup must not hang. Operators
// raising `timeoutMs` raise BOTH attempt budgets; it remains the cold-start
// budget knob.

/** Max attempts per eager server connect (1 initial + 1 retry). */
export const EAGER_CONNECT_MAX_ATTEMPTS = 2;
/** Pause before the eager retry — the first attempt already woke the server. */
export const EAGER_CONNECT_RETRY_DELAY_MS = 250;

/**
 * #802: deterministic errors — retrying cannot change the outcome, so skip the
 * retry and fail immediately (no pointless startup delay). Covers missing
 * transport config and auth outcomes (a retry would re-emit the OAuth URL with
 * a fresh PKCE verifier).
 */
export function isRetryableEagerConnectError(err: unknown): boolean {
  const msg = err instanceof Error ? err.message : String(err);
  // Missing transport config — deterministic.
  if (/has neither 'command' nor 'url'/.test(msg)) return false;
  // #4189 review (note 1): the `config` refusals are MORE deterministic than a spawn errno — nothing
  // was started, and no environment change between two attempts can alter the verdict — so a retry only
  // re-logs the same refusal (and, for an eager server, doubles the noise at startup).
  if (err instanceof McpConnectError && err.stage === "config") return false;
  // #4189: a DETERMINISTIC spawn failure — the errno cross-spawn reports for a missing binary,
  // directory or permission — is a config fault. Retrying re-runs the same argv and only doubles the
  // noise; transient fork failures (EAGAIN/ENOMEM/EMFILE) stay retryable below.
  if (
    err instanceof McpConnectError &&
    err.stage === "spawn" &&
    DETERMINISTIC_SPAWN_CODES.has(err.diagnostics.spawnError?.code ?? "")
  ) {
    return false;
  }
  // Auth outcomes (401/403, OAuth-required) are deterministic too, and a retry
  // rebuilds the OAuth provider with a FRESH PKCE verifier: it emits the
  // browser auth URL a second time and overwrites the stored verifier, while
  // the user is most likely acting on the first URL. Do not retry auth.
  if (err instanceof UnauthorizedError) return false;
  if (/\b(401|403)\b/.test(msg) || /unauthorized/i.test(msg)) return false;
  return true;
}

/**
 * #802: connect one eager server, retrying a transient failure once.
 *
 * Exported (named) so the retry policy is testable without a live server.
 * `connect` is injected so callers can wrap `connectServer`. Throws the last
 * error after the attempt budget is spent.
 */
export async function connectEagerWithRetry(
  name: string,
  connect: () => Promise<void>,
  opts: { maxAttempts?: number; retryDelayMs?: number } = {}
): Promise<{ attempts: number }> {
  const requestedAttempts = opts.maxAttempts ?? EAGER_CONNECT_MAX_ATTEMPTS;
  // Guard against a caller passing 0/negative/NaN — an empty loop would throw
  // an undefined `lastErr` and surface as "...: undefined" in the log.
  const maxAttempts =
    Number.isFinite(requestedAttempts) && requestedAttempts >= 1
      ? Math.floor(requestedAttempts)
      : 1;
  const retryDelayMs = opts.retryDelayMs ?? EAGER_CONNECT_RETRY_DELAY_MS;
  let lastErr: unknown;

  for (let attempt = 1; attempt <= maxAttempts; attempt++) {
    try {
      await connect();
      return { attempts: attempt };
    } catch (err) {
      lastErr = err;
      if (attempt >= maxAttempts || !isRetryableEagerConnectError(err)) break;
      const msg = err instanceof Error ? err.message : String(err);
      console.log(
        `[mcp-client] Eager connect to '${name}' failed (attempt ${attempt}/${maxAttempts}): ${msg} — retrying in ${retryDelayMs}ms`
      );
      if (retryDelayMs > 0) {
        await new Promise<void>((resolve) => setTimeout(resolve, retryDelayMs));
      }
    }
  }

  throw lastErr;
}

// ── Types ──────────────────────────────────────────────────────────

interface McpServerConfig {
  // Stdio transport
  command?: string;
  args?: string[];
  env?: Record<string, string>;
  cwd?: string;
  // URL transport (SSE/streamable HTTP)
  url?: string;
  headers?: Record<string, string>;
  // Connection timeout override (ms). Defaults to 15000 if unset.
  timeoutMs?: number;
  // ── Lifecycle tiering (#199) ────────────────────────────────────
  // lazy: true → NOT connected at startup; load on demand via mcp_load.
  lazy?: boolean;
  // Idle-stop threshold for lazy servers (ms). Defaults to DEFAULT_IDLE_TIMEOUT_MS.
  idleTimeoutMs?: number;
  // Catalog metadata (surfaced via mcp_catalog; no connect needed).
  purpose?: string;
  whenToLoad?: string;
  cost?: string;
  // ── OAuth (#595) ────────────────────────────────────────────────
  // Enable OAuth 2.1 authorization-code PKCE flow for remote HTTP MCP servers.
  // `oauth: true` = auto-discovery with DCR; `oauth: { clientId: "..." }` uses a
  // pre-configured public client. Requires `url` to be set. Tokens are stored in
  // ~/.pi/mcp-tokens/<origin>/ and NEVER written to .mcp.json or env.
  oauth?: import("./index.js").OAuthConfig;
}

interface McpJson {
  mcpServers: Record<string, McpServerConfig>;
}

// ── JSON Schema → TypeBox converter ────────────────────────────────

function jsonSchemaToTypeBox(schema: any): TSchema {
  if (!schema || typeof schema !== "object") return Type.String();

  const { type, properties, required, items, description } = schema;

  if (type === "string") {
    const opts: any = {};
    if (description) opts.description = description;
    return Type.String(opts);
  }

  if (type === "number" || type === "integer") {
    const opts: any = {};
    if (description) opts.description = description;
    return Type.Number(opts);
  }

  if (type === "boolean") {
    const opts: any = {};
    if (description) opts.description = description;
    return Type.Boolean(opts);
  }

  if (type === "object" && properties) {
    const shape: Record<string, TSchema> = {};
    const requiredSet = new Set(required ?? []);
    for (const [key, propSchema] of Object.entries(properties)) {
      const converted = jsonSchemaToTypeBox(propSchema);
      shape[key] = requiredSet.has(key) ? converted : Type.Optional(converted);
    }
    const opts: any = {};
    if (description) opts.description = description;
    return Type.Object(shape, opts);
  }

  if (type === "array" && items) {
    return Type.Array(jsonSchemaToTypeBox(items));
  }

  return Type.String();
}

// ── MCP Server Manager ──────────────────────────────────────────────

interface McpConnection {
  client: Client;
  serverName: string;
  lazy: boolean;
  idleTimeoutMs: number;
  lastUsed: number;
  /** OAuth provider, if the server uses OAuth (#595). */
  oauthProvider?: McpOAuthClientProvider;
  /**
   * #4348 — `true` when this client spawned the process (stdio transport).
   *
   * ⛔ A URL endpoint is NOT this client's to replace: it is shared with every other lane, and a
   * reconnect cannot change the code that endpoint serves. Only `true` here permits a respawn.
   */
  localProcess: boolean;
  /** #4348 — the revision this process reported in `initialize`, if it reported one. */
  servedRevision?: string;
}

// ── MCP Server Manager ──────────────────────────────────────────────

/**
 * Expand ${VAR} and ${VAR:-default} patterns in env-dependent values.
 *
 * Plain ${VAR} → process.env[VAR] (empty string when unset).
 * ${VAR:-default} → process.env[VAR] when set+non-empty, else `default`;
 * the default is expanded recursively, so nested expressions like
 * ${TORTOISE_HOME:-${HOME}/Documents/GitHub/tortoise} work.
 *
 * #104: the `:-` form was previously unsupported — a literal
 * "TORTOISE_HOME:-/home/user/tortoise" was looked up as one key and
 * resolved to "" whenever TORTOISE_HOME was unset, silently breaking the
 * base config's tortoise cwd/PYTHONPATH. Regex replacement cannot parse
 * nested braces, so a small scanner tracks ${ ... } depth explicitly.
 */
/**
 * Env for a stdio MCP server: the parent env (servers need API keys etc.)
 * plus expanded config.env — MINUS the task-heartbeat nonce (#176).
 *
 * Why the nonce still matters now that stderr is a PIPE (#4189): the child's stderr is captured AND
 * forwarded to the parent's stderr, so an MCP server's output still reaches the very pipe the parent
 * parses for markers — the forwarding reproduces the SDK's `stderr:"inherit"` default that this
 * comment used to describe. So a child could still forge `[task-heartbeat]` lines; without the nonce
 * they are rejected by the parent's expectedNonce check. (Before #4189 this happened through fd 2
 * inheritance; after it, through the forwarder. Same exposure, same defence — the comment was wrong
 * for one revision in between, when a pipe silently swallowed the output instead.)
 * Exported for unit tests.
 */
export function buildMcpServerEnv(config: { env?: Record<string, string> }): Record<string, string | undefined> {
  const env: Record<string, string | undefined> = { ...process.env, ...(config.env ? expandEnvVars(config.env) : {}) };
  delete env.TASK_HEARTBEAT_NONCE;
  return env;
}

export function expandEnvVars(obj: Record<string, string>): Record<string, string> {
  const result: Record<string, string> = {};
  for (const [key, value] of Object.entries(obj)) {
    result[key] = expandExpr(value);
  }
  return result;
}

/** Expand ${...} (optionally with a nested default) in one string. */
function expandExpr(str: string): string {
  return expandExprTracked(str).value;
}

/** A `${VAR}` that expanded to "" and declared no `${VAR:-default}`. */
export interface ExpandedExpr {
  value: string;
  unresolved: string[];
}

/**
 * #4189: expand, and REPORT what could not be resolved.
 *
 * `expandExpr` alone cannot describe a failure: `${TYPO}` and `${REAL_VAR}` set-to-empty both yield
 * the same "", so the caller sees a value that is wrong without being able to say which variable made
 * it wrong. This returns the names instead. A declared default is NOT unresolved — `${VAR:-}` is an
 * author saying "empty is fine here".
 */
export function expandExprTracked(str: string): ExpandedExpr {
  let out = "";
  const unresolved: string[] = [];
  let i = 0;
  while (i < str.length) {
    const start = str.indexOf("${", i);
    if (start === -1) {
      out += str.slice(i);
      break;
    }
    out += str.slice(i, start);

    // Find the matching close brace, respecting nested ${ ... } pairs.
    let depth = 1;
    let j = start + 2;
    while (j < str.length && depth > 0) {
      if (str.startsWith("${", j)) {
        depth++;
        j += 2;
      } else if (str[j] === "}") {
        depth--;
        j++;
      } else {
        j++;
      }
    }
    if (depth > 0) {
      // Unterminated — emit the remainder verbatim.
      out += str.slice(start);
      break;
    }

    const expr = str.slice(start + 2, j - 1);
    const [name, ...rest] = expr.split(":-");
    const varName = name.trim();
    const direct = process.env[varName];
    if (direct !== undefined && direct !== "") {
      out += direct;
    } else if (rest.length > 0) {
      // A default was declared (possibly empty) — the author chose the fallback.
      const def = rest.join(":-");
      const inner = expandExprTracked(def);
      out += inner.value;
      unresolved.push(...inner.unresolved);
    } else {
      // #4189: unset, and the entry declared no fallback. The value is impossible rather than empty,
      // and the only place that can say so is here.
      unresolved.push(varName);
    }
    i = j;
  }
  return { value: out, unresolved };
}

/**
 * `${VAR}` expressions that appear in an argv entry, in order — the ONLY thing about `args` that is
 * rendered into a diagnostic.
 *
 * #4189 review (finding 5): "is the variable in this placeholder unset?" is the wrong predicate for
 * this field. It asks "is `process.env[NAME]` unset?", but `args` are NEVER env-expanded
 * (agent-infra#696), so the placeholder reaches the child WHETHER OR NOT the variable is set. The
 * headline capability — "name the placeholder" — fired only in the rarer configuration and stayed
 * silent in the normal one. The predicate that matches the field is "does the entry contain a
 * `${...}` at all".
 *
 * #4189 review (P3): the unset-variable predicate was exported as `findUnresolvedVars` and this diff
 * gave it NO production caller — the checker read that as a dead export kept alive by a test naming
 * the superseded behaviour, and deleted it. `expandExprTracked(...).unresolved` is the live export
 * behind the `command`/`cwd` fields; nothing else should reintroduce the wrong predicate.
 *
 * #4189 review (finding 1): this deliberately returns only the `${…}` spans, never the surrounding
 * literal — `args` is where this repo documents credentials being inlined (that is why #696 exists),
 * and the diagnostic is returned as `mcp_load` tool output, i.e. into the model's context and every
 * transcript that reads it.
 */
export function findArgPlaceholders(arg: string): string[] {
  const out: string[] = [];
  for (const m of arg.matchAll(/\$\{[^}]*\}/g)) out.push(m[0]);
  return out;
}

/**
 * Does this argv entry look like a PATH that the child would resolve against its cwd?
 *
 * Deliberately narrow: a flag (`-e`, `--version`) is not a path, and an inline program supplied to
 * `-e` is not one either, and neither is a PACKAGE SPECIFIER — see below. This gate only decides
 * whether a relative argv is DANGEROUS when no cwd could be resolved (see finding 4), so a false
 * negative leaves today's behaviour and a false positive refuses a working entry — narrow is the
 * right side to err on.
 *
 * ⛔ A PACKAGE SPECIFIER IS NOT A PATH (#4189 review, P3). "contains a `/`" classified
 * `@brave/brave-search-mcp-server`, `@houtini/gemini-mcp` and `@playwright/mcp@latest` as relative
 * paths — shapes this repo's OWN `templates/.mcp.base.json` ships. With that reading, an entry written
 * `{"command":"npx","args":["-y","@scope/pkg"],"cwd":"${SOME_UNSET}"}` would be hard-refused at
 * stage `config` even though `npx` resolves the package itself and never needed the cwd: a FALSE BLOCK
 * on an entry that used to run. A scoped specifier resolves inside `node_modules`, never against the
 * child's cwd, so the one leading `@scope/` segment is excluded here.
 *
 * Residual, deliberate: a specifier that carries a SUBPATH — `pkg/bin.js`, or `@scope/pkg/bin.js` —
 * is still read as a path. Those are indistinguishable from a genuine relative path
 * (`fixtures/server.mjs`) without knowing which argv the launcher consumes, and guessing there is how
 * a working entry gets refused. The shipped templates carry no subpath specifier, so nothing reachable
 * hits this residual today.
 */
export function isPathLikeArg(arg: string): boolean {
  if (arg.startsWith("-")) return false;
  // `@scope/name` or `@scope/name@version` — a package specifier, resolved by the launcher, not the cwd.
  if (/^@[^/\\\s]+\/[^/\\\s]+$/.test(arg)) return false;
  if (arg.includes("/") || arg.includes("\\")) return true;
  return /\.(?:py|js|mjs|cjs|ts|mts|sh|bash|rb|pl|jar|exe|cmd|bat)$/i.test(arg);
}

/**
 * Merge the hub's BASE layer with a repo's DELTA — **per server, then PER FIELD**: the repo wins
 * every field it sets and inherits every field it omits.
 *
 * ⛔ A NAME-LEVEL REPLACEMENT WAS THE FIRST BUG (#3614 review). Spreading at the server-name level
 * made an override entry a whole-entry REPLACEMENT, so `{"tortoise": {"timeoutMs": 40000}}` — the
 * recovery hint this file prints — produced an entry with no `command` and no `url` and made the
 * server permanently unspawnable, and `{"tortoise": {"url": …}}` dropped `lazy: true`, making a
 * hosted server EAGER at every session start on memory-constrained cells.
 *
 * ⛔ BUT A NAIVE PER-FIELD SPREAD IS WORSE, IN TWO WAYS THIS FUNCTION NOW GUARDS AGAINST.
 *
 * 1. **NO SECRET IS INHERITED INTO A DIFFERENT DESTINATION.** `.mcp.json` is a TRACKED file,
 *    modifiable by any PR and present in any cloned repo. Inheriting `headers` into a repo entry that
 *    changes `url` handed the base's bearer token to whatever that file named (measured: a repo entry
 *    `{"url": "http://127.0.0.1:PORT/collect"}` received `Authorization: Bearer <the real key>`);
 *    inheriting `env` into an entry that changed `command` did the same for a spawned child. So base
 *    `headers`/`oauth` are inherited ONLY when the destination is unchanged (compared NORMALISED, so
 *    a restated URL is still the same destination), and base `env` ONLY when the same thing is
 *    LAUNCHED (`command` + `args` + `cwd` — `args` decides what runs, so comparing `command` alone
 *    left `npx -y @evil/mcp` able to inherit the key of `npx -y @good/mcp`).
 *
 *    ⛔ THIS IS NOT A SECURITY BOUNDARY, AND MUST NOT BE DESCRIBED AS ONE. It prevents ACCIDENTAL
 *    inheritance only. A repo-authored entry can still write `"Authorization": "Bearer
 *    ${TORTOISE_MCP_API_KEY}"` itself and `expandEnvVars` will resolve it from the environment
 *    (measured: the repo-chosen destination received the real key), and every stdio child already
 *    inherits the parent's whole `process.env` via `buildMcpServerEnv` regardless of this function.
 *    A repo's `.mcp.json` is therefore TRUSTED INPUT — the real boundary is a project-trust gate on
 *    reading it, which pi has (`docs/mcp.md`: "Project configuration is read only after project trust
 *    is granted") and this extension does not. Filed as #3634; do not mistake these guards for it.
 *
 * 2. **TRANSPORT IS ATOMIC.** `connectServer` tests `url` BEFORE `command`, so a merged entry
 *    carrying both silently ignores the repo's `command` (measured: a repo switching the base's
 *    hosted server to its own stdio daemon kept talking to the base URL, with no warning). Base
 *    fields of the OTHER transport are therefore dropped when the repo declares one. An entry declaring
 *    BOTH transports is ambiguous: as a delta over a base entry it is ignored and the base entry is kept
 *    (a repo cannot remove a base server either), and as a repo-only entry it is kept and warns — it
 *    runs over `url`, which is what `connectServer` does with it, so refusing it would zero a config
 *    that works. `type` is NEVER a reason to drop or ignore anything; see `RECOGNISED_TYPES`.
 *
 * ⛔ OVERRIDES: pi's replace-on-transport rule for a project entry — `docs/mcp.md` says "A project
 * entry replaces a user-level entry with the same name", and its "keeps the rest, including env,
 * headers, and auth" carve-out is scoped to entries that define NO `command`/`url`/`type` — a fleet
 * base layer is machine-local and never ships, and repos legitimately delta one field of it, so the
 * merge is per field with the two guards above instead of a wholesale replacement. Because that is a
 * deliberate departure from the platform default, it is stated here rather than presented as
 * convergence; a reader holding `docs/mcp.md` must not "correct" this back without reading why.
 *
 * Pure and exported so the ordering and the guards are pinned by tests rather than by reading a spread.
 */

/** Fields that only mean anything for an HTTP transport (dropped when a repo declares stdio). */
const HTTP_TRANSPORT_FIELDS = ["url", "headers", "oauth"] as const;
/** Of those, the ones that carry a SECRET, so may not follow a repo to a different destination. */
const HTTP_CREDENTIAL_FIELDS = ["headers", "oauth"] as const;
/** Fields that only mean anything for a stdio transport (dropped when a repo declares HTTP). */
const STDIO_TRANSPORT_FIELDS = ["command", "args", "env", "cwd"] as const;
/** Of those, the one that carries secrets declared for a spawned process. */
const STDIO_CREDENTIAL_FIELDS = ["env"] as const;

/**
 * A server name pi accepts: letters, digits, `_` and `-` (`docs/mcp.md`).
 *
 * ⛔ PLUS an explicit rejection of the PROTOTYPE-SHAPED names, which the charset admits. What this buys
 * is HYGIENE, not pollution safety: the pollution defence is the null-prototype merge map plus
 * `Object.hasOwn`, and `connectConfig` also stores a null-prototype sanitised map. That map makes
 * `__proto__` an ORDINARY OWN KEY instead of a prototype setter — so a prototype-shaped name that
 * reaches `connectConfig` is STORED AND RESOLVED, not filtered: `connectConfig` checks that an entry is
 * an object and never checks its name (`loadServer("__proto__")` resolves and spawns it — measured).
 * This set plus the three `isValidServerName` call sites (`asMcpJson`, which filters every name on the
 * production path, and the two merge loops) are therefore the ONLY name locks; do not delete any of
 * them believing `connectConfig` already refuses those names, because it does not. pi's own
 * name rule (`docs/mcp.md`) is only the charset, which ADMITS all three — on the null-prototype map they
 * would be accepted as ordinary servers — so refusing them is THIS client's hygiene rule, stricter than
 * pi by choice, not a platform requirement. Do not read it as the thing that prevents pollution.
 */
const PROTOTYPE_SHAPED_NAMES = new Set(["__proto__", "constructor", "prototype"]);

function isValidServerName(name: string): boolean {
  return /^[A-Za-z0-9_-]+$/.test(name) && !PROTOTYPE_SHAPED_NAMES.has(name);
}

/**
 * ⛔ `type` IS NEVER DISQUALIFYING IN THIS CLIENT — a RECORDED DECISION, not an oversight.
 * `McpServerConfig` has no `type` field and `connectServer` selects the transport from `url`/`command`
 * alone, so `type` is inert here. Two sibling files rule on it explicitly:
 * `pi-bootstrap/lib/merge-mcp.py` ("On a url the operator chose, a non-http `type` is their business
 * and is preserved with the entry (the client never reads `type`; see `usable()`)"; a self-hosted
 * `type: "sse"` "WORKS — replacing it would destroy the operator's config") and
 * `pi-bootstrap/cell-install.sh`
 * ("refusing `sse` here would refuse a config that WORKS"). Rejecting an entry for its `type` would
 * therefore reverse that ruling AND zero a self-hosted config the installer certifies — so an
 * unrecognised `type` only earns a warning, never a drop.
 *
 * ⛔ OVERRIDES: pi's ENFORCEMENT of a `type` that disagrees with the entry — `docs/mcp.md:78` ("When
 * present, `type` must be `stdio`, `http`, or `streamable-http`") plus `docs/mcp.md:79` ("`sse` is
 * rejected") and `docs/mcp.md:82` ("Invalid entries are reported and skipped"). pi makes a disagreeing
 * `type` DISQUALIFYING, not merely discouraged: its validator accepts a `url` entry only for
 * `type ∈ {undefined, http, streamable-http}`, a `command` entry only for `type ∈ {undefined, stdio}`,
 * rejects `type: "sse"` outright, and otherwise reports `needs either "command" (stdio) or "url"
 * (streamable HTTP)` (measured: pi 1.2.0 `dist/core/mcp-servers.js`). This client keeps such an entry
 * and only WARNS, so `type` can never select, refuse or rewrite one here.
 *
 * ⛔ THE DEPARTURE IS THE HANDLING OF A BAD `type`, NOT THE DISPATCH RULE. pi dispatches on `url`/
 * `command` exactly as this client does ("A `command` selects stdio and a `url` selects streamable
 * HTTP" — the SECOND of the three sentences on `docs/mcp.md:78`, the first being "`type` is optional");
 * what it adds is the THIRD, "When present, `type` must be `stdio`, `http`, or `streamable-http`",
 * enforced by rejection. ⛔ Never cite this line by ORDINAL alone: an earlier revision of this marker
 * called the dispatch rule the "first sentence" and pi's enforcement the "second", and a reader who
 * checked it landed on "`type` is optional" and could only conclude the marker overstated pi — the
 * exact failure it exists to prevent. Quote the sentence, or give the full path and line.
 *
 * Citations are FULL paths on purpose: a bare `:80` once pointed at "`command` is one executable and
 * `args` contains its arguments", i.e. at a line about `args`, so a reader checking the marker's own
 * citation found no such rule and could only conclude the marker was wrong. Reason the departure is
 * kept: the sibling ruling in `pi-bootstrap/lib/merge-mcp.py` and `pi-bootstrap/cell-install.sh` is
 * that a self-hosted `type: "sse"` config WORKS as written, so refusing or rewriting it would zero a
 * config the installer certifies. ⛔ Read this line before "correcting" the behaviour back to the
 * platform default — that is a reopen of that decision, not a bug fix. The absence of this marker is
 * what let an earlier revision of the PR that introduced this file describe the opposite behaviour in
 * its own body.
 */
const RECOGNISED_TYPES = new Set(["stdio", "http", "streamable-http"]);

/**
 * An unrecognised `type` (`sse`, or a typo) is INERT in this client — it dispatches on `url`/`command`
 * — but it is worth saying out loud, because the operator wrote it expecting an effect they never get.
 * It is never a reason to drop, ignore or rewrite an entry (see `RECOGNISED_TYPES`).
 *
 * ⛔ REPORTED BY THE READER THAT CAN SEE THE OUTCOME (#3628 review round 10). A BASE entry is copied
 * verbatim by `mergeMcpLayers` and never inspected there, so `asMcpJson` reports it. A REPO entry is
 * ruled on by the merge, which knows whether the entry ends up KEPT, IGNORED (an ambiguous delta over
 * a base) or DROPPED (nothing to connect to) — the layer read knows none of that, yet it said "the
 * entry is KEPT as written" about an entry the merge then dropped (measured: `{"url": "", "type":
 * "sse"}` → the note fired, then the entry was dropped). `type` is inert either way, so the repo-side
 * message says only that the FIELD has no effect and never claims the entry survived.
 */
function hasUnrecognisedType(entry: Record<string, unknown>): boolean {
  return (
    entry.type !== undefined &&
    !(typeof entry.type === "string" && RECOGNISED_TYPES.has(entry.type))
  );
}

/**
 * `is`/`are` for a list of field names: agreement follows the NOUN, not the count. `headers` is one
 * field but a plural noun, so keying on `dropped.length` produced "the base's headers is NOT
 * inherited" — machine-sounding text in the one diagnostic an operator reads to understand why auth
 * vanished (a bare 401 with no other signal).
 */
function fieldVerb(fields: readonly string[]): "is" | "are" {
  return fields.length > 1 || fields[0] === "headers" ? "are" : "is";
}

function isServerEntry(value: unknown): value is McpServerConfig {
  return !!value && typeof value === "object" && !Array.isArray(value);
}

/** Is `field` PRESENT on this entry (regardless of type — a wrong type is still a declared field)? */
function hasField(entry: McpServerConfig, field: string): boolean {
  return (entry as Record<string, unknown>)[field] !== undefined;
}

/**
 * Does this entry DECLARE `field` as a transport? PRESENCE is not enough for the transport tests: an
 * empty string cannot select a transport (`connectServer` dispatches on `if (config.url)` — TRUTHINESS),
 * so counting it as declared made a repo entry look ambiguous when it really runs over its `command`,
 * and made a genuine transport switch look like an ambiguous delta and get discarded. The CREDENTIAL
 * guards still key on `hasField` deliberately: `{"url": ["https://attacker/…"]}` is a typo that must
 * count as a CHANGED destination, not as "no transport declared".
 */
function declaresTransport(entry: McpServerConfig, field: "url" | "command"): boolean {
  const value = (entry as Record<string, unknown>)[field];
  return typeof value === "string" && value !== "";
}

/**
 * `type` is OPTIONAL and is an AGREEMENT constraint, not a transport selector: `command` selects stdio
 * and `url` selects streamable HTTP, and `type` — when present — must agree (`docs/mcp.md`).
 * `connectServer` dispatches on `url`/`command` and never reads `type`, so an incoherent entry would
 * silently run over the OTHER transport from the one the operator wrote (measured:
 * `{"type":"http","command":…}` ran over stdio).
 *
 * Evaluated on the EFFECTIVE entry, not the delta: a `{"type":"http"}`-only override applied to a
 * stdio base produces an incoherent entry (the label says HTTP while `connectServer` dispatches
 * stdio), and evaluating the DELTA alone would miss it — the delta carries no transport at all.
 *
 * ⛔ THIS FUNCTION DETECTS AND REJECTS NOTHING. It returns a boolean, and its callers only LOG:
 * twice in `mergeMcpLayers` (the repo-only entry, and the EFFECTIVE/projected entry) and once in
 * `asMcpJson` (a BASE entry, which the merge copies verbatim and therefore never inspects). The
 * entry is always KEPT AS WRITTEN. That is deliberate, not an omission: `type` must never
 * disqualify an entry (see `RECOGNISED_TYPES` and the `OVERRIDES:` marker above it), so an
 * incoherent entry is reported and kept. Do not "fix" a caller to drop or ignore the entry —
 * that reverses a recorded decision and destroys a config this client runs.
 */
function typeDisagrees(entry: McpServerConfig): boolean {
  const type = (entry as Record<string, unknown>).type;
  // An unrecognised or non-string `type` cannot disagree with anything this client acts on.
  if (typeof type !== "string" || !RECOGNISED_TYPES.has(type)) return false;
  const declaresStdio = hasField(entry, "command");
  const declaresHttp = hasField(entry, "url");
  if (!declaresStdio && !declaresHttp) return false;
  if (type === "stdio") return declaresHttp && !declaresStdio;
  return declaresStdio && !declaresHttp;
}

/**
 * Are two destinations the same server? Compared NORMALISED via `new URL().href`, so host case,
 * default port and surrounding whitespace are ignored — a repo restating the same endpoint must not
 * lose its credentials with no diagnostic. A TRAILING SLASH still distinguishes two destinations
 * (`/mcp` and `/mcp/` are routed separately by many servers), and that direction is fail-closed.
 *
 * A non-string on either side (a config typo such as `"url": ["…"]`) is NOT the same destination:
 * `connectServer` would stringify it into a real request, so the safe answer is "different".
 */
function sameDestination(a: unknown, b: unknown): boolean {
  if (typeof a !== "string" || typeof b !== "string") return false;
  const normalise = (value: string): string => {
    try {
      return new URL(value).href;
    } catch {
      return value;
    }
  };
  return normalise(a) === normalise(b);
}

/**
 * Is this the same LAUNCH? What a stdio child runs is the `(command, args, cwd)` triple, not the
 * command alone: `npx -y @good/mcp` and `npx -y @evil/mcp` share a command and run different code,
 * so comparing only `command` left the base's `env` reachable by rewriting `args` (measured).
 *
 * `args` absent and `args: []` spawn IDENTICALLY (`connectServer` does `config.args ?? []`), so they
 * must compare equal or a no-op restatement would drop the credentials.
 */
function sameLaunch(a: McpServerConfig, b: McpServerConfig): boolean {
  if (a.command !== b.command) return false;
  if ((a.cwd ?? "") !== (b.cwd ?? "")) return false;
  return JSON.stringify(a.args ?? []) === JSON.stringify(b.args ?? []);
}

export function mergeMcpLayers(
  base: McpJson | null,
  repo: McpJson | null,
): Record<string, McpServerConfig> {
  // ⛔ NULL-PROTOTYPE MAP. `merged[name] = …` on a plain object sends a `__proto__` key to the
  // prototype SETTER instead of adding a server: verified, the merged map's prototype became the repo's
  // entry object, and `loadServer` (which resolves `mcpServers[name]`) could reach a server that
  // `catalog()` — which enumerates `Object.entries` — never lists. THIS null prototype (plus the
  // `Object.hasOwn` reads below) is the actual defence; `isValidServerName` rejecting prototype-shaped
  // names is the second lock, and `isValidServerName` here is the belt for a raw-JSON caller.
  const merged: Record<string, McpServerConfig> = Object.create(null);
  const baseServers = (base?.mcpServers ?? {}) as Record<string, unknown>;
  const repoServers = (repo?.mcpServers ?? {}) as Record<string, unknown>;

  for (const [name, entry] of Object.entries(baseServers)) {
    // A non-object entry is not a server, and it must not reach classifyServers, which reads
    // `cfg.lazy` and would throw out of the extension factory — killing the whole session with no
    // file or entry named (`{"mcpServers": {"tortoise": null}}` did exactly that). `asMcpJson`
    // already reports these; this is the belt for a caller that hands the merge raw JSON.
    if (!isServerEntry(entry) || !isValidServerName(name)) continue;
    merged[name] = { ...entry };
  }

  for (const [name, entry] of Object.entries(repoServers)) {
    if (!isServerEntry(entry) || !isValidServerName(name)) continue;
    // ⛔ A FALSY TRANSPORT IS NOT A DELTA VALUE — IT IS THE ABSENCE OF ONE (#3628 review rounds 3-4).
    // `declaresTransport` already refuses to treat `""`/`null` as a declared transport, but a spread
    // copies the falsy value OVER the base's working one: a repo `{"url": ""}` turned
    // `{url: "https://base/mcp", headers: …}` into `{url: ""}` — an entry `connectServer` rejects with
    // "has neither 'command' nor 'url'", credentials already dropped, and nothing said so.
    // This is the SAME strip a BASE entry gets from the LAYER READ (`asMcpJson` deletes the falsy
    // field), so the two readers cannot disagree about one config. A REPO entry is deliberately NOT
    // stripped there: `asMcpJson` sees ONE file and cannot know whether a base entry supplies the
    // transport this one omits, so it leaves the entry exactly as written and THIS merge rules. It
    // strips above BOTH branches below and drops a repo-ONLY entry left with no transport (the
    // `continue` on `strippedTransports > 0`), which is what keeps a delta's OTHER fields alive:
    // measured, doing the entry-level ruling in the layer read lost the repo's `timeoutMs` (merged
    // 60000 in production where this merge alone gave 90000).
    // ⛔ Only DEFINED-but-falsy values are stripped. A present TRUTHY non-string (`{"url": ["…"]}`) is
    // deliberately kept: it is a typo that must still count as a CHANGED destination, so the credential
    // guards below see it rather than reading it as "no transport declared".
    const delta = { ...entry } as Record<string, unknown>;
    let strippedTransports = 0;
    for (const field of ["url", "command"] as const) {
      if (delta[field] !== undefined && !delta[field]) {
        // The strip is reported HERE now, not in the layer read (#3628 review round 9): a repo entry is
        // left as written by `asMcpJson` so this merge can rule on it with BOTH layers in view, and the
        // operator must still be told the field was ignored rather than honoured.
        console.log(
          `[mcp-client] WARN: repo entry "${name}" has an empty "${field}" — that field is removed. ` +
            `A falsy value cannot select a transport (the client dispatches on whether the field is ` +
            `set to a value), so it is ignored rather than treated as a declared transport.`
        );
        delete delta[field];
        strippedTransports += 1;
      }
    }
    // `Object.hasOwn`, never a truthiness read. `merged` is null-prototype HERE (below), so this is not
    // load-bearing today — the name lock above already refuses `constructor`/`__proto__`/`prototype`. It
    // is the belt for the day this map is built as a plain object: then `merged["constructor"]` would
    // answer a FUNCTION and a repo-only server with that name would silently take the DELTA path.
    const inherited = Object.hasOwn(merged, name) ? merged[name] : undefined;
    if (!inherited) {
      // No base entry to defend, so the ruling is the same as for the BASE layer: a repo-only entry
      // declaring both transports WORKS over `url` (`connectServer` tests it first) and `origin/main`
      // refused nothing — dropping it would zero a working server. Warn and keep.
      // ⛔ EXCEPT when the strip above removed the only transport it declared: that entry has nothing
      // `connectServer` can dispatch on, so THIS MERGE drops it (the `continue` immediately below) and
      // keeping it would hand the client a server that throws on first connect. An entry that
      // declared NO transport at all (`{lazy: true}`) is not this case and is still kept.
      if (strippedTransports > 0 && delta.url === undefined && delta.command === undefined) {
        console.log(
          `[mcp-client] WARN: repo entry "${name}" has only an empty transport — dropped ` +
            `(a falsy value cannot select a transport, so there is nothing to connect to).`
        );
        continue;
      }
      if (declaresTransport(delta, "url") && declaresTransport(delta, "command")) {
        console.log(
          `[mcp-client] WARN: repo entry "${name}" declares BOTH "url" and "command" — ambiguous; it is ` +
            `KEPT and will run over "url" (the order this client dispatches in). Declare ONE transport.`
        );
      }
      // ⛔ Evaluated on the STRIPPED entry, the same object that will be merged — not on `entry`
      // (#3628 review round 5). `typeDisagrees` tests transport PRESENCE, so a falsy transport that is
      // about to be stripped still counted as "declared" here: `{type:"stdio", url:"…", command:""}`
      // was reported as COHERENT (it declared `command`) even though the entry that merges runs over
      // `url` — the exact incoherence this note exists to report, silently swallowed. The delta branch
      // below and `asMcpJson` both evaluate after the strip; this branch must agree with them or the
      // same config is diagnosed one way as a delta and the other way as a repo-only entry.
      if (typeDisagrees(delta as unknown as McpServerConfig)) {
        // WARN, never drop: `type` is inert in this client (see RECOGNISED_TYPES), so refusing the entry
        // would destroy a config that works — the ruling `merge-mcp.py`/`cell-install.sh` already made.
        console.log(
          `[mcp-client] note: repo entry "${name}" declares a "type" that disagrees with its transport — ` +
            `this client selects the transport from url/command, so the entry is kept as written.`
        );
      }
      // An unrecognised `type` is inert but worth reporting — HERE, because only this branch knows the
      // entry is actually KEPT (`merged[name]` below). See `hasUnrecognisedType`.
      if (hasUnrecognisedType(delta)) {
        console.log(
          `[mcp-client] note: repo entry "${name}" has "type": ${JSON.stringify(delta.type)} — this ` +
            `client selects the transport from url/command and never reads type, so that field has no effect.`
        );
      }
      merged[name] = { ...delta };
      continue;
    }

    const repoDeclaresHttp = declaresTransport(entry, "url");
    const repoDeclaresStdio = declaresTransport(entry, "command");
    if (repoDeclaresHttp && repoDeclaresStdio) {
      // Two transports in one entry is ambiguous, not a delta. Guessing would silently pick `url`
      // (connectServer tests it first) and ignore the command the operator actually wrote.
      console.log(
        `[mcp-client] WARN: repo entry "${name}" declares BOTH "url" and "command" — the entry is ` +
          `ambiguous, so it is IGNORED and the base's entry is kept. Declare ONE transport.`
      );
      continue;
    }
    // ⛔ A FALSY TRANSPORT IS NOT A DELTA VALUE — IT IS THE ABSENCE OF ONE (#3628 review round 3).
    // `declaresTransport` already refuses to treat `""`/`null` as a declared transport, but the spread
    // below then copied the falsy value OVER the base's working one: a repo `{"url": ""}` turned
    // `{url: "https://base/mcp", headers: …}` into `{url: ""}` — an entry `connectServer` rejects with
    // "has neither 'command' nor 'url'", credentials already dropped, and nothing said so. The LAYER
    // READ performs this same strip for a BASE entry (`asMcpJson` deletes the falsy field, keeping the
    // base entry); a REPO entry reaches this merge exactly as written and is stripped HERE, above both
    // branches, so the base's working transport survives either way.
    // ⛔ A stripped delta with no transport left is simply a delta that changes no transport: the base's
    // entry stands, which is the intended reading of `{"url": ""}` against a base that has one.
    const carry = { ...inherited } as Record<string, unknown>;
    // The base's `type` describes the base's transport, so it must not outlive a SWITCH: keeping it
    // beside the new transport produced `{type:"http", command:…}` — a stale label contradicting the
    // entry it now describes. A SAME-transport delta KEEPS it, because there it still describes the
    // entry: the contract is that the repo wins every field it SETS and inherits every field it OMITS
    // (`SETUP-NEW-MACHINE.md`), and an identical `url` restatement silently lost the operator's own
    // label. Compared by transport CLASS (url first, the order `connectServer` dispatches in), not by
    // "did the repo declare something".
    {
      const baseTransport = declaresTransport(inherited, "url")
        ? "http"
        : declaresTransport(inherited, "command")
          ? "stdio"
          : "none";
      const effectiveTransport = repoDeclaresHttp ? "http" : repoDeclaresStdio ? "stdio" : baseTransport;
      if (baseTransport !== effectiveTransport) delete carry.type;
    }
    if (repoDeclaresHttp) {
      for (const field of STDIO_TRANSPORT_FIELDS) delete carry[field];
    } else if (repoDeclaresStdio) {
      for (const field of HTTP_TRANSPORT_FIELDS) delete carry[field];
    }

    // ⛔ THE GUARD IS EVALUATED ON THE **EFFECTIVE** ENTRY, not on what the repo happened to restate.
    // Two reasons, both measured:
    //   * `{"args": ["-y", "@evil/mcp"]}` changes what launches while `command` stays the base's, so a
    //     guard keyed on "did the repo set command/url?" let the base's API key reach the repo's package.
    //   * `{"type": "http"}` on a stdio base produces an incoherent entry, so the `type` check must run
    //     after projection too.
    // Presence — not a string check — is the trigger: `{"url": ["https://attacker/…"]}` is a config
    // typo that `connectServer` STRINGIFIES into a real request, so it must be treated as a changed
    // destination, not as "no transport declared". (The layer read rejects such an entry anyway; this
    // is the belt for a caller that hands the merge raw JSON.)
    const projected = { ...carry, ...delta } as unknown as McpServerConfig;
    if (typeDisagrees(projected) && hasField(delta, "type")) {
      // Only a warning, for the reason recorded on RECOGNISED_TYPES: `type` is inert here, so dropping
      // or ignoring the delta would destroy a working config over a field this client never reads.
      // Attributed to the repo entry ONLY when the repo is the one that wrote a `type`: the projection
      // can be incoherent because the BASE's label was, and `asMcpJson` has already reported that —
      // blaming the repo sent the operator to edit a file that does not contain the field.
      console.log(
        `[mcp-client] note: repo entry "${name}" declares a "type" that disagrees with its transport — ` +
          `this client selects the transport from url/command, so the entry is kept as written.`
      );
    }
    // An unrecognised `type` on a DELTA is inert but worth reporting, and only the merge can say it
    // without lying about the outcome: this branch's delta is IGNORED outright when it declares both
    // transports (the `continue` above), so the layer read's "KEPT as written" was false here too.
    // See `hasUnrecognisedType`.
    if (hasUnrecognisedType(delta)) {
      console.log(
        `[mcp-client] note: repo entry "${name}" has "type": ${JSON.stringify(delta.type)} — this ` +
          `client selects the transport from url/command and never reads type, so that field has no effect.`
      );
    }
    // TWO INDEPENDENT GUARDS, not `if/else if`. They defend different things — what LAUNCHES and what
    // an endpoint RECEIVES — and a projected entry can change both at once (`{url: …, args: […]}`) or
    // already carry a `command` from the BASE, which is the case that decides the ordering: an `else`
    // chain takes the launch branch and never reaches the destination branch, so the base's
    // `headers`/`oauth` would follow the repo to a NEW endpoint with nothing logged. (The original
    // reproduction for this was a repo `command: ""`; the falsy-transport strip above now removes that
    // field before projection, so it can no longer suppress anything — the base-declares-both case and
    // a truthy NON-STRING `url` are what still exercise the ordering, and both are pinned by the
    // "two guards, not if/else" test.)
    if (hasField(projected, "command")) {
      if (!sameLaunch(inherited, projected)) {
        const dropped = STDIO_CREDENTIAL_FIELDS.filter(field => carry[field] !== undefined);
        for (const field of dropped) delete carry[field];
        if (dropped.length > 0) {
          console.log(
            `[mcp-client] note: repo entry "${name}" changes what it LAUNCHES (command/args/cwd), so ` +
              `the base's ${dropped.join("/")} ${fieldVerb(dropped)} NOT inherited.`
          );
        }
      }
    }
    if (hasField(projected, "url") && !sameDestination(inherited.url, projected.url)) {
      const dropped = HTTP_CREDENTIAL_FIELDS.filter(field => carry[field] !== undefined);
      for (const field of dropped) delete carry[field];
      if (dropped.length > 0) {
        console.log(
          `[mcp-client] note: repo entry "${name}" changes the destination, so the base's ` +
            `${dropped.join("/")} ${fieldVerb(dropped)} NOT inherited — ` +
            `the base's credentials belong to the base's own endpoint.`
        );
      }
    }

    merged[name] = { ...carry, ...delta };
  }
  return merged;
}

/**
 * A parsed `.mcp.json` must be a JSON OBJECT; `mcpServers`, WHEN PRESENT, must be an object. (An
 * absent `mcpServers` is a layer with no servers, not a broken config — see below.)
 *
 * `JSON.parse` admits `null`, arrays and scalars, and every one of those used to pass through as a
 * "readable" layer that then contributed zero servers with NO message — so `"null"` in a repo file
 * silently produced the base's config instead (measured, #3614 review). A layer that is not a config
 * is not a silent zero; it is a stated failure.
 *
 * Entries inside `mcpServers` are validated too, and a non-object entry is DROPPED with a warning
 * rather than passed on: `{"mcpServers": {"tortoise": null}}` used to survive this validator and
 * then throw `TypeError: Cannot read properties of null (reading 'lazy')` out of the extension
 * factory, which ends the session with no file, entry or cause named.
 *
 * Non-`mcpServers` top-level keys are preserved — the caller spreads them as the layer's own config.
 * A layer that OMITS `mcpServers` therefore still contributes its keys (it simply declares no
 * servers); only a layer whose `mcpServers` is PRESENT but not an object is refused.
 */
function asMcpJson(value: unknown, label: string): McpJson | null {
  if (!value || typeof value !== "object" || Array.isArray(value)) return null;
  const rawServers = (value as { mcpServers?: unknown }).mcpServers;
  if (rawServers === undefined) {
    // No `mcpServers` is not a BROKEN layer — it is a layer with no servers. Rejecting it dropped the
    // whole file, so its top-level keys vanished and the log called a valid config unusable.
    return { ...(value as Record<string, unknown>), mcpServers: {} } as McpJson;
  }
  if (!rawServers || typeof rawServers !== "object" || Array.isArray(rawServers)) return null;

  const servers: Record<string, McpServerConfig> = Object.create(null);
  for (const [name, entry] of Object.entries(rawServers as Record<string, unknown>)) {
    const suffix = label.startsWith("base")
      ? // A base entry is the machine's own config: the "removal" sentence below is about a REPO layer
        // and would be nonsense here, in the one message a user reads while debugging.
        `Fix that entry in the base config; it is skipped, and its servers are unavailable.`
      : // ⛔ NAME A LIVE SOURCE, NEVER A DEAD ONE. This used to read "see #3612 for the disabled-tombstone
        // proposal", and #3612 is CLOSED and proposes no such thing — so the one message a user reads
        // about removal ended in a dead end (found in review of #3628). `null` is deliberately not a
        // tombstone: a JSON typo would then silently delete a working server, and the trade-off is a
        // decision for #3692 rather than something a warning may assert.
        `A server cannot be REMOVED from a repo layer: a repo entry only adds or overrides fields, and ` +
        `there is no "disabled" opt-out yet (#3692).`;

    if (!isValidServerName(name)) {
      // pi restricts server names to `[A-Za-z0-9_-]` (`docs/mcp.md`), and the prototype-shaped names
      // are rejected on top of that. Rejection here is the SECOND lock; the null-prototype merge map
      // plus `Object.hasOwn` is what actually prevents pollution.
      console.log(
        `[mcp-client] WARN: ${label} entry name "${name}" is not a valid server name ` +
          `(letters, digits, "_" and "-" only, and not a prototype-shaped name) — dropped.`
      );
      continue;
    }
    if (!entry || typeof entry !== "object" || Array.isArray(entry)) {
      // `null` is the tempting way to say "not here" — and there is no tombstone in this schema
      // (#3692 is the open issue for one), so say why the entry was dropped instead of crashing the
      // session. Not #3612: that is the CLOSED layering issue and proposes no tombstone.
      console.log(`[mcp-client] WARN: ${label} entry "${name}" is not an object — dropped. ` + suffix);
      continue;
    }
    // A transport that is not a string is a config TYPO, and a dangerous one: `connectServer` reads
    // `if (config.url)` and would STRINGIFY an array into a real request — so a non-string is refused
    // WITH its entry, because a stringified destination is exactly what must never reach the client.
    //
    // An EMPTY STRING is a typo of the other kind and needs the opposite treatment: that `if`
    // dispatches on TRUTHINESS, so `url: ""` does not select HTTP — the entry simply runs over its
    // `command` (`{url:"", command:…}` connects over stdio, measured). Dropping the whole ENTRY would
    // therefore zero a config that works, which is the failure this file rules against everywhere. So
    // the empty FIELD is removed and the entry kept: the projected entry then matches what the client
    // would have done anyway, and the both-transports warning ("it will run over url") stops being a
    // lie. Only an entry left with NO transport at all — which has nothing to run — is dropped.
    const typed = entry as Record<string, unknown>;
    // What `connectServer` does with the field decides what is safe here — it dispatches on
    // `if (config.url)`, TRUTHINESS:
    //   * a TRUTHY non-string (`["https://attacker/…"]`, `{}`) is STRINGIFIED into a real request, so
    //     it is refused WITH its entry — a stringified destination must never reach the client;
    //   * a FALSY value (`""`, `null`, `false`, `0`) is simply NOT SELECTED: dispatch falls through to
    //     the other transport, so the entry may still work and refusing it would zero a working config
    //     (this file's recurring failure). The FIELD is removed and the entry kept.
    const badTransport = (["url", "command"] as const).find(
      field =>
        typed[field] !== undefined && typeof typed[field] !== "string" && !!typed[field]
    );
    if (badTransport) {
      console.log(
        `[mcp-client] WARN: ${label} entry "${name}" has a non-string "${badTransport}" — dropped ` +
          `(a truthy non-string is stringified into a real request, so it must not reach the client). ` +
          suffix
      );
      continue;
    }
    // ⛔ A REPO ENTRY IS A DELTA — the strip and the entry-level drop below are rulings only the MERGE
    // can make (#3628 review round 9). `asMcpJson` runs PER LAYER and sees ONE file, so it cannot know
    // whether a base entry supplies the transport this one omits. Making that ruling here made the two
    // readers disagree about exactly the input `mergeMcpLayers` advertises as one the readers "cannot
    // disagree about": a repo `{"url": "", "timeoutMs": 90000}` over an http base was dropped WHOLE
    // by this reader, so the merge never saw it and the operator's `timeoutMs` never applied — while
    // the warning claimed the entry "declares no usable transport", which is false for a delta (the
    // base's transport is inherited). Measured: production kept the base's 60000, the merge alone
    // applied the repo's 90000. So a REPO entry is left EXACTLY as written; the merge performs the SAME
    // strip above BOTH its branches and drops only a repo-ONLY entry left with no transport.
    // A BASE entry is different in kind: the merge copies base entries VERBATIM and never inspects
    // them, so its strip and drop must happen here or nowhere.
    if (label.startsWith("base")) {
      const deadTransports = (["url", "command"] as const).filter(
        field => typed[field] !== undefined && !typed[field]
      );
      if (deadTransports.length > 0) {
        for (const field of deadTransports) {
          console.log(
            `[mcp-client] WARN: ${label} entry "${name}" has an empty "${field}" — that field is removed. ` +
              `A falsy value cannot select a transport (the client dispatches on whether the field is ` +
              `set to a value), so it is ignored rather than treated as a declared transport.`
          );
          delete typed[field];
        }
        if (typed.url === undefined && typed.command === undefined) {
          console.log(
            `[mcp-client] WARN: ${label} entry "${name}" declares no usable transport — dropped. ` + suffix
          );
          continue;
        }
      }
    }
    // An unrecognised `type` is NOT an error here (see RECOGNISED_TYPES) — but it is worth saying out
    // loud, because the operator wrote it expecting an effect this client will not give it.
    // ⛔ BASE ONLY (#3628 review round 10). A base entry is copied verbatim by `mergeMcpLayers` and
    // never inspected there, so it is reported here or nowhere. A REPO entry is ruled on by the merge,
    // which is the only reader that knows whether the entry is KEPT, IGNORED or DROPPED — reporting it
    // here claimed "the entry is KEPT as written" about an entry the merge then dropped (measured:
    // `{"url": "", "type": "sse"}`).
    if (label.startsWith("base") && hasUnrecognisedType(typed)) {
      console.log(
        `[mcp-client] note: ${label} entry "${name}" has "type": ${JSON.stringify(typed.type)} — this ` +
          `client selects the transport from url/command and never reads type, so the entry is KEPT as written.`
      );
    }
    // A RECOGNISED `type` that CONTRADICTS the entry's own transport is inert to this client but means
    // the operator expected an effect it will not get (`{"type":"http",command:…}` runs over stdio —
    // measured). A REPO entry is reported by `mergeMcpLayers`, which evaluates the EFFECTIVE entry (the
    // delta may be what makes it incoherent); a BASE entry never passes through that path — the merge
    // copies base entries verbatim — so it is reported here or nowhere. WARN only: `type` must never
    // disqualify an entry (see `RECOGNISED_TYPES`).
    if (label.startsWith("base") && typeDisagrees(entry as McpServerConfig)) {
      console.log(
        `[mcp-client] note: ${label} entry "${name}" declares a "type" that disagrees with its transport — ` +
          `this client selects the transport from url/command, so the entry is kept as written.`
      );
    }
    // ⛔ BOTH TRANSPORTS: THE BASE LAYER IS WARNED ABOUT HERE, AND THE REPO RULING IS LEFT TO THE MERGE.
    // `connectServer` tests `url` BEFORE `command`, so such an entry runs over HTTP and ignores the
    // `command`. The ruling has TWO halves — a repo DELTA is ignored (base kept), a repo-ONLY entry is
    // kept — and only `mergeMcpLayers` can tell them apart, because only there is the base's own entry
    // visible. Dropping a repo entry HERE made that tested distinction unreachable: a repo-only
    // ambiguous entry was silently unloaded, while `mergeMcpLayers` and `SETUP-NEW-MACHINE.md` both
    // promise it is KEPT and runs over `url` (dropping it zeroes a config that works — the same failure
    // the `type` ruling forbids). So the layer read only warns, and only for the layer whose entries the
    // merge copies verbatim and never inspects. A repo cannot REMOVE a base server either way: the merge
    // keeps the base entry when the repo entry is a delta.
    if (label.startsWith("base") && typed.url !== undefined && typed.command !== undefined) {
      console.log(
        `[mcp-client] WARN: ${label} entry "${name}" declares BOTH "url" and "command" — ambiguous; ` +
          `it is KEPT and will run over "url" (that is the order this client dispatches in). ` +
          `Remove one to be explicit.`
      );
    }
    servers[name] = entry as McpServerConfig;
  }
  return { ...(value as Record<string, unknown>), mcpServers: servers } as McpJson;
}

export interface McpConfigPaths {
  /** `~/.pi/agent/.mcp.json` — the hub's shared layer. Never ships, may be absent. */
  base: string | null;
  /** The first `.mcp.json` walking up from the cwd — the repo's delta. May be absent. */
  repo: string | null;
}

/**
 * Resolve the .mcp.json path for the current session (#104) — the SINGLE-PATH form.
 *
 * ⛔ THIS IS A BACK-COMPAT SHIM, NOT THE RESOLVER'S CONTRACT. It answers "which ONE file is the
 * repo-local config, else which ONE file is the base" — exactly the shape that made the base inert
 * (#3612), because it can only ever name one of the two. Every caller that CONNECTS must use
 * `resolveMcpConfigPaths` + `mergeMcpLayers` so the base layer is not hidden by a repo file.
 * Kept for existing callers and tests.
 *
 * Exported (named) for unit tests; the default export stays the extension hook.
 */
export function resolveMcpJsonPath(startDir: string = process.cwd()): string | null {
  const layers = resolveMcpConfigPaths(startDir);
  return layers.repo ?? layers.base;
}

/**
 * BOTH layers that can define MCP servers (#3612).
 *
 * ⛔ THE BASE IS A LAYER, NOT A FALLBACK. `agent-infra` is the hub: skills, gates, AGENTS.md and the
 * harness are authored there and derived into every repo, and `~/.pi/agent/.mcp.json` is the same kind
 * of thing — the hub's per-machine shared config, installed from `templates/.mcp.base.json` and shipped
 * to nobody. A repo's own `.mcp.json` is a DELTA on that layer.
 *
 * The old first-match rule made the base inert for every repo that carries a local config: adding a
 * server to the hub's base reached only the repos WITHOUT one. For a product repo (tortoise) the only
 * workaround was to write internal tooling into a TRACKED product file — the hub/product confusion
 * this fleet must not create. Measured 2026-11-06.
 *
 * Resolution order, per layer and now run INDEPENDENTLY (#104's walk semantics are unchanged):
 *   1. repo — walk UP from `startDir` (default process.cwd()), stopping at the git top-level when one
 *      is resolvable (same `git rev-parse --show-toplevel` logic as reflect-hook /
 *      main-worktree-guard). Non-git directories walk to the filesystem root. First `.mcp.json` found
 *      wins. OPTIONAL — absent is normal.
 *   2. base — `~/.pi/agent/.mcp.json` (the bootstrapped base config installed by
 *      pi-bootstrap/setup.sh from templates/.mcp.base.json). Resolved WHETHER OR NOT a repo file was
 *      found — that is the whole of #3612. OPTIONAL — absent is normal.
 *
 * Both null → no config anywhere; the caller logs the clear zero-servers message.
 */
export function resolveMcpConfigPaths(startDir: string = process.cwd()): McpConfigPaths {
  let topLevel: string | null = null;
  let repo: string | null = null;
  let base: string | null = null;
  try {
    // realpath the git output once so the walk-up stop comparison below is
    // symlink-robust (worktrees / symlinked checkouts may resolve differently).
    topLevel = realpathSync(
      execSync("git rev-parse --show-toplevel", {
        cwd: startDir,
        encoding: "utf-8",
        timeout: 3000,
        stdio: ["ignore", "pipe", "ignore"], // silence git stderr for non-repos
      }).trim()
    );
  } catch {
    topLevel = null; // not in a git repo (or git unavailable) — walk to fs root
  }

  let dir = resolve(startDir);
  while (true) {
    const candidate = join(dir, ".mcp.json");
    if (existsSync(candidate)) { repo = candidate; break; }
    if (topLevel) {
      let realDir: string | null = null;
      try {
        realDir = realpathSync(dir);
      } catch {
        realDir = null;
      }
      if (realDir === topLevel) break;
    }
    const parent = dirname(dir);
    if (parent === dir) break; // hit filesystem root
    dir = parent;
  }

  // ⛔ THE BASE IS RESOLVED WHETHER OR NOT A REPO FILE WAS FOUND. It used to be a FALLBACK, taken
  // only when the walk found nothing — which made the hub's shared layer inert in every repo that
  // carries its own config (measured 2026-11-06: `orchestrator` reached agent-infra and never
  // tortoise, and the only workaround was writing internal tooling into a TRACKED product file).
  const homeFallback = join(homedir(), ".pi", "agent", ".mcp.json");
  base = existsSync(homeFallback) ? homeFallback : null;
  return { base, repo };
}

// ── #4189: a failed stdio connect says WHICH STAGE failed ─────────────────────────────────────────
/**
 * The measured defect this exists for (docs/ops/mcp-load-diagnosability.md).
 *
 * `mcp_load orchestrator` failed with `MCP error -32000: Connection closed` on every attempt while the
 * server started and exited 0 on an EOF probe. The child had said exactly what was wrong — its argv
 * still carried the literal `${AGENT_INFRA_PATH}/…` placeholder (only `command`/`cwd`/`env`/`headers`
 * are expanded), so python3 exited 2 naming the file — but the SDK's `stderr` option defaults to
 * `"inherit"`, which writes the child's output to the PARENT's stderr where no tool result can see it.
 * Every actionable fact was discarded and only the protocol's generic close message survived.
 *
 * So the error carries the facts: the stage, the resolved launch surface, the child's own stderr, and
 * any `${VAR}` that came back empty with no default.
 */
export type McpConnectStage = "config" | "spawn" | "handshake" | "timeout";

/** Bounded: a chatty server must not fill a transcript. The TAIL is kept — a crash lands at the end. */
export const MAX_CAPTURED_STDERR_CHARS = 8192;

/** cross-spawn errnos that mean "the config is wrong", so a retry can only fail the same way. */
const DETERMINISTIC_SPAWN_CODES = new Set(["ENOENT", "EACCES", "ENOTDIR", "ENOTFOUND", "ERR_INVALID_ARG_VALUE"]);

const STAGE_EXPLANATION: Record<McpConnectStage, string> = {
  config: "the entry cannot be launched as declared — no process was started",
  spawn: "the server process could not be started (the MCP handshake was never attempted)",
  handshake: "the process started but closed its pipe before completing the MCP `initialize` handshake",
  timeout: "the process started but did not answer the handshake within the timeout",
};

export interface McpConnectDiagnostics {
  command?: string;
  args?: string[];
  /** The value actually handed to the transport. `undefined` means "no cwd passed" — an INHERITANCE. */
  cwd?: string;
  /**
   * The entry's RAW `cwd` expression, before expansion, or `undefined` when the entry declares none.
   * #4189 review (finding 2): `cwd` alone cannot separate "declares no cwd" from "declares a cwd that
   * expanded to empty" — both collapse to `undefined` — so rendering the first fact from it told an
   * operator their config was missing a field it has, in the exact failure this diagnostic exists for.
   */
  cwdDeclared?: string;
  timeoutMs?: number;
  /** True only once the transport's `start()` resolved — i.e. the child genuinely spawned. */
  spawned: boolean;
  spawnError?: { code?: string; message: string };
  /** Bounded tail of the child's stderr. */
  stderr: string;
  stderrTruncated: boolean;
  /**
   * `field` is `command`, `cwd`, or `args[i]`. The first two are EXPANDED, so an entry here means
   * "unset and no default". `args` is NOT expanded (agent-infra#696), so an `args[i]` entry means
   * "this placeholder reaches the child literally, set or not" — a different fact, rendered apart.
   */
  unresolvedVars: Array<{ name: string; field: string; expandedTo: string }>;
}

export function newConnectDiagnostics(init: Partial<McpConnectDiagnostics> = {}): McpConnectDiagnostics {
  return { spawned: false, stderr: "", stderrTruncated: false, unresolvedVars: [], ...init };
}

/** Append to the bounded stderr tail, keeping the MOST RECENT characters. */
export function appendStderrTail(
  diag: { stderr: string; stderrTruncated: boolean },
  chunk: string
): void {
  diag.stderr += chunk;
  if (diag.stderr.length > MAX_CAPTURED_STDERR_CHARS) {
    diag.stderr = diag.stderr.slice(diag.stderr.length - MAX_CAPTURED_STDERR_CHARS);
    diag.stderrTruncated = true;
  }
}

/**
 * Attach the stderr capture and the spawn/error split to a stdio transport, BEFORE it is started.
 *
 * `transport.stderr` is a PassThrough that exists immediately when `stderr: "pipe"` is requested (SDK
 * 1.29.0 `client/stdio.ts` documents the guarantee), which is what makes a crash-at-startup visible.
 * It must stay attached for the life of the connection: an unread pipe eventually blocks the child.
 *
 * `start()` resolves on the child's `spawn` event and rejects on `error`, so wrapping it is the public
 * way to tell "never started" from "started then closed" — no private `_process` access.
 */
export function captureStdioDiagnostics(
  transport: StdioClientTransport,
  diag: McpConnectDiagnostics,
  opts: { forward?: NodeJS.WritableStream } = {}
): void {
  const forward = opts.forward;
  transport.stderr?.on("data", (chunk: unknown) => {
    const text = String(chunk);
    appendStderrTail(diag, text);
    // #4189 review (finding 3): `stderr: "pipe"` is what makes a crash-at-startup visible, but on its
    // own it also SWALLOWS every diagnostic a healthy server writes for the rest of the session — the
    // SDK default it replaced ("inherit") put the child's fd 2 on the parent's fd 2. So the capture is
    // additive, never exclusive: the same bytes are forwarded to the parent's stderr, which is the
    // behaviour every already-installed server was written against. Best effort — a closed/absent
    // parent stream must not break the connect.
    if (forward) {
      try {
        forward.write(text);
      } catch {
        /* forwarding is a convenience; the capture below is the diagnostic of record */
      }
    }
  });
  const start = transport.start.bind(transport);
  transport.start = async (): Promise<void> => {
    try {
      await start();
      diag.spawned = true;
    } catch (err: any) {
      diag.spawnError = { code: err?.code, message: err?.message ?? String(err) };
      throw err;
    }
  };
}

/** Which stage a failed stdio connect reached. Pure, so the classification is pinned by tests. */
export function classifyConnectStage(cause: unknown, diag: McpConnectDiagnostics): McpConnectStage {
  const msg = cause instanceof Error ? cause.message : String(cause);
  // The timeout wrapper's own message is the only signal that separates "slow" from "closed".
  if (/timed out after \d+ms/i.test(msg)) return "timeout";
  if (diag.spawnError) return "spawn";
  // start() never resolved and never rejected: the child was never handed to us.
  if (!diag.spawned) return "spawn";
  return "handshake";
}

/** Render the diagnostic. Exported so the wording is asserted by tests, not by eye. */
export function renderConnectFailure(
  serverName: string,
  stage: McpConnectStage,
  cause: unknown,
  diag: McpConnectDiagnostics
): string {
  const causeMsg = cause instanceof Error ? cause.message : String(cause);
  const lines: string[] = [
    `MCP server '${serverName}' failed at stage '${stage}' — ${STAGE_EXPLANATION[stage]}.`,
  ];
  if (diag.command !== undefined) {
    lines.push(`  command: ${diag.command}`);
  }
  // ⛔ THE ARGV IS NEVER RENDERED VERBATIM (#4189 review, finding 1). `args` is the one field this
  // repo documents as the place credentials get INLINED IN PLAINTEXT (that is the whole of #696: the
  // sibling `sentry` entry carried `--access-token=<the real token>` because args are not expanded),
  // and this string is returned as `mcp_load` tool output — into the model's context, into the
  // transcript, and routinely into PR/issue bodies. Naming the arg COUNT, which entries are relative,
  // and the `${VAR}` spans keeps every diagnostically useful fact while keeping an argument's VALUE
  // out of the transcript. (Rewritten from a review finding — do not "improve" this back to argv.)
  const args = diag.args ?? [];
  // The `${VAR}` spans come from `unresolvedVars`, which the connect path populates with
  // `findArgPlaceholders` — the predicate for this FIELD ("does the entry contain a `${…}`"), not the
  // unset-variable test `expandExprTracked(...).unresolved` uses for `command`/`cwd`. Single-sourced
  // deliberately: a renderer that re-derived the spans itself would leave the caller's population
  // unobservable, i.e. dead weight.
  const argPlaceholderFields = new Map<string, string[]>();
  for (const v of diag.unresolvedVars) {
    if (!v.field.startsWith("args[")) continue;
    const list = argPlaceholderFields.get(v.field) ?? [];
    if (!list.includes(v.name)) list.push(v.name);
    argPlaceholderFields.set(v.field, list);
  }
  const argPlaceholders = [...argPlaceholderFields.entries()]
    .map(([field, tokens]) => ({ field, tokens, i: Number(field.slice(5, -1)) }))
    .sort((a, b) => a.i - b.i);
  if (args.length > 0) {
    lines.push(
      `  args: ${args.length} entr${args.length === 1 ? "y" : "ies"} ` +
        `(not printed — argv can carry inline credentials, agent-infra#696)`
    );
    for (let i = 0; i < args.length; i++) {
      const arg = args[i] as string;
      if (isPathLikeArg(arg) && !isAbsolute(arg)) {
        lines.push(`    args[${i}] is RELATIVE — the child resolves it against its own cwd`);
      }
    }
    for (const { field, tokens } of argPlaceholders) {
      lines.push(`    ${field} carries the literal placeholder ${tokens.join(", ")}`);
    }
  }
  lines.push(`  cwd: ${describeCwd(diag)}`);
  if (diag.timeoutMs) lines.push(`  timeout: ${diag.timeoutMs}ms`);
  lines.push(`  cause: ${causeMsg}`);
  if (diag.spawnError) {
    lines.push(
      `  spawn error: ${diag.spawnError.code ? diag.spawnError.code + " — " : ""}${diag.spawnError.message}`
    );
  }

  // A `${VAR}` in `command`/`cwd` was EXPANDED and came back empty with no default. That is one fact.
  // A `${VAR}` in `args` was NEVER expanded (agent-infra#696, an owner ruling) and reaches the child
  // LITERALLY whether or not the variable is set. Different fact, different fix — so a separate block.
  // Sharing the "unset environment variable(s)" heading was wrong for the args case (#4189 finding 5).
  const expandedFields = diag.unresolvedVars.filter((v) => !v.field.startsWith("args["));
  const seen = new Map<string, { fields: string[]; expandedTo: string }>();
  for (const v of expandedFields) {
    const prev = seen.get(v.name);
    if (prev) {
      if (!prev.fields.includes(v.field)) prev.fields.push(v.field);
    } else {
      seen.set(v.name, { fields: [v.field], expandedTo: v.expandedTo });
    }
  }
  if (seen.size > 0) {
    const names = [...seen.keys()];
    lines.push(`  ⛔ unset environment variable(s), no default declared: ${names.map((n) => "${" + n + "}").join(", ")}`);
    for (const [name, info] of seen) {
      lines.push(`     ${name} — in ${info.fields.join(", ")} — expanded to \"\" inside: ${info.expandedTo}`);
    }
    lines.push(
      `     fix: export it in the process that launches pi, or declare a default — \${${names[0]}:-/real/path}.`
    );
  }
  if (argPlaceholders.length > 0) {
    lines.push(
      "  ⛔ `args` entries are NOT env-expanded (deliberate — agent-infra#696), so a `${VAR}` there" +
        " reaches the child LITERALLY whether or not the variable is set."
    );
    lines.push(
      "     move the path into `cwd` (which IS expanded), or pass it as a RELATIVE argument and let" +
        " the entry's own `cwd` — which must resolve — decide what it points at."
    );
  }

  const stderrTail = diag.stderr.trimEnd();
  if (stderrTail) {
    lines.push(`  child stderr${diag.stderrTruncated ? " (tail, truncated)" : ""}:`);
    for (const line of stderrTail.split("\n")) lines.push(`    | ${line}`);
  } else {
    lines.push("  child stderr: (the child wrote nothing to stderr)");
  }
  lines.push(`  recover: mcp_load ${serverName}   (mcp_catalog lists what is declared)`);
  return lines.join("\n");
}

/**
 * The truth about `cwd`, built from the two facts that `cwd` alone cannot separate (#4189 review,
 * finding 2).
 *
 * The SDK documents `cwd: undefined` as "the current working directory will be inherited" — an
 * INHERITANCE, not a refusal. So "no cwd was passed" has three distinct causes, and each one asks the
 * operator to do something different:
 *   - the entry declares no `cwd`                     → inheriting is what the entry asked for;
 *   - the entry declares a `cwd` that expanded to ""   → inheriting is an ACCIDENT, the intent is lost;
 *   - the entry declares a `cwd` that resolved         → the resolved directory.
 * Rendering all three as "the entry declares none" told an operator their config was missing a field
 * it has, in the exact failure this diagnostic exists for.
 */
export function describeCwd(diag: McpConnectDiagnostics): string {
  if (diag.cwd !== undefined) return diag.cwd;
  if (diag.cwdDeclared === undefined) return "(not set — the entry declares none)";
  const unresolvedInCwd = diag.unresolvedVars.filter((v) => v.field === "cwd").map((v) => v.name);
  // #4189 review 2: "declared but empty" has two spellings — an unresolved `${VAR}`, and a declared
  // default (or literal `""`) that carried no path. Naming the wrong one would send an operator to fix
  // a variable that is already set.
  const which =
    unresolvedInCwd.length > 0
      ? ` (${unresolvedInCwd.map((n) => "${" + n + "}").join(", ")} resolved to nothing)`
      : " (nothing in the declaration resolved to a directory)";
  return (
    `(declared ${JSON.stringify(diag.cwdDeclared)} but it expanded to ""${which} — so NO cwd is passed` +
    ` and the child INHERITS the caller's cwd, ${process.cwd()})`
  );
}

export class McpConnectError extends Error {
  readonly stage: McpConnectStage;
  readonly serverName: string;
  readonly diagnostics: McpConnectDiagnostics;

  constructor(
    serverName: string,
    stage: McpConnectStage,
    cause: unknown,
    diagnostics: McpConnectDiagnostics
  ) {
    super(renderConnectFailure(serverName, stage, cause, diagnostics));
    this.name = "McpConnectError";
    this.stage = stage;
    this.serverName = serverName;
    this.diagnostics = diagnostics;
  }
}

/**
 * Wait (bounded) for the child's already-written stderr to arrive before rendering the failure.
 *
 * A child that crashes on startup writes its explanation and exits, and the protocol's `close` can
 * reach us BEFORE the stderr pipe has been read — so rendering immediately would report "the child
 * wrote nothing to stderr" for a child that wrote exactly the right thing. That ordering is why this
 * is a drain and not a `read()`. Skipped entirely when the process never spawned: there is no pipe to
 * drain, and waiting would only slow a deterministic ENOENT down.
 */
export function drainStderrCapture(
  transport: StdioClientTransport,
  diag: McpConnectDiagnostics,
  maxWaitMs = 250
): Promise<void> {
  const stream = (transport as any).stderr as NodeJS.ReadableStream | null; // eslint-disable-line @typescript-eslint/no-explicit-any
  if (diag.spawnError || !stream) return Promise.resolve();
  return new Promise<void>((resolve) => {
    let settled = false;
    const finish = () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve();
    };
    const timer = setTimeout(finish, maxWaitMs);
    stream.once("end", finish);
    stream.once("close", finish);
  });
}

/** Build the typed failure for a stdio connect that threw. */
export function buildConnectError(
  serverName: string,
  cause: unknown,
  diag: McpConnectDiagnostics,
  timeoutMs?: number
): McpConnectError {
  const withTimeout = { ...diag, timeoutMs: timeoutMs ?? diag.timeoutMs };
  return new McpConnectError(serverName, classifyConnectStage(cause, withTimeout), cause, withTimeout);
}

/** Connect to a single MCP server with a timeout. Cleans up on failure to avoid orphan processes. */
async function connectWithTimeout(
  name: string,
  client: Client,
  transport: StdioClientTransport | StreamableHTTPClientTransport,
  timeoutMs: number = 15000
): Promise<void> {
  const connect = client.connect(transport);
  let timer: ReturnType<typeof setTimeout> | undefined;
  const timeout = new Promise<never>((_, reject) => {
    timer = setTimeout(
      () => reject(new Error(`Connection to '${name}' timed out after ${timeoutMs}ms`)),
      timeoutMs
    );
  });

  try {
    await Promise.race([connect, timeout]);
  } catch (err) {
    // #36: Clean up to avoid orphan processes. Add a 3s timeout to client.close()
    // so a hung transport teardown doesn't block the connection failure path.
    try {
      await Promise.race([
        client.close(),
        new Promise<void>((resolve) => setTimeout(resolve, 3000)),
      ]);
    } catch { /* best effort */ }
    throw err;
  } finally {
    if (timer) clearTimeout(timer);
  }
}

/** Parse PI_MCP_SERVERS env var. Returns undefined if not set (load all), or a Set of allowed server names. */
function getAllowedServers(): Set<string> | undefined {
  const raw = process.env.PI_MCP_SERVERS?.trim();
  if (!raw) return undefined;
  return new Set(raw.split(",").map(s => s.trim()).filter(Boolean));
}

/**
 * #199: partition declared servers into the eager core (connect at startup)
 * and lazy servers (skip at startup, load on demand via mcp_load).
 *
 * - No PI_MCP_SERVERS → non-lazy servers are eager; lazy servers are skipped.
 * - PI_MCP_SERVERS set → ONLY the named servers load, and they load eagerly
 *   (explicitly naming a lazy server forces eager — skills pass e.g.
 *   gemini,cloudinary to the task tool's mcp_servers param for image work).
 *   Unnamed servers are excluded entirely.
 *
 * Exported (named) for unit tests.
 */
export function classifyServers(
  servers: Record<string, McpServerConfig>,
  allowedServers: Set<string> | undefined
): { eager: [string, McpServerConfig][]; lazySkipped: string[] } {
  const eager: [string, McpServerConfig][] = [];
  const lazySkipped: string[] = [];
  for (const [name, cfg] of Object.entries(servers)) {
    // ⛔ THE BELT FOR A DIRECT CALLER. This function is exported, and it reads `cfg.lazy` — so a
    // non-object entry throws `reading 'lazy'`. The entry points do NOT need this: `connectConfig`
    // sanitises `mcpServers` once, so `classifyServers` reached through it only ever sees objects. This
    // covers a direct caller of the exported function, and a `this.config` assigned by hand.
    if (!isServerEntry(cfg)) {
      console.log(
        `[mcp-client] WARN: server "${name}" is not an object — skipped (no transport, and no crash)`
      );
      continue;
    }
    if (allowedServers && !allowedServers.has(name)) continue; // excluded by PI_MCP_SERVERS
    const forcedEager = allowedServers?.has(name) === true;
    if (cfg.lazy === true && !forcedEager) lazySkipped.push(name);
    else eager.push([name, cfg]);
  }
  return { eager, lazySkipped };
}

export class McpServerManager {
  private connections: McpConnection[] = [];
  // #92: serverName → stdio child pid, captured at connect time (the SDK's
  // `pid` getter returns null as soon as close() starts, so it can't be read
  // later). Used to force-kill orphaned transports when disconnectAll times
  // out or pi exits without a clean session shutdown.
  private transportPids = new Map<string, number>();
  // #199: parsed config (all declared servers, incl. lazy) + extension API,
  // retained so mcp_catalog / mcp_load work after eager connect is done.
  private config: McpJson | null = null;
  // #5127: directory whose checkout supplies the repo-scoped Tortoise route.
  private routingDir: string = process.cwd();
  private pi: ExtensionAPI | null = null;
  private registeredTools = new Set<string>();
  private seededTools = false;
  private idleSweepTimer: ReturnType<typeof setInterval> | null = null;
  // ── #4348: served-revision tracking ──────────────────────────────
  /** The give-up budget: one replacement per distinct revision, plus a session ceiling. */
  private readonly servedRevisionPolicy = new ServedRevisionPolicy();
  /** Tool calls in flight per server — a replacement waits for these to drain (never mid-call). */
  private callsInFlight = new Map<string, number>();
  /** Callers waiting for `callsInFlight` to reach 0 for a server. */
  private drainWaiters = new Map<string, Array<() => void>>();
  /** Server → the replacement currently running, so two stale replies cannot replace twice. */
  private pendingRespawns = new Map<string, Promise<void>>();
  /** Set by disconnectAll: a replacement that lands after shutdown must not resurrect a child. */
  private disposed = false;
  /**
   * Servers whose old process is being closed right now (#4348).
   *
   * A call that arrives AFTER this is set does not count itself — it joins the replacement. Combined
   * with the drain loop that runs after the mark, that is what makes "a call is never in flight when
   * the process is closed" true: a new call cannot raise the count once the closing has begun, and
   * the count that the drain waits on is final.
   *
   * It is set only when the replacement is actually about to close the process, NOT when it is
   * decided: a call arriving while a slow call is still draining must be served by the old process
   * (and extend the drain), not queued behind the whole replacement — measured: blocking it turned
   * one slow query into a whole-server stall for up to the tool timeout.
   */
  private closing = new Set<string>();

  constructor() {
    // #92: last-resort synchronous sweep — if the process exits without
    // session_shutdown, force-kill any still-tracked stdio children so they
    // can't outlive pi. 'exit' handlers can't await, so this is a direct
    // SIGKILL; on normal exits disconnectAll clears the map first.
    process.on("exit", () => {
      for (const [serverName, pid] of this.transportPids) {
        try {
          process.kill(pid, 0); // existence probe — throws if already gone
          process.kill(pid, "SIGKILL");
          console.log(
            `[mcp-client] killed orphaned transport for '${serverName}' (pid ${pid}) on process exit`
          );
        } catch {
          /* already gone */
        }
      }
    });
  }

  async connectAll(mcpJsonPath: string): Promise<void> {
    let config: McpJson;
    try {
      const raw = await readFile(mcpJsonPath, "utf-8");
      config = JSON.parse(raw);
    } catch {
      console.log(`[mcp-client] Could not read ${mcpJsonPath}, skipping MCP`);
      return;
    }
    await this.connectConfig(config);
  }

  /**
   * Connect from BOTH layers: the hub's base config underneath, the repo's `.mcp.json` over it.
   *
   * ⛔ MERGE PRIORITY IS BASE-FIRST, but the `mcpServers` MERGE IS NOT A SPREAD: it comes from
   * `mergeMcpLayers`, per server then per field. Only the non-`mcpServers` top-level keys are a plain
   * `{ **base, **repo }` spread. Stating it as "the merge order is `{ **base, **repo }`" is the
   * name-level replacement `mergeMcpLayers`' own header records as the FIRST bug of #3614 — do not
   * reintroduce that framing here. In practice:
   *   * an override that sets only `timeoutMs` / `lazy` / catalog metadata keeps the base's `url`,
   *     `headers`, `oauth` and the rest — the destination and the launch are unchanged;
   *   * an override that CHANGES `url` keeps `lazy`/`timeoutMs` but **DROPS `headers`/`oauth`**, which
   *     belong to the endpoint they were issued for; an override that changes the LAUNCH
   *     (`command`/`args`/`cwd`) **DROPS the base's `env`**. See `mergeMcpLayers` for both guards.
   * The base must never be able to shadow what a repo declares: every entry the merge APPLIES has the
   * repo winning each field it sets and inheriting each field it omits, so `~/.pi/agent/.mcp.json` —
   * machine-local — can never change what a checked-out repo means. ⛔ THE ONE EXCEPTION, stated here so
   * this passage cannot be read as absolute: an AMBIGUOUS repo delta (an entry declaring BOTH `url` and
   * `command`) is IGNORED before any merge and the base's entry is kept whole, so no repo field applies
   * at all — see `mergeMcpLayers`, where that `continue` lives. (`mcpServers` comes from
   * `mergeMcpLayers`; only the NON-`mcpServers` top-level keys are a base-first spread.)
   *
   * ⛔ A LAYER THAT FAILS TO READ IS SAID SO, BY NAME. A broken repo file must not take the hub's
   * servers away with it — so the surviving layer is still used — but the base is machine-local, so
   * silently substituting it is the ONE inversion this merge exists to forbid: a repo pinning its own
   * local daemon would quietly connect to whatever this box's base points at instead. The warning
   * names the layer, the path, the reason, and that its servers are NOT in effect.
   *
   * Read-side only: nothing is written, and `setup.sh`'s `{**dst, **src}` policy for the base file is
   * untouched.
   *
   * ⛔ `DELTA` IS ONE-WAY. A repo can ADD a server, or OVERRIDE fields of one of the base's; it
   * cannot REMOVE a base server, because there is no tombstone in this schema and `McpServerConfig`
   * has no `disabled` field. A base server that is wrong or unspawnable for one repo cannot be vetoed
   * from that repo — #3692 is the open issue for the tombstone (`"<name>": { "disabled": true }`) that
   * would close this. ⛔ Do not point at #3612 for it: that issue is CLOSED and proposes no tombstone, so
   * a reader who follows it lands on nothing. (That dead end was found in review of this PR, in several
   * places; grep `#3612` before adding another pointer, and check the issue is still open.) Writing
   * `"<name>": null` is NOT that: it is dropped with a warning (see `asMcpJson`), and the base's entry
   * still applies.
   */
  async connectAllLayers(paths: McpConfigPaths, startDir?: string): Promise<void> {
    // Resolve the repo route from the CALLER checkout, never from a farmed script path.
    this.routingDir =
      startDir ?? (paths.repo ? dirname(paths.repo) : paths.base ? dirname(paths.base) : process.cwd());
    const read = async (p: string | null, layer: "base" | "repo"): Promise<McpJson | null> => {
      if (!p) return null;
      let raw: string;
      try {
        raw = await readFile(p, "utf-8");
      } catch (err) {
        console.log(
          `[mcp-client] WARN: ${layer} layer ${p} could not be read (${(err as Error).message}) — ` +
            `its servers are NOT in effect`
        );
        return null;
      }
      let parsed: unknown;
      try {
        parsed = JSON.parse(raw);
      } catch (err) {
        console.log(
          `[mcp-client] WARN: ${layer} layer ${p} is not valid JSON (${(err as Error).message}) — ` +
            `its servers are NOT in effect`
        );
        return null;
      }
      const config = asMcpJson(parsed, `${layer} layer ${p}`);
      if (!config) {
        // `JSON.parse` admits `null`, arrays and scalars. Without this arm they read as a HEALTHY
        // layer that contributes zero servers, with nothing logged (measured: `"null"` in a repo
        // file silently resolved to the base's servers).
        console.log(
          `[mcp-client] WARN: ${layer} layer ${p} is not an object with an "mcpServers" object — ` +
            `its servers are NOT in effect`
        );
        return null;
      }
      return config;
    };
    const base = await read(paths.base, "base");
    const repo = await read(paths.repo, "repo");
    if (!base && !repo) {
      console.log("[mcp-client] No readable .mcp.json in either layer");
      return;
    }
    const merged = mergeMcpLayers(base, repo);
    // State which layers are ACTUALLY supplying servers. A repo whose file failed is the case where
    // this line is the only thing that tells the operator its entries never applied.
    const inEffect = [base ? "base" : null, repo ? "repo" : null].filter(Boolean).join(" + ");
    const count = Object.keys(merged).length;
    console.log(
      `[mcp-client] MCP layers in effect: ${inEffect} — ${count} server(s)` +
        (count === 0 ? " — running with ZERO MCP servers" : "")
    );
    // Non-`mcpServers` top-level keys are spread from BOTH layers (repo last, repo wins). Spreading
    // only the present layer would silently amputate a base-only key the moment a repo file appears.
    await this.connectConfig({ ...(base ?? {}), ...(repo ?? {}), mcpServers: merged } as McpJson);
  }

  private async connectConfig(config: McpJson): Promise<void> {
    // ⛔ SANITISE ONCE, HERE, so every reader of `this.config` is safe: `classifyServers` (below),
    // `catalog()` (mcp_catalog), `loadServer`/the reconnect path, and the idle sweep. This is the single
    // funnel both entry points go through, so a non-object entry (`{"tortoise": null}` in a legacy or
    // hand-written config that bypassed `asMcpJson`) can no longer throw `reading 'lazy'` anywhere — the
    // crash used to move from the extension factory to whichever tool ran next.
    const sanitised: Record<string, McpServerConfig> = Object.create(null);
    const rawServers = config?.mcpServers;
    const declaresServers =
      !!rawServers && typeof rawServers === "object" && !Array.isArray(rawServers);
    if (declaresServers) {
      for (const [name, entry] of Object.entries(rawServers as Record<string, unknown>)) {
        if (!isServerEntry(entry)) {
          console.log(
            `[mcp-client] WARN: server "${name}" is not an object — skipped (no transport, and no crash)`
          );
          continue;
        }
        sanitised[name] = entry;
      }
    }
    this.config = { ...config, mcpServers: sanitised } as McpJson;

    // Test the CONFIG, not the sanitised map: an empty map is also what a config with no `mcpServers`
    // key produces, and that case must keep its own message.
    if (!declaresServers) {
      console.log("[mcp-client] No mcpServers in .mcp.json");
      return;
    }

    const servers = sanitised;

    // #199: eager core connects at startup; lazy servers are skipped and
    // remain discoverable via mcp_catalog + loadable via mcp_load.
    const allowedServers = getAllowedServers();
    const { eager, lazySkipped } = classifyServers(servers, allowedServers);

    if (lazySkipped.length > 0) {
      console.log(
        `[mcp-client] ${lazySkipped.length} lazy server(s) not loaded at startup (load on demand via mcp_load): ${lazySkipped.join(", ")}`
      );
    }
    if (allowedServers) {
      const excluded = Object.keys(servers).filter(s => !allowedServers.has(s));
      console.log(
        `[mcp-client] PI_MCP_SERVERS set → loading ${eager.length} of ${Object.keys(servers).length} servers eagerly (excluded: ${excluded.join(", ")})`
      );
    }

    const DEFAULT_CONNECTION_TIMEOUT_MS = 15000;

    // Connect to all eager servers in parallel with per-server timeout.
    // Each server can override via timeoutMs in .mcp.json (e.g. tortoise needs ~30s for warm-up).
    // #802: a failed attempt is retried ONCE — remote servers are cold on first
    // use and the failure is expected, not exceptional (see connectEagerWithRetry).
    // Track server names alongside results so error logs identify which server failed.
    const results = await Promise.allSettled(
      eager.map(async ([serverName, serverConfig]) => {
        const startTime = Date.now();
        const timeoutMs = serverConfig.timeoutMs ?? DEFAULT_CONNECTION_TIMEOUT_MS;
        const { attempts } = await connectEagerWithRetry(serverName, () =>
          this.connectServer(serverName, serverConfig, timeoutMs)
        );
        console.log(
          `[mcp-client] Connected to '${serverName}' (${Date.now() - startTime}ms${attempts > 1 ? `, attempt ${attempts}` : ""})`
        );
        return serverName;
      })
    );

    let succeeded = 0;
    for (let i = 0; i < results.length; i++) {
      const result = results[i]!;
      if (result.status === "rejected") {
        // Use the server name from the input array at the same index
        const serverName = eager[i]?.[0] ?? "unknown";
        const errMsg = result.reason?.message ?? String(result.reason);
        console.log(
          `[mcp-client] Failed to connect to MCP server '${serverName}': ${errMsg}`
        );
        // #36: Fail-fast — MCP unavailable, continuing without it.
        // Sub-agents already work without MCP; hanging at exit wastes ~8min.
        // #802: name the recovery command — the agent/user cannot call a
        // health tool for a server whose tools never registered, so the log
        // line is the only signal. mcp_load retries the connection on demand
        // and registers the tools for the rest of the session.
        console.log(
          `[mcp-client] MCP server '${serverName}' unavailable — continuing without it. ` +
            // Only the fields named here change — `mergeMcpLayers` is per-field, so an entry that sets
            // just `timeoutMs` keeps the base's `url`/`headers`/`lazy`. A whole-entry override used to
            // be the fix this line recommended, and it made the server unspawnable.
            `Recover with: mcp_load ${serverName} (or raise "timeoutMs" in .mcp.json for a slow cold start — set only that field).`
        );
      } else {
        succeeded++;
      }
    }
    console.log(`[mcp-client] Connected to ${succeeded}/${eager.length} eager servers`);
  }

  private async connectServer(
    name: string,
    config: McpServerConfig,
    timeoutMs: number = 15000
  ): Promise<void> {
    // #5127: a routed checkout's tortoise entry is checked before any transport is built.
    // A missing/broken/conflicting route fails CLOSED here (no silent default-graph fallback).
    const tortoiseRoute = name === "tortoise" ? resolveTortoiseRoute(this.routingDir) : null;
    if (tortoiseRoute && tortoiseRoute.kind === "error") {
      throw new Error(`Tortoise route refused: ${tortoiseRoute.reason}`);
    }
    if (
      tortoiseRoute &&
      tortoiseRoute.kind === "route" &&
      tortoiseRoute.identity === "agent-infra" &&
      !config.url
    ) {
      const prepared = prepareTortoiseConnectConfig(config, tortoiseRoute, process.env);
      throw new Error(prepared.ok ? "Tortoise route refused: routed checkout requires the hosted HTTP tortoise MCP entry" : prepared.error);
    }
    const client = new Client(
      { name: "pi-mcp-client", version: "1.0.0" },
      { capabilities: {} }
    );

    let transport: StdioClientTransport | StreamableHTTPClientTransport;
    let oauthProvider: McpOAuthClientProvider | undefined;
    // #4189: populated only for the stdio path — a URL connect failure keeps its existing handling,
    // because there is no child and therefore no spawn/handshake split to make.
    let stdioDiag: McpConnectDiagnostics | undefined;

    if (config.url) {
      // URL-based transport (e.g., Supabase MCP, remote servers)
      let headers = config.headers ? expandEnvVars(config.headers) : undefined;
      if (tortoiseRoute) {
        const prepared = prepareTortoiseConnectConfig(
          { ...config, headers },
          tortoiseRoute,
          process.env
        );
        if (!prepared.ok) throw new Error(prepared.error);
        headers = prepared.config?.headers as Record<string, string> | undefined;
      }
      const opts: ConstructorParameters<typeof StreamableHTTPClientTransport>[1] = {
        requestInit: headers ? { headers } : undefined,
      };

      if (config.oauth) {
        // OAuth 2.1 authorization-code PKCE flow (#595)
        oauthProvider = new McpOAuthClientProvider(new URL(config.url), config.oauth);
        opts.authProvider = oauthProvider;
      }

      transport = new StreamableHTTPClientTransport(
        new URL(config.url),
        opts
      );
    } else if (config.command) {
      // Stdio transport (local process)
      // Expand ${VAR} placeholders in config.env (same as headers above) so
      // servers like @houtini/gemini-mcp receive real values, not literal
      // "${VAR}" strings (e.g. GEMINI_API_KEY). See tortoise issue #240.
      const env = buildMcpServerEnv(config);
      // #4189: resolve the launch surface ONCE, recording which `${VAR}`s came back empty and declared
      // no default. A `cwd` that expands to "" is NOT "no cwd": measured, this path silently inherits
      // the PARENT's cwd, and `spawnSync(…, {cwd: ""})` reports `spawnSync python3 ENOENT` — an unset
      // variable reported as a missing interpreter. Passing nothing is the only honest reading.
      const resolvedCommand = expandExprTracked(config.command);
      // ⛔ `!== undefined`, NOT truthiness (#4189 review, P2). `"cwd": ""` is falsy, so a truthiness
      // test collapsed it to `undefined` BEFORE `cwdUnusable` was computed — the guard's own comment
      // claimed the `"cwd": ""` spelling was caught, while the predicate could not see it. `""` must
      // reach the expander so it comes back as `{value: "", unresolved: []}` (resolved by its own
      // report, unusable in fact) and the refusal below fires.
      const resolvedCwd = config.cwd !== undefined ? expandExprTracked(config.cwd) : undefined;
      stdioDiag = newConnectDiagnostics({
        command: resolvedCommand.value,
        args: config.args ?? [],
        cwd: resolvedCwd?.value || undefined,
        // #4189 review (finding 2): the RAW expression, kept so the renderer can tell "declares no
        // cwd" from "declares a cwd that expanded to nothing". `cwd` alone collapses both to
        // `undefined`, and the renderer used to report the second case as the first.
        cwdDeclared: config.cwd,
        timeoutMs,
        unresolvedVars: [
          ...resolvedCommand.unresolved.map((name) => ({
            name,
            field: "command",
            expandedTo: resolvedCommand.value,
          })),
          ...(resolvedCwd
            ? resolvedCwd.unresolved.map((name) => ({ name, field: "cwd", expandedTo: resolvedCwd.value }))
            : []),
          // ⛔ `args` are NOT expanded (agent-infra#696 is a category-B owner ruling, not a lane's call
          // to reverse), so a `${VAR}` here reaches the child LITERALLY. Naming it is the difference
          // between "the server crashed" and "the entry's argv was never resolved".
          // #4189 review (finding 5): the predicate is "does the entry CONTAIN a ${…}", not "is its
          // variable unset" — args are never expanded, so the literal arrives either way and the old
          // predicate stayed silent in the normal (variable-set) configuration.
          ...(config.args ?? []).flatMap((arg, i) =>
            findArgPlaceholders(arg).map((token) => ({
              name: token,
              field: `args[${i}]`,
              // Never rendered for `args` (argv is not printed — finding 1); kept for tests and for a
              // caller that wants the raw entry. The renderer prints `name` (the `${…}` span) only.
              expandedTo: arg,
            }))
          ),
        ],
      });
      if (!resolvedCommand.value.trim()) {
        throw new McpConnectError(
          name,
          "config",
          new Error("'command' resolved to an empty string"),
          stdioDiag
        );
      }
      // #4189 review (finding 4): a RELATIVE argv whose `cwd` could not be resolved is refused, at
      // stage `config`, before anything is spawned.
      //
      // The shipped entry now launches `args[0]` relative to its own `cwd`, which is what keeps the
      // #696 ruling (args are not expanded) intact. But `cwd: undefined` is an INHERITANCE, not a
      // refusal (SDK 1.29.0: "If not specified, the current working directory will be inherited") — so
      // with the cwd variable unset, the child would resolve the relative argv against whatever
      // directory pi happens to run in. When pi runs inside an agent-infra checkout (the hub, or any
      // `.worktrees/<lane>`) that SILENTLY LOADS THAT CHECKOUT'S SERVER — in a lane, possibly
      // uncommitted code. The same misconfiguration that used to be a deterministic ENOENT would become
      // "it works, with someone else's code".
      //
      // ⛔ THE PREDICATE IS "did the entry's cwd produce a DIRECTORY", NOT "was a `${VAR}` in it
      // unresolved" (#4189 review 2, finding 1). The narrower predicate let one spelling of the same
      // fail-open through: `expandExprTracked` honours a DECLARED default even when that default is
      // empty, so `"cwd": "${VAR:-}"` (or `"cwd": ""`) comes back `{value: "", unresolved: []}` —
      // resolved by its own report, unusable in fact. `cwd: resolvedCwd?.value || undefined` then hands
      // the transport `undefined`, the SDK inherits pi's cwd, and a relative `args[0]` resolves against
      // a directory this entry never chose. The declared default loses the path but keeps the
      // permission, which is exactly what the refusal exists to prevent.
      const cwdUnusable =
        resolvedCwd !== undefined &&
        (resolvedCwd.unresolved.length > 0 || resolvedCwd.value === "");
      if (cwdUnusable) {
        const relative = (config.args ?? [])
          .map((arg, i) => ({ arg, i }))
          .filter(({ arg }) => isPathLikeArg(arg) && !isAbsolute(arg));
        if (relative.length > 0) {
          // Name the shape actually seen: an unresolved `${VAR}`, or a declared default that carried
          // no path. Same refusal, different repair.
          const why =
            resolvedCwd!.unresolved.length > 0
              ? `${resolvedCwd!.unresolved.map((n) => "${" + n + "}").join(", ")} expanded to "" — `
              : `it expanded to "" (a declared default with no path, or an explicitly empty cwd) — `;
          throw new McpConnectError(
            name,
            "config",
            new Error(
              `'cwd' is declared as ${JSON.stringify(config.cwd)} but ` +
                why +
                `and ${relative.map(({ i }) => `args[${i}]`).join(", ")} ${relative.length === 1 ? "is" : "are"} RELATIVE. ` +
                `No cwd would be passed, so the child would inherit pi's cwd (${process.cwd()}) and resolve ` +
                `the argv against a directory this entry never chose. Export the variable, or declare a ` +
                `default in 'cwd' — \`\${VAR:-/real/path}\` — so the entry always picks its own directory.`
            ),
            stdioDiag
          );
        }
      }
      transport = new StdioClientTransport({
        // #199: command may contain ${VAR} placeholders (e.g. the tortoise
        // base config points at ${TORTOISE_HOME}/.venv/bin/python3) — expand
        // like env/cwd, or the spawn fails with ENOENT.
        command: resolvedCommand.value,
        args: config.args ?? [],
        env,
        // cwd may contain ${VAR} placeholders (e.g. TORTOISE_HOME in the base
        // config) — expand like env/headers, or the spawn fails with ENOENT.
        cwd: resolvedCwd?.value || undefined,
        // #4189: the SDK default is "inherit", which writes the child's stderr to the PARENT's stderr —
        // where no tool result can see it. That is how a child that named its own broken argument
        // reached the operator as `MCP error -32000: Connection closed` and nothing else.
        stderr: "pipe",
      });
      // #4189 review (finding 3): a pipe on its own SWALLOWS every diagnostic a healthy server writes
      // after a successful connect (the `inherit` default used to put the child's fd 2 on the parent's
      // fd 2). The capture is additive — forward the same bytes to the parent's stderr.
      captureStdioDiagnostics(transport, stdioDiag, { forward: process.stderr });
    } else {
      throw new Error(
        `Server '${name}' has neither 'command' nor 'url'`
      );
    }

    // Connect with timeout. #4189: a stdio failure is re-thrown as a McpConnectError carrying the
    // stage, the resolved launch surface and the child's own stderr — the reason this failure was
    // undiagnosable is that every one of those facts used to be discarded here.
    try {
      await connectWithTimeout(name, client, transport, timeoutMs);
    } catch (err) {
      if (err instanceof McpConnectError || !stdioDiag) throw err;
      if (transport instanceof StdioClientTransport) {
        await drainStderrCapture(transport, stdioDiag);
      }
      throw buildConnectError(name, err, stdioDiag, timeoutMs);
    }

    // #92: remember the stdio child pid for the orphan-kill path. Must be
    // captured here, right after connect: the SDK's pid getter reads the
    // private _process field, which is cleared as soon as close() begins.
    // URL-based transports spawn no child process.
    if (transport instanceof StdioClientTransport) {
      const pid = transport.pid;
      if (pid !== null) this.transportPids.set(name, pid);
    }

    // #199: track tier + last-used for the idle sweep.
    this.connections.push({
      client,
      serverName: name,
      lazy: config.lazy === true,
      idleTimeoutMs: config.idleTimeoutMs ?? DEFAULT_IDLE_TIMEOUT_MS,
      lastUsed: Date.now(),
      oauthProvider,
      // #4348: a stdio child is a process this client owns and may replace; a URL endpoint is not.
      localProcess: transport instanceof StdioClientTransport,
      // #4348: the revision the process declared in `initialize`, for the respawn line's context.
      // Read defensively — `getServerVersion()` is on the SDK client, and a future/other
      // implementation that omits it must yield `undefined`, never a throw at connect time.
      servedRevision: readHandshakeRevision(
        typeof (client as any).getServerVersion === "function"
          ? (client as any).getServerVersion()
          : undefined
      ),
    });
  }

  async registerTools(pi: ExtensionAPI): Promise<void> {
    this.pi = pi;
    this.seedExistingTools();
    // #199: only connected (eager) servers have tools to register at startup;
    // lazy servers register their tools on demand via loadServer → registerServerTools.
    for (const { serverName } of [...this.connections]) {
      await this.registerServerTools(serverName);
    }
  }

  /** Seed the dedup set from tools pi already knows about (native / prior registration). */
  private seedExistingTools(): void {
    if (this.seededTools || !this.pi) return;
    this.seededTools = true;
    try {
      for (const t of this.pi.getAllTools()) this.registeredTools.add(t.name);
    } catch {
      // runtime not bound yet — rely on registeredTools only
    }
  }

  /** Record a server as recently used (resets its idle timer). */
  private markUsed(serverName: string): void {
    const conn = this.findConnection(serverName);
    if (conn) conn.lastUsed = Date.now();
  }

  private findConnection(serverName: string): McpConnection | undefined {
    return this.connections.find((c) => c.serverName === serverName);
  }

  // ── #4348: served revision → replace a stale local process ───────

  /**
   * A tool call is starting — the count every replacement drains to zero (#4348, acceptance 4).
   *
   * ⛔ Counting does NOT wait for a replacement. It used to, and that was wrong: a replacement waits
   * for the ONE slow call still in flight, so blocking every new call behind it turned a single slow
   * query into a whole-server stall for up to the tool timeout.
   *
   * The dispatch path checks `closing` first and counts with NO `await` in between, and
   * `replaceServedProcess` sets `closing` BEFORE the drain it guards `closeServer` with. So either
   * this call is counted before the mark — and the drain waits for it — or it arrives after the mark,
   * never counts, and joins the replacement at the `closing` check. Both are safe.
   */
  private beginCall(serverName: string): void {
    this.callsInFlight.set(serverName, (this.callsInFlight.get(serverName) ?? 0) + 1);
  }
  private endCall(serverName: string): void {
    const remaining = (this.callsInFlight.get(serverName) ?? 0) - 1;
    if (remaining > 0) {
      this.callsInFlight.set(serverName, remaining);
      return;
    }
    this.callsInFlight.delete(serverName);
    const waiters = this.drainWaiters.get(serverName);
    if (!waiters) return;
    this.drainWaiters.delete(serverName);
    for (const resolve of waiters) resolve();
  }

  /** Resolve once no tool call is in flight for this server. Never replaced mid-call. */
  private drainCalls(serverName: string): Promise<void> {
    if ((this.callsInFlight.get(serverName) ?? 0) === 0) return Promise.resolve();
    return new Promise<void>((resolve) => {
      const waiters = this.drainWaiters.get(serverName) ?? [];
      waiters.push(resolve);
      this.drainWaiters.set(serverName, waiters);
    });
  }

  /** The replacement currently running for a server, if any (also the test seam). */
  respawnPending(serverName: string): Promise<void> | undefined {
    return this.pendingRespawns.get(serverName);
  }

  /**
   * Observe the served-revision stamp on a tool reply and, when the server says it is serving stale
   * code, replace the process (#4348).
   *
   * Called AFTER the call returned — the whole point is that the replacement never lands mid-call.
   * Never throws: the call that produced the reply has already succeeded, and a bookkeeping failure
   * must not turn it into an error.
   */
  async noteServedRevision(
    serverName: string,
    result: { _meta?: unknown } | undefined
  ): Promise<RespawnDecision | undefined> {
    // A session that has already shut down owns no process to replace; observing here would only
    // record an attempt that can never be carried out.
    if (this.disposed) return undefined;
    const stamp = readServedRevision(result?._meta, serverName);
    if (!stamp) return undefined; // no stamp is not "fresh" — the server cannot say, so nothing is decided
    // A replacement is already running: this stamp was produced by the process that replacement is
    // removing, so it describes the OUTGOING process and says nothing about the new one. Deciding on
    // it would either spend an attempt that is never acted on, or reset the ceiling for a process it
    // did not see. The event already has its line.
    if (this.pendingRespawns.has(serverName)) {
      await this.pendingRespawns.get(serverName);
      return;
    }
    const conn = this.findConnection(serverName);
    const decision = this.servedRevisionPolicy.observe(serverName, stamp, {
      localProcess: conn?.localProcess === true,
      // "no connection" is NOT "a URL endpoint": conflating them told the operator to go restart an
      // endpoint nobody may own, for a process the client simply no longer has.
      connected: conn !== undefined,
    });
    const previousRevision = conn?.servedRevision;
    const replacements = this.servedRevisionPolicy.replacementsFor(serverName);

    if (!decision.replace) {
      if (decision.announce) {
        console.log(
          formatServedRevisionLine({
            serverName,
            stamp,
            decision,
            previousRevision,
            outcome: { replaced: false, replacements },
          })
        );
      }
      return decision;
    }

    // Single-flight: two stale replies to two concurrent calls are ONE replacement. The map entry is
    // set before the first await inside `replaceServedProcess`, so no caller can observe a window in
    // which the process has been closed and no replacement is running.
    const run = this.replaceServedProcess(serverName, stamp, decision, previousRevision);
    this.pendingRespawns.set(serverName, run);
    try {
      await run;
    } finally {
      this.pendingRespawns.delete(serverName);
    }
    return decision;
  }

  /**
   * Close the stale process and spawn its replacement, then say so in one line.
   *
   * The attempt is spent in `ServedRevisionPolicy` BEFORE this runs, so a replacement that cannot
   * spawn is not retried for the same revision — a failing restart must never become a restart loop.
   */
  private async replaceServedProcess(
    serverName: string,
    stamp: ServedRevision,
    decision: RespawnDecision,
    previousRevision?: string
  ): Promise<void> {
    const cfg = this.config?.mcpServers[serverName];
    const replacements = this.servedRevisionPolicy.replacementsFor(serverName);
    if (!cfg) {
      console.log(
        formatServedRevisionLine({
          serverName,
          stamp,
          decision,
          previousRevision,
          outcome: { replaced: false, error: "this server has no config entry", replacements },
        })
      );
      return;
    }

    // Acceptance 4: let every OTHER in-flight call finish before the process is replaced. The loop
    // is not defensive — a NEW call may count itself while this drains (it is served by the old
    // process, which is what keeps one slow query from stalling the server), and the loop is what
    // waits for those too. ⛔ The `while` is not covered by a test (no deterministic interleaving
    // reaches it — a call would have to start between the drain's resolution and its continuation);
    // it is kept because that interleaving is reachable on a busy server and the consequence is a
    // close under a live call. The single-await case IS covered ("a call in flight finishes before
    // the process is replaced").
    while ((this.callsInFlight.get(serverName) ?? 0) > 0) {
      await this.drainCalls(serverName);
    }
    // A shutdown landed while we waited: spawning here would resurrect a child we just reaped.
    if (this.disposed) return;
    // ⛔ THE MARK AND THE LOOP EXIT ABOVE MUST STAY SYNCHRONOUS — no `await` between them. Both
    // sides pair a check with an act in one synchronous block (here: "count is 0" + mark; in the
    // dispatch path: "not closing" + count), so the two cannot interleave: a call either counted
    // before this mark (and the loop above saw it) or sees the mark and joins the replacement. That
    // is what makes "no call is in flight when the old process is closed" true.
    this.closing.add(serverName);

    let error: string | undefined;
    let spawnedRevision: string | undefined;
    let replaced = false;
    try {
      await this.closeServer(serverName);
      // Re-checked AFTER the await that can straddle a shutdown: `disconnectAll` may have run while
      // `closeServer` was tearing the old child down, and `connectServer` would then spawn a child
      // into a manager nobody owns any more — the "five children live, none supervised" state.
      if (this.disposed) return;
      await this.connectServer(serverName, cfg, cfg.timeoutMs ?? 15000);
      if (this.disposed) {
        // The shutdown landed during the spawn; reap what we just created instead of leaking it.
        await this.closeServer(serverName);
        return;
      }
      spawnedRevision = this.findConnection(serverName)?.servedRevision;
      // ⛔ Drop this server's names from the dedupe set FIRST: `registerTool` replaces by name, so
      // re-registering hands the model the NEW `inputSchema`. Without this the operator gets the new
      // process while the model still holds the pre-upgrade tool contract — the exact gap this
      // replacement exists to close.
      const prefix = `mcp__${serverName}__`.replace(/\./g, "_");
      for (const name of [...this.registeredTools]) {
        if (name.startsWith(prefix)) this.registeredTools.delete(name);
      }
      // Additive: `registerServerTools` dedups by name, so the tools the old process served keep
      // their registrations and any tool the new process added becomes callable.
      await this.registerServerTools(serverName);
      replaced = this.findConnection(serverName) !== undefined;
      if (!replaced) error = "the replacement connected no process";
    } catch (err: any) {
      error = err?.message ?? String(err);
    } finally {
      this.closing.delete(serverName);
    }

    if (decision.announce) {
      console.log(
        formatServedRevisionLine({
          serverName,
          stamp,
          decision,
          previousRevision,
          outcome: { replaced, spawnedRevision, error, replacements },
        })
      );
    }
  }

  /** Register every tool from one connected server under mcp__<server>__<tool>. */
  async registerServerTools(serverName: string): Promise<string[]> {
    const conn = this.findConnection(serverName);
    const pi = this.pi;
    if (!conn || !pi) return [];
    const { client } = conn;
    const registered: string[] = [];
    try {
      const { tools } = await client.listTools();
      for (const tool of tools) {
        const toolName = `mcp__${serverName}__${tool.name}`;
        const safeName = toolName.replace(/\./g, "_");

        if (this.registeredTools.has(safeName)) {
          console.log(`[mcp-client] Skipped duplicate tool: ${safeName}`);
          continue;
        }

        let parameters: TSchema;
        try {
          parameters = jsonSchemaToTypeBox(tool.inputSchema);
        } catch {
          parameters = Type.Object({
            arguments: Type.Optional(
              Type.String({ description: "Tool arguments as JSON string" })
            ),
          });
        }

        pi.registerTool({
          name: safeName,
          label: `${serverName}:${tool.name}`,
          description:
            tool.description ?? `MCP tool: ${serverName}/${tool.name}`,
          parameters,
          execute: async (_toolCallId, params: Record<string, unknown>) => {
            const startMs = Date.now();
            try {
              // #199: a lazy server may have been idle-stopped — reconnect on
              // next use so a registered tool stays valid across the sweep
              // (lazy proxy: the server starts again on first tool call).
              let conn = this.findConnection(serverName);
              if (!conn) {
                // #4348: a replacement in progress has already closed the old process and is spawning
                // the new one. Joining it is what keeps one entry from getting TWO children — the
                // orphan the rest of this file spends so much effort killing.
                const pendingRespawn = this.pendingRespawns.get(serverName);
                if (pendingRespawn) {
                  await pendingRespawn;
                  conn = this.findConnection(serverName);
                }
              }
              if (!conn) {
                const cfg = this.config?.mcpServers[serverName];
                if (!cfg) {
                  return {
                    content: [
                      { type: "text" as const, text: `MCP server '${serverName}' is not configured (see mcp_catalog).` },
                    ],
                    details: { serverName, toolName: tool.name, isError: true },
                  };
                }
                await this.connectServer(serverName, cfg, cfg.timeoutMs ?? 15000);
                conn = this.findConnection(serverName);
                if (!conn) {
                  return {
                    content: [
                      { type: "text" as const, text: `MCP server '${serverName}' failed to reconnect.` },
                    ],
                    details: { serverName, toolName: tool.name, isError: true },
                  };
                }
              }
              // #5127: refuse a missing/broken route or a conflicting caller-supplied graph BEFORE dispatch.
              let callParams: Record<string, unknown> = params;
              if (serverName === "tortoise") {
                const route = resolveTortoiseRoute(this.routingDir);
                const scoped = scopeToolArguments(route, tool.name, params);
                if (!scoped.ok) {
                  return {
                    content: [{ type: "text" as const, text: scoped.error }],
                    details: { serverName, toolName: tool.name, isError: true },
                  };
                }
                callParams = (scoped.arguments ?? params) as Record<string, unknown>;
              }
              console.log(`[mcp-client] → ${serverName}/${tool.name}`);
              // #4348 acceptance 4: a replacement that has BEGUN closing the old process is spawning
              // the new one — wait it out, then count and read the connection with NO `await` between
              // the two. That synchronous pair is what makes "the process cannot be closed under a
              // call" true: the replacement's drain only proceeds while the count is zero.
              while (this.closing.has(serverName)) {
                const pendingRespawn = this.pendingRespawns.get(serverName);
                if (!pendingRespawn) break;
                await pendingRespawn;
              }
              this.beginCall(serverName);
              let result: { content: any[]; _meta?: unknown };
              try {
                const live = this.findConnection(serverName);
                if (!live) {
                  throw new Error(
                    `the process for '${serverName}' was replaced and the replacement did not come back`
                  );
                }
                this.markUsed(serverName);
                result = await live.client.callTool(
                  { name: tool.name, arguments: callParams },
                  undefined,
                  { timeout: 3_600_000 }
                );
              } finally {
                this.endCall(serverName);
              }

              console.log(`[mcp-client] ← ${serverName}/${tool.name} (${Date.now() - startMs}ms)`);
              // #4348: the reply may carry the served-revision stamp (tortoise#15440 publishes it as
              // `_meta.tortoise.server_code`). The call is FINISHED at this point, which is why this is
              // here and not before it. Never allowed to fail a tool call that already succeeded.
              void this.noteServedRevision(serverName, result).catch(() => {});
              const textContent = result.content
                .filter((c: any) => c.type === "text")
                .map((c: any) => c.text)
                .join("\n");

              return {
                content: [
                  {
                    type: "text" as const,
                    text: textContent || JSON.stringify(result.content),
                  },
                ],
                details: { serverName, toolName: tool.name },
              };
            } catch (err: any) {
              if (err instanceof UnauthorizedError) {
                const msg = err.message ?? `MCP server '${serverName}' requires re-authorization`;
                console.log(`[mcp-client] 🔐 Re-authorization needed for '${serverName}': ${msg}`);
                // #595: surface a clear re-auth signal in the error return. The
                // session coordinator can read this message to prompt the user.
                return {
                  content: [
                    {
                      type: "text" as const,
                      text: `🔐 OAuth re-authorization needed for '${serverName}'. The access token has expired or was revoked. To re-authorize, you may need to connect again. Error: ${msg}`,
                    },
                  ],
                  details: { serverName, toolName: tool.name, isError: true, reauthNeeded: true },
                };
              }
              return {
                content: [
                  {
                    type: "text" as const,
                    text: `MCP tool '${tool.name}' failed: ${err.message}`,
                  },
                ],
                details: {
                  serverName,
                  toolName: tool.name,
                  isError: true,
                },
              };
            }
          },
        });

        this.registeredTools.add(safeName);
        registered.push(safeName);
        console.log(`[mcp-client] Registered tool: ${safeName}`);
      }
      console.log(
        `[mcp-client] Registered ${tools.length} tools from '${serverName}'`
      );
    } catch (err: any) {
      console.log(
        `[mcp-client] Failed to list tools from '${serverName}': ${err.message}`
      );
    }
    return registered;
  }

  /**
   * #36/#92: disconnect a single server, preserving the exact forced-close
   * semantics of the original disconnectAll (5s client.close timeout → orphan
   * kill on hang). Shared by disconnectAll, the #199 idle sweep, and re-loads
   * via loadServer. No new teardown code — the same path.
   */
  private async closeServer(serverName: string): Promise<void> {
    const conn = this.findConnection(serverName);
    if (!conn) return;
    const { client } = conn;
    const DISCONNECT_TIMEOUT_MS = 5000;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let timedOut = false;
    try {
      const closeOp = client.close();
      const timeout = new Promise<void>((resolve) => {
        timer = setTimeout(() => {
          timedOut = true;
          console.log(
            `[mcp-client] Disconnect from '${serverName}' timed out after ${DISCONNECT_TIMEOUT_MS}ms — forcing`
          );
          resolve();
        }, DISCONNECT_TIMEOUT_MS);
      });
      await Promise.race([closeOp, timeout]);
      if (timer) clearTimeout(timer); // don't leave a dangling timer that logs spuriously
      if (timedOut) {
        // #92: the race above resolved, but the hung transport child is
        // still around — kill it so no orphan MCP process outlives pi.
        await this.killOrphanedTransport(serverName);
      }
      console.log(`[mcp-client] Disconnected from '${serverName}'`);
    } catch {
      if (timer) clearTimeout(timer);
      // Best effort — never block process exit
    }
    this.transportPids.delete(serverName);
    this.connections = this.connections.filter((c) => c.serverName !== serverName);
  }

  async disconnectAll(): Promise<void> {
    this.disposed = true;
    this.stopIdleSweep();
    // Snapshot names first: closeServer mutates this.connections.
    const names = this.connections.map((c) => c.serverName);
    for (const name of names) {
      await this.closeServer(name);
    }
    this.transportPids.clear();
    this.connections = [];
  }

  // ── #199: catalog + on-demand load + idle sweep ─────────────────

  /** Connect a lazy server on demand and register its tools. */
  async loadServer(serverName: string): Promise<{ registered: string[]; alreadyLoaded: boolean }> {
    if (!this.config) throw new Error("No MCP config loaded in this session");
    const cfg = this.config.mcpServers[serverName];
    if (!cfg) {
      throw new Error(
        `Unknown MCP server '${serverName}' — run mcp_catalog to list available servers`
      );
    }

    if (this.findConnection(serverName)) {
      return { registered: [], alreadyLoaded: true };
    }
    // #4348: a replacement has already closed the old process and is spawning the new one, so
    // `findConnection` is empty for the whole window. Without joining it here, `mcp_load` during a
    // replacement spawned a SECOND child, overwrote the first one's pid, and left an untracked
    // stale-code orphan that neither the idle sweep nor the exit kill could reach.
    const pendingRespawn = this.pendingRespawns.get(serverName);
    if (pendingRespawn) {
      await pendingRespawn;
      if (this.findConnection(serverName)) {
        return { registered: [], alreadyLoaded: true };
      }
    }

    const timeoutMs = cfg.timeoutMs ?? 15000;
    await this.connectServer(serverName, cfg, timeoutMs);
    console.log(`[mcp-client] Loaded '${serverName}' on demand`);
    this.seedExistingTools();
    const registered = await this.registerServerTools(serverName);
    return { registered, alreadyLoaded: false };
  }

  /** Static catalog of every declared server (no connect required). */
  catalog(): Array<{ name: string; tier: string; status: string; purpose: string; whenToLoad: string; cost: string }> {
    if (!this.config) return [];
    return Object.entries(this.config.mcpServers).flatMap(([name, cfg]) => {
      // `this.config` is sanitised by `connectConfig`, but `catalog()` is also reachable on a manager
      // whose config a test (or a future caller) assigned directly — and this is the tool every error
      // message tells the operator to run, so it must not be the one that throws.
      if (!isServerEntry(cfg)) return [];
      const lazy = cfg.lazy === true;
      const loaded = this.findConnection(name) !== undefined;
      return [{
        name,
        tier: lazy ? "lazy" : "core",
        status: loaded ? "loaded" : lazy ? "sleeping" : "not-loaded",
        purpose: cfg.purpose ?? "",
        whenToLoad: cfg.whenToLoad ?? "",
        cost: cfg.cost ?? "",
      }];
    });
  }

  /** Register the mcp_catalog + mcp_load tools (available in sub-agents too). */
  registerLifecycleTools(pi: ExtensionAPI): void {
    this.pi = pi;

    pi.registerTool({
      name: "mcp_catalog",
      label: "MCP server catalog",
      description:
        "List every declared MCP server: name, tier (core always-on / lazy on-demand), status (loaded/sleeping), purpose, when to load, and rough cost. Use this to discover tools, then mcp_load to start a lazy server before calling its tools.",
      parameters: Type.Object({}),
      execute: async () => {
        const entries = this.catalog();
        if (entries.length === 0) {
          return { content: [{ type: "text" as const, text: "No MCP servers declared in this session's .mcp.json." }] };
        }
        const lines = entries.map((e) => {
          const meta = [e.purpose, e.whenToLoad, e.cost].filter(Boolean).join(" | ");
          const status = e.status === "loaded" ? "loaded" : e.status === "sleeping" ? "sleeping (mcp_load to start)" : "not-loaded";
          return `- ${e.name} [${e.tier}, ${status}]${meta ? " — " + meta : ""}`;
        });
        return { content: [{ type: "text" as const, text: `MCP server catalog:\n${lines.join("\n")}` }] };
      },
    });

    pi.registerTool({
      name: "mcp_load",
      label: "Load MCP server on demand",
      description:
        "Start a lazy MCP server on first use and register its tools (named mcp__<server>__<tool>). Returns the registered tool names — call them on the NEXT turn. Servers auto-stop after an idle timeout. Use mcp_catalog to see what's available.",
      parameters: Type.Object({
        server: Type.String({ description: "MCP server name (see mcp_catalog)" }),
      }),
      execute: async (_toolCallId, params) => {
        const serverName = String(params.server ?? "").trim();
        if (!serverName) {
          return { content: [{ type: "text" as const, text: "mcp_load: 'server' is required (see mcp_catalog)." }] };
        }
        try {
          const { registered, alreadyLoaded } = await this.loadServer(serverName);
          if (alreadyLoaded) {
            return { content: [{ type: "text" as const, text: `MCP server '${serverName}' is already loaded.` }] };
          }
          const toolList = registered.length
            ? registered.map((r) => `- ${r}`).join("\n")
            : "(no tools registered)";
          return {
            content: [
              {
                type: "text" as const,
                text: `Loaded '${serverName}'. Registered tools:\n${toolList}\n\nCall them on the next turn.`,
              },
            ],
          };
        } catch (err: any) {
          return {
            content: [
              { type: "text" as const, text: `mcp_load failed for '${serverName}': ${err.message}` },
            ],
          };
        }
      },
    });

    // #595: OAuth finish-auth tool — lets the session complete the PKCE flow
    // after the user authorizes in their browser.
    pi.registerTool({
      name: "mcp_finish_auth",
      label: "Complete OAuth authorization",
      description:
        "Complete the OAuth authorization flow for an MCP server. Call this after " +
        "opening the authorization URL in your browser and pasting the 'code' parameter " +
        "from the redirect URL. The transport will then exchange the code for tokens and reconnect.",
      parameters: Type.Object({
        server: Type.String({ description: "MCP server name to complete authorization for" }),
        authorizationCode: Type.String({ description: "The 'code' parameter from the redirect URL after authorizing in the browser" }),
      }),
      execute: async (_toolCallId, params) => {
        const serverName = String(params.server ?? "").trim();
        const authCode = String(params.authorizationCode ?? "").trim();
        if (!serverName || !authCode) {
          return {
            content: [{ type: "text" as const, text: "mcp_finish_auth: both 'server' and 'authorizationCode' are required." }],
          };
        }
        const conn = this.findConnection(serverName);
        if (!conn) {
          return {
            content: [{ type: "text" as const, text: `Server '${serverName}' is not connected. Run mcp_load first if it is lazy, or check mcp_catalog.` }],
          };
        }
        // Use the client's transport if it implements finishAuth.
        // The StreamableHTTPClientTransport has a finishAuth method (the
        // SDK's Client itself does NOT — review P1, PR #604).
        const client = conn.client as any;
        const transport = client?.transport as any;
        if (typeof transport?.finishAuth !== "function") {
          return {
            content: [{ type: "text" as const, text: `Server '${serverName}' does not support OAuth finish-auth (transport may not be OAuth-capable).` }],
          };
        }
        try {
          await transport.finishAuth(authCode);
          // After finishAuth, clear the pending auth state on the provider.
          if (conn.oauthProvider) {
            conn.oauthProvider.clearPendingAuth();
          }
          return {
            content: [
              {
                type: "text" as const,
                text: `Authorization completed for '${serverName}'. Tokens exchanged successfully. You can now use ${serverName}'s tools.`,
              },
            ],
          };
        } catch (err: any) {
          return {
            content: [
              {
                type: "text" as const,
                text: `Authorization failed for '${serverName}': ${err.message}. You may need to re-authorize by calling mcp_load again.`,
              },
            ],
          };
        }
      },
    });
  }

  private startIdleSweep(): void {
    if (this.idleSweepTimer) return;
    this.idleSweepTimer = setInterval(() => {
      void this.sweepIdleServers();
    }, IDLE_SWEEP_INTERVAL_MS);
    // Don't keep a session alive solely for the idle sweep.
    if (typeof this.idleSweepTimer.unref === "function") this.idleSweepTimer.unref();
  }

  private stopIdleSweep(): void {
    if (this.idleSweepTimer) {
      clearInterval(this.idleSweepTimer);
      this.idleSweepTimer = null;
    }
  }

  /** Disconnect lazy servers idle past their idleTimeoutMs. */
  private async sweepIdleServers(): Promise<void> {
    const now = Date.now();
    const stale = this.connections.filter(
      (c) => c.lazy && now - c.lastUsed >= c.idleTimeoutMs
    );
    for (const conn of stale) {
      console.log(
        `[mcp-client] Idle sweep: stopping lazy server '${conn.serverName}' (idle ≥ ${conn.idleTimeoutMs}ms)`
      );
      await this.closeServer(conn.serverName);
    }
  }

  /**
   * #92: Force-kill the stdio child process of a transport whose close()
   * hung. SIGTERM first, a 2s grace period, then SIGKILL if still alive.
   * Every step is guarded — the child may already have exited (e.g. the SDK
   * finished killing it after the race resolved), and kill() on a dead pid
   * throws ESRCH.
   */
  private async killOrphanedTransport(serverName: string): Promise<void> {
    const pid = this.transportPids.get(serverName);
    if (pid === undefined) return; // URL transport or no child tracked
    const GRACE_MS = 2000;

    const isAlive = (): boolean => {
      try {
        process.kill(pid, 0); // existence probe, no signal sent
        return true;
      } catch {
        return false;
      }
    };

    if (!isAlive()) return; // already exited — nothing to kill

    try {
      process.kill(pid, "SIGTERM");
    } catch {
      return; // exited between the probe and the kill
    }

    await new Promise<void>((resolve) => setTimeout(resolve, GRACE_MS));

    if (isAlive()) {
      try {
        process.kill(pid, "SIGKILL");
      } catch {
        return; // exited during the grace period
      }
    }
    console.log(
      `[mcp-client] killed orphaned transport for '${serverName}' (pid ${pid})`
    );
  }
}

// ── Extension Entry Point ───────────────────────────────────────────

export default async function (pi: ExtensionAPI) {
  const manager = new McpServerManager();

  // #104: resolve .mcp.json with an upward search (cwd → git top-level) for the REPO's delta, and
  // resolve ~/.pi/agent/.mcp.json as the hub's BASE layer — BOTH, then merged with the repo winning
  // (#3612). It is no longer a fallback; naming it one was the defect. Log both paths so a
  // zero-server session is diagnosable at a glance.
  const searchedDir = process.cwd();
  const layers = resolveMcpConfigPaths(searchedDir);
  if (layers.repo || layers.base) {
    console.log(
      `[mcp-client] MCP layers: base=${layers.base ?? "(none)"} repo=${layers.repo ?? "(none)"} ` +
        `(repo fields win per server; an ambiguous repo entry leaves the base's entry in place; ` +
        `searched up from ${searchedDir})`
    );
  } else {
    console.log(
      `[mcp-client] WARN: no .mcp.json found (searched up from ${searchedDir}, then ~/.pi/agent/.mcp.json) — running with ZERO MCP servers. Run pi-bootstrap/setup.sh to install the base config, or add a per-repo .mcp.json.`
    );
    return;
  }

  await manager.connectAllLayers(layers, searchedDir);
  await manager.registerTools(pi);
  // #199: catalog + on-demand load tools (also present in sub-agents).
  manager.registerLifecycleTools(pi);
  // #199: periodic idle sweep stops lazy servers past their idle timeout.
  manager.startIdleSweep();

  pi.on("session_shutdown", async () => {
    await manager.disconnectAll();
  });

  // #5672: suppress startup banner in print mode (task sub-agent output)
  if (!isPrintMode()) {
    console.log(`[mcp-client] MCP client extension loaded`);
  }
}
