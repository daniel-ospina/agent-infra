#!/usr/bin/env bash
# audit-refs.sh — classify EVERY remote ref (`refs/heads/*` and `refs/wip/*`) as *already in main* or
# *carries unique work*, so cleanup can be evidence-based (agent-infra#4288).
#
# ⛔ THIS SCRIPT DELETES NOTHING. It reads `git ls-remote`, fetches refs so their objects are
# reachable, and prints one row per ref. There is no delete path, no `push`, no force, no ref
# update — the only writes are FETCHED refs (read-only against the remote) and a local cache of
# main's patch-ids. Deletion is a separate, reviewed step; a row is evidence for that review, and
# `in-main` is never on its own an authorization to drop a ref.
#
# ⛔ WHY PATCH-ID AND NOT `git merge-base --is-ancestor`. This fleet SQUASH-MERGES. A branch whose
# content landed as one squashed commit on main is *not* an ancestor of main, so
# `merge-base --is-ancestor` calls a ref with nothing in it "unique". Measured 2026-11-23: agent-infra
# carries 242 remote branches that name a MERGED PR while `git branch -r --merged origin/main` sees a
# small fraction of them. So the decision is patch-equivalence: a commit is PRESENT when a commit on
# the main side introduces the same patch (`git patch-id`). `git cherry origin/main <ref>` prints
# exactly that (`-` present, `+` unique), and this script implements its rule — one pass over main's
# patch-ids, then one pass per ref — because `git cherry` per ref recomputes main's patch-ids every
# time (measured 4.2 s of `git cherry` per ref on this repo — a different quantity from this script's
# own per-ref cost, which the COST block below measures — because recomputing main's patch-ids for
# every ref is exactly what makes `git cherry` the slow way to ask this question).
#
# TWO CONSEQUENCES OF THAT RULE, both deliberate and both stated rather than hidden:
#   - MERGE COMMITS ARE EXCLUDED from the unique count, which is `git cherry`'s own definition
#     (`--cherry-pick --right-only --no-merges`). A branch whose only extra commit is a merge whose
#     content is all present therefore reads `in-main`, which is what "carries no unique work" means.
#   - PATCH PRESENCE IS NOT CURRENT TREE CONTENT. If a hunk was later reverted on main, its patch-id
#     is still present, so the ref reads `in-main`. This is the semantics #4288 prescribes, and it is
#     one more reason the output is a REVIEW INPUT, never a delete instruction.
#
# ⛔ EVERY ZERO IS CONFIRMED BY `git cherry` ITSELF. The fast path compares each commit against ALL of
# main's patches; `git cherry` pairs only commits from the SYMMETRIC DIFFERENCE. So a ref that
# re-applies a patch already present as its OWN ancestor (a cherry-pick back from main) is `unique`
# to git and `in-main` to the fast path. Since `in-main` is the verdict a reviewer deletes on, the
# fast path may never be the last word on a zero: each zero is re-counted with
# `git rev-list --cherry-pick --right-only --no-merges --count <base>...<ref>`, which is exactly
# `git cherry`. The difference is one-directional (cherry's patch pool is a SUBSET of main's), so
# cherry >= fast path always, which is why only zeros need the second opinion. A non-zero count is a
# LOWER BOUND: measured on agent-infra, integration/train-r9 read 69 by the fast path and 72 by
# `git cherry` (both `unique`), and every zero was exact.
#
# ⛔ COST — ONE MEASURED NUMBER, STATED ONCE, WITH THE INVOCATION THAT PRODUCED IT.
# `bash scripts/audit-refs.sh --jobs 8` on agent-infra, 2026-12-04, base b4acaef67:
#   737 refs enumerated (381 `refs/heads/*` + 356 `refs/wip/*`), exit 0, zero stderr,
#   4m33s wall (273 s); the run's own `# elapsed_seconds=` is 196, and the ~77 s difference is the
#   pre-sweep work — fetching the refs whose objects are absent, and building main's patch-id set
#   for this base (cached per base sha afterwards).
# Counts that run printed:
#   total=737 in-main=23 unique=659 open-pr=14 merged-pr=39 closed-pr=2 unmeasurable=0
#   refs/heads (381): in-main 22, unique 312, open-pr 14, merged-pr 31, closed-pr 2
#   refs/wip   (356): in-main 1, unique 347, merged-pr 8
# The full row-per-ref output of that run is committed at
# `docs/ops/evidence/2026-12-04-issue-4290-refs-audit.tsv`, so the counts above are checkable in-repo
# rather than on one box; its own `repo=` header names the checkout it ran in (a worktree at base
# b4acaef67) so the artifact states its provenance rather than implying a canonical one.
# PER-REF COST, with the arithmetic shown rather than asserted: 196 s is the sweep's WALL time across
# 8 concurrent shards, so the aggregate work is 196 s × 8 = 1568 s of `rev-list` +
# `diff-tree`/`patch-id`, and 1568 ÷ 737 ≈ 2.1 s of that work per ref — the cost a SERIAL sweep would
# pay per ref, which is why this sweep is sharded. Do NOT read 196 ÷ 737 = 0.27 s as the per-ref cost:
# that is one shard's own share of a ref, and 2.1 needs the shard count (a third number) to derive.
# NO OTHER WALL TIME IS CLAIMED HERE — a serial sweep is not re-measured, and a different `--jobs`
# value has not been timed.
# The regression suite's own size (its PASS count) is stated once, with its invocation, in
# `scripts/audit-refs.test.sh`'s header — not echoed here, for the same reason: the stale copy is the
# one a reader believes.
# ⛔ The ref surface this script sees is `refs/heads/*` and `refs/wip/*` ONLY. On the same remote
# `git ls-remote origin` returned 26,107 refs (17,843 `refs/lanes/*`, 5,955 `refs/reviews/*`,
# 1,507 `refs/pull/*` …) — those are outside this enumeration, so a "ref count" quoted without naming
# the surface it covers is not comparable to these numbers.
#
# ⛔ PATCH-ID ALONE UNDER-COUNTS SQUASH-MERGES, AND THE PR RECORD IS THE OTHER HALF OF THE EVIDENCE.
# A single-commit branch squash-merged onto main has its patch present, so patch-id calls it `in-main`.
# A MULTI-commit branch squash-merged onto main does NOT: the squash commit's patch is the sum of N
# commits, so it matches none of them and every one of them reads unique. That is the dominant shape
# in this fleet (measured 2026-12-01: 1,348 of 1,486 PRs are MERGED, and 228 ref names still match a
# merged PR). So a ref whose TIP IS EXACTLY THE REVISION a MERGED PR merged (its `headRefOid`, and
# the PR's base is this base branch) is `merged-pr` on that proof, and its `unique_commits` column
# may legitimately be non-zero — the count is the patch-id measurement, the verdict is the
# classification, and the PR record is what says the revision landed. A ref that merely shares a
# merged PR's NAME does not get that verdict: if its tip moved past the merged revision it falls
# through to patch-id and reads `unique`, which is the post-merge-work case a name would delete.
#
# VERDICT PRECEDENCE (the safe direction is always the tie-break):
#   1. `unmeasurable`  the ref could not be read (object absent, fetch refused, rev-list failed).
#                      NEVER `in-main` — a failure is not a verdict about content. Its count and date
#                      columns are `-`, never 0: a 0 would read as measured evidence.
#   2. `open-pr`       an OPEN PR names this ref (by head sha or by head branch name). Live.
#   3. `merged-pr`     the ref's TIP is the exact head revision of a MERGED PR whose base is this base
#                      branch. Provable — see the paragraphs above; this is the only verdict that
#                      outranks `unique`, and it outranks it precisely because the patch-id count
#                      cannot see a multi-commit squash.
#   4. `unique`        >=1 commit not present in main by patch-id. This outranks a NAME-ONLY PR match
#                      ON PURPOSE: a merged PR whose head moved past the merged revision, or a closed
#                      PR whose branch was worked on afterwards, carries work no PR state can see.
#                      Reporting the PR state there is how live work gets deleted.
#   5. `merged-pr`     no unique commits, and a MERGED PR (base = this base) names this ref.
#   6. `closed-pr`     no unique commits, and a CLOSED (unmerged) PR names this ref.
#   7. `in-main`       no unique commits and no PR.
#
# OUTPUT (stable, greppable): every comment line starts with `#`, every data row is exactly four
# TAB-separated columns, sorted by ref name (LC_ALL=C):
#
#   # audit-refs: repo=<path> remote=<r> base=<r>/<b> base_sha=<sha>
#   # columns: ref<TAB>verdict<TAB>unique_commits<TAB>last_commit_date
#   # pr-state: gh (<n> PRs) | unavailable (<reason>)
#   # counts: total=N in-main=N unique=N open-pr=N merged-pr=N closed-pr=N unmeasurable=N
#   # elapsed_seconds=N
#   refs/wip/foo	in-main	0	2026-10-31T18:20:11+00:00
#
# One row per ENUMERATED ref, always: the row count is asserted against the enumeration, because a
# sweep that quietly prints fewer rows than it enumerated is a false pass, not a partial success.
# (The enumerated count itself is stated once, in the COST block, and is not repeated here.)
#
# EXIT CODES
#   0  every ref measured (PR state may still be declared unavailable in the header)
#   2  usage error
#   3  the base (or main's patch-id set) could not be resolved — nothing is printed, since every
#      `in-main` verdict depends on it
#   4  the remote yielded NO refs (an empty surface is not a clean result; ls-remote may have failed)
#   5  at least one ref was `unmeasurable` (the rows are still printed — the gap is declared)
#   6  internal invariant broken: the row count does not match the enumeration
#
# Usage:
#   bash scripts/audit-refs.sh                                  # this checkout, origin/main
#   bash scripts/audit-refs.sh --repo /path/to/repo
#   bash scripts/audit-refs.sh --no-fetch                       # use only local objects
#   bash scripts/audit-refs.sh --pr-map-file /tmp/prs.json      # skip `gh`
#   bash scripts/audit-refs.sh --jobs 8 --limit 8000
#
# Env: AUDIT_REFS_CACHE_DIR (default ${XDG_CACHE_HOME:-$HOME/.cache}/pi-audit-refs)
#      AUDIT_REFS_NO_CACHE=1
set -uo pipefail

