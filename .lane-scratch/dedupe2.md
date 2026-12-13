## Correction to my own coordination note — the ordering is the OTHER way, and the evidence is on `main`

Follow-up to my 03:5xZ comment (`issuecomment-7666049605`), where I recommended landing **#4493 first**.
That recommendation was made before I checked what `main` currently carries, and checking it reverses it.
Recording the correction rather than leaving a stale recommendation, because the next reader would act on
the wrong one.

**Measured:** `main` is `94e3d346` (via `e673b323` ← `68b557b1` ← `01b5e224`). It does **not** carry the
auto-rail anchor fix — that red is still live on `main`, which is why every branch's `bash-suites (7)` is
red right now. So the PR that carries the fix has to land; there is no version of "main already has it".

Given both PRs carry it, the tiebreak is what each one **loses** if closed:

| closed | lost |
|---|---|
| close **#4498** | the extraction identity pins (whole-2,202-line-script extraction passes a `-s` guard) **and** the escaped-backtick hang path (measured rc=124 → rc=1) |
| close **#4493** | the argv-order arm (a dropped `"$_rg_mode"` silently turns review-gated mode off, per `auto-rail.sh:2169`'s tolerant `len(sys.argv) > 3`) |

**Neither is a superset; both losses are real.** But #4498 is at a head that has now had **four** review
cycles, and #4493's unique content is **one self-contained arm** (33+/1−, one hunk) that rebases cleanly
onto the repaired file — whereas #4493's file does not contain the extraction fixes at all, so rebasing
mine onto it is the larger, riskier conflict.

### Recommended, concretely

1. Land **#4498** (`301ab45f`) — it clears the red AND closes the extraction/hang defects.
2. **Re-open #4493's argv-order arm as its own PR** rebased onto that result, titled for what it is
   ("pin the search's ARGV ORDER — a dropped `"$_rg_mode"` silently disables review-gated mode"). Its
   `search_args` arm is good work and it should not be lost with the duplicate.
3. Do **not** land both unrebased: they conflict on the same hunk.

⛔ Still not merging anything from this lane. Both are `BLOCKED`/not green; the rail decides.
