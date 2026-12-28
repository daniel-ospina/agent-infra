# agent-infra

Centralized agent infrastructure for Premise Labs repos. Extensions, skills, and scripts used by `tortoise`, `premise-labs`, and `eldato`.

## Source-Available Notice

This repository is **source-available**: it is published publicly for viewing purposes only and is **not** open source. All rights are reserved by the owner. **No license is granted** — you may read and view the code via GitHub's public access, but you have **no right to copy, modify, redistribute, sublicense, or use it commercially** (or for any other purpose) without explicit written permission from the owner. No license file is included by design; absence of a license means default copyright protection applies.

## Structure

```
agent-infra/
├── extensions/    → pi extensions (symlinked by product repos)
├── skills/        → agent skills (symlinked by product repos)
├── scripts/       → check scripts (symlinked by product repos)
├── templates/     → AGENTS.base.md, .mcp.base.json, .husky/ (copied per repo)
├── manifest.json  → version + file inventory
└── bin/           → agent-infra CLI
```

## Prerequisites

**`AGENT_INFRA_PATH` must be set** before using any agent-infra tooling. The auto-sync extension, pre-commit hook, and bootstrap CLI all depend on it.

Add this to your shell profile (`~/.zshrc`, `~/.bashrc`, etc.):

```bash
export AGENT_INFRA_PATH=/path/to/agent-infra
```

Verify it's set:
```bash
echo $AGENT_INFRA_PATH
```

## Bootstrap a repo

```bash
# 1. Link the CLI (from the agent-infra directory)
cd $AGENT_INFRA_PATH && npm link

# 2. Ensure AGENT_INFRA_PATH is set (see Prerequisites above)
export AGENT_INFRA_PATH=/path/to/agent-infra

# 3. Run init from the target repo
cd <target-repo>
npx agent-infra init
```

`init` symlinks extensions/skills/scripts from agent-infra, copies templates, and writes `.agent-infra-version`.

## Syncing

Two directions, two tools — don't mix them up.

**Pull** — update this machine's copy of agent-infra and refresh the pi config:

```bash
cd $AGENT_INFRA_PATH && ./sync.sh
```

**Propagate** — push agent-infra changes into product repos (refreshes symlinks, copies missing templates, refreshes a materialized `AGENTS.md` base head via `scripts/materialize-agents.sh --merge` with the repo tail preserved, bumps the version pin):

```bash
./sync-all            # every repo linked to agent-infra
./sync tortoise       # a single repo
./sync --list         # list linked repos without changing anything
```

A repo counts as **linked** when it contains a `.agent-infra-version` file (written by `agent-infra init` / `agent-infra update`). Linked repos are discovered under `$AGENT_INFRA_REPOS_ROOT` (default `~/Documents/GitHub`); point that env var elsewhere to include repos outside the default location.

Per-repo equivalent (what `sync` runs under the hood):

```bash
cd <target-repo> && node "$AGENT_INFRA_PATH/bin/agent-infra.js" update
```

Each repo's pre-commit hook (copied from `templates/.husky/`) **blocks** commits when `.agent-infra-version` is behind — run `agent-infra update` or `./sync <repo>` to fix.

### AGENTS.md propagation

`templates/AGENTS.base.md` is the single master for universal rules. A consumer repo's `AGENTS.md`
keeps its repo-specific content below the `<!-- AGENTS-BASE-END -->` marker; `agent-infra update`
(and therefore `./sync` / `./sync --all`) refreshes the base-owned head through
`scripts/materialize-agents.sh --merge`, keeping that tail. A repo bootstrapped by `agent-infra init`
(or `update` creating a missing `AGENTS.md`) is written in this materialized form.

Marker-less legacy files are left untouched — first-time migration is a one-time curated step:
extract the repo-specific content into `<tail-file>`, move the existing marker-less `AGENTS.md`
aside (the materializer's clobber guard refuses to overwrite a substantial file), then run
`scripts/materialize-agents.sh --new <repo> <tail-file>` so repo content is deduped against rules that
moved into the base.

A linked consumer on the unified harness path is refreshed with one command (`./sync <repo>`); its
controller/auto-rail/Mergify activation is separate from file propagation and stays tracked in the
harness rollout issues (see #1759, and #4284 for DMeer).

## Managed Tortoise Skills (`#4672`)

`scripts/sync-tortoise-skills.mjs` manages atomic, edit-preserving delivery of the official Tortoise skills
(pinned in `scripts/tortoise-skills.json`) using `scripts/sync-tortoise-skills-fs.py` for OS locking, `fsync`,
exclusive creation (`RENAME_EXCL`/`RENAME_NOREPLACE`), and atomic exchange (`RENAME_SWAP`/`RENAME_EXCHANGE`):

```bash
node scripts/sync-tortoise-skills.mjs --check                         # read-only pin & rendered-output check
node scripts/sync-tortoise-skills.mjs --sync <40-hex-commit>          # explicit import from reviewed upstream SHA
node scripts/sync-tortoise-skills.mjs --rollback-source               # offline rollback of last local --sync
node scripts/sync-tortoise-skills.mjs --bootstrap ~/.pi/agent/skills  # atomic profile install/update (used by setup.sh & cell-install.sh)
node scripts/sync-tortoise-skills.mjs --rollback ~/.pi/agent/skills   # offline rollback + suppresses rolled-back revision
node scripts/sync-tortoise-skills.mjs --status ~/.pi/agent/skills     # read-only status + fresh Pi loader selection check
```

Managed upstream skills tracked in `scripts/tortoise-skills.json`:
- `tortoise-decide`, `how-to-use-tortoise` and `optimization-loop` are managed from upstream (`daniel-ospina/tortoise-skills-and-integrations`). The optimization guidelines are optional and can be used in any order.
- `tortoise-file-finding/SKILL.md` is retired via `retired[]` (`#4981` — unmodified live copies are removed cleanly; locally edited copies refuse removal).

Displaced files and trees are retained outside skill discovery under `<agentDir>/state/tortoise-skills-managed/destinations/<hash>/displaced/`
so late writes through already-open handles remain recoverable. Linked consumers (same-checkout Pi symlink farms and
T3 Code Antigravity config symlinks under `~/.t3/userdata/providers/antigravity/*/config/skills/`) are guarded by
`--preflight-sync` before `sync.sh` pulls incoming `skills/` changes.
