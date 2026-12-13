Closes #4497
Refs #2741, #4419

## What this fixes

`main`'s `bash-suites (7)` has been red on **every PR** since 2026-12-10, and the failing arm's own
message blamed a redirect that is still present. One anchor, one file, no behaviour change.

`scripts/orchestrator-harness/auto-rail.accounting.test.sh` pinned the candidate search's **whole
argv**:

```sh
s/^[[:space:]]*python3 - "\$repo" "\$RED_CAP" <<.PY. \(.*\)$/\1/p
```

`624d105a` (#4419, *review-gated batch-land*) added a third argument at `auto-rail.sh:2035`:

```sh
python3 - "$repo" "$RED_CAP" "$_rg_mode" <<'PY' 2>> "$LOG" > "$_cand"
```

The anchor then matched **no line**, `search_redirect` was `''`, and the arm reported *"the stderr
redirect is missing"* — `got ''` is the tell — about a line that carries `2>> "$LOG"`. The property was
never broken; the **pin** was.

## Measured

```
$ cd <clean worktree @ origin/main 01b5e224>
$ bash scripts/orchestrator-harness/auto-rail.accounting.test.sh; echo rc=$?
FAIL: the candidate search's stderr must go to $LOG, not to the script's inherited stderr (got '') — …
rc=1
```

| head | result |
|---|---|
| `main 6bef934d6` | **FAIL** |
| `main 01b5e224` | **FAIL** |
| this head | **PASS** (`rc=0`) |

Attribution: `git show 624d105a --name-only | grep -c accounting.test.sh` → `0` — the SUT changed and
its pin did not.

## The change

```sh
s/^[[:space:]]*python3 - "\$repo" "\$RED_CAP"[^<]*<<.PY. \(.*\)$/\1/p
```

`[^<]*` skips added argv. The two arguments whose **meaning** the driven arms above depend on stay
required at the front; the heredoc opener and the redirect stay pinned. Listing `"$_rg_mode"` instead
would re-arm the identical rot for the fourth argument — that option is rejected in the scoping comment
on #4497, along with "drop the arm" (no driven arm asserts where the search's **stderr** goes, and
deleting coverage to get green is barred).

The refusal message also gains the diagnostic it lacked: an **empty** capture now says the anchor matched
no line, instead of blaming a redirect that is there. That confusion is what this defect cost to read.

## Discriminating power — mutation, both directions

| mutation applied | expected | measured |
|---|---|---|
| `2>> "$LOG"` removed from the SUT | FAIL, naming the redirect | **FAIL** — `got '> "$_cand"'` |
| a **fourth** argv added (`"$INTERVAL"`) | PASS | **PASS** |

Row 2 is the row that matters: it is the exact class of change that broke this arm, and the repaired
anchor is immune to it while still reddening on the property's removal.

## Verification

- `bash -n scripts/orchestrator-harness/auto-rail.accounting.test.sh` → OK
- `bash scripts/orchestrator-harness/auto-rail.accounting.test.sh` → `rc=0`, `PASS`
- both mutation rows above, re-run at this head
- `bash scripts/check-no-sigpipe-grep.sh` → `rc=0` (added lines are comments; no producer piped into a
  quiet `grep`)

## Not fixed here — recorded, not implied

- `bash-suites (7)` also carried `cell-dispatch-recv.test.sh` (`65 passed, 1 failed`, arm T4b) on
  #4481's head, while the same suite is `66 passed, 0 failed` locally (`main 01b5e224`). A **second,
  ambient-suspect** red in the same shard — recorded on #2741.
- `main`'s `test` red (`tools/fleet/test_remote_dispatch.py::test_const_locate_refuses_a_hostile_script`)
  is fixed by **#4481**, not here.

## Why this PR exists at all

The drainer brief's step 3 says *"only `bash-suites`/`sigpipe-grep` red → those causes are already fixed
on main, the check-runs are stale, just `update-branch`"*. For **this** shard that premise does not hold:
refreshing a branch cannot clear a red that `main` itself carries. This is that red's fix.

## RESEARCH FIRST

- **INTERNAL:** issue **#4497** (this fix) and **#2741** — whose 2026-12-13T01:27Z comment already
  recorded this exact measurement, and explicitly handed off its *fix* (*"Fixing (1) on main … is what
  unblocks the whole chain"*). Commented there rather than filing a peer for the class;
  #4497 exists because `pipeline-compliance` check (a) needs a closable ref. Also read:
  `624d105a` (#4419) which introduced the argv change, `tools/fleet` chain in #4481's PR, and
  `scripts/check-pipeline-compliance.sh` checks (a)/(b)/(e).
- **EXTERNAL:** the pattern is a **text-pin that reads a line it does not own**. Fetched the GNU sed
  manual's BRE syntax page (`https://www.gnu.org/software/sed/manual/html_node/BRE-syntax.html`) and
  confirmed the two facts the repair rests on: `[^ list ]` is a standard BRE bracket expression (a
  negated single-character class) and `*` applies to "a bracket expression" as well as to an ordinary
  character. So `[^<]*` is legal portable BRE — not a GNU extension — and it cannot swallow the `<<`
  heredoc opener. The manual also warns that GNU extensions need `--posix` awareness; this anchor uses
  none, so it behaves the same on mawk/BSD/`--posix` contexts.
- **RUNG:** 3 — `web_fetch` (primary source: GNU sed manual). No MCP/search spend.
- **CONTRADICTION TEST:** the only recorded decision reaching this file is `auto-rail.accounting.test.sh`'s
  own in-file ruling that these pins are **labelled as TEXT** and exist to catch a revert of a specific
  named defect (*"unredirected it lands in launchd's StandardErrorPath, the channel this file documents as
  the grave of the original defect"*). This change honours that decision — the redirect stays pinned — and
  **no** recorded decision requires the pin to enumerate argv. No owner ruling, plan-doc section, decision
  comment or Tortoise point was found that this contradicts.
