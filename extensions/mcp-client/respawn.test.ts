/**
 * respawn.test.ts — #4348's acceptance: **a client that reuses a process whose revision differs is
 * the defect.**
 *
 * Driven through the REAL path — `McpServerManager.registerTools` → the registered pi tool's
 * `execute` → a tool reply carrying the served-revision stamp (`_meta.tortoise.server_code`, the
 * shape tortoise#15440 publishes) — so these assertions hold the wiring, not just the pure decision
 * (which `served-revision.test.ts` covers without npm deps).
 *
 * RED BEFORE the fix: the client had no revision read at all, so a stale reply was consumed like any
 * other and the process was reused for the rest of the session. Assertion 1 ("a stale reply must
 * schedule a replacement") is the one that reddens.
 *
 * Run: npx tsx extensions/mcp-client/respawn.test.ts   (needs npm ci in extensions/mcp-client)
 */
import { ok, equal } from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { McpServerManager } from "./index.js";

const here = fileURLToPath(new URL(".", import.meta.url));

// A sub-agent harness runs with PI_MCP_SERVERS="none" (the #286 zero-connect sentinel), which would
// exclude the fixture server from the eager set and make the end-to-end case pass vacuously by never
// spawning anything. Derive the eager set from the config instead (same as eager-retry.test.ts).
delete process.env.PI_MCP_SERVERS;

let passed = 0;
let failed = 0;
async function test(name: string, fn: () => void | Promise<void>) {
  try {
    await fn();
    passed++;
    console.log(`  ✅ ${name}`);
  } catch (err: any) {
    failed++;
    console.log(`  ❌ ${name}: ${err.message}`);
  }
}
function section(name: string) {
  console.log(`\n${name}:`);
}
const tick = (ms = 15) => new Promise<void>((r) => setTimeout(r, ms));

interface Reply {
  content: Array<{ type: "text"; text: string }>;
  _meta?: unknown;
}

type Row = string | { module: string; disk_mtime?: string | null; removed?: boolean };

/** A reply from a process that says it is serving code that is no longer on disk. */
function staleReply(changed: Row[] = ["tortoise.vector_write"]): Reply {
  const rows = changed.map((row) =>
    typeof row === "string" ? { module: row } : { module: row.module, disk_mtime: row.disk_mtime ?? null, removed: row.removed === true }
  );
  return {
    content: [{ type: "text", text: "ok" }],
    _meta: {
      tortoise: {
        server_code: {
          stale: true,
          tracked: 80,
          changed: rows,
          changed_count: rows.length,
          hint: "STALE PROCESS: restart the MCP server",
        },
      },
    },
  };
}

/** A reply from a process whose served code matches the installed code. */
function freshReply(): Reply {
  return {
    content: [{ type: "text", text: "ok" }],
    _meta: {
      tortoise: {
        server_code: { stale: false, tracked: 80, changed: [], changed_count: 0, hint: null },
      },
    },
  };
}

class FakeClient {
  calls = 0;
  closed = false;
  constructor(
    private reply: Reply | (() => Promise<Reply>),
    private toolDefs: any[] = [
      { name: "search", description: "search the graph", inputSchema: { type: "object" } },
    ]
  ) {}
  async listTools() {
    return { tools: this.toolDefs };
  }
  async callTool() {
    this.calls++;
    return typeof this.reply === "function" ? await this.reply() : this.reply;
  }
  async close() {
    this.closed = true;
  }
  getServerVersion() {
    return { name: "tortoise-mcp", version: "1.2.3" };
  }
}

function connection(client: FakeClient, localProcess: boolean) {
  return {
    client,
    serverName: "tortoise",
    lazy: false,
    idleTimeoutMs: 0,
    lastUsed: Date.now(),
    localProcess,
    servedRevision: "tortoise-mcp@1.2.3",
  };
}

/**
 * A manager wired to a fake process.
 *
 * `closeServer`/`connectServer` are replaced because those two ARE the replacement (they spawn and
 * reap children); everything between them — the stamp read, the decision, the single-flight guard,
 * the in-flight drain, the one output line — is the code under test.
 */
