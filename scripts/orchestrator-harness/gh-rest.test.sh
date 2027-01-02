#!/usr/bin/env bash
# gh-rest.test.sh — offline checks for the gh REST adapter (#1959).
#
# No network, no credentials, no real GitHub: a STUB gh (via GH_REST_REAL_GH) emits canned REST
# payloads and records every invocation, so the assertions pin the adapter's TRANSLATION — the only
# part that can silently corrupt a dispatch or a merge decision.
#
# ⛔ THE INVOCATIONS BELOW ARE COPIED FROM THE CALLERS, not invented. The first draft of this suite
# asserted shapes nobody used and shipped two P0s green:
#   * `pr list --head` was dropped => chain-merge.sh polls "the branch's PR", receives the newest
#     open PR instead, and merges an UNRELATED PR;
#   * `pr comment` printed no URL => merge-one.sh cannot extract the evidence artifact and parks
#     every reviewed PR with a false diagnosis.
# Every case below therefore names the caller it protects.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SHIM="$HERE/gh-rest/gh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0; fail=0
ck() { if [ "$2" -eq 0 ]; then pass=$((pass+1)); printf '  ok   %s\n' "$1"; else fail=$((fail+1)); printf '  FAIL %s\n' "$1"; fi; }
[ -x "$SHIM" ] || { echo "shim is not executable: $SHIM" >&2; exit 1; }

# ── the stub "real" gh ────────────────────────────────────────────────────────────────────────────
cat >"$TMP/stub-gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_LOG"
if [ "${STUB_ANY_FAIL:-0}" = 1 ]; then
  # EXACTLY what the layer prints when it gives up on a read: bucket + reset, on stderr.
  printf 'gh-limit: gh rate limit (bucket=core reset=1700003600) — FAILED after 4 attempts\n' >&2
  exit 1
fi
# §Z: a page LARGER THAN ARG_MAX. Served from a file so the fixture can be megabytes without
# travelling through this script's own argv (which would hit the very limit under test).
if [ -n "${STUB_CHECKRUNS_FILE:-}" ]; then
  case "$*" in *"check-runs"*) cat "$STUB_CHECKRUNS_FILE"; exit 0 ;; esac
fi
if [ -n "${STUB_COMMENTS_FILE:-}" ]; then
  case "$*" in *"/comments"*) cat "$STUB_COMMENTS_FILE"; exit 0 ;; esac
fi
# §Z(e): an UNPARSEABLE body with rc 0 — the "a failed read is not an empty surface" contract has to
# be reachable from the suite, and the only way to make the READ succeed while its BODY is garbage is
# to serve the garbage. (STUB_STS_FAIL fails the read in bash, which is a different path.)
if [ -n "${STUB_STATUSES_FILE:-}" ]; then
  case "$*" in *"/status") cat "$STUB_STATUSES_FILE"; exit 0 ;; esac
fi
case "$*" in *"/comments?per_page"*)
  if [ "${STUB_COMMENTS_FAIL:-0}" = 1 ]; then
    printf 'gh-limit: gh rate limit (bucket=core reset=1700003600) — FAILED after 4 attempts\n' >&2
    exit 1
  fi ;; esac
case "$*" in *"commits/"*"/status")
  if [ "${STUB_STS_FAIL:-0}" = 1 ]; then
    printf 'gh-limit: gh rate limit (bucket=core reset=1700003600) — FAILED after 4 attempts\n' >&2
    exit 1
  fi ;; esac
case "$*" in *"--jq .head.sha"*)
  if [ "${STUB_SHA_FAIL:-0}" = 1 ]; then
    # EXACTLY what the layer prints when it gives up: the bucket and the reset, on stderr.
    printf 'gh-limit: RATE LIMITED bucket=core reset=1700003600 attempts=4\n' >&2
    exit 1
  fi
  printf '%s' '75c0353907f016cf71661d8a6b11f61bf4d5092f'; exit 0 ;; esac
case "$*" in *"--auto"*) printf 'STUB: delegated auto-merge'; exit 0 ;; esac
# A DELEGATED `issue view` (PR-numbered target): real gh answers such a number with an OBJECT, and the
# adapter must pass that answer through untouched. Only the REST path below starts with `repos/`.
case "$*" in *"issue view 900 "*) printf '%s' '{"number":900,"title":"a pull request","state":"MERGED","stateReason":"","assignees":[],"url":"https://example/900"}'; exit 0 ;; esac
# POST /comments (pr comment) and GET /comments (pr view --json comments) share a path — split on method.
case "$*" in *"-X POST"*"/comments"*) printf '{"id":7,"html_url":"https://github.com/o/r/pull/8833#issuecomment-7"}'; exit 0 ;; esac
path="$(printf '%s\n' "$@" | grep -m1 -E '^repos/')"
if [ "$path" = 'repos/o/r/pulls?state=open&per_page=1' ] && [ "${STUB_LANE_LIST_BODY+x}" ]; then
  printf '%s' "$STUB_LANE_LIST_BODY"
  exit 0
fi
case "$path" in
  *"/pulls/9001/merge"*)  printf '{"merged":false,"message":"Pull Request is not mergeable"}'; exit 0 ;;
  *"/merge"*)             printf '{"sha":"abc1234def","merged":true,"message":"Pull Request successfully merged"}'; exit 0 ;;
  *"ready_for_review"*)   printf '{}'; exit 0 ;;
  # check-runs BEFORE status: "check-runs" does not contain "/status", but order still matters.
  *"check-runs"*)         printf '%s\n%s\n' \
      '{"check_runs":[{"name":"ai-review-gate","status":"completed","conclusion":"success","started_at":"2026-10-23T01:00:00Z","completed_at":"2026-10-23T01:05:00Z","details_url":"https://x/runs/1","app":{"slug":"github-actions"}},{"name":"changes","status":"in_progress","conclusion":null,"started_at":"2026-10-23T01:06:00Z","details_url":"https://x/runs/2","app":{"slug":"github-actions"}}]}' \
      '{"check_runs":[{"name":"python-ci-gate","status":"completed","conclusion":"failure","started_at":"2026-10-23T01:10:00Z","completed_at":"2026-10-23T01:20:00Z","details_url":"https://x/runs/12345/job/9","app":{"slug":"github-actions"}}]}'
      exit 0 ;;
  *"/status")             # legacy commit status (StatusContext) — not a check run
      printf '{"statuses":[{"context":"vercel/deploy","state":"pending","target_url":"https://vercel/1","creator":{"login":"vercel"}}]}'; exit 0 ;;
  *"/pulls/8833")         printf '%s' '{"number":8833,"title":"fix","state":"open","merged_at":null,"mergeable":true,"mergeable_state":"clean","draft":false,"head":{"ref":"fix/thing","sha":"75c0353907f016cf71661d8a6b11f61bf4d5092f"},"base":{"ref":"main","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"changed_files":3,"auto_merge":null,"html_url":"https://example/8833","comments":7}'; exit 0 ;;
  *"/pulls/8834")         printf '%s' '{"number":8834,"title":"auto","state":"open","merged_at":null,"mergeable":true,"mergeable_state":"clean","draft":false,"head":{"ref":"fix/auto","sha":"75c0353907f016cf71661d8a6b11f61bf4d5092f"},"base":{"ref":"main","sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},"changed_files":2,"auto_merge":{"enabled_by":{"login":"bot"},"merge_method":"squash"},"html_url":"https://example/8834","comments":0}'; exit 0 ;;
  *"/pulls/8229")         printf '%s' '{"number":8229,"state":"open","merged_at":null,"mergeable":false,"mergeable_state":"dirty","draft":false,"head":{"ref":"x","sha":"deadbeef"}}'; exit 0 ;;
  *"/pulls?state="*)      printf '%s' '[{"number":9001,"title":"unrelated newest","state":"open","merged_at":null,"mergeable":true,"mergeable_state":"clean","draft":false,"head":{"ref":"other","sha":"o1"}},{"number":3,"title":"c","state":"open","merged_at":null,"mergeable":true,"mergeable_state":"clean","draft":false,"head":{"ref":"c","sha":"c3"}},{"number":2,"title":"b","state":"open","merged_at":null,"mergeable":true,"mergeable_state":"clean","draft":false,"head":{"ref":"b","sha":"b2"}}]'; exit 0 ;;
  *"/issues?state="*)     printf '%s' '[{"number":900,"title":"a pull request","state":"open","pull_request":{"url":"x"}},{"number":8491,"title":"real issue","state":"open","labels":[{"name":"P0-blocker"}]},{"number":8492,"title":"another","state":"open","labels":[]}]'; exit 0 ;;
  *"/issues/8833/comments"*|*"/comments?per_page"*) printf '%s\n%s\n' '[{"body":"LGTM","user":{"login":"rev"},"created_at":"2026-10-17"}]' '[{"body":"second","user":{"login":"rev2"},"created_at":"2026-10-18"}]'; exit 0 ;;
  *"/issues/900")        printf '%s' '{"number":900,"title":"a pull request","state":"open","state_reason":null,"assignees":[],"html_url":"https://example/900","pull_request":{"url":"x"}}'; exit 0 ;;
  *"/issues/9008"*)      printf '%s' '{"number":9008,"title":"dup","state":"closed","state_reason":"duplicate","assignees":[]}'; exit 0 ;;
  *"/issues/8491"*)       printf '%s' '{"number":8491,"title":"real issue","state":"open","labels":[{"name":"P0-blocker"}],"assignees":[{"login":"daniel-ospina"}]}'; exit 0 ;;
