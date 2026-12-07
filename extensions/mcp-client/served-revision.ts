/**
 * #4348 — the SERVED revision of a local MCP server, and when the client may replace its process.
 *
 * ## The defect this exists for
 *
 * A local MCP server is a long-lived child process that imports its module graph **once** (measured
 * 2026-10-13: five `tortoise.mcp_server` children live, none supervised, and a read-path fix landed
 * 11 hours after they started was invisible to every one of them). The failure presents as an EMPTY
 * GRAPH, which invites an agent to conclude the data is absent and re-create what already exists.
 *
 * ## Who measures what
 *
 * The MCP lifecycle spec makes teardown the CLIENT's call for a stdio child (close stdin, wait for
 * exit, `SIGTERM` if needed), so replacing a stale local process is this client's to do — but the
 * client cannot see another project's source tree, so it cannot measure "is the child serving the
 * code that is on disk". The SERVER measures that: tortoise#15440 publishes `stale` / `changed` on
 * `_meta.tortoise.server_code` of every successful tool reply (and on `tortoise_health`).
 *
 * So this module does NOT re-derive the measurement. It reads the stamp the server published,
 * decides whether the process must be replaced, and remembers which revisions have already been
 * replaced so a stale server cannot become a restart loop.
 *
 * Two wire carriers, and only one of them is a trigger:
 *   * `initialize` → `serverInfo` — read for CONTEXT only: it names the revision the process was
 *     spawned with, in the one output line. `serverInfo.version` is a static package version that does
 *     not move when a source file changes in place, and a handshake-time verdict is fresh by
 *     construction (the process has just imported the code), so it cannot be the trigger.
 *   * a tool reply's `_meta` — where tortoise#15440 actually publishes the verdict. This is the
 *     actionable one, and it arrives AFTER the call has finished, which is exactly the ordering
 *     acceptance #4 requires (never replace a process mid-call).
 *
 * comparable client bugs (claude-code#59500, opencode#55695) report this same defect and both put the
 * REPLACEMENT on the client side — opencode: "restart the server process at the next tool call" when
 * the local command changed; claude-code: a respawn from inside the client. (Their fingerprints differ
 * — command mtime/size, package version vs disk — so this file does not claim they converge on one;
 * what they converge on is that the CLIENT owns the restart.)
 *
 * ⛔ An ABSENT stamp is not a fresh one. Only an explicit `stale: true` may trigger a replacement —
 * "this server cannot say" keeps meaning "unknown" (the fail-open tortoise#15440 refused at its own
 * health boundary).
 *
 * ⛔ Only a process THIS CLIENT spawned may be replaced. A URL endpoint is shared with every other
 * lane, and reconnecting to it cannot change the code it serves — see `RespawnReason: "remote"`.
 */
import { createHash } from "node:crypto";

/** One drifted module as the server published it. */
export interface ServedRevisionRow {
  /** Module (or repo-relative file) name — what the output line names. */
  module: string;
  /**
   * The on-disk mtime of the file the process is NOT serving.
   *
   * `null` when the file was removed, and ALSO when the server published no `disk_mtime` at all —
   * the two are distinguished by `removed`, and the identity hashes the missing case as `unknown`
   * rather than silently reusing a removed file's key.
   */
  diskMtime: string | null;
  /** The file is gone from disk since the process imported it. */
  removed: boolean;
}

/** A revision stamp as a server published it on the wire, normalised. */
export interface ServedRevision {
  /** The `_meta.<namespace>` the stamp arrived under — named in the output line. */
  namespace: string;
  /**
   * Stable identity of the code on disk that the live process is NOT serving.
   *
   * ⛔ KEYED ON `disk_mtime`, not on the file names. Keying on names alone collapses two DIFFERENT
   * edits of the same module into one revision, so the second edit would be refused forever as
   * "already attempted" — the ordinary iterate-on-a-file case, silently never picked up. A genuine
   * restart loop still collides, because there the file has not moved and its `disk_mtime` is
   * identical.
   *
   * A content-identical rewrite is NORMALLY filtered by the server (it counts the row in `mtime_only`
   * and re-arms its baseline), but not always: `code_freshness` reports a drifted row even when it
   * never held a content digest (`content_verified: false`, the shallow-baseline window for a module
   * imported lazily at call time). So "same bytes, new mtime" can reach this key. The cost is ONE
   * spurious replacement and a line naming a module whose bytes did not change — not a loop, because
   * the next process re-baselines and reports fresh.
   *
   * What remains indistinguishable, stated rather than hidden:
   *   * the server CAPS its listed rows, so if more files drift than it lists, two states differing
   *     only in unlisted modules share a key (`changedCount` is in the key to make that rarer);
   *   * the mtime is what the SERVER publishes, and it is second-resolution (`code_freshness._iso`
   *     formats `%Y-%m-%dT%H:%M:%SZ`), so two edits of the SAME module inside one second collide;
   *   * a row that publishes NO `disk_mtime` and is not `removed` hashes as the literal `unknown`,
   *     so for such a server two edits of that module collapse — the second is refused as already
   *     attempted. That is the safe direction (it cannot become a loop), and it is the reason the
   *     field is read at all; tortoise#15440 always publishes it.
   * This client cannot widen any of these without inventing a fingerprint of another project's tree.
   */
  revision: string;
  /** The process measured that what it serves differs from what is installed on disk. */
  stale: boolean;
  /** The drifted modules' names, for the output line (already capped by the server). */
  changed: string[];
  /** The same rows with the identity fields the server published. */
  rows: ServedRevisionRow[];
  /** TOTAL drifted files, which may exceed `rows.length`. */
  changedCount: number;
  /** The server's own remediation sentence, if it sent one. */
  hint?: string;
}