PROG="$(basename "$0")"
TAB="$(printf '\t')"

usage() {
    cat <<'USAGE'
audit-refs.sh — one row per remote ref: <ref> <verdict> <unique_commits> <last_commit_date>

Usage: bash scripts/audit-refs.sh [options]

  --repo <path>        repo/worktree to audit (default: the current directory's work tree)
  --remote <name>      remote to read (default: origin)
  --base <branch>      base branch, i.e. "already in main" (default: main)
  --pr-map-file <f>    JSON shaped like `gh pr list --state all --json headRefName,state,headRefOid`
  --limit <n>          gh pr list --limit (default 4000; a truncated result is reported)
  --jobs <n>           parallel shards (default 6)
  --no-fetch           do not fetch refs first (refs whose objects are absent read unmeasurable)
  --no-cache           recompute main's patch-id set instead of using the cache
  -h, --help           this text

Read-only against the remote: it never pushes, deletes or force-updates a ref.
Exit: 0 all measured · 2 usage · 3 base unreadable · 4 no refs · 5 unmeasurable rows · 6 invariant
USAGE
}

REPO=""
REMOTE="origin"
BASE="main"
PR_MAP_FILE=""
LIMIT="4000"
JOBS="6"
DO_FETCH=1
USE_CACHE=1

while [ "$#" -gt 0 ]; do
    case "$1" in
        --repo|--remote|--base|--pr-map-file|--limit|--jobs)
            opt="$1"
            if [ "$#" -lt 2 ]; then echo "$PROG: $opt needs a value" >&2; exit 2; fi
            val="$2"
            case "$opt" in
                --repo)        REPO="$val" ;;
                --remote)      REMOTE="$val" ;;
                --base)        BASE="$val" ;;
                --pr-map-file) PR_MAP_FILE="$val" ;;
                --limit)       LIMIT="$val" ;;
                --jobs)        JOBS="$val" ;;
            esac
            shift 2
            ;;
        --no-fetch) DO_FETCH=0; shift ;;
        --no-cache) USE_CACHE=0; shift ;;
        -h|--help)  usage; exit 0 ;;
        *) echo "$PROG: unknown argument '$1' (try --help)" >&2; exit 2 ;;
    esac
