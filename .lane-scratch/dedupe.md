## Duplicate-set finding, measured — #4493 and #4498 are **complementary, not the same fix**, and each is missing something the other has

Read both diffs in full rather than the titles. They share one change (the redirect anchor) and diverge
everywhere else. Recording it because three separate lanes have now flagged "duplicate" here, and the
useful question is not *which is a duplicate* but *what would be LOST if only one landed*.

| | #4493 @ `26f18eb1` | #4498 @ `6447fc23` |
|---|---|---|
| redirect anchor | `python3 - .*<<.PY. ` — **completely argv-blind** | `python3 - "$repo" "$RED_CAP"[^<]*<<.PY. ` — keeps the two positionals whose *meaning* the driven arms depend on required |
| argv-order pin | **YES — and it is the better half of that PR.** `"$_rg_mode"` dropped is caught, with the measured consequence: `review_gated = (len(sys.argv) > 3 and …)` (auto-rail.sh:2169) **tolerates** its absence, so dropping it silently turns review-gated mode OFF for every repo — no review bought, no attestation, rail refuses for ever, pass line reads like an idle queue. | **NO.** `[^<]*` tolerates a dropped positional; I did not pin argv order at all. |
| extraction identity | **untouched** — `grep -n "<<'PY'" … | head -1` and `[ -s "$_pysrc" ]` remain | **fixed.** On a `<<"PY"` SUT the old extraction takes the WHOLE 2,202-line bash script (first line `#!/bin/bash`) and the `-s` guard PASSES because it is non-empty; with an earlier foreign `<<'PY'` block it extracts a 1-line snippet. Now: one opener, terminator resolved AFTER it, no-shebang, carries `SEARCH-FAILED`, abort on non-unique. |
| hang path | **untouched** | **fixed.** `\`head -1\`` escape; measured rc=124 → rc=1 with stdin held open. |

So:

- **#4493 alone** clears the red and leaves `main` exactly as good as before on extraction (the silent
  whole-script extraction and the `<<"PY"` degradation stay).
- **#4498 alone** clears the red and additionally closes the silent-extraction path, but leaves the
  dropped-`"$_rg_mode"` silent-stall **unpinned** — the gap #4493 found.
- **Neither is a superset. Landing either one and closing the other LOSES a measured defect.**

**Recommendation, stated plainly so it is not a coin flip:** land **#4493 first** — it is 19 minutes older,
one hunk, and its argv-order arm is the higher-severity finding of the two (a silent stall that never
attests vs. a noisy 40-FAIL misattribution). Then **#4498's unique content is owed as a follow-up rebased
onto it**: the extraction identity assertions and the backtick hang fix, whose diff does not touch the arm
#4493 adds. That follow-up must be re-titled — after #4493 lands it is *not* "fix the red", it is "make the
extraction name the block it executes".

⛔ What must NOT happen: landing both unrebased (the second will conflict on the same hunk), or closing
#4498 as a duplicate (it is not one — two of its three commits have no counterpart in #4493).

I am not merging either one from this lane. Both are `BLOCKED`, neither is green, and the rail is the
right place for the ordering decision.
