/**
 * served-revision.test.ts — #4348, the pure half: reading a served-revision stamp off the wire and
 * deciding whether the client may replace the process.
 *
 * Zero npm dependencies (`node:crypto` + `node:assert` only), so this suite also runs in ci.yml's
 * per-PR job, which performs no `npm ci`. The manager-level half — the process actually being
 * replaced through a real tool call — is `respawn.test.ts`.
 *
 * Run: npx tsx extensions/mcp-client/served-revision.test.ts
 */
import { ok, equal } from "node:assert/strict";

import {
  ServedRevisionPolicy,
  formatServedRevisionLine,
  readHandshakeRevision,
  readServedRevision,
} from "./served-revision.js";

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

/** tortoise#15440's shipped shape, verbatim from `_meta` of a successful reply. */
function tortoiseMeta(overrides: Record<string, unknown> = {}) {
  return {
    tortoise: {
      server_code: {
        stale: true,
        process_started_at: "2026-10-13T09:05:00+00:00",
        baseline_at: "2026-10-13T09:05:01+00:00",
        tracked: 80,
        changed: [
          { module: "tortoise.vector_write", file: "tortoise/vector_write.py" },
          { module: "tortoise.search_engine", file: "tortoise/search_engine.py" },
        ],
        changed_count: 2,
        mtime_only: 0,
        unverified: 0,
        hint: "STALE PROCESS (not stale code): restart the MCP server",
        ...overrides,
      },
    },
  };
}

// ── the stamp on the wire ────────────────────────────────────────────────
section("readServedRevision — the stamp tortoise actually publishes");

await test("reads _meta.tortoise.server_code and names the drifted modules", () => {
  const stamp = readServedRevision(tortoiseMeta(), "tortoise");
  ok(stamp, "the shipped shape must be read");
  equal(stamp!.stale, true);
  equal(stamp!.namespace, "tortoise");
  equal(stamp!.changedCount, 2);
  ok(stamp!.changed.includes("tortoise.vector_write"), stamp!.changed.join(","));
  ok(stamp!.changed.includes("tortoise.search_engine"), stamp!.changed.join(","));
  ok(/restart the MCP server/.test(stamp!.hint ?? ""), "the server's own remedy is carried through");
});

await test("a stamp under another namespace is still read (the entry may be aliased)", () => {
  const stamp = readServedRevision({ "graph-mcp": { stale: true, changed: [], changed_count: 0 } }, "tortoise");
  ok(stamp, "an aliased namespace must not hide the stamp");
  equal(stamp!.namespace, "graph-mcp");
});

await test("the configured server's own namespace wins when several carry a stamp", () => {
  const stamp = readServedRevision(
    {
      other: { stale: false, changed: [], changed_count: 0 },
      tortoise: { server_code: { stale: true, changed: [{ module: "tortoise.sdk" }], changed_count: 1 } },
    },
    "tortoise"
  );
  equal(stamp!.namespace, "tortoise");
  equal(stamp!.stale, true);
});

await test("no stamp → undefined (an absent verdict is NOT a fresh one)", () => {
  equal(readServedRevision(undefined), undefined);
  equal(readServedRevision({}, "tortoise"), undefined);
  equal(readServedRevision({ tortoise: { elapsed: 12 } }, "tortoise"), undefined);
  // tortoise publishes `server_code: null` when it could not measure — "cannot say", never "fresh".
  equal(readServedRevision({ tortoise: { server_code: null } }, "tortoise"), undefined);
  // A non-boolean `stale` is not a verdict either.
  equal(readServedRevision({ tortoise: { stale: "yes" } }, "tortoise"), undefined);
});

await test("a SECOND edit of the same module is a DIFFERENT revision (the on-disk mtime is keyed)", () => {
  const edit = (disk_mtime: string) =>
    readServedRevision(
      tortoiseMeta({ changed: [{ module: "tortoise.sdk", disk_mtime }], changed_count: 1 }),
      "tortoise"
    )!;
  const first = edit("2026-10-13T18:00:00+00:00");
  const second = edit("2026-10-13T19:30:00+00:00");
  ok(
    first.revision !== second.revision,
    "keying on the file NAME alone collapses two edits into one revision, so the second is refused forever"
  );
  equal(first.rows[0]?.diskMtime, "2026-10-13T18:00:00+00:00");
});