done

for v in "$LIMIT" "$JOBS"; do
    case "$v" in ''|*[!0-9]*) echo "$PROG: expected a number, got '$v'" >&2; exit 2 ;; esac
done
[ "$JOBS" -ge 1 ] || { echo "$PROG: --jobs must be >= 1" >&2; exit 2; }
[ "$LIMIT" -ge 1 ] || { echo "$PROG: --limit must be >= 1" >&2; exit 2; }
[ -n "$REMOTE" ] || { echo "$PROG: --remote must not be empty" >&2; exit 2; }
[ -n "$BASE" ] || { echo "$PROG: --base must not be empty" >&2; exit 2; }

for tool in git awk sort sed cut mktemp; do
    command -v "$tool" >/dev/null 2>&1 || { echo "$PROG: '$tool' not found on PATH" >&2; exit 2; }
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/audit-refs.XXXXXX")" || { echo "$PROG: cannot create a temp dir" >&2; exit 2; }
cleanup_work() { rm -rf "$WORK"; }
trap cleanup_work EXIT

# ── resolve the repo ─────────────────────────────────────────────────────────────
[ -n "$REPO" ] || REPO="$PWD"
GITROOT="$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null)" || GITROOT=""
if [ -z "$GITROOT" ]; then
    echo "$PROG: '$REPO' is not a git working tree" >&2
    exit 2
fi
REPO="$GITROOT"

