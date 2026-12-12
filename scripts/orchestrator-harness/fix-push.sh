#!/bin/bash
# fix-push.sh — push a fixer's branch, then CARRY the review record forward when it still applies.
#
# ⛔ THE DEFECT THIS EXISTS FOR (agent-infra#4176, and it is measured): `fix-one.sh`'s brief told the
# fixer to `git push origin $BR` RAW. A raw push moves the head, and the attestation is bound to the
# head — so a base-only integration, whose reviewed DIFF is byte-identical, still killed the record.
# The next beat read "ready but blocked", re-cut the PR, and the fixer pushed again:
#
#   owner merges N PRs → the stacked PRs re-conflict → fixer merges origin/main and pushes
#   → ai-review-gate: "NO marker … is bound to <HEAD>" → re-cut → re-review → …
#
# Measured on tortoise#13879: THIRTEEN candidate markers existed and none matched, because the key is
# the diff hash and the fixer's push had moved it. The rail's carry-forward arm already distinguishes
# the two cases the fleet conflated (#767, `record-review.sh --check-carry`):
#
#   base moved, reviewed content unchanged  → the record CARRIES forward. No review is owed.
#   reviewed content changed                → the record rightly refuses. A review IS owed.
#
# So the push keeps a plain `git push` and then asks the RECORDER that one question. On a carry token
# it re-mints the record's OWN verdict at the new head — the same call shape `merge-one.sh`'s
# `_cc_rerecord` makes, and the recorder's own documented remedy for `carry`/`carry-patch`/`nodigest`
# ("do NOT run a review cycle"). On `fresh` it does nothing but say so, because the diff really
# changed and re-binding it would be recording a verdict over code nobody reviewed.
#
# ⛔ IT CANNOT INVENT A VERDICT. The verdict and the reviewed head come from the RECORD FILE, never
# from this script; only a clean-family verdict is re-minted (the recorder refuses anything else), and
# the recorder itself re-reads the live head, proves the reviewed artifact unchanged and applies its
# own target-head-red veto before writing. This is the carry arm — not a new attestation path.
#
# ⛔ THE RECORDER'S ANSWER IS NOT THE EVIDENCE — THE STORE IS. On rc=0 this script re-reads the record
# file and requires `head_sha` to BE the pushed head and the verdict to still be clean-family before it
# says a review is not owed. `merge-one.sh`'s `_cc_rerecord` pairs the same recorder call with
# `review_clean_at_head` for exactly this reason, and says it in terms: "the authorisation is finally
# re-checked against the STORE (`review_clean_at_head`), not against the verb's answer". A verb that
# reports success and leaves the record at another head means NOTHING is covered at this head, and
# `CARRY-REBOUND` over it would be a false claim of coverage — the false-PASS direction this whole
# script exists to avoid.
#
# ⛔ THE PUSH'S EXIT CODE IS THE ONLY FAILURE. A record question that cannot be answered (no recorder,
# no record, an unreadable answer) is REPORTED and the command still exits 0 — the push happened, and
# failing the fixer's turn over an attestation repair it cannot perform would lose the work. The rail
# asks the same question again at merge time; nothing is merged on this script's word.
#
# USAGE
#   fix-push.sh <PR> <BRANCH> [WORKTREE]
#
#   WORKTREE   the fixer's worktree (default: `git rev-parse --show-toplevel` of the cwd). The push is
#              issued with `git -C "$WORKTREE"` because the single-owner branch guard proves ownership
#              by a per-CHECKOUT fencing token in that worktree's git dir (agent-infra#3696) — a push
#              from anywhere else is refused as `held-by-live` by the lane's own claim.
#
# ENV
#   REPO        owner/name (default: `gh repo view` inside WORKTREE). A failed resolve is reported,
#               never guessed — a carry for the wrong repo is worse than none.
#   RECORDER    the record-review.sh to ask (default: $O/record-review.sh, else the copy beside this
#               script). Must exist, be non-empty and parse; otherwise the carry step is skipped loudly.
#
# EXIT  0 = pushed (the record step's outcome is printed; it never changes this code)
#       2 = usage / no worktree
#       N = git's own exit code when the push failed — nothing was attempted after it
set -uo pipefail

