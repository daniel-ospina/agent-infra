## The defect, in one line

`scripts/orchestrator-harness/auto-rail.accounting.test.sh`'s candidate-search arm pins the heredoc's
**whole argv**, so `624d105a` (#4419) adding a third argument reddened `main`'s `bash-suites (7)` on
**every PR** — and the arm's own message blames a redirect that is still there.

## Measured

```
$ cd <clean worktree @ origin/main 01b5e224>
$ bash scripts/orchestrator-harness/auto-rail.accounting.test.sh; echo rc=$?
FAIL: the candidate search's stderr must go to $LOG, not to the script's inherited stderr (got '') — …
rc=1
```

`(got '')` is the tell: the sed anchor matched **no line at all**. It anchored on

```sh
s/^[[:space:]]*python3 - "\$repo" "\$RED_CAP" <<.PY. \(.*\)$/\1/p      # test, before this fix
```

and `624d105a` (#4419, *"review-first & review-gated batch-land"*) changed the SUT's line to

```sh
python3 - "$repo" "$RED_CAP" "$_rg_mode" <<'PY' 2>> "$LOG" > "$_cand"   # auto-rail.sh:2035
```

The property the arm exists to protect — **stderr goes to `$LOG`, not to launchd's `StandardErrorPath`**
— is intact on that line. Only the argv list grew. So this is an over-block produced by a pin that
tolerates no legitimate refactor of the line it reads, not a regression in `auto-rail.sh`.

Attribution, measured:

| head | `auto-rail.accounting.test.sh` |
|---|---|
| `main 6bef934d6` | FAIL |
| `main 01b5e224` | FAIL |

Introduced by `624d105a` on 2026-12-10; that commit touched `auto-rail.sh` and **not** the test
(`git show 624d105a --name-only | grep -c accounting.test.sh` → `0`).

## Why it matters beyond one shard

`bash-suites (7)` is red on every open PR for this reason. It is one of the base-owned reds recorded on
**#2741** (*"reds no PR causes, so the rail refuses every PR and the queue cannot drain"*) — see that
issue's 2026-12-13T01:27Z comment for the full red set and the dependency chain. This issue is the
**fix** for that one red; #2741 stays the aggregation for the class and is not superseded by this.

## Fix

Widen the anchor so an added argument cannot red it, while keeping the property pinned:

```sh
s/^[[:space:]]*python3 - "\$repo" "\$RED_CAP"[^<]*<<.PY. \(.*\)$/\1/p
```

`[^<]*` skips anything between the two arguments whose meaning the *driven* arms above depend on and the
heredoc opener. The arm stays discriminating — verified by mutation, both directions:

| mutation | expected | measured |
|---|---|---|
| drop `2>> "$LOG"` from the SUT | FAIL (capture becomes `> "$_cand"`) | **FAIL**, naming the redirect |
| add a **fourth** argv (`"$INTERVAL"`) | PASS (tolerance) | **PASS** |

The arm's message also gains the diagnostic it lacked: an **empty** capture now says the anchor matched
no line, instead of reporting a missing redirect on a line that has one. That is what cost the two
minutes this defect took to read.

## Scope

One file, one anchor, no change to `auto-rail.sh`'s behaviour.