await test("a RESTART LOOP still collides: the same unchanged edit reports the same revision", () => {
  const stamp = () =>
    readServedRevision(
      tortoiseMeta({ changed: [{ module: "tortoise.sdk", disk_mtime: "2026-10-13T18:00:00+00:00" }], changed_count: 1 }),
      "tortoise"
    )!;
  equal(stamp().revision, stamp().revision, "an unchanged file must not look like a new revision");
});

await test("a removed file is its own identity, not a null mtime", () => {
  const removed = readServedRevision(
    tortoiseMeta({ changed: [{ module: "tortoise.sdk", disk_mtime: null, removed: true }], changed_count: 1 }),
    "tortoise"
  )!;
  ok(removed.rows[0]!.removed, "the row records the removal");
  ok(removed.revision.length === 12);
});

await test("the revision identity is stable for one drifted set and differs across sets", () => {
  const a1 = readServedRevision(tortoiseMeta(), "tortoise")!;
  const a2 = readServedRevision(tortoiseMeta(), "tortoise")!;
  equal(a1.revision, a2.revision, "the same drifted set is the same revision");
  const b = readServedRevision(
    tortoiseMeta({ changed: [{ module: "tortoise.sdk" }], changed_count: 1 }),
    "tortoise"
  )!;
  ok(a1.revision !== b.revision, "a different drifted set is a different revision");
});

// ── the handshake (initialize) ───────────────────────────────────────────
section("readHandshakeRevision — what `initialize` said");

await test("serverInfo.version is the revision a standard fingerprint rides on", () => {
  equal(readHandshakeRevision({ name: "tortoise-mcp", version: "1.2.3" }), "tortoise-mcp@1.2.3");
  equal(readHandshakeRevision({ version: "1.2.3" }), "1.2.3");
});

await test("a server that publishes the stamp at handshake time is read from serverInfo._meta", () => {
  const rev = readHandshakeRevision({ name: "x", version: "1", _meta: tortoiseMeta() });
  ok(rev && rev.startsWith("tortoise:"), String(rev));
});

await test("no version → undefined: a fabricated revision would be reported as fact", () => {
  equal(readHandshakeRevision({ name: "tortoise-mcp" }), undefined);
  equal(readHandshakeRevision(undefined), undefined);
  equal(readHandshakeRevision({ name: "x", version: "   " }), undefined);
});

// ── the decision: replace, or give up ────────────────────────────────────
section("ServedRevisionPolicy — one replacement per distinct revision");

await test("a stale local process is replaced, and that is announced once", () => {
  const policy = new ServedRevisionPolicy();
  const stamp = readServedRevision(tortoiseMeta(), "tortoise")!;
  const first = policy.observe("tortoise", stamp, { localProcess: true });
  equal(first.replace, true);
  equal(first.reason, "replace");
  equal(first.announce, true);
  equal(policy.replacementsFor("tortoise"), 1);
});

await test("THE RESTART LOOP: the same revision is never replaced twice", () => {
  const policy = new ServedRevisionPolicy();
  const stamp = readServedRevision(tortoiseMeta(), "tortoise")!;
  policy.observe("tortoise", stamp, { localProcess: true });
  const again = policy.observe("tortoise", stamp, { localProcess: true });
  equal(again.replace, false, "a second replacement of the same revision is the loop, not the fix");
  equal(again.reason, "already-attempted");
  equal(again.announce, true, "giving up is said once — a silent reuse is the defect");
  const third = policy.observe("tortoise", stamp, { localProcess: true });
  equal(third.announce, false, "and it is not repeated on every call");
  equal(policy.replacementsFor("tortoise"), 1);
});

await test("a FRESH stamp never replaces, and resets the session ceiling", () => {
  const policy = new ServedRevisionPolicy({ maxReplacements: 1 });
  const stale = readServedRevision(tortoiseMeta(), "tortoise")!;
  const fresh = readServedRevision(
    tortoiseMeta({ stale: false, changed: [], changed_count: 0 }),
    "tortoise"
  )!;
  equal(policy.observe("tortoise", stale, { localProcess: true }).replace, true);
  equal(policy.observe("tortoise", fresh, { localProcess: true }).replace, false);
  equal(policy.replacementsFor("tortoise"), 0, "the last replacement worked — the ceiling is about the next drift");
  const other = readServedRevision(
    tortoiseMeta({ changed: [{ module: "tortoise.sdk" }], changed_count: 1 }),
    "tortoise"
  )!;
  equal(policy.observe("tortoise", other, { localProcess: true }).replace, true);
});

await test("no stamp never replaces — 'cannot say' is not 'stale'", () => {
  const policy = new ServedRevisionPolicy();
  const d = policy.observe("tortoise", undefined, { localProcess: true });
  equal(d.replace, false);
  equal(d.reason, "no-stamp");
  equal(d.announce, false);
});