function asRecord(value: unknown): Record<string, unknown> | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  return value as Record<string, unknown>;
}

/**
 * The stamp object inside one `_meta` namespace, if this namespace carries one.
 *
 * Two shapes, both real: the namespace's payload IS the stamp (`_meta.<ns>: {stale: …}`), or it
 * nests one level under `server_code` (tortoise#15440's shipped shape). Nothing broader is guessed —
 * a namespace that carries neither is not a stamp, and inventing one from `revision`-shaped fields
 * would make the client act on a value the server never declared to be a staleness verdict.
 */
function stampIn(value: unknown): Record<string, unknown> | undefined {
  const own = asRecord(value);
  if (!own) return undefined;
  if (typeof own.stale === "boolean") return own;
  const nested = asRecord(own.server_code);
  if (nested && typeof nested.stale === "boolean") return nested;
  return undefined;
}

/**
 * Derive the revision identity from the rows the server published: WHICH module AND at WHICH on-disk
 * mtime. The mtime is what makes a second edit of the same file a different revision.
 */
export function revisionIdentity(rows: ServedRevisionRow[], changedCount: number): string {
  const listed = [...rows]
    .sort((a, b) => (a.module < b.module ? -1 : a.module > b.module ? 1 : 0))
    .map((row) => `${row.module}@${row.removed ? "removed" : (row.diskMtime ?? "unknown")}`)
    .join("\n");
  const basis = `${changedCount}\n${listed}`;
  return createHash("sha256").update(basis).digest("hex").slice(0, 12);
}

/**
 * Read a served-revision stamp out of a tool reply's `_meta` (or a `serverInfo._meta`).
 *
 * The namespace that matches the configured server name wins; otherwise the first namespace
 * carrying a stamp is used. Neither is filtered by name, because a server's `_meta` namespace is the
 * SERVER's choice (`tortoise` publishes under `tortoise`) and an entry may be declared under any
 * alias this repo prefers.
 */
export function readServedRevision(
  meta: unknown,
  serverName?: string
): ServedRevision | undefined {
  const root = asRecord(meta);
  if (!root) return undefined;
  const entries = Object.entries(root);
  const ordered = serverName
    ? [
        ...entries.filter(([ns]) => ns === serverName),
        ...entries.filter(([ns]) => ns !== serverName),
      ]
    : entries;
  for (const [namespace, value] of ordered) {
    const raw = stampIn(value);
    if (!raw) continue;
    const rows: ServedRevisionRow[] = Array.isArray(raw.changed)
      ? raw.changed
          .map((row) => {
            const record = asRecord(row);
            if (!record) return undefined;
            const name = typeof record.module === "string" ? record.module : record.file;
            if (typeof name !== "string" || !name) return undefined;
            const diskMtime =
              typeof record.disk_mtime === "string" && record.disk_mtime
                ? record.disk_mtime
                : null;
            return { module: name, diskMtime, removed: record.removed === true };
          })
          .filter((r): r is ServedRevisionRow => Boolean(r))
      : [];
    const changedCount =
      typeof raw.changed_count === "number" && Number.isFinite(raw.changed_count)
        ? raw.changed_count
        : rows.length;
    return {
      namespace,
      revision: revisionIdentity(rows, changedCount),
      stale: raw.stale === true,
      changed: rows.map((r) => r.module),
      rows,
      changedCount,
      hint: typeof raw.hint === "string" && raw.hint ? raw.hint : undefined,
    };
  }
  return undefined;
}

