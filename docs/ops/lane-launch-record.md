---
title: "The lane launch record — \"did this lane ever start?\" is a line in the artifact (#4272)"
type: engineering
domain: operations
doc_status: live
subjects.team: organisation-design-team
created: 2026-11-30
aboutSubjects: organisation-design-team
aboutObjects: agent-infra, issue-4272, cloud-cell, lane-artifact
---

# The lane launch record — "did this lane ever start?" is a line in the artifact (#4272)

**Status:** implemented (`scripts/orchestrator-harness/lane-launch.sh` +
`lane-loop.sh`, suites `lane-launch.test.sh`). **Issue:** agent-infra#4272.
**Type:** engineering · **Domain:** operations · **Subjects:** organisation-design-team ·
**Objects:** agent-infra, issue-4272, cloud-cell, lane-artifact

## The question this file answers

`~/.ll2.sh` is the unversioned home-dotfile turn loop the cells run for a multi-turn lane
(`${ll2.sh <brief> <artifact> [max_turns=6] [turn_budget_s=2700]}`). Every question about a lane is
answerable from its artifact `$A` **except one**: *did this lane ever start?* A 0-byte artifact, an
absent artifact, "still queued", and "launched and died before work" were the same observation, and
the only remaining instrument was the process table — which is wrong by construction for this loop
(`pi -p` runs once per turn, so `alive=0` in the gap reads as death; that produced the reporter's own
false deaths and is the trap this issue refuses to be closed over).

**The invariant this change installs:** *absence of a launch record means the lane never started.*

---

## 1. The actual failure population (the deliverable, measured)

### 1.1 Why most reported "deaths" are not deaths

- `ll2.sh` writes a terminal verdict on every path it reaches: `LANE-DONE: BLOCKED` on rc=127,
  `LANE-DONE: BLOCKED` when every turn times out (exit 124), and `LANE-DONE: PARTIAL / turns
  exhausted (N)` (exit 1). A lane that ran to completion always leaves a verdict.
- Most reported deaths were **mid-run snapshots**: one read as dead at 1,703 bytes had grown to
  16,792 bytes with `turn 4 ended rc=0`; one read at 1,063 bytes reached 33,767 and ended
  `turns exhausted (14)`.

So the population is narrow: **lanes that leave no artifact at all, or a 0-byte one.**

### 1.2 The script's own write order (why 0 bytes is diagnostic)

Read from `/home/cmux/.ll2.sh` (4,920 B, mtime 2026-11-16):

```
set -u · B=$1; A=$2 · timeout shim · premise check (writes $A) · loop
   → printf 'turn %s started …' >>"$A"      ← the FIRST write inside the loop
   → BOUND $TURN_BUDGET /usr/local/bin/pi -p "$prompt" >>"$A.log"
   → rc branch (127 → BLOCKED; 124 → TIMED OUT; else 'turn N ended rc=N')
after the loop: LANE-DONE: BLOCKED (all timed out) | LANE-DONE: PARTIAL (turns exhausted)
```

`turn 1 started` is the first byte the script can write in the loop, so **a 0-byte artifact means the
loop body never ran**. Confirmed against a live lane's own process row in a prior session:
`952097 bash /home/cmux/.ll2.sh /tmp/b-rc13143.md /tmp/a-rc13143.md 8 1200000`.

### 1.3 Reproduction — one launch per candidate cause

Reproduced on pi-cell-4 against the real `/home/cmux/.ll2.sh` (copies differ only in the hardcoded
`pi` path, since the script names `/usr/local/bin/pi` absolutely and a `PATH` stub cannot reach it;
`pi` itself was a stub that prints and exits, so no model was called).

