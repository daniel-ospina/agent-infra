# Issue #4699 — orchestrator MCP `lane_list` hang: bounded remote reads + isolated tool dispatch

**Issue:** agent-infra#4699 (P1-severe)
**Components:** `scripts/orchestrator-harness/lane_registry.py`, `tools/fleet/liveness.py`, `mcp-servers/orchestrator/server.py`
**Research:** owner classification `P1-severe` and authorization to proceed without hosted Tortoise graph writes recorded on 2026-12-15. External reference: git-ls-remote / git-cat-file plumbing semantics (<https://git-scm.com/docs/git-ls-remote>). No recorded decision contradicts bounding remote fetches or isolating slow MCP calls.

## Problem statement

Measured in #4699: `orchestrator` MCP `lane_list` timed out after 3 minutes and a concurrent `pr_queue`
on the same single-threaded stdio server also timed out; `lane_registry.py list --json` blocked inside
`_read_remote_from`. Origin actually carries 22,837 `refs/lanes/*` refs (measured 2026-12-16:
`git ls-remote origin 'refs/lanes/*'` 0.9 s). The current read then does three unbounded/expensive
things on every call:

1. creates a fresh `tempfile.mkdtemp` bare repo and re-fetches **all** lane refs (107 MB / ~7.2 s
   measured against origin) into it;
2. reads each of the ~22k payload blobs with a **separate** `git cat-file -p` subprocess
   (~22k process spawns = minutes), which is what makes `list --json` exceed the 3-minute MCP deadline;
3. applies `timeout` per git invocation rather than as an overall deadline (and `_read_remote` resolves
   the URL under its own separate full timeout before `_read_remote_from` starts another full timeout).

Separately, `lane_list(liveness=true)` enters `Liveness.evidence`, which calls
`tools/fleet/liveness.py::probe_argv` (a `bash scripts/lib/pid-identity.sh probe-argv <pid>` subprocess
with a 60 s timeout) sequentially for **every** registry row — including terminal `DONE`/`FAILED` and
archived `EXPIRED` rows — inside `server.py`'s single-threaded `serve()` loop. A slow/hung probe
therefore wedges the persistent stdio server for every subsequent MCP call.

## Design

### A. `lane_registry.py`: persistent read cache + one batched payload read + one overall deadline

- Add `lane_registry_cache_git(url)`: `LANE_REGISTRY_CACHE` is the cache **root** override (default
  `<state_root>/lane-registry-cache`), and the per-remote path is always
  `<root>/<sha256(url)[:16]>.git` (so alternating remotes never thrash one cache under either the
  default or an override). It is a persistent **read-only cache** bare repo separate from
  `work_git()` (the write/assembly store), never the authority: `ls-remote` remains the authority on
  which refs exist and their current tips. Ref pruning on every fetch (`--prune`) bounds the cached
  ref set; after a successful payload batch, while still holding the per-path lock and only when
  fetch moved/pruned refs and enough remaining budget exists (`>= 2 s`), run best-effort `git -C
  <cache> gc --prune=now --quiet` with timeout `min(remaining, GC_TIMEOUT_S)` where
  `GC_TIMEOUT_S = 5.0` (failure ignored; it never runs before the payload batch or outside the
  lock) to reclaim unreachable objects.
- **One overall deadline** is computed at `_read_remote` entry (`time.monotonic() + timeout`) and the
  remaining budget is passed into **both** `_remote_url(remote, remaining)` and
  `_read_remote_from(url, remaining)`; inside `_read_remote_from` every git step receives the remaining
  budget. `_read_remote_from` called directly also computes its own deadline from its `timeout`. If
  the deadline expires, the return is the existing `UNMEASURED` shape
  (`(False, "<source>: timed out after …", {}, False)`); timeout is never `corrupt=True`.
  **Every subprocess/FS step computes `remaining = deadline - monotonic()` immediately before
  acting and, when `remaining <= 0`, returns that shape without spawning** — this applies to
  `_remote_url`, `ls-remote`, lock acquisition/wait, `fetch`, `for-each-ref`, `cat-file --batch`,
  `cat-file --batch-check`, and optional `gc`; the remaining budget is re-checked immediately after
  acquiring the cache lock and again before `gc`.
- Read algorithm:
  1. `git ls-remote <url> 'refs/lanes/*'` once (remaining budget); parse the authoritative
     `ref -> tip_sha` map. Empty -> the existing "0 ref(s)" answer.
  2. **Serialize first, then validate before creating anything, then lock.** Acquire the
     module-level per-path `threading.Lock` first (it creates nothing; wait is deadline-bounded).
     Resolve the cache root (`LANE_REGISTRY_CACHE` or `<state_root>/lane-registry-cache`) and target
     path using `os.path.realpath`/normalised paths, and **reject before creating any directory or
     lock file** (fall back to a per-call temp bare repo, creating nothing at the rejected path) if:
     the root or target is a working tree or any ancestor contains a `.git` entry — checked with
     `os.path.lexists` for **file or directory** (linked worktrees have a `.git` file, not a dir);
     the root resolves to or
     is inside `work_git()`, `registry_repo()`, or `local_dir()` (the `registry_repo()` comparison is
     wrapped in `try/except (GitError, OSError)` — an unresolvable registry repo, e.g. a flat copy
     with a deleted cwd, imposes no containment constraint); an explicit `LANE_REGISTRY_CACHE` root
     equals `state_root()`; or an existing target is **non-empty without the ownership marker**.
     **Cache ownership is proven by a marker, mirroring `_ensure_work_git`:** a cache directory is
     ours only if it contains a `lane-registry-cache` marker file written immediately after
     `git init -q --bare`. The under-lock state machine is exhaustive: target **absent** →
     `os.mkdir`/`git init -q --bare`/write marker; **marker-owned valid** → use it;
     **marker-owned invalid** (bad bare repo, leftover git locks) → wipe/re-init/mark; **exists
     empty without marker** (crash residue between `os.mkdir` and marker write) → init/mark (nothing
     to lose); **exists non-empty without marker** → reject/fall back without touching (re-checked
     under the lock before any write). Once the pre-lock root/target validation passes (target
     absent, empty, or marker-owned), create the validated root directory if absent and acquire the
     cross-process lock
     (`os.open(<cache>.lock, O_RDWR|O_CREAT, 0o600)` fresh fd per acquisition +
     `fcntl.flock(fd, LOCK_EX|LOCK_NB)` retry/short-sleep until the deadline; guarded `fcntl`
     import, POSIX mac/linux; if unavailable rely on the process-local lock and document the
     cross-process residual) **before** creating/initialising an absent target or writing the
     marker. Re-check ownership under the lock: an absent target is created atomically (`os.mkdir`,
     on `EEXIST` wait/re-check for the marker until the deadline), initialised with
     `git init -q --bare`, and marked; an existing marker-owned invalid bare repo may be wiped and
     re-initialised; leftover git lock files from a killed fetch (`shallow.lock`,
     `packed-refs.lock`, `refs/**/*.lock`) may be cleared only inside a marker-owned cache dir.
     The fd is closed in `finally`, and the lock is held across the entire compare → (optional)
     fetch → `for-each-ref` → payload-batch → (optional) gc section. If the lock cannot be acquired
     before the deadline, return `UNMEASURED` (not an empty/corrupt registry). If the cache path
     cannot be created/used (unwritable state root), fall back to a per-call temp bare repo (still
     batched and deadline-bounded, cleaned in `finally`, with a named detail).
  3. Resolve the **cached** ref map once with `git for-each-ref --format=%(objectname)
     %(refname) refs/lane-read`, **normalise both maps to `lane_id -> tip_sha`** (strip `refs/lanes/`
     from `ls-remote` refs and `refs/lane-read/` from cached refs — the two namespaces differ), and
     compare the full normalised maps for inequality. If **any** `ls-remote` lane is absent from the
     cache or its cached tip differs (including an advance or a force-push/rollback to an older
     cached SHA), or **any cached lane is absent from `ls-remote`** (deleted ref), run **one** `git
     fetch -q --no-tags --depth=1 --prune <url> +refs/lanes/*:refs/lane-read/*` into the cache with
     the remaining budget, then refresh and re-normalise the `for-each-ref` map. Use that normalised
     `lane_id -> tip_sha` map for `_sha` and payload iteration. On a warm unchanged cache no fetch
     runs at all. Checking tip equality (not merely object presence) is what makes a rollback to a
     still-present older object visible, and the cached-lane-absent arm is what makes `--prune`
     actually remove deleted refs from the cache.
  4. Build `_sha` from the actual fetched tip in the refreshed `for-each-ref` map (handles a ref
     advance between `ls-remote` and `fetch` the same way the single-ref path does). Iterate over the
     `ls-remote` refs in order; a ref that disappeared between `ls-remote` and `fetch` (absent from the
     fetched ref map) is skipped — the remote no longer has it. Removed remote refs do not appear
     because iteration is over current `ls-remote` output.
  5. Read every payload with **one** `git cat-file --batch` process using a **bytes-mode** runner
     (`subprocess.run(..., input=<bytes>, stdout=PIPE, stderr=PIPE, text=False)`; not `_run_piped`'s
     text mode, which would apply UTF-8 decoding/universal-newline translation and corrupt byte-size
     slicing). Feed `<sha>:lane.json\n` requests on stdin; parse each `<oid> <type> <size>\n` header,
     slice exactly `size` **bytes**, skip the trailing newline, then decode each body as UTF-8 and
     JSON-parse. Validate each body with the same `_record_problem`, JSON, and ref-name/payload
     `lane_id` equality rules as today; a bad/missing **remote payload** returns `corrupt=True` and
     fails the whole read. Track `fetched_this_call` from step 3. A batch `missing` line is ambiguous
     (missing commit object vs present commit without `lane.json`):
     - When `fetched_this_call` is **false** (warm-cache read; the cache could have lost objects),
       rebuild/refetch the marker-owned cache once under the held lock (with remaining deadline) and
       retry the batch; then verify commit existence via one `cat-file --batch-check` on `<sha>`
       alone.
     - When `fetched_this_call` is **true** (this call already fetched the current map), do **not**
       run a second full fetch: go directly to the commit-existence check.
     Classification after the check: commit absent → `UNMEASURED` (never remote corrupt); commit
     present but `<sha>:lane.json` missing/unreadable → `corrupt=True` (the remote commit lacks a
     valid payload) — so a corrupt remote record cannot be turned into a timeout/UNMEASURED or
     masked by local fallback. A multibyte UTF-8/CRLF payload is handled by the byte slice.
- `_read_single_remote` stays O(1). `read_registry`/`collect`/`list_payload` contracts, `source`
  classification, local fallback, and corrupt-never-masked rules are unchanged.
- Keep default timeout `DEFAULT_TIMEOUT_S = 20.0` (CLI) and the existing 20 s timeout passed by the MCP
  `Registry` calls. With the persistent cache the cold high-ref-count read is bounded by the overall
  deadline and expected well under 15 s; subsequent reads do `ls-remote` + `for-each-ref` + one batch
  payload read.

### B. `tools/fleet/liveness.py`: bounded, non-dead probe timeout

- Add `default_probe_timeout()` (3.0 s default, `PI_PID_IDENTITY_TIMEOUT_S` override if a positive
  finite number, resolved at call time) and make `_run_lib` use it; `probe_pid`, `probe_argv`,
  `argv_candidates` accept an optional `timeout` passed through.
- Add an optional monotonic `deadline` to `gather()` (default `None` = existing behaviour) so the MCP
  `recursive()` child path can share the parent tool-call budget: `argv_candidates` and each
  `probe_pid`/`probe_argv` call get `min(default_timeout, remaining)`; when the deadline is already
  exhausted no subprocess is spawned and `ps_ok=False` / empty candidates make `evaluate` abstain
  (`unknown`), never `dead`.
- On `subprocess.TimeoutExpired` (already a `SubprocessError`) the existing handler returns
  `ProbeResult(2, "unknown", "probe-launch-failed:TimeoutExpired")` — which
  `observed_from_probe` maps to `unreadable`, an abstention, **never** `absent`/`dead`. No change to
  `evaluate` or the five-state verdict vocabulary.

### C. `mcp-servers/orchestrator/server.py`: skip archived probes, bound liveness budget, isolate MCP tools

- Liveness axis in `Liveness`:
  - Shared tool-call work deadline: `LIVENESS_BUDGET_S = 8.0` is the **work** deadline for one
    `lane.list`/`lane.show` liveness attach. `Registry._attach`/`show` compute one monotonic
    `deadline = now + LIVENESS_BUDGET_S` before calling `fleet_rows`, pass
    `timeout=min(FLEET_ROWS_DEFAULT_S, remaining)` into `fleet_rows` (its default lowered from
    200 s to 8 s) and skip it only when `remaining <= 0`; if `lane-status.py` itself times out,
    `run()`'s kill/drain teardown can add up to `RUN_TEARDOWN_ALLOWANCE_S`, so the documented
    worst-case wall for a stalled `fleet_rows` is `LIVENESS_BUDGET_S +
    RUN_TEARDOWN_ALLOWANCE_S`. After `fleet_rows` returns, remaining budget is re-checked before
    every probe/child and passed as the same deadline into every row's `read()` and `recursive()`.
  - Expose `default_probe_timeout()` in `liveness.py` (env `PI_PID_IDENTITY_TIMEOUT_S` else 3.0);
    server `Liveness` caps each probe by `min(lv.default_probe_timeout(), remaining)` — there is no
    separate hard-coded MCP probe timeout, so the env override applies on the MCP path too.
  - `read()` / `evidence()` / `recursive()` accept an optional monotonic `deadline`.
  - **Terminal/archived records skip the process probe entirely**: when `row["state"]` is `DONE`,
    `FAILED`, or `EXPIRED`, no `probe-argv` subprocess is spawned. `evidence()` still computes
    `step4`/`step2`/`step3` as today to preserve the `evidence_source` dict shape; only the process
    branch differs: for a pid-present row `sources["process"] = {"pid": int(pid), "observed":
    "skipped", "probe_rc": None, "source": "not probed", "fence":
    "terminal-or-archived:<state> — process probe skipped"}`; for a pid-less terminal row keep the
    existing string shape `"UNMEASURED(registry record names no pid; terminal-or-archived:<state> —
    probe skipped)"`. `evidence()` returns `(None, sources)` for terminal/archived rows so `read()`
    leaves `verdict` null, and `surface()` still returns the existing `finished` / `no-verdict`
    mapping from the registry state.
  - `recursive(row, lane_rows, note, deadline)` checks the parent's terminal/archived state **at the
    very top, before the `lane_rows is None` check**, so `tree:true` on a terminal/archived parent
    never spawns child probes even when no fleet sample was supplied. Its skip result preserves the
    existing dict keys using the existing verdict vocabulary (`"unknown"`, not a new state name):
    `{"child": <joined child id or None>, "verdict": None, "state": "unknown", "reason":
    "UNMEASURED(child of <lane_id> + terminal-or-archived:<state>: child probe skipped)", "via":
    "skipped(terminal-or-archived:<state>)"}`. Non-terminal rows keep the existing behaviour.
  - For `RUNNING` rows, if the deadline has passed, do not spawn a probe: keep the same process dict
    shape with `observed: "unreadable"`, `probe_rc: 2`, and an `unmeasured` field naming
    `UNMEASURED(liveness probe budget exhausted)`, and set `ps_ok=False` so `evaluate` abstains
    (never `dead`). Otherwise call `probe_argv(pid, timeout=min(lv.default_probe_timeout(),
    remaining))`.
  - `recursive()` calls `liveness.gather(str(kid), deadline=deadline)` so the child probes share the
    same budget and timeout.
  - Pin in `test_S23`: terminal/archived `DONE`/`FAILED`/`EXPIRED` with pid and with pid-None,
    `tree:true` with `lane_rows=None` and with a child, and the `RUNNING` budget-exhausted shape.
- MCP stdio dispatch in `serve()`:
  - Add `_tool_deadline_s()` from `ORCH_MCP_TOOL_DEADLINE_S`. **The default must not shorten any
    declared call site or its teardown.** Name `RUN_TEARDOWN_ALLOWANCE_S = 30.0` (the worst
    kill-wait 10 s + two drain-join 10 s teardown in `run()`) and `BOX_RESOLVE_TIMEOUT_S = 45.0`
    (`_resolve_box`), and set `TOOL_DEADLINE_S = 2 * MAX_CHANNEL_TIMEOUT_S + 2 *
    RUN_TEARDOWN_ALLOWANCE_S + BOX_RESOLVE_TIMEOUT_S + RUN_TEARDOWN_ALLOWANCE_S` (1035 s), covering
    the worst sequential `_box_exec` git path: `_resolve_box` (45 s + teardown) → `_repo_config_fault`
    (up to `MAX_TIMEOUT_S + CHANNEL_MARGIN_S` + teardown) → real exec (up to `MAX_TIMEOUT_S +
    CHANNEL_MARGIN_S` + teardown), and sequential sites such as
    `lane.artifact`/`lane.show(content,liveness)`. A positive finite env override is honoured (so
    tests can set a short deadline), with a documented upper cap of `TOOL_DEADLINE_S * 2`. Add a
    guard test (alongside `test_T_the_clamp_never_rewrites_a_declared_call_site`) that resolves the
    computed `timeout=timeout_s + CHANNEL_MARGIN_S` site at `MAX_TIMEOUT_S`, models `_box_exec`'s two
    sequential channel calls + `_resolve_box` + their teardowns, and asserts the default tool
    deadline covers it; record the unbounded per-item loops as explicit residuals:
    `pr.queue(closing:true)` / `pr.closure_audit`'s per-closing-issue `gh` loop (`_closure_audit`:
    up to 400 s `pr_state` + 60 s per closing issue), `fleet.census`'s per-repo
    `beta_progress`/`capacity`/`box_status` loop (180 + 120 + 120 s per repo), and `claim.check`'s
    saved-work loop (`_saved_for_issue` over `matches[:_SAVED_MAX_MATCHES]` with 60 s + 30 s + 30 s
    per match plus 120 s `claim_lanes`/60 s ls-remote/30 s get-url/30 s init, up to ~2,460 s) where
    the outer deadline is a safety net, not a declared-site bound; all individually declared call
    sites remain covered. **Do not add raw numeric
    `timeout=<literal>` text to new server code or comments** —
    the existing clamp guard regex scans the whole source including comments; use named constants
    (e.g. `TOOL_DEADLINE_S`, `RUN_TEARDOWN_ALLOWANCE_S`) instead.
  - Keep protocol/fast-path methods (`initialize`, `ping`, `tools/list`, notifications, parse errors,
    unknown methods, unknown tool names) handled inline on the reader loop so existing ordering and
    error behaviour are unchanged. **Check `id is None` before method routing**: an id-less request
    (including an id-less `tools/call` with a mutating tool name) goes inline to `handle()`, which
    returns `None` before dispatching anything — it never enters a worker and produces no side
    effect and no response. Missing/`None` `params` normalizes to `{}` exactly as `handle()` does
    today (so `test_S2`/`test_S8` unknown-method-without-params still answer `-32601`); an
    **explicit non-dict `params`** (list/string/int) is rejected by the router with exactly one
    `-32603` internal-error response emitted through the emitter **before** method dispatch or
    worker routing (on known tool, unknown tool, and unknown method alike); **every inline
    `handle()` call is also wrapped in the same `try/except` that emits the existing `-32603`
    response through the emitter**, so malformed input can never kill the session or produce zero
    responses.
  - Run every **known** `tools/call` request with a non-null `id` in its own daemon worker thread. A
    thread-safe emitter (lock around `stdout.write` + `flush`) writes JSON-RPC responses by `id` as
    they complete; **all stdout writes — inline parse errors/ping/initialize/tools/list as well as
    worker/timer responses — go through this one emitter** so lines can never interleave. A slow
    tool call no longer blocks the stdin loop or later tool calls. Read-only tools run concurrently.
    Mutating tools (names whose `TOOLS` annotation has `readOnlyHint == False`) are serialized by a
    server write lock (`server.write_lock`) acquired in the worker before calling `handle`, so the
    previous sequential guarantee for mutations is preserved without blocking reads. The
    `write_lock` acquisition is **deadline-bounded** (`lock.acquire(timeout=remaining)` in a small
    remaining-budget loop; if the deadline expires the worker exits without executing), so timed-out
    queued mutations do not leak permanently blocked threads.
  - **Cancellation is atomic with starting execution:** each call state has one lock and
    `responded`/`started` flags. A worker claims execution by checking `responded` and setting
    `started=True` under that lock immediately before releasing it to call `handle` (for mutating
    workers this check/set happens **after** acquiring `write_lock`). The timer claims the response
    under the same lock; it only prevents execution when `started` is false, and if `started` is
    true it emits the timeout while the already-executing call finishes in the background (its late
    result is discarded). Thus a timer firing between a check and `handle` can never let an
    unflagged side effect start afterwards.
  - Each async call gets a `threading.Timer(deadline)`; whichever of the worker response or the timer
    fires first claims the call under the per-call lock and emits **exactly one** response. The
    timer's response is the normal tool-result envelope with `isError: true` and
    `{"error": "UNMEASURED(tool <name> timed out after <N>s; the request was isolated and any later
    result is discarded)"}`; the worker's late result is discarded, and a call that has not started
    execution is skipped entirely (atomic started check described above). The timer is cancelled on
    normal completion. Timeout diagnostics go to stderr, never stdout.
  - Every worker wraps `handle()` in the same `try/except` the synchronous loop used, converting any
    exception (including a malformed `params` such as a non-dict) into the existing `-32603`
    internal-error JSON-RPC response, claimed and emitted exactly once through the emitter unless the
    timer already claimed the response.
  - Notifications still emit nothing, including id-less `tools/call` requests and while workers are
    in flight. On stdin EOF, `serve()` waits for in-flight calls to settle up to their own deadlines;
    workers/timers are daemon threads so a truly hung worker cannot keep the process alive past its
    deadline.

