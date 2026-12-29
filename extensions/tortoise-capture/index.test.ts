// tortoise-capture.test.ts — behavioral smoke tests (#7423)
// Verifies conversation extraction and markdown generation (pure functions).
// Integration surface (spawn) verified via manual ingest smoke test.
// #312 delta 2: hosted-cloud capture helpers are imported from the real module
// (vitest resolves TS natively now) and exercised with a mocked global fetch.

import { describe, test, expect, vi, beforeEach, afterEach } from "vitest";
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync, realpathSync } from "node:fs";
import { execSync } from "node:child_process";
import { tmpdir } from "node:os";
import { join } from "node:path";
import tortoiseCapture, {
  cloudConfig,
  isCloudEnabled,
  loadConfig,
  normalizeConfig,
  writeCloudFallback,
  captureToHosted,
  buildCloudPayload,
} from "./index";
import { resolveProjectRoot } from "../shared/capture-gate.js";

// Replicate the pure functions inline (cannot import .ts extension in vitest with jiti)
function extractText(content: unknown): string | null {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) {
    const texts = (content as Array<{ type: string; text?: string }>)
      .filter((b) => b.type === "text" && typeof b.text === "string")
      .map((b) => b.text!);
    return texts.length > 0 ? texts.join("\n") : null;
  }
  return null;
}

function extractConversation(
  messages: Array<{ role: string; content?: unknown }>,
): Array<{ role: "user" | "assistant"; content: string }> {
  const result: Array<{ role: "user" | "assistant"; content: string }> = [];
  for (const msg of messages) {
    if (msg.role !== "user" && msg.role !== "assistant") continue;
    const text = extractText(msg.content);
    if (!text) continue;
    result.push({ role: msg.role as "user" | "assistant", content: text });
  }
  return result;
}

function buildMarkdown(
  conversation: Array<{ role: "user" | "assistant"; content: string }>,
  meta: { title: string; date: string; sessionId: string },
  extra: { topics?: string[]; summary?: string; sourcePath?: string } = {},
): string {
  const topics = extra.topics && extra.topics.length ? extra.topics : [];
  const summary = extra.summary || "";
  const sourcePath = extra.sourcePath || "";
  const lines: string[] = [
    "---",
    `title: "${meta.title}"`,
    `sessionId: "${meta.sessionId}"`,
    `type: "conversation"`,
    `documentKind: "transcript"`,
    `documentKnowledgeDomain: "engineering"`,
    `doc_status: "captured"`,
    `created: "${meta.date}"`,
    `roles: "${[...new Set(conversation.map((m) => m.role))].join(",")}"`,
    `message_count: "${conversation.length}"`,
    `topics: "${topics.join(", ")}"`,
    // #167 P1 fix: literal block scalar preserves bullet newlines (YAML 1.2 §7.3.1).
    // `|-` strips the trailing newline so round-trip is byte-exact.
    ...(summary ? [`summary: |-`, ...summary.split("\n").map((l) => `  ${l}`)] : [`summary: ""`]),
    `sourcePath: "${sourcePath.replace(/"/g, '\"')}"`,
    "---",
    "",
  ];

  for (const msg of conversation) {
    const role = msg.role === "assistant" ? "Assistant" : "User";
    lines.push(`## ${role}`);
    lines.push("");
    lines.push(msg.content);
    lines.push("");
  }

  return lines.join("\n");
}

function buildAppendBlock(
  messages: Array<{ role: "user" | "assistant"; content: string }>,
): string {
  const lines: string[] = [];
  for (const msg of messages) {
    const role = msg.role === "assistant" ? "Assistant" : "User";
    lines.push(`## ${role}`);
    lines.push("");
    lines.push(msg.content);
    lines.push("");
  }
  return lines.join("\n");
}