| # | launch | artifact | bytes | verdict |
|---|---|---|---|---|
| **a1** | launcher killed **before** the loop executes; launcher redirection created the file: `( timeout -s KILL 0.2 bash -c "sleep 5; exec bash ll2.sh b.md A.md 2 60" ) >A.md 2>A.log` | `A.md` exists, **0 bytes**, log 0 bytes, launcher rc=137 | **0** | **THE cause**: 0-byte artifact |
| **a2** | launcher produced nothing at all (session never ran the command) | **ABSENT**, log ABSENT | – | **THE cause**: nothing at all |
| **b** | premise check refuses a CLOSED issue (`PREMISE_CHECK=1 ISSUE=…`) | `LANE-DONE: BLOCKED / refused: issue #99999 state=CLOSED` | **66** | ⇒ **writes bytes, EXCLUDED** |
| **b2** | premise UNREADABLE (gh fails) | `premise: … UNREADABLE` + `turn 1 started` | **216** | ⇒ writes bytes, EXCLUDED |
| **c** | brief not readable on the box | `turn 1 started` … `LANE-DONE: PARTIAL` | **151** | ⇒ **writes bytes (the heartbeat precedes the turn), EXCLUDED** |
| **d** | binary missing (rc=127 path) | `turn 1 started` + `LANE-DONE: BLOCKED / rc=127` | **133** | ⇒ **writes bytes, EXCLUDED** |

**Discriminated cause: (a) — the launcher died before the loop executed.** (b) and (d) are excluded
by the 0-byte signature exactly as the issue predicted, and (c) is excluded for the same reason one
step earlier than expected: `turn 1 started` is written *before* `pi` is invoked, so an unreadable
brief leaves bytes (the turn then fails, and the loop reports it).

### 1.4 Two further members the issue's (a)–(d) list did not have

Both write **nothing at all**, and both are inside the script:

| # | launch | artifact | bytes | exit |
|---|---|---|---|---|
| **e** | argv missing: `bash ll2.sh` → `set -u` on `$1` | **ABSENT** (crash before the first write) | 0 | 1, stderr `$1: unbound variable` |
| **f** | artifact directory does not exist: `bash ll2.sh b.md /tmp/w/nodir/a.md 1 60` | **ABSENT** — every `>>"$A"` fails with `No such file or directory` and the script has no `set -e`, so **the lanes ran every turn anyway** | 0 | 1 |

(f) is the most dangerous of the set: the work happened, the artifact is absent, and the record is
byte-identical to a lane that never launched.

### 1.5 Before/after for one lane (the exact operator experience)

**Launch:** a cell lane launched with `nohup bash ~/.ll2.sh /tmp/b-x.md /tmp/a-x.md 6 2700` where the
launch is killed between the redirection and the loop's first act (a1), i.e. one of the measured
deaths.

| | BEFORE (`ll2.sh`) | AFTER (`lane-launch.sh` + `lane-loop.sh`) |
|---|---|---|
| `ls -l /tmp/a-x.md` | `0 bytes` | **non-zero** (measured 296 B with a `/tmp` fixture path) |
| artifact content | *empty* | `LANE-LAUNCH v1 ts=… lane=a-x host=pi-cell-4 pid=818839 … brief=/tmp/b-x.md brief_sha256=… turns=6 turn_budget=2700s loop=…` |
| "did it start?" | **unanswerable** — never launched, still queued, or died before work | **launched, the loop never got to its first act** (record present, no `turn 1 started`) |
| "how did it end?" | unanswerable | for a lane that *did* run: `LANE-EXIT rc=<n>` in the artifact (plus `LANE-SIGNAL name=…` if the loop itself was signalled) |
| "is it alive right now?" | needed a pid probe (wrong between turns) | `lane-state between-turns …` is a **line**; no probe |

And for case (f) — the unwritable artifact — the same launch now **refuses** (`rc=2`, nothing runs)
instead of running all its turns into a void.

---

## 2. The contract

### 2.1 Grammar (append-only, one line each, newest last)