esac
echo "STUB: no fixture for: $*" >&2; exit 1
STUB
chmod +x "$TMP/stub-gh"
# GH_LIMIT_DIR keeps the LIMIT LAYER (#1988) hermetic too: without it the adapter's helper would
# write its lock, ETag cache and limit record into the operator's real ~/.cache/gh-limit.
# ⛔ AND EACH CASE STARTS WITH A CLEAN BUDGET. This suite shares ONE state dir across ~50 cases and
# every case sets its own stub behaviour, so a budget/health/limit record left by an earlier case is
# state about a DIFFERENT box — and the failover now ACTS on that state (it distrusts the core pool and
# diverts or refuses reads), which made the adapter's “a refused read keeps the layer's words” cases
# fail on a message from the wrong case. Clearing the three pressure files per case is this suite's own
# hermeticity rule, not a disabled feature: a real box has ONE consistent budget, and the fabricated
# refusals this suite feeds the adapter are not observations about it.
# ⛔ AND GH_LIMIT_READ_CACHE=0 IS PART OF THAT HERMETICISM. The stub answers from ENV (STUB_SHA_FAIL),
# so two cases issue BYTE-IDENTICAL argv and expect DIFFERENT answers — the cache (correctly) keys on
# the request, so it replayed an earlier case's SUCCESS where this suite asserts a REFUSAL (measured by
# review round 2: red 7 of 10 runs). A real `gh` never varies a response by our env.
run() { rm -f "$TMP/limit/budget.json" "$TMP/limit/health" "$TMP/limit/last-limit"
        STUB_LOG="$TMP/log" GH_REST_REAL_GH="$TMP/stub-gh" GH_LIMIT_DIR="$TMP/limit" \
        GH_LIMIT_CONDITIONAL=0 GH_LIMIT_READ_CACHE=0 bash "$SHIM" "$@"; }
stublog() { cat "$TMP/log" 2>/dev/null; }
json_eq() { python3 -c "import json,sys; d=json.load(sys.stdin); print(0 if $1 else 1)" 2>/dev/null || echo 1; }
# ⛔ No `producer | grep -q`: a quiet grep writes nothing into the pipe, so the PIPE (not the content)
# decides the test. Here-string instead — see scripts/check-no-sigpipe-grep.sh.
has() { grep -q -- "$1" <<<"$2"; }
haslog() { grep -q -- "$1" <<<"$(stublog)"; }

echo "gh-rest adapter (#1959) — assertions copied from real callers"

# ── A. pr view: REST vocabulary -> gh's ───────────────────────────────────────────────────────────
out="$(run pr view 8833 --repo o/r --json state,headRefOid 2>&1)"
ck "pr view maps open -> OPEN  (sweep: PR_ST)" \
   "$(printf '%s' "$out" | json_eq 'd["state"]=="OPEN"')"
ck "pr view maps head.sha -> headRefOid  (merge-one: HEAD)" \
   "$(printf '%s' "$out" | json_eq 'd["headRefOid"].startswith("75c0353")')"
# gh itself pretty-prints --json output, so line count is not the signal: exactly ONE JSON doc is.
ck "pr view prints exactly once (no fall-through to delegate)" \
   "$(printf '%s' "$out" | python3 -c 'import json,sys
d=json.load(sys.stdin)
print(0 if isinstance(d,dict) and d.get("state")=="OPEN" else 1)' 2>/dev/null || echo 1)"
ck "mergeable true -> MERGEABLE" "$(run pr view 8833 --repo o/r --json mergeable 2>&1 | json_eq 'd["mergeable"]=="MERGEABLE"')"
ck "mergeable false -> CONFLICTING (REST mergeable_state=dirty)" \
   "$(run pr view 8229 --repo o/r --json mergeable 2>&1 | json_eq 'd["mergeable"]=="CONFLICTING"')"

# ── B. pr view WITHOUT --json delegates (plain rendering is not modelled)  — fix-one.sh:155 ───────
: >"$TMP/log"
out="$(run pr view 8833 --repo o/r --comments 2>&1)"
ck "pr view without --json DELEGATES (fix-one.sh:155 reads the raw comment dump)" \
   "$(haslog 'pr view 8833 --repo o/r --comments' && echo 0 || echo 1)"

# ── C. pr view --json comments returns an ARRAY (REST gives a count) ─────────────────────────────
out="$(run pr view 8833 --repo o/r --json comments 2>&1)"
ck "pr view --json comments is an array, not the REST count" \
   "$(printf '%s' "$out" | json_eq 'isinstance(d["comments"],list) and d["comments"][0]["body"]=="LGTM"')"

# ── D. pr checks: concatenated pages, state mapping, link, legacy statuses ───────────────────────
out="$(run pr checks 8833 --repo o/r --json name,state 2>&1)"
ck "pr checks merges CONCATENATED --paginate pages" \
   "$(printf '%s' "$out" | json_eq 'any(x["name"]=="ai-review-gate" for x in d)')"
ck "pr checks: completed -> conclusion (merge-one: gate==SUCCESS)" \
   "$(printf '%s' "$out" | json_eq 'any(x["name"]=="ai-review-gate" and x["state"]=="success" for x in d)')"
ck "pr checks: in-flight -> status" \
   "$(printf '%s' "$out" | json_eq 'any(x["name"]=="changes" and x["state"]=="in_progress" for x in d)')"
out="$(run pr checks 8833 --repo o/r --json name,link --jq '.[]|select(.name=="python-ci-gate")|.link' 2>&1)"
ck "pr checks --json name,link surfaces details_url (fix-one.sh:150 derives the run id)" \
   "$(has 'runs/12345' \"$out\" && echo 0 || echo 1)"
out="$(run pr checks 8833 --repo o/r --json name,state 2>&1)"
ck "pr checks includes LEGACY commit statuses (else a protection context is never green)" \
   "$(printf '%s' "$out" | json_eq 'any(x["name"]=="vercel/deploy" for x in d)')"

# ⛔ ORDERING FIELDS MUST SURVIVE THE PROJECTION, not just the allow-list. `startedAt` was in
# CHECK_FIELDS (so `gh pr checks --json ...,startedAt` passed the field check and was NOT delegated)
# while the projection emitted no such key — a caller ordering check runs by attempt got undefined
# on EVERY installed box, silently. MEASURED: the lander newest-attempt dedupe was inert through
# this adapter, so a re-run that came back green still read `1 FAILED check(s)`.
out="$(run pr checks 8833 --repo o/r --json name,state,startedAt,workflow 2>&1)"
ck "pr checks projects startedAt (a dedupe by newest attempt cannot work without it)" \
   "$(printf '%s' "$out" | json_eq 'all(("startedAt" in x) for x in d) and any(x.get("startedAt") for x in d)')"
ck "pr checks projects start times that can ORDER two attempts of one job (not all null)" \
   "$(printf '%s' "$out" | json_eq 'len({x.get("startedAt") for x in d if x.get("startedAt")}) >= 2')"
ck "pr checks still delegates a field it does not model (startedAt must not license a partial answer)" \
   "$(printf '%s' "$out" | json_eq 'all(("workflow" in x) for x in d)')"

# ── D2. pr checks WITHOUT --json delegates (the table is not modelled) ──────────────────────────
: >"$TMP/log"
out="$(run pr checks 8833 --repo o/r 2>&1)"
ck "pr checks without --json DELEGATES (table output is not modelled)" \
   "$(haslog 'pr checks 8833 --repo o/r' && echo 0 || echo 1)"

# ── D3. an UNMODELLED --json FIELD must delegate (the flag rule, applied to fields) ───────────────
# Measured AFTER shipping: collision_preflight.py asks for `closingIssuesReferences` — GraphQL-only,
# absent from REST. The adapter answered null, the pre-flight read that as "closes nothing", every
# candidate went INCOMPLETE and the backlog stayed 0 with capacity free: no lanes dispatched.
: >"$TMP/log"
run pr list --repo o/r --state open --json number,closingIssuesReferences >/dev/null 2>&1
ck "unservable --json field (closingIssuesReferences) DELEGATES instead of answering null" \
   "$(haslog 'closingIssuesReferences' && echo 0 || echo 1)"
: >"$TMP/log"
run pr list --repo o/r --state open --json number >/dev/null 2>&1
ck "a servable --json field still uses REST (no needless delegation)" \
   "$(haslog 'pulls?state=' && echo 0 || echo 1)"

# ── D4. `stateReason` is SERVED (the drained-backlog P0, measured 2026-10-18) ─────────────────────
# The collision pre-flight makes ONE gh-backed issue read —
# `gh issue view … --json number,title,state,stateReason,assignees,url` — and computes BOTH the
# `issue assignee/holder` surface and its `issue landed` decision from that one payload (a failed
# read marks the landed surface `issue-metadata-unavailable` beside it). Left off the allow-list the
# read DELEGATES to GraphQL: a needless draw on the scarce bucket, and on a refusal the tool recovers
# only through its own REST fallback for the refusal TEXTS it classifies as budget exhaustion (#1968)
# — any other refusal leaves the surface INCOMPLETE, which is enough to make every candidate's verdict
# unusable, so the refresh aborts by design (#1736) and `candidates.txt` stays at 0 against 200+ open
# issues. REST's issue object carries `state_reason`, so this is a SOURCE mapping, not a
# re-derivation — and `gh pr view --json stateReason` is invalid, so it must stay PR-rejected.
: >"$TMP/log"
out="$(run issue view 8491 --repo o/r --json number,state,stateReason,assignees,url 2>&1)"
ck "issue view --json stateReason is SERVED over REST (no GraphQL dependency for the pre-flight)" \
   "$(haslog 'repos/o/r/issues/8491' && ! haslog 'issue view 8491' && echo 0 || echo 1)"
ck "issue view serves stateReason as '' when REST has null (gh's own rendering)" \
   "$(printf '%s' "$out" | json_eq 'd["stateReason"]=="" and d["state"]=="OPEN"')"
: >"$TMP/log"
out="$(run issue view 9008 --repo o/r --json number,stateReason 2>&1)"
ck "issue view uppercases REST state_reason ('duplicate' -> 'DUPLICATE'), the value gh reports" \
   "$(printf '%s' "$out" | json_eq 'd["stateReason"]=="DUPLICATE"')"
ck "issue view state_reason read stays on REST (no delegation for a CLOSED issue either)" \
   "$(haslog 'repos/o/r/issues/9008' && ! haslog '9008 --repo o/r' && echo 0 || echo 1)"
# ⛔ PER-KIND, NOT GLOBAL: `gh pr view --json stateReason` is INVALID (gh 2.97.0: "Unknown JSON field:
# \"stateReason\""), so a PR consumer must still get gh's own refusal rather than a REST-invented key.
: >"$TMP/log"
run pr view 8833 --repo o/r --json stateReason >/dev/null 2>&1
ck "pr view --json stateReason still DELEGATES (gh rejects the field for PRs; REST must not invent it)" \
   "$(haslog 'pr view 8833 --repo o/r --json stateReason' && echo 0 || echo 1)"

