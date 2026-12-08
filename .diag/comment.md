## Correction: the `got: 2` row is withdrawn as **mis-cited**, not as **unreachable** — and the mechanism is named

Review P2-1 on this PR is right, and this comment is the correction. The body is **not** edited (it carries
the signed `review recorded:` marker; an edit would wipe the attestation).

### What the body says, and what is false about it

> `got: 2` is also unreachable with the claim in place: `mkdir "$dir"` (`ci_runner_pool.sh:1739`) is the
> serialisation point, and two `mkdir` on one path cannot both succeed. **Deleting the claim is the only
> thing that produces it**

- **The citation was wrong.** Job `142314814881` — the one the withdrawal rested on — **passed** that arm
  in 1.26 s. Withdrawing the row on that evidence was wrong.
- **The shape is live on `main`**, with the claim exactly as shipped:

| field | value |
|---|---|
| sha | `b9fe102473cc187b24d164f3033dedbe9106712e` |
| run / job | `48140635899` / `147740978426` — `script-validate (8)`, `conclusion=failure` |
| shard | `❌ SHARD FAILED (rc 1): scripts/ci_runner_pool.test.sh` |

```
── two concurrent adds for ONE name ──
  ❌ exactly ONE of two concurrent adds for one name succeeds (got: 2, want: 1)
  ❌ the other reports the name unavailable (rc 4), not a second registration (got: 0, want: 1)
  ❌ config.sh ran exactly ONCE for that name (got: 2, want: 1)
  ❌ and exactly one listener runs (got: 2, want: 1)
```

Arm duration `19:24:12.143 → 19:24:13.509` = **1.366 s**. `start_listener` cannot return in under
`RUNNER_START_SETTLE_S=1`, so both adds were inside `start_listener` within that window: the adds
**overlapped**, which the `config.sh` and listener counters independently confirm.

So: withdrawn as **mis-cited**. Deleting the claim is *one* producer of this shape (mutant 1). It is not
the only one — there is a second, and it is in the shipped code.

---

## The mechanism: `mkdir` is a **creation**, not a **held lease**

The body's premise is that `mkdir` serialises the *whole add*. It serialises one instant. `mkdir "$dir"`
is tested **once**, at `scripts/ci_runner_pool.sh:1765`, and ownership is never re-read afterwards. Two
things around it then invalidate the claim:

**(1) `cp -aL "$RUNNER_TEMPLATE/." "$dir/"` (`:1881`) RE-CREATES `$dir`.**
`cp -aL src/. dest/` creates `dest` when it is absent (measured: `cp -aL cptest/src/. cptest/dest/` into a
non-existent `dest` produces it, contents and all). So a pass whose directory disappeared between the claim
and the copy **silently re-establishes the claim** and goes on to `config.sh` (`:1912`) and
`start_listener` (`:1929`). Nothing between `:1765` and `:1912` re-reads ownership, so a pass that has
already lost the name still completes.

**(2) Every release is an unowned `rm -rf "$dir"`** — `:1858`, `:1864`, `:1866`, `:1882`, `:1886`, `:1915`,
`:1925`. Each deletes *the path*, never *the claim this pass created*. A pass that decides to give the name
back therefore also deletes whatever is at that path **at that instant**, including a directory a different
pass claimed in between.