PR="${1:-}"; BR="${2:-}"; WT="${3:-}"
die() { printf 'fix-push: %s\n' "$*" >&2; exit 2; }
[ -n "$PR" ] && [ -n "$BR" ] || die "usage: fix-push.sh <PR> <BRANCH> [WORKTREE]"
case "$PR" in ''|*[!0-9]*) die "PR must be numeric (got '$PR')";; esac
[ -n "$WT" ] || WT="$(git rev-parse --show-toplevel 2>/dev/null)"
[ -n "$WT" ] && [ -d "$WT" ] || die "no worktree: pass it as the third argument (the push must be issued from the fixer's own worktree — #3696)"

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── 1. THE PUSH ────────────────────────────────────────────────────────────────────────────────────
# Output is passed through untouched: the branch-claim guard's refusal (`held-by-live`) names the
# remedy, and swallowing it would hide the one line that explains why nothing was pushed.
git -C "$WT" push origin "$BR"
push_rc=$?
if [ "$push_rc" -ne 0 ]; then
  printf 'FIX-PUSH: push FAILED rc=%s — NO record step was attempted and the head is unchanged\n' "$push_rc" >&2
  exit "$push_rc"
fi

# ── 2. THE HEAD THAT WAS ACTUALLY PUSHED, AND IT MUST BE UNAMBIGUOUS ───────────────────────────────
# The carry arm re-binds to the LIVE head the recorder reads; if the remote branch and this worktree
# disagree (a second push landed, the push was to a different ref), the two could carry it onto a
# revision nobody wrote. An ambiguous head is refused here, which is the same fail-closed rule the
# batch driver applies to a group whose heads moved.
head="$(git -C "$WT" rev-parse HEAD 2>/dev/null)"
remote_head="$(git -C "$WT" ls-remote origin "refs/heads/$BR" 2>/dev/null | awk 'NR==1{print $1}')"
if [ -z "$head" ] || [ -z "$remote_head" ]; then
  printf 'FIX-PUSH: pushed, but the head is UNREADABLE (local=%s remote=%s) — no carry attempted; the rail will ask the recorder itself at merge time\n' "${head:-none}" "${remote_head:-none}"
  exit 0
fi
if [ "$head" != "$remote_head" ]; then
  printf 'FIX-PUSH: pushed, but the live head is AMBIGUOUS (local %s… vs origin/%s %s…) — no carry attempted: a record re-bound to a revision nobody wrote is worse than a stale one\n' "${head:0:12}" "$BR" "${remote_head:0:12}"
  exit 0
fi