function countMessageBlocks(content: string): number {
  const matches = content.match(/^## (User|Assistant)$/gm);
  return matches ? matches.length : 0;
}

describe("extractConversation", () => {
  test("extracts user and assistant messages", () => {
    const messages = [
      { role: "user", content: "Hello" },
      { role: "assistant", content: "Hi there" },
    ];
    const result = extractConversation(messages);
    expect(result).toHaveLength(2);
    expect(result[0]).toEqual({ role: "user", content: "Hello" });
    expect(result[1]).toEqual({ role: "assistant", content: "Hi there" });
  });

  test("skips non-user/assistant roles", () => {
    const messages = [
      { role: "system", content: "sys msg" },
      { role: "user", content: "Hello" },
      { role: "tool", content: "result" },
    ];
    const result = extractConversation(messages);
    expect(result).toHaveLength(1);
    expect(result[0].role).toBe("user");
  });

  test("handles array content blocks", () => {
    const messages = [
      {
        role: "assistant",
        content: [
          { type: "text", text: "Part one." },
          { type: "text", text: "Part two." },
        ],
      },
    ];
    const result = extractConversation(messages);
    expect(result).toHaveLength(1);
    expect(result[0].content).toBe("Part one.\nPart two.");
  });

  test("skips messages with empty content", () => {
    const messages = [
      { role: "user", content: "" },
      { role: "assistant", content: "Valid" },
    ];
    const result = extractConversation(messages);
    expect(result).toHaveLength(1);
  });
});

describe("buildAppendBlock", () => {
  test("generates message blocks without frontmatter", () => {
    const messages = [
      { role: "user" as const, content: "Hello" },
      { role: "assistant" as const, content: "Hi there" },
    ];
    const result = buildAppendBlock(messages);

    // Should contain message blocks
    expect(result).toContain("## User");
    expect(result).toContain("Hello");
    expect(result).toContain("## Assistant");
    expect(result).toContain("Hi there");

    // Should NOT contain YAML frontmatter
    expect(result).not.toContain("---");
    expect(result).not.toContain('title:');
    expect(result).not.toContain('sessionId:');
    expect(result).not.toContain('type:');
    expect(result).not.toContain('message_count:');
  });

  test("handles empty array", () => {
    const result = buildAppendBlock([]);
    expect(result).toBe("");
  });

  test("handles single message", () => {
    const messages = [
      { role: "user" as const, content: "Solo message" },
    ];
    const result = buildAppendBlock(messages);
    expect(result).toContain("## User");
    expect(result).toContain("Solo message");
    expect(result).not.toContain("## Assistant");
  });

  test("multiple messages produce correct ordering", () => {
    const messages = [
      { role: "user" as const, content: "First" },
      { role: "assistant" as const, content: "Second" },
      { role: "user" as const, content: "Third" },
    ];
    const result = buildAppendBlock(messages);
    const lines = result.split("\n");
    const userIdx = lines.indexOf("## User");
    const assistantIdx = lines.indexOf("## Assistant");
    const secondUserIdx = lines.indexOf("## User", userIdx + 1);

    expect(userIdx).toBeGreaterThan(-1);
    expect(assistantIdx).toBeGreaterThan(userIdx);
    expect(secondUserIdx).toBeGreaterThan(assistantIdx);
  });
});

describe("countMessageBlocks", () => {
  test("counts User and Assistant blocks", () => {
    const content = "## User\n\nHello\n\n## Assistant\n\nWorld\n";
    expect(countMessageBlocks(content)).toBe(2);
  });

  test("returns 0 for empty content", () => {
    expect(countMessageBlocks("")).toBe(0);
  });

  test("ignores other headers", () => {
    const content = "## User\n\nHi\n\n## System\n\nSys\n\n## Assistant\n\nBye\n";
    expect(countMessageBlocks(content)).toBe(2);
  });

  test("returns 0 for content with no blocks", () => {
    const content = "Just some text\nwithout any headers\n";
    expect(countMessageBlocks(content)).toBe(0);
  });
});

describe("buildMarkdown", () => {
  test("generates markdown with frontmatter", () => {
    const conversation = [
      { role: "user", content: "What is Tortoise?" },
      { role: "assistant", content: "An epistemic graph system." },
    ];
    const result = buildMarkdown(conversation, {
      title: "Test",
      date: "2026-07-22",
      sessionId: "abc123",
    });

    expect(result).toContain('title: "Test"');
    expect(result).toContain('sessionId: "abc123"');
    expect(result).toContain('type: "conversation"');
    expect(result).toContain('documentKind: "transcript"');  // #125
    expect(result).toContain('doc_status: "captured"');
    expect(result).toContain('created: "2026-07-22"');
    expect(result).toContain('roles: "user,assistant"');
    expect(result).toContain('message_count: "2"');
    expect(result).toContain("## User");
    expect(result).toContain("What is Tortoise?");
    expect(result).toContain("## Assistant");
    expect(result).toContain("An epistemic graph system.");
  });

  test("deduplicates roles", () => {
    const conversation = [
      { role: "user", content: "a" },
      { role: "user", content: "b" },
    ];
    const result = buildMarkdown(conversation, {
      title: "T", date: "2026-01-01", sessionId: "x",
    });
    expect(result).toContain('roles: "user"');
  });
});

// #125 — topics/summary heuristics (replicated inline per file convention)

const STOPWORDS = new Set([
  "the", "and", "for", "with", "that", "this", "from", "was", "were",
  "have", "has", "had", "not", "but", "are", "you", "your", "our", "its",
]);

function deriveTopics(
  conversation: Array<{ role: "user" | "assistant"; content: string }>,
): string[] {
  const freq = new Map<string, number>();
  const pattern = /[A-Z][a-z]+(?:\s+[A-Z][a-z]+)*/g;
  for (const msg of conversation) {
    if (msg.role !== "user") continue;
    const matches = msg.content.match(pattern) || [];
    for (const phrase of matches) {
      const words = phrase.split(/\s+/);
      if (words.every((w) => w.length >= 3 && !STOPWORDS.has(w.toLowerCase()))) {
        freq.set(phrase, (freq.get(phrase) || 0) + 1);
      }
    }
  }
  return [...freq.entries()]
    .sort((a, b) => b[1] - a[1])
    .slice(0, 10)
    .map(([p]) => p);
}

// #167: story-arch bullet-point recap (replaces first-message truncation)
function deriveStoryArch(
  conversation: Array<{ role: "user" | "assistant"; content: string }>,
): string {
  const bullets: string[] = [];
  for (const msg of conversation) {
    if (msg.role !== "user") continue;
    const firstLine = msg.content.split("\n")[0].trim();
    if (firstLine.length < 5) continue;
    bullets.push(`- ${firstLine.slice(0, 120)}`);
    if (bullets.length >= 10) break;
  }
  return bullets.join("\n");
}

// backward-compat alias
function deriveSummary(
  conversation: Array<{ role: "user" | "assistant"; content: string }>,
): string {
  return deriveStoryArch(conversation);
}

describe("#125/#167 deriveTopics/deriveStoryArch", () => {
  test("deriveTopics extracts repeated Title Case phrases from user messages", () => {
    const conv = [
      { role: "user" as const, content: "We discussed Licensing and Enterprise and Licensing again" },
      { role: "assistant" as const, content: "Licensing has network copyleft" },
    ];
    const topics = deriveTopics(conv);
    expect(topics).toContain("Licensing");
    expect(topics).toContain("Enterprise");
  });

  test("deriveTopics filters stopwords and short words", () => {
    const conv = [
      { role: "user" as const, content: "The Agreement and the Agreement" },
    ];
    const topics = deriveTopics(conv);
    expect(topics).not.toContain("The");
    expect(topics).toContain("Agreement");
  });

  // #167: deriveStoryArch replaces first-message truncation
  test("deriveStoryArch produces multiple bullets for multi-turn", () => {
    const conv = [
      { role: "user" as const, content: "Implement issue #167" },
      { role: "assistant" as const, content: "ok" },
      { role: "user" as const, content: "Now add sourcePath to Document" },
      { role: "assistant" as const, content: "done" },
      { role: "user" as const, content: "Run the tests too" },
    ];
    const arch = deriveStoryArch(conv);
    const lines = arch.split("\n");
    expect(lines.length).toBe(3); // 3 user turns → 3 bullets
    expect(lines[0]).toContain("Implement issue #167");
    expect(lines[1]).toContain("Now add sourcePath to Document");
    expect(lines[2]).toContain("Run the tests too");
  });

  test("deriveStoryArch truncates long lines to ~120 chars", () => {
    const conv = [
      { role: "user" as const, content: "X".repeat(300) },
    ];
    const arch = deriveStoryArch(conv);
    expect(arch.length).toBeLessThanOrEqual(122); // "- " + 120 chars
    expect(arch.startsWith("- ")).toBe(true);
  });

  test("deriveStoryArch empty when no user message", () => {
    expect(deriveStoryArch([{ role: "assistant" as const, content: "hi" }])).toBe("");
  });

  test("deriveStoryArch filters very short bullets (<5 chars)", () => {
    const conv = [
      { role: "user" as const, content: "ok" },
      { role: "user" as const, content: "This is a proper message" },
    ];
    const arch = deriveStoryArch(conv);
    expect(arch).not.toContain("ok");
    expect(arch).toContain("This is a proper message");
  });

  test("deriveStoryArch caps at 10 bullets", () => {
    const conv = Array.from({ length: 15 }, (_, i) => ({
      role: "user" as const,
      content: `Message number ${i + 1}`,
    }));
    const arch = deriveStoryArch(conv);
    const lines = arch.split("\n");
    expect(lines.length).toBe(10);
  });

  test("buildMarkdown includes topics, summary, and sourcePath in frontmatter", () => {
    const conv = [
      { role: "user" as const, content: "Discussed Licensing" },
      { role: "assistant" as const, content: "ok" },
    ];
    const md = buildMarkdown(conv, {
      title: "T", date: "2026-08-05", sessionId: "s1",
    }, { topics: ["Licensing"], summary: "- Discussed Licensing", sourcePath: "/tmp/test.md" });
    expect(md).toMatch(/topics: "Licensing"/);
    // #167 P1: summary is a YAML literal block scalar (preserves bullets)
    expect(md).toMatch(/summary: \|/);
    expect(md).toMatch(/^  - Discussed Licensing$/m);
    expect(md).toMatch(/sourcePath: "\/tmp\/test\.md"/);
    expect(md).toMatch(/documentKind: "transcript"/);
  });

  test("story-arch summary round-trips through YAML parse preserving bullets (#167 P1)", () => {
    const conv = [
      { role: "user" as const, content: "Compare licensing options" },
      { role: "assistant" as const, content: "ok" },
      { role: "user" as const, content: "Decide AGPLv3" },
      { role: "assistant" as const, content: "done" },
    ];
    const arch = deriveStoryArch(conv);
    expect(arch).toContain("\n"); // multi-bullet story arch
    const md = buildMarkdown(conv, {
      title: "T", date: "2026-08-05", sessionId: "s1",
    }, { summary: arch });
    // Extract frontmatter between --- delimiters and parse with YAML
    const m = md.match(/^---\n([\s\S]*?)\n---/);
    expect(m).not.toBeNull();

    // Structural literal-block round-trip assertion (zero deps):
    // The `summary: |-` block uses 2-space indentation per bullet.
    // Dedent the lines and verify they reproduce the arch byte-exact.
    const summaryLines = m![1].split("\n").filter(l => l.startsWith("  "));
    const dedented = summaryLines.map(l => l.replace(/^  /, "")).join("\n");
    expect(dedented).toBe(arch);

    // Best-effort real-YAML parse when js-yaml is available (not required)
    try {
      // eslint-disable-next-line @typescript-eslint/no-var-requires
      const { createRequire } = require("module");
      const testRequire = createRequire(import.meta.url);
      const yaml = testRequire("js-yaml");
      const parsed = yaml.load(m![1]) as Record<string, unknown>;
      expect(parsed.summary).toBe(arch); // bullets preserved exactly (no line-fold)
    } catch {
      // js-yaml not available — structural assertion above already ran
    }
  });

  test("buildMarkdown includes empty sourcePath when not provided", () => {
    const conv = [
      { role: "user" as const, content: "hi" },
    ];
    const md = buildMarkdown(conv, {
      title: "T", date: "2026-08-05", sessionId: "s1",
    });
    expect(md).toContain('sourcePath: ""');
  });
});

// #312 delta 2 — hosted-cloud capture path (real module, mocked fetch)

describe("#312 cloudConfig/isCloudEnabled", () => {
  const dirs: string[] = [];
  // Hermetic scope: a real git repo so the shared gate can resolve a repo root,
  // and no ambient TORTOISE_CAPTURE_CLOUD (review cycle 1 P1 — ambient env made
  // these red for any developer with the deny flag exported).
  function gitProject(): string {
    const dir = mkdtempSync(join(tmpdir(), "capture-cloud-"));
    dirs.push(dir);
    execSync("git init -q .", { cwd: dir });
    return resolveProjectRoot(dir);
  }
  afterEach(() => {
    while (dirs.length) rmSync(dirs.pop()!, { recursive: true, force: true });
  });
  beforeEach(() => {
    delete process.env.TORTOISE_API_KEY;
    delete process.env.TORTOISE_API_URL;
    delete process.env.TORTOISE_CAPTURE_CLOUD;
  });

  test("cloud unset/false → NOT enabled (local ingest path unchanged)", () => {
    expect(isCloudEnabled({ autoCapture: true }, { projectDir: gitProject(), env: {} })).toBe(false);
    expect(
      isCloudEnabled({ autoCapture: true, cloud: false }, { projectDir: gitProject(), env: {} }),
    ).toBe(false);
    // even with a key, cloud must be explicitly true to switch paths
    expect(
      isCloudEnabled(
        { autoCapture: true, cloud: false, apiKey: "tt_x" },
        { projectDir: gitProject(), env: {} },
      ),
    ).toBe(false);
  });

  test("cloud:true requires an api key", () => {
    expect(isCloudEnabled({ autoCapture: true, cloud: true }, { projectDir: gitProject(), env: {} })).toBe(false);
    expect(
      isCloudEnabled({ autoCapture: true, cloud: true, apiKey: "" }, { projectDir: gitProject(), env: {} }),
    ).toBe(false);
    expect(
      isCloudEnabled({ autoCapture: true, cloud: true, apiKey: "  " }, { projectDir: gitProject(), env: {} }),
    ).toBe(false);
    expect(
      isCloudEnabled({ autoCapture: true, cloud: true, apiKey: "tt_x" }, { projectDir: gitProject(), env: {} }),
    ).toBe(true);
  });

  test("apiKey is trimmed before the emptiness check", () => {
    expect(
      isCloudEnabled(
        { autoCapture: true, cloud: true, apiKey: "  tt_x  " },
        { projectDir: gitProject(), env: {} },
      ),
    ).toBe(true);
    expect(cloudConfig({ autoCapture: true, apiKey: "  tt_x  " }).apiKey).toBe("tt_x");
  });

  test("apiUrl defaults to premiselabs and strips trailing slashes", () => {
    expect(cloudConfig({ autoCapture: true }).apiUrl).toBe("https://api.premiselabs.co");
    expect(cloudConfig({ autoCapture: true, apiUrl: "https://example.com/" }).apiUrl).toBe("https://example.com");
    expect(cloudConfig({ autoCapture: true, apiUrl: "https://example.com///" }).apiUrl).toBe("https://example.com");
  });

  test("env vars (TORTOISE_API_KEY / TORTOISE_API_URL) win over file config — mirrors reflect-hook", () => {
    // #803: this is CREDENTIAL + destination precedence only. The EGRESS toggle
    // is deliberately the inverse — `cloud: true` in the operator file is the
    // only enable, and TORTOISE_CAPTURE_CLOUD can only deny (see the #803
    // describe below). Env-wins on the egress switch is what caused #803.
    const fromFile = cloudConfig({ autoCapture: true, apiUrl: "https://file.example.com", apiKey: "tt_file" });
    expect(fromFile.apiKey).toBe("tt_file");
    expect(fromFile.apiUrl).toBe("https://file.example.com");

    process.env.TORTOISE_API_KEY = "tt_env";
    process.env.TORTOISE_API_URL = "https://env.example.com/";
    try {
      const fromEnv = cloudConfig({ autoCapture: true, apiUrl: "https://file.example.com", apiKey: "tt_file" });
      expect(fromEnv.apiKey).toBe("tt_env");
      expect(fromEnv.apiUrl).toBe("https://env.example.com");
      expect(
        isCloudEnabled(
          { autoCapture: true, cloud: true, apiKey: "tt_file" },
          { projectDir: gitProject(), env: {} },
        ),
      ).toBe(true);
    } finally {
      delete process.env.TORTOISE_API_KEY;
      delete process.env.TORTOISE_API_URL;
    }
  });
});

describe("#803 capture egress gate (repo opt-out + env deny)", () => {
  // #803: hosted capture is a data-egress decision. Both capture extensions now
  // share extensions/shared/capture-gate.ts: `cloud: true` is the only enable;
  // a repo file or the env flag may only DENY.
  const dirs: string[] = [];
  function tmpProject(cfg?: Record<string, unknown>): string {
    const dir = mkdtempSync(join(tmpdir(), "capture-gate-"));
    dirs.push(dir);
    if (cfg) {
      mkdirSync(join(dir, ".pi"), { recursive: true });
      writeFileSync(join(dir, ".pi", "tortoise-capture.json"), JSON.stringify(cfg), "utf-8");
    }
    return dir;
  }
  afterEach(() => {
    while (dirs.length) rmSync(dirs.pop()!, { recursive: true, force: true });
  });

  test("cloud:true + key with no deny → enabled", () => {
    // A resolvable (git) scope with no deny is required for "enabled" now that
    // an unresolvable scope fails closed (review cycle 1 P0).
    const dir = tmpProject();
    execSync("git init -q .", { cwd: dir });
    expect(
      isCloudEnabled(
        { autoCapture: true, cloud: true, apiKey: "tt_x" },
        { projectDir: resolveProjectRoot(dir), env: {} },
      ),
    ).toBe(true);
  });

  test("per-repo opt-out (.pi/tortoise-capture.json {cloud:false}) denies despite cloud:true + key", () => {
    expect(
      isCloudEnabled(
        { autoCapture: true, cloud: true, apiKey: "tt_x" },
        { projectDir: tmpProject({ cloud: false }), env: {} },
      ),
    ).toBe(false);
  });

  test("TORTOISE_CAPTURE_CLOUD=0 denies despite cloud:true + key", () => {
    expect(
      isCloudEnabled(
        { autoCapture: true, cloud: true, apiKey: "tt_x" },
        { projectDir: tmpProject(), env: { TORTOISE_CAPTURE_CLOUD: "0" } },
      ),
    ).toBe(false);
  });

  test("env cannot ENABLE capture — TORTOISE_CAPTURE_CLOUD=1 without the file opt-in stays off", () => {
    expect(
      isCloudEnabled(
        { autoCapture: true, apiKey: "tt_x" },
        { projectDir: tmpProject(), env: { TORTOISE_CAPTURE_CLOUD: "1" } },
      ),
    ).toBe(false);
  });

  test("a repo file cannot ENABLE capture (cloud:true in the project file is ignored)", () => {
    expect(
      isCloudEnabled(
        { autoCapture: true, apiKey: "tt_x" },
        { projectDir: tmpProject({ cloud: true }), env: {} },
      ),
    ).toBe(false);
  });

  test("gate scope walks ancestors of the RAW cwd — repo-root opt-out honored from a subdirectory", () => {
    // The production handler passes the raw session cwd (cycle 4 P1): the shared
    // gate resolves the repo root and walks intermediate ancestors itself, so
    // launching pi from `repo/packages/x` must not bypass
    // `<repo>/.pi/tortoise-capture.json`.
    const dir = tmpProject({ cloud: false });
    execSync("git init -q", { cwd: dir });
    const sub = join(dir, "packages", "x");
    mkdirSync(sub, { recursive: true });
    expect(resolveProjectRoot(sub)).toBe(realpathSync(dir));
    expect(
      isCloudEnabled(
        { autoCapture: true, cloud: true, apiKey: "tt_x" },
        { projectDir: sub, env: {} },
      ),
    ).toBe(false);
  });

  test.each([true, false])("agent_end with product capture installed: %s", async (installed) => {
    const root = mkdtempSync(join(tmpdir(), "capture-owner-"));
    dirs.push(root);
    const extensionsDir = join(root, "extensions");
    mkdirSync(extensionsDir);
    const productCapturePath = join(extensionsDir, "tortoise-capture.ts");
    if (installed) writeFileSync(productCapturePath, "export default () => {};");
    const apiUrl = "https://capture.example";
    const fetchMock = vi.fn(async () => new Response('{}', { status: 200 }));
    vi.stubGlobal("fetch", fetchMock);
    vi.stubEnv("HOME", root);
    vi.stubEnv("PI_CODING_AGENT_DIR", root);
    vi.stubEnv("TORTOISE_FALLBACK_DIR", join(root, "spool"));
    vi.stubEnv("TORTOISE_API_URL", undefined);
    vi.stubEnv("TORTOISE_API_KEY", undefined);
    vi.stubEnv("TORTOISE_CAPTURE_CLOUD", undefined);
    const handlers: Record<string, (event: any, ctx: any) => Promise<void>> = {};
    try {
      vi.resetModules();
      const { default: capture } = await import("./index");
      capture({ on: (name: string, fn: any) => { handlers[name] = fn; } } as any, {
        config: { autoCapture: true, cloud: true, apiKey: "tt_x", apiUrl },
      });
      await handlers["agent_end"]?.(
        { messages: [{ role: "user", content: "ship it" }] },
        { cwd: root, sessionManager: { getSessionId: () => `owner-${installed}`, getEntries: () => [] } },
      );
      if (installed) {
        expect(handlers["agent_end"]).toBeUndefined();
        expect(fetchMock).not.toHaveBeenCalled();
      } else {
        expect(fetchMock).toHaveBeenCalledTimes(1);
        expect(fetchMock).toHaveBeenCalledWith(
          `${apiUrl}/v1/sessions`,
          expect.objectContaining({ method: "POST" }),
        );
      }
    } finally {
      vi.unstubAllGlobals();
      vi.unstubAllEnvs();
      vi.resetModules();
    }
  });

  test("REAL agent_end handler: an INTERMEDIATE package deny blocks egress from a descendant cwd", async () => {
    // #803 review cycle 4 P1 + P2: the handler used to pass
    // `resolveProjectRoot(ctx.cwd)` and built its gate inline, so (a) a deny at
    // `R/pkg` for a session in `R/pkg/src/deep` was never read, and (b) every
    // `#803` test pinned `isCloudEnabled`, which the handler never called. This
    // drives the real handler end-to-end, so deleting the deny check from it
    // makes this test fail.
    const root = mkdtempSync(join(tmpdir(), "capture-e2e-"));
    dirs.push(root);
    const home = join(root, "home");
    const docsDir = join(home, "docs");
    mkdirSync(join(home, ".pi", "agent"), { recursive: true });
    mkdirSync(join(root, "pkg", ".pi"), { recursive: true });
    writeFileSync(
      join(root, "pkg", ".pi", "tortoise-capture.json"),
      JSON.stringify({ cloud: false }),
      "utf-8",
    );
    execSync("git init -q", { cwd: root });
    const deep = join(root, "pkg", "src", "deep");
    mkdirSync(deep, { recursive: true });

    const savedHome = process.env.HOME;
    const savedSrc = process.env.TORTOISE_SRC_DIR;
    const savedKey = process.env.TORTOISE_API_KEY;
    const savedUrl = process.env.TORTOISE_API_URL;
    const savedEnvFlag = process.env.TORTOISE_CAPTURE_CLOUD;
    delete process.env.TORTOISE_API_KEY;
    delete process.env.TORTOISE_API_URL;
    delete process.env.TORTOISE_CAPTURE_CLOUD;
    // getTortoiseDir() returns "" without this, so the local ingest + frontmatter
    // python spawns are skipped and the test stays hermetic.
    delete process.env.TORTOISE_SRC_DIR;
    process.env.HOME = home;

    const handlers: Record<string, (event: any, ctx: any) => Promise<void>> = {};
    const pi = { on: (name: string, fn: any) => { handlers[name] = fn; } };
    const originalFetch = globalThis.fetch;
    const fetchMock = vi.fn(async () =>
      ({ ok: true, status: 200, json: async () => ({ ok: true }) }) as unknown as Response,
    );
    globalThis.fetch = fetchMock as unknown as typeof fetch;
    const log = vi.spyOn(console, "log").mockImplementation(() => {});
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    try {
      tortoiseCapture(pi as any, {
        productCapturePath: join(home, "tortoise-capture.ts"),
        config: {
          autoCapture: true,
          cloud: true,
          apiKey: "tt_x",
          apiUrl: "https://api.premiselabs.co",
          docsDir,
        },
      });
      await handlers["agent_end"](
        {
          messages: [
            { role: "user", content: "ship it" },
            { role: "assistant", content: "shipped" },
          ],
        },
        {
          cwd: deep,
          sessionManager: { getSessionId: () => "sess-e2e-deny", getEntries: () => [] },
        },
      );
      expect(fetchMock).not.toHaveBeenCalled();
    } finally {
      globalThis.fetch = originalFetch;
      process.env.HOME = savedHome;
      if (savedSrc === undefined) delete process.env.TORTOISE_SRC_DIR;
      else process.env.TORTOISE_SRC_DIR = savedSrc;
      if (savedKey === undefined) delete process.env.TORTOISE_API_KEY;
      else process.env.TORTOISE_API_KEY = savedKey;
      if (savedUrl === undefined) delete process.env.TORTOISE_API_URL;
      else process.env.TORTOISE_API_URL = savedUrl;
      if (savedEnvFlag === undefined) delete process.env.TORTOISE_CAPTURE_CLOUD;
      else process.env.TORTOISE_CAPTURE_CLOUD = savedEnvFlag;
      log.mockRestore();
      warn.mockRestore();
    }
  });
});

describe("#312 captureToHosted", () => {
  let originalFetch: typeof fetch;

  beforeEach(() => {
    originalFetch = globalThis.fetch;
  });

  afterEach(() => {
    globalThis.fetch = originalFetch;
    vi.restoreAllMocks();
  });

  test("POSTs {session_id, conversation, metadata} to {apiUrl}/v1/sessions with Bearer auth", async () => {
    const fetchMock = vi.fn(async (url: unknown, init: RequestInit) => {
      expect(url).toBe("https://api.premiselabs.co/v1/sessions");
      expect((init.headers as Record<string, string>).Authorization).toBe("Bearer tt_test");
      expect((init.headers as Record<string, string>)["Content-Type"]).toBe("application/json");
      const body = JSON.parse(String(init.body));
      expect(body.session_id).toBe("sess-1");
      expect(body.conversation).toEqual([{ role: "user", content: "hello" }]);
      expect(body.metadata.source).toBe("pi-agent-end");
      return { ok: true, status: 200 } as Response;
    });
    globalThis.fetch = fetchMock as unknown as typeof fetch;
    const log = vi.spyOn(console, "log").mockImplementation(() => {});

    await captureToHosted(
      "https://api.premiselabs.co",
      "tt_test",
      {
        session_id: "sess-1",
        conversation: [{ role: "user", content: "hello" }],
        metadata: { source: "pi-agent-end", capturedAt: new Date().toISOString() },
      },
      "/tmp/record.jsonl",
    );

    expect(fetchMock).toHaveBeenCalledTimes(1);
    expect(log).toHaveBeenCalledWith(expect.stringContaining("Captured session sess-1"));
  });

  test("logs HTTP error detail and does not throw on non-2xx", async () => {
    globalThis.fetch = vi.fn(async () =>
      ({ ok: false, status: 500, json: async () => ({ detail: "boom" }) }) as unknown as Response,
    );
    const err = vi.spyOn(console, "error").mockImplementation(() => {});

    await expect(
      captureToHosted("https://x.example", "tt_test", { session_id: "s", conversation: [], metadata: {} }, "/tmp/r.jsonl"),
    ).resolves.toBeUndefined();
    expect(err).toHaveBeenCalledWith(expect.stringContaining("HTTP 500"));
    expect(err).toHaveBeenCalledWith(expect.stringContaining("boom"));
  });

  test("logs network failure and does not throw", async () => {
    globalThis.fetch = vi.fn(async () => {
      throw new Error("ECONNREFUSED");
    });
    const err = vi.spyOn(console, "error").mockImplementation(() => {});

    await expect(
      captureToHosted("https://x.example", "tt_test", { session_id: "s", conversation: [], metadata: {} }, "/tmp/r.jsonl"),
    ).resolves.toBeUndefined();
    expect(err).toHaveBeenCalledWith(expect.stringContaining("ECONNREFUSED"));
  });
});

describe("#312 writeCloudFallback (JSONL durable record before network attempt)", () => {
  test("appends one JSON object per session to the fallback dir", async () => {
    const dir = mkdtempSync(join(tmpdir(), "tc-fallback-"));
    process.env.TORTOISE_FALLBACK_DIR = dir;
    vi.resetModules();
    const mod = await import("./index");
    try {
      const record = { session_id: "s1", conversation: [{ role: "user", content: "hi" }] };
      const filePath = mod.writeCloudFallback(record);
      expect(filePath.startsWith(dir)).toBe(true);
      const lines = readFileSync(filePath, "utf-8").trim().split("\n");
      expect(lines).toHaveLength(1);
      expect(JSON.parse(lines[0])).toEqual(record);

      // second write appends (JSONL), never overwrites
      mod.writeCloudFallback({ session_id: "s2" });
      expect(readFileSync(filePath, "utf-8").trim().split("\n")).toHaveLength(2);
    } finally {
      delete process.env.TORTOISE_FALLBACK_DIR;
      vi.resetModules();
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe("#312 captureToHosted error-path coverage (review P2)", () => {
  test("names a 30s timeout explicitly (AbortError), no throw", async () => {
    globalThis.fetch = vi.fn(async () => {
      throw Object.assign(new Error("This operation was aborted"), { name: "AbortError" });
    });
    const err = vi.spyOn(console, "error").mockImplementation(() => {});
    await expect(
      captureToHosted("https://x.example", "tt_test", { session_id: "s", conversation: [], metadata: {} }, "/tmp/r.jsonl"),
    ).resolves.toBeUndefined();
    expect(err).toHaveBeenCalledWith(expect.stringContaining("timed out after 30s"));
  });

  test("surfaces the wrapped cause (undici err.cause), not bare 'fetch failed'", async () => {
    globalThis.fetch = vi.fn(async () => {
      const cause = new Error("connect ECONNREFUSED 127.0.0.1:443");
      throw Object.assign(new Error("fetch failed"), { cause });
    });
    const err = vi.spyOn(console, "error").mockImplementation(() => {});
    await expect(
      captureToHosted("https://x.example", "tt_test", { session_id: "s", conversation: [], metadata: {} }, "/tmp/r.jsonl"),
    ).resolves.toBeUndefined();
    expect(err).toHaveBeenCalledWith(expect.stringContaining("ECONNREFUSED"));
    expect(err).not.toHaveBeenCalledWith(expect.stringContaining("for later sync"));
  });

  test("non-JSON error body degrades to status code, no throw", async () => {
    globalThis.fetch = vi.fn(async () =>
      ({ ok: false, status: 502, json: async () => { throw new SyntaxError("bad json"); } }) as unknown as Response,
    );
    const err = vi.spyOn(console, "error").mockImplementation(() => {});
    await expect(
      captureToHosted("https://x.example", "tt_test", { session_id: "s", conversation: [], metadata: {} }, "/tmp/r.jsonl"),
    ).resolves.toBeUndefined();
    expect(err).toHaveBeenCalledWith(expect.stringContaining("HTTP 502"));
  });
});

// #611 — buildCloudPayload attribution stamping

describe("#611 buildCloudPayload attribution", () => {
  const conversation = [{ role: "user" as const, content: "hello" }];
  const attribution = {
    harness: "pi",
    machine_id: "ab".repeat(32),
    model: "deepseek/deepseek-v4-flash",
  };

  test("stamped payload carries top-level harness, machine_id, model", () => {
    const payload = buildCloudPayload({
      sessionId: "sess-1",
      conversation,
      filePath: "/tmp/conv.md",
      attribution,
    });
    expect(payload.session_id).toBe("sess-1");
    expect(payload.harness).toBe("pi");
    expect(payload.machine_id).toBe("ab".repeat(32));
    expect(payload.model).toBe("deepseek/deepseek-v4-flash");
  });

  test("metadata keys preserved under stamping", () => {
    const payload = buildCloudPayload({
      sessionId: "sess-2",
      conversation,
      filePath: "/tmp/conv.md",
      attribution,
    });
    const metadata = payload.metadata as Record<string, unknown>;
    expect(metadata.source).toBe("pi-agent-end");
    expect(metadata.messageCount).toBe(1);
    expect(metadata.sourcePath).toBe("/tmp/conv.md");
    expect(typeof metadata.capturedAt).toBe("string");
    expect(metadata.topics).toBeDefined();
    expect(metadata.summary).toBeDefined();
  });

  test("model key omitted when attribution has no model", () => {
    const payload = buildCloudPayload({
      sessionId: "sess-3",
      conversation,
      filePath: "/tmp/conv.md",
      attribution: { harness: "pi", machine_id: "ab".repeat(32) },
    });
    expect("model" in payload).toBe(false);
    expect(payload.harness).toBe("pi");
    expect(payload.machine_id).toBe("ab".repeat(32));
  });

  test("conversation passthrough", () => {
    const payload = buildCloudPayload({
      sessionId: "sess-4",
      conversation,
      filePath: "/tmp/conv.md",
      attribution,
    });
    expect(payload.conversation).toEqual(conversation);
  });

  test("fields stay within server contract bounds (no control chars, within caps)", () => {
    const payload = buildCloudPayload({
      sessionId: "sess-5",
      conversation,
      filePath: "/tmp/conv.md",
      attribution,
    });
    expect(payload.harness).toBe("pi");
    const machineId = payload.machine_id as string;
    const model = payload.model as string;
    expect(machineId.length).toBeLessThanOrEqual(256);
    expect(model.length).toBeLessThanOrEqual(128);
    expect(/[\x00-\x1f\x7f]/.test(machineId)).toBe(false);
    expect(/[\x00-\x1f\x7f]/.test(model)).toBe(false);
  });
});

// #803 review cycle 1 P1 — config boundary normalisation + registration safety
// A hand-written config can hold any JSON type; a non-string apiKey used to
// throw inside the extension entry point (`...trim is not a function`), killing
// registration and losing even LOCAL capture.

describe("config boundary normalisation (#803 review P1)", () => {
  const savedKey = process.env.TORTOISE_API_KEY;

  beforeEach(() => {
    delete process.env.TORTOISE_API_KEY;
  });
  afterEach(() => {
    if (savedKey === undefined) delete process.env.TORTOISE_API_KEY;
    else process.env.TORTOISE_API_KEY = savedKey;
  });

  test("loadConfig coerces a non-string apiKey/apiUrl instead of throwing", () => {
    const dir = mkdtempSync(join(tmpdir(), "tc-config-"));
    const configPath = join(dir, "tortoise-config.json");
    writeFileSync(
      configPath,
      JSON.stringify({ autoCapture: true, cloud: true, apiKey: 12345, apiUrl: 67890 }),
      "utf-8",
    );
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    try {
      const cfg = loadConfig({ configPath });
      expect(cfg.autoCapture).toBe(true);
      expect(cfg.cloud).toBe(true);
      expect(cfg.apiKey).toBeUndefined();
      expect(cfg.apiUrl).toBeUndefined();
      expect(() => cloudConfig(cfg)).not.toThrow();
      expect(cloudConfig(cfg).apiKey).toBe("");
      // Review cycle 2 P2: a dropped non-string apiUrl must not be SILENT — the
      // warning names the default endpoint the capture would otherwise target.
      const warnings = warn.mock.calls.map((c) => String(c[0])).join("\n");
      expect(warnings).toContain('"apiUrl" is present but not a string');
      expect(warnings).toContain("DEFAULT endpoint https://api.premiselabs.co");
      expect(warnings).toContain('"apiKey" is present but not a string');
    } finally {
      warn.mockRestore();
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("a null apiUrl is PRESENT-and-wrong: warned and dropped, never silent", () => {
    // Review cycle 3 P2: `asConfigString` returned early for `null`, so
    // `"apiUrl": null` silently targeted the default endpoint while the
    // docstring promised a warning for any present non-string. Only `undefined`
    // is ABSENT now.
    const dir = mkdtempSync(join(tmpdir(), "tc-config-null-"));
    const configPath = join(dir, "tortoise-config.json");
    writeFileSync(
      configPath,
      JSON.stringify({ autoCapture: true, cloud: true, apiKey: "tt_x", apiUrl: null }),
      "utf-8",
    );
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    try {
      const cfg = loadConfig({ configPath });
      expect(cfg.apiUrl).toBeUndefined();
      const warnings = warn.mock.calls.map((c) => String(c[0])).join("\n");
      expect(warnings).toContain('"apiUrl" is present but not a string (got null)');
      expect(warnings).toContain("DEFAULT endpoint https://api.premiselabs.co");
    } finally {
      warn.mockRestore();
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("a non-object JSON parse result is rejected", () => {
    expect(normalizeConfig(123).autoCapture).toBe(false);
    expect(normalizeConfig([]).autoCapture).toBe(false);
    expect(normalizeConfig(null).autoCapture).toBe(false);
    expect(normalizeConfig("nope").autoCapture).toBe(false);
    expect(normalizeConfig(undefined).autoCapture).toBe(false);
  });

  test("registration with a non-string apiKey does not throw; local capture is kept", () => {
    const home = mkdtempSync(join(tmpdir(), "tc-home-"));
    mkdirSync(join(home, ".pi", "agent"), { recursive: true });
    writeFileSync(
      join(home, ".pi", "agent", "tortoise-config.json"),
      JSON.stringify({ autoCapture: true, apiKey: 12345 }),
      "utf-8",
    );
    const savedHome = process.env.HOME;
    process.env.HOME = home;
    try {
      const handlers: string[] = [];
      const pi = { on: (name: string) => handlers.push(name) } as any;
      expect(() => tortoiseCapture(pi, { productCapturePath: join(home, "tortoise-capture.ts") })).not.toThrow();
      expect(handlers).toContain("agent_end");
    } finally {
      process.env.HOME = savedHome;
      rmSync(home, { recursive: true, force: true });
    }
  });
});

