# LANE BRIEF PREAMBLE — prepend this to EVERY dispatched brief

> ⛔ CANONICAL FILE: `templates/LANE-BRIEF-PREAMBLE.md` in `daniel-ospina/agent-infra`, installed to
> `~/.pi/agent/state/LANE-BRIEF-PREAMBLE.md` on EVERY box by `pi-bootstrap/setup.sh` (Mac) and
> `pi-bootstrap/cell-install.sh` (cmux cell), each of which reads the installed copy BACK and `cmp`s it
> against this file (agent-infra#4319). **Edit the REPO copy** — a box-local edit to the installed copy
> is overwritten on the next install (a differing copy is first kept as `LANE-BRIEF-PREAMBLE.md.bak-bootstrap`, loudly). Until #4319 this
> file was hand-copied from box to box and four of five cells never received it at all.
> Owner rules, 2026-10-30. A brief without these sections is a defective order: re-dispatch it, do not
> let the lane improvise the missing part.

- **⛔ TESTS PROVE THE PRODUCT WORKS AT THE COARSEST GRAIN — they do not pin the design.** Owner ruling
  (2026-12-03): *"a test that has failed is not necessarily a good test … 10 overly granular tests are worse
  than 1 bigger test, as the mega-granular tests … might be testing for a specific design (the code should be
  the design) rather than for an output/functionality."* The code IS the design: a test asserts an **output or
  a functionality**, and the implementation under it is free to change. One test per functionality at the
  largest sensible grain; "it caught a bug once" is **not** a reason to keep a test; coverage is counted in
  **behaviours, never assertions**. Keep functionality/invariant/contract coverage. Delete or collapse
  shape-pinning (key order, log wording, mock counts, helper signatures), several facets of one behaviour,
  tests that exist only to satisfy another gate, and fixtures encoding a known defect. ⛔ Never delete coverage
  to make CI green. Measure **per-file wall time** before deleting; never quote stale figures. ⛔ **The
  treadmill:** a test whose only job is to verify another test's plumbing (or a guard that exists to satisfy
  a guard) is the bloat this names — fix the seam, or delete the guard; do not add a third layer to watch the
  second. Source: `agent-infra` PR #4318 (both AGENTS.md and templates/AGENTS.base.md).

## ⛔ 00. ORCHESTRATOR FOCUS — read `~/.pi/agent/state/ORCHESTRATOR-FOCUS.md` first (owner, 2026-11-01)

Three things override the generic rotation below, and every brief must respect them:

1. **SCOPE IS TORTOISE** (`daniel-ospina/tortoise`). agent-infra is background only, and only when a
   tortoise P0/P1 is blocked *by* an agent-infra defect — then name that tortoise issue in the brief.
2. **THE OBJECTIVE IS NOT "MERGE PRs" — it is every open tortoise P0/P1 issue DONE and MERGED.**
   Rank by: P0 issues → P1 issues → PRs closing a P0/P1 → everything else only if it unblocks those.
   A merged PR that closes no P0/P1 is not progress toward the objective.
3. **THE MERGE SYSTEM IS BATCHED, AND REVIEW COMES FIRST.** Review each PR at its own head → fold the
   reviewed heads into one integration branch → open ONE PR → **close the constituents** (that is what
   stops them landing separately) → run the full suite ONCE → attribute → revert the culprit → land once.
   ⛔ Never close a constituent before the batch PR exists. Never ship `BATCH-GREEN` on an untested
   tree — `UNPROVEN-FULL-SUITE(<why>)` is honest. Measured: CI selects by diff, so a batch costs MORE
   test-minutes; what it buys is **one review and one queue slot for N PRs**, and reviews are the
   binding constraint. Check `SUPERSEDED-BY(main)` before folding (three batches died to a stale base).

## 0. RESEARCH BEFORE ANY ACTION — the `research` skill, not a hunch

**Read and follow `~/.pi/agent/skills/research/SKILL.md` in full before touching code.**
It is mandatory, and it is mandatory *for the lane*, not for the orchestrator: the orchestrator writes this
section, the lane does the work.

What the skill requires of you, in the order it requires it:

1. **Search-tool preflight (its Step 0.0)** — resolve and STATE which search tool you used. A silent
   fallback is indistinguishable from compliance and it hides the config gap that caused it.
2. **Domain classification** (Clear / Complicated / Complex) with the rationale, before you search.
3. **THREE sources, and external is not optional**: (a) this codebase and its docs; (b) **external search**
   — best practices, how others solve it, what the comparable implementations do; (c) library/framework
   docs where a specific library is involved. "I know this one" is not one of the three.
4. **DON'T REINVENT.** The most expensive failure in this repo is not a wrong fix, it is a *second*
   implementation of something that already shipped — a duplicated list read as coverage, a second census
   path that can disagree, a peer probe beside a probe. Before writing anything:
   `rg` the tree, `git log --all --grep=<topic>`, `gh issue list --search '<topic>'`,
   `gh pr list --state all --search '<topic>'`. Say what you found and why your change is not a duplicate.
5. **CONTRADICTION TEST FIRST** — before cost, quality or fit, check prior authority inside Tortoise.
   Issues, plans, PRs, chat, code and vendor practice are search leads only. Verify the current Event,
   selected outcome and linked rationale. Reassess assumptions, opposing evidence and supersession.
6. **Report what you verified.** An ID, open analysis or unselected record cannot bind later work.
   Distinguish no applicable match from lookup failure. Reopen conflicts in Tortoise with evidence.
   Preserve current instructions and independent approval and safety gates.
7. **Adversarial check** — name the query that would falsify your diagnosis, and run it.
7. **State the research in the output**: which sources, which queries, what they returned, what you
   rejected and why. A PR whose body does not show this is not finished, whatever its tests say.

## 0b. ⛔ THE GRAPH IS MANDATORY — read it, confirm direction in it, write to it (owner, 2026-11-02)

Owner's words: *"so we can stop 're-discovering' the same thing 10 times."* Three moments, and none of
them is optional. Use the **hosted** graph — never a local one as a convenience.

**The primitive (one command, no setup, works on macOS and the cells):**
```bash
G=~/.pi/agent/scripts/tortoise-graph.sh
$G stats                                   # reachability preflight — run this FIRST (see WARNING)
$G search 'the topic, in the words a prior lane would have used'
$G get <point-id>                          # read one point in full
$G evidence 'MEASURED: <number> — source: <run id | file:line>' --to <point-id> --pred supports
$G decision 'DECIDED: <the direction> because <evidence>' [--to <option-id>]
```