## Files changed

- `scripts/orchestrator-harness/lane_registry.py` — persistent read cache, overall-deadline
  deadline-bounded batched remote read.
- `tools/fleet/liveness.py` — `default_probe_timeout()` (env override), probe timeout
  parameter, optional gather deadline, timeout stays an abstention. **Preserve the exact source
  blocks targeted by `tools/fleet/liveness.test.py`'s mutation anchors (T3 `collect_candidates`,
  T23 `gather`)**; add deadline plumbing without editing those anchor lines, or if an anchor must
  change update the paired mutation and header counts.
- `tools/fleet/liveness.test.py` — only if an anchor or header-count changes (no new tests planned;
  preserve the 64-test / 137-mutation header gate).
- `mcp-servers/orchestrator/server.py` — terminal/archived probe skip, shared liveness budget,
  async tool dispatch with per-tool deadline, cancellation-before-execute, mutation serialization.
- `scripts/test_lane_registry.py` — high-ref-count cache/batch test, ref advance/rollback/delete
  invalidation, multibyte/CRLF payload, timeout/UNMEASURED test, cache fallback tests.
- `mcp-servers/orchestrator/test_server.py` — terminal probe skip, slow-probe timeout/budget, tree
  budget, non-blocking MCP dispatch, per-tool deadline, mutation serialization/cancellation,
  concurrent reads, notification/EOF/exactly-one-response tests, tool-deadline coverage guard.