# ── D5. `issue view` of a PR-NUMBERED target must DELEGATE, never answer `[]` ────────────────
# Issues and pull requests SHARE one number sequence, so `gh issue view <n>` on a PR number is a
# legitimate question — and it is the exact read `collision_preflight.py` makes for `issue landed`
# AND `issue assignee/holder` (#2645 in daniel-ospina/agent-infra is such a number). Measured
# 2026-10-24: the adapter applied its LIST-only "drop pull_request rows" filter on the VIEW path,
# printed `[]` with rc 0, and a fail-closed caller refused non-object JSON on BOTH surfaces. The
# candidate became INCOMPLETE, and six INCOMPLETE candidates are `ABORT: … judged NOTHING` — an
# empty dispatch backlog with capacity free, produced by the adapter (the class its own header calls
# "does not degrade the fleet, it disables it").
: >"$TMP/log"
out="$(run issue view 900 --repo o/r --json number,title,state,stateReason,assignees,url 2>&1)"
ck "issue view of a PR-numbered target DELEGATES (an empty [] is non-object JSON to the pre-flight)" \
   "$(haslog 'issue view 900 --repo o/r' && echo 0 || echo 1)"
ck "issue view of a PR-numbered target never prints the LIST shape ([])" \
   "$([ "$out" != "[]" ] && [ -n "$out" ] && echo 0 || echo 1)"
ck "issue view of a PR-numbered target returns a JSON OBJECT, the shape the caller was promised" \
   "$(printf '%s' "$out" | json_eq 'isinstance(d, dict) and d.get("number")==900')"
# NON-VACUITY for the same arm: a REAL issue number must still be served over REST, not delegated —
# otherwise "delegate on a PR" could hide a resolver that delegates everything (a silent GraphQL draw
# on the scarce bucket, which is the reason this arm exists at all).
: >"$TMP/log"
run issue view 8491 --repo o/r --json number,state >/dev/null 2>&1
ck "an ordinary issue read still stays on REST (the PR arm did not license delegating everything)" \
   "$(haslog 'repos/o/r/issues/8491' && ! haslog 'issue view 8491' && echo 0 || echo 1)"

# ── E. pr list --head must reach the API (chain-merge.sh:44 — else the WRONG PR is merged) ───────
: >"$TMP/log"
run pr list --repo o/r --state open --head BR --json number --jq '.[0].number' >/dev/null 2>&1
ck "pr list --head reaches the API as head=OWNER:BRANCH (P0: else an unrelated PR is merged)" \
   "$(haslog 'head=o:BR' && echo 0 || echo 1)"

# ── F. issue list --label must reach the API (refresh-candidates.sh severity tiers) ─────────────
: >"$TMP/log"
run issue list --repo o/r --state open --limit 300 --label P0-blocker --json number >/dev/null 2>&1
ck "issue list --label reaches the API as labels= (else P0/P1/P2 ordering inverts)" \
   "$(haslog 'labels=P0-blocker' && echo 0 || echo 1)"

# ── G. an UNMODELLED flag delegates instead of being dropped (the root-cause rule) ──────────────
: >"$TMP/log"
out="$(run pr list --repo o/r --search 'flaky' --json number 2>&1)"
ck "unmodelled flag (--search) DELEGATES rather than serving an unfiltered answer" \
   "$(haslog '--search' && echo 0 || echo 1)"

# ── H. limits / filtering ────────────────────────────────────────────────────────────────────────
ck "pr list honours --limit" "$(run pr list --repo o/r --limit 2 --json number 2>&1 | json_eq 'len(d)==2')"
ck "issue list EXCLUDES pull requests" \
   "$(run issue list --repo o/r --json number 2>&1 | json_eq '[x["number"] for x in d]==[8491,8492]')"
ck "issue view maps state" "$(run issue view 8491 --repo o/r --json number,state 2>&1 | json_eq 'd["state"]=="OPEN"')"

# ── I. pr comment MUST print the URL (merge-one.sh:452-483 parks on a missing evidence artifact) ──
printf 'review body\n' >"$TMP/rev.md"
out="$(run pr comment 8833 --repo o/r --body-file "$TMP/rev.md" 2>&1)"
ck "pr comment PRINTS the comment URL (P0: else every reviewed PR parks)" \
   "$(has 'issuecomment-7' \"$out\" && echo 0 || echo 1)"

# ── J. mutating calls ────────────────────────────────────────────────────────────────────────────
: >"$TMP/log"
run pr merge 8833 --repo o/r --squash --match-head-commit 75c0353 >/dev/null 2>&1
ck "pr merge --squash -> PUT merge_method=squash" "$(haslog 'merge_method=squash' && echo 0 || echo 1)"
# ⛔ THE POST-MERGE STEPS MUST NOT DECIDE THE EXIT CODE. The layer helper is `exec`'d, so a bare
# `[ … ] && run_real … || true` replaced the shim with the DELETE and returned ITS status: a
# SUCCESSFUL merge (this stub's DELETE always fails, as the real one does — the ref path is a
# pre-existing bug) came back rc≠0 and the caller read a landed merge as a failure.
run pr merge 8833 --repo o/r --squash --delete-branch >/dev/null 2>&1; rc=$?
ck "pr merge --delete-branch still reports SUCCESS (the branch delete cannot fail the merge)" \
   "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
ck "pr merge --delete-branch does attempt the delete" "$(haslog 'git/refs/heads' && echo 0 || echo 1)"
ck "pr merge passes --match-head-commit as sha" "$(haslog 'sha=75c0353' && echo 0 || echo 1)"
: >"$TMP/log"
run pr merge 9001 --repo o/r --squash >/dev/null 2>&1; rc=$?
ck "pr merge with body merged:false FAILS (a 200 is not a merge)" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"
: >"$TMP/log"
run pr merge 8833 --repo o/r --auto >/dev/null 2>&1
ck "pr merge --auto delegates (GraphQL-only mutation)" "$(haslog '--auto' && echo 0 || echo 1)"
ck "pr merge --auto issues NO merge PUT" "$(stublog | grep -q '/merge' && echo 1 || echo 0)"
: >"$TMP/log"
run pr merge 8833 --repo o/r >/dev/null 2>&1
ck "pr merge with NO method delegates (gh derives it from repo settings)" \
   "$(haslog 'pr merge 8833' && echo 0 || echo 1)"
: >"$TMP/log"
# ⛔ THE OUTPUT IS THE ASSERTION, NOT THE EXIT CODE: with `exec` in `run_real`, a bare form replaced
# the shim with the POST, so the confirmation line was lost while rc stayed 0 in BOTH shapes —
# asserting only rc passed on the reverted code (found in review round 4).
out="$(run pr ready 8833 --repo o/r 2>&1)"; rc=$?
ck "pr ready -> REST ready_for_review" "$(haslog 'ready_for_review' && echo 0 || echo 1)"
ck "pr ready still prints its confirmation after an exec'd request" \
   "$([ "$rc" -eq 0 ] && has 'marked as "ready for review"' "$out" && echo 0 || echo 1)"

# ── K. failures stay loud ────────────────────────────────────────────────────────────────────────
ck "a failing --jq exits NON-ZERO (empty+0 is indistinguishable from 'no rows')" \
   "$(run pr view 8833 --repo o/r --json number --jq '.number[]' >/dev/null 2>&1; [ $? -ne 0 ] && echo 0 || echo 1)"
: >"$TMP/log"
run api repos/o/r --jq .name >/dev/null 2>&1
ck "untranslated command delegates verbatim (gh api is already REST)" \
   "$(haslog 'api repos/o/r' && echo 0 || echo 1)"

# ── Z. A REFUSED READ MUST NOT LOOK LIKE AN EMPTY SURFACE ────────────────────────────────────────
# The head-sha read threw stderr away (`2>/dev/null`), so a layer refusal became "empty response" and
# the caller — which reads stdout only — turned it into NOCHECKS: a PR skipped silently every cycle on
# a box that was merely limited. The refusal's own words must reach the caller (review round 9).
# `GH_LIMIT_NO_WAIT=1` = what every bounded harness caller sets: the layer records the refusal and
# returns at once instead of sleeping 60 s (this suite has no fake clock).
out="$(GH_LIMIT_NO_WAIT=1 STUB_SHA_FAIL=1 run pr checks 8833 --repo o/r --json name,state 2>"$TMP/err-z")"; rc=$?
err="$(cat "$TMP/err-z")"
ck "pr checks on a REFUSED head-sha read names the refusal (bucket + reset) on stderr" \
   "$([ "$rc" -ne 0 ] && has 'RATE LIMITED bucket=core reset=1700003600' "$err" && echo 0 || echo 1)"
ck "pr checks on a REFUSED read prints NO surface on stdout (never a partial check set)" \
   "$([ -z "$out" ] && echo 0 || echo 1)"

# ── Y. EVERY READ KEEPS THE LAYER'S WORDS ────────────────────────────────────────────────────────
# `run_real … 2>&1 | jq` fed the refusal to jq: jq failed, its stdout was empty, and `die "$var"`
# printed a BLANK `gh-rest: ` with the bucket/reset nowhere — on four of the five reads (review
# round 10). Each must now name the bucket, and none may print a surface.
for _sub in "pr list --repo o/r --json number,title" \
            "issue list --repo o/r --json number,title" \
            "pr view 8833 --repo o/r --json state,comments" \
            "pr checks 8833 --repo o/r --json name,state"; do
  _o="$(GH_LIMIT_NO_WAIT=1 STUB_ANY_FAIL=1 run $_sub 2>"$TMP/err-y")"; _r=$?
  if [ "$_r" -ne 0 ] && has 'bucket=core reset=1700003600' "$(cat "$TMP/err-y")" && [ -z "$_o" ]; then
    pass=$((pass+1)); printf '  ok   refused %s: names the bucket and prints no surface\n' "$_sub"
  else
    fail=$((fail+1)); printf '  FAIL refused %s: rc=%s stdout=[%s] stderr=[%s]\n' \
      "$_sub" "$_r" "$_o" "$(cat "$TMP/err-y")"
  fi
done

# The COMMENTS read is the one `read_json` site whose sibling base read succeeds, so it is the only
# way to exercise that half of the fix directly.
_o="$(GH_LIMIT_NO_WAIT=1 STUB_COMMENTS_FAIL=1 run pr view 8833 --repo o/r --json state,comments 2>"$TMP/err-c")"; _r=$?
ck "a refused COMMENTS read names the bucket (not a bare jq parse error)" \
   "$([ "$_r" -ne 0 ] && has 'bucket=core reset=1700003600' "$(cat "$TMP/err-c")" \
      && ! has 'jq: parse error' "$(cat "$TMP/err-c")" && echo 0 || echo 1)"