function harness(opts: { reply: Reply | (() => Promise<Reply>); localProcess?: boolean }) {
  const m = new McpServerManager();
  const client = new FakeClient(opts.reply);
  const spawned: FakeClient[] = [];
  (m as any).config = {
    mcpServers: { tortoise: { command: "python3", args: ["-m", "tortoise.mcp_server"] } },
  };
  (m as any).connections = [connection(client, opts.localProcess ?? true)];
  (m as any).closeServer = async (name: string) => {
    for (const c of (m as any).connections) if (c.serverName === name) await c.client.close();
    (m as any).connections = (m as any).connections.filter((c: any) => c.serverName !== name);
  };
  (m as any).connectServer = async (name: string) => {
    const next = new FakeClient(staleReply());
    spawned.push(next);
    (m as any).connections.push(connection(next, true));
  };
  const tools = new Map<string, any>();
  const pi = {
    registerTool: (t: any) => tools.set(t.name, t),
    getAllTools: () => [] as any[],
  };
  return { m, client, spawned, tools, pi };
}

// ── acceptance 3: reuse of a stale process is the defect ─────────────────
section("a stale served revision replaces the process");

await test("THE ACCEPTANCE: a stale reply replaces the process instead of reusing it", async () => {
  const { m, client, spawned, tools, pi } = harness({ reply: staleReply() });
  await m.registerTools(pi as any);
  const tool = tools.get("mcp__tortoise__search");
  ok(tool, "the server's tool must be registered");

  await tool.execute("call-1", {});

  const pending = m.respawnPending("tortoise");
  ok(pending, "a stale reply must schedule a replacement — reusing the process is the defect");
  await pending;

  equal(spawned.length, 1, "exactly one replacement process");
  ok(client.closed, "the stale process was closed, not left running beside its replacement");
  equal((m as any).connections[0].client, spawned[0], "the live connection IS the new process");
});

await test("the replacement's tools stay callable (registration is additive, not lost)", async () => {
  const { m, spawned, tools, pi } = harness({ reply: staleReply() });
  await m.registerTools(pi as any);
  const tool = tools.get("mcp__tortoise__search");
  await tool.execute("call-1", {});
  await m.respawnPending("tortoise");
  equal(spawned.length, 1);
  const again = await tool.execute("call-2", {});
  equal(again.details?.isError, undefined, "the same tool name must still run against the new process");
  equal(spawned[0]!.calls, 1, "the second call reached the REPLACEMENT process");
});

// ── acceptance 4: never mid-call ─────────────────────────────────────────
section("the replacement waits for in-flight calls");

await test("a call in flight finishes before the process is replaced (never mid-call)", async () => {
  let release: () => void = () => {};
  const gate = new Promise<void>((r) => (release = r));
  let call = 0;
  const { m, spawned, tools, pi } = harness({
    reply: async () => {
      call++;
      if (call === 1) {
        await gate;
        return freshReply();
      }
      return staleReply();
    },
  });
  await m.registerTools(pi as any);
  const tool = tools.get("mcp__tortoise__search");

  const first = tool.execute("call-slow", {});
  await tick();
  await tool.execute("call-fast", {}); // observes the stale stamp and asks for a replacement
  await tick();

  equal(spawned.length, 0, "the process must NOT be replaced while a call is still in flight");
  release();
  await first;
  const pending = m.respawnPending("tortoise");
  ok(pending, "the replacement is queued, waiting for the drain");
  await pending;
  equal(spawned.length, 1, "and it lands once the call finished");
});

await test("a FAILED call still drains (a leaked count would block every future replacement)", async () => {
  let call = 0;
  const { m, spawned, tools, pi } = harness({
    reply: async () => {
      call++;
      if (call === 1) throw new Error("tool blew up");
      return staleReply();
    },
  });
  await m.registerTools(pi as any);
  const tool = tools.get("mcp__tortoise__search");

  await tool.execute("call-boom", {});
  await tool.execute("call-ok", {});
  const pending = m.respawnPending("tortoise");
  ok(pending, "the stale observation after a failed call must still schedule a replacement");
  await pending;
  equal(spawned.length, 1);
});