REPO="${REPO:-$(cd "$WT" 2>/dev/null && gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null)}"
case "${REPO:-}" in
  */*) ;;
  *) printf 'FIX-PUSH: pushed head %s…, but the repo could not be resolved — no carry attempted (set REPO=owner/name)\n' "${head:0:12}"; exit 0;;
esac

RECORDER="${RECORDER:-}"
if [ -z "$RECORDER" ]; then
  for c in "${O:-}/record-review.sh" "$SELF_DIR/../record-review.sh" "${HOME:-}/.pi/agent/scripts/record-review.sh"; do
    case "$c" in /record-review.sh) continue;; esac
    [ -f "$c" ] && [ -s "$c" ] && bash -n "$c" 2>/dev/null && { RECORDER="$c"; break; }
  done
fi
if [ -z "$RECORDER" ] || [ ! -f "$RECORDER" ] || [ ! -s "$RECORDER" ] || ! bash -n "$RECORDER" 2>/dev/null; then
  printf 'FIX-PUSH: pushed head %s…, but no usable record-review.sh was found (RECORDER/O/sibling/farm) — no carry attempted; the rail asks the same question at merge time\n' "${head:0:12}"
  exit 0
fi

# ── 3. THE ONE QUESTION: DOES THE RECORD STILL DESCRIBE WHAT WOULD MERGE? ──────────────────────────
# stdout is the ANSWER (token first), stderr is the DIAGNOSIS — kept separate for the reason
# `merge-one.sh`'s `_cc_ask` documents: a warning printed before the token made `3:unreadable` parse
# as an arm no case matched, and every such answer then bought the review this exists to prevent.
errf="${TMPDIR:-/tmp}/fix-push-$PR-cc.$$"
# ⛔ `RECORD_REVIEW_LOCAL_REPO`, NOT `LOCAL_DIFF_REPO` (agent-infra#4384). `record-review.sh:5746` does
# `LOCAL_DIFF_REPO="${RECORD_REVIEW_LOCAL_REPO:-.}"`, so a caller that sets `LOCAL_DIFF_REPO` is silently
# OVERWRITTEN — the predicate then inspects whatever cwd this script happens to have, which is the
# harness checkout, not the PR's worktree. `code_identity_carry` (the `#4105`/`#4384` arm) refuses when
# the clone it reads is not this PR's repo, so the wrong cwd turns every comment-only carry into
# `fresh` — a silent no-op whose symptom is a paid re-review.
out="$(RECORD_REVIEW_LOCAL_REPO="$WT" "$RECORDER" --check-carry "$PR" "$REPO" 2>"$errf")"; cc_rc=$?
err="$(cat "$errf" 2>/dev/null)"; rm -f "$errf" 2>/dev/null || true
token="${out%%$'\n'*}"; token="${token%%$'\t'*}"
printf 'FIX-PUSH: pushed head %s…; check-carry rc=%s answer=[%s]\n' "${head:0:12}" "$cc_rc" "${token:-<none>}"
if [ -n "$err" ]; then printf 'FIX-PUSH: check-carry said: %s\n' "$(printf '%s' "$err" | tr '\n' ' ' | cut -c1-600)"; fi

case "$token" in
  head)
    printf 'FIX-PUSH: the record already covers head %s… — nothing to re-bind\n' "${head:0:12}"
    exit 0;;
  # `carry-code` (#4384) joins this list: the reviewed CODE is identical and only the comment surface
  # moved, so the record must be re-bound at the current head exactly as a `carry-patch` is. Leaving it
  # in the catch-all would print "not a carry this script may act on" for the one case this arm exists
  # to serve, and the caller would fall back to a full re-review.
  carry|carry-patch|carry-code|nodigest) ;;
  fresh|stale)
    printf 'FIX-PUSH: the reviewed CONTENT changed — this head (%s…) needs a FRESH REVIEW and the record was NOT touched. Say so in your final message; do not try to make the old record pass.\n' "${head:0:12}"
    exit 0;;
  *)
    printf 'FIX-PUSH: check-carry answered [%s] (rc=%s), which is not a carry this script may act on — the record was NOT touched; the rail re-asks at merge time\n' "${token:-<none>}" "$cc_rc"
    exit 0;;
esac

# ── 4. THE CARRY RE-MINT, WITH THE RECORD'S OWN VERDICT AND THE REVIEWED HEAD ──────────────────────
# ⛔ THE RECORD FILE IS THE ONLY SOURCE OF THESE TWO VALUES. The path convention is the recorder's own
# (`record-review.sh`: `$HOME/.pi/agent/reviews/<owner>-<repo>-<PR>.json`, legacy `reviews/<PR>.json`),
# and the same convention is read by `landability.py` and `merge-one.sh` — this is a third READER of a
# documented name, never a second definition of it.
recfile="$HOME/.pi/agent/reviews/${REPO%/*}-${REPO#*/}-$PR.json"
[ -f "$recfile" ] || recfile="$HOME/.pi/agent/reviews/$PR.json"
store_vals() { # <record file> -> "<verdict> <head_sha>" ; non-zero when unreadable/unusable
  python3 - "$1" <<'PY' 2>/dev/null
import json, sys
try:
    rec = json.load(open(sys.argv[1], "r", encoding="utf-8"))
except Exception:
    sys.exit(1)
if not isinstance(rec, dict):
    sys.exit(1)
v = rec.get("verdict"); h = rec.get("head_sha")
if not isinstance(v, str) or not isinstance(h, str) or len(h) < 7:
    sys.exit(1)
print("%s %s" % (v, h))
PY
}
vals="$(store_vals "$recfile")" || vals=""
verdict="${vals%% *}"; rec_head="${vals##* }"
case "${verdict:-}" in
  clean|clean-micro|clean-low) ;;
  *)
    printf 'FIX-PUSH: the record at %s carries verdict [%s], which this script cannot re-mint — the record was NOT touched (only a clean-family record may be carried)\n' "$recfile" "${verdict:-unreadable}"
    exit 0;;