/**
 * The revision a process reported in `initialize`, for CONTEXT in the output line.
 *
 * `serverInfo.version` is the standard carrier for a build/install fingerprint; a server that
 * publishes the #15440 stamp at handshake time is read from `serverInfo._meta`. A server that
 * declares no version yields `undefined` — ⛔ never invent a revision, because a fabricated one would
 * be compared against nothing and reported as fact.
 */
export function readHandshakeRevision(serverInfo: unknown): string | undefined {
  const info = asRecord(serverInfo);
  if (!info) return undefined;
  const fromMeta = readServedRevision(info._meta);
  if (fromMeta) return `${fromMeta.namespace}:${fromMeta.revision}`;
  const version = typeof info.version === "string" ? info.version.trim() : "";
  if (!version) return undefined;
  const name = typeof info.name === "string" ? info.name.trim() : "";
  return name ? `${name}@${version}` : version;
}

export type RespawnReason =
  /** The process measured itself fresh. */
  | "fresh"
  /** No stamp on the reply: this server cannot say. Unknown is not stale. */
  | "no-stamp"
  /** Stale, but the server is no longer connected here — there is no process to replace. */
  | "no-connection"
  /** Stale, but the entry is a URL endpoint — not a process this client spawned. */
  | "remote"
  /** Stale, and this revision has not been replaced yet: replace the process. */
  | "replace"
  /** Stale, and this exact revision was already replaced once: give up (the restart loop). */
  | "already-attempted"
  /** Stale, but the session-wide replacement ceiling is spent: give up. */
  | "budget-spent";

export interface RespawnDecision {
  replace: boolean;
  reason: RespawnReason;
  /**
   * `true` only the FIRST time this (server, revision, reason) is seen.
   *
   * The one line of output is per EVENT, not per call: a server that stays stale for the rest of a
   * session must not write a line on every tool call, and a silent reuse must still say something.
   */
  announce: boolean;
}

export interface ServedRevisionPolicyOptions {
  /**
   * Runaway guard BEHIND the per-revision budget: replacements per server per session before giving
   * up regardless of revision. Reset when a process reports itself fresh (a fresh observation proves
   * the last replacement worked, so the remaining allowance is about the NEXT drift, not this one).
   */
  maxReplacements?: number;
  /** Bound on remembered revision identities per server — a long session must not grow without end. */
  maxRemembered?: number;
}

/**
 * The give-up budget: one replacement attempt per distinct revision, plus a session ceiling.
 *
 * ⛔ The attempt is recorded WHEN THE DECISION IS MADE, not after it succeeds. A replacement that
 * fails (the new process will not spawn) must still spend its attempt for that revision, or a
 * server that cannot start becomes an infinite restart loop — strictly worse than the staleness.
 */
export class ServedRevisionPolicy {
  private readonly maxReplacements: number;
  private readonly maxRemembered: number;
  private readonly attempted = new Map<string, Set<string>>();
  private readonly replacements = new Map<string, number>();
  private readonly reported = new Map<string, true>();

  constructor(opts: ServedRevisionPolicyOptions = {}) {
    this.maxReplacements = opts.maxReplacements ?? 3;
    this.maxRemembered = opts.maxRemembered ?? 16;
  }

  /** How many replacements have been attempted for this server in this session. */
  replacementsFor(serverName: string): number {
    return this.replacements.get(serverName) ?? 0;
  }

  /** Revisions already replaced for this server (exposed for the diagnostics line and tests). */
  attemptedFor(serverName: string): string[] {
    return [...(this.attempted.get(serverName) ?? [])];
  }

  observe(
    serverName: string,
    stamp: ServedRevision | undefined,
    opts: {
      /** `true` only for a child process this client spawned (stdio transport). */
      localProcess: boolean;
      /**
       * Whether this server is still connected at all. `false` means the reply is from a process the
       * client no longer has — there is nothing to replace, and it must NOT be reported as a URL
       * endpoint (that line tells the operator to restart something they may not own).
       *
       * Default `true`, so a caller that only knows the transport kind is not silently downgraded.
       */
      connected?: boolean;
    }
  ): RespawnDecision {
    if (!stamp) return { replace: false, reason: "no-stamp", announce: false };
    // A process that measures itself fresh proves the replacement worked; the ceiling is about the
    // next drift, not this one. The remembered revisions are NOT cleared — they are the loop guard.
    if (!stamp.stale) {
      this.replacements.delete(serverName);
      return { replace: false, reason: "fresh", announce: false };
    }
    if (opts.connected === false) {
      return {
        replace: false,
        reason: "no-connection",
        announce: this.announce(serverName, stamp, "no-connection"),
      };
    }
    if (!opts.localProcess) {
      return { replace: false, reason: "remote", announce: this.announce(serverName, stamp, "remote") };
    }
    const seen = this.attempted.get(serverName) ?? new Set<string>();
    if (seen.has(stamp.revision)) {
      return {
        replace: false,
        reason: "already-attempted",
        announce: this.announce(serverName, stamp, "already-attempted"),
      };
    }
    if (this.replacementsFor(serverName) >= this.maxReplacements) {
      return {
        replace: false,
        reason: "budget-spent",
        announce: this.announce(serverName, stamp, "budget-spent"),
      };
    }
    seen.add(stamp.revision);
    while (seen.size > this.maxRemembered) {
      const oldest = seen.values().next();
      if (oldest.done) break;
      seen.delete(oldest.value);
    }
    this.attempted.set(serverName, seen);
    this.replacements.set(serverName, this.replacementsFor(serverName) + 1);
    return { replace: true, reason: "replace", announce: this.announce(serverName, stamp, "replace") };
  }