```
LANE-LAUNCH v1 ts=<ISO> lane=<name> host=<host> tag=<tag|none> pid=<pid> ppid=<ppid>
  pid_class=<pgrp-leader|child-of-PID> brief=<path> brief_sha256=<sha|none> artifact=<path>
  turns=<N> turn_budget=<S>s loop=<path>                    ← lane-launch.sh, BEFORE any work
LANE-LOOP-ENTER ts=<ISO> host=<host> pid=<pid> ppid=<ppid> brief=<path>
  brief_state=<readable|missing> brief_sha256=<sha|none> pi=<path>
  bound=<timeout|gtimeout|internal|unavailable> turns=<N> turn_budget=<S>s
                                                            ← lane-loop.sh, before the premise check
turn <N> started <ISO> budget=<S>s                          ← before each turn (ll2.sh's own line)
turn <N> ended rc=<rc> <ISO>     |  turn <N> TIMED OUT after <S>s (rc=124)
lane-state between-turns ts=<ISO> last_turn=<N> last_rc=<rc> next_turn=<N+1>
LANE-SIGNAL name=<SIGTERM|SIGINT|SIGHUP> ts=<ISO>            ← the loop itself was signalled
lane-record: the artifact lost its <launch|enter|turn> line(s) (<what> rewrote it);
  re-asserting them verbatim, newest last                    ← recovery note: a turn TRUNCATED $A
LANE-DONE: <DONE|PARTIAL|BLOCKED> [free text]                ← unchanged vocabulary
LANE-EXIT rc=<n> ts=<ISO>                                    ← EVERY exit path (EXIT trap)
```

### 2.2 The state table — the reader rules, and the whole point

| what the artifact carries | what is true | without the process table |
|---|---|---|
| **absent, or 0 bytes** (no `LANE-LAUNCH`, no `LANE-LOOP-ENTER`) | **never started** | ✔ |
| `LANE-LAUNCH`, no `LANE-LOOP-ENTER` | **launched; the loop never reached its first act** (cause (a)) | ✔ |
| `LANE-LOOP-ENTER`, no `turn 1 started` | **entered; no turn ever ran** (a named refusal — `LANE-DONE: BLOCKED` + `LANE-EXIT rc=2` — or killed in that window) | ✔ |
| `turn N started`, no `turn N ended`/`TIMED OUT` | **inside turn N** (alive or dead — the loop's silence bound answers that, not this record) | ✔ |
| `lane-state between-turns` (or `turn N ended` and no later line) | **between turns** | ✔ |
| `LANE-EXIT rc=<n>` | **terminal**, with the lane's real exit status | ✔ |
| anything above with a following `LANE-DONE` line | the lane reached a verdict | ✔ |

⛔ **ROW 1 IS ABOUT ABSENCE, NOT ABOUT A FILE THAT HAS NO HEADER.** A *non-empty* artifact whose
header is missing is an artifact that was **rewritten**, not proof that nothing ever ran: a turn that
truncates `$A` (below) has a window while it runs in which the header is absent from the file. Such a
file is **ambiguous** — and the loop marks it: a `lane-record:` note says what was lost and re-appends
the lines, so after the turn boundary the header is back. A reader deciding "never started" must
therefore require an absent or 0-byte artifact, never merely "my grep found no `LANE-LAUNCH`".

⛔ **AND THE TERMINAL CHECK IS SCOPED TO THIS LAUNCH.** The launcher APPENDS by design (§2.1), so a
relaunch on an existing artifact still carries the previous run's `LANE-DONE`/`LANE-EXIT`. The loop
therefore takes the artifact's byte length before writing its own first line and only accepts a
verdict written *after* that offset — **or** any verdict at all when the file is now *shorter* than
that offset, because a truncating rewrite then destroyed the older verdicts and what remains is the
turn's own (measured: a verdict written by a truncating turn was invisible to a pure offset rule, and
the lane was reported `turns exhausted … without a terminal marker` with rc=1) — measured before this rule: run 1 (`--turns 1`) ended rc=1, run 2
on the same artifact exited **0 having run zero turns**, and appended `LANE-EXIT rc=0` under the older
`rc=1` (which, "newest last", reads as success). A verdict reached on the *last* turn is likewise
honoured at the turn boundary: the check runs after each turn as well as before the next one.