- `docs/ops/lane-registry.md` — document the persistent per-remote read cache path/env
  (`LANE_REGISTRY_CACHE`), its fallback/lock/cache-rebuild behavior and gc bound, and the timeout
  knobs (`LANE_REGISTRY` timeout/deadline, `PI_PID_IDENTITY_TIMEOUT_S`, `ORCH_MCP_TOOL_DEADLINE_S`,
  liveness budget).
- `docs/ops/fleet-liveness.md` — document `default_probe_timeout()`, the bounded 3.0 s default /
  `PI_PID_IDENTITY_TIMEOUT_S` override, `gather(deadline)` abstention behavior, and that
  terminal/archived registry rows skip process probes in the MCP surface.
- Shell tests/fixtures that unset or set the lane-registry env: `scripts/orchestrator-harness/
  lane-outcome.test.sh` (`env -u` list), `spawn-gate.test.sh` (fixture registry block incl. direct
  `lane_registry.py list` calls at `:6589`/`:6628`), `cloud-cell-doctor.test.sh` (`:1476-1494`),
  and hermetic `box`/`env` pytest fixtures — export a fixture-local `LANE_REGISTRY_CACHE` root for
  the whole registry fixture block (or add `-u LANE_REGISTRY_CACHE`/explicit assignment to every
  direct invocation) so an ambient cache can never leak across fixtures or hit the production state
  root.