# ── fetch: read the remote refs we are about to classify ─────────────────────────
# ⛔ FETCHING IS A READ of the remote. Two separate fetches, each rc-checked, because one refusing
# refspec (a server that does not advertise `refs/wip/*`, a repo with no such namespace) must not
# stop the other. A refusal is NOT fatal: the refs may already be present locally, and any ref whose
# object is still absent comes back `unmeasurable`, which is the honest answer.
FETCH_NOTE=""
if [ "$DO_FETCH" -eq 1 ]; then
    heads_err="$(git -C "$REPO" fetch --no-tags --quiet "$REMOTE" "+refs/heads/*:refs/remotes/$REMOTE/*" 2>&1)"
    heads_rc=$?
    if [ "$heads_rc" -ne 0 ]; then
        FETCH_NOTE="refs/heads fetch failed (rc=$heads_rc)"
        echo "$PROG: warning: fetching refs/heads failed (rc=$heads_rc) — refs may be unmeasurable" >&2
        printf '%s\n' "$heads_err" | sed 's/^/  fetch: /' >&2
    fi
    wip_err="$(git -C "$REPO" fetch --no-tags --quiet "$REMOTE" "+refs/wip/*:refs/wip/*" 2>&1)"
    wip_rc=$?
    if [ "$wip_rc" -ne 0 ]; then
        FETCH_NOTE="${FETCH_NOTE:+$FETCH_NOTE; }refs/wip fetch failed (rc=$wip_rc)"
        echo "$PROG: warning: fetching refs/wip failed (rc=$wip_rc) — the server may not advertise" >&2
        echo "  them; any wip ref whose object is absent is reported unmeasurable, never in-main" >&2
        printf '%s\n' "$wip_err" | sed 's/^/  fetch: /' >&2
    fi
fi

# ── resolve the base ─────────────────────────────────────────────────────────────
# `$REMOTE/$BASE` is the intended base; a bare rev is the fallback for a clone whose base branch is
# not fetched locally. WHICH candidate resolved is printed in the header — a base resolved from a
# local branch while the header still claimed `origin/main` would be exactly the quiet substitution
# this tool must not do.
BASE_REV="$REMOTE/$BASE"
# `--base` is a branch name, but a caller may pass the fully-qualified form the header prints
# (`origin/main`). The PR map carries a BRANCH name (`baseRefName`), so comparing the raw value would
# silently switch both `merged-pr` steps off and report landed refs as `unique`. Normalise, and say so.
BASE_BRANCH="$BASE"
case "$BASE" in
    "$REMOTE"/*) BASE_BRANCH="${BASE#"$REMOTE"/}" ;;
esac
BASE_SHA="$(git -C "$REPO" rev-parse -q --verify "$BASE_REV^{commit}" 2>/dev/null)" || BASE_SHA=""
BASE_NOTE=""
if [ "$BASE_BRANCH" != "$BASE" ]; then
    BASE_NOTE="PR base matching uses '$BASE_BRANCH' (from --base '$BASE')"
fi
if [ -z "$BASE_SHA" ]; then
    BASE_SHA="$(git -C "$REPO" rev-parse -q --verify "$BASE^{commit}" 2>/dev/null)" || BASE_SHA=""
    if [ -n "$BASE_SHA" ]; then
        BASE_NOTE="${BASE_NOTE:+$BASE_NOTE; }resolved '$BASE' locally — '$REMOTE/$BASE' is not present in this clone"
        BASE_REV="$BASE"
    fi
fi
if [ -z "$BASE_SHA" ]; then
    echo "$PROG: cannot resolve '$REMOTE/$BASE' (or '$BASE') as a commit — every in-main verdict" >&2
    echo "  depends on it, so NO rows are printed (the base may simply not be local; drop --no-fetch)" >&2
    exit 3
fi

# ── enumerate the remote refs (authoritative: the REMOTE, not local copies) ──────
LISTING_RAW="$WORK/lsremote.tsv"
ls_err="$(git -C "$REPO" ls-remote --refs "$REMOTE" 'refs/heads/*' 'refs/wip/*' 2>&1 1>"$LISTING_RAW")"
ls_rc=$?
if [ "$ls_rc" -ne 0 ]; then
    echo "$PROG: 'git ls-remote' failed (rc=$ls_rc) — an empty ref surface is not a clean result" >&2
    printf '%s\n' "$ls_err" | sed 's/^/  ls-remote: /' >&2
    exit 4
fi

# sha<TAB>ref, sorted by ref (LC_ALL=C) so output is stable and diffable run-to-run.
LISTING="$WORK/refs.tsv"
awk -F'\t' 'NF >= 2 && $1 != "" && $2 != "" { print $1 "\t" $2 }' "$LISTING_RAW" > "$WORK/refs.unsorted"
LC_ALL=C sort -t "$TAB" -k2,2 "$WORK/refs.unsorted" > "$LISTING"
REF_COUNT="$(wc -l < "$LISTING" | tr -d ' ')"
if [ "${REF_COUNT:-0}" -eq 0 ]; then
    echo "$PROG: '$REMOTE' advertised no refs/heads/* or refs/wip/* — nothing was measured, which" >&2
    echo "  is NOT the same as nothing to clean" >&2
    exit 4
fi

# ── which enumerated objects can actually be read here ───────────────────────────
# ONE process for all of them: `cat-file --batch-check` answers `missing` for an absent object, so
# this is the readable/unreadable partition and the only place existence is decided.
READABLE="$WORK/readable.txt"
: > "$READABLE"
cut -f1 "$LISTING" | LC_ALL=C sort -u > "$WORK/shas.txt"
cat_err="$(git -C "$REPO" cat-file --batch-check='%(objectname) %(objecttype)' < "$WORK/shas.txt" 2>&1 1>"$WORK/objcheck.txt")"
cat_rc=$?
if [ "$cat_rc" -ne 0 ]; then
    echo "$PROG: warning: 'git cat-file --batch-check' failed (rc=$cat_rc) — every ref whose object" >&2
    echo "  cannot be confirmed will be unmeasurable" >&2
    printf '%s\n' "$cat_err" | sed 's/^/  cat-file: /' >&2
fi
awk '$2 == "commit" { print $1 }' "$WORK/objcheck.txt" > "$READABLE"

# ── last-commit date per sha, from ONE for-each-ref pass (per-sha fallback below) ─
DATES="$WORK/dates.txt"
: > "$DATES"
git -C "$REPO" for-each-ref --format='%(objectname) %(committerdate:iso-strict)' \
    "refs/wip" "refs/remotes/$REMOTE" 2>/dev/null \
    | awk 'NF == 2 && $2 != "" { print $1 "\t" $2 }' > "$DATES"

# ── main's patch-ids, computed ONCE (cached by base sha) ────────────────────────
# The single expensive step: main's own history has to be diffed once to know which patches already
# exist. Cached because it depends only on the base commit.
CACHE_DIR="${AUDIT_REFS_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/pi-audit-refs}"
if [ "${AUDIT_REFS_NO_CACHE:-0}" != "0" ]; then USE_CACHE=0; fi
MAIN_PIDS="$WORK/main-patchids.txt"
BASE12="$(printf '%s' "$BASE_SHA" | cut -c1-12)"
CACHED_FILE=""
if [ "$USE_CACHE" -eq 1 ]; then
    CACHED_FILE="$CACHE_DIR/main-patchids-$BASE12.txt"
    if [ -s "$CACHED_FILE" ]; then
        cp "$CACHED_FILE" "$MAIN_PIDS" 2>/dev/null || CACHED_FILE=""
    fi
fi
if [ -z "$CACHED_FILE" ] || [ ! -s "$MAIN_PIDS" ]; then
    git -C "$REPO" rev-list "$BASE_SHA" 2>/dev/null \
        | git -C "$REPO" diff-tree --stdin -p --root 2>/dev/null \
        | git patch-id --stable > "$MAIN_PIDS" 2>/dev/null
    if [ ! -s "$MAIN_PIDS" ]; then
        echo "$PROG: cannot build the base patch-id set from $BASE_REV ($BASE_SHA) — without it," >&2
        echo "  'present in main' cannot be decided; refusing to guess" >&2
        exit 3
    fi
    if [ "$USE_CACHE" -eq 1 ] && [ -n "$CACHED_FILE" ]; then
        mkdir -p "$CACHE_DIR" 2>/dev/null || true
        if cp "$MAIN_PIDS" "$CACHED_FILE.tmp.$$" 2>/dev/null; then
            mv "$CACHED_FILE.tmp.$$" "$CACHED_FILE" 2>/dev/null || rm -f "$CACHED_FILE.tmp.$$" 2>/dev/null
        fi
    fi
fi

# ── PR state: head branch name -> state, head sha -> state ──────────────────────
# From `gh pr list` (or a file holding that JSON). ⛔ A PR's state overrides `unique` in exactly ONE
# case — the ref's tip IS the merged revision, where the PR record is stronger evidence than a
# patch-id count that cannot see a multi-commit squash (see the precedence block at the top) — and it
# never rescues `unmeasurable`. An unavailable PR map is DECLARED in the header: a report that cannot
# consult a population must say so.
PR_NAME=""
PR_SHA=""
PR_STATE_NOTE=""
pr_reason=""
PR_SRC=""
if [ -n "$PR_MAP_FILE" ]; then
    if [ ! -f "$PR_MAP_FILE" ]; then
        pr_reason="--pr-map-file not found: $PR_MAP_FILE"
    elif [ ! -r "$PR_MAP_FILE" ]; then
        pr_reason="--pr-map-file not readable: $PR_MAP_FILE"
    else
        PR_SRC="$(cat "$PR_MAP_FILE" 2>/dev/null)" || PR_SRC=""
        PR_SOURCE="file:$PR_MAP_FILE"
        [ -n "$PR_SRC" ] || pr_reason="--pr-map-file is empty: $PR_MAP_FILE"
    fi
else
    SLUG=""
    origin_url="$(git -C "$REPO" remote get-url "$REMOTE" 2>/dev/null)" || origin_url=""
    # Only a URL that actually names a host is a github remote. A LOCAL path (`/srv/repo.git`, the
    # fixtures, a cell's bare copy) would otherwise be mangled into an owner/repo and `gh` would be
    # asked about a repository that does not exist.
    case "$origin_url" in
        *://*|*@*:*)
            SLUG="$(printf '%s' "$origin_url" \
                | sed -e 's#^[a-z][a-z0-9+.-]*://##' -e 's#^git@##' -e 's#:#/#' -e 's#^[^/]*/##' \
                      -e 's#\.git$##' -e 's#/*$##')"
            case "$SLUG" in
                */*/*) SLUG="" ;;   # more than owner/repo: not a github slug
                */*)   ;;
                *)     SLUG="" ;;
            esac
            ;;
        *) SLUG="" ;;
    esac
    if [ -z "$SLUG" ]; then
        pr_reason="no github owner/repo in the '$REMOTE' url — pass --pr-map-file"
    elif ! command -v gh >/dev/null 2>&1; then
        pr_reason="gh not found on PATH — pass --pr-map-file"
    elif ! command -v jq >/dev/null 2>&1; then
        pr_reason="jq not found on PATH (needed to parse gh output)"
    else
        # --repo pinned WITH the host (`github.com/owner/repo`): a bare owner/repo is resolved
        # against $GH_HOST and no --repo at all honours $GH_REPO — either would silently read
        # another repository's PRs, and this one's live PRs would vanish from the map.
        PR_SOURCE="gh"
        gh_err="$(gh pr list --repo "github.com/$SLUG" --state all --limit "$LIMIT" \
                    --json headRefName,state,headRefOid,baseRefName 2>&1 1>"$WORK/gh.json")"
        gh_rc=$?
        if [ "$gh_rc" -ne 0 ]; then
            pr_reason="gh pr list failed (rc=$gh_rc)"
            printf '%s\n' "$gh_err" | sed 's/^/  gh: /' >&2
        else
            PR_SRC="$(cat "$WORK/gh.json" 2>/dev/null)" || PR_SRC=""
            [ -n "$PR_SRC" ] || pr_reason="gh pr list returned nothing"
        fi
    fi