# ── X. A REFUSED LEGACY-STATUS READ IS AN INCOMPLETE SURFACE, NOT "no legacy contexts" ────────────
# It used to return rc 0 with every StatusContext silently missing (a required context then read
# PENDING forever) and a message every caller discards.
_o="$(GH_LIMIT_NO_WAIT=1 STUB_STS_FAIL=1 run pr checks 8833 --repo o/r --json name,state 2>"$TMP/err-x")"; _r=$?
ck "a refused legacy commit-status read FAILS the call (rc!=0) and says the set is incomplete" \
   "$([ "$_r" -ne 0 ] && has 'INCOMPLETE' "$(cat "$TMP/err-x")" && [ -z "$_o" ] && echo 0 || echo 1)"

# ── Z. A PAYLOAD BIGGER THAN THE KERNEL'S LIMIT STILL PROJECTS (it used to be refused by exec) ────
# ⛔ THE DEFECT THIS PINS IS A FAILED READ THAT LOOKED LIKE "NO WORK". The projections handed the
# WHOLE check-runs / statuses / comments payload to python through argv and the environment
# (`R="$runs" S="$sts" python3 -c …`, `python3 -c … "$cs"`), which the kernel bounds by ARG_MAX.
# A BUSY PR exceeds it, the exec is refused with `Argument list too long`, the projection prints
# nothing — and the caller reads EMPTY STDOUT as an empty check surface. MEASURED on the cells
# (2026-10-25): `PR path: NO UNIT SPAWNED this cycle — 6 check surface READ-FAILED:other:
# …/gh-rest/gh: line 420: python3: Argument list too long`. So a payload over the limit must still
# produce the CORRECT check set — not merely "not crash".
#
# The fixture is sized from the box's OWN limits (min(ARG_MAX, 2 MiB), per the reproduction the
# issue prescribes) and the arm asserts the fixture REALLY exceeds it, so a machine with a huge
# ARG_MAX cannot silently turn this into a vacuous pass.
_argmax="$(getconf ARG_MAX 2>/dev/null || true)"
case "${_argmax:-}" in ''|*[!0-9]*) _argmax=1048576 ;; esac
# ⛔ SIZE FROM THE KERNEL LIMIT AND COMPARE LIKE WITH LIKE. An earlier version capped `_argmax` at
# 2 MiB and then sized the fixture at 2 × that cap — so the "cannot be vacuous" assertion compared the
# fixture against the SAME capped number it was derived from, which is ALWAYS true and is a false
# assurance on any box whose limit is bigger. The fixture is 2 × the kernel's own ARG_MAX and it is
# asserted against the kernel's own ARG_MAX (2 × ARG_MAX >= min(ARG_MAX, 2 MiB) on every box).
_big_n=$(( _argmax * 2 ))
python3 - "$TMP/big-runs.json" "$TMP/big-comments.json" "$_big_n" <<'PY'
import json, sys
runs_path, comments_path, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
pad = "x" * n          # a field the projection does NOT emit, so the fixture is big and the
                        # answer it must produce is exactly the small, known check set below.
runs = {"check_runs": [
    {"name": "ai-review-gate", "status": "completed", "conclusion": "success",
     "started_at": "2026-10-23T01:00:00Z", "completed_at": "2026-10-23T01:05:00Z",
     "details_url": "https://x/runs/1", "app": {"slug": "github-actions"},
     "output": {"summary": pad}},
    {"name": "changes", "status": "in_progress", "conclusion": None,
     "started_at": "2026-10-23T01:06:00Z", "details_url": "https://x/runs/2",
     "app": {"slug": "github-actions"}, "output": {"summary": pad}},
]}
open(runs_path, "w").write(json.dumps(runs) + "\n")
open(comments_path, "w").write(json.dumps([
    {"body": pad, "user": {"login": "rev"}, "created_at": "2026-10-17"},
    {"body": "second", "user": {"login": "rev2"}, "created_at": "2026-10-18"},
]) + "\n")
PY
_big_sz="$(wc -c <"$TMP/big-runs.json" | tr -d '[:space:]')"
ck "§Z fixture really exceeds the KERNEL limit (${_big_sz}B > ARG_MAX ${_argmax}B) — the arm cannot be vacuous" \
   "$([ "${_big_sz:-0}" -gt "$_argmax" ] && echo 0 || echo 1)"
out="$(STUB_CHECKRUNS_FILE="$TMP/big-runs.json" run pr checks 8833 --repo o/r --json name,state 2>&1)"; rc=$?
# The check set must be CORRECT, not merely non-empty: the two runs from page 1 AND the legacy
# StatusContext (a separate read, which unions into the same surface) prove both payloads arrived.
# `json_eq` prints 0/1 on stdout, so a pipeline into it decides the arm by CONTENT.
_set_ok="$(printf '%s' "$out" | json_eq 'any(x["name"]=="ai-review-gate" and x["state"]=="success" for x in d) and any(x["name"]=="changes" and x["state"]=="in_progress" for x in d) and any(x["name"]=="vercel/deploy" for x in d)')"
[ "${_set_ok:-1}" = "0" ] && _set_rc=0 || _set_rc=1
ck "§Z a check-runs payload over ARG_MAX still projects, and the check set is CORRECT" \
   "$([ "$rc" -eq 0 ] && [ "$_set_rc" -eq 0 ] && echo 0 || echo 1)"
[ "$rc" -eq 0 ] && [ "$_set_rc" -eq 0 ] \
  || printf '       rc=%s set=%s stdout=[%.300s]\n' "$rc" "${_set_ok:-?}" "$out"
# ⛔ THE EXACT FAILURE IS WHAT IS FORBIDDEN. The defect's whole signature is the KERNEL's refusal
# arriving as empty stdout; assert the words are absent from BOTH streams, so a future change that
# reintroduces argv/env passing fails here even if it happens to answer correctly on a bigger box.
ck "§Z …with NO 'Argument list too long' on stdout or stderr" \
   "$(! has 'Argument list too long' "$out" && ! has 'E2BIG' "$out" && echo 0 || echo 1)"

# The COMMENTS payload is the second argv site: a long thread on a busy PR is megabytes too.
out="$(STUB_COMMENTS_FILE="$TMP/big-comments.json" run pr view 8833 --repo o/r --json state,comments 2>&1)"; rc=$?
_comm_ok="$(printf '%s' "$out" | json_eq 'isinstance(d.get("comments"),list) and len(d["comments"])==2 and len(d["comments"][0]["body"])>1000000 and d["comments"][1]["body"]=="second"')"
[ "${_comm_ok:-1}" = "0" ] && _comm_rc=0 || _comm_rc=1
ck "§Z a >ARG_MAX COMMENTS payload survives intact (both comments, the big body untruncated)" \
   "$([ "$rc" -eq 0 ] && [ "$_comm_rc" -eq 0 ] && echo 0 || echo 1)"
ck "§Z …and that path reports no 'Argument list too long' either" \
   "$(! has 'Argument list too long' "$out" && echo 0 || echo 1)"

# ⛔ AN UNPARSEABLE BODY WITH rc 0 IS A FAILED READ, NOT AN EMPTY CHECK SET — and without an arm this
# guarantee rots: reverting it to the old `except Exception: return []` left every assertion green
# (measured). The read SUCCEEDS here (the stub exits 0) and only the document is garbage, which is the
# one path that used to answer `[]` with rc 0 — a check surface that reads "no checks".
printf '<html>oops</html>\n' >"$TMP/bad-sts.json"
out="$(STUB_STATUSES_FILE="$TMP/bad-sts.json" run pr checks 8833 --repo o/r --json name,state 2>"$TMP/err-p")"; rc=$?
ck "§Z an UNPARSEABLE check payload FAILS the read (rc!=0, no surface) and names the key" \
   "$([ "$rc" -ne 0 ] && [ -z "$out" ] && has 'cannot parse the statuses payload' "$(cat "$TMP/err-p")" && echo 0 || echo 1)"
# …while an EMPTY body with rc 0 stays benign: that is "no rows", not a refused read, so the surface
# must still be produced from the check runs alone.
printf '' >"$TMP/empty-sts.json"
out="$(STUB_STATUSES_FILE="$TMP/empty-sts.json" run pr checks 8833 --repo o/r --json name,state 2>&1)"; rc=$?
_empt_ok="$(printf '%s' "$out" | json_eq 'any(x["name"]=="ai-review-gate" for x in d)')"
ck "§Z an EMPTY status body (rc 0) still yields the check set — it is 'no rows', not a failed read" \
   "$([ "$rc" -eq 0 ] && [ "${_empt_ok:-1}" = 0 ] && echo 0 || echo 1)"

# ⛔ NON-VACUITY, PINNED IN THE SUITE RATHER THAN ONLY IN THE PR TEXT: no projection site may pass
# its payload through the environment or argv. The env form is the one the kernel refused; the
# comments form put it in argv. A grep is enough here because the SHAPE is the defect and the arms
# above already prove the behaviour (reverting to either form fails them: measured on the pre-fix
# shim, the check-runs arm dies rc=1 with `Argument list too long` and prints the kernel message
# instead of a check set).
# The patterns name the SHAPE, not the two exact lines that were removed: any payload read out of the
# environment (`os.environ`, `os.getenv`), and any of the three payload variables handed to python as
# a value. (`[$]` rather than `\$`: a `\$` inside nested quotes is consumed by the OUTER double
# quotes and silently produced a zero-match pattern here once.)
_env_sites="$(grep -vE '^[[:space:]]*#' "$SHIM" | grep -cE 'os[.](environ|getenv)' || true)"
ck "§Z no projection reads its payload from the process ENVIRONMENT" \
   "$([ "${_env_sites:-0}" -eq 0 ] && echo 0 || echo 1)"
_argv_sites="$(grep -vE '^[[:space:]]*#' "$SHIM" | grep -cE 'python3.*"[$](cs|runs|sts)"' || true)"
ck "§Z no projection hands a payload VARIABLE to python as a value" \
   "$([ "${_argv_sites:-0}" -eq 0 ] && echo 0 || echo 1)"