- `docs/plans/2026-12-15-issue-4699-mcp-lane-list-hang.md` — this plan.

No scope expansion: no new MCP tool names/surface changes, no pruning of origin refs, no verdict/state
vocabulary changes, no changes to unrelated wrapped modules.

## Integration Surface Map

| # | Surface | Type | Data Flow | Test Layer | Contract | Key Failure Modes |
|---|---|---|---|---|---|---|
| 1 | `_read_remote_from` / `read_registry` | State | In | unit + synthetic high-ref-count test in `scripts/test_lane_registry.py` | one `ls-remote`; normalised `lane_id -> tip_sha` cached map compared directly to `ls-remote`; warm unchanged cache does no fetch; cold/update/rollback/delete does one bulk fetch (`--prune`); one bytes-mode `cat-file --batch` payload read; all current refs returned, deleted refs omitted, corrupt remote payload fails whole read while cache-local missing object rebuilds/retries once; marker-owned cache path validated before any lock/dir creation; one overall deadline across URL resolution + git -> UNMEASURED/timeout (not corrupt); optional capped gc only after batch under lock; multibyte/CRLF payloads slice correctly; thread lock + per-acquisition `flock` serialize | per-ref subprocess storm; fresh full fetch each call; silent omission of refs; stale cache hiding update/rollback/deletion; namespace mismatch causing permanent fetch; wiping an arbitrary working tree; text-mode byte slicing corruption; cache fault misread as remote corrupt; timeout misread as corrupt/empty; double timeout from separate URL resolution |
| 2 | `tools/fleet/liveness.py::_run_lib` / `probe_argv` / `probe_pid` / `gather` | Auth/Process | In | pytest in `test_server.py` with stub lib sleeping | timeout -> rc 2 `unknown` (`probe-launch-failed:TimeoutExpired`), never `absent`/`dead`; default timeout bounded; optional `gather(deadline)` skips probes when budget exhausted and abstains | 60 s hang per probe; timeout turned into dead witness; child gather bypassing budget |
| 3 | `server.Liveness.read/evidence/recursive` | State | Out | pytest in `test_server.py` | terminal/archived (`DONE`/`FAILED`/`EXPIRED`) rows spawn zero probes (including `tree:true` even with `lane_rows=None`), leave `verdict` null, keep existing surface state and pid-present/pid-None `evidence_source` shapes, recursive skip uses `state: "unknown"`; `RUNNING` probes capped by `default_probe_timeout()` (honors `PI_PID_IDENTITY_TIMEOUT_S`) and shared `LIVENESS_BUDGET_S` deadline that includes `fleet_rows` minus teardown allowance and child `gather(deadline)`; exhausted budget -> `ps_ok=False`/abstain, never dead | probing 22k terminal records; `tree:true` spawning child probes; `fleet_rows` teardown overrun; env override bypassed; false dead from skipped probe; payload shape/vocab drift |
| 4 | `server.serve()` MCP JSON-RPC loop | Concurrent | Both | pytest in `test_server.py` driving real `serve()` with queue-based stdin/stdout in a thread | slow tool response does not delay later fast tool calls or inline `ping`/`tools/list`; known tool call isolated in worker; timeout returns exactly one `isError` `UNMEASURED(... timed out ...)`; cancelled queued mutation never executes (atomic started flag, deadline-bounded `write_lock` wait); id-less `tools/call` runs nothing; malformed `params`/worker exception yields one `-32603` via emitter; notifications unanswered while workers run; EOF waits for in-flight calls to settle; mutations serialized (no overlap), reads concurrent; all writes via one emitter; normal completion emits exactly one response | slow tool starves stdin loop; duplicate/zero response for one id; timeout loses reply; queued mutation executes after timeout error; malformed params kills session; ordering break for protocol errors/notifications |
| 5 | Existing `lane.list`/`lane.show`/CLI payloads + tool-deadline clamp | State | Out | existing `test_lane_registry.py` + `test_server.py` + `liveness.test.py` | identical payload shape/fields; `liveness=true` still returns same vocab/source; CLI vs MCP still identical (`test_S11`); default tool deadline >= `_box_exec`'s two sequential channel calls + `_resolve_box` + teardown allowances (unbounded per-item loops in `_closure_audit`/`fleet.census` documented as residuals) | schema drift; false `UNMEASURED` on normal path; default outer deadline shortening legitimate `pr.queue`/`box.exec`/remote-dispatch calls |