⛔ **AND A VERDICT WITH NO LINE BREAK BEFORE IT IS REPAIRED, NOT IGNORED.** A turn that writes
`…my reportLANE-DONE: DONE` (no leading `\n`) leaves the marker mid-line, where no `^`-anchored match
can see it; left alone the loop spent the remaining turns and appended `LANE-DONE: PARTIAL / turns
exhausted (N)` **under the lane's own DONE** — rc 1, but a false verdict in the record, newest last.
The loop therefore also reads the artifact's **last line** for a mid-line marker (our own records always
start on a fresh line, so a mid-line marker in the final line can only be the turn's), and re-asserts
the verdict verbatim on its own line under a `lane-record:` note.

⛔ **But that second reader is deliberately the NARROWER of the two — a mid-line reader must never be
the looser one, because it can only ADD a verdict to the record.** Three limits, each measured:

- **The marker must END the line.** Reading "the token appears anywhere in the last line" *manufactured
  verdicts out of prose*: `I cannot claim LANE-DONE: DONE because the tests fail` → rc `0` with an
  anchored `LANE-DONE: DONE`, i.e. a lane saying it did **not** finish recorded as finished. A false
  `DONE` fails **open**, which is strictly worse than the false `turns exhausted` (fail **closed**) it
  replaced. So the match is a *suffix* match whose marker must be **glued to a word character**, and prose wrapped
  around a marker cannot produce one. Two markers on one line resolve to the *glued* suffix — the grammar's
  "newest last" rule; if neither is glued, the line is prose and none of them counts.
- **The line must belong to this launch.** It must start at or after the launch offset, exactly as the
  anchored arm requires. Without that, a turn that rewrote `$A` back to a *shorter* pre-launch state had
  its pre-launch `prior reportLANE-DONE: DONE` adopted as this launch's verdict (rc `0`) — the relaunch
  scoping defect, re-opened along the mid-line path.
- **The marker must be GLUED to a word.** A suffix match alone cannot tell what the turn *asserted* from
  what it *quoted* at the end of a sentence, and this fleet writes *about* these markers constantly:
  `the last line should read: LANE-DONE: DONE` was adopted as a verdict (rc `0`). A forgotten line break
  glues the marker onto the turn's last **word** (`…my reportLANE-DONE: DONE`); a sentence that merely
  mentions it has whitespace, a quote, a backtick or other punctuation in front. So anything other than a
  letter or digit immediately before the marker ⇒ not a verdict. **Accepted
  residual:** a turn that describes the marker at the very end of its last line with *no* space before
  it is still indistinguishable — the `lane-record:` note directly above the verdict is the attribution
  a reader can follow, and the alternative (refusing every mid-line marker) restores the false
  `turns exhausted` this rule exists to remove.
- **The repair must have LANDED — at EVERY turn count.** The re-assertion is verified with an anchored
  `grep -qxF`, and if the write did not take, the marker does **not** count: the loop's `has a verdict`
  question *is* the verified repair, not the bare mid-line reader. Measured before that change: on a
  read-only artifact (`chmod a-w`, modelling a permission change or a full disk) `--turns 1` failed
  closed but `--turns 2` and `--turns 3` exited **0 with zero anchored verdicts**. On a truncating
  rewrite below the launch offset this arm declines rather than guesses, and the anchored arm's own
  rule governs.

⛔ **Absence is a verdict only because the record is written first.** That is why `lane-launch.sh`
verifies the write and refuses (`2`) when it cannot make it: a record that can fail silently would
restore exactly the ambiguity this file removes.