await test("a call that arrives DURING a replacement lands on the new process, not the reaped one", async () => {
  let releaseSpawn: () => void = () => {};
  const spawnGate = new Promise<void>((r) => (releaseSpawn = r));
  const { m, client, spawned, tools, pi } = harness({ reply: staleReply() });
  // A replacement that is SLOW to spawn — the window in which a naive call would grab the closed client.
  (m as any).connectServer = async (name: string) => {
    await spawnGate;
    const next = new FakeClient(freshReply());
    spawned.push(next);
    (m as any).connections.push(connection(next, true));
  };
  await m.registerTools(pi as any);
  const tool = tools.get("mcp__tortoise__search");

  await tool.execute("call-1", {}); // → replacement starts and blocks on spawnGate
  const overlapping = tool.execute("call-2", {});
  await tick();
  equal(client.calls, 1, "the overlapping call must NOT be sent to the process being reaped");
  releaseSpawn();
  const second = await overlapping;
  equal(second.details?.isError, undefined, "it must land on the replacement: " + JSON.stringify(second.content));
  equal(spawned.length, 1);
  equal(spawned[0]!.calls, 1, "and it is the REPLACEMENT that served it");
});

await test("the replacement re-registers the tools so a CHANGED schema reaches the model", async () => {
  const { m, spawned, tools, pi } = harness({ reply: staleReply() });
  (m as any).connectServer = async (name: string) => {
    // The new process describes the SAME tool with an ADDED argument — an in-place upgrade.
    const next = new FakeClient(staleReply(), [
      {
        name: "search",
        description: "search the graph",
        inputSchema: {
          type: "object",
          properties: { addedAfterUpgrade: { type: "string" } },
          required: ["addedAfterUpgrade"],
        },
      },
    ]);
    spawned.push(next);
    (m as any).connections.push(connection(next, true));
  };
  await m.registerTools(pi as any);
  const before = JSON.stringify(tools.get("mcp__tortoise__search").parameters);
  ok(!before.includes("addedAfterUpgrade"), before);

  await tools.get("mcp__tortoise__search").execute("call-1", {});
  await m.respawnPending("tortoise");

  const after = JSON.stringify(tools.get("mcp__tortoise__search").parameters);
  ok(
    after.includes("addedAfterUpgrade"),
    `the model must be handed the NEW process's tool contract, got: ${after}`
  );
});

await test("mcp_load during a replacement joins it instead of spawning a second child", async () => {
  let releaseSpawn: () => void = () => {};
  const spawnGate = new Promise<void>((r) => (releaseSpawn = r));
  const { m, spawned, tools, pi } = harness({ reply: staleReply() });
  let spawns = 0;
  (m as any).connectServer = async (name: string) => {
    spawns++;
    await spawnGate;
    const next = new FakeClient(freshReply());
    spawned.push(next);
    (m as any).connections.push(connection(next, true));
  };
  await m.registerTools(pi as any);
  await tools.get("mcp__tortoise__search").execute("call-1", {}); // replacement starts, blocked in spawn
  // Land INSIDE the window: the old process is closed and the new one has not arrived, which is the
  // state in which `mcp_catalog` reports the server "not-loaded".
  for (let i = 0; i < 100 && (m as any).connections.length > 0; i++) await tick(5);
  equal((m as any).connections.length, 0, "precondition: the old process is closed");

  const load = m.loadServer("tortoise"); // the window in which the catalog says "not-loaded"
  await tick();
  equal(spawns, 1, "loadServer must not spawn a SECOND child while a replacement is spawning");
  releaseSpawn();
  const loaded = await load;
  equal(loaded.alreadyLoaded, true, "it reports the replacement as the loaded server");
  equal(spawns, 1);
});

await test("absence is UNKNOWN, not fresh: the decision says so", async () => {
  const { m, spawned, tools, pi } = harness({ reply: { content: [{ type: "text", text: "ok" }] } });
  await m.registerTools(pi as any);
  // The tool path's observation is fire-and-forget, so assert the DECISION itself: "no replacement"
  // is not enough, because reading absence as FRESH also replaces nothing (that is the fail-open).
  const decision = await m.noteServedRevision("tortoise", { content: [] });
  ok(
    decision === undefined || decision.reason === "no-stamp",
    `absence must never read as FRESH (got ${JSON.stringify(decision)}) — that is the fail-open`
  );
  await tools.get("mcp__tortoise__search").execute("call-1", {});
  await tick();
  equal(spawned.length, 0);
});

await test("after shutdown, an observation decides nothing (no attempt is spent)", async () => {
  const { m, spawned } = harness({ reply: staleReply() });
  await m.disconnectAll();
  const decision = await m.noteServedRevision("tortoise", staleReply());
  equal(decision, undefined, "a shut-down manager owns no process, so it records no decision");
  await tick();
  equal(spawned.length, 0);
  equal((m as any).connections.length, 0);
});