esac
case "${rec_head:-}" in
  ''|*[!0-9a-f]*) printf 'FIX-PUSH: the record at %s carries no usable reviewed head — the record was NOT touched\n' "$recfile"; exit 0;;
esac

# The positional head is the REVIEWED one and there is NO `--expect-head`: the recorder enters its
# carry arms only when the live head differs from that pin, and `--expect-head` refuses in exactly the
# case a carry is (recorded decision #1362 D1 — the same reason `atomic-land.sh` must not pin here).
# Same env, same reason as the check above: the re-mint's own carry arms run `code_identity_carry`, and
# a harness-cwd checkout would make them refuse the very delta the check has just proved.
RECORD_REVIEW_LOCAL_REPO="$WT" "$RECORDER" "$PR" "$rec_head" "$verdict" "$REPO"
rr=$?
if [ "$rr" -eq 0 ]; then
  # ⛔ THE STORE, NOT THE VERB. `_cc_rerecord` re-checks with `review_clean_at_head` after the same
  # call; a recorder that exits 0 and leaves the record at another head has covered NOTHING at this
  # head, and printing CARRY-REBOUND over it is a false claim of coverage (the push succeeded, so the
  # exit stays 0 — only the CLAIM is corrected).
  vals2="$(store_vals "$recfile")" || vals2=""
  verdict2="${vals2%% *}"; head2="${vals2##* }"
  [ -n "$vals2" ] || { verdict2=""; head2=""; }
  store_clean=0
  case "$verdict2" in clean|clean-micro|clean-low) store_clean=1;; esac
  if [ "$store_clean" -eq 1 ] && [ "$(printf '%s' "$head2" | tr 'A-F' 'a-f')" = "$head" ]; then
    printf 'FIX-PUSH: CARRY-REBOUND — the reviewed content is unchanged and the STORE now names head %s… with verdict %s; no review is owed for this push\n' "${head:0:12}" "$verdict2"
  else
    printf 'FIX-PUSH: CARRY-UNPROVEN — the recorder reported success (rc=0), but re-reading the STORE at %s shows verdict=[%s] head=[%s] against the pushed head %s…. The re-mint did NOT land at this head, so this head is NOT covered: a review IS owed for this push. (Nothing was invented here and the record is whatever the recorder wrote; the rail re-asks at merge time.)\n' \
      "$recfile" "${verdict2:-unreadable}" "${head2:-none}" "${head:0:12}"
  fi
else
  printf 'FIX-PUSH: CARRY-REFUSED rc=%s — the recorder would not re-bind %s to head %s… and said why above; the record is UNCHANGED and the rail re-asks at merge time (a changed diff needs a fresh review, which is what the gate exists to refuse)\n' "$rr" "$verdict" "${head:0:12}"
fi
exit 0