⛔ **AND BECAUSE IT IS RE-ASSERTED AFTER EVERY TURN.** The loop's own prompt tells the turn to *keep
`$A` updated*, and a turn that answers with a write-style rewrite of its report **truncates the
artifact**, erasing `LANE-LAUNCH` and `LANE-LOOP-ENTER` — which would make the state table report
**never started** for a lane that ran every turn. Measured before the guard (`lane-launch.test.sh`
§h2 pins both directions): a 2-turn lane whose turn rewrote `$A` left only `turn 1 ended rc=0`,
`LANE-DONE: PARTIAL` and `LANE-EXIT rc=1`, i.e. `LANE-LAUNCH=0 LANE-LOOP-ENTER=0`. So the loop holds
those lines (and the live turn's heartbeat) in memory and re-appends them verbatim, preceded by one
`lane-record:` note, whenever a turn has removed them. The recovery is never silent and never
duplicates a line that is still present; a lane whose turns do not rewrite carries no note at all.

### 2.3 Exit statuses (unchanged where they were honest)

| exit | meaning |
|---|---|
| `0` | a terminal marker was seen — **including a premise refusal**, which is an answer, not a failure (its `LANE-EXIT rc=0` sits beside `LANE-DONE: BLOCKED`) |
| `1` | turns exhausted without a terminal marker |
| `124` | every turn timed out |
| `127` | the turn could not be executed at all |
| `126` | the turn was found but is **not executable** (a directory, a lost `+x`) — same class as 127, and refused as such rather than burning every turn and reporting "turns exhausted" |
| `2` | **refused before any work**: usage error, artifact unwritable, per-turn log unwritable, brief not readable on the box, a turn count or budget that cannot run (`0` = unbounded) |
| `143` / `130` / `129` | the loop itself was signalled (TERM / INT / HUP) |

⛔ `1` and `124` did not become `0`, and the turn budget and retry shape are untouched (#4272 §5).

⚠️ **`LANE-DONE: PARTIAL` is terminal for the loop, exactly as in `ll2.sh`** — it is the lane's own
statement that it stopped, so the run ends with `0` (a verdict was reached) and the remaining turns
are not spent. The exit status says *"the lane reached a verdict"*, never *"the lane succeeded"*; that
distinction is the verdict line's job, and it is why the state table's last row reads the two together.

**One implementation detail worth naming:** the turn bound is `scripts/lib/bounded.sh`'s `tb_timeout`
(the repo's one portable `timeout` → `gtimeout` → internal-watchdog resolution, #2046), not ll2's local
`command -v timeout` probe with a python3 fallback. Same number, same 124, one implementation — and
the mechanism is recorded as `bound=<kind>` in `LANE-LOOP-ENTER`, because "which mechanism bounded
this pass" was already `bounded.sh`'s own contract. A box with no resolvable bound is refused (rc 2),
never run unbounded.

### 2.4 Migration from `~/.ll2.sh`

`lane-loop.sh` takes ll2's exact positional argv, so a one-token swap works; `lane-launch.sh` takes
either the same positional form or named flags:

```bash
# before (unversioned, writes nothing before the loop)
nohup bash ~/.ll2.sh /tmp/b-x.md /tmp/a-x.md 6 2700 > /tmp/a-x.log 2>&1 &

# after (writes LANE-LAUNCH before any work, then execs the loop)
nohup bash <checkout>/scripts/orchestrator-harness/lane-launch.sh \
      --brief /tmp/b-x.md --artifact /tmp/a-x.md --turns 6 --turn-budget 2700 \
      --tag rev14846b > /tmp/a-x.log 2>&1 &
```

⛔ **ARGV VALUES MAY NOT CARRY A LINE BREAK.** The record is line-oriented, so a `--tag` containing a
newline would append a second, complete line — a forged terminal record above the real one.
`--brief`, `--artifact`, `--tag` and `--loop` are refused (`2`) when they contain a newline or a
carriage return (a TAB cannot forge a line and is allowed), and the launcher verifies its write with a
**line-anchored** match (`grep -qxF`) so a multi-line pattern can never "verify" on a partial match.

⛔ **AND EVERY APPEND RESTORES THE LINE BOUNDARY FIRST.** An artifact whose last line has no trailing
newline (a model report, a `printf` without `\n`) would glue the next record line onto it: the launch
record failed its own `-qxF` verification — refusing a perfectly writable artifact with a false
"cannot write" — after already leaving a merged `LANE-DONE: DONELANE-LAUNCH …` line that a
`grep -m1 '^LANE-DONE: '` consumer reads as a verdict. One byte before writing restores the boundary
(`ensure_newline`), in both scripts.

**Relaunching on the same artifact is a supported append** (§2.2: the terminal check is scoped to the
launch, so the old verdict cannot decide the new run *by accident*), and two launches sharing one artifact simply
accumulate two records, newest last — which is why the scoping rule is part of the contract and not an
implementation detail.

Both scripts are **checkout-relative on purpose** (like `heartbeat-launch.sh`): they are not in a farm
array, so the versioned entry point is the one in the agent-infra checkout on the box. `--dry-run`
prints the record and the exact command, and writes nothing.

---

## 3. What this deliberately does NOT do

- **It does not touch a liveness reporter.** No check, sampler or reaper is changed: the fix is the
  record (#4272 §5, first refusal).
- **It does not make a non-terminal exit look terminal.** `1` stays `1`, `124` stays `124`, and a
  killed loop records `143`.
- **It does not need the process table to answer "did it start?"** The one `ps` call classifies the
  launcher's own pid for the `pid_class` field; no reader is required to run it.
- **It does not change the turn loop's budget or retry semantics.**

## 4. Stated limits

- **A signal record lands at the turn boundary.** Bash defers a trap until the current foreground
  command returns, so a `kill -TERM` of the loop alone records `LANE-EXIT rc=143` when the in-flight
  turn returns; a group kill (what a reaper does) ends that turn immediately and records it then.
  Measured on both shapes.
- **A turn that rewrites `$A` loses the lines it overwrote.** While that turn RUNS, the file it just
truncated carries no header at all — the recovery happens at the turn boundary and at exit, so the
window is *the turn's own duration* and inside it the artifact is ambiguous, not "never started"
(§2.2, row 1). After the boundary the loop re-asserts `LANE-LAUNCH`, `LANE-LOOP-ENTER` and the
*current* turn's `started` line, so "did it start?" and "is a turn in flight?" survive — but an
EARLIER turn's own `turn N started` / `turn N ended` pair was destroyed by the rewrite and cannot
honestly be reconstructed. The `lane-record:` note names exactly which lines went missing and marks
where the history is incomplete; everything after it is the loop's own output.
- **An artifact that becomes unwritable mid-lane cannot record its own `LANE-EXIT`.** Every write is
  best-effort by then, so the last readable line is `turn N started` and the lane reads as "inside
  turn N" — wrong in the safe direction for "did it start?", wrong in the unsafe direction for a
  reaper. Stated, not papered over: no in-band write can fix a file that refuses writes.
- **`turn N started` with no terminator stays ambiguous** between "alive in turn N" and "killed in
  turn N". That is a *silence* bound's question (`lane-bound.sh`), not this record's, and this file
  does not pretend otherwise.
- **Record fields are whitespace-terminated.** A brief or artifact path containing spaces is
  recorded verbatim (nothing is lost), but a reader that splits the line on whitespace will
  truncate it at the first space — parse from `brief=`/`artifact=` to the next ` key=` instead.
- **The launch record is written by the launcher.** A lane started by some other path (a raw
  `pi -p`, a harness lane) has no `LANE-LAUNCH`; harness lanes already carry the #3382 registry
  record instead, which is written before the spawn for the same reason.