Together: "one complete add per name" is enforced only against interleavings where the only remover of
`$dir` is the pass that created it. Every release site is followed by a `return`, so two launchers alone
cannot complete both — which is exactly why this reds on a loaded 2-vCPU CI runner and not on this box — but
an **outside remover in the un-re-checked window** (an operator `rm -rf`, a racing `reclaim` of that name, a
third `add`'s unowned release) does not stop the pass it hit. It only makes that pass's "claim" a copy.

So the mechanism is **not** "`mkdir` failed to serialise". It is: **`mkdir` succeeded once and was then
treated as a lease that nothing renews and nothing owns.**

### Proven by construction — the mutant pair

New arm (`scripts/ci_runner_pool.test.sh`, "two adds where the claim disappears between mkdir and the
copy"): a `mkdir` shim does the **real** `mkdir` and then a **real** `rmdir` for one named path — the
outside remover landing in the window — while every other `mkdir` (the dot probe, `_tmp`, the private
roots) delegates. Two concurrent adds, then assert on the **property** (`config.sh` at most once, at most
one listener) plus a liveness witness that the seam fired for **both** passes.

**Mutant — pool reverted to `main` `b9fe10247`, test file at this head:**

```
── two adds where the claim disappears between mkdir and the copy ──
  ⛔ both passes' own stderr and rc — this is a SECOND COMPLETE ADD for one name:
     pass a rc=0
     pass b rc=0
  ❌ a claim that disappears before the copy does NOT configure twice (got: 1, want: 0)
  ❌ and it does not start a second listener (got: 1, want: 0)
  ✅ the seam fired for BOTH passes — the claim really was removed between mkdir and the copy
❌ 6 assertion(s) failed, 809 passed   RC=1
```

`pass a rc=0 / pass b rc=0` with two configs and two listeners is **the CI shape, byte for byte**
(`ok=2 taken=0 config=2 listeners=2`). (The other four reds are the known mutA reds: this head's rc-4 probe
arms against `main`'s pool.)

**Fix — same arm, fixed tree at this head `e9f1964c6`:**

```
── two adds where the claim disappears between mkdir and the copy ──
  ✅ a claim that disappears before the copy does NOT configure twice
  ✅ and it does not start a second listener
  ✅ the seam fired for BOTH passes — the claim really was removed between mkdir and the copy
✅ all 815 assertions passed   RC=0
```

### The fix: the claim is stamped and re-verified

- the claim writes `$dir/.claim` with **this pass's nonce** the moment `mkdir` succeeds (`:1839`), and a
  disappearing directory there is `name-unavailable` rc 4, not a template failure;
- ownership is re-read **immediately before `cp -aL`** (`:1878`) and **immediately before `config.sh`**
  (`:1907`) — the copy is where a lost claim used to be silently replaced, so it may not run on a directory
  the pass does not own, and a completed install may not be configured on one;
- every release goes through `claim_release` (`:1668`) and is a no-op unless the stamp is still ours, so a
  pass can no longer delete a claim it does not hold;
- the stamp is removed on success (`:1937`) — a finished runner must not carry this tool's bookkeeping.

That makes the invariant **"a pass configures only the instance dir it created"** a re-read fact rather than
a hope, so a second **complete** add is refused whatever removes the directory. It is not a security
boundary (the name's directory owner could write it anyway): it defends against interleaving.

---

## N-run reproduction on `main` — not reproduced locally

The arm was run **40 times on a scratch checkout pinned at the exact failing sha
`b9fe102473cc`** (`.worktrees/rep4363`, the same arm from that tree):

```
TOTAL n=40 green=40 got2=0 other=0
```

**0/40.** Consistent with the two prior censuses on this box (0/56 by the previous lane: 25 idle, 10 under
40 hogs, 20 pinned to 2 vCPU + 6 hogs). **The trigger is not a property this box can produce**; the
existence of the shape is established by the run above and by the arm's mutant pair, not inferred.

`unverified: which outside remover fires first on a 2-vCPU CI runner` — the candidates the code admits are
an operator/`reclaim` `rm -rf` and a third `add`'s unconditional release. The stderr witness this PR adds
(`cannot-act why=…` / `name-unavailable …`, per launcher, on red) names it in one red, and the new
`name-unavailable … disappeared between the mkdir … and the ownership stamp` line names it at the moment it
happens.

## P3-1 — already fixed on this branch before this lane started; not touched here

The residual (a) enumeration was fixed by `d9fe3555d` ("residual (a) enumerated THREE causes and the
message one screen below named a FOURTH") and then **corrected again** by `577c04724`, whose own message
records a round-5 P3 against that fix: its "the same list" was a SUBSET relation, not an identity
(`box-unresponsive` also names "the parent", where rc 2 is *correct*). That text now enumerates all four
causes, says `FILE OR DIRECTORY`, includes the live peer probe, and states the subset relation explicitly.

An earlier draft of my commit re-cut that paragraph; **it is dropped.** Their reviewed text stands
unmodified, and the only prose I added is the claim-lease rationale at `:1644-1667` and the ownership
messages.

## What this changes about #4282

`#4282` stays open, and its `got: 2` half is now **explained rather than withdrawn**: `mkdir` alone does not
protect a name across the add, and `cp -aL` will re-create a claim that something removed. That is the
second producer the issue's withdrawal denied.

`EXTERNAL: none needed` — no web search, nothing fetched. `RUNG: 3` (web_fetch) unused.
