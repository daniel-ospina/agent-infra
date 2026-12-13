## Fixed — the `bash-suites (7)` `auto-rail.accounting.test.sh` red is a stale text anchor; **PR #4498** carries the repair

Recording the resolution against the 01:27Z measurement above, so the next reader does not re-derive it.
Issue **#4497** holds the detail and the PR closes it.

**Root, measured:** the arm anchored on the heredoc's *complete argv* —

```sh
s/^[[:space:]]*python3 - "\$repo" "\$RED_CAP" <<.PY. \(.*\)$/\1/p     # before
s/^[[:space:]]*python3 - "\$repo" "\$RED_CAP"[^<]*<<.PY. \(.*\)$/\1/p  # after
```

`624d105a` (#4419) added a third argument at `auto-rail.sh:2035`
(`python3 - "$repo" "$RED_CAP" "$_rg_mode" <<'PY' 2>> "$LOG" > "$_cand"`), the anchor matched **no line**,
and the arm reported a *missing stderr redirect* on a line that still carries one. `got ''` is the tell.
`git show 624d105a --name-only | grep -c accounting.test.sh` → `0`: the SUT changed, its pin did not.

**So the premise in the drainer brief ("those causes are already fixed on main, just `update-branch`") is
confirmed false for this shard — and the fix is one anchor, not a rebase.** Both directions verified by
mutation: drop `2>> "$LOG"` → the arm FAILS naming the redirect; add a *fourth* argv → the arm PASSES.

**Still outstanding for shard 7, and NOT fixed by #4498** (it is a different head, and the measurement is
ambiguous enough that it must not be claimed):

- `cell-dispatch-recv.test.sh` arm `T4b` failed in CI on #4481's head (`65 passed, 1 failed`) while the same
  suite is `66 passed, 0 failed` locally at `main 01b5e224`. Ambient-suspect; needs a CI-side repro before
  anyone calls it a defect.
- `main`'s `test` red (`test_const_locate_refuses_a_hostile_script`) is #4481's to close, per the dependency
  chain in the 01:27Z comment.

**One correction to that comment's chain**, measured 2026-12-13T01:42Z: it lists #4484 as *"fixes a
different `bash-suites` red, and must land soundly"* — true, but it is the **`disk-admission.test.sh` arm J**
red, which is a **third** base-owned red in the same class (a suite that is red on every PR for no PR's
fault). The full shard-blocking set as measured is therefore: `auto-rail.accounting.test.sh` (fixed by
#4498), `disk-admission.test.sh` arm J (#4484), `cell-dispatch-recv.test.sh` T4b (ambient-suspect, no fix
yet).