## Implementation steps (TDD)

1. Write failing tests first:
   - `scripts/test_lane_registry.py`:
     - `test_T37_high_ref_count_read_is_cached_batched_and_under_15s`: build a synthetic bare origin
       with ~2,000 valid `refs/lanes/<id>` commits via `git fast-import` (unique id per ref, valid
       DONE records, including at least one multibyte UTF-8 + CRLF payload). Instrument **both**
       `mod._git` and the batch runner / `subprocess.run`/`Popen` call path: call
       `mod.read_registry(origin, 20.0, allow_local_fallback=False)`; assert ok, all 2,000 records
       present (including UTF-8/CRLF body), elapsed < 15 s, exactly one fetch and one
       `cat-file --batch` invocation independent of wall-clock. Repeat read: assert zero fetches,
       still all records, elapsed < 15 s. Then (a) advance one ref, (b) force-push it **back** to its
       previous cached SHA, (c) delete one ref; each next read reflects the new state (the rollback
       must not read the stale cached tip from step 3's old behavior).
     - `test_T37b_remote_read_deadline_returns_unmeasured_without_hanging`: monkeypatch `mod._git`
       to sleep/fail so both named-remote resolution and remote read consume the one deadline; assert
       `read_registry` returns not-ok with a timed-out/unmeasured detail within a small bound, never
       raising/blocking, and never `corrupt`.
     - `test_T37c_cache_fallbacks`: unwritable cache root falls back to a temp bare repo (cleaned in
       `finally`, still reads correctly); a cache path that is a working tree with `.git/` **dir or
       a linked worktree `.git` file**, or non-empty without the ownership marker, is left
       byte-identical and falls back cleanly (no directory or lock/cache file created at the rejected
       path/root); explicitly assert rejection with `LANE_REGISTRY_CACHE` set to a working repo,
       a linked worktree, `work_git()`, `local_dir()`, or `state_root()`; assert an empty
       markerless cache dir (crash residue) is initialised, assert an unresolvable `registry_repo()`
       (flat copy + deleted cwd) does not break an explicit-remote read; a marker-owned
       invalid/corrupt cache repo or leftover git lock file is rebuilt/recovered and the read
       succeeds (cache fault never becomes remote `corrupt=True`); a warm-cache missing object is
       rebuilt/refetched once and succeeds; when the current call already fetched, a missing commit
       after check is `UNMEASURED` while a present commit missing `lane.json` is `corrupt=True` with
       **no second fetch** (fetch count stays 1, even under a tight deadline); a slow/failing `gc`
       (capped at `GC_TIMEOUT_S`) does not fail a valid read. Alternating two remotes under a
       `LANE_REGISTRY_CACHE` root uses distinct per-URL cache dirs.
     - `test_T37d_concurrent_reads_share_cache_without_corruption`: two threads read the registry
       concurrently while the fetch path is slow/instrumented; both return complete correct records
       and at most one fetch runs at a time. Add a **cross-process** lock test (subprocess holds the
       per-path `flock` across a slow fetch; a second process waits or returns `UNMEASURED` at its
       deadline), assert the lock spans compare → fetch → `for-each-ref` → payload batch → gc, and
       assert a slow gc is capped (`GC_TIMEOUT_S`) and a concurrent reader is not starved past its
       deadline. Also assert deleted-ref fetch prunes the cached `refs/lane-read` entry.
   - `mcp-servers/orchestrator/test_server.py`:
     - `test_S23_liveness_skips_terminal_records_and_bounds_slow_probes`: load `Liveness`; monkeypatch
       `probe_argv` recorder; read `DONE`/`FAILED`/`EXPIRED` rows with pid and pid-None (including
       `tree=True` with `lane_rows=None` and with a children row) -> zero probe calls, correct
       surface states, and both `evidence_source` process shapes pinned; with a stub `pid-identity.sh`
       that sleeps, assert `probe_argv(timeout=…)` returns rc 2 unknown within bound (not dead);
       assert `PI_PID_IDENTITY_TIMEOUT_S` override is honored by the server path
       (`default_probe_timeout`); assert a stalled `fleet_rows` stub returns within
       `LIVENESS_BUDGET_S + RUN_TEARDOWN_ALLOWANCE_S` + small slack (teardown allowance documented);
       and assert a
       multi-row `RUNNING` read (including `tree=True`) with small deadline/probe timeout returns
       within the budget without any row becoming `dead`. Terminal `read()` leaves `verdict` None
       and recursive skip uses `state: "unknown"`.
     - `test_S24_slow_tool_does_not_block_subsequent_mcp_call`: drive real `serve()` on a
       queue-fed stdin/stdout in a thread; patch `Server.call` so one tool sleeps ~1.5 s while
       another returns immediately; assert the fast response **and an inline protocol response
       (`ping`/`tools/list`)** arrive before the slow one finishes. Also assert notification
       silence while workers are in flight, concurrent reads complete, EOF drains in-flight calls,
       and normal completion yields exactly one response per id.
     - `test_S25_tool_deadline_returns_unmeasured_and_isolates_server`: with
       `ORCH_MCP_TOOL_DEADLINE_S` small and a slow tool, assert exactly one response for its id,
       `isError: true`, `UNMEASURED(... timed out ...)`, and that a subsequent fast tool still gets
       a timely response. Add a mutation-serialization test: slow mutating call A holds the write
       lock; a queued mutating call B with a short deadline times out and, when A releases the lock,
       B does **not** execute its side effect (atomic cancellation); an id-less `tools/call` for a
       mutating tool runs no side effect and emits nothing; explicit non-dict `params` requests
       (known tool, unknown tool, and unknown method) each return exactly one `-32603` response
       through the emitter, while missing/`None` params keep existing `-32601` behaviour. Assert two successful mutating calls do not overlap (recorded
       start/end) and a read-only call completes while a mutating call holds `write_lock`. Add a
       test that default `TOOL_DEADLINE_S` covers the resolved `timeout=timeout_s +
       CHANNEL_MARGIN_S` site at `MAX_TIMEOUT_S`, plus `_box_exec`'s two sequential channel calls +
       `_resolve_box` + teardown allowances (next to the existing clamp guard).
2. Run the focused tests and record RED.
3. Implement A (`lane_registry.py`), B (`liveness.py`), C (`server.py`) as designed; update docs and
   fixture env isolation.
4. Run focused tests, then full `scripts/test_lane_registry.py`, `mcp-servers/orchestrator/test_server.py`,
   `tools/fleet/liveness.test.py` (and `--mutations` if time allows).
5. Mutation-check the load-bearing guards: remove batched payload read (per-ref loop returns) -> high-
   ref test red/timeout; remove cache reuse -> second read fetch count test red; cache object-presence
   instead of tip equality -> rollback test red; remove terminal-skip -> probe-call test red; remove
   tool worker/deadline/cancel-before-execute -> non-blocking/deadline/cancellation tests red.
6. `python3 -m py_compile` on changed Python files; commit units and push as they become coherent.
7. Fresh-context code+test review to `NO ISSUES FOUND`; open draft PR referencing `Closes #4699`; run
   `record-review.sh` at exact HEAD. Do NOT merge.

## Review Scope Contract

**Class:** code

**Risk surface** — what this change can break, each with the check that would catch it:
- **R1 Remote read correctness/bounds:** `_read_remote_from` must return every current `refs/lanes/*`
  record, include advances/rollbacks and omit deleted refs (pruning the cached ref too), preserve
  corrupt-remote-record fail-closed behavior and local-fallback/UNMEASURED semantics without treating
  a local cache fault as remote corruption (rebuild/refetch only when the batch was served from a
  warm cache without a current-call fetch) or touching a non-marker-owned/working-tree path
  (including linked worktrees whose `.git` is a file), handle
  byte-sized/multibyte payloads, and finish high-ref-count reads `< 15 s` using one bulk fetch when
  needed and one bytes-mode batched payload read, with one overall deadline spanning URL resolution
  and git (timeout is UNMEASURED, not corrupt/empty; optional gc runs only after the batch under the
  lock and never fails the read). Concurrent reads in one process (thread lock) or across processes
  (per-path `flock`) serialize on the cache lock and do not corrupt the cache. →
  `test_T37_high_ref_count_read_is_cached_batched_and_under_15s`,
  `test_T37b_remote_read_deadline_returns_unmeasured_without_hanging`, `test_T37c_cache_fallbacks`,
  `test_T37d_concurrent_reads_share_cache_without_corruption`, existing `test_lane_registry.py` suite
  (T1–T36, including corrupt-ref and local-fallback tests).
- **R2 Probe timeout safety:** a slow/killed `pid-identity.sh` probe returns an abstention (`rc=2`,
  `unknown`/unreadable), never `absent`/`zombie`/`dead`; default probe timeout is bounded; child
  `gather` shares its caller's deadline and abstains when exhausted. → `test_S23...` stub-sleeping-lib
  assertions + existing `tools/fleet/liveness.test.py` (including its mutation suite).
- **R3 Liveness budget/terminal skip:** `DONE`/`FAILED`/`EXPIRED` registry rows spawn zero process
  probes (including `tree:true`, with `lane_rows=None` and with children) and keep existing
  `finished`/`no-verdict` surface states and pinned `evidence_source` process shapes (pid-present
  dict and pid-None string); running-row probes and `fleet_rows` share one tool-call deadline and
  honor `PI_PID_IDENTITY_TIMEOUT_S` via `default_probe_timeout()`; exhausted budget abstains
  (`no-verdict`/unknown), never reports `dead` or hangs. → `test_S23...` and existing
  `test_I3*`/`test_S5` cases.
- **R4 MCP isolation/deadline:** a slow tool call cannot delay later MCP calls (including inline
  `ping`/`tools/list` protocol responses); each request id gets exactly one response on timeout,
  normal completion, and worker exception/malformed `params` (`-32603`); timeout response is
  `isError` with `UNMEASURED(... timed out ...)`; any worker cancelled before it atomically marks
  `started` never executes its side effect after the error (deadline-bounded write-lock wait so
  queued mutations do not leak blocked threads); an id-less `tools/call` runs nothing and emits
  nothing; notifications emit nothing while workers are in flight; EOF drains in-flight calls to
  their deadline; mutations are serialized (no overlap) while reads proceed during a mutation;
  default tool deadline covers `_box_exec`'s sequential channel/resolve calls + teardown
  allowances (with the multi-item loops `_closure_audit` per closing issue, `fleet.census` per
  repo, and `claim.check` saved-work loop documented as residuals). →
  `test_S24...`, `test_S25...`, the tool-deadline coverage guard, existing `test_S2`, `test_S8`,
  `test_S9`, `test_S10`, `test_S11` suites.
- **R5 Compatibility/regression:** CLI and MCP lane payloads remain identical (`test_S11`), all four
  MCP annotations/surface names unchanged (`test_S3`), no writes to origin refs from a read
  (`test_S10`), existing liveness verdicts/vocabulary unchanged, no new runtime dependencies beyond
  stdlib (a guarded `fcntl` import with documented POSIX fallback). → full
  `scripts/test_lane_registry.py`, `mcp-servers/orchestrator/test_server.py`,
  `tools/fleet/liveness.test.py`, plus shell fixtures that set/unset registry env.
- **Out of scope — must NOT be raised:** pruning historical refs on origin, adding new MCP tools,
  changing liveness verdict vocabulary, adding deadlines to unrelated wrapped module subprocesses
  outside the lane-list/liveness path, style/prose nits with no behavior change.

**Acceptance:** every `R<n>` has its named evidence passing, no open P0–P2 findings on the declared
surface, and the verification commands below are green.

## Verification Plan

- Domain: code; Python stdlib only (no new deps).
- Commands (run in repo/worktree):
  - `python3 -m pytest scripts/test_lane_registry.py -q`
  - `python3 -m pytest mcp-servers/orchestrator/test_server.py -q`
  - `python3 tools/fleet/liveness.test.py`
  - `python3 tools/fleet/liveness.test.py --mutations`
  - `python3 -m py_compile scripts/orchestrator-harness/lane_registry.py tools/fleet/liveness.py mcp-servers/orchestrator/server.py`
  - `bash -n` on touched shell suites plus focused registry-env runs (or their full suites if fast):
    `scripts/orchestrator-harness/lane-outcome.test.sh`, `spawn-gate.test.sh`,
    `cloud-cell-doctor.test.sh`.
- Synthetic fixtures only: hermetic bare origin + temp state root; stub `pid-identity.sh`; patched
  `Server.call` for timing tests; no live origin writes, no real worker spawn, no network dependency
  in tests.
- Commit plan, then each coherent code unit, push after every commit; open draft PR with `Closes
  #4699`; fresh-context independent code+test review to `NO ISSUES FOUND`; `record-review.sh` at exact
  final HEAD; do not merge.