await test("a URL endpoint is never replaced, and says who must act", () => {
  const policy = new ServedRevisionPolicy();
  const stamp = readServedRevision(tortoiseMeta(), "tortoise")!;
  const d = policy.observe("tortoise", stamp, { localProcess: false });
  equal(d.replace, false, "a shared endpoint is not this client's to replace");
  equal(d.reason, "remote");
  equal(d.announce, true);
  equal(policy.replacementsFor("tortoise"), 0);
});

await test("the session ceiling stops distinct-revision churn", () => {
  const policy = new ServedRevisionPolicy({ maxReplacements: 2 });
  const revisions = [
    readServedRevision(tortoiseMeta({ changed: [{ module: "a" }], changed_count: 1 }), "t")!,
    readServedRevision(tortoiseMeta({ changed: [{ module: "b" }], changed_count: 1 }), "t")!,
    readServedRevision(tortoiseMeta({ changed: [{ module: "c" }], changed_count: 1 }), "t")!,
  ];
  equal(policy.observe("t", revisions[0]!, { localProcess: true }).replace, true);
  equal(policy.observe("t", revisions[1]!, { localProcess: true }).replace, true);
  const capped = policy.observe("t", revisions[2]!, { localProcess: true });
  equal(capped.replace, false);
  equal(capped.reason, "budget-spent");
  equal(capped.announce, true);
});

await test("the remembered set is bounded (a long session cannot grow without end)", () => {
  const policy = new ServedRevisionPolicy({ maxReplacements: 100, maxRemembered: 2 });
  for (const name of ["a", "b", "c"]) {
    policy.observe(
      "t",
      readServedRevision(tortoiseMeta({ changed: [{ module: name }], changed_count: 1 }), "t")!,
      { localProcess: true }
    );
  }
  equal(policy.attemptedFor("t").length, 2);
});

// ── the one line of output ───────────────────────────────────────────────
section("formatServedRevisionLine — one line, and it says what happened");

const staleStamp = readServedRevision(tortoiseMeta(), "tortoise")!;

await test("a replacement names what drifted and what replaced it", () => {
  const policy = new ServedRevisionPolicy();
  const decision = policy.observe("tortoise", staleStamp, { localProcess: true });
  const line = formatServedRevisionLine({
    serverName: "tortoise",
    stamp: staleStamp,
    decision,
    previousRevision: "tortoise-mcp@1.2.3",
    outcome: { replaced: true, spawnedRevision: "tortoise-mcp@1.2.3", replacements: 1 },
  });
  ok(/serving stale code/.test(line), line);
  ok(/2 module\(s\) changed under it/.test(line), line);
  ok(/tortoise\.vector_write/.test(line), line);
  ok(/spawned as tortoise-mcp@1\.2\.3/.test(line), line);
  ok(/replaced the process/.test(line), line);
  equal(line.split("\n").length, 1, "ONE line");
});

await test("a failed replacement says the revision will not be retried", () => {
  const policy = new ServedRevisionPolicy();
  const decision = policy.observe("tortoise", staleStamp, { localProcess: true });
  const line = formatServedRevisionLine({
    serverName: "tortoise",
    stamp: staleStamp,
    decision,
    outcome: { replaced: false, error: "spawn python3 ENOENT", replacements: 1 },
  });
  ok(/replacing the process FAILED \(spawn python3 ENOENT\)/.test(line), line);
  ok(/will not be retried/.test(line), line);
});

await test("a URL endpoint says why the client is not acting", () => {
  const policy = new ServedRevisionPolicy();
  const decision = policy.observe("tortoise", staleStamp, { localProcess: false });
  const line = formatServedRevisionLine({ serverName: "tortoise", stamp: staleStamp, decision });
  ok(/NOT replacing/.test(line), line);
  ok(/URL endpoint/.test(line), line);
  ok(/must restart it/.test(line), line);
});

await test("giving up on an already-tried revision is stated, not silent", () => {
  const policy = new ServedRevisionPolicy();
  policy.observe("tortoise", staleStamp, { localProcess: true });
  const decision = policy.observe("tortoise", staleStamp, { localProcess: true });
  const line = formatServedRevisionLine({ serverName: "tortoise", stamp: staleStamp, decision });
  ok(/still reports stale code/.test(line), line);
  ok(/restart loop, not the fix/.test(line), line);
});

// ── summary ──────────────────────────────────────────────────────────────
console.log(`\n${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