# ── §W. THE SHIM MARKERS STAY INSIDE THE LIMITER'S 8192-BYTE WINDOW (#3998) ─────────────────────
# `gh-limit.py` reads at most 8192 bytes of a candidate (`fh.read(8192)`, `is_harness_shim`), and this
# suite's §P pins that THIS adapter reads 32 KiB — so the two windows are pinned separately, on purpose.
# The marker IS the recursion guard (`-ef` only recognises the identical file, so a COPY of a shim had
# to be skipped by content), so a marker that drifted past the LIMITER's window would let the limiter
# exec another interposer: the measured 1,700 processes in 6 s, `fork: Resource temporarily unavailable`.
# The window is part of the contract now, so a future edit cannot silently break it.
# ⛔ THE PAIR IS THE CONTRACT, NOT EVERY FILE CALLED gh. `gh-rest/gh` and `gh-limit/gh` are installed
# beside ONE `../gh-limit.py`, and each must skip the other. `scripts/gh-shim/gh` (the #984 argv guard)
# carries its marker at byte 31551 — DELIBERATELY outside this window, `extensions/review-enforcer`
# records the reason: the documented chain is `gh-limit → argv-guard → real gh`, so the QUOTA layer
# must resolve the guard as its child, which it can only do if the guard's marker is out of the 8 KiB
# window gh-limit reads. ⛔ DO NOT "tidy" that position into this window: it silently removes the
# admin-merge gate from every cell's chain (a recorded decision, `docs/ops/gh-rate-limits.md`).
# ⛔ THE BOUND IS DERIVED, NOT A LITERAL (#3442 rule-3 class; recorded by the fixer lane). `grep -b`
# gives a 0-BASED offset, so a marker of ${#_mk} bytes is FULLY inside the limiter's 8192-byte read
# exactly when `offset + ${#_mk} <= 8192`. The previous `-lt $((8192 - 22))` spelled the marker length
# as an unattributed constant AND required `offset <= 8169`: MEASURED, a marker at offset 8170 (ending
# at byte 8191, i.e. demonstrably inside the window the resolver skips) reddened this row — a pin one
# byte STRICTER than the window it claims to pin. Deriving both ends removes both defects.
_mk='harness-gh-shim-marker'
for _s in gh-rest/gh gh-limit/gh; do
  _off="$(grep -b -o -m1 "$_mk" "$HERE/$_s" 2>/dev/null | cut -d: -f1)"
  ck "§W shim marker FULLY inside the LIMITER's 8192-byte window: $_s (offset ${_off:-none} + ${#_mk})" \
     "$([ -n "${_off:-}" ] && [ "$(( ${_off:-99999} + ${#_mk} ))" -le 8192 ] && echo 0 || echo 1)"
done
# ⛔ AND THE THIRD LAYER'S MARKER MUST SIT INSIDE THE **ADAPTER'S** 32 KiB WINDOW while staying OUTSIDE
# the limiter's 8 KiB one — that pair of facts IS the chain (`gh-limit → argv-guard → real gh`): the
# limiter must resolve the guard as its child, and the adapter must skip it rather than insert it a
# second time. A future edit that moves the guard's marker breaks one end or the other, silently.
_g_off="$(grep -b -o -m1 "$_mk" "$HERE/../gh-shim/gh" 2>/dev/null | cut -d: -f1)"
ck "§W the #984 guard's marker is FULLY outside the limiter's 8192-byte window and inside the adapter's 32768 (offset ${_g_off:-none} + ${#_mk})" \
   "$([ -n "${_g_off:-}" ] && [ "$(( ${_g_off:-0} + ${#_mk} ))" -gt 8192 ] && [ "$(( ${_g_off:-99999} + ${#_mk} ))" -le 32768 ] && echo 0 || echo 1)"

# ── §P. THE RESOLVER PREAMBLE MUST NOT FORK (#3998) ──────────────────────────────────────────────
# The wrapper walks PATH on EVERY harness call to find the real gh, and it used to run one `grep`
# (plus a `dirname`) per PATH entry that holds a gh — measured 20 grep + 2 dirname + 1 basename on a
# 21-entry PATH, ~150 ms per fork on a box at load ~250. That is what pushed the drain's presence
# probe (`gh auth token`, 20 s bound) into `answer=UNKNOWN … no candidate can be judged from this
# box` (220 occurrences, `drain=DEADLOCK`, 3 PRs unlandable). Every step of the walk is now a bash
# builtin, so the counters below stay EMPTY.
# ⛔ THE COUNTERS ARE THE TEST, because a fork leaves no trace in the output. `grep`/`dirname`/
# `basename` are stubbed to record then exec the real tool, so a regression that re-adds one of them
# fails here without needing strace — and the non-vacuity arm proves the counters actually fire.
# ⛔ GH_REST_REAL_GH IS DELIBERATELY NOT SET: that variable SHORT-CIRCUITS the walk, and every other
# case in this suite sets it — which is exactly why the walk's cost was never covered here.
# ⛔ AND NO PATH HERE CONTAINS A REAL gh ($TMP/minbin holds only bash/mktemp/rm/cat). A fixture that
# falls through the walk would otherwise exec the box's AUTHENTICATED gh, and `auth token` would print
# a real credential into the suite's output. A fallthrough must end at `cannot locate the real gh`.
mkdir -p "$TMP/spawnbin" "$TMP/stubbin" "$TMP/minbin"
# ⛔ THE COUNTED TOOL SET IS EVERY REALISTIC READER OF A CANDIDATE, not just the three the old walk
# used: the assertion is named "forks NOTHING", so a revert to `_head="$(head -c 8192 "$_f")"` — one fork
# per candidate, the alternative this PR records as rejected — must redden it too (review finding).
for _t in grep dirname basename head cut sed awk stat wc; do
  { printf '#!/usr/bin/env bash\n'
    printf 'printf "%%s\\n" %s >>"$SPAWN_LOG"\n' "$_t"
    printf 'exec /usr/bin/%s "$@"\n' "$_t"; } >"$TMP/spawnbin/$_t"
  chmod +x "$TMP/spawnbin/$_t"
done
for _t in bash mktemp rm cat; do ln -sfn "$(command -v $_t)" "$TMP/minbin/$_t"; done
# ⛔ THE STUB REPORTS THE HOP DEPTH, BECAUSE "SKIPPED" MUST BE OBSERVABLE. `HARNESS_GH_SHIM_DEPTH` is
# incremented by every shim hop and exported to the child, so the stub sees 1 when the walk landed on it
# DIRECTLY and 2 when it exec'd another interposer first. Without this the four skip arms below were
# VACUOUS (found by review, reproduced): with `_is_harness_shim() { return 1; }` every arm still went
# green, because an exec'd copy of the adapter simply resolves again and prints the same token — the row
# proved "some gh eventually ran", not "this candidate was skipped".
printf '#!/usr/bin/env bash\nprintf "%%s %%s\\n" "gho_SPAWNPROBE4242" "${HARNESS_GH_SHIM_DEPTH:-0}"\n' >"$TMP/stubbin/gh"
chmod +x "$TMP/stubbin/gh"
WANT_PROBE="gho_SPAWNPROBE4242 1"
: >"$TMP/spawn.log"        # empty BEFORE the call, so no earlier arm can mask a spawn
# ⛔ EXPORTED, NOT SET PER CALL: the counters write to `$SPAWN_LOG`, and a call that leaves it
# unset makes the STUB ITSELF fail (`>>""` is an error), so a forked tool returns empty and every
# §P arm downstream reddens for a reason that has nothing to do with what it asserts — measured
# with the `dirname` mutant, which reddened 6 rows instead of the 1 it should (mutation
# attribution found it; a mutant that reddens everything attributes nothing).
export SPAWN_LOG="$TMP/spawn.log"
out="$(GH_REST_LIMIT_HELPER=/nonexistent \
       PATH="$TMP/spawnbin:$TMP/stubbin:$TMP/minbin" bash "$SHIM" auth token 2>"$TMP/err-sp")"; _rc=$?
_spawns="$(wc -l <"$TMP/spawn.log" | tr -d '[:space:]')"
ck "§P the walk still reaches the real gh through PATH (zero-config resolution works)" \
   "$([ "$_rc" -eq 0 ] && [ "$out" = "$WANT_PROBE" ] && echo 0 || echo 1)"
# ⛔ THE EXPECTATION IS HOST-SHAPED, BECAUSE THE SHIM IS (round-2 review finding, E-1). On bash >= 5
# the walk forks NOTHING. On bash 3.2 it cannot: that shell has no `read -N` and its `read` stops at a
# NUL, so the bounded window is enforced by a `head -c 32768`-fed `grep` — 2 processes per candidate.
# SKIPPING the row there would leave the 3.2 arm unmeasured, so it asserts the bound it actually has;
# a regression that forks per PATH ENTRY still blows past it.
if (( BASH_VERSINFO[0] >= 5 )); then
  ck "§P **and the preamble forks NOTHING**: ${_spawns:-?} subprocesses per call (bash ${BASH_VERSINFO[0]})" \
     "$([ "${_spawns:-1}" -eq 0 ] && echo 0 || echo 1)"
else
  ck "§P the bash-3.2 arm's bounded read costs ${_spawns:-?} processes for ONE candidate (bound: 2)" \
     "$([ "${_spawns:-9}" -le 2 ] && echo 0 || echo 1)"
fi
ck "§P …and this fixture cannot reach the box's real gh, so it can never print a live credential" \
   "$([ "$(PATH="$TMP/spawnbin:$TMP/stubbin:$TMP/minbin" bash -c 'command -v gh')" = "$TMP/stubbin/gh" ] \
      && echo 0 || echo 1)"
# NON-VACUITY: the same counters MUST fire when those tools really run, or the arm above is inert.
: >"$TMP/spawn.log"
PATH="$TMP/spawnbin:$TMP/minbin" bash -c \
  'dirname /a/b >/dev/null; basename /a/b >/dev/null; grep -q . /dev/null || true' 2>/dev/null
_spawned="$(wc -l <"$TMP/spawn.log" | tr -d '[:space:]')"
ck "§P …and those counters are NOT inert ($_spawned of 3 direct invocations recorded)" \
   "$([ "${_spawned:-0}" -ge 3 ] && echo 0 || echo 1)"
# The arms below are what stops the walk exec'ing another interposer (the measured 1,700 processes in
# 6 s → `fork: Resource temporarily unavailable`, i.e. a box that could not spawn anything). Each
# candidate shim is placed FIRST on PATH, where the walk must SKIP it and reach the stub.
mkdir -p "$TMP/shimskip" "$TMP/oldcopy/shim" "$TMP/shims/gh-rest" "$TMP/shims/gh-limit"
cp "$HERE/gh-rest/gh" "$TMP/shims/gh-rest/gh"; cp "$HERE/gh-limit/gh" "$TMP/shims/gh-limit/gh"
cp "$HERE/gh-rest/gh" "$TMP/shimskip/gh"
# ⛔ A SIBLING `../gh-limit.py` MUST NOT MAKE A CANDIDATE A SHIM — THAT PREDICATE SILENTLY DISARMS THE
# #984 ADMIN-MERGE GUARD (round-2 review, F2, reproduced). With the guard deployed at `<d>/gh-shim/gh`
# beside `<d>/gh-limit.py`, the adapter skipped the guard and handed `gh pr merge --admin` to the real
# gh; `gh-limit.py` deleted this exact predicate in its own review round 10 for this reason
# ("a bypass of a gate is worse than the 127 it was guarding against") and `scripts/gh-shim/gh` never
# had it. So the arm below is the INVERSE of the one it replaces: a marker-less `gh` beside a helper is
# EXEC'd (one hop, `depth == 2`), because identity is the file's own sentinel.
# The fixture is a PLAIN `gh` — not a shim — sitting in a directory whose parent holds `gh-limit.py`.
# ⛔ IT CANNOT BE A MARKER-STRIPPED COPY OF THE ADAPTER: the adapter's own resolver SOURCE carries the
# sentinel literal, so a stripped copy is still identified by it (measured — an earlier version of this
# arm expected `depth 2` and got `1`). A plain script is what F2's bypass actually used: any non-shim
# `gh` beside a `../gh-limit.py` was silently skipped, which is how the #984 guard was disarmed.
printf '#!/usr/bin/env bash\nprintf "%%s %%s\\n" "gho_NOTASHIM" "${HARNESS_GH_SHIM_DEPTH:-0}"\n' >"$TMP/oldcopy/shim/gh"
chmod +x "$TMP/oldcopy/shim/gh"
printf '' >"$TMP/oldcopy/gh-limit.py"
for _c in "$TMP/shimskip:identical copy of the REST adapter" \
          "$TMP/shims/gh-rest:deployed contract copy of gh-rest" \
          "$TMP/shims/gh-limit:deployed contract copy of gh-limit"; do
  _d="${_c%%:*}"; _what="${_c#*:}"
  chmod +x "$_d/gh"
  # ⛔ STDOUT AND STDERR ARE ASSERTED SEPARATELY, and `$TMP/spawnbin` is ON THE PATH. Merging the two
  # (`2>&1`) let an unrelated stderr line decide the row: with the `dirname` and window mutants the
  # shim printed `dirname: command not found` (the stubs were not on this PATH and minbin has no such
  # tool), so the row read as a failure of the identity check when it was the FIXTURE talking —
  # mutation attribution caught it, and an arm that reddens for the wrong reason attributes nothing.
  out="$(GH_REST_LIMIT_HELPER=/nonexistent PATH="$TMP/spawnbin:$_d:$TMP/stubbin:$TMP/minbin" \
         bash "$SHIM" auth token 2>"$TMP/err-arm")"; _rc=$?
  _arm_said="$(cat "$TMP/err-arm" 2>/dev/null)"
  ck "§P a shim on PATH is SKIPPED, never exec'd — $_what" \
     "$([ "$_rc" -eq 0 ] && [ "$out" = "$WANT_PROBE" ] && ! has 'third gh-shim hop' "$_arm_said" \
        && ! has 'cannot locate the real gh' "$_arm_said" && echo 0 || echo 1)"
done
# ⛔ AND A MARKER OUTSIDE THE WINDOW IS NOT SKIPPED — that is the deliberate other half (see §W). Pin
# it, because it decides WHICH gh a cell ends up running: measured on this change, with the argv guard
# between the adapter and the real gh, the pre-#3998 whole-file `grep` SKIPPED the guard
# (`gh-rest → real gh`, #984 gate bypassed) and the bounded window now EXECS it
# (`gh-rest → gh-shim → real gh`, the documented chain).
mkdir -p "$TMP/layerguard"
{ printf '#!/usr/bin/env bash\n'
  head -c 40000 /dev/zero | tr '\0' '#'         # ONE long comment line: pushes the marker past 32 KiB
  printf '\n# harness-gh-shim-marker: past the window on purpose\nprintf "%%s\\n" "gho_GUARDCHAIN"\n'; } >"$TMP/layerguard/gh"
chmod +x "$TMP/layerguard/gh"
out="$(GH_REST_LIMIT_HELPER=/nonexistent PATH="$TMP/spawnbin:$TMP/layerguard:$TMP/stubbin:$TMP/minbin" \
       bash "$SHIM" auth token 2>"$TMP/err-guard")"; _rc=$?
ck "§P a marker PAST the 32 KiB window is NOT skipped (the window is bounded, not unbounded)" \
   "$([ "$_rc" -eq 0 ] && [ "$out" = "gho_GUARDCHAIN" ] && echo 0 || echo 1)"
out="$(GH_REST_LIMIT_HELPER=/nonexistent PATH="$TMP/spawnbin:$TMP/oldcopy/shim:$TMP/stubbin:$TMP/minbin" \
       bash "$SHIM" auth token 2>"$TMP/err-sib")"; _rc=$?
ck "§P a sibling ../gh-limit.py does NOT make a candidate a shim (a plain gh beside one is EXEC'd)" \
   "$([ "$_rc" -eq 0 ] && [ "$out" = "gho_NOTASHIM 1" ] && echo 0 || echo 1)"
# ⛔ AND WITH THE **REAL** #984 GUARD ON PATH (not a fixture): the adapter must NOT skip it. This is the
# arm that would have caught F2 as a behaviour rather than as a predicate, and it uses the shipped
# guard, so the "does the admin-merge gate stay in the chain" question is answered by the guard's own
# output. `--admin` with no evidence makes the guard REFUSE — a refusal PROVES it ran.
mkdir -p "$TMP/realguard"
cp "$HERE/../gh-shim/gh" "$TMP/realguard/gh"; chmod +x "$TMP/realguard/gh"
printf '' >"$TMP/gh-limit.py"          # the sibling F2 turned into a bypass; it must make no difference
out="$(HOME="$TMP/home-rg" GH_REST_LIMIT_HELPER=/nonexistent PATH="$TMP/spawnbin:$TMP/realguard:$TMP/stubbin:$TMP/minbin" \
       bash "$SHIM" auth token 2>&1)"; _rc=$?
rm -f "$TMP/gh-limit.py"
# ⛔ THE ADAPTER SKIPS THE ARGV GUARD, AND THAT IS THE RECORDED CHAIN: the documented order is
# `gh-limit → argv-guard → real gh`, i.e. the LIMITER resolves the guard as its child. Measured with
# the real guard on PATH: the adapter skipping it = 5 child processes / 1 guard exec (via the limiter);
# the adapter ALSO inserting it = 39 children / 8 guard execs / 240 ms — the guard's own nested `gh`
# calls re-enter the adapter (round-2 review F1). What this PR fixes is different and narrower: a
# NON-shim `gh` is no longer trusted just because a `../gh-limit.py` sits beside it (the arm above).
ck "§P the REAL #984 guard is skipped BY THE ADAPTER (the limiter owns its insertion)" \
   "$([ "$_rc" -eq 0 ] && [ "$out" = "$WANT_PROBE" ] && echo 0 || echo 1)"

# ⛔ AN UNREADABLE CANDIDATE MUST NOT TOUCH A SUCCESSFUL CALL'S STREAMS (#10009/#2305, re-introduced by
# this PR's first form and caught by review). Redirections apply LEFT TO RIGHT: with `<"$_f"` written
# BEFORE `2>/dev/null`, the SHELL reports the failed open on the CALLER's stderr while the call itself
# exits 0 — and every caller here does `… 2>&1` and parses the merged bytes as JSON, so a good read
# becomes `JSONDecodeError` (NOCHECKS / no PR merges). The candidate is execute-only, so `[ -f -x ]`
# admits it and the READ is what fails. Asserted on BOTH streams: rc 0, the token, and EMPTY stderr.
mkdir -p "$TMP/unreadable"
cp /bin/true "$TMP/unreadable/gh" 2>/dev/null || cp /usr/bin/true "$TMP/unreadable/gh"
chmod 0111 "$TMP/unreadable/gh"
out="$(GH_REST_LIMIT_HELPER=/nonexistent PATH="$TMP/spawnbin:$TMP/unreadable:$TMP/stubbin:$TMP/minbin" \
       bash "$SHIM" --version 2>"$TMP/err-unread")"; _rc=$?
ck "§P an UNREADABLE candidate adds NOTHING to a successful call's stderr (the 2>/dev/null order)" \
   "$([ -z "$(cat "$TMP/err-unread" 2>/dev/null)" ] && echo 0 || echo 1)"
chmod 0755 "$TMP/unreadable/gh"

# ⛔ A NUL-PADDED SENTINEL: on bash >= 5 the window is 32768 NON-NUL CHARACTERS, not bytes (recorded
# divergence with `scripts/gh-shim/gh`, whose limiter-side window is 8192 BYTES via `head -c`). `read`
# discards NULs WITHOUT counting them, so a marker 9000 NULs into a candidate is still inside the
# ADAPTER's window and the candidate is skipped. Pinned so the difference is a recorded fact.
mkdir -p "$TMP/nulpad"
{ head -c 9000 /dev/zero; printf '# harness-gh-shim-marker\nprintf "%%s\\n" "gho_NULPAD"\n'; } >"$TMP/nulpad/gh"
chmod +x "$TMP/nulpad/gh"
out="$(GH_REST_LIMIT_HELPER=/nonexistent PATH="$TMP/spawnbin:$TMP/nulpad:$TMP/stubbin:$TMP/minbin" \
       bash "$SHIM" auth token 2>"$TMP/err-nul")"; _rc=$?
# ⛔ AND SO IS THIS ONE (E-1), because the two arms' windows are not the same KIND of window (they are
# the same SIZE — 32 KiB — on both hosts now):
#   bash >= 5 — 32768 NON-NUL CHARACTERS, so a marker after 9000 NULs is INSIDE it → SKIPPED;
#   bash 3.2  — 32768 BYTES (the `head -c` arm), so the same marker is INSIDE it here (9 KB < 32 KB).
# Both hosts therefore answer the same here, so the row is NOT host-gated: the divergence that remains
# is only past 32 KiB of NULs — a NUL-padded fixture there is skipped on bash >= 5 (NULs are not
# counted) and NOT skipped on 3.2 (they are byte-counted), which is a SUPERSET difference that can only
# make this resolver STRICTER than the documented bound, never laxer.
ck "§P a NUL-padded sentinel past 8 KiB of BYTES is still skipped (the window counts NON-NUL chars on bash >= 5)" \
   "$([ "$_rc" -eq 0 ] && [ "$out" = "$WANT_PROBE" ] && echo 0 || echo 1)"

# ⛔ AND THE MUTUAL SHAPE THE MEASURED INCIDENT HAD: the shims resolve to EACH OTHER when the INVOKED
# shim's own directory is on PATH beside another one (1,700 processes in 6 s, `fork: Resource
# temporarily unavailable`). Every arm above invokes the repo copy and skips a FOREIGN candidate; this
# one invokes the `gh-rest` deployment copy with the `gh-limit` copy first on PATH, so both interposers
# are in the walk at once. `depth == 1` proves the invoked shim exec'd the stub, not another shim.
out="$(GH_REST_LIMIT_HELPER=/nonexistent PATH="$TMP/spawnbin:$TMP/shims/gh-limit:$TMP/shims/gh-rest:$TMP/stubbin:$TMP/minbin" \
       bash "$TMP/shims/gh-rest/gh" auth token 2>"$TMP/err-mutual")"; _rc=$?
ck "§P the MUTUAL shape resolves in one hop (gh-limit dir + invoked gh-rest copy on one PATH)" \
   "$([ "$_rc" -eq 0 ] && [ "$out" = "$WANT_PROBE" ] && ! has 'third gh-shim hop' "$(cat "$TMP/err-mutual" 2>/dev/null)" \
      && echo 0 || echo 1)"
# ── §C. THE CREDENTIAL NEVER LANDS IN AN ARTIFACT ────────────────────────────────────────
# `gh auth token`'s STDOUT IS THE CREDENTIAL. This is the one call the drain makes every cycle, and
# it now also passes through the resolver changed by #3998 — so the guarantee is ASSERTED, not
# inherited: the value must reach the caller unchanged and appear in no log, cache, spool directory
# or file beside the shim (no memo, no ETag entry, no events.log line, no leftover temp file).
_TOK='gho_TESTTOKEN_secret_9311'
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "%s"\n' "$_TOK" >"$TMP/token-gh"; chmod +x "$TMP/token-gh"
mkdir -p "$TMP/tmpspool" "$TMP/leak" "$TMP/tokbin"
cp "$TMP/token-gh" "$TMP/tokbin/gh"; chmod +x "$TMP/tokbin/gh"
out="$(TMPDIR="$TMP/tmpspool" GH_LIMIT_DIR="$TMP/leak" GH_REST_REAL_GH="$TMP/token-gh" \
       GH_REST_LIMIT_HELPER="$HERE/gh-limit.py" bash "$SHIM" auth token 2>&1)"; _rc=$?
ck "§C gh auth token through the wrapper returns the credential unchanged" \
   "$([ "$_rc" -eq 0 ] && [ "$out" = "$_TOK" ] && echo 0 || echo 1)"
_leaks="$(grep -rl -- "$_TOK" "$TMP/leak" "$TMP/tmpspool" "$HERE/gh-rest" 2>/dev/null || true)"
ck "§C …and it is in NO log, cache, spool file or file beside the shim (asserted, not assumed)" \
   "$([ -z "$_leaks" ] && echo 0 || echo 1)"
# ⛔ AND THE WALK ITSELF MUST RUN, OR THIS ROW PROVES NOTHING (review finding: #3442 rule 3).
# `GH_REST_REAL_GH` SHORT-CIRCUITS the walk, and the call above SETS it — so a
# `printf '%s' "$REAL_GH" > "$SELF_DIR/.real-gh"` inserted into the walk (the memoisation this PR
# rejected, and #3998's own candidate fix 1) executed in NO arm here: a `printf` builtin forks nothing,
# so the spawn counters cannot see it either, and `find -newer` over the repo dir could not attribute a
# file written during the §P arms. MEASURED before this fix: the mutant left the row GREEN.
# So: the variable is UNSET (the walk runs), the only `gh` on PATH is the token stub, and the shim
# under test is a COPY in a directory of its own — any cache written beside it is unambiguous, cannot
# be confused with an earlier arm's debris, and leaves the repo clean. The listing is compared as a
# SET (not by mtime), so a created OR a renamed artifact reddens it, and `out` is asserted too, so a
# row that never reached the walk cannot pass for a row that proved there is no cache.
# ⛔ §P's tool stubs STAY ON THIS PATH: on bash 3.2 the walk itself is a `head -c 32768`-fed `grep`, so
# a `minbin`-only PATH would make the resolver report `command not found` into the merged stream and
# redden this row for a reason it does not assert (CI never sees it — every CI job is bash 5).
# ⛔ AND THE STREAMS STAY SPLIT FOR THE SAME REASON: this row asserts the CACHE, not stream hygiene
# (§C's row above and §P's unreadable-candidate row own that), so a diagnostic from an arm-specific tool
# must not be able to decide it — measured in the pinned `bash:3.2` image, where a stubbed `grep` that
# cannot `exec /usr/bin/grep` failed this row on `2>&1` alone.
mkdir -p "$TMP/cachedir"
cp "$SHIM" "$TMP/cachedir/gh"; chmod +x "$TMP/cachedir/gh"
_before="$(ls -A "$TMP/cachedir")"
out="$(TMPDIR="$TMP/tmpspool" GH_LIMIT_DIR="$TMP/leak" GH_REST_LIMIT_HELPER=/nonexistent \
       PATH="$TMP/spawnbin:$TMP/tokbin:$TMP/minbin" bash "$TMP/cachedir/gh" auth token 2>"$TMP/err-cache")"; _rc=$?
_after="$(ls -A "$TMP/cachedir")"
ck "§C …and the resolver writes NO cache beside the shim, so it has nothing that can go stale" \
   "$([ "$_rc" -eq 0 ] && [ "$out" = "$_TOK" ] && [ "$_before" = "$_after" ] && echo 0 || echo 1)"

# ── §GQL. A GRAPHQL REFUSAL STILL ANSWERS FROM REST (#1959 — the reason this file exists) ────────
# #1959 measured GitHub refusing EVERY GraphQL call — including the trivial `{viewer{login}}` — while
# REST answered normally: `fleet_state.py build` read "the GitHub board could not be read" ⇒ board
# stale ⇒ claim gate INCOMPLETE ⇒ DISPATCH STOPPED, and no PR could merge. This proves the adapter's
# half of that failover by DRIVING the refusal rather than describing it: every argv mentioning
# `graphql` fails, and the modelled reads must still answer — and must never have asked.
cat >"$TMP/gql-stub" <<'GQLSTUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GQL_LOG"
case " $* " in *" graphql "*) printf 'gh: GraphQL: graphql_rate_limit (HTTP 403)\n' >&2; exit 1 ;; esac
exec "$GQL_INNER" "$@"
GQLSTUB
chmod +x "$TMP/gql-stub"
gql_run() { rm -f "$TMP/limit/budget.json" "$TMP/limit/health" "$TMP/limit/last-limit"
            : >"$TMP/gql.log"
            STUB_LOG="$TMP/log" GQL_LOG="$TMP/gql.log" GQL_INNER="$TMP/stub-gh" \
            GH_REST_REAL_GH="$TMP/gql-stub" GH_LIMIT_DIR="$TMP/limit" \
            GH_LIMIT_CONDITIONAL=0 GH_LIMIT_READ_CACHE=0 bash "$SHIM" "$@"; }
# NON-VACUITY, and it bypasses the limiter ON PURPOSE: a refusal through the layer would spend its
# documented backoff (>= 1 minute per attempt) and this suite would take an hour to prove a fixture.
out="$(GH_REST_LIMIT_HELPER=/nonexistent GH_REST_REAL_GH="$TMP/gql-stub" GQL_LOG="$TMP/gql.log" \
       GQL_INNER="$TMP/stub-gh" bash "$SHIM" api graphql -f 'query={viewer{login}}' 2>&1)"; _rc=$?
ck "§GQL …the fixture really DOES refuse GraphQL (driven: the #1959 failure, not a mock)" \
   "$([ "$_rc" -ne 0 ] && has 'graphql_rate_limit' "$out" && echo 0 || echo 1)"
out="$(gql_run pr list --repo o/r --json number,title,state 2>&1)"; _rc=$?
_pr_ok="$(printf '%s' "$out" | json_eq 'isinstance(d,list) and len(d)==3 and d[0]["state"]=="OPEN"')"
ck "§GQL the BOARD read answers over REST while GraphQL is refused (dispatch keeps working)" \
   "$([ "$_rc" -eq 0 ] && [ "${_pr_ok:-1}" = 0 ] && echo 0 || echo 1)"
ck "§GQL …and it never even attempted GraphQL (zero graphql invocations in the stub log)" \
   "$(! has 'graphql' "$(cat "$TMP/gql.log")" && echo 0 || echo 1)"
out="$(gql_run pr view 8833 --repo o/r --json state,headRefOid 2>&1)"; _rc=$?
_pv_ok="$(printf '%s' "$out" | json_eq 'd["state"]=="OPEN" and d["headRefOid"].startswith("75c0353")')"
ck "§GQL …and the per-PR read (the merge gate's input) still answers over REST" \
   "$([ "$_rc" -eq 0 ] && [ "${_pv_ok:-1}" = 0 ] && echo 0 || echo 1)"
out="$(gql_run pr view 8833 --repo o/r --json headRefOid,baseRefName,baseRefOid,changedFiles,autoMergeRequest 2>&1)"; _rc=$?
_sp_ok="$(printf '%s' "$out" | json_eq 'd["baseRefOid"]=="a"*40 and d["changedFiles"]==3 and d["autoMergeRequest"] is None and d["baseRefName"]=="main"')"
ck "§GQL pr view serves baseRefOid, changedFiles, and autoMergeRequest=null over REST (#4811)" \
   "$([ "$_rc" -eq 0 ] && [ "${_sp_ok:-1}" = 0 ] && ! has 'graphql' "$(cat "$TMP/gql.log")" && echo 0 || echo 1)"
out="$(gql_run pr view 8834 --repo o/r --json autoMergeRequest 2>&1)"; _rc=$?
_am_ok="$(printf '%s' "$out" | json_eq 'isinstance(d["autoMergeRequest"], dict) and d["autoMergeRequest"]["merge_method"]=="squash"')"
ck "§GQL pr view serves non-null autoMergeRequest object over REST (#4811)" \
   "$([ "$_rc" -eq 0 ] && [ "${_am_ok:-1}" = 0 ] && echo 0 || echo 1)"
gql_run pr list --repo o/r --json number,changedFiles >/dev/null 2>&1 || true
ck "§GQL pr list --json changedFiles still delegates (REST /pulls list omits changed_files)" \
   "$(has 'pr list --repo o/r --json number,changedFiles' "$(cat "$TMP/gql.log")" && echo 0 || echo 1)"
out="$(gql_run issue list --repo o/r --label P0-blocker --json number,title 2>&1)"; _rc=$?
# The LABEL is passed as a REST query parameter, so the filter is the API's — the stub ignores it and
# returns the unfiltered fixture, which is what makes BOTH halves assertable: the parameter must be on
# the wire (the dropped-`--label` defect inverted the P0-before-P2 ordering) and the PR-numbered row
# must still be dropped (REST /issues includes pull requests).
_il_ok="$(printf '%s' "$out" | json_eq 'isinstance(d,list) and [x["number"] for x in d]==[8491,8492]')"
ck "§GQL …and the queue read still carries its --label filter over REST (P0 ordering survives)" \
   "$([ "$_rc" -eq 0 ] && [ "${_il_ok:-1}" = 0 ] && has 'labels=P0-blocker' "$(cat "$TMP/gql.log")" \
      && echo 0 || echo 1)"

# The lane resolves the quota wrapper first, followed by the argv guard and real gh.
mkdir -p "$TMP/lane-guard" "$TMP/lane-real"
ln -s "$TMP/stub-gh" "$TMP/lane-real/gh"
cat >"$TMP/lane-guard/gh" <<'GUARD'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$LANE_GUARD_LOG"
case "$*" in
  *--admin*) exit 42 ;;
  *) printf 'guarded fallback\n' ;;
esac
GUARD
# The limiter sees the guard as a child, while the adapter skips it for translated GETs.
printf '#%9000s\n# harness-gh-shim-marker\n' '' >>"$TMP/lane-guard/gh"
chmod +x "$TMP/lane-guard/gh"
lane_run() {
  PATH="${LANE_QUOTA_DIR:-$HERE/gh-limit}:$TMP/lane-guard:$TMP/lane-real:${LANE_TOOL_PATH:-$PATH}" \
    LANE_GUARD_LOG="$TMP/lane-guard.log" STUB_LOG="$TMP/lane.log" \
    GH_LIMIT_DIR="$TMP/lane-limit" GH_LIMIT_CONDITIONAL=0 GH_LIMIT_READ_CACHE=0 \
    gh "$@"
}
out="$(lane_run pr list --repo o/r --limit 1 --json number)"; rc=$?
ck "lane wrapper routes supported JSON reads through the rate-limited REST adapter" \
   "$([ "$rc" -eq 0 ] && [ "$(printf '%s' "$out" | json_eq 'd[0]["number"]==9001')" = 0 ] \
      && has 'api repos/o/r/pulls?state=open&per_page=1' "$(cat "$TMP/lane.log" 2>/dev/null)" \
      && [ -f "$TMP/lane-limit/gh.lock" ] && [ ! -e "$TMP/lane-guard.log" ] && echo 0 || echo 1)"
out="$(STUB_LANE_LIST_BODY='' lane_run pr list --repo o/r --limit 1 --json number 2>"$TMP/lane-list.err")"; rc=$?
ck "lane PR list fails closed on a successful REST call with zero bytes" \
   "$([ "$rc" -ne 0 ] && [ -z "$out" ] && grep -Fq 'the PR list read failed' "$TMP/lane-list.err" && echo 0 || echo 1)"
out="$(STUB_LANE_LIST_BODY='[]' lane_run pr list --repo o/r --limit 1 --json number)"; rc=$?
ck "lane PR list accepts an observed empty JSON array" \
   "$([ "$rc" -eq 0 ] && [ "$out" = '[]' ] && echo 0 || echo 1)"
for body in '{}' $'[]\n[]'; do
  out="$(STUB_LANE_LIST_BODY="$body" lane_run pr list --repo o/r --limit 1 --json number 2>"$TMP/lane-list.err")"; rc=$?
  ck "lane PR list rejects a response other than one array: ${body//$'\n'/ }" \
     "$([ "$rc" -ne 0 ] && [ -z "$out" ] && grep -Fq 'the PR list read failed' "$TMP/lane-list.err" && echo 0 || echo 1)"
done
out="$(lane_run pr view 8833 --repo o/r --json number,title)"; rc=$?
ck "lane wrapper translates supported PR views" \
   "$([ "$rc" -eq 0 ] && [ "$(printf '%s' "$out" | json_eq 'd["number"]==8833')" = 0 ] && echo 0 || echo 1)"
out="$(lane_run issue view 8491 --repo=o/r --json=number)"; rc=$?
ck "lane wrapper translates supported issue views with equals-form flags" \
   "$([ "$rc" -eq 0 ] && [ "$(printf '%s' "$out" | json_eq 'd["number"]==8491')" = 0 ] && echo 0 || echo 1)"
out="$(lane_run pr list --repo o/r --state merged --json number)"; rc=$?
ck "lane wrapper preserves unsupported reads via the original guarded path" \
   "$([ "$rc" -eq 0 ] && [ "$out" = "guarded fallback" ] && echo 0 || echo 1)"
mkdir -p "$TMP/lane-no-jq"
for tool in bash env dirname basename head grep python3 mktemp rm; do
  ln -s "$(command -v "$tool")" "$TMP/lane-no-jq/$tool"
done
: >"$TMP/lane-guard.log"
out="$(LANE_TOOL_PATH="$TMP/lane-no-jq" lane_run pr list --repo o/r --limit 1 --json number 2>"$TMP/lane-no-jq.err")"; rc=$?
ck "lane wrapper keeps supported JSON reads on the guarded native path without jq" \
   "$([ "$rc" -eq 0 ] && [ "$out" = "guarded fallback" ] \
      && [ "$(cat "$TMP/lane-guard.log")" = 'pr list --repo o/r --limit 1 --json number' ] && echo 0 || echo 1)"
out="$(lane_run pr view 8833 --repo o/r)"; rc=$?
ck "lane wrapper preserves native formatting for non-JSON reads" \
   "$([ "$rc" -eq 0 ] && [ "$out" = "guarded fallback" ] && echo 0 || echo 1)"
out="$(lane_run pr list --repo o/r --label priority --json number)"; rc=$?
ck "lane wrapper preserves filters unsupported by the REST pull list" \
   "$([ "$rc" -eq 0 ] && [ "$out" = "guarded fallback" ] && echo 0 || echo 1)"
out="$(lane_run pr list --repo o/r --json number,changedFiles)"; rc=$?
ck "lane wrapper delegates projections unavailable on the REST list through the guard" \
   "$([ "$rc" -eq 0 ] && [ "$out" = "guarded fallback" ] && echo 0 || echo 1)"
out="$(lane_run pr view 8833 --repo github.com/o/r --json number)"; rc=$?
ck "lane wrapper delegates host-qualified repositories through the guard" \
   "$([ "$rc" -eq 0 ] && [ "$out" = "guarded fallback" ] && echo 0 || echo 1)"
out="$(lane_run pr list --repo o/r --head other --json number)"; rc=$?
ck "lane wrapper preserves native branch filtering across forks" \
   "$([ "$rc" -eq 0 ] && [ "$out" = "guarded fallback" ] && echo 0 || echo 1)"
out="$(lane_run pr view 8833 --repo o/r --json autoMergeRequest)"; rc=$?
ck "lane wrapper preserves the native shape of auto-merge request objects" \
   "$([ "$rc" -eq 0 ] && [ "$out" = "guarded fallback" ] && echo 0 || echo 1)"
out="$(lane_run pr list --repo o/r --limit 101 --json number)"; rc=$?
ck "lane wrapper delegates larger PR lists through the guard" \
   "$([ "$rc" -eq 0 ] && [ "$out" = "guarded fallback" ] && echo 0 || echo 1)"
out="$(lane_run pr view 8833 --repo o/r --json body)"; rc=$?
ck "lane wrapper preserves native handling of empty PR descriptions" \
   "$([ "$rc" -eq 0 ] && [ "$out" = "guarded fallback" ] && echo 0 || echo 1)"
ln -s "$HERE/gh-limit.py" "$TMP/shims/gh-limit.py"
printf '#!/usr/bin/env bash\n# harness-gh-shim-marker\nprintf "old adapter\\n"\n' >"$TMP/shims/gh-rest/gh"
out="$(LANE_QUOTA_DIR="$TMP/shims/gh-limit" lane_run pr list --repo o/r --json number)"; rc=$?
ck "lane wrapper keeps the guarded path with a pre-upgrade REST adapter beside it" \
   "$([ "$rc" -eq 0 ] && [ "$out" = "guarded fallback" ] && echo 0 || echo 1)"
out="$(GH_REST_REAL_GH="$TMP/missing-gh" lane_run pr view 8833 --repo o/r --json number)"; rc=$?
ck "lane wrapper falls back through the guard when the REST adapter cannot resolve gh" \
   "$([ "$rc" -eq 0 ] && [ "$out" = "guarded fallback" ] && echo 0 || echo 1)"
lane_run pr merge 8833 --repo o/r --admin --squash >/dev/null 2>&1; rc=$?
ck "lane wrapper forwards admin merges to the argv guard without REST translation" \
   "$([ "$rc" -eq 42 ] && has 'pr merge 8833 --repo o/r --admin --squash' "$(cat "$TMP/lane-guard.log")" && echo 0 || echo 1)"

echo
printf 'gh-rest: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
