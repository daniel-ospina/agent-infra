/**
 * shared/command-provenance.ts — handler-owned provenance for a bash command
 * rewritten by another extension's `tool_call` handler (#1868).
 *
 * review-enforcer's #984 gh/quota shim prefixes `event.input.command` with an
 * `export PATH=…` line; sequence-enforcer's checkpoint escape grammar must
 * judge the CALLER's command while the executed text keeps the prefix.
 *
 * ⛔ THE STORE MUST LIVE ON `globalThis`, NOT IN THIS MODULE'S SCOPE.
 * pi's extension loader builds a SEPARATE module graph per extension
 * (`moduleCache: false`), so a module-local `WeakMap` would be written by
 * review-enforcer and read as empty by sequence-enforcer — the escape stays
 * inert (#1419's class, measured again in #1868). The cell is a `Symbol.for`
 * key on globalThis, which is per-realm and shared across those graphs.
 *
 * The map is keyed by the `tool_call` EVENT OBJECT (not a caller-settable
 * `event.input` field) and binds the exact executed string: a later mutation
 * of `event.input.command` reads as `changed`, never as the recorded caller
 * command.
 */
const COMMAND_PROVENANCE_KEY = Symbol.for("pi.agent-infra.command-provenance.v1");

interface CommandProvenanceRecord {
  rawCommand: string;
  executedCommand: string;
}

interface CommandProvenanceCell {
  byEvent: WeakMap<object, CommandProvenanceRecord>;
}

function cell(): CommandProvenanceCell {
  const g = globalThis as unknown as Record<symbol, CommandProvenanceCell | undefined>;
  return (g[COMMAND_PROVENANCE_KEY] ??= { byEvent: new WeakMap() });
}

/** Record what the handler replaced: the caller's raw command and the exact
 *  text written into `event.input.command`. Called only on an actual mutation. */
export function recordCommandProvenance(
  event: object,
  rawCommand: string,
  executedCommand: string,
): void {
  if (typeof event !== "object" || event === null) return;
  cell().byEvent.set(event, { rawCommand, executedCommand });
}

export type CommandProvenance =
  | { state: "none" }
  | { state: "intact"; rawCommand: string }
  | { state: "changed" };

/**
 * What the checkpoint gate may validate for this event:
 *   - `none`    — no record (shim disabled, or the handler ran after the reader)
 *   - `intact`  — the recorded executed text still equals the current command;
 *                 `rawCommand` is the caller's original command
 *   - `changed` — the current command is not the recorded executed text (another
 *                 handler mutated it) → the reader must fail closed
 */
export function readCommandProvenance(event: object, currentCommand: unknown): CommandProvenance {
  if (typeof event !== "object" || event === null) return { state: "none" };
  const rec = cell().byEvent.get(event);
  if (!rec) return { state: "none" };
  if (currentCommand !== rec.executedCommand) return { state: "changed" };
  return { state: "intact", rawCommand: rec.rawCommand };
}

/** The registry key the provenance lives under — exported so a suite can prove
 *  the store is process-global rather than module-local. */
export const COMMAND_PROVENANCE_CELL_KEY = COMMAND_PROVENANCE_KEY;
