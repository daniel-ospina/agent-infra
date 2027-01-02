---
title: "GitHub API rate limits — detection & fallback runbook (#143, #1988, #3429)"
type: engineering
domain: operations
doc_status: live
subjects.team: organisation-design-team
created: 2026-08-10
aboutSubjects: organisation-design-team
aboutObjects: agent-infra, issue-143, issue-1762, issue-1988, issue-2028, issue-2139, issue-2143, issue-2227, issue-2342, issue-3429, issue-3584, issue-3627, gh-rate-limits, gh-limit, gh-cred, github-app-installation
---

# GitHub API rate limits — detection & fallback runbook

Written after the 2026-08-10 issue audit (48 issue closes + heavy querying in one
session exhausted the GraphQL quota mid-flow). #143

⛔ **Corrected 2026-10-17 (agent-infra#1910): the section below that told you to read
`rate_limit` for the secondary limit was WRONG, and it is the mistake that reopened this
runbook's own incident.** `GET /rate_limit` reports the **primary** budget only; GitHub
documents that it **does not expose proximity to secondary limits**, and a secondary
refusal may carry no `retry-after` at all. A healthy `graphql.remaining` beside a refused
call is therefore the documented blind spot, not a contradiction — measured 2026-10-17
with `used: 541` of 5000 while every GraphQL call was refused.

**Two layers page this file, and they compose rather than compete.** The #1988 helper below
serialises *harness* traffic (one call in flight per box, bucket-named backoff, conditional REST);
the #1910 courtesy gate in `scripts/gh-shim/gh` paces *every* `gh` a pi session calls, bounds
concurrency per machine, and spaces call starts. A harness session resolves the #1988 shim first,
which resolves the next `gh` on PATH — including `gh-shim`, so the argv gate stays in the chain.
Where both pace, the cost of a mutating call is one extra `>= 1 s` gap. Neither layer supersedes
the other; changing one does not change the other's guarantee.

## A serialised call is SLOW, not ABSENT — the readers must say which (#2227)

Serialising per box is the correct remedy for the secondary limit, and it has a cost that is easy to
misread: **latency becomes a function of how many lanes the box is running.** Measured 2026-10-20 on
three cloud cells:

| lanes on box | `gh pr view` |
|---|---|
| 13 | **63.0 s** |
| 3 | 0.676 s |
| — | 0.091 s (raw `curl` to `api.github.com` — network and account fine) |

A reader whose timeout sits under that number does not bound the read, it **manufactures a false
absence** — the beat printed `queue_read=BLIND(14/14 unread)`, `merged_24h=?` and
`VERDICT=UNKNOWN (merge-rate read failed)` roughly hourly for data that was merely not served yet.

The rules that follow from it, and where they live:

- **The read budgets are derived from the measurement, never picked.** `objective.py`'s
  `QUEUE_READ_MAX_S` (100 s) is 1.6x the measured worst case; `merge-queue.py`'s
  `MERGE_RATE_TIMEOUT_S` (100 s) is the same. Changing either without the measurement is the same
  mistake in the other direction.
- **The reader CLIPS its cap to the caller's declared bound** (`OBJECTIVE_CALLER_BOUND_S`, set by
  `heartbeat-loop.sh` and `lane-scan-fallback.sh` as `run_bounded`/`bounded` arguments). The reader
  and the loop deploy separately (`heartbeat-loop.sh` is a declared, withheld farm entry, #1553), so
  a new reader under an old 90 s loop reads for 66 s and still PRINTS. A budget above the caller's
  kill is an inert bound: the process dies and writes no line at all.
- **A slow read is DATA and says so; a failed read says why.** `queue_read=SLOW(waited=63.1s)`
  carries real counts and no caveat; `queue_read=UNREADABLE(waited=100.4s, last_good=812s)` carries
  `what it tried`, the wait, and the AGE of the last good sample, and **no counts at all** (#1869
  still governs: a stale number never stands in for an unread one, and a stale value may be shown
  only labelled with its age — `merge-queue.py` prints `last_good_rate=` and still refuses a
  verdict).
- **`BLIND` keeps its narrow meaning** (the merge state never came back readable), so a word that
  covers "we waited 63 s and got an answer" cannot also cover "we never got an answer".
- Bounds that a busy box can exceed are not bounds: `lane-status.py` caps the WORK it walks
  (session files, pids, activity files) and reports `lane-status: SAMPLED …` when a cap bites.

## The controller bounds its own calls (agent-infra#2028)

The limit above is why the bound belongs at the call site, and the shell call sites had none. Measured
2026-10-18, twice:

- the `[res]` line's `gh api rate_limit` probe left a `gh` child alive for **2h 08m** with 0.01 s CPU
  and **no open sockets** — it never got as far as a response, so no HTTP-layer timeout could have
  helped — while the supervisor reported the controller `running` and its heartbeat was 2 h stale;
- `ps` showed **eight** `bash orch-loop.sh` processes aged from 23 minutes up to the **derived
  no-progress window** (`docs/ops/cost-config-policy.md` §2 is that figure's single source; it is not
  restated here, because that restatement is what the cost pin forbids), which was ONE controller plus
  its substitution subshells. **A subshell inherits argv**, so `pgrep -f orch-loop.sh` counts the loop
  plus every `$( … )` it is running: it is NOT a duplicate-controller check and killing the "surplus"
  kills in-flight work. For "how many controllers are there", read `.orch.lock`'s pid or count
  processes whose PARENT is the supervisor (#1856/#1859, `scripts/lib/fleet-inventory.sh`).

What the controller now does (`orch-loop.sh`, the `# BEGIN gh-bound` block):

| Knob | Default | Why that number |
|---|---|---|
| `GH_BOUND_S` | **120 s** | ~1.9x the 63.0 s serialised `gh pr view` measured on a 13-lane box above; a bound UNDER the measurement manufactures a false absence. Below one `CYC` (240 s), so no child outlives a cycle — per CHILD, that is; `GH_BOUND_TRIP` is what bounds a whole cycle. |
| `GH_BOUND_TRIP` | **3** | a per-call bound is not a CYCLE bound: the sweep reads every open PR (>= 2 calls each), so a window where EVERY call hangs costs `bound x 2 x open_prs`. Past the trip, the rest of that cycle fails fast with `rc=124` without spawning `gh` at all. |

- Every `gh` call in the cycle body runs through `gh_bounded`, which is `tb_timeout` from
  `scripts/lib/bounded.sh` (`timeout` -> `gtimeout` -> internal watchdog — macOS ships neither).
  A fired bound answers **124**, GNU `timeout`'s code, which every call site already treats as a
  failed read; the call is otherwise byte-for-byte transparent (same stdout, same stderr, same status),
  because several sites parse `--json` output and two merge `2>&1` before parsing.
- The trip counter is reset at the cycle top with a BUILTIN truncation (`:` + a redirect), never `rm`:
  that line sits above `fork_gate`, where a failed fork terminates the controller (#2293).
- **The internal watchdog's scratch dir is made ONCE, in the parent, and reaped on exit.** Nine of the
  block's sixteen call sites are captured (`x="$(gh_bounded …)"`), and on a host whose watchdog
  resolves to the internal one (macOS — no `timeout`, no `gtimeout`) `tb_bound_tmp` would run INSIDE
  that substitution's subshell: the assignment dies with the child, so no caller-level cleanup can see
  it. Measured at the pre-fix head: **one orphaned empty `bounded.XXXXXX` per captured call**, for the
  life of a process that outlives a month of cycles. That is the defect `bounded.sh` documents on
  `disk-reaper.sh`'s scratch, with the same fix (create it in the PARENT; every probe reuses it,
  because a subshell inherits the variable), and `gh_bound_cleanup` — called from the controller's
  `EXIT` trap — removes it. Hosts that resolved a real `timeout` make no scratch at all.
- **Each call is also `GH_LIMIT_NO_WAIT=1`**, set for that one child and then put back (set-ness
  included, so a caller's own value survives). The bound alone is not enough: the layer this `gh`
  resolves through (`gh-limit.py`) sleeps INSIDE the call — 60/120/240 s per refusal attempt, so a
  rate-limited call answers at ~420 s, plus up to a 600 s single-flight lock wait. A 120 s bound would
  kill it during the second wait, BEFORE `fail_loudly()` can print the RATE-LIMITED refusal, so the
  caller gets an empty body and a 124 instead of the limit it hit; `sweep_fail_kind` then reads `other`
  and the deferral is never armed. `NO_WAIT` is the repo's documented contract for a caller that owns
  its own bound (the eight heartbeat tools, `lander.sh`, `cloud-cell-supervisor.sh`): the layer records
  the limit and answers AT ONCE, and derives its own 5 s lock budget from it. What that closed is the
  multi-minute in-call sleep — and the pinned substitution it caused; the attempt is simply cheap now
  (and the deferral/cadence question is answered under the companion below, not here). This is
  #2028's fix-direction #2 ("never sleep inside a substitution").
  Companion: `sweep_defer_until_recorded` takes the layer's recorded `until=` window when a refusal
  carries no rate-limit headers. **Its scope, measured:** the layer's `marker_until` yields a real
  `reset` only for a `kind=primary` (or `retry-after`) refusal and `now+BASE_WAIT` for a
  `secondary`/`unclassified` one (`gh-limit.py:518`; `BASE_WAIT = cfg_secs("GH_LIMIT_BASE_WAIT", 60,
  60, 3600)` at `:216`, so that floor is 60 s only on a DEFAULT box) — and a **headers-less**
  `NO_WAIT` refusal is classified the latter, so on THAT path the record is the `now+BASE_WAIT`
  floor: on a default box the two coincide and the companion adds nothing, while with the knob raised
  the record is the WIDER window and the companion adopts it (`orch-loop.sh:4897-4898` keeps the
  larger; `sweep-quota.test.sh` grades both halves — the default coincidence and the raised-knob
  adoption). ⛔ **But the sweep's
  call site is not that path, and the cadence follows from the response, not the record.** The sweep
  passes `-i` (`orch-loop.sh:5841`, the sweep's own `gh_bounded api --paginate -i`), which is why the
  layer's own `classify()` sees no headers
  (`gh-limit.py:1466-1470` refuses `-i`/`--paginate`, `run_attempt` returns `{}`); the layer still
  writes the child's FRAMED stdout through on a refusal (`gh-limit.py:5195-5212`, write at `:5211`),
  so `SWEEP_RAW` — what the caller reads — carries the status line and the full header block.
  Measured 2026-11-09: `gh api --paginate -i` on a non-2xx emits `HTTP/2.0 422 …` plus
  `X-Ratelimit-Reset` on **stdout**. So `sweep_defer_until_recorded` returns from its HEADER arm
  first (`orch-loop.sh:4893-4896`) and never reads the record: on a real refused request the
  deferral is that response's `x-ratelimit-reset` / `retry-after`, floored at the sweep's OWN 60 s
  (`orch-loop.sh:4802-4814` — both bounds are literals in `sweep_defer_until`, NOT the layer's
  operator-configurable `GH_LIMIT_BASE_WAIT` at `gh-limit.py:216`, so raising that knob does not
  move this floor) and held to the sweep's own 1 h ceiling — **not** a once-a-minute retry.
  **The record branch is narrower than it looks, and its own reachability is part of the claim:**
  the call site defers ONLY on a failure `sweep_fail_kind` classifies `rate-limit`
  (`orch-loop.sh:5893`, `:4778-4796`), so the shape that can reach it is a `rate-limit` refusal
  whose response carried no reset — `x-ratelimit-remaining: 0` with no `x-ratelimit-reset`, or a
  stderr-phrase-only refusal with an empty `raw`. A timeout or a no-response failure is classified
  `network` and defers NOTHING (the `else` branch at `:5899` logs the failure and writes no
  deferral at all). Where the record branch does fire, it pays only if the last recorded **core**
  observation was a `primary`/`retry-after` refusal from a different core call that did reach the
  headers.
  **Operational residual, stated rather than overstated — and it is the opposite of "once a minute":**
  because a header always wins (`orch-loop.sh:4887-4889`), a **secondary** refusal's
  `x-ratelimit-reset` is adopted as the sweep's deferral. That is the exact shape #2137 refuses
  INSIDE the layer (`gh-limit.py:3498-3500`: "a reset read beside a secondary/unclassified refusal is
  not a recovery time … Adopting it produced the full-window block this change removes") — so the
  caller can park a cell for up to 1 h on a window the layer would have floored at its own
  `now+BASE_WAIT` (60 s on a default box, `GH_LIMIT_BASE_WAIT`). A cell that
  has not swept in 40 minutes is behaving as written, not wedged.
- A `GH_BOUND_S`/`GH_BOUND_TRIP` that does not parse falls back LOUDLY. `tb_timeout` answers 125 for a
  non-integer bound, so an unvalidated typo would make every `gh` call fail and take the controller dark.
- No usable `bounded.sh` is DEGRADED, DISCLOSED and not a refusal to start (the #2320 stance): each
  cycle logs it and `state/gh-bound` records it for a reader. **"No usable" is three cases**, and the
  third is the one that used to slip through: the library is missing; it defines no `tb_timeout`; or
  `TB_TIMEOUT_KIND=invalid` because an operator's `TB_TIMEOUT_BIN` pin is not executable. That third
  case satisfied the old presence check, so the block announced "bounded" and DELETED `state/gh-bound`
  while `tb_timeout` exec'd the nonexistent pin — rc=127 on every call, a fully dark controller whose
  own state file said it was fine. It is now DEGRADED, named with its remedy
  (`TB_TIMEOUT_FORCE_INTERNAL=1` works), and recorded. `bounded.sh` asks callers to REFUSE instead
  (`disk-reaper.sh` exits 3); this file keeps its own stance — a controller that cannot start is the
  worse outage — but it does not claim a bound it does not have.
- Graded by `scripts/orchestrator-harness/gh-bound.test.sh`, whose structural assertion reddens if a
  NEW **shell** `gh` command position bypasses the bound. **What it decides, and how:** a `)` closes a
  `case` PATTERN list wherever it appears — the grammar is newline-agnostic (`case word in
  [ [(] pattern [| pattern ]...) command-list ;;]... esac`) — so an expression anchored on a *line's
  first token* sees only one of the two layouts, and left the one-line
  `case … in pat) gh api … ;; esac` (the form `orch-loop.sh` itself writes on 88 lines) unscanned
  (review rounds 2 and 3). The scan therefore accepts `)` at any offset, and blanks LITERAL text
  first: quote removal runs before a command is executed, so a `)` inside a literal is never a
  command position. Quoting is modelled in full — `'…'`, `"…"`, ANSI-C `$'…'`, and the ESCAPE
  CHARACTER, which is a quoting mechanism in its own right (GNU Bash manual §3.1.2) — so `\` escapes
  in unquoted code too. Round 6: it was modelled only INSIDE double quotes, and
  `echo it\'s; gh api …` is VALID bash, yet the escaped apostrophe opened a single-quote span and
  blanked the rest of the line — an under-report that could ship while the comment beside it ruled
  that channel out as a syntax error.
  ⛔ **But a `$( … )` substitution inside double quotes does run** — it IS a command
  position, and blanking a double-quoted span wholesale blinded the scan to the repo's dominant
  capture idiom `x="$(gh api …)"` (9 of the block's 16 call sites are captured, named at
  `orch-loop.sh:519`, and the pre-fix line this block documents at `:4910`) — review round 4. A
  command also follows a shell KEYWORD or a wrapper word, not only a line start, `;`, `|` or `)`: the
  `while`/`until` loop heads and the `time`/`exec` wrappers are command positions too (round 5 —
  `until` and `time` were unmodelled while `while` was), so the alternation's group carries all four.
  The stripper keeps the code inside
  `$( … )` and blanks only the literal around it, so the quoted and unquoted spellings of one call are
  seen alike. All of it is graded by ONE fixture, so each is a pinned property rather than prose.
  Every LOAD-BEARING alternative in the scan's group has its OWN row, and each of these MUST red:
  the multi-line arm, the one-line `case`, the `while`/`until` loop heads, the other keyword heads
  (`if`, `then`, `!`, `do`, `else`), the `time`/`exec` wrappers, the `{`/`|`/`&`/`(` anchors, a
  `command`-prefixed call behind `;` (`; command gh api …`), `x="$(gh api …)"` (incl. the
  `orch-loop.sh:4910` shape), and an ASSIGNMENT-PREFIXED call (`X=1 gh api …` — bash's grammar
  admits `[assignment]… command`, so the command word there is a real command position with no
  `)`/`|`/keyword anchor). The two alternatives that are NOT row-pinned are measured TRUE
  redundancies, not assumed: `elif` (the group is not word-anchored, so `if` matches its tail) and
  the `$\(` alternative (the `(` in the anchor class matches the same character) — deleting
  either leaves the suite GREEN *and* the scan still catches the line. An already-bounded arm, its
  assignment-prefixed spelling (`X=1 gh_bounded api …`), `pattern="a) gh api"` (and its SINGLE-quoted
  spelling `pattern='a) gh api'`), a literal `) gh` in
  prose, and an already-bounded capture MUST NOT. What is
  still out of its reach is a call hidden behind a variable, in `eval`, inside a python heredoc, in a
  BACKTICK substitution (the alternation anchors on `$(`,
  not on a backtick), or behind a WRAPPER WORD the group does not carry — that last one including a
  wrapper word BEFORE an assignment (`env GH_TOKEN=x gh api …`), which the assignment anchor cannot
  reach because the wrapper is the command word. Of the wrapper words it
  carries only `time` and `exec` — its other members are the keywords `if`/`then`/`elif`/`while`/
  `until`/`!`/`do`/`else` — so `env`, `nice`, `timeout`, `xargs`, `nohup` and `stdbuf` are unmodelled
  whether or not an assignment follows (`env gh api …` and `env GH_TOKEN=x gh api …` are equally
  invisible; measured). `sudo` is the sole exception, and it errs CLOSED: the group is not
  word-anchored, so its `do` alternative matches the tail of `sudo ` and `sudo gh api …` REDS — a
  false positive at worst, never a silent pass (measured). No such site exists today
  (independently re-derived over the file: every remaining `gh` is a string literal, the
  `command gh` pass-through, or the `tb_timeout … gh` argv
  inside `gh_bounded`), so this is a stated limit, not a live bypass.

The other half of that report — "a heartbeat-age assertion that fails the cell rather than waiting to be
noticed" — already exists and is not part of this change: `watchdog-loop.sh` reports `WEDGED` ("pid is
alive but the heartbeat is Ns old"), and `cloud-cell-doctor.sh` reports `CONTROLLER STALE`. **Both read
the heartbeat AGE, which is the only signal that distinguishes a wedged controller from a working one —
`launchctl print` / a live pid cannot.**

## The layer that owns this now (#1988)

Every harness `gh` call goes through **one** helper, `scripts/orchestrator-harness/gh-limit.py`,
reached from two entry points: the REST adapter (`gh-rest/gh`, first on the daemon PATH and, since
#2039, first on the cell's controller PATH too) and the cell wrapper (`gh-limit/gh`, **second** on
that controller PATH — behind the adapter, which routes every call through this same helper). It
implements GitHub's own documented policy, so this file does not restate the numbers — it names
where to look.

The review-enforcer prepends `gh-limit → gh-shim` in Pi lanes. On a deployment with a compatible
sibling REST adapter, the wrapper sends supported JSON PR lists and PR or issue views to that
adapter before taking the quota lock. Each translated PR list requests a single REST page through
the same quota helper. Mutations and reads that need the native CLI's formatting, filters or
fields continue through the wrapper and argv guard. That path also serves deployments whose
sibling REST adapter predates support for lane reads.

| Behaviour | Where |
|---|---|
| ONE `gh` call in flight per box (`flock` on `$GH_LIMIT_DIR/gh.lock`) — including the `/rate_limit` probe, which runs while the caller is in backoff | `acquire_lock` |
| **Identical concurrent READS share ONE load** (`#2243`): the key is the normalised request (host + credential digest + cwd repo pin + endpoint + argv), a waiter shares the leader's result **or its failure** under a **bounded** wait, and a waiter past the bound gets a distinct `busy` (exit **75**, holder's age on stderr) instead of an unbounded queue. A leader that died or overran is taken over, so no orphan claim survives | `single_flight` / `flight_key` / `flight_eligible` / `prune_flights` |
| **Never coalesced**: mutations (two merges are two merges), `auth` (its stdout is the credential) and `/rate_limit` (the pass's own meter) | `flight_eligible` |
| A previous answer may be served **while a refresh is in flight** — opt-in only (`GH_LIMIT_FLIGHT_STALE_SERVE=1`, off by default) and then the age goes on stderr; stale is never presented as current | `single_flight` (stale branch) |
| `retry-after`, then the bucket's `x-ratelimit-reset` when remaining is 0 **and the refusal is PRIMARY**, then **≥ 60 s doubling** with upward jitter; **4 attempts**, then fail loudly. A **secondary/unclassified** refusal never adopts a reset as its wait — the primary counter does not predict a secondary limit | `plan_wait` / `limit_kind` / `dispatch` |
| **The ACCOUNT's budget is partitioned, not the box's** (`#2137`): `5000 × safety ÷ declared fleet ÷ 60` per bucket per window, floored at 1 call/window, taken immediately before each send | `account_share` / `budget_gate` |
| **An UNCLASSIFIED refusal (`status=?`) is its own class** — treated like a secondary one (≥ 1 min, jittered, doubling) and recorded as `kind=unclassified`, because the bucket reset that used to be its only number is not a recovery time | `limit_kind` |
| **The block window is the classification's, not the reset's**, and it is revalidated before it is paid: one exempt `GET /rate_limit` above `GH_LIMIT_GATE_REVALIDATE_S`, `remaining > 0` ⇒ the marker is stale (annotated, age kept) ⇒ the call proceeds. A marker older than the window it recorded, or than `GH_LIMIT_MARKER_MAX_AGE`, blocks nothing | `marker_gate` / `marker_window` / `mark_marker_stale` |
| The failing **bucket** is named (`core` vs `graphql`) with its reset — never inferred from whichever counter looks healthy | `bucket_for` / `fail_loudly` |
| **≥ 1 s between mutative calls** (POST/PATCH/PUT/DELETE) | `pace_mutation` |
| Conditional REST for polling: ETag stored per URL (host + path + credential digest), `if-none-match` sent, a **304 replayed from cache** and charged nothing. The cached body is base64 (a 304 replay is byte-exact, binary included) and the cache is bounded in ENTRIES and BYTES (`GH_LIMIT_CACHE_MAX_ENTRIES` 500, `GH_LIMIT_CACHE_MAX_BYTES` 64 MiB) | `conditional_fetch` / `cache_put` / `prune_cache` |
| The shim stays FIRST on PATH even though every gh-calling harness script prepends `/opt/homebrew/bin:/usr/local/bin` | the `$O/gh-limit` / `$O/gh-rest` re-assert in the harness scripts that prepend and invoke `gh` |
| The heartbeat's tooling (`objective.py`, `merge-queue.py`, `beta-progress.py`, `ask-owner.py`, `turn-classify.py`, `turn-end.py`, `undelivered-answers.py`, `pr-doctor.py`) reaches the layer instead of a pinned real binary — **except `beta-progress.py`'s four PR-list REST reads, which go direct (see "A reader with its OWN REST second source" below and the matching residual)** | each resolver prefers `$O/gh-rest/gh` then `$O/gh-limit/gh` (`$O`-derived, never PATH); the five that HAVE a pinned candidate also hand it through as `GH_REST_REAL_GH`/`GH_LIMIT_REAL_GH` (see the residual below for the three that never pinned). Was nine/six until agent-infra#1874 retired `retired/queue-dispatch.py` — a retired tool is not in the beat, so it is not counted here |
### A reader with its OWN REST second source (#2139)

`beta-progress.py` (the heartbeat's DELIVERY line) reads all four PR lists with `gh pr list --json`
— the TRACKER's open/merged pair, and the same pair for each repo a fix lands in (`FIX_REPOS`,
agent-infra#3457; the fix-repo rows feed the P0/P1 gap count only and never the headline number).
Where a box has the REST adapter (`$O/gh-rest`, #1959) the OPEN read is already served over REST —
`number,title,headRefName` are all in its `PR_FIELDS` — but **`mergedAt` is not**, so the MERGED
read delegates to the real `gh`, i.e. GraphQL. On the cells there is no `$O/gh-rest` (#1978), so
all four reads are GraphQL. Under fleet concurrency a SECONDARY-limit refusal then took the line out
entirely (`DELIVERY: unavailable (metrics read failed)`) while `core` read 1599/5000 and a single
REST call answered in 0.43 s — the fleet lost its own progress measurement while a readable source
existed. That reader therefore keeps a REST fallback of its own (`_rest_prs`), and the rules it
follows are the reusable ones:

* **Same source or no metric — enforced for the TRACKER pair.** If EITHER tracker GraphQL list
  fails, BOTH are re-read over REST. The reason is the SURVIVOR, not a difference: a refusal is
  evidence the box is under limit pressure, so the list that answered may itself be degraded, and
  `covered()` walks `openpr + merged + fix_prs` together — a degraded half makes `covered()`
  report a gap (or a cover) that the other source would not. `open_prs` and `merged_today` each
  read ONE list, so the pair is re-read together to keep one snapshot of a two-number metric. The
  fix-repo lists (#3457) are read and fall back per `(repo, state)` (`_repo_prs`) and are
  deliberately NOT re-read as a pair, which is a TRADE and not a claim of equivalence: a per-state
  fallback keeps the line alive when only one window is refused, at the cost of a possible
  MIXED-SOURCE pair — GraphQL open beside REST merged — which can hide a cover if the refused
  window would have contained it. Accepted because the alternative is losing the whole DELIVERY
  line (the tracker's rule was written when losing the line was the measured failure, #2139), and
  because a REFUSED read still returns `None` so the whole line reads `unavailable`, never a short
  list — except the one `_rest_prs` mid-read-removal path described below, which applies to
  fix-repo reads too and is stated there as the fallback's only under-counting path. The GraphQL
  arm is accepted as answered: `_repo_prs` shape-gates it (list, per-row types) but cannot certify
  it complete — the same trust the tracker pair extends to a list that answers.
* **`limit` bounds ROWS READ, not rows returned.** The loop advances on the rows it FETCHED, so it
  spends the same row budget `gh pr list --limit` spent. In the closed window those rows are then
  filtered to merges, so the merged list holds the merges among the `limit` most-recently-updated
  **closed** PRs and is SHORTER than `limit` when some were closed without merging (measured:
  396/400). This is the bound, not a short read — and it is why the REST read is not
  interchangeable with `gh pr list --state merged --limit 400`. Filling the window with merges
  instead would cost an UNBOUNDED number of requests against the very bucket this fallback exists
  because we are rationing, so the row bound is the deliberate trade: `merged_today` stays exact
  while a day's merges (plus the abandoned rows updated beside them) fit inside it.
* **`state=closed` is not `state=merged`.** REST's closed window carries PRs closed WITHOUT
  merging; only rows with a non-null `merged_at` may count toward `merged_today`.
* **The window is paged, `per_page` never shrinks, and a window that MOVED is refused.** REST
  caps `per_page` at 100, so the
  500/400 windows are `ceil(limit/100)` requests. A page that cannot be read — or the four lists
  spending their shared 30 s budget — refuses the WHOLE read instead of returning a short list: a
  silently short window under-counts `merged_today`, which is the one error a fallback must not
  add. `per_page` stays 100 on every page because GitHub derives a request's offset from THAT
  request's `per_page`, so a shrunk final page re-reads an earlier range and leaves a hole; the
  final page is trimmed after it arrives. `updated desc` is a LIVE order read by offset, so a PR
  updated between two requests jumps to offset 0 — INSIDE the page already read — and every row
  below it shifts down by one. One event, two symptoms: the row that sat at the END of the page
  just read is pushed across the boundary and returned a SECOND time, while the mover itself is
  behind the cursor and returned by NO page, so the just-merged PR is precisely what goes missing
  (measured with the shipped loop: #150 bumped after page 1 → `100` repeated, `150` never
  returned; end-to-end, one merge landing mid-read left `merged_today` at 0 where the truth was
  1). Keeping the window would hide the missing row, so a repeat — which can only arise from the
  list changing mid-read — abandons that ATTEMPT; the read is retried **once**, and a second
  repeat REFUSES the whole read (`None` → `unavailable`). The retry exists because on a box
  running ~17 concurrent `gh` clients most movers are churn that has settled by the time the page
  set is re-read, so without it the fallback would spend its requests and still lose the line. It
  is bounded and stated: at most ONE extra page-set (`ceil(limit/100)` requests), spent only on a
  path that was going to print `unavailable` anyway, out of the SAME shared 30 s budget — and a
  retry can never turn two DIFFERENT windows into a number, because a repeat on the second attempt
  refuses. A reorder that leaves
  the identity at every later offset unchanged — a same-second tie-break swap inside one page —
  produces no repeat and costs nothing; anything whose effect crosses a request boundary either
  repeats (an update) or is the removal case below.
  **The detector is one-way, and that is a stated residual:** a row that LEAVES the list mid-read
  (a PR reopened or deleted) shifts every later row UP, nothing repeats, and the row that should
  sit at each later offset is skipped — measured: 250 closed rows with #101 merged today, #5
  reopened after page 1 → the window came back with #101 ABSENT and `merged_today` 0 where the
  truth was 1. Offset paging cannot see that from the rows alone. The successor detector is the
  collection total from the `Link: rel="last"` header compared across the read (an insertion and
  a removal both change it; a pure update does not); it is NOT implemented, so a mid-read removal
  can leave this window short by one row per removal — rare (a reopen inside a ~2 s read), and the
  one path where the fallback under-counts instead of refusing. The window is the 400
  most-recently-updated **closed**
  PRs and unmerged rows are dropped after it is read, so today's updated closed PRs — not today's
  merges alone — must fit in 400 for `merged_today` to be exact. That is a stated bound, not a
  promise.
* **It goes direct (urllib + the token), NOT through the layer — a deliberate, costed trade-off.**
  The layer cannot serve `mergedAt` at all (a `PR_FIELDS` change is its own follow-up), and it does
  not help the cells, which have no adapter; a fallback that queues behind the refusing path is not
  a fallback. The cost is named in the residual below: no single-flight, no ETag/304 replay, and no
  entry in `last-limit`. The token is read from `GH_TOKEN`/`GITHUB_TOKEN`, else the `oauth_token`
  of the **`github.com:` block** in `${GH_CONFIG_DIR:-~/.config/gh}/hosts.yml` (a `hosts.yml` that
  lists another host first must not donate that host's token — it answers 401 against
  `api.github.com`; nor may a token nested under a per-account `users:` map, whose entries belong
  to other accounts and are skipped by depth. The block's own `oauth_token` is what gh itself
  uses — switching accounts moves the active user's token UP to block level — so a config with
  both a `users:` map and a block-level token still answers with the ACTIVE account. With no
  block-level token the fall-through splits in two, and the halves are NOT the same outcome: a
  KEYRING-BACKED config is answered the ACTIVE account by `gh auth token` (an OFFLINE lookup the
  layer does not count as a request), while a file whose tokens are ALL nested under `users:` is
  answered NOTHING (measured, gh 2.102.0: `no oauth token found for github.com`, empty stdout) —
  `_token()` then returns `""` and the read refuses `unavailable`, which is the correct outcome
  rather than a regression). The token is never logged — pinned
  at the finder as well as the transport, since a `print()` inside `_token()` is upstream of the
  value the rest of the file sees — and a box with no credential at all refuses (`unavailable`)
  rather than reading anonymously.

**Not covered by this fallback, stated rather than assumed:** the two `gh issue list` reads (the
P0/P1 tiers) are still GraphQL, so where the adapter is absent a refusal there still takes the
whole line out — after the PR lists were paid for. `merge-queue.py`'s own `--state merged` read is
the same class and is what prints `VERDICT=UNKNOWN (merge-rate read failed)`; #2139 names both as
residuals so the next lane does not read this section as covering them.

Two properties worth knowing before you debug it:

* **A call is never quietened.** SUCCESS and non-limit FAILURE both replay the child's stdout and
  stderr byte for byte (a bare `gh api` body has no trailing newline, and it still has none through
  the layer). This matters most for `gh pr checks`, which prints its whole surface on stdout and
  signals the verdict with the exit code: dropping stdout on a failure would read as an EMPTY surface
  (`NOCHECKS`), i.e. a red PR that is never fixed. Retry
  announcements go to `$GH_LIMIT_DIR/events.log`; only a FINAL failure writes to stderr — callers
  such as `gh-rest/gh` merge stderr into stdout and then parse it.
* **A refused call is never reported as empty data.** The failure names the bucket and the reset,
  and it records itself in `$GH_LIMIT_DIR/last-limit`, which `orch-loop.sh` prints on its cycle line
  as `gh=rate_limited(bucket=graphql reset=<epoch> until=<epoch> <age>)` for 15 minutes — or as
  `gh=recovered(bucket=… <age>)` once a later call succeeded, so a limit that has been read past is
  not asserted as a current one. `until=` is the window this box actually honours (the classification's
  window); `reset=` is the bucket's own reset and stays on the line because readers exist, but a
  secondary/unclassified refusal retries in ~60 s while its reset sits far outside that window — the
  derived figure lives in `docs/ops/cost-config-policy.md` §2, and is not restated here — so only
  `until=` answers "how long is this box blocked". The failure text says `rate limit`, because that is
  the phrase
  `objective.py`'s transport markers turn into `VERDICT=GH-RATE-LIMITED`.
* **A shim's identity is its own sentinel line, not its helper's presence.** Both seed dirs can be
  on one PATH (`install.sh` + the cell supervisor), and a HALF-INSTALLED box (adapter seeded, helper
  missing) is exactly the fail-open state the shims exist for. Identifying a shim by `../gh-limit.py`
  erased the identity precisely then, so the two shims resolved into each other and the depth guard
  turned that into `127` for EVERY gh call on the box (reproduced). Each entry point now carries
  `harness-gh-shim-marker` and every resolver (both shell walks and `is_harness_shim`) reads it; the
  seeders also DELETE a layer the shipped harness no longer carries, rather than leaving it on PATH.
* **A shim that PATH resolves past is inert, and that had already happened.** Every gh-calling
  harness script starts with `export PATH=/opt/homebrew/bin:/usr/local/bin:$PATH`, which put the
  real `gh` ahead of the seeded shim on any box where gh lives in one of those dirs (on the Mac it
  does). The gh-calling scripts in `scripts/orchestrator-harness/` now re-assert the seeded dirs
  AFTER that prepend. The predicate is exact and asserted: **every `*.sh` in that directory that
  prepends those dirs and invokes `gh` carries BOTH stanzas (`$O/gh-limit` and `$O/gh-rest`), plus
  `nonblocking-dispatch.sh` — which calls no `gh` but spawns a whole worker session in-process, so
  its PATH becomes the worker's; `gh-limit.test.sh` names the file and the missing stanza if one
  does not. A script written outside that directory is not covered by the check. Two paths
  cover the common callers without it: the Mac adapter resolves the layer for every call it serves,
  and the heartbeat's telemetry tools (`objective.py`, `merge-queue.py`, `beta-progress.py`) prefer
  `$O/gh-rest/gh` then `$O/gh-limit/gh` over their pinned real binary —
  `gh-rest` first, matching every shell call site, because the adapter is what serves a GraphQL
  refusal over REST (#1959).

### Known residuals (declared, not papered over)

- **Cross-box concurrency is not serialised.** Boxes cannot see each other; the invariant is one
  call in flight *per box*.
- **Coalescing is per box, and only for requests that are identical RIGHT NOW** (`#2243`). Two lanes
  reading the same PR 10 s apart are two loads (the answer is not cached as current — only a flight
  still in progress is shared), and two boxes reading it are still two loads. What the layer removes
  is the *queued duplicate*: the measured 63 s `gh pr view` at 13 lane processes was ours, not
  GitHub's. `GH_LIMIT_FLIGHT=0` turns it off; `GH_LIMIT_FLIGHT_WAIT` (5 s, Nginx's
  `proxy_cache_lock_timeout` default) is the bound, `GH_LIMIT_FLIGHT_LEADER_MAX_AGE` (120 s,
  `proxy_cache_lock_age`) is when a stalled holder is taken over.
- **A `busy` outcome is a NOT-AN-ANSWER.** Exit **75** with `BUSY single-flight …` on stderr, naming
  the holder's pid and age. It is deliberately not a rate limit and carries no bucket, so a caller
  that classifies failures must retry it rather than record it as quota — and it never inherits the
  wait: the bound is the whole wait.
- **Cross-box BURST is not serialised — it is PARTITIONED (#2137).** Boxes cannot see each other, so
  the invariant is still one call in flight *per box*; what bounds the ACCOUNT is a declared share:
  GitHub's primary limit is **per account** (a PAT, an OAuth app and a GitHub App acting for one user
  all draw on the same 5,000/hr bucket), so a per-box budget is ~N times the account's. The layer
  divides that budget by a **declared fleet size** (`GH_LIMIT_ACCOUNT_FLEET_SIZE`, default 4) with a
  safety fraction (`GH_LIMIT_ACCOUNT_SAFETY`, 0.8) and paces this box at that share per window
  (`GH_LIMIT_ACCOUNT_WINDOW_S`, 60 s) — 5000 × 0.8 / 4 / 60 ≈ **16 graphql calls/min** at the
  defaults, whose share is floored at 1 so a conservative setting cannot brick a box. No cross-box
  messaging is needed, which is the point: a partition is testable and does not depend on an
  unreachable peer. What is *still* not bounded: a box whose declaration is wrong (too small a fleet
  ⇒ too generous a share), and **both `graphql` and `core`/REST are paced by default**
  (`GH_LIMIT_ACCOUNT_PARTITION_BUCKETS=graphql,core`). REST joined the default on 2026-11-03, when
  the earlier premise inverted and was measured: `core` at 0/5000 with every `gh run list` / `gh run
  view` refused, while `graphql` sat at 4973/5000 — the partitioned bucket was idle and the spent one
  was unbounded, because the rail's waits poll REST per lane. Set
  `GH_LIMIT_ACCOUNT_PARTITION_BUCKETS=graphql` to restore the old graphql-only pacing if you measure
  the opposite pressure.
- **A bounded caller proceeds OVER the partition.** `GH_LIMIT_NO_WAIT` callers (the heartbeat's eight
  telemetry tools) cannot be paced without outliving their own subprocess bound, so they take the
  slot check and proceed when it is exhausted, recording the overdraw in `events.log`. Pacing them
  would turn a rate-limit verdict into the timeout that NO_WAIT exists to prevent. The same applies
  to a caller that waited one window and lost the retake to a peer: it sends and records the
  overdraw rather than waiting a second window (which would multiply the in-call bound by the
  attempt count) or falling through silently.
  A caller that *can* wait, and whose next slot is further away than `GH_LIMIT_MAX_WAIT`, is refused
  **locally** instead: the layer prints the share it enforced on stderr, records `last-budget`, sends
  nothing, and exits **75** (`EX_TEMPFAIL`) — the same "retry later" code the give-up path uses, so a
  caller reading only the exit code cannot mistake a partition refusal for a success.
- **A marker blocks only within the window its CLASSIFICATION justifies, and only after
  revalidation (#2137).** `last-limit` now carries `kind=`, `until=` and `remaining=` beside the
  fields it always had. The layer's own gate waits at most `until` — never the bucket `reset=` for an
  `unclassified`/`secondary` refusal, because GitHub documents (and the fleet measured) that the
  primary counter does not predict a secondary limit — never when the marker is older than the window
  it recorded or older than `GH_LIMIT_MARKER_MAX_AGE` (900 s), and never for a `NO_WAIT` caller or a
  request-free command. Before a wait longer than `GH_LIMIT_GATE_REVALIDATE_S` (30 s) it spends one
  exempt `GET /rate_limit`: a bucket reporting headroom marks the marker stale (`stale=`,
  `reval_remaining=`) and the call proceeds — deliberately **not** `recovered=`, because the cycle
  token prints that field as `gh=recovered(…)` and the only honest source of it is a real request that
  succeeded; the exempt endpoint is measured to report 4999/5000 while every call is refused. A marker
  whose window is further away than `GH_LIMIT_MAX_WAIT` is not slept-then-ignored either: the gate
  declines, and the refusal itself (which fails fast) is the cheaper evidence. The annotation is
  written **only onto the record the gate actually read** — identity is `at=`+`bucket=`+`kind=` —
  because `record_limit` writes `last-limit` outside the box lock (a refusal must not queue behind a
  sleeping gate), so a concurrent client can replace the file in between; a blind `stale=` would then
  clear a fresh genuine refusal's window, and since the gate suppresses on `stale=` permanently the
  drop would be silent (fail-open). A replaced record is left alone and the event log says so.
  Residual: a reader
  OUTSIDE this helper that still blocks on `reset=` will over-block — `until=` is the field to read,
  and `reset=` is the bucket's own reset, not a block window.
- **A degraded state dir**: if `$GH_LIMIT_DIR`/`$XDG_CACHE_HOME` cannot be created, the fallback is
  a per-user temp dir (`${TMPDIR}/gh-limit-<uid>`), which still shares one lock between that user's
  processes and records the degradation in its own `events.log` — but the controller's heartbeat
  reads the *primary* path, so it will not see that box's `last-limit`.
- **The lock timeout** (`GH_LIMIT_LOCK_TIMEOUT`, 600 s) proceeds UNSERIALISED and says so in
  `events.log` — one slow gh call must not park a box's merge sweep for ever.
- **Interactive and streaming `gh`**: output is captured, so a human running `gh` in a harness
  session loses TTY rendering, and a long `--watch`-style command would buffer. The harness itself
  has no streaming call.
- **`--jq` replay uses the external `jq` binary** (gh vendors its own engine); when `jq` is absent
  the call is left unintercepted rather than served by us.
- **A layer that sleeps cannot outlive its caller, so a bounded caller gets no backoff.**
  `GH_LIMIT_NO_WAIT=1` makes the layer record the limit and return at once; EIGHT heartbeat tools set
  it (`objective.py`, `merge-queue.py`, `beta-progress.py`, `ask-owner.py`, `turn-classify.py`,
  `turn-end.py`, `undelivered-answers.py`, `pr-doctor.py`), because each one's own
  bound is a per-CALL timeout in the 60-420 s range (or a `run_bounded` step of 20-180 s) that is
  consumed by the layer's first documented wait of 60 s, or shared with every other call the step
  makes — the outcome is a timeout, and the box then reports `UNKNOWN`/`STALL` instead of the
  `RATE-LIMITED` verdict it can prove. (One of the eight — `pr-doctor.py` — is
  launched detached by `heartbeat-loop.sh` and reaped by its own lock, so its bound is per call,
  not per pass; the decision is the same. It was nine while `retired/queue-dispatch.py` was still part
  of the beat — retired in agent-infra#1874, so it is no longer a resolver here.) The shell call sites
  keep the waits: they have no
  subprocess bound of their own.
- **`beta-progress.py`'s REST fallback is OUTSIDE the layer (#2139).** Its four `/pulls`
  reads use urllib + the token directly, so they are not serialised by the box's single-flight
  lock, get no ETag/304 replay, and are invisible to `$GH_LIMIT_DIR/last-limit`. Deliberate: the
  adapter cannot serve `mergedAt` (`PR_FIELDS` omits it, so the merged read delegates to
  GraphQL), and the cells have no adapter at all. The read is bounded (ONE shared 30 s budget for
  all four lists — up to 18 pages — paged, refusing rather than truncating, and clamped to the
  read phase's own 60 s clock, `PHASE_BUDGET_S`, which is what keeps the phase's worst case from
  GROWING with `FIX_REPOS`) and it runs only after a GraphQL read already failed.
  Follow-up (#2143): model `mergedAt` in `PR_FIELDS` **and map `--state merged` to `state=closed`
  plus a non-null-`merged_at` filter** — the adapter forwards the state verbatim and REST has no
  `merged` state, so sending it as-is is a 4xx, not a list. That fixes `merge-queue.py`'s
  merge-rate read too.
- **The layer resolves the REAL gh by walking PATH.** A tool that has a pinned candidate hands it
  through as `GH_REST_REAL_GH`/`GH_LIMIT_REAL_GH` — `objective.py`, `merge-queue.py`,
  `beta-progress.py`, `ask-owner.py` and `pr-doctor.py` (via `objective.py`'s
  resolver) do — so #1872's pin survives for those. `turn-classify.py`, `turn-end.py` and
  `undelivered-answers.py` never had a pin: they resolve the layer through `$O`, and the layer then
  walks PATH. (A sixth, `retired/queue-dispatch.py`, did until agent-infra#1874 retired it — it is
  not part of the beat, so it is not counted.) On a box whose PATH puts a refusing wrapper first, any of these gets that wrapper
  (rc 126 at runtime, `os.access` notwithstanding). The pin is the mitigation, not a guarantee.
- **`ask-owner.py`'s bound equals the layer's whole budget.** Its per-call timeout is 420 s and the
  layer's full 4-attempt budget is up to 72+144+288 = 504 s (each wait is `base·2ⁿ` plus up to 20 %
  jitter, plus the requests); it resolves the layer from `$O` and sets
  `GH_LIMIT_NO_WAIT` like the other bounded readers, so a limited scan returns the loud refusal
  instead of being killed mid-backoff. Before #1988 it resolved `gh` with `shutil.which` only, which
  under the heartbeat's PATH never reached the layer at all.
- **`record_limit`/`record_recovery` are read-modify-write outside the attempt lock.** A concurrent
  success can rewrite a snapshot taken just before a limit landed, erasing one `last-limit` record;
  the next refused call writes it again. Small window, no effect on any call path.
- **`exec` ends the RETRY LOOP, not an in-flight request.** A caller's TERM kills the helper (so the
  backoff stops), but the child `gh` it already started finishes on its own — the kernel releases the
  lock at the helper's death, so for those seconds a request is in flight unaccounted for.
- **`GH_LIMIT_NO_WAIT` is set at import time, so it also reaches whoever imports these modules.** All
  of them are heartbeat steps, but the contract is "this process and its descendants", not "children
  only" — `pr-loop.py` imports `objective.py`, so it inherits the flag too.
- **The cache key carries `GH_HOST` as well as `--hostname`.** gh reads the host from the environment
  when the flag is absent, and keying on the flag alone let a 304 replay one host's body for another
  (reproduced).
- **A token the child reads from a keyring is not in the cache key.** The key carries the digest of
  whichever of `GH_TOKEN`, `GITHUB_TOKEN`, `GH_ENTERPRISE_TOKEN`, `GITHUB_ENTERPRISE_TOKEN` is set; a
  keyring-resolved token is invisible here, so two credentials that differ only by keyring could
  share an entry (same box, same user).
- **A `retry-after` below 1 s is floored to 1 s.** Taken verbatim, `retry-after: 0` produced four
  back-to-back requests with zero seconds waited — the burst secondary limits react to.
- **The knob floors are the requirements.** `BASE_WAIT` cannot go below 60 s, `MUTATION_GAP` below
  1 s, `LOCK_TIMEOUT` below 1 s: an environment that could set them to 0 would switch off the three
  guarantees the issue asks for while still looking clamped. Upper bounds are clamped too, and
  `nan`/`inf` fall back to the default.
- **The child `gh` has no timeout — at THIS layer.** A hung request holds the attempt lock for its
  whole duration; other callers wait up to `GH_LIMIT_LOCK_TIMEOUT` (600 s) — or
  `GH_LIMIT_NO_WAIT_LOCK_S` (5 s) when `GH_LIMIT_NO_WAIT=1` — then proceed UNSERIALISED with an
  `events.log` line. No timeout is imposed on the child here: a legitimate `gh` call's duration is
  not knowable at this layer. **The CALLER owns the bound, and the controller now takes it
  (agent-infra#2028)** — see §"The controller bounds its own calls" (above; and this section is the
  layer it passes through). A hung call with no caller-side bound is the 2h-08m wedge that section
  records.
- **The re-entrancy opt-out is silent.** A gh child that itself runs a harness script is not
  serialised (that would deadlock) and nothing is logged, so an ambient `GH_LIMIT_LOCK_HELD=1`
  would disable serialisation on that box without a trace. It is a documented seam, not a knob.
- **The mutation gap is enforced between SENDS, not between reservations.** The stamp is taken
  immediately BEFORE the child is spawned (so the measured send gap can be a spawn-latency hair under
  the gap — the guarantee is "no two mutative requests are started within 1 s", not "their sends are
  1 s apart"), re-checked under the attempt lock immediately before it, so a competing caller cannot
  compress two mutations below `GH_LIMIT_MUTATION_GAP`. The residual is a stamp from the FUTURE (a
  clock that stepped back), which is now IGNORED with an `events.log` line instead of honoured.
- **A limit that later recovered is reported as recovered, not as current.** `last-limit` gains
  `recovered=<epoch>` on the first success of THAT bucket after the limit (any call that actually
  REACHED THE API — `gh --version`, `gh help`, `gh completion` and `gh auth token` are offline and
  are deliberately not evidence; `bucket_for` labels them anyway, so the record can only be cleared
  by something that could have failed on the limit), and not only this process's own retry, and the cycle token prints
  `gh=recovered(bucket=… <age>)`; the 15-minute age bound still applies to both forms.

`$GH_LIMIT_DIR` defaults to `${XDG_CACHE_HOME:-~/.cache}/gh-limit`. Files you will find there:
`gh.lock`, `etag/`, `flights/` (one `<key>.leader` claim and one `<key>.json` last outcome per
in-flight request — `#2243`), `last-mutation`, `last-limit`, `last-budget`, `events.log`, and one
`budget-<bucket>` sliding window per partitioned bucket (newline-separated send timestamps, bounded
by the share; a stamp from the FUTURE is dropped, because a clock that stepped back is not permission
to refuse every call) plus `budget-<bucket>.over`, the window in which the over-share line was last
written — the overdraw is recorded ONCE per window per bucket rather than once per call, because a
~500-call NO_WAIT refresh against a 16-call share would otherwise fill `events.log` with its own
overdraw and evict every refusal and probe decision (that flood is a record-eating defect, not noise).
`last-budget` is written **only** by a LOCAL partition refusal and never into
`last-limit`: the heartbeat prints `last-limit` as `gh=rate_limited(…)`, and publishing our own
budget decision as GitHub's limit is the false attribution the local-refusal rule forbids.

Operator knobs (all optional): `GH_LIMIT_MAX_ATTEMPTS` (4 attempts in total), `GH_LIMIT_BASE_WAIT` (60 s),
`GH_LIMIT_MAX_WAIT` (300 s — a reset beyond this fails FAST so the caller's own deferral takes
over), `GH_LIMIT_LOCK_TIMEOUT` (600 s), `GH_LIMIT_MUTATION_GAP` (1 s),
`GH_LIMIT_CACHE_MAX_ENTRIES` (500), `GH_LIMIT_CACHE_MAX_BYTES` (67108864 — 64 MiB; the cache is
bounded in entries AND bytes, whichever binds first), `GH_LIMIT_CONDITIONAL=0` (disable the ETag
path), `GH_LIMIT_NO_WAIT=1` (never sleep in-process — set by callers that have their own bound) with
`GH_LIMIT_NO_WAIT_LOCK_S` (5 s — the lock budget under `NO_WAIT`, and the flight budget with it).
Coalescing (`#2243`): `GH_LIMIT_FLIGHT=0` (disable it), `GH_LIMIT_FLIGHT_WAIT` (5 s — Nginx's
`proxy_cache_lock_timeout` default; past it a waiter returns `busy` at exit 75),
`GH_LIMIT_FLIGHT_LEADER_MAX_AGE` (120 s — `proxy_cache_lock_age`; a holder older than this, or one
whose pid is gone, is taken over), `GH_LIMIT_FLIGHT_KEEP_S` (30 s — how long a finished outcome stays
on record), `GH_LIMIT_FLIGHT_STALE_SERVE=1` (serve a previous answer while a refresh is in flight,
WITH its age on stderr; off by default), `GH_LIMIT_FLIGHT_STALE_MAX_AGE` (30 s), and
`GH_LIMIT_FLIGHT_MAX_ENTRY` (4 MiB — a larger outcome is not shared; waiters take the key over).
`GH_LIMIT_ACCOUNT_FLEET_SIZE` (4 — the DECLARED number of boxes spending one account budget),
`GH_LIMIT_ACCOUNT_BUDGET_PER_HOUR` (5000 — GitHub's per-account, per-bucket primary limit),
`GH_LIMIT_ACCOUNT_SAFETY` (0.8 — headroom kept inside the share),
`GH_LIMIT_ACCOUNT_WINDOW_S` (60 s — the window the share is spent over),
`GH_LIMIT_ACCOUNT_PARTITION_BUCKETS` (`graphql,core` — which buckets are paced; `graphql` alone
restores the pre-2026-11-03 behaviour),
`GH_LIMIT_MARKER_MAX_AGE` (900 s — a marker older than this is not evidence about now) and
`GH_LIMIT_GATE_REVALIDATE_S` (30 s — the wait above which a marker is revalidated before it is paid).
The conditional-GET PASS CACHE has its own three: `GH_LIMIT_PASS_CACHE` (unset/`0` disables it; any
other value enables it — `refresh-candidates.sh` sets it for the sweep), `GH_LIMIT_PASS_CACHE_MAX_ENTRY`
(4 MiB — the largest single `--include` response it will keep) and `GH_LIMIT_PASS_CACHE_MAX_BYTES`
(64 MiB — the whole cache's budget); an entry over either bound is simply not cached.
`GH_LIMIT_PROBE_TIMEOUT` (20 s, clamped 1–120 — the bound on the exempt `/rate_limit` meter probe,
which runs while the BOX-WIDE LOCK is held; a timeout costs one window with no snapshot, never a
stalled box), `GH_LIMIT_BUDGET_TTL` (30 s — how long a snapshot is trusted), `GH_LIMIT_CORE_FLOOR`
(800 — the reserve; `--stats` prints which knob supplied it) and `GH_LIMIT_ESSENTIAL=1` (this read
cannot be deferred — set on the landing's own reads, per call; **never by a poll**).
Every knob
is range-clamped, and `nan`/`inf` fall back to the documented default rather than disabling a bound
(an `inf` lock timeout would be a hang, a `nan` wait a traceback).
`GH_LIMIT_NOW_CMD`/`GH_LIMIT_SLEEP_CMD` are the TEST seams for the fake clock — do not set them
in production. ⛔ The flight ledger deliberately does NOT use them: it measures a LIVE process's age
and an answer's age, and both are safety labels (a stale answer must never read as current), so a
knob must not be able to make one look like the other.

⛔ **Also corrected 2026-10-17 (agent-infra#1910): the section below that told you to read
`rate_limit` for the secondary limit was WRONG, and it is the mistake that reopened this
runbook's own incident.** `GET /rate_limit` reports the **primary** budget only; GitHub
documents that it **does not expose proximity to secondary limits**, and a secondary
refusal may carry no `retry-after` at all. A healthy `graphql.remaining` beside a refused
call is therefore the documented blind spot, not a contradiction — measured 2026-10-17
with `used: 541` of 5000 while every GraphQL call was refused.

## Two limits, different behavior

| Limit | Scope | Symptom |
|---|---|---|
| **Primary** | 5000 req/h (REST + GraphQL separate pools) | `rate limit exceeded`, `gh api rate_limit` shows `remaining: 0` |
| **Secondary** | **concurrency** — no more than ~100 requests in flight, **shared across REST and GraphQL and across every machine on the account**; also burst/abuse detection for writes | `API rate limit already exceeded for user ID ...` while the primary counter reads healthy; may carry `retry-after`, may not |

**The secondary limit is not a budget problem, so spending less is not the fix.** The
harness does not arrive too expensively — it arrives too **concurrently**, and then
retries *into* the burst (`3/3 attempts, identical`, which cannot succeed by
construction). The fix is pacing, and there are two facts that follow from it:

- **The fleet's concurrency cap is a shared resource.** The ceiling on parallelism is
  neither CPU, RAM nor disk, and it is not visible from any box. See the capacity section
  of `scripts/orchestrator-harness/README.md`.
- **`rate_limit` is not a health signal for it.** Do not poll it to decide whether to
  proceed. The authoritative signal is the gate's own in-flight count.

## The gate (do not work around it)

This is the LAST hop before the real binary, and it sits *below* the #1988 helper above rather than
replacing it: `gh-limit`/`gh-rest` apply the policy, then delegate the call through this shim, so a
mutating call passes both layers. ⛔ **Their limits do NOT simply "compound to the tighter one".**
The concurrency cap of 1 (that layer) makes this layer's cap of 2 redundant, and a single wait is
bounded by both — but the RETRY **multiplies**: this gate re-runs the whole command up to 3 times and
that layer up to 4, so one argv can execute up to 12 times, including a non-idempotent create or
comment. A caller that declared its own per-call bound suppresses this layer's sleep
(`GH_LIMIT_NO_WAIT=1` is honoured), which is why the two layers must agree on it. That is also why
the shim must not resolve a harness layer as "the real gh" — see `find_real_gh`.

⛔ **Nothing here writes to a successful call's stderr.** `gh-rest/gh` parses `2>&1` as JSON, so
pacing notes go to `~/.pi/agent/gh-gate/events.log` and are replayed to stderr only when the call
fails. If you are debugging pacing, read the log.

⛔ **A chain of shims is CUT at its third hop (#2304).** `find_real_gh` refuses *this file* by
device+inode, which cannot see a **copy** of the shim at another inode — and two copies reachable
from each other resolve to EACH OTHER, one `exec` per generation, each holding a gate slot. That is
not hypothetical: it measured **3,456 bash processes, load 74 on 4 vCPU**, then
`fork: Resource temporarily unavailable`, so nothing could be cleaned up from inside. The shim now
exports a generation counter (`AGENT_GH_SHIM_DEPTH`) to its child and **refuses the third
generation** with rc 127 and a message naming the two-copies precondition — three processes and one
broken `gh` call instead of a dead box. Two generations stay legal on purpose: the call a session
starts, plus the one its evidence verifier (or real `gh`'s own `git` credential helper) makes. If
you see that refusal, one box is running two copies — point every copy at ONE inode (a symlink),
or set `AGENT_GH_REAL=/usr/bin/gh`.

Every `gh` call that goes through the argv-level shim (`scripts/gh-shim/gh`, installed at
`~/.pi/agent/shims/gh`) is paced per machine:

- at most `AGENT_GH_GATE_MAX_INFLIGHT` (default **2**) `gh` processes in flight;
- at least `AGENT_GH_GATE_INTERVAL_MS` (default **250 ms**) between call starts;
- on a rate-limit refusal: honour `retry-after`, else wait `AGENT_GH_GATE_RETRY_BASE`
  (**60 s**), doubling per attempt, and write a **shared cooldown** so the other lanes on
  the box wait instead of walking into the same window. Never an immediate retry.
- ⛔ **a shared cooldown is re-derived before it is slept on, and the wait is bounded.** One
  exempt `GET /rate_limit` (`AGENT_GH_GATE_REVALIDATE`, default 1) may **lift** an open window
  when the read is positive about **every** bucket; a read that fails, times out or is
  unreadable **keeps** it. It can never lift a window a secondary refusal wrote
  (`secondary.window`) or one the server itself instructed (`retry-after.window`) — neither is
  visible to that read. The read is single-flighted box-wide, so a window never turns N blocked
  lanes into N concurrent requests. A bucket counts as **low** — the state in which a window stays
  credible and is honoured without discharge — under three conditions, and only these:
  `remaining <= 0` (exhausted), or at or below 10 % of its own `limit` (which is what catches a
  bucket sitting at 400/5000, and keeps the small `search` budget from making the gate inert), or
  `remaining` at or below `AGENT_GH_GATE_REVALIDATE_FLOOR` (default **100**) **and** at or below
  **half its own `limit`**. That second half of the floor condition is what keeps the floor from
  calling a healthy account low: a bucket carrying one request of headroom in a 101-request budget
  is not depleted, whatever floor value an operator — or a poisoned environment — supplies. The
  floor can therefore only ever CORROBORATE a window on a bucket that is genuinely more than half
  spent. The half-limit condition REPLACES the older `limit >= floor` test, which accepted a bucket
  with one request of headroom above the floor: `100/101` read as low at the documented default, so
  the discharge was inert exactly where it was most needed.
- **the wait itself has ONE budget**, `AGENT_GH_GATE_WAIT_BUDGET` (seconds, default **120** per
  `gh` call, not per attempt). Spent with a window still open, the call returns **`gh-contended`,
  exit 75** — a distinct verdict, so "I could not ask" never reads as "the answer is empty". A
  caller with its own bound sets `GH_LIMIT_NO_WAIT=1` and gets the refusal back at once; the
  cooldown is still written, so the box benefits.
- state lives in `~/.pi/agent/gh-gate` (`slots/`, `cooldown.*`, `secondary.window`,
  `retry-after.window`, `revalidate.lock`). A stale slot or a dead single-flight holder is reaped
  by PID, so a killed lane cannot wedge the fleet.
- **when the BUDGET is what refused**, the gate publishes it in one cheap read — no API call:

  ```bash
  cat "${AGENT_GH_GATE_DIR:-${HOME:-${TMPDIR:-/tmp}}/.pi/agent/gh-gate}/budget"
  GH-BUDGET(remaining=0, resets_at=2026-11-03T01:34:00Z)
  ```

  `remaining=0` means "this gate is admitting NO calls until `resets_at`", and it is written
  only for a PRIMARY-budget refusal — a secondary/concurrency refusal parks the box the same
  way but says nothing about the account's budget. **Compare `resets_at` before trusting it**:
  the line is removed on the next gated call that finds its window expired, so a box with no
  `gh` traffic can hold a stale one. If it is absent, the gate has not seen an exhausted budget.
  This is the read that tells quota exhaustion (`resets_at` in the future) from a product
  fault — do not diagnose a rail's exit 1 without it.

⚠️ **A caller that resolves the real `gh` by absolute path, or clears PATH, is not paced.**
The one that did deliberately for read-only queries was the retired
`scripts/orchestrator-harness/retired/queue-dispatch.py` (agent-infra#1874); no live caller does it
today. When you add such a caller, you are adding an unpaced `gh` — say so in the comment, as that
file does.

## Detect

```bash
# Primary budget only. A healthy reading does NOT mean the account is usable.
gh api rate_limit --jq '.resources | {core: .core, graphql: .graphql}'

# What the fleet is actually doing (the gate's own signal):
ls ~/.pi/agent/gh-gate/slots | wc -l          # slots HELD — a stale one is reaped by PID only on
                                              # the next admission, so this can slightly overstate
ls ~/.pi/agent/gh-gate/cooldown.* 2>/dev/null  # an active refusal window
tail -5 ~/.pi/agent/gh-gate/events.log         # what the gate did: paces, waits, fail-open notes
cat "${HOME:-${TMPDIR:-/tmp}}/.pi/agent/gh-gate-degraded.log"  # present only if the gate dir was
                                              # UNUSABLE: every call then ran UNGATED, and this is
                                              # the only place that fact is recorded (it cannot
                                              # live in the gate dir that is unusable). It is in
                                              # the user's own tree, not a predictable name in a
                                              # world-writable TMPDIR.
```

- `graphql.remaining: 0` → GraphQL **primary** pool exhausted; REST (`core`) is usually still fine.
- ⛔ **This counter LIES about its own headroom.** Measured 2026-10-17: `gh api rate_limit` reported
  `4999/5000` while EVERY GraphQL call was refused (`API rate limit already exceeded for user ID
  81560491`). The pools are separate, so a healthy number here is not evidence the GraphQL path
  works. That is why the limit layer names the bucket the FAILING CALL used instead of trusting
  this read (#1988, #1762), and why the gate's health signal is its own in-flight count (#1910).
- `429`, or `403` whose text names a rate limit / abuse detection → secondary. Wait: the shim
  already does. **Do not retry immediately, and do not retry in a loop** — that is what turns
  one refusal into a fleet-wide outage.
- A bare `403` with a permissions message is NOT a rate limit; the shim does not retry it (a
  mutating command must not run twice).

### When it is the merge rail refusing

`scripts/admin-merge.sh` classifies the same refusal: a rate-limited read or merge carries
`[rate_limited]` **beside** the tag it already had (`head_unreadable`,
`merged_precheck_unreadable`, `merge_unreadable`), so existing consumers of those tags keep
working. Do not read that tag as "the PR is unreadable" or "the token is wrong" — MEASURED
2026-10-17 on PR #1934: two rail runs surfaced a burst refusal as `head_unreadable` whose hint
said "check credentials, --repo, and the PR number", the credential was fine, and the operator's
next move was a raw REST merge — a bypass of the rail rather than of the limit. A
`[rate_limited]` refusal is **retryable**: re-run the rail once the window has cleared. The
shim's retries (above) run first and each re-send is bounded by
`AGENT_GH_GATE_MAX_ATTEMPTS` × the gh-limit layer's 4, so a call that exhausted both layers
means the window outlasted that budget.

## The other direction: an EMPTY `core` is served from GraphQL (2026-10-22)

⛔ **The section below is the GraphQL->REST direction. This one is its mirror, and it is the incident
that exhausted a budget in a single hour.**

MEASURED 2026-10-22 14:03Z, on one account, one identity (`daniel-ospina`), every lane and the merge
rail sharing it:

```
core    : 5000 used / 0 remaining,     resets in 12 min
graphql :  255 used / 4745 remaining
```

The REST pool was empty and the GraphQL pool was 95% free. Nothing could use it. `repo-authority.sh`
could not read branch protection, the rail fell back to `REQ_SOURCE=fallback`, every PR was refused
with "the merge contract is UNKNOWN", and `gh auth status` reported **"the token … is invalid"** —
three confident diagnoses, all wrong. A budget our own polling spent is indistinguishable, from inside
a lane, from GitHub being down; the layer's job is to say which one it is.

**Where it lives:** `scripts/orchestrator-harness/gh-limit.py` (the one helper both entry points call)
and `repo-authority.sh` for the reader that was lying.

### 1. Both budgets, at no cost on the hot path

`--budget` spends **one** `GET /rate_limit` — an endpoint that is **exempt from the primary limit**
(measured answering normally with `core` at 0) — and records both pools for `GH_LIMIT_BUDGET_TTL`
(30 s) in `$GH_LIMIT_DIR/budget.json`, under the single-flight lock like every other request. A
dispatcher about to fan out calls it once; every call it then makes reads the shared snapshot.

```bash
python3 scripts/orchestrator-harness/gh-limit.py --budget
# core=0/5000 resets_in=12m graphql=4745/5000 resets_in=22m
```

⛔ **The per-call path never probes.** The first draft read `/rate_limit` from every `core` call; that is
one extra request per call site per box, and it made the layer's cost depend on call frequency. The
layer now learns the budget from exactly two places that already had a reason to ask: the `--budget`
verb, and the refusal path's own `probe_rate_limit` (which now records *both* pools while it is there).
The durable `last-limit` record is the third, free, source — so the **first** refused `core` call on any
lane is the evidence every other lane fails over on, without a request of its own.

### 2. Fail over, only where the answer is EXACT

`graphql_plan()` maps a REST read to a GraphQL query with a **field-for-field REST body encoder**; the
caller's own `--jq` is then applied to that body exactly as it would be to a real one. Admission is
`conditional_plan`'s — a plain GET, one positional, no `--paginate`/`-i`/`-H`/`--template` — so a shape
the layer refuses to intercept can never be failed over either.

| REST read (core) | Served from GraphQL | Notes |
|---|---|---|
| `repos/{o}/{r}/pulls/{n}` | ✅ | state, draft, merged, mergeable, title, **body**, head.sha, head.ref, base.sha, base.ref, changed_files, additions, deletions, comments (count), created_at/updated_at/closed_at/merged_at, user, html_url |
| `repos/{o}/{r}/pulls/{n}/reviews` | ✅ | id, state, body, submitted_at, commit_id, user |
| `repos/{o}/{r}/issues/{n}/comments` | ✅ | id, body, created_at, html_url, user |
| `repos/{o}/{r}/branches/{b}/protection[/…]` | ❌ **no equivalent** | GraphQL has no branch-protection query. Refused with the named state. |
| `repos/{o}/{r}/commits/{sha}/check-runs`, `/status` | ❌ **deliberately absent** | `statusCheckRollup` mixes `CheckRun` and `StatusContext` nodes; a StatusContext has no `check_run` representation, so a synthesized list would silently drop legacy statuses — a red surface that reads green. Fail closed. |
| any mutation (merge, comment, PATCH) | ❌ never | There is no GraphQL equivalent that IS the same write. (`gh api` mutations are refused by name when `core` is empty; `gh pr merge` is GraphQL-bucketed by `bucket_for`, so it is not gated by the core rule at all — a pre-existing heuristic, stated here rather than implied.) |

⛔ **`merge_commit_sha` IS THE FIELD THAT MUST NOT BE REPRODUCED.** For an **unmerged** PR, REST
`merge_commit_sha` is the *tentative* test-merge commit and GraphQL's `mergeCommit` is **null** — the
merge rail's own header says so, and that is precisely why `admin-merge.sh` reads the REST object
instead of `gh pr view --json mergeCommit`. Serving that name from the GraphQL field made the merge ref
read `absent` for every open PR, and the rail then BLOCKS with *"no CI run has evaluated the merge of
this PR into its base"* — a fabricated CI diagnosis, for the whole empty-core window, on the very
merges the failover exists to keep alive. There is no faithful source, so the projection is refused
(tests `(g2)`), and the rail's read fails closed on the NAMED state instead of blaming CI.

⛔ **A `--jq` IS REQUIRED FOR A FAILOVER.** A raw body (no projection) carries no evidence about which
fields the caller will read, and the encoder is a **subset** of a REST pull object — the fleet's own
adapter (`gh-rest/gh`) projects `labels`, `assignees`, `mergeStateStatus`, so a labelled PR read back
as `[]` with rc 0. A read with no `--jq` is therefore refused by name on an empty core, never answered
from a partial body. Serving *a projection we can verify* is the contract; `field-for-field` describes
the listed fields, not the whole REST object.

⛔ **A `--jq` THAT NAMES A FIELD THE ENCODER DOES NOT PRODUCE IS NOT FAILED OVER.** `jq` prints `null`
for an absent field **and exits 0**, so a partly-reproduced body is not a near miss — it is an empty
answer with a success status. Measured in review of this change: `--jq .body` returned `null`/rc 0, and
`record-review.sh` reads `.body` precisely to tell "the GET failed" from "the body is empty" before it
PATCHes a PR description. `_projection_ok()` therefore admits a projection only when every name it
references is reproducible — **dotted, bracketed (`.["body"]`), and with no recursive descent (`..`) or
shape operator (`keys`, `to_entries`, `getpath`, `paths`, `map_values`, `tojson`)** whose output cannot
be shown to stay inside the body. Otherwise the read is **not** failed over, and with the pool empty it
is refused by name. Over-blocking costs a refusal that was coming anyway; under-blocking costs a
confident wrong answer.

⛔ **THE GATE IS A CLOSED GRAMMAR, NOT A LIST OF FORBIDDEN SPELLINGS — AND THAT IS THE LESSON OF FIVE
ROUNDS.** Each round closed one jq syntax that reached a field without appearing as a dotted path and
left the next one open: `.name` → `."name"` → `{name}` → `[.]`/`@json`/`tostring`/`length` →
`del(.body)` / `.title |= "x"` / `. + {state:.state}` (that last one emitted a 22-key SUBSET with rc 0
where REST answers 46 keys). A NEGATIVE rule is defeated by the next construct a helpful reader can
spell; a POSITIVE rule is not. The gate is now a parser over the shapes the fleet actually writes —
paths, array/object construction, strings with interpolations, parentheses, `//` with a literal,
`if <path> then <literal> else <literal> end` (what `atomic-land.sh` reads to turn `.merged` into
MERGED/OPEN, whose refusal made a LANDED PR read as still open for the whole confirmation wait), and the
`@tsv`/`@csv`/`@base64`/`tostring` filters **applied to a stage** — with three semantic rules on top:
every key must be one the encoder reproduces, walking THROUGH a container is allowed only into a name that
container actually carries (`.user.html_url` passed the flat allow-list and answered `null`, because
`user` reproduces only `login`), and a `[]` that ends an expression is refused (an iteration whose RESULT
is emitted is an identity read). Anything the parser cannot derive fails closed with the named state. A
false refusal costs one read that was going to be refused on an empty pool anyway; a false admission
costs a confident wrong answer with a success status.

**The low-water band is not exhaustion.** `CORE_LOW_WATER` (default 100) moves *reads* to GraphQL so
the tail of the pool is preserved for **writes** — writes are refused ONLY at `remaining == 0`, and no
`gh-core-exhausted` record is written while the pool still has headroom (including on the
failover-FAILURE path, where the honest name is `gh-graphql-unavailable`, not an empty core pool). A
band that refused writes would preserve a reserve no caller could spend, and would assert "EMPTY"
about a pool that is not.

**The FLOOR is where reads stop spending the reserve (#2342, 2026-10-23).** The band above was 100
requests — small enough that it was never reached before the pool was *gone*. Measured 2026-10-23
04:11Z: one identity (`daniel-ospina`) shared by the Mac, three cells and ~20 lanes read `core
remaining = 0` **at the same moment**, so every lane lost the ability to read or write GitHub at once.
The same night's brief recorded what the instruments then did with it: `PR states={None: 23}` followed
by "cancelled 0 of 69", ten autonomy rows reading `stalled` on boxes at load 3/8 with memory free, and
a `KeyError: 'data'` that turned a landing count into no number. **A failed read must never be
representable as a state**, and the pool is spent by POLLING in the last minutes of the window.

* **`GH_LIMIT_CORE_FLOOR` (default 800)** — below it a READ stops spending `core`. Where an EXACT
  GraphQL equivalent exists it fails over (unchanged, free to the caller); where none exists it is
  **refused by name** — `gh-core-floor remaining=<n> floor=<800> resets_in=<Nm>`, stdout EMPTY, no
  request spent — unless the caller declares that the work cannot proceed without it
  (`GH_LIMIT_ESSENTIAL=1`). The refusal asserts NOTHING about exhaustion (`remaining` is printed and
  `--health` stays `gh-ok`), and it records itself in `events.log`, because every rail caller passes
  `2>/dev/null` and a policy that leaves no trace is the "absence reported as a state" failure this
  whole change is about.
  * **A BLIND BOX MEASURES.** The floor can only act on a MEASURED `remaining`, and the only non-zero
    source of one is the shared `budget.json`. The `--budget` verb is not called by any harness
    script, so a core-only read with no snapshot and no durable record now spends **one exempt
    `/rate_limit` probe** (under the layer's own lock, re-reading the snapshot inside it, so a burst
    of lanes costs ONE probe) — otherwise the guard would be a gate that can never fire. A probe that
    fails is stamped and not retried inside the TTL. A core-only read whose validator is already
    cached is allowed the same single speculative conditional GET the empty-pool arm allows, so a
    free `304` is never refused as if it cost quota.
* **`GH_LIMIT_ESSENTIAL=1`** is the caller's declaration that the work *cannot proceed* without the
  read. ⛔ IT IS SET **PER CALL**, and there is exactly ONE in-tree declaration:
  `repo-authority.sh::required_checks` — the protection read, which has no exact GraphQL equivalent
  and gates every landing — as a command-scoped env assignment
  (`GH_LIMIT_ESSENTIAL=1 "$gh" api …/protection/required_status_checks`). Without it the floor would
  refuse the merge contract for the last minutes of every window, `REQ_SOURCE=fallback` would follow,
  and the rail would print "the merge contract is UNKNOWN" — the misdiagnosis this whole change exists
  to remove. **A poll is never essential**: if polling were, the reserve would be spent exactly the
  way the incident spent it.
  ⛔ **A SCRIPT-SCOPE `export` IS THE DEFECT, NOT A SHORTCUT** (#2342 review, P1). `admin-merge.sh`,
  `atomic-land.sh` and `record-review.sh` each carried one, and it exempted every `gh` in those
  scripts — including the `gh run list` FIRST-CHECKS wait this PR measures at 30 of 41 core calls
  (73 %) in one merge cycle, and `atomic-land.sh::check_count`'s two paginated `check-runs` reads per
  verify iteration (up to ~1,080 requests, more than the entire 800-request reserve). Their declarations
  were removed; `gh-core-failover.test.sh` pins both halves (no file-scope `export` anywhere in-tree,
  the per-call prefix still present). Note what the export did NOT buy a landing: `essential()` has one
  call site and it is on the NON-mutating arm, so a WRITE is never floor-refused either way — the
  export only spent the reserve.
* `GH_LIMIT_CORE_LOW_WATER` still works (the deployed cells and this runbook carried it before);
  `GH_LIMIT_CORE_FLOOR` is the same number under the name that says what it does, and it wins when
  both are set.
* **STATED CONSEQUENCE — during the band, landing SELECTION pauses.** The floor refuses the drain's own
  classification reads (`gh pr checks`, the REST PR listing) because they are core-only and unbounded
  per cycle — that per-candidate fan-out is exactly the spend this guard exists to stop (134 core
  requests per refresh pass; three boxes ≈ 6,030/h against a 5,000/h pool). A lane that is TOLD to
  land still can: the landing's own **write** is never floor-refused (`essential()` is consulted only
  on the non-mutating arm) and the ONE read it cannot do without declares itself per call
  (`repo-authority.sh::required_checks`), so the reserve is spent by the landing it was kept for.
  The rails' POLLS are deliberately floor-refusable — that spend is what the reserve protects
  against, and exempting it (as three script-scope exports used to) made the guard unable to fire on
  its own target. What stops during the band is the sweep picking NEW work, and the rail's polls are
  refused BY NAME (`gh-core-floor remaining=<n>`). That is a deliberate trade, not an oversight —
  and its cost is that the drain reads `wait`/`unreadable` for the last ~16 % of each window unless
  it names the reason. It does not yet:
  `orch-loop.sh`'s three classification reads send stderr to `2>/dev/null`, so a `gh-core-floor`
  refusal reaches the cycle as "check surface unreadable or empty" — the incident's own signature.
  Tracked separately (agent-infra#2448); until it lands, a band-shaped stall must be diagnosed with
  `gh-limit.py --stats` (`floor=`) and `events.log`'s `pressure: gh-core-floor` line, never from the
  cycle's wording.

**A REFUSAL IS NEVER “not red”.** `record-review.sh`'s clause-E veto exists to stop a signed `clean`
being re-bound onto a head whose own checks are failing. It used to read a REFUSED `check-runs` call as
an EMPTY surface (`2>/dev/null || true` then `[ -n "$raw" ] || return 1`), i.e. as “not red” — the
fail-open the veto exists to close, and a floor refusal would have made it deterministic for the last
minutes of every window. The read is now **tri-state**: `0` red, `1` not shown red, `2` the surface
COULD NOT BE READ — and `2` refuses the carry with its own message. `atomic-land.sh`'s merge
confirmation got the same treatment: `... || echo OPEN` became a branch on the read's exit status that
says `UNREADABLE` and quotes the layer's own reason (the old text asserted “the box ran out of budget”
for a cause it never established — a 404 and a spent pool produced the same sentence).

**The saving is an INSTRUMENT, not a claim.** `gh-limit.py --stats` reads local counters only — no
request, no credentials — so it answers at the exact moment the budget is gone:

```
$ … gh-limit.py --stats
gh-read-cache since=2026-10-23T04:41Z floor=800 (default)
  pr-list        hit=212    miss=9      ttl=5s
  run-list       hit=67     miss=8      ttl=10s
  single-flight  share=41   → coalesced (N lanes, one request)
  TOTAL          averted=320 → gh requests this box did not send (served hits + successful coalesces)
```

Every TTL hit and every **successful** single-flight share is one request the box did NOT send;
`averted` is their sum. A shared FAILURE is not counted: a refusal that 25 lanes coalesce into would
otherwise report `averted=24` at the exact moment nothing was served and nothing was saved — the
instrument reading best during the incident it exists to measure. An **empty** counter prints
`gh-read-cache no-reads-counted`, never `averted=0`, and an unreadable one prints
`gh-read-cache UNREADABLE <path> (<reason>)` — a measurement nobody made is the defect this file exists
to prevent, not the format of the report. Counters are appended as one JSON line per event
(`O_APPEND`, so concurrent lanes cannot lose each other's counts), folded into a cumulative carry at
1 MiB (so `averted` can never go DOWN after a rotation), and `floor=` names WHICH knob set the floor —
a stale legacy `GH_LIMIT_CORE_LOW_WATER=100` on a deployed cell would otherwise shadow the 800 default
silently.

**Why the TTLs are 5 s / 10 s and `gh pr checks` is NOT cached — the contradiction test (#2342).**
The 2026-10-23 brief proposed `pr-list 60 s`, `checks 30 s`, `issue 120 s`. Two are declined on the
record, and the reason is MEASURED rather than preferred: a check-run answer and a head sha **are the
merge decision**, and both flip on the SAME head. `gh pr checks` went `SUCCESS` → `PENDING` between two
reads 1 s apart (a re-run), and two `pr view` reads 1 s apart across a head flip both returned the OLD
sha from one request. A TTL there does not make an answer older — it makes it **wrong in the direction
that authorises a landing that must not happen**, because the other merge path in the fleet does not
pin `--match-head-commit`. The hot poll the brief identified is real (30 of 41 calls in one measured
merge cycle, 73 %), but it is `run list` + `jobs`, i.e. run STATE, and that IS cached at 10 s.
Concurrent identical check reads are still coalesced by single flight, so 25 lanes asking within one
second send ONE request and every one of them gets an answer that is fresh by construction — which is
what the brief's "same freshness, a fraction of the calls" asks for.

**A refusal we could not DATE is still evidence, for a bounded window.** A core call refused without a
reset (no `--include` framing, and every `GH_LIMIT_NO_WAIT` caller skips the probe) is recorded as
`gh-core-exhausted resets_in=?`, and it is honoured for `GH_LIMIT_HEALTH_UNKNOWN_WINDOW` (900 s) from
its own `at=`. Deriving "healthy" from `reset == 0` made `--health` say `gh-ok` while the pool was
spent and nothing failed over (test `(h2)`).

⛔ **A GAIN, NOT A LAUNDER.** Servings are recorded in `events.log` as
`failover: gh-core-exhausted resets_in=4m (core remaining=0) — serving \`gh api …\` from the GraphQL pool`.
A **live** line, produced by this head against the real API (2026-10-22 17:24Z, `GH_LIMIT_CORE_LOW_WATER=4900`
to enter the band, PR agent-infra#1818):

```
1792689889 failover: core remaining=4490 reset=1792692989 — serving
             `gh api repos/daniel-ospina/agent-infra/pulls/1818` from the GraphQL pool
1792689890 failover: served `gh api repos/daniel-ospina/agent-infra/pulls/1818` from GraphQL (core still exhausted)
$ … --jq '{state,head:.head.sha,mergeable}'
{"head":"69010c198098fe536b036c40c050a40cda0befcb","mergeable":null,"state":"closed"}   rc=0
```

⛔ **THESE ARE THE ONLY TWO SHAPES THE LAYER WRITES**, and a quote that mixes them is a quote of a line
this code cannot produce (found in review: an earlier draft of this paragraph showed
`gh-core-exhausted resets_in=4m (core remaining=0) — serving …`, which is neither branch). When the
emptiness has a PHRASE (`gh-core-exhausted …`) the log says so and omits the counts; on the band path it
prints `core remaining=<n> reset=<epoch>` instead. Read `events.log`, never a transcription of it.

### 3. The TTL read cache (a companion to single flight)

Single flight (#2243) collapses **concurrent** duplicates; it shares only a result that completed after
the caller arrived, so N lanes asking one question a minute apart still make N requests. A TTL cache
admitted **per query class** removes those: `pr-list` 5 s and `run-list` 10 s. An **unlisted shape is
never cached — there is deliberately no default**. Only a **success** is stored.
`GH_LIMIT_READ_CACHE=0` disables it.

⛔ **NOTHING THAT CARRIES A MERGE DECISION IS CACHED — NOT THE CHECK SURFACE, NOT THE HEAD.** Both were
10 s classes until review measured what they cost:

* `gh pr checks` — `merge-one.sh` computes its gate from `gh pr checks --json name,state`, breaks on
  `SUCCESS`, and the merge it then issues carries no `--match-head-commit`, while the cache key has no
  head sha in it. A 10 s window could serve the PREVIOUS head's `SUCCESS` to a PR whose new head was
  already `PENDING` (measured: two reads a second apart across exactly that flip both returned `SUCCESS`
  on ONE request).
* `gh pr view --json headRefOid` — the head the review evidence and the signed marker are bound to
  (`record-review.sh`: `@ <head>`), re-read through this same cache. On the rail a stale head is refused
  by GitHub (`--match-head-commit`); on the other merge path the merge is UNPINNED, so nothing
  re-validates it — a stale entry parks a reviewed PR or accepts the previous head's marker while the
  merge lands the live head (measured: two reads 1 s apart across a head flip both returned the old sha
  on ONE request).

**Concurrent** identical reads of those shapes are still coalesced by single flight — the
25-lanes-one-call property the incident asks for — without ever handing a later caller an older answer.
What a TTL may hold is an answer that is not a verdict: a board LISTING and a run-state POLL.

⛔ **THE CACHE COVERS THE SUBCOMMAND (GRAPHQL) SURFACE ONLY, AND THAT BOUNDARY IS THE SAFETY ARGUMENT.**
`gh api` is excluded outright — not an omission:
- it already HAS a validator: `conditional_fetch` returns the server-confirmed body on change and costs
  **no quota** on a `304`, so a TTL entry there is strictly staler and unvalidated;
- `record-review.sh` and `atomic-land.sh` READ `pulls/{n}`'s `.body` and PATCH it back **whole**, so a
  10 s stale body is a LOST UPDATE — lane A's marker, or a human's edit, silently gone with both lanes
  exiting 0 (found and reproduced in review round 5);
- `admin-merge.sh` reads `commits/…/status` for a merge DECISION, where a 10 s window can miss a
  just-landed red.

Tests `(c)`/`(c1)`/`(c2)`/`(c3b)`/`(c4)` pin the boundary in both directions: five identical `gh pr
view` calls cost one request, while two `.body` reads cost two **even with `GH_LIMIT_CONDITIONAL=0`**.

⛔ **`run-list` is in the list because it was MEASURED, not because it seemed reasonable** — see the
budget arithmetic below: 30 of the 41 calls in one merge cycle were a single FIRST-CHECKS poll loop
issuing byte-identical argv 16 times against data that changed zero times.

⛔ **A CLASS WHOSE ANSWER IS A DECISION DOES NOT GET A TTL, AND THIS WAS LEARNED THE HARD WAY.**
`pr checks` carried a 10 s class until review measured what that costs: it *authorises* a merge
(`merge-one.sh` computes its gate from `gh pr checks --json name,state`, then merges unpinned), the key
has no head sha, and two reads a second apart across a SUCCESS→PENDING flip both returned SUCCESS on one
request. The “GitHub refuses a merge whose required checks are not green” argument does not save it — the
decision is made from the read, not re-validated against a head. `pr-state` fell the same way a round
later for the same reason: on the unpinned merge path nothing re-reads the head, and the review recorder
binds its evidence to the head it read. Both are **not** classes any more; concurrent reads are still
coalesced by single flight, which is the 25-lanes-one-call property this change is for, and no later
caller is ever handed an older answer. What a TTL may hold is a shape that is not a verdict: the board
listing, and the run-state poll (a stale run state only delays the next poll). Any future class must
state that argument for itself; an unlisted shape is never cached, and `READ_UNCACHEABLE_FLAGS` refuses a
shape that frames or reshapes the output (`--paginate` returns one page per invocation, so a replay
answers a different question).

### 4. The named state (what a lane should SAY)

```bash
python3 scripts/orchestrator-harness/gh-limit.py --health
# gh-core-exhausted resets_in=12m GH-BUDGET(remaining=0, resets_at=2026-11-03T02:07:36Z)   (exit 3)
# gh-ok                              (exit 0)
```

The `GH-BUDGET(...)` token rides the SAME local-only read (no request, no credentials, no quota), so
at the moment every `gh` call is being refused a lane can still tell **quota exhaustion** from a
**product fault** with one cheap read — the 2026-11-03 misdiagnosis, where three lanes reported a
broken rail that was an account at 0/5000. `remaining=?` / `resets_at=?` mean nothing measured that
field (an undated record from a refusal that carried no reset); they are never filled in with a
plausible number.

It reads **local state only** — no request, no credentials, no quota — which is what makes it usable at
exactly the moment every `gh` call is being refused, and it is age-bounded — by the record's own reset
when the reset is known, and by `GH_LIMIT_HEALTH_UNKNOWN_WINDOW` (900 s) for an UNDATED record, which is
printed as `resets_in=?` rather than a number nobody measured — so a closed window cannot keep asserting
itself. It also **agrees with the layer's own decision**: a fresh shared meter snapshot (the `--budget`
probe) outranks the durable record in both directions, so `core=0` from the meter is named even before
any call has been refused, and a meter with headroom is not contradicted by a stale record. The
low-water **band** is not exhaustion and is reported as `gh-ok`. `repo-authority.sh` repeats the token
verbatim instead of
reporting an unreadable contract as if the repo were broken. A `core` refusion from the helper carries
the same token **and** keeps the words `rate limit`, because `objective.py`'s `TRANSPORT_MARKERS` turn
that phrase into `VERDICT=GH-RATE-LIMITED`.

⛔ **AND A `304` IS NOT A SUCCESSFUL CORE CALL.** It is exempt from the primary limit by design, so it
is not evidence that the pool recovered — the same rule that keeps `api rate_limit` out of
`makes_request()`. Counting it as one unlinked the health record and annotated `last-limit`
`recovered=`, after which no lane on the box failed over and `--health` reported `gh-ok` on a spent
pool: the 2026-10-22 misdiagnosis, restored by the one optimisation that is supposed to be free
(test `(l)`).

⛔ **THE SECONDARY LIMIT HAS ITS OWN TOKEN, AND IT IS NOT EXHAUSTION.** A burst/concurrency refusal
arrives as a 403/429 in the same shape as a primary one, but its `x-ratelimit-remaining` is **above
zero** — so it is named `gh-secondary-rate-limited remaining=<n>`, and it never gates a write. The one
shape that DOES leave a health record is a refusal that carried **no** remaining counter at all: absent
is UNKNOWN, not zero, so the record is written **undated** (`remaining=? reset=0`), which diverts reads
but may not refuse a write (see the next rule, and test `(k2)`). Without that distinction a transient
burst froze every merge/comment/PATCH on
the box for up to an hour and told the operator the pool was empty while thousands of requests were
left. The durable `last-limit` record carries `remaining=` for the same reason.

⛔ **DATED EVIDENCE MAY REFUSE; UNDATED EVIDENCE MAY ONLY DIVERT.** A record whose reset is known is a
measurement, and it may refuse a read outright. A record written from a refusal that carried **no**
reset cannot say when the window ends, so it may only *divert* a read to GraphQL — never refuse one —
and it expires on its own after `GH_LIMIT_HEALTH_UNKNOWN_WINDOW` (900 s). Two failures are pinned here:
the window a reader *invents* must never be written back as if it were observed (that turned one
headerless refusal into "core empty until T+15m" with no way to clear it, because the only cure is a
successful core call and none was being attempted), and `--health` must not report `gh-ok` from a
`reset=0` record.

⛔ **THE EVIDENCE IS THREE FILES AND NONE OF THEM MAY BE CLOBBERED BY ANOTHER BUCKET'S NEWS.**
`last-limit` holds ONE record per box (pre-existing design), so a GraphQL refusal overwrites the `core`
observation — and the health record, which is keyed to `core` explicitly, is what keeps the window
alive afterwards (`health_reset()`). Two measured consequences of getting this wrong, both fixed and
pinned by tests `(h)`/`(i)`: a both-pools refusal made `--health` say `gh-ok` (the state vanishing
exactly when it was worst), and a GraphQL-served read annotated the **core** record `recovered=`
(destroying the free evidence the failover runs on, and making the heartbeat print
`gh=recovered(bucket=core …)` for a pool that was still refusing calls). A GraphQL success now records
recovery for `graphql`, and only a real `core` success clears `gh-core-exhausted`.

### What this does NOT fix

- **The secondary (concurrency) limit is shared across REST and GraphQL.** Switching pools moves the
  request, not the refusal. Pacing (`gh-shim`, the box lock) is the answer to that one.
- **Reads are conserved, not free.** A failover read still spends GraphQL quota; if BOTH pools are
  empty the named state is all that is left, and it fails closed (test `(b)`).
- **`check-runs`, branch protection and `merge_commit_sha` still cannot be read from an empty core.**
  They fail closed with the name; they do not degrade.
- **A FRESH meter outranks a durable record.** If `/rate_limit` reports headroom while calls are being
  refused — the measured "lying meter" of #1988 (`4999/5000` beside every GraphQL call refused) — then
  `core_pressure()` trusts the fresh snapshot and does NOT fail over for up to `GH_LIMIT_BUDGET_TTL`.
  The record is deliberately subordinate to a newer measurement; the cost of being wrong is a window of
  refused reads, not a wrong answer.
- **A degraded state dir splits the two readers.** `repo-authority.sh` reads only the primary state
  dir, while `gh-limit.py` falls back to `$TMPDIR/gh-limit-<uid>`; in that state both say nothing rather
  than disagree, and the `--health` verb is the one that still answers.

### Where the budget actually goes (measured, not estimated)

⛔ **One merge cycle, counted end to end** (2026-10-22, PR 9134, `--dry-run`, a counting pass-through in
front of the real `gh`):

| | count |
|---|---|
| total `gh` invocations | **41** |
| `REQ_SOURCE`/core-bucket invocations | **38** |
| GraphQL invocations (`gh pr view`) | 3 |
| `--paginate` invocations (each page is another request, so the true draw is HIGHER) | 16 |
| **of which one FIRST-CHECKS poll loop** (`run list` + `jobs?per_page=100`) | **30 (73 %)** |

That is a **blocked** cycle — the rail stopped at its lane precondition, so the merge itself, the
evidence comment, the CI re-run and the base-suite reads are NOT in it. **41 is a floor.**

The loop is the duplication: 15 iterations at 10 s each, **two** invocations per iteration, and
`run list` ran with byte-identical argv **16 times** against data that had not changed once in 150 s.
The TTL cache now covers `run list`.

⛔ **MEASURED AGAIN AFTER THE CACHE LANDED, AND THE HONEST NUMBER IS SMALLER THAN “COVERS IT”.** One
lane's blocked FIRST-CHECKS wait was re-run through this layer with a counting pass-through in front of
the real `gh` (2026-10-22 17:30Z, PR 2336, `--dry-run --no-rerun`, 700 s): **89 sends, of which 71
(80 %) were the same byte-identical `run list`** — roughly 1:1, because the loop's cadence and the
`run-list` TTL are BOTH 10 s, so the next poll lands just after the entry expires. The saving here is
therefore **cross-lane, not per-lane**: several lanes asking inside the same 10 s window share one call
(that is the coalescing the incident asks for), while a single lane polling at the TTL's own cadence
gets almost none. The lever that lowers *this* number is the loop's cadence or its argv, not the
cache — raising the TTL above the cadence would buy ~half of it back at the price of delaying the
detection of a finished run by up to one interval. Stated, not tuned. The `--paginate` half is
deliberately not cached and remains a per-iteration request.

⛔ **And the merge rail is not the main consumer.** A refresh pass is measured in this repo at **134
core requests**, of which **72 (54 %)** are the same three fleet-wide answers asked once per candidate.
At the shipped 240 s cycle (`CYC:-240`) a single box runs that pass **15×/hour**:

```
134 core/pass × 15 passes/h  = 2,010 core/h  per box
                             → 2 boxes  ≈ 4,020/h   (under 5,000)
                             → 3 boxes  ≈ 6,030/h   (OVER — the pool dies before the hour does)
```

with ~11 live lanes measured on one box (38 core per merge cycle each). So the pool is spent by
**polling**, in two places: the per-candidate refresh fan-out and the per-iteration check poll. The
failover and the cache make that spend survivable; they do not make it free — the duplication in those
two loops is the lever that actually lowers it.

## Fallback: REST for the operations gh uses GraphQL for

⚠️ **REST shares the same concurrency cap.** Switching transport gets you out of an
exhausted GraphQL *primary* pool; it does **not** get you out of a secondary limit, which
is shared across REST and GraphQL. If you are being refused for concurrency, switching to
REST just moves the refusal. The shim's pacing is the answer to that one; REST is the answer
to `graphql.remaining: 0`.

`gh pr create/view/merge` and `gh issue list` use GraphQL. REST equivalents:

```bash
# Create PR
gh api -X POST repos/{owner}/{repo}/pulls --input - <<< '{"title":"...","head":"branch","base":"main","body":"..."}'

# Merge PR (squash)
gh api -X PUT repos/{owner}/{repo}/pulls/{n}/merge --input - <<< '{"merge_method":"squash","sha":"<head_sha>"}'

# PR metadata (REST — includes mergeable)
gh api repos/{owner}/{repo}/pulls/{n} --jq '{state,mergeable,head:.head.sha}'

# Issue comment
gh api -X POST repos/{owner}/{repo}/issues/{n}/comments --input - <<< '{"body":"..."}'

# Close issue (PATCH state)
gh api -X PATCH repos/{owner}/{repo}/issues/{n} --input - <<< '{"state":"closed"}'

# Head sha without GraphQL: git rev-parse HEAD
```

## Batching guidance

- Bulk closes/comments: insert a short sleep between calls (bulk closing 48 issues in
  one burst is what triggered the secondary limit). The shim's spacing does this for you
  only if you are going *through* it — a loop that calls the real binary directly is
  unpaced by construction.
- Prefer one REST call per fact over repeated `gh ... view` calls in loops.
- PR review records, merges, and issue closes are idempotent-safe: check current state
  before retrying after a rate-limit error.

---

## Which credential — the App installation bucket (#3429)

Everything above bounds **how much** the fleet spends. None of it changed **where** the spend lands,
and the whole fleet's reads landed on the ONE 5,000/hour `core` budget that the landing rail also
needs. Measured on #3429: `core` reached `0/5000` at 06:10Z, 07:10Z and 07:20Z on a single day —
2,609 → 0 in 40 minutes, ~65 calls/min — while GraphQL still held 4,321. The consequence is #3584:
reads ate the budget `provision` needed, the board came back unparsable, the claim gate went
INCOMPLETE, dispatch stopped, `DRAIN DEADLOCK — no PR merged in 360m`.

A **GitHub App installation token has its own bucket**, so reads stop competing with the rail's
writes. Primary sources (docs.github.com, fetched 2026-11-06):

| fact | value | source |
|---|---|---|
| installation token lifetime | **1 hour, fixed, not configurable** | *"The installation access token will expire after 1 hour."* — `apps/creating-github-apps/authenticating-with-a-github-app/generating-an-installation-access-token-for-a-github-app` |
| per-installation primary limit | **5,000/hr base**, `+50/hr` per repo and `+50/hr` per org user beyond 20 each, capped at **12,500** (15,000 GHEC) | `rest/using-the-rest-api/rate-limits-for-the-rest-api` |
| an app acting **on your behalf** drains YOUR bucket | the installation bucket is separate *because* it does not act on anyone's behalf | same page: *"if an app with a 15,000 request limit makes 10,000 requests on your behalf, you will have exhausted the 5,000 request budget for your personal access tokens"* |

### The one decision function

`scripts/orchestrator-harness/gh-cred.py` answers *which credential* and *why*, as a NAMED arm.
`gh-limit.py` calls it from the one place it executes the real `gh` (its `run()`), so every call site
goes through it and none can opt out. The arms, **in order — the order is the security boundary**:

| # | condition | arm | credential |
|---|---|---|---|
| 0 | the call is the **meter** (`gh api rate_limit`) or credential **introspection** (`gh auth …`) | `purpose:meter` / `purpose:introspect` | user |
| 1 | the call is **provably a write** (`gh api` with a non-GET method or data flags) | `write` | user |
| 1b | the verb is **not on the read allow-list** — which covers every unlisted mutate verb | `not-provably-read` | user |
| 2 | `GH_CRED_APP=0` | `disabled` | user |
| 3 | no readable private key | `no-key` | user |
| 4 | minting the installation token failed (negative-cached for `GH_CRED_MINT_COOLDOWN`, 60 s) | `mint-failed` | user |
| 5 | the app bucket is at or below the floor (`GH_CRED_FLOOR`, default **500**) | `floor` | user |
| 6 | the App served the call and it **failed** (dry bucket → `app-dry`, anything else → `app-refused`) | `app-dry` / `app-refused` | user — after ONE retry |
| 7 | otherwise — **only a provably-read verb** | `app` | **app** |

**Arm 1b is the fail-closed one, and it exists because the first version was not.** That version asked
`is_mutating()`, whose `MUTATING_PAIRS` is a *partial* table by design (the file says so), so
`gh issue lock`, `gh run delete`, `gh workflow disable` and `gh issue pin` were all routed to the
installation token. Nothing in this code checks that the installation is read-only — that is a
*deployment* assumption — so an install carrying any write permission would have executed those as the
App bot, unattributable, on the rail's own surfaces. The question is therefore inverted: **the app is
used only for a verb that is provably a read**, and everything else keeps the user credential. The
cost of a miss is a read that stays on the user bucket, visible as `not-provably-read` in `--stats`
and fixed by adding the verb; the cost of the other direction cannot be retried away. Arm 6's trigger
is **"the app served it and it failed"**, not a text allowlist — an installation 404 (a repo outside
its scope) and an installation rate-limit 403 read nothing alike, and the first version matched
neither.

**Arm 0 is not a preference — it is what keeps this change from disarming the layer it sits in.**
`gh api rate_limit` is what the pacing layer reads to decide whether the *account* is out. Served
from the installation token it would report the **app's** remaining and tell `gh-limit` the user
bucket is healthy, clearing a live limit from inside the fix. `gh auth …` is the same class the other
way: those verbs introspect the credential on disk, so substituting a token would make
`gh auth token` lie.

**What this change does NOT touch (the #3429 contradiction test).** #3429 keeps the two-bucket
*pacing* decision function as future work and never claims the App replaces it. So the core floor,
the budget gates, the box lock / single flight, the documented backoff, the ETag and pass caches, and
the REST/GraphQL failover all behave exactly as they did. The App changes the credential, never the
pacing.

### Operator note

```bash
~/orchestrator/gh-app-token --status    # the APP budget and the USER budget, side by side
~/orchestrator/gh-app-token --stats     # which arm served what + the read-on-user regression count
~/orchestrator/gh-app-token --refresh   # force a new installation token
~/orchestrator/gh-app-token --which -- pr view 123   # which credential WOULD serve this, and why
```

- **Where the key lives:** `~/.pi/agent/gh-app.pem`, mode `0600`, **static — it is never rotated on a
  schedule.** App ID `5649054`, installation `179404600`, permissions read-only, no event
  subscriptions. Nothing in this repo ships or copies it (see *Blast radius*).
- **Nothing has to be renewed.** The token has a 1-hour ceiling that GitHub does not let us raise; the
  answer is not a longer token but **zero scheduled maintenance**: mint on demand, cache at 0600,
  re-mint inside the last 5 minutes (`GH_CRED_RETIRE_MARGIN`), and re-mint transparently when a cached
  token has already expired. **If a change to this layer needs a timer, a cron or a manual step to
  keep working, it is wrong.**
- **How to tell which credential served a call:** each decision writes one line to
  `~/.pi/agent/gh-cred/decisions.log` (`arm=… kind=… why=… argv=…`) and bumps a counter;
  `--stats` is the summary. The child also receives `GH_CRED_SERVED_ARM`.
- **If the key is revoked or deleted:** every read falls back to the user credential with the NAMED
  arm `mint-failed` (or `no-key`), which is *today's* behaviour and is therefore safe — but it is the
  bug this change exists to prevent, so `--stats` will show reads accumulating on the user bucket.
  Re-place the key, run `--refresh`, and the fleet returns to the installation bucket with no restart.
- **The regression signal:** `--stats` reports `reads-on-user-unjustified`. **It must be 0.** A read
  served by the user credential with no arm behind it means the layer is not wired, and `--stats`
  exits **3** so a check can gate on it. Every legitimate fallback names its arm, so the two are
  never confused.
- **Turning it off:** `GH_CRED_APP=0` returns the whole fleet to the user credential, with no code
  change, and every read is then counted as `disabled` (visible, not silent).

### Blast radius, and why the key is not copied to cells

The owner's constraint is explicit: **do not copy the private key per lane or per cell.** That is
enforced by layout, not by convention — `deploy-harness.sh` copies every file under
`scripts/orchestrator-harness/`, and the key lives at `~/.pi/agent/gh-app.pem`, outside every
checkout. So no deploy can propagate it.

- **A box with the key (the controller):** compromise yields **read-only** access to the repositories
  the App is installed on — the installation holds `checks:read`, `pull_requests:read`,
  `actions:read`, `contents:read`, `metadata:read` and nothing else. It **cannot** write, merge, push
  or comment. Revocation is one action (replace the key); live tokens then expire within the hour on
  their own.

  ⛔ **AND THAT GRANT DOES NOT COVER ISSUES.** `contents:read` is files and commits; an *issue* is a
  different resource family. Every issue read is therefore REFUSED by the installation — `403 Resource
  not accessible by integration` where the call is REST (`gh api …/issues/…`), and a GraphQL `errors`
  body for the `issue` subcommands, which go over the GraphQL transport — matches **no specific arm**,
  takes the generic `app-refused` fallback, and is answered by the user credential: **two requests per
  issue read, one burned on the app bucket**, and the spend **repeats on every call**, because a scope
  refusal records no state (`_app_dry` only remembers a *rate-limit* refusal). A box whose installation
  does not cover the repository it works on pays the app request forever rather than learning to skip
  it. That is deliberate — a "this argv's app arm refuses" memory is cross-process product work, not
  this change — and it is the cheap direction, but it should be known, not discovered from the meter.

  It matters more than it sounds, because issue reads are the fleet's primary read surface. Verified
  readers include `refresh-candidates.sh` (the board), `merged-not-closed.sh`, `merge-reminder.py`,
  `turn-end.py`, `undelivered-answers.py`, `lane.sh`, `review-pr.sh` and `turn-classify.py` — so the
  split this change exists to create does not cover them until the grant is widened.

  **Widening the installation is an OWNER ACTION** — a permissions change on the GitHub App, not a
  code change: grant **`Issues: read`** on the installation. There is no separate `issue_comments`
  permission — issue comments sit UNDER the `Issues` permission (GitHub's App permission reference
  lists `Comments` as an endpoint group inside `Issues`), so `Issues: read` covers `gh issue view`,
  `gh issue list` and the comment endpoints together. Nothing in the code needs to change for the app
  arm to start covering issue reads.

  ⛔ **AND READ THE MEASUREMENT AS AN UPPER BOUND, NOT A COUNT.** `app-refused` is the arm a widened
  grant would shrink, so the `app-refused` count BEFORE and AFTER the grant is what answers "has the
  grant taken effect?". (Note `--stats` is per-ARM and takes no arguments — it cannot slice by argv.
  `~/.pi/agent/gh-cred/decisions.log` carries one `arm=… kind=… argv=…` row per **REQUEST** decision
  — `meter`, `introspect` and every `--which` write NO row, since the write is gated on
  `purpose == "request" and record` — so it splits the **app ATTEMPTS** by argv, which is not the same
  number as the refusals: a refusal is only counted, under `app-refused`, with no argv recorded. For an
  issue-only view of attempts use the log; for refusals use the arm count, which cannot be sliced.)
  But `app-refused` deliberately covers EVERY non-rate-limit app failure — a genuine 404 for a
  deleted PR or a bogus path lands there too — so the count is an upper bound on permission refusals,
  not a measure of them. Splitting 404 into its own arm would sharpen it, and is NOT done here: the
  two-arm shape is the one this change pins in `gh-cred.test.sh` ("an installation 404 … named
  arm=app-refused"), and reversing a pinned assertion to refine a diagnostic is not worth it inside a
  fix round. Filed as #3627.

  A **declared permission map** in `decide()` — routing an issue read straight to the user credential
  so it never burns the app request — was considered and **rejected**, but NOT because the grant state
  is unknowable: `POST /app/installations/{id}/access_tokens` returns the granted `permissions` map in
  its 201 body, and `gh-cred.py:mint()` already receives that body (it reads `token` and `expires_at`
  and drops the rest), so a LIVE grant map is one field away at zero extra requests. The reason is that
  a **declared** map goes stale when the grant changes — and a stale map fails in the *dangerous*
  direction (silently stranding reads on the user bucket, which is #3429's own defect), whereas the
  current shape fails cheaply: one wasted request, attributed to a named arm. Plumbing the live map
  into `decide()` is real follow-up work, not part of this change.
- **A box without the key (the cells):** holds **no App secret at all** — blast radius zero. Its
  reads fall back to the user credential and report the named arm `no-key`, so an unprotected box is
  a *visible* condition rather than a silent one.

**The distribution channel is deliberately NOT built here, and that is a decision, not an omission.**
Minting centrally and shipping short-lived tokens to cells needs a transport; the cheapest correct one
is a `refs/ghcred/<exp>` ref the boxes already know how to read, and it is filed as follow-up work
rather than invented inside this change — a half-built secret-distribution path whose failure mode is
a stale token silently served to a lane is worse than an honestly-unprotected cell that says `no-key`.
The controller is where #3584's deadlock was measured, so the fix lands where the problem was.