  private announce(serverName: string, stamp: ServedRevision, reason: RespawnReason): boolean {
    const key = `${serverName}\u0000${stamp.revision}\u0000${reason}`;
    if (this.reported.has(key)) return false;
    this.reported.set(key, true);
    while (this.reported.size > this.maxRemembered * 8) {
      const oldest = this.reported.keys().next();
      if (oldest.done) break;
      this.reported.delete(oldest.value);
    }
    return true;
  }
}

export interface RespawnLineInput {
  serverName: string;
  stamp: ServedRevision;
  decision: RespawnDecision;
  /** The revision the process reported at its handshake, if it reported one. */
  previousRevision?: string;
  /** What the replacement actually did, when one was attempted. */
  outcome?: { replaced: boolean; spawnedRevision?: string; error?: string; replacements: number };
  /** How many drifted files to name (the server already caps the list). */
  listed?: number;
}

/**
 * The ONE line of output for a served-revision event.
 *
 * "No silent reuse" is the acceptance: a stale process that is deliberately NOT replaced says so and
 * says why, so the operator can act where the client cannot (a URL endpoint, a spent budget, a
 * revision already tried).
 */
export function formatServedRevisionLine(input: RespawnLineInput): string {
  const { serverName, stamp, decision, previousRevision, outcome } = input;
  const listed = input.listed ?? 3;
  const named = stamp.changed.slice(0, listed);
  const rest = Math.max(0, stamp.changedCount - named.length);
  const drift =
    stamp.changedCount > 0
      ? `${stamp.changedCount} module(s) changed under it: ${named.join(", ")}${
          rest > 0 ? ` (+${rest} more)` : ""
        }`
      : "it reports its served code as stale";
  const spawned = previousRevision ? ` — spawned as ${previousRevision}` : "";

  switch (decision.reason) {
    case "no-connection":
      return (
        `[mcp-client] '${serverName}' reports it was serving stale code (${drift})${spawned} — ` +
        `nothing to replace: this server is no longer connected here (it was closed or its session ` +
        `ended), so there is no process of ours to restart`
      );
    case "remote":
      return (
        `[mcp-client] '${serverName}' reports it is serving stale code (${drift})${spawned} — ` +
        `NOT replacing: this entry is a URL endpoint, not a process this client spawned, so a reconnect ` +
        `cannot change the code it serves; whoever runs that endpoint must restart it`
      );
    case "already-attempted":
      return (
        `[mcp-client] '${serverName}' still reports stale code (revision ${stamp.revision}, ${drift}) — ` +
        `NOT replacing again: this revision was already replaced once in this session, and replacing it ` +
        `a second time is the restart loop, not the fix`
      );
    case "budget-spent":
      return (
        `[mcp-client] '${serverName}' reports stale code (revision ${stamp.revision}, ${drift}) — ` +
        `NOT replacing: ${outcome?.replacements ?? "the session's"} replacement(s) already spent`
      );
    default:
      break;
  }

  if (decision.replace) {
    const what = `[mcp-client] '${serverName}' is serving stale code (${drift})${spawned}`;
    if (!outcome) return `${what} — replacing the process now`;
    if (outcome.replaced) {
      return (
        `${what} — replaced the process (${outcome.replacements} replacement(s) this session` +
        `${outcome.spawnedRevision ? `, now ${outcome.spawnedRevision}` : ""}); ` +
        `the next call runs against the installed code`
      );
    }
    return (
      `${what} — replacing the process FAILED (${outcome.error ?? "unknown error"}); ` +
      `this revision will not be retried`
    );
  }
  return `[mcp-client] '${serverName}' reports its served code is stale (${drift})${spawned}`;
}