fi

PR_OK=0
if [ -n "$PR_SRC" ] && [ -z "$pr_reason" ]; then
    printf '%s' "$PR_SRC" | jq -r '.[] | [.headRefName, (.state // ""), (.headRefOid // ""), (.baseRefName // "")] | @tsv' \
        > "$WORK/pr.tsv" 2>"$WORK/jq.err"
    jq_rc=$?
    if [ "$jq_rc" -ne 0 ]; then
        pr_reason="jq could not parse the PR map (rc=$jq_rc)"
        sed 's/^/  jq: /' "$WORK/jq.err" >&2 || true
    else
        # Both maps carry the PR's BASE: `merged-pr` proves the content is in the BASE branch, so a PR
        # merged into anything but this base proves nothing about main (the `merged-base-not-main`
        # case `cleanup-stale-branches.sh` treats the same way).
        # ⛔ A TIE ON RANK IS BROKEN BY THE BASE, not by JSON order. Two PRs can share a head branch
        # name or a head sha (a PR merged into `main`, plus a re-land or a stacked copy into another
        # base); with the winner decided by array order, the same data classified a ref as
        # `merged-pr` or `in-main` depending on which row came first. The base that matches this audit
        # wins the tie, so the answer is a property of the data.
        awk -F'\t' -v dir="$WORK" -v base="$BASE_BRANCH" '
            BEGIN {
                printf "" > (dir "/pr-by-name.tsv")
                printf "" > (dir "/pr-by-sha.tsv")
            }
            function better(r, b, cur_r, cur_b) {
                if (cur_r == "") return 1
                if (r != cur_r) return (r < cur_r)
                # equal rank: a row whose base is this base beats one that is not
                if (b == base && cur_b != base) return 1
                return 0
            }
            {
                n++
                st = $2
                if (st == "OPEN") r = 0
                else if (st == "MERGED") r = 1
                else if (st == "CLOSED") r = 2
                else { bad++; next }
                if ($1 != "" && better(r, $4, rank[$1], nbase[$1])) { rank[$1] = r; name[$1] = st; nbase[$1] = $4 }
                if ($3 != "" && better(r, $4, rank2[$3], sbase[$3])) { rank2[$3] = r; shast[$3] = st; sbase[$3] = $4 }
            }
            END {
                if (bad > 0) {
                    printf "the PR map carries %d row(s) whose state is not OPEN|MERGED|CLOSED\n", bad > "/dev/stderr"
                    exit 3
                }
                for (k in name)  printf "%s\t%s\t%s\n", k, name[k], nbase[k]  > (dir "/pr-by-name.tsv")
                for (k in shast) printf "%s\t%s\t%s\n", k, shast[k], sbase[k] > (dir "/pr-by-sha.tsv")
                printf "%d\n", n > (dir "/pr-count.txt")
            }' "$WORK/pr.tsv" 2>"$WORK/prstate.err"
        st_rc=$?
        if [ "$st_rc" -ne 0 ]; then
            pr_reason="$(head -1 "$WORK/prstate.err" 2>/dev/null)"
            [ -n "$pr_reason" ] || pr_reason="the PR map could not be classified (rc=$st_rc)"
            echo "$PROG: warning: $pr_reason — no row will carry a PR verdict" >&2
        else
            PR_OK=1
            PR_NAME="$WORK/pr-by-name.tsv"
            PR_SHA="$WORK/pr-by-sha.tsv"
            pr_n="$(cat "$WORK/pr-count.txt" 2>/dev/null || echo 0)"
            # ⛔ A MAP THAT REACHES THE LIMIT IS DECLARED SUSPECT, whichever source produced it. `gh`
            # returns exactly --limit rows when more exist and drops the OLDEST ones — precisely the
            # PRs a cleanup audit asks about — and a map FILE inherits whatever truncation its producer
            # suffered. Silence here would let a live PR look un-paired and its ref look stale.
            if [ "${pr_n:-0}" -ge "$LIMIT" ]; then
                PR_STATE_NOTE="$PR_SOURCE ($pr_n PRs; TRUNCATED at --limit $LIMIT — older PRs may be missing)"
                echo "$PROG: warning: the PR map reached the --limit ($LIMIT), so it may be TRUNCATED and" >&2
                echo "  older PRs may be missing (raise --limit; a live PR with no map row reads as un-paired)" >&2
            elif [ "$PR_SOURCE" = "gh" ]; then
                PR_STATE_NOTE="gh ($pr_n PRs; --limit $LIMIT)"
            else
                PR_STATE_NOTE="file:$PR_MAP_FILE ($pr_n PRs)"
            fi
        fi
    fi