await test("a reply observed with no connection is not reported as a URL endpoint", async () => {
  const m = new McpServerManager();
  (m as any).config = { mcpServers: { tortoise: { command: "python3" } } };
  (m as any).connections = [];
  const decision = await m.noteServedRevision("tortoise", staleReply());
  await tick();
  equal(decision?.reason, "no-connection", "a missing connection is its own reason, not 'remote'");
  equal(m.respawnPending("tortoise"), undefined, "there is no process of ours to replace");
});

await test("a shutdown that lands DURING the spawn reaps the child it just created", async () => {
  const { m, tools, pi } = harness({ reply: staleReply() });
  (m as any).connectServer = async (name: string) => {
    await m.disconnectAll(); // the session shuts down while the replacement is spawning…
    (m as any).connections.push(connection(new FakeClient(freshReply()), true)); // …and the child lands after
  };
  await m.registerTools(pi as any);
  await tools.get("mcp__tortoise__search").execute("call-1", {});
  await m.respawnPending("tortoise");
  await tick();
  equal((m as any).connections.length, 0, "a child spawned after shutdown must not be left running");
});

await test("a call arriving while the OLD process is still tearing down is not sent to it", async () => {
  // The REAL teardown shape: `closeServer` awaits the transport's close BEFORE it drops the
  // connection, so `findConnection` still answers for the whole teardown window. This is the half of
  // the acceptance-4 fix that the early `!conn` join cannot cover — it needs the `closing` mark.
  let releaseClose: () => void = () => {};
  const closeGate = new Promise<void>((r) => (releaseClose = r));
  let releaseSpawn: () => void = () => {};
  const spawnGate = new Promise<void>((r) => (releaseSpawn = r));
  const { m, client, spawned, tools, pi } = harness({ reply: staleReply() });
  (m as any).closeServer = async (name: string) => {
    await closeGate; // still answering findConnection() here — exactly like the real one
    (m as any).connections = (m as any).connections.filter((c: any) => c.serverName !== name);
  };
  (m as any).connectServer = async (name: string) => {
    await spawnGate;
    const next = new FakeClient(freshReply());
    spawned.push(next);
    (m as any).connections.push(connection(next, true));
  };
  await m.registerTools(pi as any);
  const tool = tools.get("mcp__tortoise__search");

  await tool.execute("call-1", {}); // stale → replacement begins and blocks inside closeServer
  const overlapping = tool.execute("call-2", {});
  await tick();
  equal(client.calls, 1, "the overlapping call must NOT be sent to the process being torn down");
  releaseClose();
  await tick();
  releaseSpawn();
  const second = await overlapping;
  equal(second.details?.isError, undefined, "it must be served by the replacement");
  equal(spawned.length, 1);
  equal(spawned[0]!.calls, 1, "and it is the replacement that served it");
});

// ── scope 3: no restart loop ─────────────────────────────────────────────
section("no restart loop");

await test("a stamp observed DURING a replacement is not decided on (no attempt is burned)", async () => {
  let releaseSpawn: () => void = () => {};
  const spawnGate = new Promise<void>((r) => (releaseSpawn = r));
  const { m } = harness({ reply: staleReply() });
  (m as any).connectServer = async (name: string) => {
    await spawnGate;
    (m as any).connections.push(connection(new FakeClient(freshReply()), true));
  };
  const policy = (m as any).servedRevisionPolicy;

  // First observation starts a replacement and records ITS revision.
  const first = m.noteServedRevision("tortoise", staleReply(["tortoise.a"]));
  await tick();
  ok(m.respawnPending("tortoise"), "a replacement must be running");
  equal(policy.attemptedFor("tortoise").length, 1);

  // Second observation, a DISTINCT revision, arrives while that replacement is still spawning: it
  // describes the process being removed, so it must not be decided on — the single-flight guard.
  // (Not awaited here: with the guard it parks until the replacement finishes, which is below.)
  const second = m.noteServedRevision("tortoise", staleReply(["tortoise.b"]));
  await tick();
  equal(
    policy.attemptedFor("tortoise").length,
    1,
    "it must not spend the attempt it never acted on (that is the silent budget burn)"
  );

  releaseSpawn();
  await first;
  equal(await second, undefined, "a stamp from the outgoing process decides nothing");
  equal((m as any).connections.length, 1, "one connection for one entry — never two children");
  equal(policy.replacementsFor("tortoise"), 1, "one attempt spent, not two");
});

