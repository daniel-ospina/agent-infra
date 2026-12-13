<!-- issue-scoping: agent-infra#4497 — micro, single-anchor repair, no design space -->

## Scoping (`issue-scoping` — micro path, applied inline)

This is a **micro** change: one `sed` anchor in one test file, no behaviour change to any shipped
script. The double diamond is recorded in one pass rather than dispatched, and the reason is stated so a
reader can disagree: there is no solution space to diverge over — the anchor either matches the SUT line
or it does not, and both directions are decided by measurement below.

### Problem (converged)

`scripts/orchestrator-harness/auto-rail.accounting.test.sh` anchored its candidate-search arm on the
heredoc's **complete argv**:

```sh
s/^[[:space:]]*python3 - "\$repo" "\$RED_CAP" <<.PY. \(.*\)$/\1/p
```

`624d105a` (#4419) added a third argument to the SUT (`auto-rail.sh:2035`,
`python3 - "$repo" "$RED_CAP" "$_rg_mode" <<'PY' 2>> "$LOG" > "$_cand"`). The anchor then matched
nothing, `search_redirect` was `''`, and the arm reported a **missing stderr redirect on a line that
still carries one**. Deterministic red on `main` at `6bef934d6` and `01b5e224`, so `bash-suites (7)` is
red on every PR.

### Alternatives considered

| option | verdict |
|---|---|
| list the third argument in the anchor (`"$RED_CAP" "\$_rg_mode" <<.PY.`) | **rejected** — cannot be defended: it re-arms the same rot for the fourth argument. The next refactor reds main again, and nothing in the diff that breaks it is wrong. |
| drop the arm (the property is exercised by the driven arms) | **rejected** — the property is *not* exercised elsewhere: no driven arm asserts where the search's **stderr** goes, and that is the channel the file documents as the grave of the original defect. Deleting coverage to get green is the failure mode AGENTS.md names outright. |
| assert on the whole line with a `case` glob | **rejected** — a `<<'PY'` literal through a shell glob is unreadable and easy to get subtly wrong; the `[^<]*` gap is the same tolerance in the shape the file already uses. |
| **widen the anchor's ARGV gap, keep the redirect pinned** | **chosen** — the arm pins the property, not the argv; an added argument is a legitimate refactor of a line the test reads. |

### Discriminating power — proven by mutation, not asserted

| mutation applied | expected | measured |
|---|---|---|
| `2>> "$LOG"` removed from the SUT | FAIL, naming the redirect | **FAIL** (`got '> "$_cand"'`) |
| a **fourth** argv added (`"$INTERVAL"`) | PASS | **PASS** |

The second row is the row that matters: it is the exact class of change that broke this arm, and the
repaired anchor is now immune to it while still reddening on the property's removal.

### Complexity

`micro` — one file (`scripts/orchestrator-harness/auto-rail.accounting.test.sh`), one anchor, and a
message clause. No runtime code (`extensions/**/*.ts|js`, `bin/*.js`) is touched, so check (e) does not
apply; no `complexity:standard/complex` label, so no plan doc is required.

### Verification plan

- `bash -n` on the edited suite.
- `bash scripts/orchestrator-harness/auto-rail.accounting.test.sh` → `rc=0`, `PASS`.
- Both mutation rows above, re-run at the final head.
- `bash scripts/check-no-sigpipe-grep.sh` → `rc=0` (the added lines are comments; no producer piped
  into a quiet `grep`).
- `bash scripts/check-pipeline-compliance.sh` against this PR once it exists.

### Out of scope, stated rather than implied

- `bash-suites (7)` also carried `cell-dispatch-recv.test.sh` in CI (`65 passed, 1 failed`, arm T4b) on
  #4481's head while the same suite passes `66 passed, 0 failed` locally. That is a **second,
  ambient-suspect** red in the same shard and it is **not** fixed here — recorded on #2741.
- `main`'s `test` red (`tools/fleet/test_remote_dispatch.py::test_const_locate_refuses_a_hostile_script`)
  is fixed by **#4481**, not here.