fi

if [ "$PR_OK" -eq 0 ]; then
    PR_NAME="$WORK/pr-by-name.tsv"
    PR_SHA="$WORK/pr-by-sha.tsv"
    : > "$PR_NAME"
    : > "$PR_SHA"
    [ -n "$pr_reason" ] || pr_reason="PR state not consulted"
    PR_STATE_NOTE="unavailable ($pr_reason)"
    echo "$PROG: warning: PR state UNAVAILABLE ($pr_reason)" >&2
    echo "  no row can say open-pr/merged-pr/closed-pr; in-main/unique are still measured" >&2
fi

# ── one ref -> one row ──────────────────────────────────────────────────────────
# verdict_for <sha> <ref> <shard> <seq>  ->  prints "<verdict><TAB><unique><TAB><date>"
verdict_for() {
    local sha="$1" ref="$2" shard="${3:-0}" seq="${4:-0}" name="" sha_state="" sha_base="" \
          name_state="" name_base="" revs="" pids="" unique="" date="" hit=""

    # 1. readable at all? The ONLY gate that can produce `unmeasurable`, and it never falls through
    #    to a content verdict.
    if ! awk -v s="$sha" '$1 == s { found = 1 } END { exit !found }' "$READABLE"; then
        printf 'unmeasurable\t-\t-\n'
        return 0
    fi

    # Which PRs name this ref? TWO independent lookups, because they prove different things:
    #   - the TIP SHA equals a PR's headRefOid -> that exact revision is a PR head;
    #   - the ref's BASENAME equals a PR's headRefName -> a PR was opened from a branch of this name,
    #     which says nothing about where the tip is now.
    hit="$(awk -F'\t' -v s="$sha" '$1 == s { print $2 "\t" $3; exit }' "$PR_SHA")"
    if [ $? -ne 0 ]; then
        printf 'unmeasurable\t-\t-\n'
        return 0
    fi
    sha_state="${hit%%	*}"
    sha_base="${hit#*	}"
    [ "$hit" = "$sha_state" ] && sha_base=""
    case "$ref" in
        refs/heads/*) name="${ref#refs/heads/}" ;;
        refs/wip/*)   name="${ref#refs/wip/}" ;;
        *)            name="" ;;
    esac
    if [ -n "$name" ]; then
        hit="$(awk -F'\t' -v n="$name" '$1 == n { print $2 "\t" $3; exit }' "$PR_NAME")"
        if [ $? -ne 0 ]; then
            printf 'unmeasurable\t-\t-\n'
            return 0
        fi
        name_state="${hit%%	*}"
        name_base="${hit#*	}"
        [ "$hit" = "$name_state" ] && name_base=""
    fi

    # date: from the single for-each-ref pass, else one read of the commit (measured, not guessed).
    date="$(awk -F'\t' -v s="$sha" '$1 == s { print $2; exit }' "$DATES")"
    if [ -z "$date" ]; then
        date="$(git -C "$REPO" log -1 --format=%cI "$sha" 2>/dev/null)" || date=""
    fi
    [ -n "$date" ] || date="-"

    # unique commits by PATCH-ID: `git cherry`'s rule (`--cherry-pick --right-only --no-merges`).
    # ⛔ The ancestry test is NOT used: a squash-merged branch is not an ancestor of main and carries
    # no unique work, which is the case this script exists for.
    revs="$(git -C "$REPO" rev-list "$sha" --not "$BASE_SHA" --no-merges 2>/dev/null)"
    rev_rc=$?
    if [ "$rev_rc" -ne 0 ]; then
        printf 'unmeasurable\t-\t-\n'
        return 0
    fi
    if [ -z "$revs" ]; then
        unique=0
    else
        pids="$WORK/pids.$shard.$seq"
        printf '%s\n' "$revs" | git -C "$REPO" diff-tree --stdin -p --root 2>/dev/null \
            | git patch-id --stable > "$pids" 2>/dev/null
        pid_rc=$?
        if [ "$pid_rc" -ne 0 ]; then
            rm -f "$pids" 2>/dev/null || true
            printf 'unmeasurable\t-\t-\n'
            return 0
        fi
        # PATCHID-STEP ⛔ two FILE operands, never file + stdin: awk IGNORES stdin when it has file
        # operands, so `awk '…' set.txt < pids` reads only set.txt and EVERY commit looks present
        # (measured: 26 unique commits by `git cherry` read as 0). The test suite pins this by
        # cross-checking every fixture row against `git cherry`.
        unique="$(awk 'NR == FNR { seen[$1] = 1; next } !($1 in seen) { miss++ } END { print miss + 0 }' \
                    "$MAIN_PIDS" "$pids")"
        awk_rc=$?
        rm -f "$pids" 2>/dev/null || true
        # ⛔ A FAILED COMPARISON IS NOT A ZERO. awk exits non-zero without running END on an I/O
        # error, so `unique` would be empty and an empty count reads as "nothing unique" = `in-main`.
        # (Measured: two shards sharing a temp name made one `rm` delete the other's file, and awk
        # could not open it.) The empty AND the status are both checked.
        if [ "$awk_rc" -ne 0 ] || [ -z "$unique" ]; then
            printf 'unmeasurable\t-\t-\n'
            return 0
        fi

        # ⛔ EVERY ZERO IS CONFIRMED BY `git cherry` ITSELF. The fast path compares against ALL of
        # main's patches; `git cherry` compares only against main commits that are NOT ancestors of
        # the ref (its pairs are drawn from the symmetric difference). A ref that re-applies a patch
        # which already exists as its OWN ancestor (a cherry-pick from main) is therefore `unique` to
        # git and `in-main` to the fast path — and `in-main` is the verdict a reviewer deletes on, so
        # the fast path may never be the last word on it. The difference is one-directional (cherry's
        # pool is a subset of main's set, so cherry >= fast path always), which is why ONLY zeros need
        # the second opinion: it converts every `in-main` into a `git cherry`-exact claim, and it
        # leaves a non-zero count as the lower bound it is (measured: integration/train-r9 read 69 by
        # the fast path and 72 by `git cherry`; both are `unique`, and every zero was exact).
        if [ "${unique:-0}" -eq 0 ]; then
            confirm="$(git -C "$REPO" rev-list --cherry-pick --right-only --no-merges --count \
                        "$BASE_SHA...$sha" 2>/dev/null)"
            confirm_rc=$?
            if [ "$confirm_rc" -ne 0 ] || [ -z "$confirm" ]; then
                printf 'unmeasurable\t-\t-\n'
                return 0
            fi
            unique="$confirm"
        fi
    fi

    # ── the verdict, in the precedence the header states ──────────────────────
    # 2. an OPEN PR (by tip sha or by branch name) is live.
    if [ "$sha_state" = "OPEN" ] || [ "$name_state" = "OPEN" ]; then
        printf 'open-pr\t%s\t%s\n' "$unique" "$date"
        return 0
    fi
    # 3. the TIP IS the exact revision a MERGED PR merged (into THIS base): its content is in main by
    #    the PR record, even when the patch-id count is non-zero (a multi-commit squash).
    if [ "$sha_state" = "MERGED" ] && [ "$sha_base" = "$BASE_BRANCH" ]; then
        printf 'merged-pr\t%s\t%s\n' "$unique" "$date"
        return 0
    fi
    # 4. real work, whatever any PR name says.
    if [ "${unique:-0}" -gt 0 ]; then
        printf 'unique\t%s\t%s\n' "$unique" "$date"
        return 0
    fi
    # 5. landed, and a MERGED PR (into this base) names it.
    if [ "$name_state" = "MERGED" ] && [ "$name_base" = "$BASE_BRANCH" ]; then
        printf 'merged-pr\t0\t%s\n' "$date"
        return 0
    fi
    # 6. a CLOSED (unmerged) PR names it and nothing is unlanded.
    if [ "$sha_state" = "CLOSED" ] || [ "$name_state" = "CLOSED" ]; then
        printf 'closed-pr\t0\t%s\n' "$date"
        return 0
    fi
    # 7. nothing unlanded, no PR.
    printf 'in-main\t0\t%s\n' "$date"
    return 0
}

# worker <chunk-file> <part-file> — one shard of the enumeration. A plain subshell inherits every
# variable and function, so nothing is re-derived per shard.
worker() {
    local chunk="$1" part="$2" shard="${3:-0}" sha="" ref="" out="" n=0
    while IFS="$TAB" read -r sha ref; do
        [ -n "$sha" ] || continue
        [ -n "$ref" ] || continue
        n=$((n + 1))
        out="$(verdict_for "$sha" "$ref" "$shard" "$n")"
        printf '%s\t%s\n' "$ref" "$out" >> "$part"
    done < "$chunk"
    printf '%s\n' "$n" > "$part.n"
}

# ── shard, run, assemble ────────────────────────────────────────────────────────
# Sharded because each ref costs a `rev-list` + `diff-tree`/`patch-id` pair. The cost is stated ONCE,
# with the invocation that produced it, in the COST block at the top of this file — deliberately not
# repeated here, because two copies of a measured number drift and the stale copy is the one a reader
# believes. Every shard writes its own part file, so interleaving cannot corrupt a row.
START_TS="$(date +%s)"
SHARD_DIR="$WORK/shard"
mkdir -p "$SHARD_DIR"
awk -v j="$JOBS" -v dir="$SHARD_DIR" '{ print > (dir "/chunk." (NR % j)) }' "$LISTING"

SHARD_PIDS=""
k=0
while [ "$k" -lt "$JOBS" ]; do
    chunk="$SHARD_DIR/chunk.$k"
    [ -f "$chunk" ] || : > "$chunk"
    : > "$SHARD_DIR/part.$k"
    ( worker "$chunk" "$SHARD_DIR/part.$k" "$k" ) &
    SHARD_PIDS="$SHARD_PIDS $!"
    k=$((k + 1))
done

worker_fail=0
for p in $SHARD_PIDS; do
    if ! wait "$p"; then worker_fail=$((worker_fail + 1)); fi
done

: > "$WORK/rows.tsv"
k=0
while [ "$k" -lt "$JOBS" ]; do
    if [ -s "$SHARD_DIR/part.$k" ]; then cat "$SHARD_DIR/part.$k" >> "$WORK/rows.tsv"; fi
    k=$((k + 1))
done
LC_ALL=C sort -t "$TAB" -k1,1 "$WORK/rows.tsv" > "$WORK/rows.sorted"
ROWS="$WORK/rows.sorted"
ROW_COUNT="$(wc -l < "$ROWS" | tr -d ' ')"
END_TS="$(date +%s)"

# ── header, then rows ──────────────────────────────────────────────────────────
printf '# audit-refs: repo=%s remote=%s base=%s base_sha=%s\n' "$REPO" "$REMOTE" "$BASE_REV" "$BASE_SHA"
printf '# columns: ref%sverdict%sunique_commits%slast_commit_date\n' "$TAB" "$TAB" "$TAB"
printf '# pr-state: %s\n' "$PR_STATE_NOTE"
if [ -n "$BASE_NOTE" ]; then printf '# base-note: %s\n' "$BASE_NOTE"; fi
if [ -n "$FETCH_NOTE" ]; then printf '# fetch: %s\n' "$FETCH_NOTE"; fi
counts="$(awk -F'\t' '
    { c[$2]++; total++ }
    END {
        split("in-main unique open-pr merged-pr closed-pr unmeasurable", order, " ")
        out = "total=" total
        for (i = 1; i <= 6; i++) out = out " " order[i] "=" (order[i] in c ? c[order[i]] : 0)
        print out
    }' "$ROWS")"
printf '# counts: %s\n' "$counts"
printf '# elapsed_seconds=%s\n' "$((END_TS - START_TS))"
cat "$ROWS"

# ⛔ THE PARTITION INVARIANT: one row per enumerated ref, exactly. A shard that died and lost its
# rows would otherwise be indistinguishable from "those refs are fine" — the false pass this class
# of tool fails into. Printed AFTER the rows so a reader always sees the evidence that exists.
if [ "${ROW_COUNT:-0}" -ne "$REF_COUNT" ]; then
    echo "$PROG: INVARIANT BROKEN: $ROW_COUNT row(s) for $REF_COUNT enumerated ref(s)" >&2
    echo "  (worker failures: $worker_fail) — the list above is INCOMPLETE and must not be used" >&2
    exit 6
fi

UNMEASURABLE_COUNT="$(awk -F'\t' '$2 == "unmeasurable" { n++ } END { print n + 0 }' "$ROWS")"
if [ "$UNMEASURABLE_COUNT" -gt 0 ]; then
    echo "$PROG: $UNMEASURABLE_COUNT ref(s) are UNMEASURABLE — not clean, unread" >&2
    exit 5
fi
exit 0
