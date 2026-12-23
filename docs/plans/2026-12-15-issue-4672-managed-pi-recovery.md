# Recover managed Pi skill updates (`daniel-ospina/agent-infra#4672`)

- **Issue:** `daniel-ospina/agent-infra#4672`
- **Owner authorization:** 2026-12-23 Option A (`#4672#issuecomment-8009625136`)
- **Reviewed plan:** 3-round-reviewed plan (`#4672#issuecomment-7727834052`, SHA-256 `8af5859ad7f1cd51e144b5762481862be3e993f3dc4807e382dc8c0a8a210ddd`)
- **Upstream pin:** `daniel-ospina/tortoise-skills-and-integrations@6b947db2ceed76d6cb6a5d94a7df63ebeaad5872` (`#38`, synced downstream in `daniel-ospina/tortoise#17085`)
- **Team:** epistemic-team

## Goal

An interrupted or concurrent refresh leaves Pi, T3 Code (including its Antigravity `tortoise-decide` symlink into `agent-infra/skills/tortoise-decide`), and fleet cells able to load complete instructions. The previous managed set is recoverable offline without discarding local edits or late writes through open handles.

## Integration Surface Map

| ID | Surface and flow | Layer | Observable contract and failure |
|---|---|---|---|
| S1 | Reviewed Git revision → renderer → source documents and pin | Offline Node integration | Complete matched output or recovery to the prior pair. Refuse invalid content, changed permissions, license drift, hold drift, or missing provenance. |
| S2 | Skill tree ↔ private local state and concurrent writers | Node and filesystem integration (macOS/Linux) | Coherent atomic publication (`RENAME_SWAP`/`RENAME_EXCHANGE` or `RENAME_EXCL`/`RENAME_NOREPLACE`), exact rollback, original absence restoration, displaced-object retention, safe refusal on conflict or unsupported storage. |
| S3 | Setup, sync, cell, automatic bring-up, auto-sync, harness-apply-pass → profile and verification | Shell / TS integration | Correct destination, durable `setup-status.json`, pre-pull linked-consumer guard, full shipped-content check, safe retirement, personal extras retained. No silent ownership change. |
| S4 | Pi discovery → selected file | Real loader smoke + isolated comparison | Observe selected canonical path, digest, version, and collisions via `DefaultResourceLoader`. Preserve competitors. Absence of loader stays `unknown`. |

## Wiring

| Caller or consumer | Responsibility |
|---|---|
| `scripts/sync-tortoise-skills-fs.py` | Python stdlib adapter exposing `probe`, `exchange`, `publish-excl`, `capture-to-absent`, `fsync-tree`, `stat-path`, `hold-lock`. |
| `scripts/sync-tortoise-skills.mjs` + `scripts/tortoise-skills.json` | Zero-dep Node updater managing source import (`--sync`, `--rollback-source`, `--check`), profile transactions (`--bootstrap`, `--rollback`, `--verify`), pre-pull guard (`--preflight-sync`), durable status (`--record-status`, `--read-status`), and read-only loader diagnostic (`--status`). |
| `sync.sh` → `pi-bootstrap/setup.sh` → `--bootstrap` | Pre-pull guard for pending source journals and live linked consumers (Pi farm + T3 Antigravity symlinks). Durable `setup-status.json` before pull and setup. Distinct refusal before scripts refresh. |
| `pi-bootstrap/cell-install.sh --install` / `--verify` | Installs via `--bootstrap`; `--verify` retains `shipped_content_matches` and additionally runs read-only `--verify`. |
| `scripts/cloud-cell-bringup.sh` | Calls `cell-install.sh --verify` then `--install` on failure; real offline Node verifies edits, holds, and rollback suppression survive retries. |
| `extensions/auto-sync.ts` & `scripts/harness-apply-pass.sh` | Report actual HEAD movement and surface persistent incomplete setup status (even on HEAD-current sessions/passes) until verified completion clears it. |
| `.github/workflows/enforce-skills.yml` | Runs `node scripts/sync-tortoise-skills.mjs --check` alongside `enforce-protocol-table.sh` on push/nightly. |

## Verification Plan

- `node --check scripts/sync-tortoise-skills.mjs`
- `python3 -m py_compile scripts/sync-tortoise-skills-fs.py`
- `node scripts/sync-tortoise-skills.mjs --check`
- `node --test scripts/sync-tortoise-skills.test.mjs` (S1 + S2, including SIGKILL recovery, concurrent editor race, open-writer retention, insufficient space, disabled exchange, 3-revision add/rename/retire, T3 link preflight/status)
- `PI_REQUIRE_REAL_LOADER=1 node --test pi-bootstrap/tests/test-tortoise-skills-loader.mjs` (S4 real Pi resource loader parity)
- `bash pi-bootstrap/tests/test-setup-no-nesting.sh` (S3 setup + `sync.sh` copied & linked profiles + isolated `pi` stand-in)
- `LC_ALL=en_US.UTF-8 bash pi-bootstrap/tests/test-cell-install.sh` (S3 cell install & verify)
- `bash scripts/cloud-cell-bringup.test.sh` (S3 real offline Node bring-up retry)
- `npx --yes tsx extensions/auto-sync.test.ts` & `bash scripts/harness-apply-timer.test.sh` (consumer status persistence)
- Static guards: `check-skill-lint.mjs`, `check-workflow-lock.mjs`, `check-bash32-parse.sh`, `check-no-sigpipe-grep.sh`, `check-heredoc-backticks.sh`, `check-workflow-actionlint.sh`, `check-workflow-concurrency.sh`, `tests/unit-ownership/run.sh`, `enforce-protocol-table.sh`.
- Isolated mutant verification neutralizing each core refusal (edits, unreceipted, exchange/conflict, displaced retention, holds/permissions, rollback suppression, linked-consumer preflight).

## Review Scope Contract

- **Class:** code
- **Risk surfaces:** R1 (partial/mixed delivery), R2 (lost edits/foreign ownership/concurrent overwrite/late open writer), R3 (lost rollback/pin drift/suppression/linked upgrade), R4 (held content/permission/license drift), R5 (wrong destination/support tree/misleading status), R6 (wrong selection reported current).
- **Acceptance:** R1–R6 each have exact-head evidence and mutant proof, zero unresolved P0–P2 findings, fresh-context review recorded via `record-review.sh`.
