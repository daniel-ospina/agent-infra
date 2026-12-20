> **Step 2/5** | ← requires: `01-preflight.md` | → next: `03-code-review.md`

# Commit + Pull Request

## Step 0 — Memory & documentation write-back (pre-commit, IN THE WORKTREE)

**Run this BEFORE staging.** The memory/doc write-back is part of the change, so it
rides the PR — and the pre-commit moment in your own worktree is the **only** moment
a safe target for it exists (#648).

> **Why it cannot wait for `05-cleanup.md` Step 4.** That step runs AFTER the merge,
> and `05-cleanup.md` Step 3.8 tears this session's worktree down immediately after
> the merge. The only checkout left in reach is the shared hub — which, in a
> multi-session fleet, is on a parallel session's branch and/or carrying their
> uncommitted work. Writing `MEMORY.md` there is a destructive cross-session write:
> main-worktree-guard blocks it (#618/#621/#625), and before that guard the same
> append silently destroyed a parallel session's 3 uncommitted `MEMORY.md` lines
> (the #644/#623 incident recorded in #648). Post-merge there is no safe target —
> the write belongs here.

1. **Code gotcha?** Did this change surface something that bit you mid-code and would
   bite the next agent? Append ONE line to `MEMORY.md` **in this worktree**, in the
   `AGENTS.md` § Memory Hygiene format:
   `[category]: [what broke] → [root cause] → [the fix]`
   Keep `MEMORY.md` at/under its 150-line cap — append, never rewrite another
   session's line; if you must trim, trim the stalest entry and say so in the commit.
   `MEMORY.md` is a shared file, so two parallel lanes appending will conflict at
   merge: resolve it the way the file's contract requires — **keep BOTH lines** (an
   append-only file has no other correct resolution), and never drop a line you did
   not write.
2. **Documented behaviour changed?** A feature, an API, a workflow, or a skill's own
   steps → update the owning `docs/` file (or `skills/**`) **in this worktree**.
3. **Nothing surfaced?** Skip silently. A memory line with no gotcha behind it is
   noise, and a speculative doc edit is padding.

Self-review what you wrote before it is staged:

```
For each memory/doc change:
  ✓ Factually correct given the work done?
  ✓ Complete — nothing important omitted?
  ✓ Not excessive — no padding or speculation?
If any ✗: fix and re-review; loop until all ✓
```

Stage these files with the rest of the change in Step 1 — one commit set, one review,
one VGATE verification. The same rule applies inside a `03-code-review.md` fix loop:
a gotcha a reviewer surfaced belongs in that fix commit, not after it. **Do NOT add
them after the review:** the verification gate hashes staged file content, so a doc
set staged post-verification fails with "Hash mismatch (file changed since
verification)" and forces a re-verify of the whole set.

## Step 1 — Commit + Draft PR

```bash
# Pre-lint before staging so lint-staged's stash backup/restore cycle is a no-op
npx eslint --fix <relevant files>

# Stage relevant files (specific paths, not git add -A)
git add <relevant files>

# Commit — the message goes to a file, and the commit reads that file with -F.
# ⛔ NEVER `git commit -m "…"`. NEVER a heredoc. Both let the shell parse the
#    message before git sees it — see "⛔ Commit messages" below.
# #729: never /tmp/commit-msg-<branch>.md — a branch name is unique per repo,
#       not globally, so concurrent sessions in different repos collide there.
#       The file goes in a REPO+WORKTREE-UNIQUE temp dir, keyed by the cksum of
#       the absolute git dir.
#       ⛔ NOT under `.git/`: main-worktree-guard freezes `.git/…` writes as
#          "hub git-metadata" for every unhatched session (the fleet default for
#          `task` children), so that write is blocked.

# ── CALL 1 of 4: learn the path ─────────────────────────────────────
echo "${TMPDIR:-/tmp}/pi-commit-msg-$(git rev-parse --absolute-git-dir | cksum | cut -d' ' -f1)/$(git rev-parse --abbrev-ref HEAD | tr '/' '-').md"
# → e.g. /var/folders/…/T//pi-commit-msg-493983288/fix-729-commit-msg-path.md
#   (macOS $TMPDIR already ends in `/`, so the real output has `T//pi-…` — a
#    duplicate separator every tool collapses; harmless.)
#   `tr '/' '-'` sanitizes a slash-bearing branch; the cksum is per-repo AND
#   per-worktree (`--absolute-git-dir` differs per linked worktree).

# ── CALL 2 of 4: `write` the message to that path (the write tool bypasses bash) ──
#   <type>(<scope>): <subject>
#
#   Closes #ISSUE_NUMBER

# ── CALL 3 of 4: commit ─────────────────────────────────────────────
# ⛔ Do NOT assign MSG in this call. Two independent reasons:
#    (a) every bash call is a FRESH SHELL, so a `MSG=…` set in CALL 1 is unset
#        here — `-F "$MSG"` would read an EMPTY path, and `rm -f "$MSG"` would
#        silently delete nothing (this is exactly what orphaned 12 message files);
#    (b) assigning a variable in the same call as the commit is refused by the
#        verification gate as an "in-batch mutation chain".
#    Inline the substitution instead — self-contained and gate-safe:
git commit -F "${TMPDIR:-/tmp}/pi-commit-msg-$(git rev-parse --absolute-git-dir | cksum | cut -d' ' -f1)/$(git rev-parse --abbrev-ref HEAD | tr '/' '-').md"

# ── CALL 4 of 4: delete the message file (re-derive; never reuse a variable) ──
rm -f "${TMPDIR:-/tmp}/pi-commit-msg-$(git rev-parse --absolute-git-dir | cksum | cut -d' ' -f1)/$(git rev-parse --abbrev-ref HEAD | tr '/' '-').md"
```

**IMPORTANT — commit timeout:** Always run `git commit` **foreground** with `timeout: 300000` (5 minutes minimum). Never set `run_in_background: true` for `git commit`. Never use a timeout below 300 seconds. The pre-commit hook (lint-staged running ESLint on staged TS files) takes 20–90 seconds. Killing it mid-run orphans the lint-staged backup stash and leaves `.git/index.lock` behind — causing exit code 128 on every subsequent commit until the lock is manually removed. This timeout rule also applies to all fix-loop `git commit` calls in Steps 2 and 2.5.

### ⛔ Commit messages: `-F` always — never `-m`, never a heredoc

`git commit -m "…"` is the *same* hazard as the heredoc #194 banned — **the
shell parses the message before git ever sees it.** Inside double quotes,
backticked spans are command substitution, `$VAR`/`$(…)` expand, and `${…}` /
`{{ }}` break. The substitution usually yields an **empty string**, so the
failure is silent: git accepts the mangled message and only a human reading the
log sees the hole. Both of these happened while landing #640 (#668):

```sh
# source message contains a backticked span
#   … key matching via keyRe() which tolerates `key :` — and anchors …
git commit -m "fix(ci): … keyRe() which tolerates \`key :\` — and anchors …"
# COMMITTED AS (span eaten, silent):
#   … keyRe() which tolerates  — and anchors …

# the substitution actually runs:
#   bash: key: command not found
git commit -m "fix(ci): … set the binding to \`|| true\` …"
```

Both mangles were pushed before anyone noticed and each cost an `--amend` +
force-push. Author the message with the **`write` tool** — it bypasses bash
entirely, so nothing in the message is ever interpreted:

```bash
# Resolve the per-repo message path (#729) — worktree-aware, collision-free.
# This is CALL 1; the path must be known before the `write` tool can be used.
# Echo the substitution rather than assigning a variable: a `MSG=…` set here
# would be UNSET in the call that commits, which is how the empty-path bug
# happened in the first place.
echo "${TMPDIR:-/tmp}/pi-commit-msg-$(git rev-parse --absolute-git-dir | cksum | cut -d' ' -f1)/$(git rev-parse --abbrev-ref HEAD | tr '/' '-').md"
# → /var/folders/…/T//pi-commit-msg-493983288/fix-668-commit-msg.md
#   (in a linked worktree: that worktree's own gitdir under .git/worktrees/)
```

```text
write  <the absolute path printed above>

  fix(commit-workflow): ban -m commit messages + flag mangled ones (#668)

  `git commit -m "…"` lets the shell eat backticked spans before git sees
  them: the message "which tolerates `key :` — and anchors" commits as
  "which tolerates  — and anchors". New commit-msg hook warns on the
  signature: unbalanced backticks or a doubled space where code should be.

  Closes #668
```

```bash
# then, in bash — the message never appears on the command line.
# This is a SEPARATE call, so no variable survives: inline the substitution.
# (Assigning MSG here would ALSO be refused by the verification gate.)
git commit -F "${TMPDIR:-/tmp}/pi-commit-msg-$(git rev-parse --absolute-git-dir | cksum | cut -d' ' -f1)/$(git rev-parse --abbrev-ref HEAD | tr '/' '-').md"

# separate call — re-derive the path, never reuse a variable:
rm -f "${TMPDIR:-/tmp}/pi-commit-msg-$(git rev-parse --absolute-git-dir | cksum | cut -d' ' -f1)/$(git rev-parse --abbrev-ref HEAD | tr '/' '-').md"
```

`git commit -m` and heredocs are forbidden **everywhere** (commit messages, PR
bodies, issue comments) — the rule is about the message crossing the shell, not
about heredocs specifically.

### Mangled commit message — repair

The `.husky/commit-msg` hook warns when it sees the signature of a lost shell
substitution (unbalanced backticks, or a doubled space where inline code should
be). By default it merely warns — both signatures have realistic false
positives (a lone backtick in prose; an aligned code block) — so a warning is a
prompt to *look*, not a failure. `COMMIT_MSG_MANGLE_STRICT=1` makes it fatal.

On a hit:

1. **Not pushed yet** — amend before anything else:
   ```bash
   # `write` the corrected message to the same path first, then amend.
   # Inline the substitution: a separate call, and no variable assignment
   # may share a call with the commit (#729).
   git commit --amend -F "${TMPDIR:-/tmp}/pi-commit-msg-$(git rev-parse --absolute-git-dir | cksum | cut -d' ' -f1)/$(git rev-parse --abbrev-ref HEAD | tr '/' '-').md"
   ```
2. **Pushed, branch under review** — do **not** silently force-push the
   rewritten message. Post a correction note on the PR/issue (what was wrong,
   what it now says), *then* `git push --force-with-lease`. A silently rewritten
   record is exactly what happened twice on #640; a visible correction is the
   point.
3. **Pushed, not under review** — `git commit --amend -F …` then
   `git push --force-with-lease` is safe.

```bash
# Push and open as DRAFT
git push -u origin <branch>
# ⛔ Same rule as the commit message: never pass the PR body through the shell.
#    `--body "…"` and `--body "$(cat <<'EOF' …)"` both let the shell eat
#    backticked spans / expand `$()` and `{{ }}`. Write the PR body to a temp
#    file with the `write` tool and pass --body-file, then remove the file.
#    ⛔ NOT /tmp/pr-body-<branch>.md (#729): a branch name is unique per repo, not
#       globally, so four repos on `fix/700-review-cap` collide there and
#       `gh pr create` publishes ANOTHER repo's PR description. Same derivation
#       as the commit message, with a distinct `pi-pr-body-` prefix:
#   ${TMPDIR:-/tmp}/pi-pr-body-$(git rev-parse --absolute-git-dir | cksum | cut -d' ' -f1)/$(git rev-parse --abbrev-ref HEAD | tr '/' '-').md
#   ## Summary
#   - <bullet 1>
#   - <bullet 2>
#
#   Closes #ISSUE_NUMBER
gh pr create --draft \
  --base main \
  --title "<title>" \
  --body-file "${TMPDIR:-/tmp}/pi-pr-body-$(git rev-parse --absolute-git-dir | cksum | cut -d' ' -f1)/$(git rev-parse --abbrev-ref HEAD | tr '/' '-').md"
rm -f "${TMPDIR:-/tmp}/pi-pr-body-$(git rev-parse --absolute-git-dir | cksum | cut -d' ' -f1)/$(git rev-parse --abbrev-ref HEAD | tr '/' '-').md"
```

The PostToolUse hook fires on `gh pr merge` as a safety net for manual merges outside commit-workflow. Step 2 is the primary code-review gate.

### `--admin` merges: `scripts/admin-merge.sh` is the REQUIRED path (#930)

`gh pr merge --admin` bypasses required checks by design, so nothing makes it
*safe*: it cannot tell a check already red on `main` from a NEW failure the PR
introduces. tortoise #3420 merged at 08:15 carrying
`tests/test_markers.py::test_no_redirect_stems_registry_exact` — a test that was
**not** in main's failing set — and main ratcheted redder. A convention is what
produced that; this is a rail.

**Never run `gh pr merge --admin` directly.** The `review-enforcer` merge gate
REFUSES a raw `--admin` merge that carries no head-bound evidence comment, and
the evidence is bound to the head SHA — so **every push invalidates it**.

```bash
# The MANDATED path (linked worktrees must invoke the installed ~/.pi/agent copy, #3567).
# Computes the failing set, refuses a genuinely new failure,
# posts the head-bound evidence, and only then runs `gh pr merge --admin`.
# Extra flags (--squash, --rebase, --delete-branch, …) pass through.
~/.pi/agent/scripts/admin-merge.sh <PR> --squash

# Inside, it is:
#   pr-fails.txt   ← scripts/ci-failure-set.sh --commit <head>   # the head SHA,
#                    the exact revision the evidence marker binds to
#   main-fails.txt ← scripts/ci-failure-set.sh --main-union 10   # the UNION
#   comm -23 pr-fails.txt main-fails.txt   ⇒ must be EMPTY
#   non-empty → re-run the PR's failed jobs once (pass-on-retry = flaky, not new)
#   residual non-empty → BLOCK: prints the list, exits non-zero, does NOT merge
#
# Both sides are lane-filtered (by default to the SAME workflow — `python-ci.yml`,
# `--workflow` to move the PR side, `--baseline-workflow` to move the base side
# independently; see below), and the rail BLOCKS unless the lane has actually
# TESTED the head — a run that is queued, or one that finished `cancelled`,
# exercised nothing, so an empty failing set would prove nothing.
#
# A lane is only usable if it runs on BOTH sides. The rail also BLOCKS when the
# lane never tested `main`, because the certificate claims "every failure here is
# already red on main" — that claim IS a comparison, and an empty baseline
# absorbs nothing, so a pre-existing failure would be charged to the PR. This
# matters for repos that split their lanes by TRIGGER: agent-infra's `ci.yml` is
# `pull_request`-only and `ci-main.yml` is `push`-only, so the PR lane has NO runs
# on main BY CONSTRUCTION (`gh run list --branch main --workflow ci.yml` → `[]`)
# and cannot be its own baseline. The rail reports that as the first-class state
# `BASELINE-INAPPLICABLE` and names three remedies, in order of preference:
#   1. ONE lane that runs on both sides — `--workflow <spanning-lane>` alone, no
#      `--baseline-workflow`: both sides are then read from the one population that
#      exists, exactly as the rail always did. This is the cheapest correct fix.
#   2. `--baseline-workflow <main-lane>` — the workflow whose runs on the base
#      branch form the BASELINE, named independently of `--workflow` (the PR's
#      lane). agent-infra: `--workflow ci.yml --baseline-workflow ci-main.yml`.
#      The value of two names is the PROVENANCE of the measurement: the reference
#      is drawn from a lane that measures main, and the posted evidence says
#      which one. (A widened union can reach a verdict too — it is the sample's
#      composition, decided by whatever traffic main carries, that makes it the
#      wrong population.)
#   3. If NO workflow of the repo measures main, the rail CANNOT judge it and no
#      flag changes that: it is a decision, not a knob. The audited
#      `AGENT_ADMIN_MERGE_OVERRIDE=1` route is a BYPASS, not a wider sample.
# `--any-workflow` cannot be supplied AS a baseline (`--baseline-workflow any` is
# refused by name) and the refusal no longer OFFERS it as the way to one — but the
# precise claim matters: with NO `--baseline-workflow`, `--any-workflow` still
# supplies the base side exactly as before, including when the rail's own #1614
# lane-applicability fallback sets it with no operator flag. It widens the base side
# to EVERY workflow on main, and that sample is satisfied by runs that measure
# nothing (measured on main's 200-run window: 187 `Pipeline Compliance` —
# `issue_comment`, 148 skipped, 38 success, 1 other — 7 detector, 6 `CI on main`; the
# widening stopped at width 40 with 11 "measurements" = 8 bookkeeping + 2 detector +
# 1 code-lane run).
#
# A VACUOUS comparison is NOT a certificate (#1319). `PR failing: 0 | main
# failing: 0` is an ABSENCE of a measurement, not a clean one: the two zeros mean
# "both lanes were green" only if both sides ran the SAME lane. tortoise #4263
# merged on exactly that line while its tier-2 PR lane had SKIPPED shards main's
# push lane runs; the failure lived in one of them, so it could appear in
# NEITHER set, and the merge reddened main's required check for the whole fleet
# (#4457). The rail therefore REFUSES a vacuous comparison — verdict `NOT
# COMPARABLE`, distinct from "compared, clean" and "compared, dirty" — unless
# the PR demonstrably EXECUTED every test shard main's lane executed, and it
# fails CLOSED: an unreadable shard list is never read as "the same lane". The
# refusal NAMES both lanes. Remedy: run the FULL lane for the head — the shards
# named in the refusal are what main measures. If this repo's test shards are not
# named `test*`, set `ADMIN_MERGE_LANE_JOB_PREFIX` to the prefix they use.
#
# A repo whose PR lane CANNOT run a shard main's push lane runs (a trigger-split
# repo — this one: main's push calls the reusable `python-ci.yml` and no PR lane
# does, #1349) is NOT excused by a flag. `ADMIN_MERGE_LANE_PARITY=declared-off` is
# still accepted and still RUNS the comparison, but it no longer certifies: the
# evidence gate refuses a vacuous certificate without the positive
# `lane parity: PR ⊇ main` line (`verify-admin-merge-evidence.sh` clause 5), so
# that escape posted evidence the merge shim then refused and retracted — a merge
# path that reported certified and ended unmerged (#1439). Both values now REFUSE,
# and the refusal names the route that does work: `AGENT_ADMIN_MERGE_OVERRIDE=1`,
# which bypasses the certificate rather than faking one. Any other value is
# refused at startup, so a typo cannot read as 'off'. Narrowing
# `ADMIN_MERGE_LANE_JOB_PREFIX` is NOT the escape: it removes the excluded shard
# family from the gate, which is the family the gate exists to protect.
```

⚠️ The baseline is the **union of main's last N runs** (default 10), never a
single run. tortoise #3469: raw `comm -23` reported 1 unique failure while the
true value was 0 — `test_import_wrong_key_422` and
`test_import_count_mismatch_422` share one assertion and *which sibling trips
depends on execution order*, so main fails each in different runs. A single-run
baseline hard-blocks a SAFE merge, and a gate that false-blocks once gets
disabled — which is how a convention comes back.

Deliberate operator use only: set `AGENT_ADMIN_MERGE_OVERRIDE=1` (or the
`ELDATO_ADMIN_MERGE_OVERRIDE` alias) — the same escape-hatch convention as
`AGENT_SKIP_REVIEW_GATE`, and audited as `admin_merge_override`. The post-merge
detector (`.github/workflows/admin-merge-detector.yml`) still runs and files an
issue whenever a merge to main carried unique failures.

## Step 1.5 — Fallback Tier Classification (only if TIER = unknown)

Skip if TIER was resolved in pre-flight. Proceed directly to the auto-reclassification check below.

Inspect the PR diff for tier signals:

```bash
# List changed files
gh pr diff <PR_NUMBER> --name-only

# Count added lines (for Micro threshold — additions only, avoids double-counting renames)
# Use '^+[^+]' to exclude '+++ b/filename' diff headers
gh pr diff <PR_NUMBER> | grep -c '^+[^+]' 2>/dev/null || echo 0
```

Classification rules (first match wins):
- Any file matching `supabase/migrations/` or `supabase/functions/` → **Complex**
- All changed files are docs (`*.md`), styles (`*.css`/`*.scss`), or static pages (`*.html` — e.g. `website/*.html`/`docs/**/*.html`, NOT build-output templates like `public/index.html`) → **Micro** (gate consequences, aligned with shipped enforcement per 01-preflight.md's Micro Tier table: pre-flight risk Low → typecheck/build skip; code review skipped at Micro per 03-code-review.md; review-enforcer blocks at 0 dispatches at EVERY tier — micro included, since #485 — and a code-bearing micro set satisfies the ≥1 dispatch via VGATE's own [VGATE] verification dispatch, while a docs-only micro set dispatches a lightweight reviewer naming the diff. The VGATE skip is NOT a Micro-tier consequence: VGATE's exemption is content-SHAPE-based and tier-independent — this same docs/CSS/static file class (`.md|.css|.scss|.html`, no `public/|dist/|build/` path segment) skips VGATE at ANY tier per the VGATE-SHAPE-RULE fence, and code-bearing micro sets never skip)
- File count = 1 AND added line count < 20 → **Micro**
- Otherwise → **Standard**

Apply the label and post a FYI comment (skip if `ISSUE_NUMBER = 'none'`):

```bash
if [ "$ISSUE_NUMBER" != "none" ]; then
  gh issue edit $ISSUE_NUMBER --add-label "complexity:X"
  gh issue comment $ISSUE_NUMBER --body "Auto-classified as \`complexity:X\` based on diff analysis."
fi
```

Update `TIER` with the result.

## Step 1.6 — Auto-Reclassification Check (always runs if ISSUE_NUMBER is resolved)

Skip if `ISSUE_NUMBER = 'none'`.

If TIER is Micro or Standard AND the diff contains any file in `supabase/migrations/` or `supabase/functions/`:

```bash
OLD_TIER=$TIER
TIER="complex"
gh issue edit $ISSUE_NUMBER --remove-label "complexity:$OLD_TIER" --add-label "complexity:complex"
gh issue comment $ISSUE_NUMBER --body "Reclassified from \`complexity:$OLD_TIER\` → \`complexity:complex\` because migration or edge function file detected in diff. Adjusting workflow."
```