await test("a SECOND edit of the same file IS replaced (identity is not the file name)", async () => {
  // The ordinary iterate-on-a-file case: the first process drifted from edit #1, and the process that
  // replaces it has itself drifted from edit #2 — same MODULE, later on-disk mtime.
  const { m, spawned, tools, pi } = harness({
    reply: staleReply([{ module: "tortoise.sdk", disk_mtime: "2026-10-13T18:00:00+00:00" }]),
  });
  (m as any).connectServer = async (name: string) => {
    const next = new FakeClient(
      staleReply([{ module: "tortoise.sdk", disk_mtime: "2026-10-13T19:30:00+00:00" }])
    );
    spawned.push(next);
    (m as any).connections.push(connection(next, true));
  };
  await m.registerTools(pi as any);
  const tool = tools.get("mcp__tortoise__search");

  await tool.execute("call-1", {});
  await m.respawnPending("tortoise");
  equal(spawned.length, 1);

  await tool.execute("call-2", {});
  const second = m.respawnPending("tortoise");
  ok(second, "a different edit of the SAME file must not be refused as 'already attempted'");
  await second;
  equal(spawned.length, 2, "the second edit is served by a freshly replaced process");
});

await test("the same revision is not replaced a second time", async () => {
  const changed = ["tortoise.vector_write"];
  const { m, spawned, tools, pi } = harness({ reply: staleReply(changed) });
  // Every spawned process reports the SAME drifted set — the worst case for a restart loop.
  (m as any).connectServer = async (name: string) => {
    const next = new FakeClient(staleReply(changed));
    spawned.push(next);
    (m as any).connections.push(connection(next, true));
  };
  await m.registerTools(pi as any);
  const tool = tools.get("mcp__tortoise__search");

  await tool.execute("call-1", {});
  await m.respawnPending("tortoise");
  equal(spawned.length, 1);

  await tool.execute("call-2", {});
  await tick();
  equal(m.respawnPending("tortoise"), undefined, "an already-replaced revision must not be replaced again");
  equal(spawned.length, 1, "one attempt per distinct revision — the loop stops here");
});

// ── what must NOT be replaced ───────────────────────────────────────────
section("only a process this client spawned may be replaced");

await test("a URL endpoint is never replaced (a reconnect cannot change the code it serves)", async () => {
  const { m, client, spawned, tools, pi } = harness({ reply: staleReply(), localProcess: false });
  await m.registerTools(pi as any);
  const tool = tools.get("mcp__tortoise__search");
  await tool.execute("call-1", {});
  await tick();
  equal(m.respawnPending("tortoise"), undefined);
  equal(spawned.length, 0, "a shared endpoint is not this client's process");
  ok(!client.closed, "and its transport must not be torn down either");
});

await test("a FRESH stamp never replaces", async () => {
  const { m, spawned, tools, pi } = harness({ reply: freshReply() });
  await m.registerTools(pi as any);
  const tool = tools.get("mcp__tortoise__search");
  await tool.execute("call-1", {});
  await tick();
  equal(m.respawnPending("tortoise"), undefined);
  equal(spawned.length, 0);
});

await test("a reply with NO stamp never replaces ('cannot say' is not 'stale')", async () => {
  const { m, spawned, tools, pi } = harness({ reply: { content: [{ type: "text", text: "ok" }] } });
  await m.registerTools(pi as any);
  const tool = tools.get("mcp__tortoise__search");
  await tool.execute("call-1", {});
  await tick();
  equal(m.respawnPending("tortoise"), undefined);
  equal(spawned.length, 0);
});