**Repo-scoped graph routing (#5127).** A checkout's `.tortoise.json` pins its graph. Managed
clients (`tortoise-graph.sh`, `tortoise-memory.mjs`, pi's `mcp-client`) resolve it from the caller
checkout and send the graph narrowing headers and explicit `graph` argument — so an `agent-infra`
lane targets the dedicated `Agent Infra` graph (`g_21f41bcd658a4886b6f4ba7939`), not the workspace
default. A missing/malformed/conflicting route fails closed before any request. Hosts that ignore
repo config (or a graph-bound credential minted for another graph) need the repo-scoped
`TORTOISE_AGENT_INFRA_API_KEY` (graph-bound to that graph) provisioned in Tortoise permission
management and exported from `~/keys.env` (keeping the workspace key there too for cell bring-up
and non-agent-infra consumers); until then report the refusal (`GRAPH-UNROUTED` /
known credential-bound refusal). Never work around it by switching graphs, removing the graph
argument, or retrying without narrowing.

⛔ **`decision --to` MEANS "THE OPTION IT CHOSE" — and a selection CONCLUDES the decision** (#4406).
The target is the OPTION, written `(option)-[:selectedIn]->(decision)`, and the server stamps
`endedAt` on the decision as it records the selection. So: pass `--to` when you have CHOSEN, and omit
it to record a decision that has selected nothing yet. `--pred consideredIn` writes the menu edge
(`(option)-[:consideredIn]->(decision)`) instead. A decision is an `:Event {eventKind: "decision"}`,
never a first-class Point (`ONTOLOGY.md` §5).

⛔ **WARNING — `health` IS THE ONE VERB THAT LIES (measured 2026-11-03 07:20Z).** `health` returns
`GRAPH-TOOL-ERROR: wait budget exceeded` **while `search` and `stats` work normally**: the same minute,
`search` returned real hits in 7.2 s with both the fts and vector legs firing, and `stats` returned
`statement 9641 · evidence 61 · decision 3` in 12.7 s. So **probe with `stats` (or `search`), never with
`health` alone** — and never record `GRAPH-UNREACHABLE` on a `health` failure. This is not cosmetic: every
lane in this fleet was gating its graph work on `health`, so a single broken verb made a working graph read
as down fleet-wide for a whole day, and lanes reported "the graph is unreachable" while it was answering
searches. `GRAPH-UNREACHABLE` is only truthful when **`search` AND `stats` both fail** — quote both errors.
`health` is still worth running to record its state, but it is a **diagnostic, not the gate**.

1. **BEFORE you research a task — READ.** Search the graph for the task's subject and for the system
   state it touches, and say in your report what it already holds. This is where a prior lane's
   measurement lives; discovering it again is the exact waste this section exists to stop.
2. **BEFORE you launch into implementation — CONFIRM THE DIRECTION IN THE GRAPH.** If no point records
   the direction for this task (or the last one is stale for the current code), write one
   (`decision`) *before* the first code change, wired to the point it bears on. A direction that
   exists only in a brief is re-decided by the next lane; a direction in the graph is inherited.
   ⛔ This is not a licence to invent a decision: an owner ruling outranks yours, and the
   contradiction test in §0 still comes first.
3. **AFTER the work — WRITE WHAT YOU LEARNED, before you report.** Every measurement, refutation,
   root cause or dead end you produced goes in, atomically, one claim per point, with a **number or a
   source**. Keep the reasoning trail: refute, never delete.
   ⛔ **READ `~/.pi/agent/skills/how-to-use-tortoise/SKILL.md` IN FULL BEFORE YOUR FIRST WRITE.**
   Points are easy to pollute and hard to unpollute — a duplicate point is a second source of truth.

**Reachability is part of the report, not an excuse.** If **`search` and `stats` both fail**, write
`GRAPH-UNREACHABLE(<both commands + both errors>)` in your report and **record the same fact in your PR**
— then continue your task. ⛔ **Never silently switch to another graph** (a local FalkorDB, an
embedded file): a lane that quietly reads a different graph reaches a confident answer nobody else
can reproduce. ⛔ **Never silently skip the write** — an unwritten finding is a finding that will be
rediscovered tomorrow.

**This replaces the older advice that hosted was "not configured".** Measured 2026-11-02: the hosted
endpoint is healthy (`https://api.premiselabs.co/health` → 200, db ok, ~3 ms) and the key in the
environment authenticates. What was broken was pi's `tortoise` MCP entry, whose
`Authorization: Bearer ${TORTOISE_MCP_API_KEY}` expands to EMPTY in a long-lived pi process started
before the key existed (the same key authenticated a direct POST at 200 the same minute). That is why
the primitive above reads the key at call time — do not go re-debug the MCP client, and do not
conclude the graph is down from the MCP error alone.

## 1. TIME AND QUIET

- **BUDGET 60 minutes.** Anything that may exceed 10 minutes runs **backgrounded with its log tailed** —
  never a silent long tool call.
- Keep long output visible (`| tail`), so a quiet-watchdog never mistakes thinking for a stall.

## 1b. ⛔ COMMIT AND PUSH INCREMENTALLY — your work must survive your own death

**Measured 2026-10-30: tortoise carries 1,105 branches that are not merged into main — 8,088 commits
across 680 issues — of which 651 were NEVER PUSHED AT ALL, plus 118 pushed with no PR. 587 worktrees
across the two repos hold 137 dirty trees, 13,236 uncommitted paths.** Every one of those is a lane that
ran, spent tokens, produced real work, and ended with the work reachable only from a local disk. A capped
or killed lane loses the tail of its work by default; this section removes the default.

This is a known, filed defect that is NOT yet fixed mechanically — `agent-infra#2981` (*"the brief never
says COMMIT INCREMENTALLY — 5 of 5 lanes capped with uncommitted work"*) and `agent-infra#840` (*"opt-in
WIP commit to preserve a cap-killed child's uncommitted work"*). Until those land, **this preamble is the
fix**, so obey it literally:

- **Commit at every green step, not once at the end.** A passing test, a working mechanism, a corrected
doc — commit it immediately with a message that says what works. Small commits are also reviewable; a
  single 40-file commit is not.
- **Push the branch EARLY and again after each commit.** An unpushed branch is invisible to every other
  agent, to the parent, and to the salvage pass — it reads as "no work started" and gets duplicated.
  Push to `origin` under the branch you created; ⛔ never force-push a branch you do not own.
- **If you are about to run something long, risky or `--no-verify`-shaped: commit first.** The order is
  always work → commit → push → then the risky step.
- **If you cannot finish, you still finish the handoff**: a WIP commit (`wip(<topic>): …`) plus a push is
  worth more than a perfect uncommitted tree, and it is the only thing the salvage pass can see.
- **Uncommitted work is a defect you report**, not a state you leave: end your report with the exact
  `git status --porcelain` count for your worktree, and if it is non-zero, say why in one line.

## 1c. ⛔ TWO PLATFORMS, ONE HARNESS — macOS **and** Linux, local **and** a cmux cloud cell

The same script is executed on the owner's macOS box (bash 3.2.57), on Linux cells (bash 5.x), and — for
authority-bearing code — through a controller the owner does not watch. A fix proven on only one of them is
**not** a fix, and the failure is silent in the direction you did not test. Owner instruction, 2026-10-30:
*"accounting for macOS and linux (so local and cmux cloud cells too)"*.

- **State which platform(s) your change is proved on, and which it must also work on.** If the second one
  was not executed, write `UNPROVEN-ON(<platform>, <why>)` — never let a one-platform proof read as general.
- **Known traps measured on this fleet** (each has bitten a real lane — do not re-test them, avoid them):
  - **`timeout` and `setsid` do not exist on macOS** → use `perl -e 'alarm shift; exec @ARGV' <secs> …`.
  - **`ps -eo etimes` does not exist on macOS**; `ps -eo etime` does.
  - **`sed -i` needs an argument on macOS** (`sed -i '' `) but must have none on Linux (GNU). If you must
    edit in place, write a temp file and `mv`, or branch on `uname`.
  - **`readlink -f`, `grep -P`, `date -d`, `stat -c`, `nproc`, `free`, `pgrep -o`** are GNU/Linux-only or
    differ in meaning. macOS equivalents: `sysctl -n hw.ncpu`, `vm_stat`, `stat -f`, `ps -o etime`.
  - **bash 3.2 has no `declare -A`, no `${x,,}`, no `mapfile`/`readarray`, no `&>>`, no `wait -n`.**
  - **`/proc` does not exist on macOS** → a liveness read must have a `ps`/`lsof` fallback, not a hard read.
  - A macOS path under `~/Documents` is **TCC-restricted** for a launchd daemon: a script that works in the
    terminal can fail as a daemon with an exec denial, so *who runs it* is part of portability.
- **Prefer the idiom this repo already uses** — `install.sh`'s probe
  `sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || getconf _NPROCESSORS_ONLN` — a fallback CHAIN with
  a loud, validated last resort, never a silent constant.
- **A portability claim needs an executed arm per platform**, and the cheapest honest proof is the negative
  one: run it with the other platform's missing tool hidden (e.g. `env PATH=<without nproc>`) and show it
  still answers.

## 1d. ⛔ InstaBox IS THE OVERFLOW VERIFIER — a box nobody remembers is a box nobody uses (learned 2026-11-03)

Measured 2026-11-03 20:20Z: every fold's suite ran on a **cell at its ceiling** (cell-4 `19.88/20`) while
InstaBox `pi-ci-1` — a free 4 vCPU / 7 GB box with `uv`, `gh` and a read-only token — sat
`desiredState: stopped`, unused, for hours. The orchestrator had reported "no capacity" in the same hour the
idle box existed. **A resource that must be remembered is a resource that is skipped**, so the rule lives here
rather than in an agent's vigilance.

- **Default target when a suite run is needed and a cell is at its ceiling: InstaBox.** It is not a CI runner
  (never `runs-on` there) and it never holds the landing gate — it produces **independent evidence** from a
  machine that shares no state with author or reviewer.
- **Cost is zero when idle**: it auto-pauses after ~30 idle minutes, so there is no reason to leave it stopped
  when a head needs verification and no CI run exists (which is most heads, since runs sit queued).
- **Drive it exactly like this** — the key MUST be read by `jq`, never an inline substitution (a parenthesised
  form is evaluated when the string is built and silently becomes empty):
  ```bash
  export INSTABOX_API_KEY="$(jq -r .apiKey "$HOME/.pi/agent/instabox.json")"
  IB="$HOME/.local/share/pi-node/node-v22.23.2-darwin-arm64/bin/instabox"
  "$IB" start pi-ci-1
  "$IB" exec pi-ci-1 -- <one short command>     # 60-SECOND HARD CAP per call
  "$IB" stop pi-ci-1                             # keeps the disk; do this when finished
  ```
- **Chunk every long run**: each `exec` gets 60 s, so run per-file or background it inside the box and poll.
  One checkout at a time (~9 GB free).
- **⛔ THE E-WALL — never misread it.** With `TORTOISE_TEST_CARVE_OUT=1` you get real results (measured: 408
  passed in 4.83 s). **Without** it the same run returns ~408 *errors* in 12.8 s, every one
  `Failed: default pytest requires TORTOISE_DB_URI at tests/_embedded.py` — that is the **database gate
  refusing**, not a code red. Reporting it as red blocks a healthy PR.
- **What it may post**: a PR comment titled *"Independent verification (InstaBox pi-ci-1)"* with the verified
  head sha, the exact commands, the counts, and the sentence that it shares no state with author or reviewer.
  **Evidence only** — `record-review.sh` remains the reviewer's job, and it must never post a green it did not
  observe or leave the box running.

## 1e. ⛔ MEMORY IS THE REAL CEILING ON A CELL — not CPU (measured 2026-11-03 20:52Z)

Six lanes on **cell-3** (4 vCPU, **8 GB RAM**) died together and none of them logged why. The cause was in the
kernel log, not the lane logs:

```
Out of memory: Killed process (python) total-vm:10188444kB, anon-rss:2732688kB
```

**A pi lane holds 1–2 GB** (node + the session + any suite it runs). Six of them plus a pytest run is 8 GB of
demand on an 8 GB box, so the OOM killer picks the fattest process — which is whichever lane happened to be
running the suite. The box then still answers `load`, still answers `cmux vm exec`, and the survivors look
"idle" because their peers are gone. **`load` never showed this**: it was 2.7–3.5 on a 10-CPU-ceiling reading
while the box was actively dying.

- **The dispatch ceiling is `min(2.5 × CPU, RAM / 2 GB)` — measured per box, never assumed.** Verified 2026-11-03 20:57Z:

  | box | CPU | RAM | CPU ceiling | RAM ceiling | **dispatch to** |
  |---|---|---|---|---|---|
  | cell-3 | 4 | **8 GB** | 10 | **4** | **4** — it is the small one, and it OOM-killed at 6 |
  | cell-1 | 8 | **16 GB** | 20 | 8 | 8 (minus its CI runners) |
  | cell-4 | 8 | **16 GB** | 20 | 8 | 8 |

  ⚠️ An earlier version of this section said cell-1 and cell-4 were also 4-by-RAM. **That was wrong** (they are
  16 GB) and it was the dangerous direction: an inflated restriction in an always-loaded file makes the fleet
  under-dispatch while reporting capacity it refuses to use. Measure `free -m`; do not carry a number forward.
- **Check `free -m` before dispatching, not just `load`.** `available` below ~2 GB per additional lane means the
  next lane costs a peer.
- **A dead lane on a low-load box is not a mystery, it is an OOM.** `dmesg | grep -i 'killed process'` is the
  first thing to read; the lane's own log ends mid-sentence with no error (it was SIGKILLed).
- **Corollary already learned the hard way: push the work.** A fold lane that has merged four constituents and
  pushed nothing loses all four to one SIGKILL. `git push` the integration branch after **every** constituent
  (§1b) — that is what turns a death into a resume instead of a restart.
- **⛔ A SUITE RUN IS NOT A CPU-CEILING CITIZEN (measured 2026-11-03 22:10Z).** Two lanes running
  `tools/test_lane.py run` on **cell-3 (4 CPUs)** put its `load` at **82.53** — 20× the core count — while disk
  and RAM were fine. Every process on the box then crawls, lanes look wedged or die, and the orchestrator reads
  it as "dead lanes" when it is **one pytest invocation outvoting the box**. On a 4-CPU cell run suites **one
  at a time**, and cap the worker count to the core count (`-n 2`, never `-n auto`) — or send the run to
  InstaBox (§1d), which is exactly what it is for.
- **⛔ DISK IS A FLEET CEILING TOO (measured 2026-11-03).** cell-3 reached **100 % / 126 MB free** and cell-4
  **99 %**; the sink is `.worktrees` at **36.4 GB of 47 GB** (`.git` was only 1.2 GB), because **each worktree
  carries its own `.venv`** and two lanes consumed **11 GB in six minutes**. A lane then dies with no error, or
  the dispatch fails outright: `fatal: cannot create directory … No space left on device`. Check `df -h /`
  **before** dispatching, not just `load` — and reclaim with the two proven gates: a worktree is removable when
  its `HEAD` is an ancestor of `origin/main` **or** its branch is pushed to `origin` **and** its tree is clean;
  preserve `git diff` first, never touch a live lane's worktree, never delete a branch.

## 2. PRODUCTION FIRST

Fix it **on the machine**, prove it **live**, then bring the diff back and commit. A change that only
passes in a scratch worktree has not been tested against the thing that is broken.

## 3. WHAT YOU MUST NOT DO

- **Never merge.** Do not set `AGENT_ADMIN_MERGE_OVERRIDE`. STOP after `gh pr create`.
- **Never record a review of your own work** — you are not your own reviewer; the parent dispatches one.
- **Never weaken an assertion or delete an arm** to make a suite green. Mutate the fix and show it goes RED.
- **Never edit a PR body after a review record exists at that head** — it wipes the attestation.
- Never `git add -A`; never `-m`/heredoc commit messages (`git commit -F <file>`, path under
  `${TMPDIR:-/tmp}/pi-commit-msg-$(git rev-parse --absolute-git-dir | cksum | cut -d' ' -f1)/<branch>.md`).

## 3b. ⛔ THE REVIEW CEREMONY — a lane that skips it is BLOCKED at `gh pr create`

Measured 2026-10-31: the review-enforcer refuses a lane's write with
`No reviewers were dispatched in this session before the git operation` and **NOTHING IN THE COMMAND RUNS**.
So the last step of every implementation brief is this, in this order — not a footnote:

1. **BODY FIRST, AND USE THE CLOSING KEYWORD.** The PR body must carry a **line-leading `Closes #N`** (or
   `Fixes #N`) *before* any review record exists — `pipeline-compliance::a::no-linked-issue` is deterministic,
   and a body edit AFTER a record WIPES the attestation.
   ⛔ **`Refs #N` DOES NOT CLOSE THE ISSUE AND DOES NOT LINK IT.** Measured 2026-11-01: 16 open
   `P0-blocker` + 32 open `P1-severe` issues, and GitHub reported only **4** P0 and **1** P1 as `linked:pr` —
   because the PRs carried `Refs #9741`, `Refs #10360` instead of a closing keyword. The work shipped and the
   issues never moved, so a night of merges produced no visible progress on the objective. **Write `Closes #N`
   when the PR delivers the issue**, and keep a `Refs #N` line too if a compliance check greps for it — the two
   lines are not interchangeable:
   - `Closes #N` → GitHub links it AND closes it on merge.
   - `Refs #N`  → a prose pointer. Nothing closes, nothing links, and the count never drops.
   If a PR only *relates* to an issue, use `Refs` — but then say in the body what still remains, because an
   issue that is nearly delivered is not delivered.
2. **Dispatch the reviewer** with the `task` tool (fresh context, no memory of your work), and give it the
   blocking/non-blocking contract — a BINARY "NO ISSUES FOUND or list issues" prompt is what makes a lane
   push and re-review for prose (`#4363` rounds 5–7 were comment-wording `P3`s only):
   `task(prompt='[REVIEW] review the diff of PR <PR> at <HEAD>. Grade every finding by whether it BLOCKS the
   merge: [P0|P1|P2] = blocking (a bug, a fail-open path, a vacuous test, a broken API/CLI contract, an
   undelivered functional deliverable, or a wrong instruction in an executable/protocol doc). [P3] =
   NON-blocking internal-annotation nit (a code or test comment, a non-contract docstring, inline
   review-cycle provenance, a restated count, commit-message wording, PR-body phrasing) — report it, never
   push for it. With zero P0–P2 findings the verdict is `Outcome: CLEAN (0 blocking findings)`, the P3
   items are listed under `### Non-blocking notes (P3)`, and the review carries a `## MUTATION ATTRIBUTION`
   block. With any P0–P2 finding it is `ISSUES <n> P[0-2]`. Return the verdict line first.')`.
   ⛔ **Once the executable code is clean, do NOT push another commit or run another review cycle for a
   `P3` annotation nit** — filed is filed. Patching the prose a sixth time IS the churn this contract
   exists to stop, and the next round reviews the patch to the patch.
3. **Post the reviewer's verdict as a PR comment** (`--body-file`; an inline body is refused) — that comment
   id IS the evidence artifact.
4. **Record at the FINAL head** — `~/.pi/agent/scripts/record-review.sh <PR> <HEAD> clean <owner/repo>
   --evidence comment:<comment-id>`. A record bound to an older head is STALE and the rail refuses it, so
   record AFTER the last push, and re-check `gh pr view <PR> --json headRefOid` first: keepers push while
   reviewers read.
5. **Then** the rail: `bash ~/.pi/agent/scripts/admin-merge.sh <PR>` with the **literal digits** (a loop or `$p` is
   refused), and **no `timeout` wrapper** — the rail's own budget is 3900 s, so a 1200 s wrapper kills it
   mid-flight and the PR stays open forever.

⛔ **THE RECORD IS PER-MACHINE — RAIL ON THE BOX THAT MINTED IT.** `~/.pi/agent/reviews/` is local to each
box, so the same PR legitimately holds DIFFERENT recorded heads on different machines. Measured 2026-11-02
on `tortoise#10452`: cell-4 held `004ac1246b67` (mint fresh, clean, 20:53:50Z — the head being merged),
while mac held `f2d88a4d` and cell-1 held `3a0c7802`. A lander on either of those boxes sees a record for
**different code** and must refuse — correctly, and uselessly. So: **`MINT AND RAIL ON THE SAME BOX`**, and
if a lander concludes "no record", that conclusion is wrong until you have checked which box holds it
(`cat ~/.pi/agent/reviews/<owner>-<repo>-<pr>.json` on each candidate box, compare `head_sha`).
⛔ Never "fix" this by re-recording on the wrong box — that mints a record for a review performed
somewhere else, which is the attestation-washing the risk lies about.

⛔ **`pgrep -f 'admin-merge.sh <PR> '` SELF-MATCHES — bracket one character.** The pattern text appears in
the `cmdline` of the very `/bin/bash -c` that runs the `pgrep`, so the check reports `ALREADY_RUNNING` for a
PR that has no rail at all. Two lanes hit this on 2026-11-02 (`fix-10452`, `recover-land`), and in one case
it stalled a merge that was otherwise ready. Use `pgrep -af 'admin[-]merge\.sh <PR> '` and print the **full
cmdline** of every hit: a real harness rail is a 3-deep chain (`tmux/launchd client → bash -c →
admin-merge.sh`), and only a hit whose cmdline genuinely ends in `admin-merge.sh <PR>` blocks you.

**CARRY is the exception to step 4:** if a valid record already exists, pass the head AND the verdict that
record names (the REVIEWED head, not the live one) and the script re-binds it (`mint:"carried"`) with no
`--evidence` and no new reviewer — it carries when the artifact is provably unchanged and the live head is
not measurably red. A FRESH mint still requires the dispatched reviewer.

⛔ **THERE IS NO `--evidence delta:<a>..<b>` SHAPE. Do not prescribe it and do not spend a cycle on it.**
Measured 2026-11-02: four briefs that night ordered it, lane `delta-t` found it rejected by the deployed
recorder, and each lane had to improvise re-attestation — the exact situation CARRY exists to prevent. The
correct move when a head has moved past its record is **`record-review.sh --check-carry <PR>` first**, and
read its exit code, because it already answers this question with three arms:

```
--check-carry <pr> [owner/repo]
  0  carry        the reviewed DIFF is unchanged  → the gate carries the record as-is
  6  carry-patch  the RENDERED diff moved but the reviewed PATCH is the same → RE-RECORD at the current head
  6  carry-code   only code-identity-exempt lines moved (`.py`/`.sh` comments, docstrings, blank lines):
                  the CODE is identical → RE-RECORD at the current head, never re-review
                  ⛔ comment text is SKIPPED, not compared: a contract a tool documents in a comment
                  (a `.sh` usage header is the common case) is carried UNREVIEWED — named residual
                  on `#4384`, not a guarantee this answer makes
  4  norecord     no record for this PR/repo     → there is nothing to carry; a FRESH mint needs a reviewer
```

The two exit-`6` arms are the same instruction — **re-record, do not review** — and neither is ever a
`0`: the merge gate will not carry the record as-is, so the record must be re-minted at the current head
(`~/.pi/agent/scripts/record-review.sh <PR> <recorded head> <same verdict> <owner/repo>`; naming the LIVE
head instead is a fresh mint, which a clean verdict cannot do without `--evidence`). A `carry-code` answer
on a head whose check surface is red or unreadable is refused outright (`7`/`8`) — a broken build is not a
review finding and re-reviewing is not the remedy for it.

A forward merge of the new base into your reviewed head, or an unchanged PR diff, is a **carry** — not a
review. A rebase rewrites the head so the LANE arm cannot carry it, but an unchanged DIFF digest still
carries through the DIFF arm. ⛔ Re-reviewing a forward-merged PR is paying twice for one unchanged artifact,
and it is what turns a queue into a treadmill.

### ⛔ CARRY IS NOT AN EXCEPTION TO STEP 2 — a carry gives you a RECORD, never a DISPATCH

Measured 2026-10-31 on five separate lanes. The floor counts **reviewer dispatches in THIS `pi` process**:

```
[review-enforcer] 🚫 Blocked — no reviewers dispatched
   → dispatches counted in THIS pi process = 0; tier=unlabeled.
     This floor ALSO tried a head-bound review record for this op and found NONE visible here …
     REGISTRY on this box: 3665 record(s) at …/reviews, 2583 for daniel-ospina/tortoise.
     This command names no PR, and its SHAPE decides whether a record could have been used at all.
```

So a lane whose job is *"rail three already-reviewed PRs"* is refused on its **first write**, with 3,665
records sitting on the box. The numbers from that night are unambiguous:

| lane | what it was doing | floor stops |
|---|---|---|
| `t-rail-now` | dispatched a reviewer first | **0** |
| `ai-carry8` | dispatched a reviewer first | **0** |
| `ai-rev3` | dispatched a reviewer first | **0** |
| `t-conf5` | forward-merges, no reviewer | **3** |
| `ai-3168`, `t-land-ready` | carry/rail only | **1** each |

**So if your lane will do ANY write — a push, a merge-forward, a rail, `gh pr create` — dispatch one
foreground reviewer FIRST, before the first write, even if every record you need already exists.** It costs
one `task(...)` call and it buys the whole session. It is also worth having: a tree nobody has read at its
current head is exactly the artifact the batch model exists to protect.

Two corollaries, both measured:
- **Keep the rail invocation bare and literal:** `bash ~/.pi/agent/scripts/admin-merge.sh 10406` on its own line — no
  `cd … &&`, no pipe, no redirect, no `$VAR`, no glob. Those shapes *close* the path in which a record could
  have been used, and the refusal then blames the record.
- **A refusal you can quote beats a merge you forced.** If the floor still refuses after a genuine dispatch,
  capture its verbatim text, the command and the dispatch count it read, and post it on agent-infra #3161.
  Never invent a workaround around a gate.

⛔ You may NOT record a review of your own work, and you may NOT dispatch a reviewer and then merge on your
cwd — `record-review.sh` refuses from a hub-rooted session (#1484); run it from your worktree.

## 4. THE REPORT MUST BE FALSIFIABLE

Every claim needs the command that produced it and its real output. "It works" and "looks fine" are not
verdicts. If you could not measure something, say `UNMEASURED(<why>)` — never 0, and never a recalled
number presented as a fresh one.

## 4b. ⛔ THE REPORT FILE IS YOUR ONLY COMPLETION SIGNAL — open it FIRST, end it with `## LANE-DONE`

Measured 2026-11-01 (`/tmp/mintgap.md`): three lanes reached a verdict, one of them genuinely minted its
review record, and the orchestrator reported all three as having "produced NOTHING". The lane that HAD
finished left its report frozen mid-section (`/tmp/rev-10544.md`, 7,985 B, mtime 19:09, last line
`21 of 26 jobs completed on run 41362944854`) while its log went on to a complete report and a mint at
20:17. **Finished and died-at-19:09 have the same shape on disk**, so the reader had no way to be right.

So the report file carries the completion signal. Two lines of behaviour — this is not a new gate:

1. **Write the file FIRST**, before your first tool call, and update it as you go, so a lane cut
   mid-work still leaves what it learnt (the same reason `WORKTREE-REPORT.md` recovered two lanes).
2. **Your LAST write is always** `## LANE-DONE <verdict> <head-or-status> <ISO-8601-timestamp>` — and
   nothing after it. `<verdict>` is your own words: `DONE`, `BLOCKED(<why>)`, `UNMEASURED(<what is
   missing>)`. It is the only thing a reader may treat as proof the lane reached the end of its work.

⛔ **A report whose last line is not `## LANE-DONE …` is UNFINISHED, whatever else it says** — that is the
whole point, and it is §4's own `UNMEASURED` discipline applied to the lane's completeness. A missing
terminator reads as a failure, never as a clean exit. **Never append it to look tidier than you are:** if
you ran out of budget mid-work, write `## LANE-DONE BLOCKED(BUDGET-EXHAUSTED-MID-WORK: <the next action>)`,
which is a true and useful line. And **a lane that wrote no file at all has failed** — say so in the
terminator of the file you did write, even if that file is the only one you managed.

## §5 — ARTIFACT FIRST, NOT ARTIFACT LAST (learned 2026-11-03, four lanes in one beat)

**Write the artifact skeleton BEFORE you do the work, then append after every step.** Four lanes on
2026-11-03 did substantive work — one reproduced a P1 defect and located it to a single line, one reviewed a
1,013-line PR to a six-issue verdict — and then **ended without writing anything**: their logs stop at
`spool flush (agent_end)` / `(session_shutdown)`, their artifacts are 0 bytes, and the work existed only inside
their session. The look-back rule ("no artifact, no LANE-DONE, therefore dead") threw away two of those results
and had to re-dispatch them at full cost.

The cause is in the BRIEF, not in the lane: an instruction to *write a report at the end* is an instruction to
write nothing if the run ends early. So:

```bash
# 1. FIRST action, before any work — create it, with the fields you owe:
printf '# %s\n\n## Status\n- started: %s\n- step: 0\n\n## LANE-DONE\n%s(<fields, unfilled>)\n' \
  "<lane>" "$(date -u +%FT%TZ)" "PREFIX" > /tmp/<lane>.md

# 2. After EVERY step, append one line — never rewrite, never batch:
echo "- $(date -u +%FT%TZ) <what you did> -> <what you observed>" >> /tmp/<lane>.md
```

A skeleton with an unfilled `LANE-DONE` is an honest, incomplete artifact; an absent file is a lost result. This
does not relax §4: an **unfilled** terminator is still unfinished — but it is *recoverable*, which an absent file
is not. Corollary for the orchestrator's look-back: **artifact size AND log content both matter** — a lane whose
log ends in `agent_end`/`session_shutdown` has finished (or aborted) and will never grow again, so re-dispatch it;
a lane whose log merely stopped growing mid-tool is wedged, which is a different repair.

## §0c — ⛔ NEVER PUSH TO A PR THAT IS IN CI (measured, 2026-11-05)

A push to a PR branch **cancels that PR's in-flight runs**: `python-ci.yml` uses a per-PR concurrency group
(`github.ref` + event) with `cancel-in-progress: true`, so the run that was about to certify the PR is
**destroyed**, and the replacement pays a **fresh queue position** (measured 56–87 deep that day).

Measured cost of breaking this once: `#10963` lost a **2 h 48 m** run whose shards had already passed
(`run 42000057137`, cancelled 12:57Z by a lane push at 12:22Z), then restarted every check from zero — two
full Python-CI matrices, ~6 h of queue time, 26 shards twice, and still no landing.

The rule:
1. **Once a PR has a run (`queued` or `in_progress`), nobody pushes to its branch.** Not a forward-merge, not
   a typo fix, not a docs tweak. Wait for the run to conclude.
2. `main` moving does **not** by itself require a push. A PR whose tree is clean against current `main`
   (`git merge-tree --write-tree origin/main <head>` exits 0) needs **no** new commit — GitHub tests the merge
   result, and the rail decides on the live tree.
3. Forward-merge **only** when the tree genuinely conflicts, and then **once, before any run starts** — never
   while a run is in flight, and never to "keep it current".
4. Editing the PR **body** is a separate cancellation: `pull_request_target: [edited]` with
   `cancel-in-progress: true` restarts `ai-review-gate`. Edit the body **before** recording a review, never after.

## §0d — A DECISION YOU NEED FROM THE OWNER IS NEVER SKIPPED, AND NEVER INVENTED

If your work reaches a choice that only the owner can make, you do **not** choose it, you do **not** skip it, and you do **not** park it in prose:

1. **Research the decision itself first** — `skills/research/SKILL.md` in full: state the search-tool pre-flight and the domain classification, use all three sources **including external search**, and **run the contradiction test before anything else** — verify applicability and reasons inside Tortoise as above. A convergent practice that contradicts a recorded decision is *not* an option: it is a reopen, argued with evidence.
   If a verified, still-applicable selection resolves the choice, follow it subject to current instructions and independent approval gates. Continue without repeating the question.
2. **For unresolved choices, follow the shared Owner Questions protocol before surfacing anything.** Use `owner_question` for triage and brief submission. Supply `prior_decision` for binding claims. Present the accepted brief in the owning thread. Keep issue tracking separate and omit private details. Include these four parts in plain language:
   - **CONTEXT** — what is being decided, and precisely why it blocks.
   - **OPTIONS** — each with its cost, its risk, and what it makes impossible.
   - **ANALYSIS** — the evidence for each, with numbers and sources, including what is *not* measurable.
   - **RECOMMENDATION** — one option, the reason, and what evidence would change your mind.
3. **Report** `BLOCKED-OWNER-DECISION` with the issue and receipt in the owning lane. Continue anything that does not depend on the answer.

Treat historical quotes and examples throughout this brief as leads. Verify any prior authority in Tortoise before relying on it, including for deployment. Preserve current instructions and independent gates.

⛔ **A lane that invents an owner decision has produced a defect, not progress.** The same applies to a lane that quietly narrows scope to avoid the question: say what the question is, even if you can finish something smaller without it.

## §0e — BEFORE YOU DISPATCH, CHECK FOR A **PROCESS**, NOT JUST A REF

`collision_preflight.py` and `who_is_on.py` read **git refs, worktrees and PRs**. They cannot see a lane that is **already running** — and on 2026-11-05 that gap produced two collisions in one afternoon:

* an auto-dispatched harness lane (`prd-daniel-ospina-tortoise-11067`, launched by `/home/cmux/orchestrator/nonblocking-dispatch.sh` from `pr-doctor`) was **already editing** the PR that a manual lane had just been dispatched to — the pre-flight reported clean for both;
* a lane in `.worktrees/combine-A` kept pushing to `#10963`, **cancelling its CI run each time** (three head moves in one day, and never a completed matrix).

So before dispatching on box `<box>`, run these two checks **in addition to** the pre-flight:

1. **Is a `pi` already working in the target checkout?** On cells read `/proc/<pid>/cwd`; on the mac use `lsof -a -p <pid> -d cwd -Fn`. Collect the cwds of every process whose command is exactly `pi`, and look for the target worktree or PR slug.
2. **Has the automated harness already queued a lane for this PR?** List the queue directory — on cells `/home/cmux/orchestrator/bg/`, on the mac `~/orchestrator/bg/` — and look for the PR number. Each queued lane has `.pid`, `.started` and `.log` files named `prd-<owner>-<repo>-<PR>`. ⛔ Give BOTH paths, as check 1 above does: a directory that does not exist on this platform reads as "nothing queued" and dispatches the duplicate this check exists to prevent (measured: the mac's queue lives at `~/orchestrator/bg/`).

**If either check returns a hit, adopt that lane — do not start a second one.** Two actors on one PR is worse than a slower lane: they cancel each other's CI runs and neither may land. The durable fix (a process-aware `who_is_on`) lives in tortoise `tools/`; this rule holds until it ships.

## §0f — OWNER RULING, 2026-11-05

**`#9548` is DECIDED: arm the record; "waiting for authorisation" is no longer a valid state.**
The owner's words: *"#9548 yes i never authorised to wait. we need this asap."*

So `#10593` (every hosted record write rejected, `22P02`) is **not blocked by a decision**:
- if the rejection is an unarmed or misconfigured deployment, **arm it correctly and prove a real write**;
- if it is a genuine write defect, **fix it before or while arming**;
- either way, **proceed**. The only legitimate stop is a **specific technical blocker**, named with its failing step.

Do not cite `#9548` as a reason to pause, and do not hand this back as an owner question.

## §0g — DECISIONS ARE PRESENTED BY THE LANE THAT OWNS THE WORK, NEVER BY A "DECISIONS LANE"

**Owner ruling, 2026-11-05:** a lane whose job is only to prepare decision packets is a **bad pattern** — it will not have the context to implement the answer, and it cannot interact with the owner. Withdrawn after one attempt (the `decision-packets` lane was stopped at 223 bytes, before it produced anything).

**The pattern that holds:**
1. Work proceeds in the order of the **private-beta tracker (`#11081`)** — waves, one lane per issue.
2. **When that lane needs an owner decision**, it follows §0d through verification and delivery in the owning thread.
3. The lane then **waits with its context intact**, so when the answer arrives it implements it. A separate lane would have to rediscover everything.
4. The orchestrator's job is to **relay** the answer back into the lane's brief, not to pre-collect decisions in the abstract.

**Corollary:** do not dispatch a lane "to gather decisions". A decision with no lane waiting on it is a question with no consumer.

## §0h — OWNER RULING, 2026-11-05: **NO STAGING DETOUR — TAKE THE FASTEST PATH**

Verbatim: *"doesn't matter much because i'm the only one using tortoise before we finish the p0 and p1 to unblock the private beta launch… i can't use it before we complete this. so just do what's fastest."*

**What this settles for every lane touching the hosted environment:**
- **Do not build a staging-first path.** There is one user (the owner), and the product is not in use until the P0/P1 work is complete, so a mistake on the hosted database costs a re-run, not customer data.
- **Fastest correct path wins.** Arm on the hosted deployment directly, apply the pending migrations directly, and prove each step with a real read-back. Do not add an environment, a second deploy cycle, or a rehearsal to be safe.
- **Keep the proofs.** "Fastest" does not mean "unverified": every step still needs a real observation — a written row read back, a migration applied and visible in `supabase_migrations`, a deploy run that reaches green.
- **If a step is destructive to data that cannot be regenerated** (a purge, a drop, a backfill that overwrites), that is still an owner decision — fastest does not extend to irreversible deletion. Name it and stop (§0d).
- Do not cite "safety" as a reason to stage, and do not cite "speed" as a reason to skip a read-back.

## §0i — A "WIP" PR MUST BE OPENED AS A **DRAFT**. The refusal already exists; do not bypass it.

**Measured 2026-11-05:** `.mergify.yml` refuses drafts at two places (`- -draft` at lines 174 and 331) and `scripts/admin-merge.sh` refuses a draft **early, before any CI work** (`:646`, and `:650` warns that an unreadable `isDraft` once let the rail proceed). So the machinery to keep unreviewed work off the trunk **already exists at both layers**.

It failed once tonight because a brief said *"open a PR, unreviewed by design"* and **the PR was opened as a normal, mergeable PR** titled `⏸ WIP`. It merged 22 min later (#11066, `[WIP] fix(10520)` — 344 lines on `main`, no review).

**The rule, in one line:** if the work is deliberately unreviewed, **open the PR as a DRAFT** (`gh pr create --draft`, or `gh pr ready --undo`). A title that says WIP while the PR is mergeable is the defect — the word and the state must agree.

## §0j — ITERATE LOCALLY; PUSH **ONCE** PER ATTEMPT. A second push before the run concludes is the defect.

**Measured 2026-11-06 01:26–01:28Z:** three PR heads moved **inside 76 seconds** (`#11065` ba2058d09→93991b237, `#11104` 19a5d235d→cec2fd695, `#11105` cbd184875→7befb0f96), and two lanes carried **six push events each** (`land-ours`, `land-11063`). Every push cancels that PR's in-flight run, so the six required checks **never leave `pending`** — six PRs, six lanes, zero able to finish.

**The rule:**
1. **Fix everything you can see locally before pushing** — run the linter, the failing test, and the check you already know is red. A push is not a discovery tool.
   ⛔ **"The check you already know is red" includes the ones only a DIFF question can answer, and they are the cheapest of all.** The portability detector's per-PR form is seconds, it runs in `bash-suites-gate` step 5 on every PR, and it is the gate a lane is most likely to redden *while writing the test for its own fix* — measured on #4377: a `stat -c` production fix, then a second `stat -c` in the new test file written to validate it, refused `baseline=0 live=1` (a new rule in a new file, so no grandfathering could absorb it). **Run it before every push that touches a `.sh` file:**
   ```
   PORTABILITY_BASE_REF=origin/main bash scripts/check-portability-traps-changed.sh
   ```
   Green output is a conclusion (`✅ no NEW cross-platform traps`); a `❌` names the line and the portable replacement, and rc 2 is a REFUSAL — never read as clean. If CI is about to tell you something a 3-second local command would have told you first, that is the lane's defect, not CI's.
2. **Push once, then wait for the run.** If the run comes back red, fix it **offline**, then push again — that is a new attempt, and it is legitimate.
3. **Never push while a run for that PR is queued or running.** Read it first: a `pending` or `in_progress` required check means the answer is "wait", not "push again".
4. **Iterating in CI is the most expensive way to debug**: each cycle costs a full matrix and a queue position behind 32–87 other runs. The same fix locally costs seconds.
5. If a lane genuinely cannot reproduce a CI-only failure locally, **say that in the artifact** before pushing a second time — that is a legitimate reason, and it should be rare.

## §0k — ⭐ A CLEAN REVIEW AT AN **EARLIER** HEAD IS ENOUGH. Owner ruling, 2026-11-06.

> *"if we already did a review and the head moved, that's fine, just open it in my browser and I merge. Unless there's conflict, that's fine… we need to be using all the cell capacity we have to merge things and not be endlessly re-reviewing PRs that already got a clean review. when they get a clean review you open them in my chrome browser and i merge them."*

**The rule:**
1. **A clean review at ANY head of the PR counts** — the head moving afterwards does **not** void it. Do **not** spend a lane on `--check-carry`, a re-attest, or a delta re-review just because the head advanced.
2. **On a clean verdict the LANE's job is to hand over, not to perfect.** Report `READY-FOR-UI(#<pr> head=<live sha> reviewed-at=<sha> …)` and stop.
3. **The only thing that blocks a hand-over is a CONFLICT** (`mergeable=CONFLICTING` / `mergeStateStatus=DIRTY`) — the owner does not want to resolve those by hand.
4. **The orchestrator opens it in Chrome** (`osascript`: `make new window` → `set URL of active tab of front window`) and tells the owner; reading back `URL of every tab` is the confirmation.

WHY: PRs were pushed back into review cycles after clean verdicts and the review queue became the bottleneck for merges that were already safe. **The review's job is to make a merge safe, not to keep the head frozen.**

## §0l — ⛔ EPICS ARE NOT DISPATCHED. Their CHILDREN are. Owner ruling, 2026-11-06.

An epic (`#5087`, `#5090`, `#5095`, `#7949`, `#9567`, `#9664`, `#7879`, `#2281`, `#8486`) has a multi-week shape. **Dispatching a lane at an epic produces a partial artifact that then outlives its lane** — exactly how `#10976`'s executor sat on an unopened branch for a day.

**The rule:** dispatch the **child issue**, with a bounded acceptance and a red-first test. If a P0/P1 carrying no PR is itself an epic, pick a **child**; if no child exists, **file the child** first (`skills/issue-creation`), then dispatch it.

## §0m — ⛔ THE LOAD THRESHOLD WAS WRONG. Recalibrated 2026-11-06 by measurement.

The rule I had been applying — *"do not dispatch onto a cell above ~13 load"* — was **unmeasured folklore**, and it throttled the fleet for hours.

```
MEASURED (18:11Z): every cmux cell = **16 CPUs, 31 GB RAM**, 17–25 GB available
  c1 8.66 · c2 18.16 · c3 9.18 · c4 20.46 · c5 15.32      ← ALL under 2× CPU and all healthy
  the MAC by contrast: 10 CPUs, 32 GB, load **177**       ← this is the box that is actually saturated
```
**The corrected gate:** dispatch while **load < ~2 × nproc** (≈ **32** on a 16-CPU cell), **available RAM ≥ ~8 GB**, **free disk ≥ 20 GB**. Those are the numbers a 16-core box actually supports; 13 was ~0.8× CPU and refused capacity that existed.

**Corollary — the mac is not a compute box for this fleet.** At load 177 on 10 CPUs it should receive **no** lanes; the cells carry the work. Any future "capacity" claim must name the **nproc** it is comparing against, or it is not a measurement.

**OVERRIDES:** the earlier ~13-load ceiling in this file — it was set without measuring nproc and it cost throughput; 2× nproc is the measured, defensible line.

## §0n — ⭐ ONE LANE PER REVIEW. No batching. Owner ruling, 2026-11-06.

> *"next time dispatch one lane per review so they do the full review+fix loop until clean review and then report, so it's faster."*

**The rule:**
1. **One PR per review lane.** Never a batch of 3–4. A batched lane does its PRs **sequentially**, so the wall-clock for the fourth PR is the sum of all four — which is the opposite of what the fleet is for.
2. **Each lane runs the full loop to a clean verdict**: review → fix → re-review (fresh context) → **until the reviewer returns `NO ISSUES FOUND`**, then report `READY-FOR-UI`. A lane that stops at "issues found" without a fix-and-re-review cycle is unfinished.
3. **Parallelism comes from the cells, not from a queue inside a lane.** With five cells at 37–63% of the measured CPU line there is room for one lane per PR.
4. **The only batching that survives** is a *single mechanical action repeated by one script* (e.g. recording several already-reviewed heads) — never a sequence of independent reviews.

## §0o — ⛔ BEFORE ANY HAND-OVER USE `git merge-tree`, NOT GITHUB'S `mergeable`. Measured 2026-11-06.

GitHub's `mergeable` field is **computed lazily and served from a cache**. In one evening it produced
**two false "ready" hand-overs** (`#11186`, `#11326`) — the owner opened each and found a conflict, while
my read had said `MERGEABLE`. Re-querying the single PR helped for one wave and then failed again on the
next, because every merge re-invalidates the cache.

**The definitive test is the merge itself, done locally on a cell:**

```bash
cd /home/cmux/tortoise
git fetch -q origin main
git fetch -q origin pull/<N>/head:refs/tmp/pr<N>
git merge-tree --write-tree origin/main refs/tmp/pr<N> >/tmp/mt.txt 2>&1; echo "exit=$?"
# exit 0  → NO textual conflict: safe to hand over
# exit != 0 → real conflict: dispatch a resolver, never hand over
```

**The rule:** a hand-over to the owner is gated on `merge-tree` exiting **0** at the head you name.
GitHub's `mergeable` may be quoted as *supporting* evidence, never as the gate.

**Why it matters more than it looks:** a false "ready" costs the owner a click, a context switch and the
credibility of every other hand-over that night. The instrument was cheap; the rule is one command.

## §0p — ⛔ ONE CELL, ONE PROCESS. `cmux vm exec` LOSES THE CHANNEL WHEN ONE CLIENT SWITCHES BETWEEN CLOUD VMs. Measured 2026-11-09.

**This section exists because it cost four consecutive beats of dispatching nothing**, and it is the
clearest case this session of an instrument answering its own question instead of mine.

```
04:13  loop over 5 VMs INSIDE ONE python process · `wait --wake` + 2 exec each  → 0 of 5 "unreachable"
04:16  c4 alone, ONE process, 8 rapid execs                                    → 8 of 8   (rc 0, 1.2 s)
04:17  c1, c2, c3, c5 — one `python3 one.py <vm>` PER CELL                     → 4 of 4
```

The command was identical every time. **Only the client's process shape changed.** So:

- **A loop over cells in one process reports cells as dead that are perfectly alive.** Whatever the
  client does when it re-targets a cloud VM mid-process (session/connection reuse) is the defect —
  the box is not.
- **`cmux vm wait --wake` returns `"is ready (running)"` from the CONTROL PLANE and proves NOTHING
  about the guest.** It reported `ready` for all five boxes at 04:13 in the very same loop where
  every `exec` afterwards failed. Do not read a `ready` status as a wake, and do not read it as a
  guest measurement.
- **A single success does not establish recovery, and a single timeout does not establish an
  outage.** Two agents held opposite verdicts about the same fleet, both from real samples, because
  the underlying state is *per-call*, not *per-box*.

**The rule:** drive every cell from its own process. `python3 /tmp/celldisp.py <vm> <lane> <brief>`
does the push + launch + process verification for one box; invoke it once per cell, sequentially,
from the orchestrator's shell. Never `for vm in ...` around a `cmux vm exec`.

**And the general form, which is the part worth remembering:** when a *fleet* of identical resources
reads as uniformly broken, suspect the accessor before the fleet. Five boxes do not all fail the
same way at the same second for five different reasons — but one client can.

**Probe that answers the real question** (`/tmp/one.py`): load, free disk, free RAM, `pi` count and
lane count, from a single-cell invocation, with `ps -eo args | grep "[l]ane-loop"` (bracket trick —
`pgrep -f` matches your own command line, reproduced again at 04:19 when a launcher's own `sh -c`
matched its own pattern and reported two false PIDs).

### §0o addendum — ⛔ `mergeStateStatus: DIRTY` IS A CACHE TOO. Measured 2026-11-09, and it cost a re-review.

§0o said *"`mergeable` is a cache; `mergeStateStatus` is the gate."* **The second half is also false.**

GitHub recomputes mergeability **lazily**. In the window after `main` moves, a PR reports
`mergeStateStatus: DIRTY` while its tree merges cleanly. Two independent lanes proved it the same
afternoon, both by running the merge rather than trusting the field:

```
on #11523: "NOT DIRTY. The re-conflict the brief describes was already resolved and pushed…
            No new merge was needed or performed. Verified mergeable=MERGEABLE."
on #11584: "CONFLICT FILES: NONE. The merge was clean — no --ours/--theirs was needed…
            The DIRTY GitHub state was stale: the branch had already absorbed a recent origin/main."
```

**The cost is not just a wasted look.** A conflict crew acted on the phantom: it forward-merged
branches that did not need merging, which **moved their heads and invalidated their review
records** — turning two mergeable PRs into two PRs needing a full re-review. **A phantom conflict
produces real work and real evidence loss.**

**The rule, corrected:**

> **BOTH fields are caches. The only authority is `git merge-tree --write-tree origin/main <head>`.**
> Run it before believing a conflict exists, before dispatching a conflict crew, and before
> believing a PR is mergeable.

Corollary for orchestration: **never dispatch a conflict lane on a `DIRTY` reading alone** — the
reading is a lazy computation, and the fix (a forward merge) is a mutation that costs a head move.
Measure first; a conflict crew is a *response to a measured conflict*, not to a field.

## §0q — ⛔ THE RECORD IS THE LAST WRITE, BOUND TO THE HEAD THAT SURVIVES. (Corrected 2026-11-09 — the first version of this rule banned pushing, which was wrong.)

A review lane's verdict is bound to a **head sha**. A `git push` changes that sha, so the review the
lane just wrote describes a commit that is no longer the branch tip — and the attestation it records
is stale the moment it lands.

```
#11584  review comment posted:  "## Fresh-context review — PR #11584 @ 64bc27abf246…"
        head then moved to:      a5c260617613           ← the lane pushed. The review is void.
#11523  head moved  3d86d15d48 → 28c263fbf201           ← "correction to the commit message" push
```

Both lanes were being helpful. **Both turned a finished review into zero evidence**, and the queue
had to review the same PRs again.

**The rule:**
> **A review lane records `clean` or `NEEDS-FIX` at the head it was given, and pushes NOTHING.**
> A fix is a *separate* lane with one job; its output is a new head, which then gets its own review.

**Why the temptation is constant:** a reviewer that finds a one-line typo can fix it in ten seconds,
and it feels wasteful not to. But the fix costs a full re-review — and, in a queue where every PR is
BLOCKED on its record, it can cost the whole merge. **A finding written down is worth more than a
finding fixed by the reviewer**, because only the first one leaves an artifact the gate can read.

**Corollary — the ordering that works:** `fix lane → push → (head settles) → review lane → record`.
Never `review lane → push → record`.


### Correction, same day, owner challenge: "why are they forbidden to push?"

They are not, and they should not be. **The first version of §0q forbade the push. That was over-correction:** it
banned a capability in order to protect an ordering invariant, and it made every reviewer that found a
one-line typo pay a whole extra lane.

**The evidence that killed it:** `#11523`'s lane pushed a commit-message correction (`3d86d15d48` →
`28c263fbf201`) **and then recorded at the new head** — and that is the record that came back `LIVE clean` and
merged. Pushing did not break the attestation. **Recording before the final push is what breaks it.**

**The rule, correctly stated:**

> **The record is the LAST write. It must be bound to the head that survives all your edits.**
> Push as much as the work needs; then re-read the head, review *that*, and record *that*. A push after
> recording means you record again — it does not mean you must not have pushed.

**Keep the verification, because it is what caught the real failures today:** read back
`~/.pi/agent/reviews/<owner>-<repo>-<pr>.json` and assert `head_sha` equals the head you reviewed and
`reviewed_at` is now. Three records went stale today; not one of them was caught by a policy — each was
caught by comparing the recorded sha to the live head.

**On reviewer independence (the separate concern, unchanged):** a reviewer that fixes substantive findings
is reviewing its own work. Prefer a separate fix lane for anything behavioural; a reviewer fixing a typo,
an import, or a commit message is fine and is faster. **That is a judgement about WHAT was fixed, not
about whether a push is allowed.**

## §0r — ⛔ THE CELL LOAD GATE WAS FAR TOO CONSERVATIVE. Owner ruling, 2026-11-10.

> *"we can likely dispatch more than 5, we have 5 cells … remember that cell capacity is above the CPU
> count, like we dispatch in this local machine up to 10× CPU so up to 100 load. so the cells have plenty
> of room."*

**The measured facts, restated:** each cmux cell is **16 CPUs / ~31 GB RAM**. The gate I had been using —
*"do not dispatch above ~13 load"* — treated a 16-CPU box as if it saturated near its core count. **It does
not.** The owner dispatches on the local machine up to **10× CPU** (≈100 load on a 10-core box), and the cells
carry the same posture: **≈160 load is the practical ceiling, not 13.**

**What this changes:**
- **Capacity is not the reason to hold a dispatch.** For twelve hours I queued work behind "load 7–9 is too
  high" on boxes that were nowhere near their limit — and reported "the fleet is the constraint" while five
  boxes sat under-used. **That was wrong, and it cost throughput on the only night that mattered.**
- **The gate that IS real:** free **disk** (a box under ~20 GB fails writes, and that failure reads as a
  product bug — `#11566`), free **RAM** (OOM kills a lane mid-run and leaves no artifact), and **lane count
  per box** only insofar as each lane is a `pi` process with its own context budget.
- **A capacity PERMISSION is not a capacity MEASUREMENT** — but neither is a load number a refusal. Measure,
  then dispatch; do not refuse on a threshold that was never calibrated against this hardware.

**OVERRIDES:** the earlier "~2 × nproc (≈32 load)" ceiling in §0m, and the "~13 load" figure repeated in
every tracker brief — both were folklore that hardened into a gate. The owner's calibration is 10× CPU.
