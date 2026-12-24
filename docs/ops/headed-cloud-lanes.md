---
title: "Headed cloud-cell lanes via T3 Code (#4952)"
type: engineering
domain: operations
doc_status: live
subjects.team: organisation-design-team
created: 2026-12-23
aboutSubjects: organisation-design-team
aboutObjects: agent-infra, issue-4952, t3-code, cloud-cells, owner_question
---

# Headed cloud-cell lanes via T3 Code (#4952)

Cloud-cell lanes on `pi-cell-1..5` can run as headed T3 Code threads hosted directly on the cell —
with **zero peer links** and **zero access from any cloud cell back to Daniel's Mac**.

## Zero-peer-link architecture

1. **Outbound dispatch (Mac → cell):** Mac agents reach cells over `cmux vm exec` via
   `tools/fleet/remote_dispatch.py` (or `orchestrator:lane.dispatch(box=..., surface="auto"|"t3")`)
   and invoke `scripts/orchestrator-harness/cell-dispatch-recv.sh` with `--surface t3`.
2. **Local headed launch on the cell:** `cell-dispatch-recv.sh` verifies repo/branch/base/disk
   without creating a competing shell worktree, then calls
   `scripts/orchestrator-harness/t3-lane-dispatch.sh`, which runs the documented T3 CLI locally
   (`t3 thread start --provider pi --model deepseek/deepseek-flash --worktree <base> --branch <br> --json <project> -`).
3. **Human surfacing (desktop/mobile → cell):** Daniel's T3 Code app connects outward to each
   cell's T3 Connect endpoint. When a cloud lane hits a human gate and `owner_question(action="submit_brief")`
   passes, it posts the brief inside its own thread, auto-pins + marks it unread on the cell's local
   T3 MCP (`#4962`; fails loud in `t3_surface` on error), and waits for reply.

No T3 peer link (`cell → Mac` or `Mac → cell`) is required.

## Launcher CLI (`t3-lane-dispatch.sh`)

```bash
# Check whether this host can launch headed T3 lanes (exit 0 eligible, 78 ineligible)
bash scripts/orchestrator-harness/t3-lane-dispatch.sh --probe --json

# Launch a headed lane (normalizes deepseek / deepseek-flash -> pi / deepseek/deepseek-flash)
# Note: direct t3-lane-dispatch.sh takes `--base origin/main`, whereas
# cell-dispatch-recv.sh stage --surface t3 takes `--base main` (it prepends `refs/remotes/origin/`).
bash scripts/orchestrator-harness/t3-lane-dispatch.sh \
  --name lane-123 --project /home/cmux/tortoise --brief /path/to/brief.md \
  --base origin/main --branch feat/123-example --json

# Optional explicit headless fallback on ineligible cells (delegates to nonblocking-dispatch.sh)
bash scripts/orchestrator-harness/t3-lane-dispatch.sh \
  --name lane-123 --project /home/cmux/tortoise --brief /path/to/brief.md \
  --base origin/main --branch feat/123-example --fallback-headless /path/to/wt

# Inspect / message / list headed lanes
bash scripts/orchestrator-harness/t3-lane-dispatch.sh --status lane-123 --json
bash scripts/orchestrator-harness/t3-lane-dispatch.sh --send lane-123 reply.txt --wait --json
bash scripts/orchestrator-harness/t3-lane-dispatch.sh --list --json
```

Records are written atomically (`0600`) to `$O/bg/<name>.t3.json`, with a dispatch row appended to
`$O/bg/dispatch-log.tsv` (`t3:<threadId>` in the pid column).

## `surface` option across dispatch layers

- `headless` (default): byte-identical legacy wire calls through `nonblocking-dispatch.sh` and `spawn-gate.sh`.
- `t3`: requires `--repo` and `--branch` (forbids `--worktree` / `--reuse-worktree`); fails fast
  pre-stage with `refused: "t3-unavailable"` if the cell probe reports `t3_headed_ready: false`.
- `auto`: selects `t3` iff `t3_headed_ready` is true and `--repo`/`--branch` are given without
  `--worktree`/`--reuse-worktree`; otherwise falls back to `headless` and records `t3_fallback_reason`.

`RECV_PROTOCOL_VERSION` remains `1` — all additions in `probe`, `stage`, `launch`, and `verify`
are strictly additive.

## Tailscale Serve reachability (#4963)

Cells that hit the T3 Connect managed-tunnel cap can publish their loopback T3 server via
`t3 pair --tailscale` (Tailscale Serve HTTPS `https://<cell>.<tailnet>.ts.net` →
`http://127.0.0.1:<port>`), keeping `t3` bound strictly to `127.0.0.1` with zero `0.0.0.0` exposure
and zero peer links. `t3-lane-dispatch.sh --probe` validates `tailscale status --json`
(`BackendState == "Running"` and `Self.Online == true`) and `tailscale serve status --json`
(HTTPS `/` handler proxying to loopback matching the port in `userdata/server-runtime.json`), and
exposes `tailscale_serve_reachable` and `tailscale_serve_url`.

## Live cell status (2026-12-24)

| Cell | T3 service | Reachability | Default headed? |
|---|---|---|---|
| `pi-cell-1` | `t3@0.1.16` active, `pi` enabled | T3 Connect (QUIC) | Yes (`eligible: true`) |
| `pi-cell-5` | `t3@0.1.16` active, `pi` enabled | T3 Connect (QUIC) | Yes (`eligible: true`) |
| `pi-cell-2..4` | `t3@0.1.16` active, `pi` enabled | Tailscale Serve HTTPS (`tail31cb1d.ts.net`) | Yes (`eligible: true`) |