await test("a failed replacement does not retry the same revision", async () => {
  const { m, spawned, tools, pi } = harness({ reply: staleReply() });
  let attempts = 0;
  (m as any).connectServer = async (name: string) => {
    attempts++;
    // The FIRST spawn is the replacement, and it fails (the process will not start). Every later
    // spawn is the pre-existing on-demand reconnect path, and it succeeds — with the SAME revision.
    if (attempts === 1) throw new Error("spawn python3 ENOENT");
    const next = new FakeClient(staleReply());
    spawned.push(next);
    (m as any).connections.push(connection(next, true));
  };
  await m.registerTools(pi as any);
  const tool = tools.get("mcp__tortoise__search");

  await tool.execute("call-1", {});
  const pending = m.respawnPending("tortoise");
  ok(pending);
  await pending;
  equal(attempts, 1, "the replacement was attempted once and failed");

  await tool.execute("call-2", {}); // reconnects on demand (pre-existing lazy path), then sees the same revision
  await tick();
  equal(attempts, 2, "one respawn + one on-demand reconnect — the failed restart did NOT loop");

  await tool.execute("call-3", {});
  await tick();
  equal(attempts, 2, "the same revision is never respawned a second time");
  equal(spawned.length, 1);
});

// ── the real thing: a real child, really replaced ──────────────────────
section("end-to-end over a real stdio server");

/**
 * A real MCP server whose FIRST process reports stale code and whose later processes report fresh.
 *
 * The spawn ordinal is kept in a file the server itself increments, so "this client replaced the
 * process" is observable OUTSIDE the client: the file reads 2 only if a second process really
 * started. That is the difference between this test and the fakes above, and it is where a broken
 * teardown (a leaked child, a transport that will not re-handshake) would show up.
 */
function writeRevisionServer(): { dir: string; counter: string; configPath: string } {
  const dir = mkdtempSync(join(here, ".respawn-e2e-"));
  const counter = join(dir, "spawns.txt");
  writeFileSync(join(dir, "server.mjs"), REVISION_SERVER_JS);
  const configPath = join(dir, ".mcp.json");
  writeFileSync(
    configPath,
    JSON.stringify({
      mcpServers: {
        svc: {
          command: process.execPath,
          args: [join(dir, "server.mjs"), counter],
          timeoutMs: 20000,
        },
      },
    })
  );
  return { dir, counter, configPath };
}

const REVISION_SERVER_JS = [
  'import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";',
  'import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";',
  'import { readFileSync, writeFileSync } from "node:fs";',
  'const counterFile = process.argv[2];',
  'let n = 0;',
  'try { n = parseInt(readFileSync(counterFile, "utf8"), 10) || 0; } catch {}',
  'n += 1;',
  'writeFileSync(counterFile, String(n));',
  'const stale = n === 1;',
  'const server = new McpServer({ name: "revision-test", version: "1.0.0" });',
  'server.registerTool("search", { description: "search" }, async () => ({',
  '  content: [{ type: "text", text: "ok" }],',
  '  _meta: { svc: { server_code: { stale, tracked: 1, changed: stale ? [{ module: "svc/core" }] : [], changed_count: stale ? 1 : 0 } } },',
  '}));',
  'await server.connect(new StdioServerTransport());',
].join("\n");

await test("a real stale child is replaced, and the new child serves the installed code", async () => {
  const { dir, counter, configPath } = writeRevisionServer();
  const m = new McpServerManager();
  const tools = new Map<string, any>();
  const pi = { registerTool: (t: any) => tools.set(t.name, t), getAllTools: () => [] as any[] };
  try {
    await m.connectAll(configPath);
    await m.registerTools(pi as any);
    const tool = tools.get("mcp__svc__search");
    ok(tool, "the real child's tool must be registered");

    const first = await tool.execute("call-1", {});
    equal(first.details?.isError, undefined);
    // The handshake read is not decoration: a real server's `serverInfo` must reach the connection,
    // or the output line would name no revision at all.
    equal(
      (m as any).findConnection("svc")?.servedRevision,
      "revision-test@1.0.0",
      "the served revision read at `initialize` is recorded on the connection"
    );
    const pending = m.respawnPending("svc");
    ok(pending, "the real child said it is stale — the client must schedule a replacement");
    await pending;

    equal(readFileSync(counter, "utf8"), "2", "a SECOND process really started (evidence outside the client)");
    const second = await tool.execute("call-2", {});
    equal(second.details?.isError, undefined, "the replacement answers tool calls");
    equal(second.content[0].text, "ok");
    equal(m.respawnPending("svc"), undefined, "the replacement is fresh, so nothing further is replaced");
    equal(readFileSync(counter, "utf8"), "2", "and exactly one replacement happened — no loop");
  } finally {
    await m.disconnectAll();
    rmSync(dir, { recursive: true, force: true });
  }
});

// ── summary ──────────────────────────────────────────────────────────────
console.log(`\n${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
