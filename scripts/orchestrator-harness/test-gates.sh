#!/usr/bin/env bash
# test-gates.sh — the dispatch gate's rule table.
#
# `orch-loop.sh`'s own comment says mp_reason/review_slots "hold the rule so it is directly
# testable (and so a regression cannot hide behind a comment)" — but no test existed. This is it.
# The functions are EXTRACTED from the live script (not copy-pasted), so this test fails if the
# extraction ever stops matching — a drift guard, not a mirror.
set -u
# Default to the orch-loop.sh BESIDE this test — the SHIPPED copy — so the suite runs from a clone
# with no deployed runtime (P2, 2026-10-14 export review: the original default, $HOME/orchestrator,
# does not exist on a fresh box, so the extraction checked nothing and the suite could not run).
# Point ORCH at the live runtime ($HOME/orchestrator/orch-loop.sh) on a box to use this as a drift
# guard against the DEPLOYED copy, which is its original purpose there.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ORCH="${ORCH:-$HERE/orch-loop.sh}"
# ⛔ THE PRODUCER FOLLOWS THE CONSUMER (review round 1, P3 — agent-infra#2132). ORCH is overridable to
# point this suite at the DEPLOYED tree (the drift-guard mode this file's header documents), but
# MERGE was hard-wired to the shipped copy — so in exactly that mode the #2132 section graded a
# DEPLOYED consumer against a SHIPPED producer, and a deployed merge-one.sh still writing the fixer
# marker unconditionally was undetectable. Both now resolve against the same tree; when ORCH is not
# overridden this is the shipped merge-one.sh beside this test, as before.
MERGE="${MERGE:-$(dirname "$ORCH")/merge-one.sh}"
# ⛔ …AND SO DOES THE REPORTER (review round 2, P3). The driven `report.sh` assertions were pinned to
# the SHIPPED copy while the producer followed ORCH, so in drift mode a deployed report.sh still
# printing a raw file count was undetectable — the same defect one script over.
REPORT="${REPORT:-$(dirname "$ORCH")/report.sh}"
PASS=0; FAIL=0

# --- extract the rule functions from the live controller ---
ex() { sed -n "/^$1()/,/^}/p" "$ORCH"; }
MP="$(ex mp_reason)"
if [ "$(printf '%s' "$MP" | wc -l | tr -d ' ')" -lt 3 ]; then
  echo "❌ could not extract mp_reason from $ORCH — the rule moved or was reformatted"; exit 1
fi
# ⛔ mp_reason is no longer arithmetic-only: it validates its inputs with is_num(), the shipped
# one-liner. Extract THAT from the same file (never re-implement it here, or the suite would grade
# its own copy) and fail loudly if it moved — an undefined is_num makes every gate test read "no
# gate", i.e. a suite that passes by testing nothing.
IS_NUM_FN="$(grep -E '^is_num\(\) \{' "$ORCH")"
[ -n "$IS_NUM_FN" ] || { echo "❌ could not extract is_num() from $ORCH — mp_reason's input validation moved"; exit 1; }
eval "$IS_NUM_FN"
eval "$MP"
# ⛔ mp_reason's fail-closed arm calls is_num(), which the controller defines 30 lines above it. The
# extraction must bring the dependency along or the arm dies with "command not found" — and a command
# that never runs returns non-zero, which the gate would read as "capacity available" (fail OPEN).
_ISNUM="$(grep -E '^is_num\(\) \{' "$ORCH")"
[ -n "$_ISNUM" ] || { echo "❌ could not extract is_num() from $ORCH — mp_reason's guard cannot run"; exit 1; }
eval "$_ISNUM"
echo "extracted $(printf '%s' "$MP" | wc -l | tr -d ' ') lines of mp_reason from the live script"

MERGE_PRIORITY_AT=10
MERGE_PRIORITY_MAX_AGE_MIN=180
# A fixed clock and two land records, so the bound is exercised deterministically: the gate now needs
# EVIDENCE that a drain is happening (a land inside the window) and YOUTH (an unowned PR inside it).
MP_NOW=1800000000
MP_LAND_RECENT=$(( MP_NOW - 300 ))          # a PR landed 5 minutes ago
MP_LAND_STALE=$(( MP_NOW - 4 * 3600 ))      # the last land was 4 hours ago
ck() { # ck <label> <unowned> <lanes> <workers> <expect: gate|open> [age] [land] [open] [blocked_since]
  # `-` (not `:-`): an EXPLICIT empty argument is a CASE (an unreadable land record / age), and
  # `:-` would silently substitute the healthy default — making the release cases below unprovable.
  # ⛔ FOUR ARGUMENTS, LIKE THE SHIPPED FUNCTION (#2126). This harness passed NINE: `mp_reason` takes
  # `<unowned> <lanes> <workers> [<open>]` and reads only `$1` and `$4`, so the old call put the AGE
  # into the slot the message prints as the OPEN COUNT — every gated case read
  # `N un-owned of 5 open PR(s)` where 5 was the age default, and `$5`-`$9` were dead. A test that
  # feeds a different signature than production cannot see a production arity bug.
  local got age="${6-5}" land="${7-$MP_LAND_RECENT}" open="${8-$2}" since="${9-}"
  got="$(mp_reason "$2" "$3" "$4" "$open")"
  if [ "$5" = "gate" ] && [ -n "$got" ]; then echo "  ✅ $1  (gated)"; PASS=$((PASS+1))
  elif [ "$5" = "open" ] && [ -z "$got" ]; then echo "  ✅ $1  (dispatch allowed)"; PASS=$((PASS+1))
  else echo "  ❌ $1 — expected $5, got [${got:-<empty>}] for (prs=$2 lanes=$3 workers=$4 age=${6-5} land=${land:-<none>})"; FAIL=$((FAIL+1)); fi
}

echo
echo "=== THE RULE (owner, 2026-10-18): while ANY un-owned PR remains, issues are not opened ==="
# ⛔ NO THRESHOLD. The first argument is the WORKABLE un-owned count (un-owned PRs the harness has
# not already parked as needs-a-human). One is enough to block new work: that is the owner's rule,
# and it is the whole difference between a fleet that is BUSY and a fleet that is DRAINING.
ck "1 un-owned PR, nothing else running -> DRAIN (one is enough)"   1 0 0 gate
ck "3 un-owned PRs, 2 lanes + 5 workers   -> DRAIN"                 3 2 5 gate
ck "25 un-owned PRs, 0 workers (measured)  -> DRAIN"               25 0 0 gate
ck "56 un-owned PRs, 8 reviewers          -> DRAIN"                56 0 8 gate
ck "0 un-owned PRs, anything at all       -> issues may open"       0 2 5 open
ck "an UNREADABLE count (non-numeric)     -> DRAIN, never open"   abc 0 0 gate

echo
echo "=== regression proof: the OLD threshold form let the MEASURED queue through ==="
# The measured state this change exists for: 25 open PRs, 0 owned by a live process. The old rule was
# `unowned > MERGE_PRIORITY_AT` with MERGE_PRIORITY_AT=25, so 25 un-owned PRs read as "not a backlog"
# and the box opened MORE work from issues. This pins that the old form FAILED and the shipped form
# does not — a revert to a threshold turns the second assertion red.
MERGE_PRIORITY_AT=25
mp_reason_threshold() { if [ "${1:-0}" -gt "$MERGE_PRIORITY_AT" ] && [ $(( ${2:-0} + ${3:-0} )) -ge 1 ]; then echo gated; fi; }
old="$(mp_reason_threshold 25 0 0)"
[ -z "$old" ] && { echo "  ✅ (fixture) the OLD threshold form returns EMPTY for the measured state (25 un-owned, nothing running)"; PASS=$((PASS+1)); } \
  || { echo "  ❌ (fixture) the old form already gated 25 — this case no longer proves anything"; FAIL=$((FAIL+1)); }
new="$(mp_reason 25 0 0)"
[ -n "$new" ] && { echo "  ✅ the SHIPPED form gates it: $new"; PASS=$((PASS+1)); } \
  || { echo "  ❌ the shipped form still lets the measured queue through — a threshold is back"; FAIL=$((FAIL+1)); }

echo
echo "=== THE REPO'S OWN ANSWERS: required checks + merge authority (agent-infra#1764) ==="
# The required-check list and the review authority are read from the TARGET REPO's branch
# protection. This is the regression for the defect that deadlocked every merge: the loop carried
# TORTOISE's protection contexts as a constant, so on agent-infra (whose only required check is
# `pipeline-compliance`) it named eight checks that can never appear, forced
# `FAILED:ai-review-gate` on a PR with 22 passing checks, and the queue could not drain.
# Both repo SHAPES are pinned, plus the fail-closed arm.
RA="$HERE/repo-authority.sh"
if [ ! -f "$RA" ]; then echo "❌ repo-authority.sh is missing — the per-repo contract moved"; exit 1; fi
# shellcheck source=/dev/null
. "$RA"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/gh" <<'SH'
#!/usr/bin/env bash
# Stub: only the required_status_checks read is modelled. The API shape is the real one
# (gh api … --jq '.contexts[]' prints one context per line).
case "$*" in
  *branches/main/protection/required_status_checks*)
    case "$*" in
      *agent-infra*) printf 'pipeline-compliance\n' ;;
      *readfail*)    exit 1 ;;
      *)             printf 'pricing-artifact\ndocs\ntest-isolation\nlicense-surface\nlegal-e2e\npython-ci-gate\nai-review-gate\n' ;;
    esac
    exit 0 ;;
esac
exit 1
SH
chmod +x "$TMP/gh"
G="$TMP/gh"
eqv() { # eqv <label> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "  ✅ $1"; PASS=$((PASS+1))
  else echo "  ❌ $1 — expected [$2], got [$3]"; FAIL=$((FAIL+1)); fi
}

# (a) the resolver reads each repo's OWN protection
eqv "agent-infra resolves to [pipeline-compliance]" "pipeline-compliance" "$(required_checks daniel-ospina/agent-infra "$G")"
# ⛔ ONE NAME PER LINE (agent-infra#4339). The fake gh prints `.contexts[]` exactly as GitHub does
# — one context per line — and that IS the contract now: a space-joined rendering of this set is
# what made `secrets (gitleaks)` two names.
eqv "tortoise resolves to its name set, one name per line" \
    "$(printf 'pricing-artifact\ndocs\ntest-isolation\nlicense-surface\nlegal-e2e\npython-ci-gate\nai-review-gate')" \
    "$(required_checks daniel-ospina/tortoise "$G")"
required_checks daniel-ospina/readfail "$G" >/dev/null 2>&1; rrc=$?
[ "$rrc" -ne 0 ] && { echo "  ✅ an unreadable protection read reports FAILURE (rc=$rrc), not an empty set"; PASS=$((PASS+1)); } \
  || { echo "  ❌ an unreadable protection read exited 0 — a fail-OPEN read"; FAIL=$((FAIL+1)); }

# (b) the resolved set: env wins; protection is used otherwise; unreadable -> NON-EMPTY fallback.
# ⛔ REQ/REQ_SOURCE are set by the resolver in the CURRENT shell, so it is called WITHOUT a command
# substitution (which would run it in a subshell and lose the globals) — and there is exactly ONE
# resolver (round 6 removed the `effective_required_checks` twin that let a fix land in one copy).
REQ_OVERRIDE='custom-check'
resolve_required_checks daniel-ospina/agent-infra "$G"
eqv "REQ_OVERRIDE wins over the protection read" "custom-check" "$REQ"
eqv "…and its source is reported as 'env'" "env" "$REQ_SOURCE"
REQ_OVERRIDE=''
resolve_required_checks daniel-ospina/agent-infra "$G"
eqv "without an override the repo's protection is used" "pipeline-compliance" "$REQ"
eqv "…and its source is reported as 'protection'" "protection" "$REQ_SOURCE"
resolve_required_checks daniel-ospina/readfail "$G"
fb="$REQ"
eqv "an UNREADABLE protection read falls back to the shipped non-empty set" "$FALLBACK_REQ" "$fb"
eqv "…and its source is reported as 'fallback'" "fallback" "$REQ_SOURCE"
[ -n "$fb" ] && { echo "  ✅ the fallback is NON-EMPTY (an empty required set must never be the answer)"; PASS=$((PASS+1)); } \
  || { echo "  ❌ the fallback is empty — the fail-open the fallback exists to prevent"; FAIL=$((FAIL+1)); }
REQ_OVERRIDE=''

# (b2) the PRODUCTION caller shape (agent-infra#1764 review round 2): resolve_required_checks
# sets BOTH globals in the caller's shell. The direct-call tests above prove the resolver's
# contract; these prove the globals survive the way orch-loop.sh and merge-one.sh actually call
# it — the exact defect live-measured after round 1 (`REQ="$(…)"` subshells REQ_SOURCE away, so
# the ⚠️ fallback warning can never fire and merge-one's log printed source=?).
REQ_SOURCE=''; resolve_required_checks daniel-ospina/agent-infra "$G"
eqv "caller shape: REQ resolved" "pipeline-compliance" "${REQ:-}"
eqv "caller shape: REQ_SOURCE survives to the caller" "protection" "${REQ_SOURCE:-<EMPTY>}"
REQ_SOURCE=''; resolve_required_checks daniel-ospina/readfail "$G"
eqv "caller shape (unreadable): REQ is the non-empty fallback" "$FALLBACK_REQ" "${REQ:-}"
eqv "caller shape (unreadable): REQ_SOURCE is 'fallback' (the warning CAN fire)" "fallback" "${REQ_SOURCE:-<EMPTY>}"
REQ_OVERRIDE='custom-check'; REQ_SOURCE=''; resolve_required_checks daniel-ospina/agent-infra "$G"
eqv "caller shape (override): REQ_OVERRIDE wins" "custom-check" "${REQ:-}"
eqv "caller shape (override): REQ_SOURCE is 'env'" "env" "${REQ_SOURCE:-<EMPTY>}"
REQ_OVERRIDE=''
# (c) the authority follows from the set, by WHOLE NAME (a substring is not a match).
# ⛔ THE SET IS NEWLINE-DELIMITED (agent-infra#4339) — `nl3` is how a multi-name set is written now.
nl3() { printf '%s\n' "$@"; }
eqv "tortoise's set -> gate authority" "gate" "$(merge_authority "$(nl3 pricing-artifact docs ai-review-gate)")"
eqv "a NAME that merely contains the gate is not the gate" "rail" "$(merge_authority "ai-review-gate-extra")"
eqv "an empty set -> unknown (a stale contract refuses; never rail, never a raw merge)" "unknown" "$(merge_authority "")"
# ⛔ ROUND-12's BYPASS IS NOW CLOSED STRUCTURALLY, NOT BY A REFUSAL (agent-infra#4339). The old
# `case " $_set "` matched `REVIEW_GATE` as a SUBSTRING SPAN of a space-joined set, so
# `REVIEW_GATE='docs license-surface'` read `gate` (a RAW `gh pr merge` on the GREEN arm) while the
# classifier never enforced it. Whole-LINE membership — the same test the classifier applies — is
# what `merge_authority` uses now, so the two agree BY CONSTRUCTION for every name, including one
# containing a space, and no refusal is needed to keep them aligned.
eqv "a gate name that is a SUBSTRING SPAN of two entries is NOT the gate" "rail" \
  "$( REVIEW_GATE='docs license-surface'; merge_authority "$(nl3 pipeline-compliance docs license-surface)" )"
eqv "a gate name containing a space IS representable and is MATCHED exactly" "gate" \
  "$( REVIEW_GATE='secrets (gitleaks)'; merge_authority "$(nl3 pipeline-compliance 'secrets (gitleaks)')" )"
eqv "…and a whitespace-only REVIEW_GATE matches nothing (rail, never a silent gate)" "rail" \
  "$( REVIEW_GATE=' '; merge_authority "$(nl3 pipeline-compliance docs)" )"
eqv "…while a whitespace-only SET is still an empty contract, which must refuse" "unknown" \
  "$( REVIEW_GATE=' '; merge_authority " " )"
# ⛔ round-8 review (classes B2/B3). A WHITESPACE-bearing set made the classifier (`str.split()`,
# which splits on ANY whitespace) and `merge_authority` (a whole-name test delimited on a literal
# SPACE) disagree about the SAME string — the gate was enforced while the authority answered
# `rail`, so on a gate repo `merge-one.sh` took its rail branch and SKIPPED the fresh-context
# reviewer and the signed record. A whitespace-ONLY set was worse: `' '.split()` is `[]` to the
# classifier while a bare `-z` test called it non-empty and ROUTED it to `rail` instead of
# refusing. Both are "an empty contract must refuse, never route".
eqv "a whitespace-only set -> unknown (an empty contract must refuse, never route)" "unknown" "$(merge_authority " ")"
eqv "a NEWLINE-separated set is the contract, so the gate is recognised" "gate" "$(merge_authority "$(printf 'ai-review-gate\ndocs')")"
# ⛔ A TAB-SEPARATED VALUE IS NO LONGER SPLIT — and that is deliberate (#4339): a tab is a legal
# byte inside a name, and guessing that it means "two names" is the same defect as guessing it for
# a space. One unrecognised name = no match = `rail`/missing, which is the fail-closed direction and
# is NAMED in the caller's log line.
eqv "a TAB inside a one-line value is ONE name, not two (no silent re-split)" "rail" "$(merge_authority "$(printf 'ai-review-gate\tdocs')")"
# ⛔⛔ round-9 review, P2 — THE FIRST FIX ENUMERATED THE BYTES TO FOLD, AND AN ENUMERATION CANNOT BE
# RIGHT. The classifier splits on Python's `str.isspace()`, a SUPERSET of the POSIX `[:space:]` class
# `tr` folds; \x1c-\x1f, \x85, NBSP and U+2028 all split for Python and not for `tr`. Measured at
# the previous head: each of the three below made the classifier report the gate ENFORCED while
# `merge_authority` answered `rail` — the identical §5.1 bypass (rail ⇒ no fresh-context reviewer, no
# signed record), still open. The normaliser now uses the classifier's own rule, so all three read
# `gate`, and adding a fourth exotic separator cannot reopen the class.
# ⛔ round-10 review, P3: the assertions below originally drove ONLY `merge_authority`, so a
# normaliser/classifier MISMATCH — the exact bug they exist to catch — passed them (and did). They
# now assert BOTH readers on the same string, in both directions, and the classifier's RULE itself
# is pinned to the shipped line, and the normaliser's decode source is pinned separately, so a change
# to EITHER side turns a pin red — the rule pin for the classifier, the encoding pin for the
# normaliser. (Round-11 review, P3: the original claim was that a change to either side would turn
# one of the _agree assertions red, which was false — on a UTF-8 host both readers coincide, and
# reverting the normaliser to a hard-coded "utf-8" left the suite green.)
# ⛔ THE SHARED RULE IS NOW THE NEWLINE SPLIT (agent-infra#4339). `_normalise_set` and its python
# normaliser are GONE: both readers split the SAME newline-delimited value on newlines and compare
# whole lines, so they agree by construction without a third definition in between. This pin is the
# line `name_list` implements in bash (`awk 'NF'`) — a revert of either side turns it red.
_CLS_RULE="want = [n for n in (os.environ.get('REQ') or '').split('\\n') if n.strip(' \\t\\r\\v\\f')]"
# Capture, then classify in the SHELL — never `… | grep -qF`: the quiet grep exits at
# its FIRST match, the upstream `grep -vE` takes SIGPIPE (141), and under `pipefail`
# a FAILING drift guard reads as a pass (#864's class; the producer here writes the
# whole non-comment stream, so it is a live window, not a shape flag).
# ⛔ THE RULE MOVED WITH THE CLASSIFIER (agent-infra#2719): the split rule now ships inside
# `check-class.py`, and the sweep runs THAT file. The pin reads BOTH, because a rule that survives in
# one file while the other runs is precisely the drift this assertion exists to catch.
_ORCH_RULE_HITS="$({ grep -vE '^[[:space:]]*#' "$ORCH" 2>/dev/null; grep -vE '^[[:space:]]*#' "$HERE/check-class.py" 2>/dev/null; } || true)"
case "$_ORCH_RULE_HITS" in
  *"$_CLS_RULE"*) { echo "  ✅ the classifier splits the REQ set on NEWLINES only — the rule name_list shares (#4339)"; PASS=$((PASS+1)); } ;;
  *) { echo "  ❌ the classifier's split rule is in NEITHER orch-loop.sh nor check-class.py; name_list shares it and the two MUST agree — a whitespace split re-creates the \`secrets (gitleaks)\` defect (#4339) "; FAIL=$((FAIL+1)); } ;;
esac
_agree() { # _agree <set> -> both readers' verdicts on the SAME value, using the SHIPPED rule
  printf 'authority=%s classifier=%s' "$(merge_authority "${1:-}")" \
    "$(REQ="${1:-}" python3 -c 'import os;print("required" if "ai-review-gate" in [n for n in (os.environ.get("REQ") or "").split("\n") if n.strip()] else "not-required")')"
}
eqv "both readers agree a newline-delimited set REQUIRES the gate" "authority=gate classifier=required" "$(_agree "$(nl3 ai-review-gate docs)")"
# ⛔ A WHITESPACE-ONLY LINE IS A NAME IN BOTH READERS OR IN NEITHER (review P2 round 6, #4339).
# `awk 'NF'` and Python's `str.strip()` are DIFFERENT functions: NF is 0 only for spaces/tabs, while
# `strip()` also eats \r, NBSP, \x1c-\x1f and U+2028. On a value of one `\r` the authority carried a
# name and the classifier carried none — a NAMELESS contract that ROUTED (`rail`) instead of being
# discarded, the round-8 B3 arm. Both sides now use the six ASCII blanks, so these two rows are the
# invariant: an ASCII-blank-only line is NO name (the override is discarded loudly and the repo's own
# declaration is used), and a non-ASCII-whitespace line is ONE name in both readers.
eqv "a lone CR is NOT a name: the override is discarded and the repo declaration is used" "protection" \
  "$( REQ_OVERRIDE="$(printf '\r')"; REQ=''; REQ_SOURCE=''; resolve_required_checks daniel-ospina/agent-infra "$G" 2>"$TMP/cr.err"; printf '%s' "${REQ_SOURCE:-<EMPTY>}" )"
grep -q 'whitespace-only' "$TMP/cr.err" 2>/dev/null \
  && { echo "  ✅ …and it is discarded LOUDLY (a nameless contract must never route silently)"; PASS=$((PASS+1)); } \
  || { echo "  ❌ the CR-only override was not reported: err=[$(cat "$TMP/cr.err" 2>/dev/null)]"; FAIL=$((FAIL+1)); }
# NBSP is NOT one of the six ASCII blanks, so it IS one name — in both readers. Asserted as the
# AGREEMENT (the classifier lists the same single entry the authority matches against), never as a
# particular verdict: what matters is that neither reader invents or drops a name the other sees.
eqv "a non-ASCII whitespace line is ONE name to the authority" "rail" \
  "$( merge_authority "$(printf '\302\240')" )"
eqv "…and the SAME single name to the classifier (agreement, not a verdict)" "PENDING:$(printf '\302\240')" \
  "$(printf '[{"name":"x","state":"SUCCESS"}]' | REQ="$(printf '\302\240')" REVIEW_GATE=ai-review-gate python3 "$HERE/check-class.py" 2>/dev/null)"
eqv "a set WITHOUT the gate: both readers agree it is NOT required (the other direction)" "authority=rail classifier=not-required" "$(_agree "$(nl3 pipeline-compliance docs)")"
# ⛔ AN EXOTIC WHITESPACE INSIDE A NAME IS ORDINARY NOW, AND THAT IS THE FIX (agent-infra#4339). These
# three bytes used to split for Python's `str.split()` and not for bash, which is why a python
# normaliser was invented to reconcile the two readers. With the separator being a NEWLINE, \x1c,
# \x1d and NBSP are just bytes INSIDE one name — both readers keep the name whole, so the two agree
# without any normaliser, and a name carrying them round-trips instead of being refused.
eqv "\\x1c inside a name: both readers keep it whole (not a separator, not a refusal)" "authority=rail classifier=not-required" "$(_agree "$(printf 'ai-review-gate\034docs')")"
eqv "\\x1d inside a name: both readers keep it whole" "authority=rail classifier=not-required" "$(_agree "$(printf 'ai-review-gate\035docs')")"
eqv "NBSP inside a name: both readers keep it whole" "authority=rail classifier=not-required" "$(_agree "$(printf 'ai-review-gate\302\240docs')")"
# ⛔ round-12 review, P2: `merge_authority` matched $REVIEW_GATE as a SUBSTRING SPAN of the
# space-joined set while the classifier tests it as ONE TOKEN, so a gate NAME CONTAINING A SPACE
# made the authority `gate` (the GREEN arm's RAW merge) while the classifier never enforced it — an
# UNREVIEWED change merges. Measured at ed5ba51e: REVIEW_GATE='docs license-surface' over the set
# 'pipeline-compliance docs license-surface' answered `gate`, and the classifier said NOT enforced.
eqv "a normal single-token REVIEW_GATE is unaffected (no over-refusal)" "gate" \
  "$( REVIEW_GATE='ai-review-gate'; merge_authority "$(nl3 pipeline-compliance ai-review-gate)" )"
eqv "a whitespace-only OVERRIDE is ABSENT, not a nameless env contract (fail-closed)" "fallback" \
  "$( REQ_OVERRIDE=' '; REQ=''; REQ_SOURCE=''; resolve_required_checks daniel-ospina/readfail "$G"; printf '%s' "${REQ_SOURCE:-<EMPTY>}" )"
# ⛔ ONE AMBIGUITY, NAMED RATHER THAN GUESSED, AND THE ESCAPE HATCH IS THE NEWLINE (#4339). A
# newline-free override containing whitespace is ONE name (that is what lets `secrets (gitleaks)` be
# an override at all); an operator who means several names separates them with newlines. Both halves
# are asserted, including the stderr line that says so.
eqv "a newline-separated OVERRIDE is carried one name per line" "$(nl3 a b)" \
  "$( REQ_OVERRIDE="$(nl3 a b)"; REQ=''; REQ_SOURCE=''; resolve_required_checks daniel-ospina/agent-infra "$G"; printf '%s' "${REQ:-}" )"
eqv "a newline-free OVERRIDE with whitespace is ONE name, never split" "secrets (gitleaks)" \
  "$( REQ_OVERRIDE='secrets (gitleaks)'; REQ=''; REQ_SOURCE=''; resolve_required_checks daniel-ospina/agent-infra "$G" 2>"$TMP/ovwarn.err"; printf '%s' "${REQ:-}" )"
if grep -q "ONE required-check name containing whitespace" "$TMP/ovwarn.err" 2>/dev/null; then
  echo "  ✅ …and the operator is TOLD so, on stderr (never silently split into checks that do not exist)"; PASS=$((PASS+1))
else
  echo "  ❌ the one-name override drew no explanation — err=[$(cat "$TMP/ovwarn.err" 2>/dev/null)]"; FAIL=$((FAIL+1))
fi

# (d) the shipped classifier against BOTH shapes. Rendered from the measured surfaces:
#     agent-infra PR #1763 = 22 checks, all non-red, NO ai-review-gate row.
# ⛔ THE SHIPPED ARTIFACT IS NOW `check-class.py` (agent-infra#2719) — the classifier moved out of the
# orch-loop.sh heredoc so the sweep and the NOCHECKS arm run ONE implementation. A missing file leaves
# `$TMP/classify.py` empty and the block below reports its own "not extracted" red, as before.
cat "$HERE/check-class.py" > "$TMP/classify.py" 2>/dev/null || : > "$TMP/classify.py"
if [ -s "$TMP/classify.py" ]; then
  clr() { printf '%s' "$2" | REQ="$1" REVIEW_GATE=ai-review-gate python3 "$TMP/classify.py" 2>/dev/null; }
  AISURF='[{"name":"vendor-drift","state":"SUCCESS"},{"name":"cost-config","state":"SUCCESS"},{"name":"verify","state":"SUCCESS"},{"name":"admin-merge","state":"SUCCESS"},{"name":"drift-check","state":"SUCCESS"},{"name":"ci / lint","state":"SUCCESS"},{"name":"sigpipe-grep","state":"SUCCESS"},{"name":"bash-suites","state":"SUCCESS"},{"name":"http-pool-hygiene","state":"SUCCESS"},{"name":"pipeline-compliance","state":"SUCCESS"},{"name":"Mergify Merge Queue","state":"NEUTRAL"}]'
  TORTSURF='[{"name":"ai-review-gate","state":"SUCCESS"},{"name":"python-ci-gate","state":"SUCCESS"},{"name":"docs","state":"SKIPPED"},{"name":"test-isolation","state":"SUCCESS"},{"name":"license-surface","state":"SUCCESS"},{"name":"legal-e2e","state":"NEUTRAL"},{"name":"pricing-artifact","state":"SUCCESS"}]'
  # NEWLINE-DELIMITED (agent-infra#4339): this is the shipped set shape, and with the old
  # space-joined value the classifier would read it as ONE name and report everything PENDING.
  TORTREQ="$(printf 'ai-review-gate\npython-ci-gate\ndocs\ntest-isolation\nlicense-surface\nlegal-e2e\npricing-artifact')"
  eqv "REGRESSION: the OLD answer (tortoise's REQ on agent-infra's surface) was FAILED:ai-review-gate" \
      "FAILED:ai-review-gate" "$(clr "$TORTREQ" "$AISURF")"
  eqv "the FIX: agent-infra's own REQ on the same surface reads GREEN" \
      "GREEN" "$(clr 'pipeline-compliance' "$AISURF")"
  eqv "tortoise's shape still reads GREEN on its own REQ (behaviour preserved)" \
      "GREEN" "$(clr "$TORTREQ" "$TORTSURF")"
  # the fail-closed rule INSIDE the correct set must not be weakened by the scoping
  eqv "a required check that never reported stays PENDING" \
      "PENDING:pipeline-compliance" "$(clr 'pipeline-compliance' '[{"name":"ci / lint","state":"SUCCESS"}]')"
  # THE PAYLOAD IS NEWLINE-JOINED, SO A NAME WITH A SPACE IS ONE ENTRY (agent-infra#4339). With
  # the old `','.join` a comma-bearing name became two, and with a space join a spaced name was
  # indistinguishable from two — both reached the fixer/operator as checks nobody declared.
  eqv "a MULTI-name PENDING payload is newline-joined, verbatim" \
      "$(printf 'PENDING:docs\nsecrets (gitleaks)\ndeep,comma:(x)')" "$(clr "$(printf 'docs\nsecrets (gitleaks)\ndeep,comma:(x)')" '[{"name":"other","state":"SUCCESS"}]')"
  eqv "a required check that reported red stays FAILED" \
      "FAILED:pipeline-compliance" "$(clr 'pipeline-compliance' '[{"name":"pipeline-compliance","state":"FAILURE"}]')"
  eqv "a missing review gate on a repo that REQUIRES it stays FAILED" \
      "FAILED:ai-review-gate" "$(clr "$TORTREQ" '[{"name":"docs","state":"SUCCESS"}]')"
  # the review-gate NAME is an input too: a repo whose gate is spelled differently must still have
  # its gate ENFORCED (SKIPPED is not satisfied). A revert to the 'ai-review-gate' literal reads
  # this surface as GREEN and is RED here.
  clrg() { printf '%s' "$3" | REQ="$1" REVIEW_GATE="$2" python3 "$TMP/classify.py" 2>/dev/null; }
  eqv "a custom review-gate name is enforced (the name is an input)" \
      "FAILED:my-gate" "$(clrg "$(printf 'my-gate\nother')" 'my-gate' '[{"name":"my-gate","state":"SKIPPED"},{"name":"other","state":"SUCCESS"}]')"
  # A GATE NAME CONTAINING A SPACE IS ENFORCED, NOT REFUSED (#4339): it is one required entry, and
  # the row is compared to it as one name — SKIPPED is not satisfied, so it is FAILED by its name.
  eqv "a gate NAME with a space is matched as ONE entry end to end" \
      "FAILED:secrets (gitleaks)" "$(clrg "$(printf 'docs\nsecrets (gitleaks)')" 'secrets (gitleaks)' '[{"name":"secrets (gitleaks)","state":"SKIPPED"},{"name":"docs","state":"SUCCESS"}]')"
else
  echo "  ❌ could not extract the classifier from $ORCH"; FAIL=$((FAIL+1))
fi

# (e) the WIRING — a resolver that nothing calls is not a fix. The constants-and-functions above
# can all be right while the loop still uses a literal, so the CALL SITES are pinned too. This is
# the check that fails if #1764 is "fixed" by changing repo-authority.sh and not wiring it in.
if grep -q 'REQ="ai-review-gate python-ci-gate docs test-isolation' "$ORCH"; then
  echo "  ❌ orch-loop.sh still carries a hardcoded required-check constant"; FAIL=$((FAIL+1))
else
  echo "  ✅ orch-loop.sh carries NO hardcoded required-check constant"; PASS=$((PASS+1))
fi
wpin() { # wpin <label> <file> <fixed-string>
  if grep -qF "$3" "$2"; then echo "  ✅ $1"; PASS=$((PASS+1)); else echo "  ❌ $1 — [$3] not found in $(basename "$2")"; FAIL=$((FAIL+1)); fi
}
wline() { # wline <label> <file> <fixed-WHOLE-line at column 0>
  # A plain substring pin cannot tell `resolve_required_checks "$OR"` from the SAME text
  # wrapped in a command substitution (`REQ="$(resolve_required_checks "$OR")"`) — the wrap
  # subshells the resolver and drops REQ_SOURCE. Anchored to the whole line, the wrapped form
  # no longer matches (review round 8, P2).
  if grep -qxF "$3" "$2"; then echo "  ✅ $1"; PASS=$((PASS+1)); else echo "  ❌ $1 — the line [$3] is not present at column 0 (a wrapped/subshelled call does not count)"; FAIL=$((FAIL+1)); fi
}
eqv "agent-infra's set -> rail authority" "rail" "$(merge_authority "pipeline-compliance")"
wpin "orch-loop.sh resolves the required set in the CALLER's shell" "$ORCH" 'resolve_required_checks "$OR"'
wpin "orch-loop.sh derives the merge authority from that set" "$ORCH" 'MERGE_AUTHORITY="$(merge_authority "$REQ")"'
wpin "the classifier receives the resolved set + gate name" "$ORCH" 'REQ="$REQ" REVIEW_GATE="$REVIEW_GATE" python3'
wpin "the controller branches on the merge authority" "$ORCH" 'MERGE_AUTHORITY" = "rail"'
wline "merge-one.sh resolves the same contract in the CALLER's shell (whole line, not wrapped in a command substitution)" "$MERGE" 'resolve_required_checks "$OR"'
# #4919: the extracted contract and rail drives read the PR state. Keep those
# reads off the network and record every unexpected invocation, even on refusal.
mkdir -p "$TMP/ghspy"
cat > "$TMP/ghspy/gh" <<'GHSPY'
#!/bin/bash
if [ "$#" -eq 9 ] && [ "$*" = "pr view 1764 --repo daniel-ospina/agent-infra --json state --jq .state" ]; then
  echo OPEN
  exit 0
fi
if [ "$#" -eq 9 ] && [ "$*" = 'pr view 1764 --repo daniel-ospina/agent-infra --json body --jq .body // ""' ]; then
  echo 'Maintenance without issue closure'
  exit 0
fi
printf '%s\n' "$*" >> "${GH_SPY:?gh-spy invoked without GH_SPY}"
exit 1
GHSPY
chmod +x "$TMP/ghspy/gh"
_rail_path="$PATH"
PATH="$TMP/ghspy:$PATH"
export GH_SPY="$TMP/railO/gh-spy.txt"
mkdir -p "$TMP/railO"
: > "$GH_SPY"
# (e2) …and BEHAVIOURALLY. The grep above cannot see a command substitution around the call (the
# wrapped form CONTAINS the same substring), so the round-2 defect — REQ_SOURCE lost, `source=?`
# printed, the fallback warning never firing, and the authority-unknown refusal tripping on every
# PR — could return with every pin green (review round 8, P2; the PR body listed this mutant as
# verified RED). Extract merge-one.sh's shipped contract block and DRIVE it: with a resolver that
# sets BOTH globals, a direct call leaves REQ/REQ_SOURCE/AUTHORITY set; the subshell shape leaves
# REQ empty and fires the refusal (exit 5).
awk '/^# ── the repo.s merge authority \(agent-infra#1764\)/{f=1} /^if \[ "\$MERGE_AUTHORITY" = "rail" \]; then/{f=0} f' "$MERGE" > "$TMP/contract.sh"
if [ -s "$TMP/contract.sh" ] && bash -n "$TMP/contract.sh" 2>/dev/null; then
  _c_out="$( REQ_OVERRIDE=''; REQ=''; L="$TMP/contract.log"; OR=daniel-ospina/agent-infra; PR=1764
    resolve_required_checks() { REQ='pipeline-compliance'; REQ_SOURCE='protection'; return 0; }
    merge_authority() { printf 'rail\n'; }
    # shellcheck disable=SC1090
    . "$TMP/contract.sh"
    printf 'REQ=%s SRC=%s AUTH=%s' "$REQ" "${REQ_SOURCE:-}" "$MERGE_AUTHORITY" )" 2>/dev/null
  _c_rc=$?
  if [ "$_c_rc" = "0" ] && [ "$_c_out" = "REQ=pipeline-compliance SRC=protection AUTH=rail" ]; then
    echo "  ✅ merge-one.sh's resolver runs in the CALLER's shell — REQ and REQ_SOURCE survive the call"; PASS=$((PASS+1))
  else
    echo "  ❌ the resolver did not survive its call site (rc=$_c_rc out=[$_c_out]) — a command-substitution wrap drops REQ_SOURCE and trips the authority-unknown refusal on every PR"; FAIL=$((FAIL+1))
  fi
else
  echo "  ❌ could not extract merge-one.sh's repo-authority contract block"; FAIL=$((FAIL+1))
fi
# (f) the missing-rail REFUSAL is BEHAVIOURAL, not textual. A grep pin cannot tell a live guard
# from one neutered to `if false` (the refusal echo stays in the file either way) — that is the
# inert-enforcer class this repo treats as category A. So the rail branch is EXTRACTED and DRIVEN
# with the rail absent: it must exit 6 (a refusal), not fall through to the rest of the script.
# The extraction starts at record_at_head() (#1825): rail mode now asks whether this head already
# carries a head-bound review record BEFORE it may run the rail, so that helper — and rail_attempt,
# which took over the retry/park/invoke block — are part of the driven region. Starting at the
# `if [ "$MERGE_AUTHORITY" = "rail" ]` line would leave both undefined, every drive would fall
# through the evidence test with a `command not found`, and the rail would never be invoked.
{ printf 'SELF=%q\n' "$(cd "$(dirname "$MERGE")" && pwd)"
  printf '%s\n' 'BR=fix/1764' 'lane_report_gate() { return 6; }'
  grep -m1 '^is_num() {' "$MERGE"; grep -m1 '^is_limit() {' "$MERGE"
  awk '/^record_at_head\(\) \{/{f=1} f&&/^# ── 1\) fresh-context review/{f=0} f' "$MERGE"; } > "$TMP/railbranch.sh"
# #1825 — the merge-store fixture. Rail mode only HANDS OFF to the rail when the head already
# carries a head-bound record; otherwise it mints the evidence first. So every drive that expects
# a rail INVOCATION must present one — seeded in a throwaway HOME, never in the real store — and a
# drive that expects NO invocation must present none. `seed_record <home> <pr> <head>` writes the
# repo-qualified record exactly as record-review.sh names it.
seed_record() {
  mkdir -p "$1/.pi/agent/reviews"
  printf '{"pr":%s,"head_sha":"%s","verdict":"clean","repo":"daniel-ospina/agent-infra","reviewed_at":"2026-10-17T00:00:00Z"}\n' \
    "$2" "$3" > "$1/.pi/agent/reviews/daniel-ospina-agent-infra-$2.json"
}
# ONE record per PR fits the store (the filename is repo-qualified), so each drive that expects
# evidence seeds the head IT is about — immediately above the drive, so a drive cannot silently
# run against another drive's head.
SEED_HOME="$TMP/seedhome"; mkdir -p "$SEED_HOME"
if [ -s "$TMP/railbranch.sh" ] && grep -q 'refusing to fall back to a raw gh pr merge' "$TMP/railbranch.sh"; then
  mkdir -p "$TMP/railrepo" "$TMP/railO/state"
  ( MERGE_AUTHORITY=rail; REPO="$TMP/railrepo"; PR=1764; OR=daniel-ospina/agent-infra; \
    L="$TMP/railO/merge.log"; O="$TMP/railO"; HEAD=deadbeefdeadbeefdeadbeefdeadbeefdeadbeef; RAIL_TRIES=3; \
    . "$TMP/railbranch.sh" ) >/dev/null 2>&1; mrc=$?
  [ "$mrc" = "6" ] && { echo "  ✅ a missing rail EXITS 6 (refusal) with no gh pr merge fallback"; PASS=$((PASS+1)); } \
    || { echo "  ❌ a missing rail exited $mrc, not 6 — the guard is inert or absent"; FAIL=$((FAIL+1)); }
else
  echo "  ❌ could not extract the rail branch from merge-one.sh"; FAIL=$((FAIL+1))
fi
wpin "merge-one.sh runs the repo's rail, not a raw merge" "$MERGE" 'bash "$RAIL" "$PR" --repo "$OR" -- --squash'
# …and the ABSENCE of a raw merge ON THE RAIL PATH (review round 8, P2). The pin above is a
# PRESENCE grep, so `gh pr merge …` added ALONGSIDE the rail call stays green — and the rail-branch
# drives below did not stub `gh`, so the bypass was invisible to them. Static absence first
# (anchored to a COMMAND line, so the `raw gh pr merge` warning text in an echo cannot match),
# then the behavioural `gh` spy on PATH across the rail drives.
if grep -qE '^[[:space:]]*gh[[:space:]]+pr[[:space:]]+merge' "$TMP/railbranch.sh"; then
  echo "  ❌ merge-one.sh's rail branch issues a raw 'gh pr merge' — the exact bypass this branch forbids"; FAIL=$((FAIL+1))
else
  echo "  ✅ merge-one.sh's rail branch issues NO raw 'gh pr merge' (static absence pin)"; PASS=$((PASS+1))
fi

# RAIL_TRIES is deliberately NOT set here (review round 5, P1): the drive used to supply it, so
# the suite could not tell a shipped script that DEFAULTS it from one that expands it bare under
# `set -u`. With it unset — the production default, since nothing in install.sh, the launchd plist,
# the README or a cell keys.env sets it — the shipped text died `unbound variable` at the cap
# comparison and the park was never written, i.e. rail mode was dead and the spawn loop reopened.
# (g) the rail park is REFRESHED on a head change — BEHAVIOURAL (review P1, round 1). The guarded
# write left a PREVIOUS head's park in place forever: a new head reached the cap, saw the stale
# file, never recorded itself, and exit 0'd — so the sweep (which honours a park only when its
# CONTENT matches the current head) re-spawned a rail worker every cycle forever, the exact burn
# RAIL_TRIES exists to close. Driven with a REFUSING rail at the cap and a stale older-head park:
# the park file must come back holding the NEW head.
mkdir -p "$TMP/railrepo/scripts" "$TMP/railO/state"
printf '#!/bin/bash\nexit 1\n' > "$TMP/railrepo/scripts/admin-merge.sh"   # a rail that REFUSES
chmod +x "$TMP/railrepo/scripts/admin-merge.sh"
seed_record "$SEED_HOME" 1764 bbbb2222bbbb2222bbbb2222bbbb2222bbbb2222
printf '%s %s\n' bbbb2222bbbb2222bbbb2222bbbb2222bbbb2222 3 > "$TMP/railO/state/railcount-1764"
printf '%s\n' aaaa1111aaaa1111aaaa1111aaaa1111aaaa1111  > "$TMP/railO/state/parked-1764"                  # a STALE park, older head
( HOME="$SEED_HOME"; MERGE_AUTHORITY=rail; REPO="$TMP/railrepo"; PR=1764; OR=daniel-ospina/agent-infra; \
  L="$TMP/railO/merge.log"; O="$TMP/railO"; HEAD=bbbb2222bbbb2222bbbb2222bbbb2222bbbb2222; \
  . "$TMP/railbranch.sh" ) >/dev/null 2>&1; prc=$?
_parked="$(cat "$TMP/railO/state/parked-1764" 2>/dev/null)"
[ "$prc" = "0" ] && [ "$_parked" = "bbbb2222bbbb2222bbbb2222bbbb2222bbbb2222" ] \
  && { echo "  ✅ the rail park is REFRESHED on a head change (a stale older-head park cannot block it)"; PASS=$((PASS+1)); } \
  || { echo "  ❌ rail park not refreshed: rc=$prc parked=[$_parked] (expected bbbb2222bbbb2222bbbb2222bbbb2222bbbb2222 — the stale aaaa1111aaaa1111aaaa1111aaaa1111aaaa1111 park survived the cap, so the spawn loop reopens)"; FAIL=$((FAIL+1)); }

# (g2) the rail is ACTUALLY INVOKED with RAIL_TRIES UNSET — the exact line (and only line) the
# round-5 P1 made unreachable: the worker died `unbound variable` at the cap comparison, so
# `bash "$RAIL"` was never reached and no rail-mode PR could ever merge. A fresh head with a rail
# that SUCCEEDS must reach it and record the merge; a text pin on that line proves nothing.
# The stub RECORDS its argv and cwd, so the invocation CONTRACT is driven too, not just greped
# (review round 6, P2): the real rails are called as `<PR> --repo <OR> -- --squash` from $REPO.
rm -f "$TMP/railO/state/railcount-1764" "$TMP/railO/state/merged-1764.done" "$TMP/railO/rail-argv.txt"
# ⚠️ review round 6: the stub must RECORD argv and cwd (via a heredoc, so the inner $PWD/$* are not
# eaten by an outer printf) — the invocation CONTRACT is then driven, not merely greped.
cat > "$TMP/railrepo/scripts/admin-merge.sh" <<RAILSTUB
#!/bin/bash
printf '%s\n' "\$PWD" "\$*" > "$TMP/railO/rail-argv.txt"
exit 0
RAILSTUB
chmod +x "$TMP/railrepo/scripts/admin-merge.sh"
seed_record "$SEED_HOME" 1764 cccc3333cccc3333cccc3333cccc3333cccc3333
( HOME="$SEED_HOME"; MERGE_AUTHORITY=rail; REPO="$TMP/railrepo"; PR=1764; OR=daniel-ospina/agent-infra; \
  L="$TMP/railO/merge.log"; O="$TMP/railO"; HEAD=cccc3333cccc3333cccc3333cccc3333cccc3333; \
  . "$TMP/railbranch.sh" ) >/dev/null 2>&1; src2=$?
[ "$src2" = "0" ] && [ -f "$TMP/railO/state/merged-1764.done" ] \
  && { echo "  ✅ the rail IS invoked with RAIL_TRIES unset (the merge is recorded — rail mode is reachable)"; PASS=$((PASS+1)); } \
  || { echo "  ❌ the rail was never invoked (rc=$src2, merged-marker=$([ -f "$TMP/railO/state/merged-1764.done" ] && echo yes || echo no)) — rail mode is DEAD, exactly the #1764 deadlock)"; FAIL=$((FAIL+1)); }
_rail_cwd="$(sed -n 1p "$TMP/railO/rail-argv.txt" 2>/dev/null)"; _rail_args="$(sed -n 2p "$TMP/railO/rail-argv.txt" 2>/dev/null)"
case "$_rail_args" in
  "1764 --repo daniel-ospina/agent-infra -- --squash") [ "$_rail_cwd" = "$TMP/railrepo" ] \
    && { echo "  ✅ …and the rail is invoked with the documented contract, from the target repo ($_rail_args)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ the rail ran from cwd=$_rail_cwd, not the target repo"; FAIL=$((FAIL+1)); } ;;
  *) echo "  ❌ the rail was invoked as [$_rail_args] — expected '1764 --repo daniel-ospina/agent-infra -- --squash'"; FAIL=$((FAIL+1)) ;;
esac
# …and the success signal must be FALSIFIABLE (review round 6, P2): after a rail that REFUSES at the
# same head, the merge marker must be ABSENT. A mutant that swallows the rail's exit status
# (`} || true; then`) stayed green without this.
rm -f "$TMP/railO/state/merged-1764.done" "$TMP/railO/state/railcount-1764"
seed_record "$SEED_HOME" 1764 dddd4444dddd4444dddd4444dddd4444dddd4444
printf '#!/bin/bash\nexit 1\n' > "$TMP/railrepo/scripts/admin-merge.sh"; chmod +x "$TMP/railrepo/scripts/admin-merge.sh"
( HOME="$SEED_HOME"; MERGE_AUTHORITY=rail; REPO="$TMP/railrepo"; PR=1764; OR=daniel-ospina/agent-infra; \
  L="$TMP/railO/merge.log"; O="$TMP/railO"; HEAD=dddd4444dddd4444dddd4444dddd4444dddd4444; \
  . "$TMP/railbranch.sh" ) >/dev/null 2>&1
[ ! -f "$TMP/railO/state/merged-1764.done" ] \
  && { echo "  ✅ a REFUSING rail records no merge (the success signal is falsifiable, not write-only)"; PASS=$((PASS+1)); } \
  || { echo "  ❌ a refusing rail still recorded a MERGE — the success signal is unfalsifiable"; FAIL=$((FAIL+1)); }
# …and an EMPTY head REFUSES rather than running an un-keyed retry loop (review round 6, P2): with
# HEAD empty the count file is written as " N", `read` yields RC_N="", RC_N resets every pass, the cap
# is unreachable, no park is written, and the sweep re-runs the rail forever — the burn RAIL_TRIES
# exists to close.
printf '#!/bin/bash\nexit 1\n' > "$TMP/railrepo/scripts/admin-merge.sh"; chmod +x "$TMP/railrepo/scripts/admin-merge.sh"
# ⛔ TRUNCATE BEFORE THE DRIVE (review round 7, P2): the log is SHARED with the missing-rail drive
# above (same $L), which already wrote a `REFUSED` line into it — so the `_hits` half of the
# assertion below was satisfied by a STALE artifact and could never fail. Proven by mutation:
# deleting the empty-head `REFUSED` echo from merge-one.sh (leaving `exit 7`) still reported 88/0.
# `: >`, never `rm -f`: an ABSENT file is not what the assertion reads (drive_green does the same).
: > "$TMP/railO/merge.log.log"
( MERGE_AUTHORITY=rail; REPO="$TMP/railrepo"; PR=1764; OR=daniel-ospina/agent-infra; \
  L="$TMP/railO/merge.log"; O="$TMP/railO"; HEAD=''; \
  . "$TMP/railbranch.sh" ) >/dev/null 2>&1; ehrc=$?
_hits=0; for _i in 1 2 3 4; do
  ( MERGE_AUTHORITY=rail; REPO="$TMP/railrepo"; PR=1764; OR=daniel-ospina/agent-infra; \
    L="$TMP/railO/merge.log"; O="$TMP/railO"; HEAD=''; . "$TMP/railbranch.sh" ) >/dev/null 2>&1
  # The message is specific to the EMPTY-head refusal, not just any `REFUSED` — a stale or
  # different refusal cannot satisfy it.
  grep -qs 'REFUSED: the PR head could not be read' "$TMP/railO/merge.log.log" && _hits=1
done
[ "$ehrc" = "7" ] && [ "$_hits" = "1" ] \
  && { echo "  ✅ an EMPTY head REFUSES (exit 7) instead of running an un-keyed, never-parking retry loop"; PASS=$((PASS+1)); } \
  || { echo "  ❌ an empty head exited $ehrc (want 7, log-hit=$_hits) — the cap is unreachable without a head, so the rail is re-run every cycle"; FAIL=$((FAIL+1)); }

# (g3-1825) RAIL MODE WITHOUT EVIDENCE MUST NOT MERGE — the #1825 companion, BEHAVIOURAL.
# `pipeline-compliance` check (c) — this repo's ONLY required check — accepts nothing but a
# head-bound review record, so a rail-mode merge of a head with no record leaves the required
# check unsatisfiable forever: "the binding must land together with re-enabling evidence minting
# in rail mode, or pipeline-compliance becomes unsatisfiable on this repo" (issue #1825, owner
# comment). The drive presents a rail that SUCCEEDS and a store with NO record at this head: the
# worker must NOT invoke the rail. It falls through to the review path, where the missing recorder
# parks the head (exit 3) instead of paying for a review whose record step cannot sign.
cat > "$TMP/railrepo/scripts/admin-merge.sh" <<RAILSTUB
#!/bin/bash
printf '%s\n' "\$PWD" "\$*" > "$TMP/railO/rail-argv.txt"
exit 0
RAILSTUB
chmod +x "$TMP/railrepo/scripts/admin-merge.sh"
rm -f "$TMP/railO/rail-argv.txt" "$TMP/railO/state/merged-1764.done" "$TMP/railO/state/railcount-1764" \
      "$TMP/railO/state/parked-1764" "$TMP/railO/state/parkreason-1764"
NOEV_HOME="$TMP/noevhome"; mkdir -p "$NOEV_HOME"
( HOME="$NOEV_HOME"; MERGE_AUTHORITY=rail; REPO="$TMP/railrepo"; PR=1764; OR=daniel-ospina/agent-infra; \
  L="$TMP/railO/merge.log"; O="$TMP/railO"; HEAD=1111eeee1111eeee1111eeee1111eeee1111eeee; \
  . "$TMP/railbranch.sh" ) >/dev/null 2>&1; noevrc=$?
if [ "$noevrc" = "3" ] && [ ! -f "$TMP/railO/rail-argv.txt" ] && [ ! -f "$TMP/railO/state/merged-1764.done" ]; then
  echo "  ✅ #1825: rail mode with NO head-bound record does NOT run the rail — it falls through to mint the evidence (parks at the missing recorder, exit 3)"
  PASS=$((PASS+1))
else
  echo "  ❌ #1825: rail mode ran the rail (or merged) with NO head-bound record — rc=$noevrc rail-invoked=$([ -f "$TMP/railO/rail-argv.txt" ] && echo yes || echo no) merged=$([ -f "$TMP/railO/state/merged-1764.done" ] && echo yes || echo no). check (c) would be unsatisfiable on this repo and the merge would land unreviewed."
  FAIL=$((FAIL+1))
fi
# ...and the CONTROL for it: the SAME drive with a record at the head DOES invoke the rail. Without
# this pair a `record_at_head` that always returned 1 would satisfy the assertion above while
# breaking rail mode entirely (no agent-infra PR could ever drain — the #1764 deadlock).
rm -f "$TMP/railO/rail-argv.txt" "$TMP/railO/state/merged-1764.done" "$TMP/railO/state/railcount-1764"
seed_record "$SEED_HOME" 1764 bbbb2222bbbb2222bbbb2222bbbb2222bbbb2222
( HOME="$SEED_HOME"; MERGE_AUTHORITY=rail; REPO="$TMP/railrepo"; PR=1764; OR=daniel-ospina/agent-infra; \
  L="$TMP/railO/merge.log"; O="$TMP/railO"; HEAD=bbbb2222bbbb2222bbbb2222bbbb2222bbbb2222; \
  . "$TMP/railbranch.sh" ) >/dev/null 2>&1; evrc=$?
[ "$evrc" = "0" ] && [ -f "$TMP/railO/rail-argv.txt" ] && [ -f "$TMP/railO/state/merged-1764.done" ] \
  && { echo "  ✅ #1825 control: with a head-bound record present, rail mode DOES run the rail (the fast path is intact)"; PASS=$((PASS+1)); } \
  || { echo "  ❌ #1825 control: rail mode did not run the rail WITH a record at the head (rc=$evrc) — the evidence test is inert and no rail PR could drain"; FAIL=$((FAIL+1)); }

# (g3) the count is HEAD-KEYED, so a count file from a DIFFERENT head must NOT block the new head
# (review round 7, P2): without the reset the worker sees the old head's count at the cap and PARKS
# the new head without ever running the rail — the stale-park deadlock of round 1, one layer down.
cat > "$TMP/railrepo/scripts/admin-merge.sh" <<RAILSTUB
#!/bin/bash
printf '%s\n' "\$PWD" "\$*" > "$TMP/railO/rail-argv.txt"
exit 0
RAILSTUB
chmod +x "$TMP/railrepo/scripts/admin-merge.sh"
rm -f "$TMP/railO/state/merged-1764.done" "$TMP/railO/rail-argv.txt"
seed_record "$SEED_HOME" 1764 eeee5555eeee5555eeee5555eeee5555eeee5555
printf '%s %s\n' aaaa1111aaaa1111aaaa1111aaaa1111aaaa1111 3 > "$TMP/railO/state/railcount-1764"    # an OLDER head, already AT the cap
printf '%s\n' aaaa1111aaaa1111aaaa1111aaaa1111aaaa1111 > "$TMP/railO/state/parked-1764"
( HOME="$SEED_HOME"; MERGE_AUTHORITY=rail; REPO="$TMP/railrepo"; PR=1764; OR=daniel-ospina/agent-infra; \
  L="$TMP/railO/merge.log"; O="$TMP/railO"; HEAD=eeee5555eeee5555eeee5555eeee5555eeee5555; \
  . "$TMP/railbranch.sh" ) >/dev/null 2>&1; nhrc=$?
[ "$nhrc" = "0" ] && [ -f "$TMP/railO/state/merged-1764.done" ] \
  && { echo "  ✅ a NEW head RE-ARMS the head-keyed budget (a stale count cannot park a head the rail never saw)"; PASS=$((PASS+1)); } \
  || { echo "  ❌ a new head hit the OLD head's cap (rc=$nhrc, merged=$([ -f "$TMP/railO/state/merged-1764.done" ] && echo yes || echo no), parked=[$(cat "$TMP/railO/state/parked-1764" 2>/dev/null)]) — the rail never ran"; FAIL=$((FAIL+1)); }

# (g4) the COERCIONS are load-bearing (review round 7, P2). A typo'd RAIL_TRIES must not disable the
# cap: `[ 3 -ge 99999999999999999999 ]` errors FALSE on bash 3.2 (the shipped /bin/bash), so
# without the coercion the park never lands and the rail is re-run every cycle — the API burn the
# cap exists to close.
seed_record "$SEED_HOME" 1764 aaaa1111aaaa1111aaaa1111aaaa1111aaaa1111
printf '%s %s\n' aaaa1111aaaa1111aaaa1111aaaa1111aaaa1111 3 > "$TMP/railO/state/railcount-1764"
printf '%s\n' zzzz9999 > "$TMP/railO/state/parked-1764"
( HOME="$SEED_HOME"; MERGE_AUTHORITY=rail; REPO="$TMP/railrepo"; PR=1764; OR=daniel-ospina/agent-infra; RAIL_TRIES=99999999999999999999; \
  L="$TMP/railO/merge.log"; O="$TMP/railO"; HEAD=aaaa1111aaaa1111aaaa1111aaaa1111aaaa1111; \
  . "$TMP/railbranch.sh" ) >/dev/null 2>&1
[ "$(cat "$TMP/railO/state/parked-1764" 2>/dev/null)" = "aaaa1111aaaa1111aaaa1111aaaa1111aaaa1111" ] \
  && { echo "  ✅ a 20-digit RAIL_TRIES is coerced back into range (the cap still trips — bash 3.2 errors that compare FALSE)"; PASS=$((PASS+1)); } \
  || { echo "  ❌ a 20-digit RAIL_TRIES disabled the cap: parked=[$(cat "$TMP/railO/state/parked-1764" 2>/dev/null)] (want aaaa1111aaaa1111aaaa1111aaaa1111aaaa1111) — the rail is re-run every cycle"; FAIL=$((FAIL+1)); }
# …and a CORRUPT count is re-sanitised rather than propagated into the arithmetic.
printf '%s %s\n' aaaa1111aaaa1111aaaa1111aaaa1111aaaa1111 99999999999999999999 > "$TMP/railO/state/railcount-1764"
rm -f "$TMP/railO/state/parked-1764"
( HOME="$SEED_HOME"; MERGE_AUTHORITY=rail; REPO="$TMP/railrepo"; PR=1764; OR=daniel-ospina/agent-infra; \
  L="$TMP/railO/merge.log"; O="$TMP/railO"; HEAD=aaaa1111aaaa1111aaaa1111aaaa1111aaaa1111; \
  . "$TMP/railbranch.sh" ) >/dev/null 2>&1
_cnt2="$(awk '{print $2}' "$TMP/railO/state/railcount-1764" 2>/dev/null)"
case "${_cnt2:-}" in ''|*[!0-9]*|??????????*) echo "  ❌ a corrupt count was propagated into the arithmetic (railcount now [$_cnt2])"; FAIL=$((FAIL+1)) ;;
  *) echo "  ✅ a corrupt count is reset to a sane value (railcount now [$_cnt2]) — it cannot overflow the cap into wrapping"; PASS=$((PASS+1)) ;; esac

PATH="$_rail_path"
[ -f "$GH_SPY" ] && [ ! -s "$GH_SPY" ] \
  && { echo "  ✅ the rail drives issued only their read-only PR state and body requests"; PASS=$((PASS+1)); } \
  || { echo "  ❌ unexpected gh call on rail path: [$(tr '\n' ';' < "$GH_SPY")]"; FAIL=$((FAIL+1)); }
unset GH_SPY

# (h) the controller's GREEN arm dispatches the rail — BEHAVIOURAL (review P2, round 1): the
# 'controller branches on the merge authority' pin greps a condition, which a NEUTERED guard
# (`= "rail" ] && false`) still satisfies while every PR falls through to a raw merge on a rail
# repo — the exact bypass this branch exists to prevent. So the arm is EXTRACTED and DRIVEN with
# mocked gh/the launcher: rail authority must spawn merge-<PR> in a durable terminal and issue NO raw merge; gate authority
# must do the reverse.
sed -n '/^      GREEN)$/,/^      PENDING:\*)$/p' "$ORCH" | sed '$d' | sed '$s/ ;;$//' | sed '1d' > "$TMP/greenarm.sh"
# The quoter the spawn line uses must be the SHIPPED one (extracted, not re-implemented) — the
# spawn line calls `shq`, so the drive below must resolve it exactly as the shipped loop does.
# shq is a ONE-LINER, so extract by whole-line grep: a `/^shq() {/,/^}/` sed RANGE never matches its
# own end pattern on that line and swallows the next 57 lines of orch-loop.sh instead (measured).
grep -E '^shq\(\) \{' "$ORCH" > "$TMP/shq.sh"
# shellcheck disable=SC1090
[ -s "$TMP/shq.sh" ] && . "$TMP/shq.sh"
# shellcheck disable=SC1090
. <(ex closure_merge_scope; ex closure_disable_auto)
if [ -s "$TMP/greenarm.sh" ] && grep -q 'MERGE_AUTHORITY.*rail' "$TMP/greenarm.sh" && bash -n "$TMP/greenarm.sh" 2>/dev/null; then
  drive_green() { # drive_green <authority> <req> [<gate-name>] [<surf-verdict>] -> writes $TMP/g.spy / g.tspy / LOG
    # `: >`, never `rm -f` (review P2, round 2): an ABSENT file made `! grep -q new-session`
    # pass vacuously in the gate drive — the tmux mock never ran, so there was no file to read.
    : > "$TMP/g.spy"; : > "$TMP/g.tspy"; : > "$TMP/g.log"
    ( PR=1765; OR=daniel-ospina/agent-infra; REPO="$TMP/grepo"; BR=fix/x; HEAD_N=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
      MR=3; MERGE_AUTHORITY="$1"; REQ="$2"; REVIEW_GATE="${3:-ai-review-gate}"
      if [ $# -ge 4 ]; then SURF_VERDICT="$4"; else SURF_VERDICT="PASS"; fi
      PR_BODY_FIXTURE="${5:-}"; PR_BODY_CHANGED="${6:-}"
      AGENT_INFRA_PATH="$(dirname "$(dirname "$HERE")")"
      SPAWN_CWD="$REPO"   # the loop sets it at startup; the driver supplies what the loop supplies
      LOG="$TMP/g.log"; O="$TMP/gO"; mkdir -p "$O/state"
      sess() { return 1; }; claim_live() { return 1; }; can_spawn() { return 0; }
      gh() {
        echo "GH $*" >> "$TMP/g.spy"
        case "$*" in
          *'--json body '*)
            if [ -n "$PR_BODY_CHANGED" ] && [ "$(rg -c -- '--json body ' "$TMP/g.spy")" -gt 1 ]; then
              printf '%s\n' "$PR_BODY_CHANGED"
            else
              printf '%s\n' "$PR_BODY_FIXTURE"
            fi ;;
          *'--json autoMergeRequest '*) printf 'off\n' ;;
        esac
        return 0
      }
      # ⛔ THE SHIPPED ARMS CALL `gh_bounded`, NOT `gh` (agent-infra#2028). A TRANSPARENT PASS-THROUGH on
      # purpose: the bound itself is graded by `gh-bound.test.sh` against the real block, and repeating it
      # here would make this suite depend on `scripts/lib/bounded.sh` on the runner. The name is pinned —
      # measured at 40e736e4 on CI, without it `$TMP/g.spy` stayed EMPTY and GREEN+gate read
      # "spy=[] — gate authority must merge directly", a rig failing for a reason it does not test.
      gh_bounded() { gh "$@"; }
      # ⛔ THE SPAWN IS A DURABLE TERMINAL WHERE THE DAEMON ANSWERS (worker-terminal.sh); on a box
      # without one it is tmux with an explicit HOME+keys.env contract — the `~21 log lines` death was
      # the missing environment, not tmux (agent-infra#2210, reopened). The spy records the SPAWN ARGV,
      # so every assertion below still reads "what actually ran" — and the carried REQ/REVIEW_GATE land
      # in it unchanged, because they are part of the command the worker is started with.
      WT_DIR="$O/state"; WT_TABLE_TTL=0
      . "$HERE/worker-terminal.sh"
      cmux() {
        case "${1:-}" in
          tree) printf '{"workspaces":[],"screens":[],"tabs":[],"terminals":[]}\n'; return 0 ;;
          surface) return 1 ;;   # the guest CLI has no `surface` scope — the layout grammar is used
          layout) { printf 'CMUX %s ' "$*"; tr -d '\n' <&0; echo; } >> "$TMP/g.tspy"   # argv + STDIN (the doc)
                  printf '{"workspace_id": "ws_x", "panes": [{"surfaces": [{"terminal_id": "term_x"}]}]}\n'
                  return 0 ;;
        esac
        return 0
      }
      # shellcheck disable=SC1090
      . "$TMP/shq.sh"
      # shellcheck disable=SC1090
      . "$TMP/greenarm.sh" ) >/dev/null 2>&1
  }
  # ⛔ THE CARRIED CONTRACT LIVES IN THE RUN SCRIPT NOW. The surface is only asked to execute ONE
  # file (`bash .../run-<worker>.sh`), so REQ/REVIEW_GATE are inside that file — which is a BETTER
  # artifact to assert on than the launcher's argv: it is byte-for-byte what the worker executes.
  GRUN="$TMP/gO/state/run-merge-1765.sh"
  drive_green rail 'pipeline-compliance'
  if grep -q 'wt-merge-1765' "$TMP/g.tspy" && ! grep -q -- '--squash' "$TMP/g.spy"; then
    echo "  ✅ GREEN+rail: a merge worker is spawned and NO raw merge is issued"; PASS=$((PASS+1))
  else
    echo "  ❌ GREEN+rail: tspy=[$(tr '\n' ';' < "$TMP/g.tspy")] spy=[$(tr '\n' ';' < "$TMP/g.spy")] — a rail repo must never reach a raw merge"; FAIL=$((FAIL+1))
  fi
  grep -q 'GREEN -> rail worker' "$TMP/g.log" \
    && { echo "  ✅ GREEN+rail: the worker carries the resolved contract (REQ/REVIEW_GATE in the spawn line)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ GREEN+rail: no rail-worker log line — the arm did not take the rail path"; FAIL=$((FAIL+1)); }
  grep -qF -- "REQ=$(shq 'pipeline-compliance')" "$GRUN" 2>/dev/null \
    && { echo "  ✅ GREEN+rail: the run script carries REQ=$(grep -o "REQ=[^ ]*" "$GRUN" | head -1) (one resolution, one authority)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ GREEN+rail: the run script carries no resolved REQ — the worker re-resolves and can disagree"; FAIL=$((FAIL+1)); }
  # The quoting is load-bearing and must be pinned with a MULTI-NAME set (review P2, round 2):
  # with a single token the quoting is a no-op, so the assertion above passes without it — but
  # `sh -c 'REQ=pricing-artifact docs … bash worker'` is `docs: command not found` (rc 127, the
  # worker never runs, no merge ever happens) on the real 7-name tortoise set. Drive it and
  # require the EXACT POSIX-quoted token in the spawn line.
  _REQ7='pricing-artifact docs test-isolation license-surface legal-e2e python-ci-gate ai-review-gate'
  drive_green rail "$_REQ7"
  _EXP7="REQ=$(shq "$_REQ7")"
  if grep -qF -- "$_EXP7" "$GRUN" 2>/dev/null; then
    echo "  ✅ GREEN+rail: a MULTI-name REQ arrives whole (the POSIX-quoted 7-name set is in the spawn line)"; PASS=$((PASS+1))
  else
    echo "  ❌ GREEN+rail: the 7-name set did not survive into the run script (expected [$_EXP7]; run=[$(cat "$GRUN" 2>/dev/null | tr '\n' ';')]) — an unquoted multi-name REQ kills the worker at sh -c"; FAIL=$((FAIL+1))
  fi
  drive_green rail "$_REQ7" my-gate
  _EXPG="REVIEW_GATE=$(shq 'my-gate')"
  if grep -qF -- "$_EXPG" "$GRUN" 2>/dev/null; then
    echo "  ✅ GREEN+rail: a NON-DEFAULT REVIEW_GATE is carried to the worker too (one resolution, one authority)"; PASS=$((PASS+1))
  else
    echo "  ❌ GREEN+rail: the run script dropped REVIEW_GATE=[$_EXPG] (run=[$(cat "$GRUN" 2>/dev/null | tr '\n' ';')]) — the worker re-resolves with the DEFAULT gate name and can disagree with the controller about the authority"; FAIL=$((FAIL+1))
  fi
  drive_green gate 'pipeline-compliance'
  if grep -q -- '--squash' "$TMP/g.spy" && ! grep -q 'wt-merge-1765' "$TMP/g.tspy"; then
    echo "  ✅ GREEN+gate: the squash merge path is UNCHANGED (no worker detour)"; PASS=$((PASS+1))
  else
    echo "  ❌ GREEN+gate: tspy=[$(tr '\n' ';' < "$TMP/g.tspy")] spy=[$(tr '\n' ';' < "$TMP/g.spy")] — gate authority must merge directly as before"; FAIL=$((FAIL+1))
  fi
  drive_green gate 'pipeline-compliance' ai-review-gate PASS 'Closes #123'
  if grep -q 'wt-merge-1765' "$TMP/g.tspy" && ! grep -q -- '--squash' "$TMP/g.spy"; then
    echo "  ✅ GREEN+gate closing PR goes through the landing worker"; PASS=$((PASS+1))
  else
    echo "  ❌ GREEN+gate closing PR bypassed the landing worker"; FAIL=$((FAIL+1))
  fi
  drive_green gate 'pipeline-compliance' ai-review-gate PASS 'Refs #123' 'Closes #123'
  if grep -q -- '--squash' "$TMP/g.spy" || [ "$(rg -c -- '--json body ' "$TMP/g.spy")" != 2 ]; then
    echo "  ❌ GREEN+gate merged after closure scope changed"; FAIL=$((FAIL+1))
  else
    echo "  ✅ GREEN+gate stops when closure scope changes before merge"; PASS=$((PASS+1))
  fi
  drive_green gate 'pipeline-compliance' '' ''
  if ! grep -q -- '--squash' "$TMP/g.spy" && grep -q 'GREEN merge blocked by surface-policy' "$TMP/g.log"; then
    echo "  ✅ GREEN+gate (SURF_VERDICT empty): merge is blocked fail-closed"; PASS=$((PASS+1))
  else
    echo "  ❌ GREEN+gate (SURF_VERDICT empty): spy=[$(tr '\n' ';' < "$TMP/g.spy")] log=[$(tr '\n' ';' < "$TMP/g.log")] — empty SURF_VERDICT must block merge"; FAIL=$((FAIL+1))
  fi
  drive_green gate 'pipeline-compliance' '' 'HOLD_MISSING_CHECK'
  if ! grep -q -- '--squash' "$TMP/g.spy" && grep -q 'GREEN merge blocked by surface-policy' "$TMP/g.log"; then
    echo "  ✅ GREEN+gate (HOLD_MISSING_CHECK): merge is blocked fail-closed"; PASS=$((PASS+1))
  else
    echo "  ❌ GREEN+gate (HOLD_MISSING_CHECK): spy=[$(tr '\n' ';' < "$TMP/g.spy")] log=[$(tr '\n' ';' < "$TMP/g.log")] — HOLD_MISSING_CHECK must block merge"; FAIL=$((FAIL+1))
  fi
  # ⛔ round-10 review, P2 (and round-11 P2): the arm's final `else` issued a RAW merge for ANY
  # authority that was not `rail` — INCLUDING `unknown`. Drive the shipped arm with an UNKNOWN
  # authority; it must merge nothing. ⚠️ This lives INSIDE this `if` on purpose: outside it,
  # `drive_green` and `$_REQ7` are undefined, so an extraction failure aborted the WHOLE suite
  # under `set -u` (measured: rc 1, no RESULT line, ~40 later assertions never ran) instead of
  # failing this one check.
  drive_green unknown "$_REQ7"
  if ! grep -q -- '--squash' "$TMP/g.spy"; then
    echo "  ✅ GREEN+unknown: NO raw merge is issued (an authority that names neither gate nor rail merges nothing)"; PASS=$((PASS+1))
  else
    echo "  ❌ GREEN+unknown: a RAW merge was issued for an unknown authority — spy=[$(tr '\n' ';' < "$TMP/g.spy")]"; FAIL=$((FAIL+1))
  fi
  grep -q 'merge authority is' "$TMP/g.log" \
    && { echo "  ✅ GREEN+unknown: the refusal is LOGGED, naming the authority (a silent no-op is indistinguishable from a hang)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ GREEN+unknown: no refusal log line — the arm refuses silently"; FAIL=$((FAIL+1)); }
else
  echo "  ❌ could not extract a SYNTACTICALLY VALID GREEN arm from orch-loop.sh (extraction or the arm itself is broken)"; FAIL=$((FAIL+1))
fi
# every merge spawn line must POSIX-quote the carried REQ — BOTH of them (review round 3: a single
# grep over a file with two identical lines let ONE de-quoted spawn stay green; an unquoted
# 7-name REQ kills the worker at sh -c rc 127). Count, don't just find.
_QPAT='REQ=$(shq "$REQ")'
_NQ="$(grep -cF -- "$_QPAT" "$ORCH")"
[ "${_NQ:-0}" = "2" ] \
  && { echo "  ✅ every merge spawn line (${_NQ} of 2) POSIX-quotes the carried REQ"; PASS=$((PASS+1)); } \
  || { echo "  ❌ expected 2 POSIX-quoted spawn lines, found ${_NQ:-0} — one spawn's worker dies at sh -c on a multi-name REQ"; FAIL=$((FAIL+1)); }
# …and the GATE NAME must travel with it (review round 7, P2): §h's old guard counted only REQ, so
# dropping REVIEW_GATE from the spawn line stayed green — and a worker that re-resolves under the
# DEFAULT gate name can land on a different authority than the controller classified under.
_GPAT='REVIEW_GATE=$(shq "$REVIEW_GATE")'
_NG="$(grep -cF -- "$_GPAT" "$ORCH")"
[ "${_NG:-0}" = "2" ] \
  && { echo "  ✅ every merge spawn line (${_NG} of 2) POSIX-quotes the carried REVIEW_GATE"; PASS=$((PASS+1)); } \
  || { echo "  ❌ expected 2 POSIX-quoted REVIEW_GATE carriers, found ${_NG:-0} — a worker can re-resolve under the default gate name and disagree about the authority"; FAIL=$((FAIL+1)); }
if [ -s "$TMP/shq.sh" ]; then
  # shellcheck disable=SC1090
  . "$TMP/shq.sh"
  command -v shq >/dev/null 2>&1 \
    && { echo "  ✅ shq() extracted from the shipped orch-loop.sh and is callable"; PASS=$((PASS+1)); } \
    || { echo "  ❌ the extracted $TMP/shq.sh does not define shq() — extraction is broken"; FAIL=$((FAIL+1)); }
  # a quote AND a control byte, plus shell metacharacters and ${IFS} — the exact shape that makes
  # `printf %q` emit `$'…'` and lets dash re-parse the remainder as commands.
  _PAY="a'$(printf '\033');touch\${IFS}$TMP/PWNED;#"
  rm -f "$TMP/PWNED" "$TMP/shq-got"
  # The property being pinned is POSIX-sh SAFETY, so exercise a REAL POSIX sh where one exists.
  # On macOS /bin/sh is bash, which ACCEPTS `$'…'` and therefore hides the very defect class this
  # drive exists to catch (round-9 review, P3: a `printf %q` quoter passes this suite on macOS and
  # executes the payload under dash). Prefer dash; naming the shell keeps a macOS green from
  # reading as dash-safety.
  _DSH="$(command -v dash 2>/dev/null || printf '/bin/sh')"
  case "${_DSH##*/}" in
    dash) _DKIND=dash ;;
    *)    _DKIND="$("$_DSH" -c '[ -n "${BASH_VERSION:-}" ] && printf bash || printf posix-sh' 2>/dev/null)" ;;
  esac
  "$_DSH" -c "REQ=$(shq "$_PAY"); printf '%s' \"\$REQ\" > '$TMP/shq-got'" 2>/dev/null
  if [ -f "$TMP/PWNED" ]; then
    echo "  ❌ a control byte in a required-check name EXECUTED through the spawn shape — the carried contract is injectable under /bin/sh"; FAIL=$((FAIL+1))
  elif [ "$(cat "$TMP/shq-got" 2>/dev/null)" = "$_PAY" ]; then
    if [ "${_DKIND:-}" = "bash" ]; then
      # ⛔ A SKIP IS NOT A PASS (round-10 review, P3). bash ACCEPTS `$'…'`, so it cannot discriminate
      # a dash-unsafe quoter — and counting this green is exactly what let a `printf %q` quoter pass
      # this suite on macOS. The always-on guarantee is the `printf %q`-absence pin below.
      echo "  ⊘ POSIX-sh injection drive SKIPPED — this box's sh is bash, which accepts \$'…' and so cannot discriminate a dash-unsafe quoter; CI's ubuntu sh is dash. (The `printf %q`-absence pin below still applies.)"
    else
      echo "  ✅ a quote + control-byte name survives a POSIX sh -c WHOLE and executes nothing (shell=${_DKIND:-?} at ${_DSH})"; PASS=$((PASS+1))
    fi
  else
    echo "  ❌ the payload was mangled by the shipped shq (got [$(cat "$TMP/shq-got" 2>/dev/null | od -c | head -2 | tr '\n' ' ')])"; FAIL=$((FAIL+1))
  fi
else
  echo "  ❌ shq() could not be extracted from orch-loop.sh — the injection drive did NOT run (a skipped check is not a pass)"; FAIL=$((FAIL+1))
fi
# ⛔ ANY spelling of `printf %q` on a non-comment line, with LINE CONTINUATIONS JOINED FIRST.
# The round-10 form (`printf.*%q`, line-local) missed a continuation — `printf \` + newline +
# `'%q'` scored 0 (round-11 review, P3). Full-line comments are stripped because this file
# DOCUMENTS the rule in prose.
# ⚠️ CORRECTED (round-11 review, P3): the earlier note claimed the round-9 pattern
# `printf[[:space:]]+.?%q` also missed `printf "%q"`. It did NOT — the `.` matched the double
# quote. It missed only `-- '%q'` and `'REQ=%q'`. The claim was overstated and is restated here.
_QPCT="$(grep -vE '^[[:space:]]*#' "$ORCH" | awk '{ if (sub(/\\$/, "")) printf "%s", $0; else print }' | grep -cE 'printf.*%q')"
[ "${_QPCT:-0}" = "0" ] \
  && { echo "  ✅ no \`printf %q\` site remains in orch-loop.sh (any spelling; its \`\$'…'\` output is not POSIX quoting)"; PASS=$((PASS+1)); } \
  || { echo "  ❌ ${_QPCT} \`printf %q\` site(s) remain in orch-loop.sh — dash re-parses that value as commands"; FAIL=$((FAIL+1)); }

# (i) AUTHORITY_UNKNOWN is REAL (review P2, round 2 — it had zero coverage and could be deleted
# without a red). Two halves: the guard's EXPRESSION does continue when set, and it sits BEFORE
# the classifier (a guard moved after the arms guards nothing).
# ⛔ round-11 review, P3: the AUTHORITY_UNKNOWN derivation is driven BEHAVIOURALLY at (p) below,
# which extracts and runs the shipped fragment. A text pin here was redundant and could be satisfied
# by a comment, so it was removed rather than kept as a weaker twin of the drive.
# ⛔ #2126: the guard now RECORDS the refusal before continuing (a PR counted into UPN that the sweep
# refused on an unreadable contract appeared in no line at all), so the pin follows the shipped shape.
# The CONDITION is unchanged, and it is still asserted to sit BEFORE the classifier below.
_au_expr='[ "${AUTHORITY_UNKNOWN:-0}" = "1" ] && { disp "$PR" "${HEAD_N:-}" - wait "merge authority UNREADABLE this cycle (fail-closed: nothing spawned)"; continue; }'
# THE NORMALISER IS GONE, AND THAT IS THE FIX (agent-infra#4339). This pin used to guard
# `_normalise_set`'s filesystem-codec decode — a function that existed ONLY to make a space-joined
# bash matcher and Python's `str.split()` agree about a string neither could represent. With the
# separator being a NEWLINE there is nothing to normalise: both readers split the same bytes the
# same way and compare whole lines. So the pin is now the ABSENCE of the twins plus the one shared
# rule — a revert of any half turns this red.
_RA_CODE="$(grep -vE '^[[:space:]]*#' "$RA")"
_rule_ok=1
grep -qF 'name_list() {' <<<"$_RA_CODE" || _rule_ok=0
grep -qF 'name_in_list() {' <<<"$_RA_CODE" || _rule_ok=0
grep -qF "LC_ALL=C awk 'length(\$0) && \$0 !~ /^[[:space:]]*\$/'" <<<"$_RA_CODE" || _rule_ok=0
grep -qF "case \$'\\n'\"\$_l\"\$'\\n' in" <<<"$_RA_CODE" || _rule_ok=0
# The twins: the python normaliser, the whitespace refusal, and the comma-screened override.
if grep -qE '_normalise_set|_unrepresentable|_override_usable|split\(\)' <<<"$_RA_CODE"; then _rule_ok=0; fi
[ "$_rule_ok" = 1 ] \
  && { echo "  ✅ the name rule is ONE shared definition (name_list + whole-line membership) and no normaliser/refusal twin survives"; PASS=$((PASS+1)); } \
  || { echo "  ❌ repo-authority.sh lost the shared name rule, or kept a normaliser/refusal twin — the two readers can disagree again (#4339) "; FAIL=$((FAIL+1)); }
_au_ln="$(grep -nF -- "$_au_expr" "$ORCH" | head -1 | cut -d: -f1)"
_cls_ln="$(grep -nE 'V="\$\((gh|gh_bounded) pr checks' "$ORCH" | head -1 | cut -d: -f1)"
if [ -n "$_au_ln" ] && [ -n "$_cls_ln" ] && [ "$_au_ln" -lt "$_cls_ln" ]; then
  echo "  ✅ AUTHORITY_UNKNOWN guard exists and precedes the classifier (line $_au_ln < $_cls_ln)"; PASS=$((PASS+1))
else
  echo "  ❌ AUTHORITY_UNKNOWN guard missing or misplaced (guard@${_au_ln:-none} classifier@${_cls_ln:-none}) — deleted, the sweep acts on an unknown contract"; FAIL=$((FAIL+1))
fi
_au_hits=0; AUTHORITY_UNKNOWN=1
# ⚠️ review round 3: the previous half evaluated a TEST-LOCAL copy of the expression, so a
# shipped guard wrapped in a dead branch stayed green. Drive the SHIPPED pre-classifier block
# (HEAD_N fetch → parked check → authority check) with mocked gh: when set, NO PR reaches the
# sentinel after it; when clear, both do.
# ⛔ #2126: the extracted range END is the guard LINE, not the literal `&& continue` — the guard now
# records the refusal inside the same `&& { … }`, so a literal-end sed would truncate the extraction
# and this drive would silently grade a half block (the "a test that cannot run" shape).
# ⛔ agent-infra#4120: THE START ANCHOR MOVED WITH THE ROW'S `gh pr view`, AND THE ANCHOR IS WHY.
# `HEAD_N` is no longer read on its own — the row reads `headRefOid,mergeable` in ONE call and parses
# both out of it — so the old anchor matched nothing and this drive went red with "could not extract
# the shipped AUTHORITY_UNKNOWN block". A drive whose anchor is a shipped line must track that line:
# the block still starts at the row's head read and still ends at the authority guard.
# The mock below answers a bare `deadbeef` (no space), which the shipped parser reads as the head with
# an empty MSTAT — the same shape an UNKNOWN/unreadable mergeable produces on a live box.
# ⛔ AND THE PATTERN IS ERE, WHICH IS THE PORTABILITY FIX, NOT A RESTYLE. It was a BRE at 779 with
# `\?` for the optional group, and `\?` IS NOT POSIX BRE: GNU sed honours it, BSD/macOS sed does not,
# so on a macOS host this extraction matched ZERO lines for BOTH spellings (measured 2026-11-17:
# 0 lines from origin/main's own anchor and from the new one) and the drive failed with a message
# blaming the shipped guard — a red dev-host gate over a green CI one, and the reason this lane could
# not verify its own anchor the first time. `-E` parses identically on BSD and GNU, so the anchor is
# now checkable on the host that runs the suite.
sed -nE '/^    _pr_row="\$\(gh(_bounded)? pr view/,/AUTHORITY_UNKNOWN:-0.*] && /p' "$ORCH" > "$TMP/aublock.sh"
if [ -s "$TMP/aublock.sh" ] && bash -n "$TMP/aublock.sh" 2>/dev/null; then
  mkdir -p "$TMP/auO/state"
  _au_run() { # _au_run <flag> [<claim-verdict rc>] [<_SP_PY override>] -> prints how many PRs passed the guard
    _c=0
    _clv_rc="${2:-0}"
    _sp_ovr_set=0
    if [ $# -ge 3 ]; then _sp_ovr_set=1; _sp_ovr="$3"; fi
    _ghsave="$(declare -f gh 2>/dev/null)"
    for PR in 1111 2222; do
      AUTHORITY_UNKNOWN="$1"; OR=daniel-ospina/agent-infra; O="$TMP/auO"; LOG="$TMP/auO/guard.log"
      if [ "$_sp_ovr_set" -eq 1 ]; then _SP_PY="$_sp_ovr"; else _SP_PY="$HERE/surface_policy.py"; fi
      mkdir -p "$O/state"; : > "$LOG"
      gh() { case "$1 $2" in "pr view") echo deadbeef ;; *) return 1 ;; esac; }
      # the shipped pre-classifier block reads HEAD_N through `gh_bounded` (agent-infra#2028)
      gh_bounded() { gh "$@"; }
      disp() { return 0; }   # the shipped block records the refusal first; the recorder is not under test
      # THE CLAIM GUARD IS INSIDE THIS EXTRACTED RANGE (agent-infra#2466) and decides BEFORE the
      # authority guard. Stubbed here so this drive grades the authority guard; the claim guard's own
      # answers are pinned by the two cases below and by the ownership cases earlier in this file.
      claim_selection_verdict() {
        CLAIM_SEL_VERDICT="claim-absent"; CLAIM_SEL_WHY="fixture"; CLAIM_SEL_OWNER=""; CLAIM_SEL_UNTIL=""
        case "$_clv_rc" in 1) CLAIM_SEL_VERDICT="claim-held"; CLAIM_SEL_OWNER="cell-2:9"; CLAIM_SEL_UNTIL="9999999999" ;;
                           2) CLAIM_SEL_VERDICT="claim-unreadable"; CLAIM_SEL_WHY="fixture: the registry could not answer" ;; esac
        return "$_clv_rc"
      }
      # shellcheck disable=SC1090
      . "$TMP/aublock.sh"
      _c=$((_c+1))   # reached only when no `continue` fired
    done
    [ -n "$_ghsave" ] && eval "$_ghsave" || unset -f gh 2>/dev/null
    echo "$_c"
  }
  [ "$(_au_run 1 0)" = "0" ] && { echo "  ✅ the SHIPPED guard continues every PR when set (dead-branch wrapping would break extraction or this)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ the shipped guard did not continue every PR when set"; FAIL=$((FAIL+1)); }
  [ "$(_au_run 0 0)" = "2" ] && { echo "  ✅ …and lets every PR through when clear"; PASS=$((PASS+1)); } \
    || { echo "  ❌ the shipped guard continued when clear"; FAIL=$((FAIL+1)); }
  # THE MULTI-CELL GUARD (agent-infra#2466): a foreign live claim SKIPS the PR before ANY arm (merge,
  # arm, reviewer, fixer, red-fixer) can act on it, and an UNREADABLE registry skips it too. Both are
  # driven through the SHIPPED block; leaving these to prose is how the guard could be deleted with
  # every other assertion here still green.
  [ "$(_au_run 0 1)" = "0" ] && { echo "  ✅ a claim-held PR is SKIPPED before any arm acts (the peer's declared window is respected)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ a claim-held PR was acted on — two cells can take the same PR"; FAIL=$((FAIL+1)); }
  [ "$(_au_run 0 2)" = "0" ] && { echo "  ✅ a claim-UNREADABLE registry SKIPS the PR too (an absent answer is not freedom)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ an unreadable registry let a PR through — the fail-open this change removes"; FAIL=$((FAIL+1)); }
  [ "$(_au_run 0 0 '')" = "0" ] && grep -q 'SURFACE-POLICY-MISSING' "$TMP/auO/guard.log" \
    && { echo "  ✅ a missing surface_policy.py SKIPS the PR fail-closed (#4811 P2)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ a missing surface_policy.py let a PR through (fail-open)"; FAIL=$((FAIL+1)); }
  printf 'def broken(:\n' > "$TMP/broken_sp.py"
  : > "$TMP/empty_sp.py"
  [ "$(_au_run 0 0 "$TMP/broken_sp.py")" = "0" ] && grep -q 'SURFACE-CONFIG-ERROR' "$TMP/auO/guard.log" \
    && { echo "  ✅ a corrupted (SyntaxError rc=1) surface_policy.py SKIPS the PR fail-closed (#4811 P2)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ a corrupted surface_policy.py let a PR through (fail-open)"; FAIL=$((FAIL+1)); }
  [ "$(_au_run 0 0 "$TMP/empty_sp.py")" = "0" ] && grep -q 'SURFACE-CONFIG-ERROR' "$TMP/auO/guard.log" \
    && { echo "  ✅ a 0-byte empty surface_policy.py SKIPS the PR fail-closed (#4811 P2)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ a 0-byte empty surface_policy.py let a PR through (fail-open)"; FAIL=$((FAIL+1)); }
else
  echo "  ❌ could not extract the shipped AUTHORITY_UNKNOWN block from orch-loop.sh"; FAIL=$((FAIL+1))
fi
AUTHORITY_UNKNOWN=0; _au_hits=0

# (j) the WORKER refuses an unknown contract — BEHAVIOURAL (review P1, round 2): the controller
# guard covers only the sweep; chain-merge.sh and fix-one.sh invoke merge-one.sh directly. Drive
# the shipped guard: fallback + no override must exit 5 BEFORE any reviewer; fallback + override
# must proceed (and then hit the missing-rail refusal, exit 6 — proving the override path).
sed -n '/^if \[ -z "${REQ:-}" \]/,/^fi$/p' "$MERGE" > "$TMP/worker-guard.sh"
if [ -s "$TMP/worker-guard.sh" ] && bash -n "$TMP/worker-guard.sh" 2>/dev/null; then
  ( REQ_SOURCE=fallback; REQ_OVERRIDE=''; REQ=''; MERGE_AUTHORITY='unknown'; PR=1766; OR=daniel-ospina/agent-infra; \
    L="$TMP/wg"; O="$TMP"; . "$TMP/worker-guard.sh" ) >/dev/null 2>&1; wgrc=$?
  [ "$wgrc" = "5" ] && { echo "  ✅ a worker whose protection read FAILED refuses (exit 5) before any reviewer"; PASS=$((PASS+1)); } \
    || { echo "  ❌ worker guard exited $wgrc, not 5 — an unknown contract can still merge via a non-sweep ingress"; FAIL=$((FAIL+1)); }
  ( REQ_SOURCE=fallback; REQ_OVERRIDE='pipeline-compliance'; REQ='pipeline-compliance'; MERGE_AUTHORITY='rail'; PR=1766; OR=daniel-ospina/agent-infra; \
    L="$TMP/wg2"; O="$TMP"; . "$TMP/worker-guard.sh" ) >/dev/null 2>&1; wg2rc=$?
  [ "$wg2rc" != "5" ] && { echo "  ✅ an explicit REQ override still proceeds (the refusal is about NOT KNOWING, not about overriding)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ the worker guard refused a valid operator override"; FAIL=$((FAIL+1)); }
  # ⚠️ review round 4: the sandbox above sets REQ='' AND MERGE_AUTHORITY=unknown, so the first two
  # disjuncts already fire and the THIRD — a non-empty FALLBACK_REQ read as `fallback` (gate
  # authority) with no override — was never exercised; deleting it stayed green in every suite.
  # That is the case that used to burn a full fresh-context reviewer first on an unreadable read.
  ( REQ_SOURCE=fallback; REQ_OVERRIDE=''; REQ="$FALLBACK_REQ"; MERGE_AUTHORITY="$(merge_authority "$FALLBACK_REQ")"; PR=1766; OR=daniel-ospina/tortoise; \
    L="$TMP/wg3"; O="$TMP"; . "$TMP/worker-guard.sh" ) >/dev/null 2>&1; wg3rc=$?
  [ "$wg3rc" = "5" ] && { echo "  ✅ a NON-EMPTY fallback contract ($FALLBACK_REQ, authority=gate) with no override still refuses (exit 5)" ; PASS=$((PASS+1)); } \
    || { echo "  ❌ the fallback disjunct is dead: a gate-authority fallback with no override exited $wg3rc, not 5"; FAIL=$((FAIL+1)); }
  # ⛔ round-11 review, P2: the guard was a DENY list, so an authority that was neither `rail` nor
  # `unknown` fell through to the review path and its raw merge. Drive an UNRECOGNISED authority
  # (non-empty REQ, protection read, valid override — so ONLY the authority can refuse it).
  for _ba in garbage "" "rail "; do
    ( REQ_SOURCE=protection; REQ_OVERRIDE='pipeline-compliance'; REQ='pipeline-compliance'; MERGE_AUTHORITY="$_ba"; PR=1766; OR=daniel-ospina/agent-infra; \
      L="$TMP/wg4"; O="$TMP"; . "$TMP/worker-guard.sh" ) >/dev/null 2>&1; wg4rc=$?
    [ "$wg4rc" = "5" ] && { echo "  ✅ a worker with an UNRECOGNISED authority ('$_ba') refuses (exit 5) instead of falling into the review path's raw merge"; PASS=$((PASS+1)); } \
      || { echo "  ❌ an unrecognised authority ('$_ba') exited $wg4rc, not 5 — it fell through to a raw merge"; FAIL=$((FAIL+1)); }
  done
  # ⚠️ review round 3: §j sourced the fragment standalone, so the guard's POSITION was unpinned
  # — moved after run_agent it would refuse only AFTER the reviewer ran and was paid for.
  _wg_ln="$(grep -n 'REFUSED: the merge contract is UNKNOWN' "$MERGE" | head -1 | cut -d: -f1)"
  # ⛔ MATCH THE INVOCATION, NOT JUST ITS FIRST TOKEN (#4442 regression, measured 2026-12-13).
  # This pin used to read `^run_agent "`, and #4442 prefixed the reviewer call with
  # `BRIEF_GATE_CALLER=merge-one` (merge-one.sh:2132) so the prefix became the line's first token.
  # The grep then matched NOTHING, `_ra_ln` was EMPTY, and the arm failed on every tree — main
  # included (`94e3d3463`: `614 passed, 1 failed`, this arm alone, `refusal@1003 run_agent@none`).
  # An ordering pin that can never pass is an INERT enforcer, not a strict one: it stopped
  # protecting the invariant it exists for and started reddening every PR's bash-suites shard 2.
  # Leading `VAR=value` assignments are part of the invocation's ENVIRONMENT, not a different call,
  # so they are allowed for here. Everything else is unchanged — the refusal must still sit BEFORE
  # the reviewer is spawned, and moving it below line 2132 still reddens this arm.
  _ra_ln="$(grep -nE '^([A-Za-z_][A-Za-z0-9_]*=[^ ]* +)*run_agent "' "$MERGE" | head -1 | cut -d: -f1)"
  [ -n "$_wg_ln" ] && [ -n "$_ra_ln" ] && [ "$_wg_ln" -lt "$_ra_ln" ] \
    && { echo "  ✅ the refusal sits BEFORE the reviewer (line $_wg_ln < run_agent @ $_ra_ln)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ the refusal moved after the reviewer (refusal@${_wg_ln:-none} run_agent@${_ra_ln:-none}) — it must fire before any reviewer is paid"; FAIL=$((FAIL+1)); }
else
  echo "  ❌ could not extract the worker authority-unknown guard from merge-one.sh"; FAIL=$((FAIL+1))
fi

# (k) the FAILED arm's gate test is WHOLE-NAME (review P2, round 2): `grep -qF` matched a
# substring, so REVIEW_GATE=compliance misrouted a red pipeline-compliance into the review arm
# while merge_authority correctly said rail. Extract the shipped derivation and drive both.
sed -n '/^        _gate_hit=0; _gifs=/,/^        .*IFS="\$_gifs"$/p' "$ORCH" > "$TMP/gatehit.sh"
if [ -s "$TMP/gatehit.sh" ] && bash -n "$TMP/gatehit.sh" 2>/dev/null; then
  REVIEW_GATE=compliance; V='FAILED:pipeline-compliance'; _gate_hit=1
  # shellcheck disable=SC1090
  . "$TMP/gatehit.sh"
  [ "${_gate_hit:-}" = "0" ] && { echo "  ✅ gate hit is whole-name: compliance does NOT match pipeline-compliance"; PASS=$((PASS+1)); } \
    || { echo "  ❌ gate hit matched a substring (compliance vs pipeline-compliance) — a substring REVIEW_GATE misroutes red CI checks into the review arm"; FAIL=$((FAIL+1)); }
  # ⛔ THE PAYLOAD IS NEWLINE-JOINED (#4339) — a comma would split a name that legitimately has one.
  REVIEW_GATE=ai-review-gate; V="$(printf 'FAILED:ai-review-gate\ndocs')"; _gate_hit=0
  # shellcheck disable=SC1090
  . "$TMP/gatehit.sh"
  [ "${_gate_hit:-}" = "1" ] && { echo "  ✅ …and the exact gate name DOES match"; PASS=$((PASS+1)); } \
    || { echo "  ❌ the exact gate name did not match"; FAIL=$((FAIL+1)); }
  # ⚠️ review round 4: the loop needs `set -f` too — an unquoted ${V#FAILED:} GLOB-EXPANDS against
  # the controller's cwd (the target repo), so a red check name containing a metacharacter is
  # rewritten by whatever files happen to be there. Drive it from a dir holding a file named
  # exactly like the gate: without `set -f` the glob expands to that filename and fakes a hit.
  _gdir="$TMP/globdir"; mkdir -p "$_gdir"; : > "$_gdir/ai-review-gate"
  _gh_hit="$( cd "$_gdir" && REVIEW_GATE=ai-review-gate; V='FAILED:*'; _gate_hit=0
    # shellcheck disable=SC1090
    . "$TMP/gatehit.sh"; printf '%s' "${_gate_hit:-}" )"
  [ "$_gh_hit" = "0" ] && { echo "  ✅ a metacharacter in a red name is a LITERAL token (no glob against the cwd)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ the FAILED-list split glob-expanded: a file named ai-review-gate in the cwd faked a gate hit (${_gh_hit})"; FAIL=$((FAIL+1)); }
else
  echo "  ❌ could not extract the gate-hit derivation from orch-loop.sh"; FAIL=$((FAIL+1))
fi

# (l) the PENDING arm never arms --auto on a rail repo — BEHAVIOURAL (review round 3: the guard
# had zero coverage; `if true` kept 59/0 green while --auto merged on the required checks alone,
# bypassing the rail — the exact bypass this branch exists to prevent).
sed -n '/^      PENDING:\*)$/,/^      FAILED:\*)$/p' "$ORCH" | sed '$d' | sed '$s/ ;;$//' | sed '1d' > "$TMP/pendingarm.sh"
if [ -s "$TMP/pendingarm.sh" ] && bash -n "$TMP/pendingarm.sh" 2>/dev/null; then
  _drive_pending() { # <authority> [<surf-verdict>] -> writes g.spy / g.log
    : > "$TMP/g.spy"; : > "$TMP/g.log"
    ( PR=1767; OR=daniel-ospina/agent-infra; MERGE_AUTHORITY="$1"; LOG="$TMP/g.log"; O="$TMP/gO"
      if [ $# -ge 2 ]; then SURF_VERDICT="$2"; else SURF_VERDICT="PASS"; fi
      gh() {
        echo "GH $*" >> "$TMP/g.spy"
        case "$*" in *'--json autoMergeRequest '*) printf 'off\n' ;; esac
        return 0
      }
      gh_bounded() { gh "$@"; }   # the shipped arms read/merge through the bound (agent-infra#2028)
      # shellcheck disable=SC1090
      . "$TMP/pendingarm.sh" ) >/dev/null 2>&1
  }
  _drive_pending rail
  if ! grep -q -- '--auto' "$TMP/g.spy" && grep -q 'NOT armed' "$TMP/g.log"; then
    echo "  ✅ PENDING+rail: --auto is NOT armed (the log says so)"; PASS=$((PASS+1))
  else
    echo "  ❌ PENDING+rail: spy=[$(tr '\n' ';' < "$TMP/g.spy")] log=[$(tr '\n' ';' < "$TMP/g.log")] — arming --auto on a rail repo bypasses the rail"; FAIL=$((FAIL+1))
  fi
  _drive_pending gate
  if ! grep -Eq -- ' --auto( |$)|enablePullRequestAutoMerge' "$TMP/g.spy" && grep -q 'landing-time closure check' "$TMP/g.log"; then
    echo "  ✅ PENDING+gate waits for the landing-time closure check"; PASS=$((PASS+1))
  else
    echo "  ❌ PENDING+gate can arm an unattended merge"; FAIL=$((FAIL+1))
  fi
else
  echo "  ❌ could not extract a valid PENDING arm from orch-loop.sh"; FAIL=$((FAIL+1))
fi

# (m) BOTH orch-loop park refreshes are driven (review round 3: they were only grep-pinned, so
# the stale-park re-spawn loop could silently return). Extract each 4-line block by its unique
# PARKED message and drive it with a STALE older-head park at the cap: the new head must land.
# agent-infra#1730 moved each of these park writes into orch-loop.sh's park_ctrl helper (marker and
# reason in ONE write, so a reason can never outlive the head it describes). The 4-line window is
# therefore no longer self-contained: it calls park_ctrl, which is defined ~500 lines higher up. The
# extractor must carry the SHIPPED helper, and refuse LOUDLY when it cannot — a helper that failed to
# extract would leave the park unrefreshed and look like the defect this check exists to catch.
_drive_park() { # <anchor-regex> <label>
  awk '/^park_ctrl\(\)/ { f=1 } f { print; if ($0 == "}") exit }' "$ORCH" > "$TMP/parkblk.sh"
  awk -v anc="$1" 'index($0, anc) > 0 { print prev; print; if ((getline c) > 0) print c; if ((getline d) > 0) print d; exit } { prev=$0 }' "$ORCH" >> "$TMP/parkblk.sh"
  if [ -s "$TMP/parkblk.sh" ] && grep -q '^park_ctrl()' "$TMP/parkblk.sh" && bash -n "$TMP/parkblk.sh" 2>/dev/null; then
    mkdir -p "$TMP/pkO/state"; printf '%s\n' aaaa1111 > "$TMP/pkO/state/parked-2317"
    ( PR=2317; HEAD_N=bbbb2222; NFC=3; NFC2=3; V='FAILED:docs'; LOG="$TMP/pkO/park.log"; O="$TMP/pkO"; MAX_FIX_TRIES=3
      # MAX_FIX_TRIES is not a free variable here: orch-loop.sh sets it at the top of the script
      # (`MAX_FIX_TRIES="${MAX_FIX_TRIES:-3}"`), and #1730's park reason quotes it. The block is
      # extracted in isolation, so the harness supplies the same default production has — without
      # it the reason is an unbound variable under `set -u` and the park write never runs.
      # shellcheck disable=SC1090
      . "$TMP/parkblk.sh" ) >/dev/null 2>&1
    _pk="$(cat "$TMP/pkO/state/parked-2317" 2>/dev/null)"
    [ "$_pk" = "bbbb2222" ] && { echo "  ✅ $2: the park is REFRESHED to the new head (a stale older-head park cannot block it)"; PASS=$((PASS+1)); } \
      || { echo "  ❌ $2: parked=[$_pk] (expected bbbb2222) — the stale-park re-spawn loop is back"; FAIL=$((FAIL+1)); }
  else
    echo "  ❌ $2: could not extract the park block (or orch-loop.sh's park_ctrl helper)"; FAIL=$((FAIL+1))
  fi
}
_drive_park 'PARKED (still CONFLICTING after' 'CONFLICTING-arm park refresh'
_drive_park 'PARKED (CI still red after' 'CI-red-arm park refresh'

# (n) A REQUIRED CONTEXT NAME IS OPAQUE — the round trip IS the deliverable (agent-infra#4339).
#
# This block used to assert the OPPOSITE: a spaced name (`ci / lint`) and a comma-bearing name
# were both REFUSED as an unrepresentable contract, which made every repo adopting a
# `<job> (<arg>)` context unmergeable — measured on daniel-ospina/tortoise, where `merge-one.sh`
# exited 5 before it could dispatch a reviewer, so no attestation could ever be minted. The owner
# reversed that ruling (mandate 2026-12-06): carry the set as a SET. So the assertions below are the
# proof it asks for — a synthetic set containing a space, a comma and parentheses round-trips
# BYTE-IDENTICALLY through the read, the authority comparison and the RED refusal message.
_synth_names() { printf '%s\n' 'name with spaces' 'name,with,commas' 'name:(parens)' 'secrets (gitleaks)'; }
_synthg="$TMP/synth-gh"
# The stub answers the API's real shape: `.contexts[]` prints one context per LINE.
{ printf '#!/bin/bash\ncase "$*" in *required_status_checks*)\n'
  printf "  printf '%%s\\\\n' 'name with spaces' 'name,with,commas' 'name:(parens)' 'secrets (gitleaks)'\n"
  printf '  exit 0 ;;\nesac\nexit 1\n'; } > "$_synthg"
chmod +x "$_synthg"
_synth_out="$(required_checks daniel-ospina/synth "$_synthg" 2>"$TMP/synth.err")"; _synth_rc=$?
eqv "a set of opaque names reads back BYTE-IDENTICALLY (space, comma, parens)" "$(_synth_names)" "$_synth_out"
[ "$_synth_rc" = "0" ] && { echo "  ✅ …and the read SUCCEEDS (rc=0): such a name is no longer a refused contract"; PASS=$((PASS+1)); } \
  || { echo "  ❌ the synthetic read was refused (rc=$_synth_rc err=[$(cat "$TMP/synth.err" 2>/dev/null)])"; FAIL=$((FAIL+1)); }
REQ_SOURCE=''; resolve_required_checks daniel-ospina/synth "$_synthg" 2>/dev/null
eqv "…so the resolver reports the repo's OWN declaration, not the fallback" "protection" "${REQ_SOURCE:-<EMPTY>}"
eqv "…and REQ carries every name unchanged" "$(_synth_names)" "${REQ:-}"
# The AUTHORITY comparison, on the same set: a gate name containing a space is a whole-line match.
eqv "the merge authority recognises 'secrets (gitleaks)' as the gate on this set" "gate" \
  "$( REVIEW_GATE='secrets (gitleaks)'; merge_authority "$(_synth_names)" )"
eqv "…and a name that is NOT in the set does not become the gate" "rail" \
  "$( REVIEW_GATE='secrets' ; merge_authority "$(_synth_names)" )"
# The REFUSAL MESSAGE: a red name reaches the operator with its whitespace intact. This is the half
# the issue says must stay legible — "an operator must be able to see the exact names that failed".
_synth_surf='[{"name":"name with spaces","state":"FAILURE"},{"name":"name,with,commas","state":"FAILURE"},{"name":"name:(parens)","state":"SUCCESS"}]'
cat "$HERE/check-class.py" > "$TMP/classify-synth.py" 2>/dev/null || : > "$TMP/classify-synth.py"
eqv "a red opaque name is reported with its exact bytes (and NOT split)" \
  "$(printf 'FAILED:name with spaces\nname,with,commas')" \
  "$(printf '%s' "$_synth_surf" | REQ="$(_synth_names)" REVIEW_GATE=ai-review-gate python3 "$TMP/classify-synth.py" 2>/dev/null)"
# (n3) …and an rc-0 read with NO contexts is a FAILED read, not "this repo requires nothing"
# (review round 4: the guard was unpinned — deleting it stayed green everywhere). This is
# defence in depth: the consumers refuse an empty REQ anyway, but the header's promise ("an
# unreadable protection endpoint NEVER becomes an EMPTY required set") must be pinned here.
_emg="$TMP/empty-gh"
printf '#!/bin/bash\nexit 0\n' > "$_emg"; chmod +x "$_emg"
_em_out="$(required_checks daniel-ospina/empty "$_emg" 2>/dev/null)"; _em_rc=$?
if [ "$_em_rc" != "0" ] && [ -z "$_em_out" ]; then
  echo "  ✅ an rc-0 read with no contexts is a FAILED read (never \"requires nothing\")"; PASS=$((PASS+1))
else
  echo "  ❌ an empty rc-0 read returned rc=$_em_rc out=[$_em_out] — it must be a failed read"; FAIL=$((FAIL+1))
fi
REQ='x'; REQ_SOURCE='x'; resolve_required_checks daniel-ospina/empty "$_emg" 2>/dev/null
[ "${REQ_SOURCE:-}" = "fallback" ] && { echo "  ✅ …so the resolver falls back (authority-unknown: nothing merges on an empty read)"; PASS=$((PASS+1)); } \
  || { echo "  ❌ an empty read resolved as source=${REQ_SOURCE:-?} REQ=[$REQ]"; FAIL=$((FAIL+1)); }

# (q) `merge_authority` honours the CONFIGURED review-gate name, not a hardcoded literal (review
# round 4: hardcoding `ai-review-gate` stayed green while diverging the classifier from the
# authority decision — a custom-gate repo would be routed to the rail while the classifier still
# enforced the gate).
[ "$(REVIEW_GATE=my-gate merge_authority "$(printf 'my-gate\nother')")" = "gate" ] \
  && { echo "  ✅ a custom REVIEW_GATE name still reads gate (the gate name is repo-dependent)"; PASS=$((PASS+1)); } \
  || { echo "  ❌ merge_authority ignored a non-default REVIEW_GATE: got [$(REVIEW_GATE=my-gate merge_authority 'my-gate other')]"; FAIL=$((FAIL+1)); }
[ "$(REVIEW_GATE=my-gate merge_authority 'other only')" = "rail" ] \
  && { echo "  ✅ …and a set without the configured gate reads rail"; PASS=$((PASS+1)); } \
  || { echo "  ❌ a set without the configured gate did not read rail"; FAIL=$((FAIL+1)); }

# (p) the CONTROLLER's AUTHORITY_UNKNOWN DERIVATION is driven from the shipped lines (review
# round 4: §i sets the flag directly, so the derivation could be forced to 0 — the sweep would
# then act on an unknown contract, the exact burn loop the fallback exists to prevent).
sed -n '/^  resolve_required_checks "\$OR"$/,/^  fi$/p' "$ORCH" > "$TMP/deriv.sh"
if [ -s "$TMP/deriv.sh" ] && bash -n "$TMP/deriv.sh" 2>/dev/null; then
  # A separate script, not an inline subshell: the fragment must source AFTER the stubs exist, and
  # a function-definition inside `( … )` inside a function does not parse.
  cat > "$TMP/deriv-drive.sh" <<'DRV'
#!/usr/bin/env bash
OR=x; LOG=/dev/null; D_REQ="$1"; D_SRC="$2"; D_AUTH="${3:-gate}"
resolve_required_checks() { REQ="$D_REQ"; REQ_SOURCE="$D_SRC"; return 0; }
merge_authority() { printf '%s\n' "${D_AUTH:-gate}"; }
. "$DERIV" >/dev/null 2>&1
printf '%s' "${AUTHORITY_UNKNOWN:-}"
DRV
  _au_derive() { DERIV="$TMP/deriv.sh" bash "$TMP/deriv-drive.sh" "$1" "$2" "${3:-gate}"; }
  # ⛔ round-11 review, P3: D_AUTH was NEVER ASSIGNED, so merge_authority always answered EMPTY and
  # the MERGE_AUTHORITY clause was never exercised — a mutant that kept the clause's text but made
  # it inert stayed green. Drive every authority the shipped merge_authority can return, plus an
  # unrecognised one (which the allow-list polarity added in this commit must treat as unknown).
  for _case in "gate:0" "rail:0" "unknown:1" "garbage:1"; do
    _auth="${_case%%:*}"; _want="${_case##*:}"
    _got="$(_au_derive 'pipeline-compliance' protection "$_auth")"
    [ "$_got" = "$_want" ] && { echo "  ✅ derivation: authority=$_auth -> AUTHORITY_UNKNOWN=$_want"; PASS=$((PASS+1)); } \
      || { echo "  ❌ derivation: authority=$_auth gave AUTHORITY_UNKNOWN=$_got (want $_want) — an unrecognised authority would reach the merge arms"; FAIL=$((FAIL+1)); }
  done
  for _case in "fallback:1" "protection:0"; do
    _src="${_case%%:*}"; _want="${_case##*:}"
    _got="$(_au_derive 'pipeline-compliance' "$_src")"
    [ "$_got" = "$_want" ] && { echo "  ✅ derivation: REQ non-empty + source=$_src -> AUTHORITY_UNKNOWN=$_want"; PASS=$((PASS+1)); } \
      || { echo "  ❌ derivation: source=$_src gave AUTHORITY_UNKNOWN=$_got (want $_want)"; FAIL=$((FAIL+1)); }
  done
  _got="$(_au_derive '' protection)"
  [ "$_got" = "1" ] && { echo "  ✅ derivation: an EMPTY contract is unknown even when the source says protection"; PASS=$((PASS+1)); } \
    || { echo "  ❌ derivation: an empty contract gave AUTHORITY_UNKNOWN=$_got (want 1)"; FAIL=$((FAIL+1)); }
else
  echo "  ❌ could not extract the AUTHORITY_UNKNOWN derivation from orch-loop.sh"; FAIL=$((FAIL+1))
fi

# (s) an override that CHANGES the merge authority away from the repo's own declaration is LOUD
# (review round 4). The override still wins — it is the documented way to pin a contract during
# an outage — but a silent flip from `rail` to `gate` re-enables the raw merge this branch exists
# to prevent, and REQ/REVIEW_GATE are read from the environment (a cloud cell sources keys.env
# with `set -a`). Drive the shipped block: a disagreeing override warns, an agreeing one does not.
sed -n '/^  if \[ "\${REQ_SOURCE:-}" = "env" \] ||/,/^  fi$/p' "$ORCH" > "$TMP/ovr.sh"
if [ -s "$TMP/ovr.sh" ] && bash -n "$TMP/ovr.sh" 2>/dev/null; then
  _ovr() { # <own-set> <authority> <override-set> -> prints the log
    # required_checks is stubbed to return the OWN declaration (arg 1) regardless of the repo
    # argument — the block under test calls it as `required_checks "$OR"`, so a stub keyed on $1
    # would hand it the repo NAME and the baseline authority would be computed from nonsense.
    ( OR=daniel-ospina/agent-infra; LOG="$TMP/ovr.log"; : > "$LOG"; REQ_SOURCE=env; REQ="$3"
      MERGE_AUTHORITY="$2"; OWN_SET="$1"; required_checks() { printf '%s\n' "$OWN_SET"; }
      # shellcheck disable=SC1090
      . "$TMP/ovr.sh" >/dev/null 2>&1; cat "$LOG" )
  }
  _o1="$(_ovr 'pipeline-compliance' 'gate' "$(printf 'pipeline-compliance\nai-review-gate')")"
  case "$_o1" in
    *"CHANGES the merge authority"*) echo "  ✅ an override that flips rail->gate is logged as an authority CHANGE (never silent)"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ an authority-changing override was silent — log=[$_o1]"; FAIL=$((FAIL+1)) ;;
  esac
  _o2="$(_ovr "$(printf 'ai-review-gate\ndocs')" 'gate' "$(printf 'ai-review-gate\ndocs')")"
  case "$_o2" in
    *"CHANGES the merge authority"*) echo "  ❌ an override that AGREES with the repo's declaration drew a false change warning"; FAIL=$((FAIL+1)) ;;
    *) echo "  ✅ an override that agrees with the repo's own declaration warns about nothing (gate repo, gate name required)"; PASS=$((PASS+1)) ;;
  esac
  # ⚠️ review round 6, P1: this drive must be PRODUCTION-FAITHFUL. It used to hand-set
  # MERGE_AUTHORITY='rail' while leaving REVIEW_GATE at the default — a pair the shipped derivation
  # can never produce — and the real case (REVIEW_GATE=<a name the rail repo already requires>)
  # makes `merge_authority` answer `gate` from that SAME overridden name. So `_own_auth` computed
  # from $REVIEW_GATE equalled MERGE_AUTHORITY BY CONSTRUCTION and the detector could never fire
  # while agent-infra issued a raw `gh pr merge`. Here REVIEW_GATE is the real alternate name and
  # the authority is DERIVED, so an inert detector fails this test.
  _o3="$(REVIEW_GATE_SOURCE=env; REVIEW_GATE=pipeline-compliance; OR=daniel-ospina/agent-infra; LOG="$TMP/ovr3.log"; : > "$LOG"; REQ_SOURCE=protection; REQ="pipeline-compliance"; \
    MERGE_AUTHORITY="$(merge_authority "$REQ")"; required_checks() { printf '%s\n' 'pipeline-compliance'; }; \
    # shellcheck disable=SC1090
    . "$TMP/ovr.sh" >/dev/null 2>&1; cat "$LOG")"
  case "$_o3" in
    *"CHANGES the merge authority"*) echo "  ✅ a REVIEW_GATE override that flips a rail repo to GATE authority IS detected (the detector is not inert)"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ a REVIEW_GATE override flipped agent-infra rail->gate SILENTLY (log=[$_o3]) — the raw merge this branch forbids"; FAIL=$((FAIL+1)) ;;
  esac
  case "$_o3" in
    *"RAW gh pr merge"*) echo "  ✅ …and the warning names the consequence (a raw merge, not merely a different label)"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ the authority-change warning does not name the consequence — log=[$_o3]"; FAIL=$((FAIL+1)) ;;
  esac
  # ⚠️ review round 7, P2: an override active while the read FAILS must NOT warn — the baseline is
  # `unknown`, which is not a disagreement. Dropping that clause emitted a false "CHANGES the merge
  # authority ('unknown' -> 'rail')" line, and the README tells operators to treat that line as an
  # error, so a false one costs real attention.
  _o4="$(REVIEW_GATE_SOURCE=env; OR=daniel-ospina/agent-infra; LOG="$TMP/ovr4.log"; : > "$LOG"; REQ_SOURCE=protection; REQ='pipeline-compliance'; \
    MERGE_AUTHORITY='rail'; required_checks() { return 1; }; \
    # shellcheck disable=SC1090
    . "$TMP/ovr.sh" >/dev/null 2>&1; cat "$LOG")"
  case "$_o4" in
    *"CHANGES the merge authority"*) echo "  ❌ an UNREADABLE baseline drew a false authority-change warning — log=[$_o4]"; FAIL=$((FAIL+1)) ;;
    *) echo "  ✅ an unreadable baseline (unknown) draws NO change warning — only a real disagreement does"; PASS=$((PASS+1)) ;;
  esac
  # (t) A COMMA IS A LEGAL NAME NOW; the form that must still be DISCARDED is the NAMELESS one
  # (agent-infra#4339). The old screen rejected `ci,lint` because a comma-joined RED list could not
  # carry it — that list is newline-joined now, so `ci,lint` is simply one required check. What must
  # stay fail-closed is an override carrying NO name at all: discarding it is what keeps the
  # authority-unknown refusal armed, since that refusal keys on REQ_OVERRIDE being EMPTY.
  _og="$TMP/ovr-gh"; printf '#!/bin/bash\ncase "$*" in *required_status_checks*) printf "pipeline-compliance\\n" ;; *) exit 1 ;; esac\n' > "$_og"; chmod +x "$_og"
  REQ_OVERRIDE='ci,lint'; REQ=''; REQ_SOURCE=''
  # ⛔ called DIRECTLY, never in `$( )`: a command substitution runs the resolver in a subshell and
  # REQ/REQ_SOURCE cannot survive it — the exact trap this branch exists to close (and the trap this
  # assertion fell into the first time it was written).
  resolve_required_checks daniel-ospina/agent-infra "$_og" 2>"$TMP/ov.err"
  _ov_req="$REQ"; _ov_src="${REQ_SOURCE:-}"; _ov_kept="${REQ_OVERRIDE:-}"
  if [ "$_ov_req" = "ci,lint" ] && [ "$_ov_src" = "env" ] && [ -n "$_ov_kept" ]; then
    echo "  ✅ a comma-bearing REQ override is carried VERBATIM as one name (no silent split, no refusal)"; PASS=$((PASS+1))
  else
    echo "  ❌ a comma-bearing override was mangled: REQ=[$_ov_req] source=[$_ov_src] override-left=[$_ov_kept]"; FAIL=$((FAIL+1))
  fi
  REQ_OVERRIDE=' '; REQ=''; REQ_SOURCE=''
  resolve_required_checks daniel-ospina/agent-infra "$_og" 2>"$TMP/ov.err"
  _ov_req="$REQ"; _ov_src="${REQ_SOURCE:-}"; _ov_kept="${REQ_OVERRIDE:-}"
  if [ "$_ov_req" = "pipeline-compliance" ] && [ "$_ov_src" = "protection" ] && [ -z "$_ov_kept" ] \
     && grep -q 'whitespace-only' "$TMP/ov.err" 2>/dev/null; then
    echo "  ✅ a NAMELESS (whitespace-only) override is discarded loudly and the repo's own declaration is used"; PASS=$((PASS+1))
  else
    echo "  ❌ a nameless override leaked through: REQ=[$_ov_req] source=[$_ov_src] override-left=[$_ov_kept] err=[$(cat "$TMP/ov.err" 2>/dev/null)]"; FAIL=$((FAIL+1))
  fi
  REQ_OVERRIDE=' '; REQ=''; REQ_SOURCE=''
  resolve_required_checks daniel-ospina/agent-infra /nonexistent-gh 2>/dev/null
  [ "${REQ_SOURCE:-}" = "fallback" ] && [ -z "${REQ_OVERRIDE:-}" ] \
    && { echo "  ✅ …and with the read ALSO failing it lands on the fallback with the override EMPTY (so every caller still REFUSES) — not on a non-empty override that would defeat the refusal"; PASS=$((PASS+1)); } \
    || { echo "  ❌ a discarded override still defeated the refusal: source=[${REQ_SOURCE:-?}] override-left=[${REQ_OVERRIDE:-}] REQ=[$REQ]"; FAIL=$((FAIL+1)); }
  REQ_OVERRIDE=''
else
  echo "  ❌ could not extract the override-authority warning from orch-loop.sh"; FAIL=$((FAIL+1))
fi

# (o) a PRESENT but STALE repo-authority.sh is a FATAL, not a silent rail (review round 3: it
# sourced cleanly, yielded REQ="", read as `rail`, and rerouted a gate repo). Extract the
# shipped source block and drive it with a stub $O whose repo-authority.sh lacks the resolver.
sed -n '/^_HERE_RA=/,/^  || { echo "orch-loop: FATAL repo-authority.sh at/p' "$ORCH" > "$TMP/srcblock.sh"
if [ -s "$TMP/srcblock.sh" ] && bash -n "$TMP/srcblock.sh" 2>/dev/null; then
  mkdir -p "$TMP/staleO"; printf '#!/usr/bin/env bash\nFALLBACK_REQ="stale"\n' > "$TMP/staleO/repo-authority.sh"
  # unset first: this suite defines the resolver functions at the top, and they would leak into
  # the subshell and make `command -v` pass — the exact false green the presence check exists for.
  ( unset -f resolve_required_checks merge_authority required_checks 2>/dev/null
    O="$TMP/staleO" REQ='ai-review-gate'; . "$TMP/srcblock.sh" ) >/dev/null 2>&1; _st_rc=$?
  [ "$_st_rc" = "78" ] && { echo "  ✅ a stale repo-authority.sh (resolver absent) is FATAL exit 78 — never a silent rail"; PASS=$((PASS+1)); } \
    || { echo "  ❌ stale repo-authority.sh exited $_st_rc, not 78 — an empty contract can still read as rail"; FAIL=$((FAIL+1)); }
  # …and the good copy sources clean (the same block with the real $O).
  _GD="$(cd "$(dirname "$ORCH")" && pwd)"
  ( unset -f resolve_required_checks merge_authority required_checks 2>/dev/null
    O="$_GD" REQ='ai-review-gate'; . "$TMP/srcblock.sh" ) >/dev/null 2>&1; _gd_rc=$?
  [ "$_gd_rc" = "0" ] && { echo "  ✅ the shipped repo-authority.sh passes the same presence check"; PASS=$((PASS+1)); } \
    || { echo "  ❌ the presence check rejects the SHIPPED repo-authority.sh (rc=$_gd_rc)"; FAIL=$((FAIL+1)); }
else
  echo "  ❌ could not extract the repo-authority source block from orch-loop.sh"; FAIL=$((FAIL+1))
fi

echo
echo "=== ownership is a LIVE FACT (owner ruling, 2026-10-18) ==="
# WHY THIS SECTION EXISTS. The gate's input used to be the TOTAL open-PR count, so a queue already
# being worked read as congestion and the box CAPPED ITSELF: measured 2026-10-16, two live cells
# logged `[dispatch] skipped (merge-priority (20 open PRs — draining)) lanes=1 workers=0` at `lanes=1`
# of a configured 32, with 59-86% CPU idle and 13.9 GB RAM free. The count was replaced by the
# UN-OWNED count — and then the OWNERSHIP PREDICATE was itself wrong: it read registry declarations
# (a `fix-<PR>` tmux session, a findings marker, a local claim ref) as "someone is working this".
# MEASURED 2026-10-18: pr-doctor reported 21 "running" lanes, a live-cwd scan found NONE of them
# holding a PR branch, and 25 open PRs sat un-owned while the box opened more. So ownership is now
# what the machine can observe: a RUNNING PROCESS whose cwd is a checkout of the PR's head ref (or a
# worktree whose path carries the PR number), plus — the one thing no local probe can see — a claim
# held by ANOTHER box.
# The functions are EXTRACTED from the live controller and the predicate is the SHIPPED module, so a
# rename/reformat/regression fails here instead of silently skipping.
INST="$HERE/install.sh"
LO="$HERE/live-ownership.sh"
# ⛔ `claim_selection_verdict` is the SELECTION wrapper (agent-infra#2466) and it is extracted with
# the rest: pr_owned -> claim_foreign_live -> claim_selection_verdict -> claims.sh's
# claim_snapshot_verdict, i.e. THREE layers and only one of them may decide. A missing piece of that
# chain has to fail HERE rather than quietly reading as "unowned".
for _fn in fix_slots review_slots pr_owned claim_foreign_live claim_selection_verdict claim_live claim_lease_live unowned_pr_count unowned_scan; do
  ex "$_fn" > "$TMP/$_fn.sh"
done
grep -E '^is_num\(\) \{'    "$ORCH" > "$TMP/is_num.sh"
grep -E '^_this_host\(\) \{' "$ORCH" > "$TMP/this_host.sh"
_own_ok=1
for _fn in fix_slots review_slots pr_owned claim_foreign_live claim_selection_verdict claim_live claim_lease_live unowned_pr_count unowned_scan is_num this_host; do
  [ -s "$TMP/$_fn.sh" ] || { echo "  ❌ could not extract $_fn() from orch-loop.sh — the rule moved or was reformatted"; _own_ok=0; }
done
[ -f "$LO" ] || { echo "  ❌ $LO is missing — the ownership predicate moved"; _own_ok=0; }
# ⛔ THE CLAIM VERDICT ITSELF IS SOURCED FROM claims.sh, NEVER RE-IMPLEMENTED (agent-infra#2466).
# `claim_snapshot_verdict` is the one reader; its inputs (`_lease_is_live`, `claim_orphan_reason`,
# `claim_file_mtime`) and its tunable (`CLAIM_SNAPSHOT_MAX_AGE`) all live beside the writer they
# read, so a fixture here cannot pin a polarity the SHIPPED reader does not have.
[ -f "$HERE/claims.sh" ] || { echo "  ❌ $HERE/claims.sh is missing — the claim verdict moved"; _own_ok=0; }
grep -qE '^claim_snapshot_verdict\(\) \{' "$HERE/claims.sh" || { echo "  ❌ claims.sh carries no claim_snapshot_verdict() — the one verdict moved or was renamed"; _own_ok=0; }
cat "$TMP/is_num.sh" "$TMP/this_host.sh" "$TMP/fix_slots.sh" "$TMP/review_slots.sh" \
    "$TMP/pr_owned.sh" "$TMP/claim_foreign_live.sh" "$TMP/claim_selection_verdict.sh" "$TMP/claim_live.sh" "$TMP/claim_lease_live.sh" "$TMP/unowned_pr_count.sh" "$TMP/unowned_scan.sh" > "$TMP/ownfunctions.sh"
if [ "$_own_ok" = "1" ] && bash -n "$TMP/ownfunctions.sh" 2>/dev/null; then
  # the SHIPPED predicate, not a re-implementation of it
  # shellcheck source=/dev/null
  . "$LO"
  mkdir -p "$TMP/ownO/state"
  # shellcheck source=/dev/null
  . "$TMP/this_host.sh"
  O="$TMP/ownO"
  LO_SCAN=1
  LO_LIVE="$O/state/live.tsv"
  # Subshell helpers: the shipped functions are sourced, never copied, and `O` points at a fixture
  # state dir so nothing here can touch a real box.
  # shellcheck source=/dev/null
  _own()    { ( . "$HERE/claims.sh"; . "$TMP/ownfunctions.sh"; unowned_pr_count "$1" ); }
  _owned()  { ( . "$HERE/claims.sh"; . "$TMP/ownfunctions.sh"; if pr_owned "$1" "${2:-}" "${3:-}"; then printf 'owned'; else printf 'unowned'; fi ); }
  # The live table is the MACHINE's answer: "<branch>\t<worktree>\t<pid>\t<cwd>". A fixture row here
  # stands in for a real process — the suite that proves the PROBE really reads processes is
  # live-ownership.test.sh, which spawns them.
  _live() { printf '%s\n' "$@" > "$LO_LIVE"; }
  # A REGISTRY THAT ANSWERED AND HOLDS NOTHING (agent-infra#2466). Every case below that expects
  # "unowned" needs this file to exist: a MISSING snapshot is `claim-unreadable` (the registry never
  # answered). Cases that want a claim overwrite it; the missing/failed/stale classes are pinned
  # explicitly further down.
  # ⛔ AND `claim-unreadable` DOES **NOT** OWN THE PR (review, P1 — this comment used to say it did,
  # and the code was written to match). `unowned_scan` computes `n - owned`, so an "owned" answer for
  # a registry nobody could read drives the un-owned count to 0 and OPENS the issue path — the
  # fail-open that function's own rule forbids. The sweep needs no protection from this predicate: it
  # gates on `claim_selection_verdict` directly, where rc 2 acts on nothing.
  : > "$O/state/claims-snapshot"

  # (1) THE LIVE ARM. One row per holding process; the branch is the primary signal.
  _live 'fix/7-thing	/repo/.worktrees/x	1234	/repo/.worktrees/x'
  eqv "a live process in the branch's checkout OWNS its PR" "owned" "$(_owned 7 aaa fix/7-thing)"
  eqv "a live process in ANOTHER branch's checkout does not own it" "unowned" "$(_owned 8 aaa fix/8-other)"
  # the path fallback: a worktree whose PATH carries the PR number, on an unrelated branch
  _live 'chore/no-pr-name	/tmp/aig-wt-9100	4321	/tmp/aig-wt-9100'
  eqv "a live worktree PATH carrying the PR number OWNS it" "owned" "$(_owned 9100 bbb chore/no-pr-name)"
  # ⛔ …without turning every DATE directory into a PR: 2026-10-17 is not PR #2026.
  _live 'feat/other	/repo/docs/2026-10-17	999	/repo/docs/2026-10-17'
  # the queried BRANCH must differ from every live row's branch, or the branch arm answers first and
  # the path rule is never exercised (measured: the first version of this case did exactly that).
  eqv "a DATE component (2026-10-17) is not read as PR #2026" "unowned" "$(_owned 2026 vvv feat/unrelated-x)"
  # (2) ⛔ THE MEASURED BUG SHAPE: the registry SAYS owned, the process is DEAD. These two cases are
  # the whole change — a session name and a marker are records of intent, never of work.
  _live
  touch "$O/state/needsfix-11-deadbeef0000"
  eqv "a worker SESSION NAME alone is NOT ownership (nothing is holding the branch)" "unowned" "$(_owned 11 deadbeef0000 fix/11-thing)"
  rm -f "$O/state/needsfix-11-deadbeef0000"
  # …and a findings marker is not ownership either: it AUTHORISES a spawn, it does not prove one ran.
  touch "$O/state/needsfix-12-deadbeef0001"
  eqv "a findings MARKER alone is NOT ownership (it authorises a spawn, it does not prove one ran)" "unowned" "$(_owned 12 deadbeef0001 fix/12-thing)"
  rm -f "$O/state/needsfix-12-deadbeef0001"
  # …and a local lock whose pid is dead is a stale flag, not a worker.
  printf '999999' > "$O/state/mergeclaim-13.lock"
  eqv "a DEAD local lock pid is NOT ownership (a stale flag must not read as a worker)" "unowned" "$(_owned 13 "" fix/13-thing)"
  rm -f "$O/state/mergeclaim-13.lock"
  # (2b) REVIEW R1, P1: ⛔ A LIVE PID IS NOT A PROCESS WORKING THE PR. merge-one.sh writes nothing but
  # `$$`, so once pids recycle the lock reads LIVE for ever and the PR leaves the un-owned queue
  # permanently — this change's failure mode in the dangerous direction. Three cases pin the binding:
  # an alive-but-unrelated process, a merge worker busy with a DIFFERENT PR, and the real worker.
  ( exec sleep 300 ) & _sleepy=$!
  printf '%s' "$_sleepy" > "$O/state/mergeclaim-14.lock"
  eqv "a LIVE lock pid that is NOT a merge worker is NOT ownership (pid recycling)" "unowned" "$(_owned 14 "" fix/14-thing)"
  cat > "$TMP/fake-merge-one.sh" <<'FAKE'
#!/usr/bin/env bash
# NOT `exec sleep`: the binding reads the COMMAND LINE, so the process image must stay bash running
# this script (an exec would rename it to `sleep 300` and name no PR).
sleep 300
FAKE
  ( exec bash "$TMP/fake-merge-one.sh" 999 ) & _other=$!
  printf '%s' "$_other" > "$O/state/mergeclaim-15.lock"
  eqv "a live merge worker on a DIFFERENT PR is NOT ownership" "unowned" "$(_owned 15 "" fix/15-thing)"
  ( exec bash "$TMP/fake-merge-one.sh" 16 ) & _mine=$!
  printf '%s' "$_mine" > "$O/state/mergeclaim-16.lock"
  eqv "a live merge worker NAMING this PR IS ownership (the arm still works)" "owned" "$(_owned 16 "" fix/16-thing)"
  # ⛔ THE RAIL'S OWN SPAWN FORM (review R2, P2): the controller starts a merge worker as
  # `bash merge-one.sh --argv state/argv-<PR>`, so the PR number appears only inside a FILENAME. Matching
  # just the positional form denied a genuinely live worker for its whole run and inflated the un-owned
  # count the owner audits.
  ( exec bash "$TMP/fake-merge-one.sh" --argv "$O/state/argv-17" ) & _argv=$!
  printf '%s' "$_argv" > "$O/state/mergeclaim-17.lock"
  eqv "the --argv spawn form IS ownership (a real rail worker)" "owned" "$(_owned 17 "" fix/17-thing)"
  ( exec bash "$TMP/fake-merge-one.sh" --argv "$O/state/argv-170" ) & _argv2=$!
  printf '%s' "$_argv2" > "$O/state/mergeclaim-18.lock"
  eqv "…and argv-170 does NOT own PR 18 (no filename prefix collision)" "unowned" "$(_owned 18 "" fix/18-thing)"
  kill "$_sleepy" "$_other" "$_mine" "$_argv" "$_argv2" 2>/dev/null || true
  rm -f "$O/state/mergeclaim-14.lock" "$O/state/mergeclaim-15.lock" "$O/state/mergeclaim-16.lock" \
        "$O/state/mergeclaim-17.lock" "$O/state/mergeclaim-18.lock"
  # ⛔ (R2, P1) THE CROSS-BOX ARM MUST NOT INHERIT THE SPAWN GUARD'S LOOSE LOCK TEST. A stale local
  # lock whose pid had been recycled made even an EXPIRED foreign lease read live — so a PR left the
  # un-owned queue for ever, through arm 3 after arm 2 had been fixed. The lease alone decides.
  ( exec sleep 300 ) & _stale=$!
  printf '%s' "$_stale" > "$O/state/mergeclaim-19.lock"
  printf 'refs/claims/19-fff000000000\totherbox:1\t1\n' > "$O/state/claims-snapshot"
  eqv "a stale local lock + an EXPIRED foreign lease is NOT ownership (the lease alone decides)" \
      "unowned" "$(_owned 19 fff000000000)"
  printf 'refs/claims/19-fff000000000\totherbox:1\t9999999999\n' > "$O/state/claims-snapshot"
  eqv "…while a LIVE foreign lease still owns (the arm is not dead)" "owned" "$(_owned 19 fff000000000)"
  kill "$_stale" 2>/dev/null || true
  rm -f "$O/state/mergeclaim-19.lock"
  # (3) THE CROSS-BOX ARM — the only evidence a remote holder can leave (a lease is DATA, not
  # liveness: claims.sh says so, and a remote pid cannot be probed). Per HEAD, never per PR.
  printf 'refs/claims/12-ddd000000000	otherbox:1	9999999999\n' > "$O/state/claims-snapshot"
  eqv "a claim held by ANOTHER box OWNS its PR (unobservable locally)" "owned" "$(_owned 12 ddd000000000)"
  eqv "a claim on a DIFFERENT head does not own this one (per head, not per PR)" "unowned" "$(_owned 12 eee000000000)"
  printf 'refs/claims/12-ddd000000000	%s:1	9999999999\n' "$(_this_host)" > "$O/state/claims-snapshot"
  eqv "THIS box's own claim does not own a PR — only a live process can" "unowned" "$(_owned 12 ddd000000000)"
  printf 'refs/claims/12-ddd000000000	otherbox:1	1\n' > "$O/state/claims-snapshot"
  eqv "an EXPIRED foreign claim does not own its PR (the lease window is respected)" "unowned" "$(_owned 12 ddd000000000)"
  # AN EMPTY SNAPSHOT IS NOT AN ABSENT ONE (agent-infra#2466). The remaining cases need "a registry
  # that ANSWERED and holds nothing", so they leave a fresh, empty file — which reads claim-absent.
  # The DELETED file now means claim-unreadable (pinned immediately below), and the two must never be
  # conflated: that conflation WAS the fail-open.
  : > "$O/state/claims-snapshot"
  eqv "an EMPTY but fresh snapshot is a registry that answered: the PR is unowned" \
      "unowned" "$(_owned 12 ddd000000000)"
  rm -f "$O/state/claims-snapshot"
  # ⛔ THE POLARITY IS THE POINT (review, P1). An unreadable registry is NOT FREEDOM — the sweep
  # acts on nothing — but it is NOT "OWNED" either: `unowned_scan` computes `n - owned`, so an
  # "owned" answer empties the count and OPENS the issue path on a registry nobody read, which is
  # the fail-open its own rule forbids. All three unreadable shapes below therefore read UNOWNED.
  eqv "a MISSING snapshot is claim-UNREADABLE: the PR is NOT owned (the sweep still acts on nothing)" \
      "unowned" "$(_owned 12 ddd000000000)"
  printf '#claim-snapshot\t%d\tfailed\t0\n' "$(date +%s)" > "$O/state/claims-snapshot"
  eqv "a snapshot written from a FAILED fetch is NOT ownership either (its entries are a stale read)" \
      "unowned" "$(_owned 12 ddd000000000)"
  printf '#claim-snapshot\t%d\tok\t0\n' "$(( $(date +%s) - 100000 ))" > "$O/state/claims-snapshot"
  eqv "a snapshot OLDER than the age bound is NOT ownership (a claim published since would be invisible)" \
      "unowned" "$(_owned 12 ddd000000000)"
  # ⛔ AND THE RC ITSELF, ON THE SHIPPED CHAIN (review, P1). Everything above grades `pr_owned` /
  # `unowned_pr_count`, and BOTH answer "unowned" for rc 0 (claim-absent) and for rc 2
  # (claim-unreadable) — they cannot tell the two words apart, and that separation IS this change.
  # Measured: reverting the missing-file arm to the pre-fix `claim-absent; return 0` left EVERY
  # assertion above green, because a reverted reader still says "unowned". So pin the rc the sweep
  # actually branches on (`claim_selection_verdict`, the shipped wrapper over the shipped reader):
  # 0 would be FREE, 1 HELD, 2 UNREADABLE — and the sweep acts on rc 0 only.
  _seen()   { ( . "$HERE/claims.sh"; . "$TMP/ownfunctions.sh"; claim_selection_verdict "$1" "${2:-}" >/dev/null; echo $? ); }
  : > "$O/state/claims-snapshot"
  eqv "a FRESH, EMPTY snapshot is a registry that answered: the SELECTION verdict is rc 0 (free)" \
      "0" "$(_seen 12 ddd000000000)"
  rm -f "$O/state/claims-snapshot"
  eqv "a MISSING snapshot makes the SELECTION verdict rc 2 (UNREADABLE), never free" \
      "2" "$(_seen 12 ddd000000000)"
  printf '#claim-snapshot\t%d\tfailed\t1\nrefs/claims/12-ddd000000000\totherbox:1\t9999999999\n' "$(date +%s)" > "$O/state/claims-snapshot"
  eqv "a FAILED-FETCH header is rc 2 even when its rows are a LIVE lease (the entries are a stale read)" \
      "2" "$(_seen 12 ddd000000000)"
  printf '#claim-snapshot\t%d\tok\t1\nrefs/claims/12-ddd000000000\totherbox:1\t9999999999\n' "$(( $(date +%s) - 100000 ))" > "$O/state/claims-snapshot"
  eqv "an OVER-AGE header is rc 2 even when its rows are a LIVE lease" \
      "2" "$(_seen 12 ddd000000000)"
  # ⛔ A FUTURE STAMP IS DROPPED, NEVER TRUSTED (review, P2). The reader used to CLAMP `read_at` ahead
  # of the local clock to fresh (`age=0`), so the further ahead a stamp, the longer it was believed —
  # with no age bound at all. Same one-sided-age rule AGENTS.md records for `skill-reads.json`.
  printf '#claim-snapshot\t%d\tok\t1\nrefs/claims/12-ddd000000000\totherbox:1\t9999999999\n' "$(( $(date +%s) + 999 ))" > "$O/state/claims-snapshot"
  eqv "a read instant AHEAD of this box's clock is rc 2 (its age cannot be established)" \
      "2" "$(_seen 12 ddd000000000)"
  # A header this reader cannot parse is not an old writer: the mtime fallback belongs ONLY to a first
  # line that is not a header at all (that is what a pre-header writer produces).
  printf '#claim-snapshot\nrefs/claims/12-ddd000000000\totherbox:1\t9999999999\n' > "$O/state/claims-snapshot"
  eqv "a header with NO usable read instant is rc 2, not a mtime-believed snapshot" \
      "2" "$(_seen 12 ddd000000000)"
  printf 'refs/claims/12-ddd000000000\totherbox:1\t9999999999\n' > "$O/state/claims-snapshot"
  eqv "a HEADER-LESS snapshot from an older writer still answers (mtime fallback kept)" \
      "1" "$(_seen 12 ddd000000000)"
  # ⛔ A SNAPSHOT THAT EXISTS BUT CANNOT BE READ IS UNREADABLE, NOT ABSENT (review, P1). `[ -f ]` is a
  # stat, so it passes on a file this process cannot open; the reader then answered `claim-absent`
  # (FREE) with the confidently wrong reason "no entry … read 0s ago". Root ignores permissions, so
  # the arm is skipped (LOUDLY, never silently) on a root runner rather than being vacuous.
  if [ "$(id -u 2>/dev/null || echo 1)" != "0" ]; then
    printf 'refs/claims/12-ddd000000000\totherbox:1\t9999999999\n' > "$O/state/claims-snapshot"
    chmod 000 "$O/state/claims-snapshot" 2>/dev/null || true
    eqv "an UNREADABLE snapshot file is rc 2 — a failed read is not an empty registry" \
        "2" "$(_seen 12 ddd000000000)"
    chmod 644 "$O/state/claims-snapshot" 2>/dev/null || true
  else
    echo "  ⏭ SKIP an UNREADABLE snapshot file is rc 2 — the arm needs a non-root uid (chmod 000 is ignored by root)"
  fi
  : > "$O/state/claims-snapshot"
  # ⛔ AND THE GATE DIRECTION, not just the word. This is the assertion that catches the flip:
  # with the old `*) return 0` arm every unreadable shape counted as owned, the un-owned count went
  # to 0, and the drain gate opened with the whole PR queue invisible.
  printf '12:ddd000000000:fix/12-b\n' > "$O/state/last-open-prs"
  rm -f "$O/state/claims-snapshot"
  eqv "…so an unreadable registry leaves the PR counted UN-OWNED and the issue path STAYS SHUT" \
      "1" "$(_own 1)"
  : > "$O/state/claims-snapshot"

  # (4) THE COUNT over a real listing, through the SHIPPED unowned_pr_count. Rows are
  # `number:head:branch` — the branch is in the row because ownership is per-PR and LIVE.
  _live 'fix/3-b	/repo/.worktrees/3	11	/repo/.worktrees/3' \
        'fix/9-b	/repo/.worktrees/9	12	/repo/.worktrees/9'
  printf '3:aaa000000000:fix/3-b 4:bbb000000000:fix/4-b 9:ccc000000000:fix/9-b 11:ddd000000000:fix/11-b 12:eee000000000:fix/12-b\n' > "$O/state/last-open-prs"
  eqv "5 open PRs, 2 held by live processes -> 3 UNOWNED (the gate input)" "3" "$(_own 5)"
  # ⛔ FAIL-CLOSED: no listing at all => EVERY open PR counts as unowned. The other direction
  # (assuming they were owned) would OPEN the issue path on a listing we could not read.
  mv "$O/state/last-open-prs" "$O/state/.parked-list"
  eqv "NO listing => the whole count is unowned (fail CLOSED, never fail open)" "7" "$(_own 7)"
  mv "$O/state/.parked-list" "$O/state/last-open-prs"
  # a legacy two-field row carries no branch, so it can only be owned through the local arms — and
  # with none live it counts as unowned (fail CLOSED, the drain direction).
  printf '3:aaa000000000\n' > "$O/state/last-open-prs"
  eqv "a legacy row with no branch field is not read as owned (the drain direction)" "1" "$(_own 1)"
  # a malformed row is skipped, never counted as owned
  printf '3:aaa000000000:fix/3-b xx:bbb000000000:fix/4-b\n' > "$O/state/last-open-prs"
  eqv "a malformed listing row is skipped, not read as ownership" "1" "$(_own 2)"
  # owned ABOVE the listing (a race between the count and the rows) collapses to 0, never negative
  printf '3:aaa000000000:fix/3-b 4:bbb000000000:fix/4-b\n' > "$O/state/last-open-prs"
  _live 'fix/3-b	/repo/w3	1	/repo/w3' 'fix/4-b	/repo/w4	2	/repo/w4' 'fix/5-b	/repo/w5	3	/repo/w5'
  eqv "an OWNED count above the listing collapses to 0, never negative" "0" "$(_own 1)"
  # (5) a MALFORMED argument must FAIL CLOSED — "fail closed" means EMIT NOTHING, never a number:
  # coercing it to 0 hands the gate the most permissive value there is AND a valid-looking one.
  _mal=0; _out="$(_own abc)" || _mal=1
  { [ "$_mal" = "1" ] && [ -z "$_out" ]; } \
    && { echo "  ✅ a non-numeric count FAILS CLOSED (emits nothing, never 0)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ a non-numeric count produced '$_out' — it must emit NOTHING so the caller falls back to the total"; FAIL=$((FAIL+1)); }
  # `08` is the second malformed form and the one a digit-only guard admits: `$(( 08 - … ))` is an
  # OCTAL parse error, `u` came out empty, the caller substituted its own `08`, and `[ 08 -gt 25 ]`
  # read 8 and OPENED the gate. is_num rejects leading zeros precisely so this cannot happen.
  _mal=0; _out="$(_own 08)" || _mal=1
  { [ "$_mal" = "1" ] && [ -z "$_out" ]; } \
    && { echo "  ✅ a leading-zero count (08) FAILS CLOSED (not read as octal 8)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ a leading-zero count produced '$_out' — 08 must not reach the arithmetic or the gate"; FAIL=$((FAIL+1)); }
  # a live table the probe could not read is UNKNOWN: nothing is owned (the drain direction), never
  # "everything is owned" (which would open the issue path on a failed probe).
  rm -f "$LO_LIVE"
  printf '3:aaa000000000:fix/3-b\n' > "$O/state/last-open-prs"
  eqv "an UNREADABLE live table owns nothing (fail CLOSED)" "1" "$(_own 1)"

  # (6) THE WIRING, driven from the shipped gate table below.
  # (4) The DRAIN ARITHMETIC at the shipped threshold. `MERGE_PRIORITY_AT=25` is the raised default;
  #     25 must NOT trip it and 26 must.
  MERGE_PRIORITY_AT=25; MAX_REVIEW=4; MAX_FIX=3
  . "$TMP/fix_slots.sh"
  # review_slots is the sibling half of the same rule and must be driven here too.
  ex review_slots > "$TMP/review_slots.sh"
  . "$TMP/review_slots.sh"
  # ⛔ NO THRESHOLD: the first argument is the WORKABLE un-owned count, and 1 blocks. The old table
  # (26 gated, 25 and 20 open) encoded the defect — the measured box sat at exactly 25 un-owned PRs
  # with nothing working them while it opened more work from issues.
  ck "26 unowned PRs, nothing in flight -> DRAIN (one is enough)"  26 0 0 gate
  ck "25 unowned PRs (the measured state) -> DRAIN"                25 2 5 gate
  ck "20 unowned PRs, 0 workers -> DRAIN"                          20 0 0 gate
  ck "0 unowned PRs -> the issue path may open"                     0 2 5 open
  # ⛔ THE ASYMMETRY THIS FIXES: drain mode raised the REVIEWER budget only, so a backlog of
  # DIRTY/BEHIND PRs — 17 of 20 on the live cells — sent the extra capacity at reviewers while the
  # fixer spawn sites still compared against the unraised MAX_FIX.
  eqv "drain mode RAISES the fixer budget (MAX_FIX+2) — the half that was missing" "5" "$(fix_slots 26)"
  # ⛔ AND THE THRESHOLD IS GONE TOO (review R2, P3): the GATE blocks the issue path on ONE un-owned
  # PR, so the headroom must follow the same predicate — a 25-PR drain at the pre-change WIP is the
  # "capped to a trickle" shape the owner's rule 5 forbids. Below the old size threshold is now FULL.
  eqv "25 un-owned (the measured state) raises the fixer budget too — no size threshold" "5" "$(fix_slots 25)"
  eqv "1 un-owned PR is enough to raise the fixer budget" "5" "$(fix_slots 1)"
  eqv "0 un-owned -> the base fixer budget" "3" "$(fix_slots 0)"
  eqv "review_slots alongside it raises the reviewer budget (MAX_REVIEW+2)" "6" "$(review_slots 26)"
  eqv "25 un-owned raises the reviewer budget too (same predicate as the gate)" "6" "$(review_slots 25)"
  eqv "0 un-owned -> the base reviewer budget" "4" "$(review_slots 0)"
  # ⛔ A NON-NUMERIC COUNT MUST NOT ERROR INTO THE SMALLER BUDGET: `[ "x" -gt 0 ]` errors (rc 2, FALSE)
  # and would silently pick the restrictive arm — the "errored test is FALSE" pattern this file guards.
  eqv "a non-numeric un-owned count falls back to the BASE budget, not an error" "4" "$(review_slots x)"
  # base 10, not octal: `$(( 010 + 2 ))` is 10, `$(( 10#010 + 2 ))` is 12
  MAX_FIX=010
  eqv "fix_slots reads MAX_FIX in BASE 10 (a leading zero is not octal)" "12" "$(fix_slots 26)"
  MAX_FIX=3

  # (5) The DEFAULTS both files resolve, driven rather than grepped: a new cell must inherit the
  #     same threshold as the box it was cloned from, and the raised number is the whole relief.
  _def() { ( unset MERGE_PRIORITY_AT; eval "$(grep -E '^(export +)?MERGE_PRIORITY_AT=' "$1")"; printf '%s' "${MERGE_PRIORITY_AT:-UNSET}" ); }
  eqv "orch-loop.sh defaults MERGE_PRIORITY_AT to 25 (was 10 — the self-cap)" "25" "$(_def "$ORCH")"
  eqv "install.sh defaults MERGE_PRIORITY_AT to the SAME value (a new cell inherits it)" "25" "$(_def "$INST")"
  # ⛔ The fallback for an UNKNOWN count must also clear the raised threshold, or a failed listing
  # would OPEN the gate. Driven from the shipped function (extracted, with a stub failing `gh`) with
  # NO tunable in the environment.
  { echo 'set -u'; grep -m1 '^is_num() {' "$ORCH"; sed -n '/^open_pr_count() {/,/^}/p' "$ORCH"; echo 'open_pr_count'; } > "$TMP/ocdrive.sh"
  mkdir -p "$TMP/ocstub"; printf '#!/bin/bash\nexit 1\n' > "$TMP/ocstub/gh"; chmod +x "$TMP/ocstub/gh"
  # ⛔ THE SHIPPED `open_pr_count` LISTS THROUGH `gh_bounded` (agent-infra#2028), and this drive runs it
  # in a CHILD (`bash "$TMP/ocdrive.sh"`), so the name must be an EXECUTABLE on that child's PATH. A
  # transparent pass-through: the bound is graded by `gh-bound.test.sh` against the real shipped block.
  # Measured at 40e736e4 on CI — without it the listing "returned 26" (the failure fallback) instead of
  # the stub's 25, and `last-open-n`/`last-open-prs` were never written.
  printf '#!/bin/bash\nexec gh "$@"\n' > "$TMP/ocstub/gh_bounded"; chmod +x "$TMP/ocstub/gh_bounded"
  rm -f "$TMP/ownO/state/last-open-n"
  # ⛔ The stale row file must be PRESENT before the failing run, or the assertion below is
  # vacuous: pre-deleting it made the post-condition hold whether or not open_pr_count removes it.
  # (Measured: with the `rm -f` deleted from orch-loop.sh, the pre-deleting form stayed GREEN.)
  printf '9:deadbeef00000000000000000000000000000000\n' > "$TMP/ownO/state/last-open-prs"
  eqv "a failed count with no tunable set assumes 26 (above the 25 default, BROAD)" "26" \
    "$(PATH="$TMP/ocstub:$PATH" O="$TMP/ownO" OR=acme/widget LOG=/dev/null bash "$TMP/ocdrive.sh")"
  # ⛔ …and the OTHER HALF of the same listing must not survive that failure: a stale row file
  # paired with a fallback count would silently under-count the unowned set.
  # ⛔ The stale row file that MUST be gone: the assertion above is only meaningful when a row file
  # was actually there to remove (the pre-deleting form of this check could not fail).
  if [ -f "$TMP/ownO/state/last-open-prs" ]; then
    echo "  ❌ a failed listing LEFT a stale state/last-open-prs behind — the unowned scan would read a different moment than the count"; FAIL=$((FAIL+1))
  else
    echo "  ✅ a failed listing REMOVES a stale state/last-open-prs (no stale rows paired with a fallback count)"; PASS=$((PASS+1))
  fi
  # ⛔ THE SUCCESS HALF, and it is the half the whole feature hangs on: if the row file is never
  # WRITTEN, `unowned_pr_count` finds no rows every cycle and assumes NOTHING is owned — it fails
  # CLOSED, so no test goes red on a crash, but the gate reads `unowned = total open` and the fleet
  # re-caps itself exactly as before this change. Silent, and the direction nobody would notice.
  rm -f "$TMP/ownO/state/last-open-n" "$TMP/ownO/state/last-open-prs"
  printf '#!/bin/bash\necho "$*" >> "%s/calls"\nprintf "25 1:aaa000000000 2:bbb000000000\\n"\n' "$TMP/ocstub" > "$TMP/ocstub/gh"
  chmod +x "$TMP/ocstub/gh"; rm -f "$TMP/ocstub/calls"
  eqv "a successful listing returns the count" "25" \
    "$(PATH="$TMP/ocstub:$PATH" O="$TMP/ownO" OR=acme/widget LOG=/dev/null bash "$TMP/ocdrive.sh")"
  eqv "a successful listing PERSISTS the count (last-open-n)" "25" "$(cat "$TMP/ownO/state/last-open-n" 2>/dev/null || printf 'MISSING')"
  eqv "a successful listing PERSISTS the number:sha rows the unowned scan needs (last-open-prs)" \
    "1:aaa000000000 2:bbb000000000" "$(cat "$TMP/ownO/state/last-open-prs" 2>/dev/null || printf 'MISSING')"
  # ONE listing, not two: the rows ride the same call as the count. A second `gh pr list` would
  # double the shared rate-limit budget (#1762) and could read a DIFFERENT moment than the count.
  _gh_calls="$(wc -l < "$TMP/ocstub/calls" 2>/dev/null | tr -d ' ')"
  [ "${_gh_calls:-0}" = "1" ] \
    && { echo "  ✅ count and rows come from ONE gh listing (no second API call, no torn read)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ expected 1 gh pr list call, observed ${_gh_calls:-0} — the count and the rows are a torn read"; FAIL=$((FAIL+1)); }

  # (6) THE WIRING. A perfect ownership count is dead code if the gate still receives the TOTAL.
  wpin "the loop derives UPN (unowned) from the listing" "$ORCH" 'UPN="$(unowned_pr_count "$OPEN_N")"'
  # ⛔ The CALL, not the name: a fixed-string grep for the function name is satisfied by its
  # DEFINITION, so deleting the call would leave the assertion green while the snapshot was never
  # refreshed. Match the indented call form.
  if grep -qE '^[[:space:]]+if lo_scan "\$LO_LIVE" "\$REPO"' "$ORCH"; then
    echo "  ✅ the loop CALLS lo_scan once per cycle (not just defines it)"; PASS=$((PASS+1))
  else
    echo "  ❌ lo_scan is defined but never CALLED in the loop body — ownership would never be refreshed"; FAIL=$((FAIL+1))
  fi
  # ⛔ ABSENCE PIN: the predicate must not go back to reading worker SESSION NAMES. That is the
  # measured defect — pr-doctor reported 21 "running" lanes while a live-cwd scan found none of them
  # holding a PR branch, and 25 PRs sat un-owned.
  if grep -qE '^[[:space:]]*if wsess ' "$ORCH"; then
    echo "  ❌ pr_owned still consults worker session NAMES — a session is a declaration, not work"; FAIL=$((FAIL+1))
  else
    echo "  ✅ pr_owned does not count a session name as ownership (absence pin)"; PASS=$((PASS+1))
  fi
  # ⛔ ORDER, and it is load-bearing: pr_owned->claim_live reads state/claims-snapshot, so the
  # ownership scan must come AFTER the one fetch that refreshes it. Before the fix the scan ran ~220
  # lines early and the gate read the PREVIOUS cycle's file while the sweep read the fresh one.
  _snap_line="$(grep -nF 'claim_snapshot "$O/state/claims-snapshot"' "$ORCH" | head -1 | cut -d: -f1)"
  _scan_line="$(grep -nF 'UPN="$(unowned_pr_count' "$ORCH" | head -1 | cut -d: -f1)"
  [ -n "$_snap_line" ] && [ -n "$_scan_line" ] && [ "$_snap_line" -lt "$_scan_line" ] \
    && { echo "  ✅ the claim snapshot is refreshed BEFORE the ownership scan reads it"; PASS=$((PASS+1)); } \
    || { echo "  ❌ the ownership scan (line ${_scan_line:-?}) runs at or before the claim snapshot refresh (line ${_snap_line:-?}) — the gate reads a stale snapshot"; FAIL=$((FAIL+1)); }
  wpin "the reviewer budget is derived from the UNOWNED count" "$ORCH" 'MR="$(review_slots "$UPN")"'
  wpin "the fixer budget is derived from the UNOWNED count" "$ORCH" 'MF="$(fix_slots "$UPN")"'
  # …at EVERY fixer spawn site (a count, not a find: a partial revert that leaves one site on the
  # unraised MAX_FIX is exactly the asymmetry this change removes).
  # ⛔ COUNT CODE, NOT PROSE (#2762): two COMMENTS in orch-loop.sh quote the same predicate to explain
  # the ceiling, so a raw `grep -c` counted 5 and redded main — a false RED on a correct tree, which
  # is the same class as a false PASS: the arm stopped being evidence of the spawn sites.
  _mf_sites="$(grep -F -- '-lt "$MF"' "$ORCH" | grep -vc '^[[:space:]]*#')"
  [ "${_mf_sites:-0}" = "3" ] \
    && { echo "  ✅ all 3 fixer spawn sites compare against the drain-aware budget"; PASS=$((PASS+1)); } \
    || { echo "  ❌ expected 3 fixer spawn sites on \$MF (code lines, comments excluded), found ${_mf_sites:-0} — some still use the unraised MAX_FIX"; FAIL=$((FAIL+1)); }
  if grep -qF -- '-lt "${MAX_FIX:-3}"' "$ORCH"; then
    echo "  ❌ a fixer spawn site still compares against the unraised MAX_FIX (the asymmetry is back)"; FAIL=$((FAIL+1))
  else
    echo "  ✅ no fixer spawn site is left on the unraised MAX_FIX (absence pin)"; PASS=$((PASS+1))
  fi
  # ⛔ THE NAME CHANGED, THE INPUT DID NOT (owner ruling 2026-11-04). `merge-priority` no longer
  # ASSIGNS `GATE_WHY` (that assignment was the barrier); it is computed into `MP_PRIORITY`, from the
  # SAME workable-un-owned count and the SAME four arguments. The pin follows the binding, because a
  # pin that followed the old spelling would have graded a line the controller no longer runs.
  wpin "the cascade receives the WORKABLE UNOWNED count" "$ORCH" 'MP_PRIORITY="$(mp_reason "${UPN_WORK:-${UPN:-0}}" "$LANES" "$WORKERS" "${SEL_TOTAL:-${OPEN_N:-0}}")"'
  # ⛔ ONE POPULATION PER CYCLE: the total and its parts are computed together from the RICHEST source
  # that read — state/last-open-prs first, the swept REST set only as its FALLBACK (GraphQL is the
  # listing that fails first under a rate limit, which is why OPEN_N can be a synthetic number), and
  # OPEN_N alone last. The order is the assertion: a funnel whose parts come from different reads is
  # one an operator learns to ignore, and the SWEPT set alone must never be the gate's primary source
  # (SWEEP_LIST is SCOPE-FILTERED, so `SCOPE=own` would read 0 un-owned while the repo held fifty).
  wpin "the funnel's population is the OPEN-PR row set" "$ORCH" 'OPEN_ROWS="$(cat "$O/state/last-open-prs"'
  wpin "…and it is the PRIMARY source for the gate's count" "$ORCH" 'UPN_WORK=$(( UPN - SEL_PARKED )); [ "$UPN_WORK" -lt 0 ] && UPN_WORK=0'
  if grep -qF 'elif [ "${SEL_UNOWNED:-0}" -gt 0 ]' "$ORCH" && grep -qF 'POP=open-rows' "$ORCH"; then
    echo "  ✅ the scope-filtered sweep set is the FALLBACK, reached only when no open-PR rows exist"; PASS=$((PASS+1))
  else
    echo "  ❌ the swept set is not clearly a fallback — a scope-filtered population could be the gate's primary source"; FAIL=$((FAIL+1))
  fi
  # …and the source actually used is printed, so a degraded population is visible rather than inferred.
  wpin "the cycle logs WHICH population the funnel used" "$ORCH" '[select] population=$POP'
  # ⛔ (R2, P2) THE INTERFACE, NOT THE FILE: a `$O` copy providing lo_scan but not lo_order/
  # lo_select_rows/lo_class_compact produced an EMPTY SEL_ROWS — the sweep then acted on ZERO PRs,
  # silently, while `scan=ok`. One missing name must mean the registry-only degrade.
  wpin "LO_SCAN is gated on the FULL interface the loop calls" "$ORCH" \
       'if declare -f lo_scan lo_order lo_select_rows lo_select lo_class_compact >/dev/null 2>&1; then'
  # ⛔ (R2, P2) a FAILED scan must stop the predicate reading a table it could not refresh.
  wpin "a failed scan blanks LO_LIVE (the predicate cannot read a stale table)" "$ORCH" '      LO_LIVE=""'
  # ── THE DRAIN LINE IS DRIVEN, NOT PINNED (measured: an unset-variable abort inside it killed every
  # cycle right after `[dispatch] issues BLOCKED`, and a TEXT pin stayed green through all of it).
  # The block is delimited by [drain-health:begin|end] so it can be extracted and RUN.
  _DRAIN_BLOCK="$(sed -n '/^ *# \[drain-health:begin\]/,/^ *# \[drain-health:end\]/p' "$ORCH")"
  # here-string, never `printf … | grep -q` (#841/#864: the producer takes SIGPIPE and pipefail flips it)
  if grep -q 'DRAIN STALLED' <<<"$_DRAIN_BLOCK"; then
    echo "  ok the drain-health block was extracted from the controller"; PASS=$((PASS+1))
  else
    echo "  ❌ could not extract the drain-health block (markers moved?)"; FAIL=$((FAIL+1))
  fi
  {
    grep -E '^is_num\(\) \{' "$ORCH"
    sed -n '/^file_mtime_epoch() {/,/^}/p' "$ORCH"
    sed -n '/^mp_recent_land() {/,/^}/p' "$ORCH"
    # The repo-wide merge observation (agent-infra#4650 / #2917) and the header/rate-limit helpers it
    # reads its HTTP status and deferral from; a harness that omitted them would get a 127 inside the
    # probe, an empty answer, and the fail-closed stall arm would keep every assertion green.
    sed -n '/^repo_recent_land() {/,/^}/p' "$ORCH"
    sed -n '/^rl_header() {/,/^}/p' "$ORCH"
    sed -n '/^rl_status() {/,/^}/p' "$ORCH"
    sed -n '/^sweep_fail_kind() {/,/^}/p' "$ORCH"
    sed -n '/^sweep_defer_until() {/,/^}/p' "$ORCH"
    # ⛔ THE LABEL HELPER BELONGS HERE TOO (review 3-P2): the shipped stall arm derives its
    # `drain=<label>` from `drain_stall_label`. A harness that extracted the block without it got a
    # 127 inside the substitution and an empty label, so every driven arm read UNMEASURED while the
    # shipped code was correct — the unextracted-helper trap, in the other direction.
    sed -n '/^drain_stall_label() {/,/^}/p' "$ORCH"
  } > "$TMP/drain_helpers.sh"
  DO="$TMP/drainO"; mkdir -p "$DO/state"
  _drain() { # _drain <land-age-minutes> [MERGE_STALL_MIN] [PRDISP_SPAWNS] [PRDISP_TOP] [MERGE_PRIORITY_MAX_AGE_MIN]
    ( set -u
      O="$DO"; LOG="$TMP/drain.log"; : > "$LOG"; UPN_WORK=50
      PRDISP_ACTS=3
      PRDISP_TOP=""
      if [ "${3+x}" = x ]; then PRDISP_SPAWNS="$3"; fi
      if [ "${4+x}" = x ]; then PRDISP_TOP="$4"; fi
      if [ "${5+x}" = x ]; then MERGE_PRIORITY_MAX_AGE_MIN="$5"; else unset MERGE_PRIORITY_MAX_AGE_MIN; fi
      . "$TMP/drain_helpers.sh"
      rm -f "$DO"/state/merged-*.done
      if [ -n "${1:-}" ]; then
        : > "$DO/state/merged-7777.done"
        # a bare number is "minutes AGO"; a leading '+' is minutes in the FUTURE (the clock-step case).
        # ⛔ SET THE MTIME PORTABLY: `date -v-200M` is BSD-only, so on the Linux CI runner the stamp
        # stayed at NOW and the two age cases failed there while passing on macOS (measured). python3
        # sits on both runners and `os.utime` cannot be read wrong.
        # a bare number is minutes AGO (negative offset), a leading '+' is minutes in the FUTURE
        case "$1" in +*) _min="${1#+}" ;; -*) _min="-${1#-}" ;; *) _min="-${1}" ;; esac
        python3 - "$_min" "$DO/state/merged-7777.done" <<'PYEOF'
import os, sys, time
os.utime(sys.argv[2], (lambda t: (t, t))(time.time() + int(sys.argv[1]) * 60))
PYEOF
      fi
      if [ -n "${2:-}" ]; then MERGE_STALL_MIN="$2"; else unset MERGE_STALL_MIN; fi
      eval "$_DRAIN_BLOCK"   # SAME shell: the block reads O/LOG/UPN_WORK as shell vars
      cat "$LOG" )
  }
  _out="$(_drain 5)"; rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "  ok the block runs with MERGE_STALL_MIN UNSET, no abort (rc 0)"; PASS=$((PASS+1))
  else
    echo "  ❌ the block ABORTED with MERGE_STALL_MIN unset (rc=$rc) — a live cycle dies here: $_out"; FAIL=$((FAIL+1))
  fi
  case "$_out" in
    *"drain alive"*) echo "  ok a RECENT land prints 'drain alive'"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ a recent land did not print 'drain alive': $_out"; FAIL=$((FAIL+1)) ;;
  esac
  _out="$(_drain 200)"
  case "$_out" in
    *"DRAIN STALLED"*200m*) echo "  ok a 200m-old land NAMES the stall (the age is printed)"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ a 200m-old land did not name the stall: $_out"; FAIL=$((FAIL+1)) ;;
  esac
  _out="$(_drain 5 abc)"
  case "$_out" in
    *"drain alive"*|*"DRAIN STALLED"*) echo "  ok a NON-NUMERIC MERGE_STALL_MIN falls back to 180 and still decides"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ a non-numeric MERGE_STALL_MIN produced no verdict: $_out"; FAIL=$((FAIL+1)) ;;
  esac
  # ── THE DRAIN'S PROMISE IS VERIFIED, AND A STALL ESCALATES (agent-infra#2590) ────────────────
  # ⛔ THE DEFECT: the issue path closes on the PR path working, and a stall only printed a log line
  # — 8 of them on a live box at `lanes=0` with 9 un-owned and nothing landing for 3.4h, which read as
  # normal. These drives pin the three readings apart, and pin that the escalation SURVIVES the pass.
  rm -f "$DO/state/drain-stall"
  _out="$(_drain 200 180 0)"
  case "$_out" in
    *"DRAIN DEADLOCK"*"STARTED NO WORKER"*) echo "  ok a stalled drain that spawned NOTHING escalates as a DEADLOCK (the policy's promise failed)"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ a stall with 0 spawns did not escalate: $_out"; FAIL=$((FAIL+1)) ;;
  esac
  case "$_out" in
    *"issues stays CLOSED"*|*"issue path stays CLOSED"*) echo "  ok …and it does NOT reopen the issue path (owner ruling 2026-10-18 preserved)"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ the escalation lost the closed issue path: $_out"; FAIL=$((FAIL+1)) ;;
  esac
  if [ -s "$DO/state/drain-stall" ] && grep -q '^passes=1$' "$DO/state/drain-stall"; then
    echo "  ok …and the escalation is RECORDED (it outlives the pass, so the next cycle still knows)"; PASS=$((PASS+1))
  else
    echo "  ❌ the escalation left no artifact: $(cat "$DO/state/drain-stall" 2>/dev/null)"; FAIL=$((FAIL+1))
  fi
  _out="$(_drain 200 180 0)"
  grep -q '^passes=2$' "$DO/state/drain-stall" \
    && { echo "  ok …and a second stalled pass COUNTS itself (pass 2) rather than restarting at 1"; PASS=$((PASS+1)); } \
    || { echo "  ❌ the pass counter did not advance: $(cat "$DO/state/drain-stall" 2>/dev/null)"; FAIL=$((FAIL+1)); }
  # ⛔ ASK 2 OF #2929, AND THIS LEG FAILS ON THE UNFIXED BLOCK: a state dir with **NO `merged-*.done`
  # AT ALL** — a fresh cell, a box after state loss, any box that has never landed — beside un-owned
  # PRs. The gate used to SKIP on an empty answer, so the log stayed empty AND no artifact was written:
  # the dead-man's switch could not report the one state it most exists for. `_drain ''` creates no
  # marker at all, so removing the applied fix in the shipped block reddens HERE, by name.
  rm -f "$DO/state/drain-stall"
  _out="$(_drain '' 180 0)"
  # ⛔ THE LITERAL MADE THIS ARM UNREACHABLE (review P2, 2026-11-01). The shipped line is `no land
  # marker inside the ${_wbound}m window at all`, so the fragment `no land marker inside the window`
  # could never match it: the arm was DEAD, and had the STALLED shape ever been the one taken this leg
  # would have fallen to the `*)` arm below and reported "an unexpected verdict" on a correct tree —
  # a red on a green box, in the very leg added for #2929 ask 2. The window's own bound sits between
  # "the" and "window", so the pattern spans it. (The DEADLOCK arm is what `_drain '' 180 0` actually
  # produces, since spawns=0; this arm exists for the same empty answer WITH workers running.)
  case "$_out" in
    *"DRAIN DEADLOCK"*"STARTED NO WORKER"*) echo "  ok a box that has NEVER landed (no merged-*.done at all) escalates — the empty answer IS the stall (#2929 ask 2)"; PASS=$((PASS+1)) ;;
    *"DRAIN STALLED"*"no land marker inside the "*"m window at all"*) echo "  ok a markerless box names the empty answer as the stall (#2929 ask 2)"; PASS=$((PASS+1)) ;;
    "") echo "  ❌ a state dir with NO land marker produced NO line at all — the escalation is disabled by the exact condition it exists for (#2929): '$_out'"; FAIL=$((FAIL+1)) ;;
    *) echo "  ❌ a markerless box produced an unexpected verdict: $_out"; FAIL=$((FAIL+1)) ;;
  esac
  if [ -s "$DO/state/drain-stall" ] && grep -q '^passes=1$' "$DO/state/drain-stall"; then
    echo "  ok …and it WRITES the escalation record (state/drain-stall), so the next pass still knows"; PASS=$((PASS+1))
  else
    echo "  ❌ a markerless box left no escalation artifact (#2929 ask 2): $(cat "$DO/state/drain-stall" 2>/dev/null)"; FAIL=$((FAIL+1))
  fi
  # ⛔ THE SAME EMPTY ANSWER **WITH WORKERS RUNNING** takes the OTHER stall arm, and until this leg
  # existed nothing in the suite could reach it: `_drain '' <min> 0` always lands on DEADLOCK, so the
  # STALLED-with-a-synthesised-age arm was only ever covered by a hand-run. Driven here so the
  # synthesised age, its "at least" label and the window it is derived from are all pinned.
  rm -f "$DO/state/drain-stall"
  _out="$(_drain '' 180 2)"
  case "$_out" in
    *"DRAIN STALLED"*"no land marker inside the "*"m window at all"*) echo "  ok a markerless box WITH workers running escalates as STALLED and says the age is only a floor (#2929 ask 2)"; PASS=$((PASS+1)) ;;
    *"drain alive"*) echo "  ❌ a markerless box reported 'drain alive' when workers ran — an empty answer is not an all-clear: $_out"; FAIL=$((FAIL+1)) ;;
    *) echo "  ❌ a markerless box with 2 spawns produced an unexpected verdict: $_out"; FAIL=$((FAIL+1)) ;;
  esac
  if grep -q '^agesrc=synth$' "$DO/state/drain-stall" 2>/dev/null; then
    echo "  ok …and the record carries agesrc=synth, so the status token can print the bound as '>='"; PASS=$((PASS+1))
  else
    echo "  ❌ a synthesised age was not recorded as such: $(cat "$DO/state/drain-stall" 2>/dev/null)"; FAIL=$((FAIL+1))
  fi
  # ⛔ AN UNSEARCHABLE STATE DIR IS NOT A MEASURED ABSENCE (review P2, #3181). `find` on a missing or
  # unreadable `state/` returns the SAME empty answer as "nothing landed", so the line would report a
  # fact about this box's markers that it never read. Driven by removing the dir, so `find` cannot run.
  # The ESCALATION must still be taken (#2929's ruling: an absence is unmeasurable in both directions
  # after a state loss, so silence is the wrong side) — only the CLAIM narrows.
  rm -f "$DO/state/drain-stall"
  rmdir "$DO/state" 2>/dev/null || true
  _out="$(_drain '' 180 2)"
  mkdir -p "$DO/state"
  case "$_out" in
    *"no land marker inside"*) echo "  ❌ an UNSEARCHABLE state dir was reported as a MEASURED absence: $_out"; FAIL=$((FAIL+1)) ;;
    *"could not be searched"*) echo "  ok an UNSEARCHABLE state dir says the absence was not measured, instead of asserting one"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ an unsearchable state dir produced an unexpected verdict: $_out"; FAIL=$((FAIL+1)) ;;
  esac
  case "$_out" in
    *"DRAIN STALLED"*) echo "  ok …and the escalation is STILL taken (an unmeasurable absence must not silence it, #2929)"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ an unsearchable state dir SILENCED the escalation: $_out"; FAIL=$((FAIL+1)) ;;
  esac
  # ⛔ THE SYNTHESISED AGE MUST NOT DISAGREE WITH THE WINDOW THAT WAS SEARCHED (fresh-context review,
  # 2026-11-02). `mp_recent_land` refuses a `0` bound (`find -mmin -0` matches nothing, so it falls
  # back to 180x2 = 360m) and this block's copy of the knob had no such clamp: an empty answer then
  # printed `no PR merged in 0m … the 0m window`, i.e. a claim about a window the FUNCTION searched
  # at 360m — the age the empty answer supports is 360m. Driven with the knob at 0.
  _out="$(_drain '' 180 2 0 0)"
  case "$_out" in
    *"no PR merged in 360m"*) echo "  ok MERGE_PRIORITY_MAX_AGE_MIN=0 is clamped to 180 like the reader's own bound (the age names 360m, not 0m)"; PASS=$((PASS+1)) ;;
    *"no PR merged in 0m"*|*"the 0m window"*) echo "  ❌ MERGE_PRIORITY_MAX_AGE_MIN=0 printed an age of 0m for a window searched at 360m: $_out"; FAIL=$((FAIL+1)) ;;
    *) echo "  ❌ MERGE_PRIORITY_MAX_AGE_MIN=0 produced an unexpected verdict: $_out"; FAIL=$((FAIL+1)) ;;
  esac
  # ...and a magnitude that OVERFLOWS `_wmin * 2` makes `_wbound` NEGATIVE, so the synthesised age is
  # printed as `no PR merged in -2m` and recorded as `age=-2` — an age the empty answer cannot support
  # (and a nonsense a reader cannot tell from a clock fault).
  _out="$(_drain '' 180 2 0 9223372036854775807)"
  case "$_out" in
    *"in -2m"*|*"in -1m"*|*"in -0m"*) echo "  ❌ an OVERFLOWED window bound printed a NEGATIVE age: $_out"; FAIL=$((FAIL+1)) ;;
    *"no PR merged in 360m"*) echo "  ok an OVERFLOWED window bound falls back to the default instead of printing a negative age"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ an overflowed window bound produced an unexpected verdict: $_out"; FAIL=$((FAIL+1)) ;;
  esac
  _out="$(_drain 5 180 0 0 0)"
  case "$_out" in
    *"drain alive"*) echo "  ok …and a FRESH land is still 'drain alive' with the knob at 0 (polarity unchanged)"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ a fresh land with MERGE_PRIORITY_MAX_AGE_MIN=0 did not read 'drain alive': $_out"; FAIL=$((FAIL+1)) ;;
  esac
  _out="$(_drain 200 180 4)"
  case "$_out" in
    *"DRAIN STALLED"*"spawned 4 worker(s)"*) echo "  ok a stall that DID spawn workers names them (a LAND problem, not an idle one)"; PASS=$((PASS+1)) ;;
    *"DRAIN DEADLOCK"*) echo "  ❌ a stall with 4 spawns was reported as a deadlock: $_out"; FAIL=$((FAIL+1)) ;;
    *) echo "  ❌ a stall with 4 spawns lost the spawn count: $_out"; FAIL=$((FAIL+1)) ;;
  esac
  case "$_out" in
    *"UNMEASURED"*) echo "  ❌ a MEASURED 4 spawns was rendered UNMEASURED: $_out"; FAIL=$((FAIL+1)) ;;
    *) echo "  ok …and a measured count is never rendered as UNMEASURED"; PASS=$((PASS+1)) ;;
  esac
  # An UNMEASURED spawn count must not manufacture a deadlock claim — a claim from no measurement.
  _out="$(_drain 200 180 '')"
  case "$_out" in
    *"DRAIN DEADLOCK"*) echo "  ❌ an UNMEASURED spawn count produced a deadlock claim: $_out"; FAIL=$((FAIL+1)) ;;
    *"UNMEASURED"*) echo "  ok an unreadable spawn count says UNMEASURED and claims no deadlock"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ an unreadable spawn count produced no verdict: $_out"; FAIL=$((FAIL+1)) ;;
  esac
  # ⛔ THE LAND POPULATION IS NOT "THE QUEUE" (MEASURED 2026-10-23). `state/merged-*.done` is written by
  # merge-one.sh ONLY, i.e. by THIS box's own merge workers, so the age says "when did this box last
  # land" — not "when did the queue last move". On a live box 7 PRs merged in 69 minutes while this
  # line printed "no PR merged in 264m", because a PEER box held the landing claims. An escalation that
  # names a land/capacity problem on a box that is merely not the lander is one an operator ignores.
  _out="$(_drain 200 180 0 'no arm: no red check in this class is in this repo')"
  case "$_out" in
    *"THIS box's own merge-one successes only"*) echo "  ok the stall NAMES its land population (a peer box's merges are invisible here)"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ the stall presented this box's land age as the queue's: $_out"; FAIL=$((FAIL+1)) ;;
  esac
  case "$_out" in
    *'dominant named wait: "no arm: no red check in this class is in this repo"'*) echo "  ok …and it quotes the dominant NAMED wait the ledger already held (the reason nothing spawned)"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ the deadlock did not quote the pass's own dominant wait: $_out"; FAIL=$((FAIL+1)) ;;
  esac
  # No named wait -> no empty quote (an invented citation is worse than none).
  _out="$(_drain 200 180 0 '')"
  case "$_out" in
    *'dominant named wait'*) echo "  ❌ an ABSENT wait reason was rendered as a quote: $_out"; FAIL=$((FAIL+1)) ;;
    *"THIS box's own merge-one successes only"*) echo "  ok …while an absent wait reason is left out (no invented quote)"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ the stall lost its population note with no wait reason: $_out"; FAIL=$((FAIL+1)) ;;
  esac
  # A LAND CLEARS IT. A marker that outlives its condition is the stale-flag class this harness hunts.
  _out="$(_drain 5 180 0)"
  if [ -e "$DO/state/drain-stall" ]; then
    echo "  ❌ a fresh land left the escalation marker behind (a stale flag): $(cat "$DO/state/drain-stall")"; FAIL=$((FAIL+1))
  else
    echo "  ok a fresh land CLEARS the escalation marker"; PASS=$((PASS+1))
  fi
  # …and the status-line token reads that marker, so the stall cannot be silent.
  _tk() { ( set -u; O="$DO"; . "$TMP/drain_helpers.sh"; . "$TMP/dt.sh"; drain_stall_token ); }
  # ⛔ THE LABEL HELPER IS EXTRACTED WITH THE TOKEN (review c-1). The token calls
  # `drain_stall_label`; a suite that extracted only the token would get a 127 inside the command
  # substitution, an EMPTY label, and the `UNMEASURED` fallback would keep every assertion below
  # green while the shipped label was broken — the same unextracted-helper trap `spawns_since` has
  # in pr-dispatch.test.sh.
  { sed -n '/^drain_stall_token() {/,/^}/p' "$ORCH"; sed -n '/^drain_stall_label() {/,/^}/p' "$ORCH"; } > "$TMP/dt.sh"
  grep -qF 'drain_stall_label() {' "$TMP/dt.sh" \
    || { echo "  ❌ drain_stall_label() is missing — the token cannot derive its label"; FAIL=$((FAIL+1)); }
  if [ -s "$TMP/dt.sh" ]; then
    _g="$(_tk)"; [ -z "$_g" ] \
      && { echo "  ok no marker -> the status line carries NO drain token"; PASS=$((PASS+1)); } \
      || { echo "  ❌ a deleted marker still produced a token: $_g"; FAIL=$((FAIL+1)); }
    printf 'at=%s\npasses=3\nage=240\nunowned=9\nspawns=0\nacts=2\n' "$(date +%s)" > "$DO/state/drain-stall"
    _g="$(_tk)"
    case "$_g" in
      *"drain=DEADLOCK(passes=3"*"no_land=240m"*"spawns=0"*) echo "  ok the cycle status line carries the escalation (passes, land age, spawns)"; PASS=$((PASS+1)) ;;
      *) echo "  ❌ the status token lost its evidence: '$_g'"; FAIL=$((FAIL+1)) ;;
    esac
    # ⛔ A SYNTHESISED AGE MUST NOT RENDER AS A MEASUREMENT (review P2, #3181). `agesrc=synth` is the
    # ONLY thing that makes the token print `>=`, and until this leg nothing drove that rendering: an
    # inverted or misspelled guard in `drain_stall_token` left the whole suite green while the status
    # line — the one line every reader parses — presented a window's lower BOUND as "when this box last
    # landed". That is the exact claim `agesrc` exists to prevent. A record with NO `agesrc` field (the
    # leg above, and every marker written before this change) must keep rendering measured.
    printf 'at=%s\npasses=3\nage=360\nagesrc=synth\nunowned=9\nspawns=0\nacts=2\n' "$(date +%s)" > "$DO/state/drain-stall"
    _g="$(_tk)"
    case "$_g" in
      *"no_land=>=360m"*) echo "  ok a SYNTHESISED age prints as a bound (no_land=>=360m)"; PASS=$((PASS+1)) ;;
      *"no_land=360m"*) echo "  ❌ a synthesised age was printed as a MEASUREMENT: '$_g'"; FAIL=$((FAIL+1)) ;;
      *) echo "  ❌ the token lost the synthesised age: '$_g'"; FAIL=$((FAIL+1)) ;;
    esac
    # …and a MEASURED age keeps the exact `no_land=<age>m` shape every existing reader parses.
    printf 'at=%s\npasses=3\nage=360\nagesrc=measured\nunowned=9\nspawns=0\nacts=2\n' "$(date +%s)" > "$DO/state/drain-stall"
    _g="$(_tk)"
    case "$_g" in
      *"no_land=>="*) echo "  ❌ a MEASURED age was printed as a bound: '$_g'"; FAIL=$((FAIL+1)) ;;
      *"no_land=360m"*) echo "  ok a MEASURED age keeps the exact no_land=<age>m shape (no '>=')"; PASS=$((PASS+1)) ;;
      *) echo "  ❌ the token lost the measured age: '$_g'"; FAIL=$((FAIL+1)) ;;
    esac
    # ⛔ AN UNMEASURED AGE IS NOT A SMALLER BOUND (fresh-context review of #3181, 2026-11-02, P2).
    # `agesrc=unmeasured` is written when `state/` could not be SEARCHED — no marker search happened, so
    # the number in `age=` is the window that could not be searched, not a reading and not a floor. The
    # token must print `?`. Without this leg the provenance fell through the `synth|measured` pair into
    # the default arm and rendered the unsearched window as a measured age — a claim about this box that
    # nothing took, on the one line every reader parses.
    printf 'at=%s\npasses=3\nage=360\nagesrc=unmeasured\nunowned=9\nspawns=0\nacts=2\n' "$(date +%s)" > "$DO/state/drain-stall"
    _g="$(_tk)"
    case "$_g" in
      *"no_land=?"*) echo "  ok an UNMEASURED age prints as '?', not as a number and not as a bound"; PASS=$((PASS+1)) ;;
      *"no_land=>"*) echo "  ❌ an UNMEASURED age was printed as a BOUND (nothing was searched): '$_g'"; FAIL=$((FAIL+1)) ;;
      *"no_land=360m"*) echo "  ❌ an UNMEASURED age was printed as a MEASUREMENT: '$_g'"; FAIL=$((FAIL+1)) ;;
      *) echo "  ❌ the token lost the unmeasured reading: '$_g'"; FAIL=$((FAIL+1)) ;;
    esac
    # ⛔ THE LABEL IS THE MARKER'S OWN MEASUREMENT, NOT ITS EXISTENCE (review c-1, P1). BOTH stall arms
    # write this file: the DEADLOCK arm records `spawns=0`, and the STALLED arm records the workers it
    # DID start. A token keyed on the file existing printed `drain=DEADLOCK(…,spawns=4)` over a pass that
    # started four workers — the claim-without-a-measurement class this change deletes, on the one line
    # every reader parses.
    printf 'at=%s\npasses=4\nage=240\nunowned=9\nspawns=4\nacts=2\n' "$(date +%s)" > "$DO/state/drain-stall"
    _g="$(_tk)"
    case "$_g" in
      *"drain=DEADLOCK"*) echo "  ❌ a marker recording 4 spawned workers was reported as a DEADLOCK: '$_g'"; FAIL=$((FAIL+1)) ;;
      *"drain=STALLED("*"spawns=4"*) echo "  ok a marker recording spawned workers reads STALLED, never DEADLOCK"; PASS=$((PASS+1)) ;;
      *) echo "  ❌ the token lost the spawns>0 reading: '$_g'"; FAIL=$((FAIL+1)) ;;
    esac
    # …and an UNREADABLE count is neither a deadlock nor a stall: it is unmeasured.
    printf 'at=%s\npasses=5\nage=240\nunowned=9\nspawns=UNMEASURED\nacts=2\n' "$(date +%s)" > "$DO/state/drain-stall"
    _g="$(_tk)"
    case "$_g" in
      *"drain=DEADLOCK"*) echo "  ❌ an UNMEASURED spawn count produced a DEADLOCK label: '$_g'"; FAIL=$((FAIL+1)) ;;
      *"drain=UNMEASURED("*) echo "  ok an unmeasurable marker reads UNMEASURED — a deadlock claim needs a measurement"; PASS=$((PASS+1)) ;;
      *) echo "  ❌ an unmeasurable marker produced no honest label: '$_g'"; FAIL=$((FAIL+1)) ;;
    esac
    # ⛔ ONE DEFINITION, TWO READERS: the cycle record's `drain=` field must go through the same helper,
    # or the status line and the durable record can disagree about what the box is in.
    wpin "the cycle record's drain= field is the SAME helper the status token reads" "$ORCH" '_cr_drain="$(drain_stall_label)"'
    wpin "…and a PR cycle with NO marker says 'draining', not an empty field" "$ORCH" '_cr_drain="draining"'
    # ⛔ A LAND NEWER THAN THE MARKER CLEARS IT, and the token must not need the writer to remember.
    # ⛔ THE MARKER IS STAMPED IN THE PAST, ON PURPOSE. The real ordering is "pass N writes the marker
    # at T, a later pass lands a PR at T+n" — so the land is STRICTLY newer. Stamping both `at` and the
    # land in the same wall-clock second made this drive a coin flip on a strict `-gt` (measured: it
    # failed on a same-second run), and the shipped comparison is deliberately strict: a land at the
    # exact second the marker was written cannot be shown to postdate it, and an escalation that
    # survives one extra pass is fail-closed, while deleting on an unprovable land is fail-open.
    : > "$DO/state/merged-8888.done"
    printf 'at=%s\npasses=3\nage=240\nunowned=9\nspawns=0\nacts=2\n' "$(( $(date +%s) - 5 ))" > "$DO/state/drain-stall"
    _g="$(_tk)"
    if [ -z "$_g" ] && [ ! -e "$DO/state/drain-stall" ]; then
      echo "  ok a land newer than the marker deletes it (self-healing, not a stale flag)"; PASS=$((PASS+1))
    else
      echo "  ❌ a land did not clear the escalation: token='$_g' marker=$([ -e "$DO/state/drain-stall" ] && echo present || echo gone)"; FAIL=$((FAIL+1))
    fi
    rm -f "$DO/state/merged-8888.done" "$DO/state/drain-stall"
  else
    echo "  ❌ drain_stall_token() is missing — the escalation can be silent again"; FAIL=$((FAIL+1))
  fi
  # ── THE TOKEN DERIVES ITS LABEL, SO THE LOG AND THE ARTIFACT AGREE (review 3-P2) ─────────────
  # `_esc` hard-coded "carries drain=DEADLOCK" in BOTH stall arms, so a STALLED pass (spawns=4)
  # promised a DEADLOCK token that `drain_stall_label` would never print. Pin the derivation, not a
  # hard-coded token: the log line must interpolate the label the status token reads.
  wpin "the escalation names the label its own marker yields (never a hard-coded DEADLOCK)" "$ORCH" \
       '_escl="$(drain_stall_label)"'
  if grep -qF 'carries drain=DEADLOCK until a PR lands' "$ORCH"; then
    echo "  ❌ a hard-coded drain=DEADLOCK survives in the escalation — the STALLED arm would name a token that is not there"; FAIL=$((FAIL+1))
  else
    echo "  ok the escalation interpolates the derived label (no hard-coded DEADLOCK)"; PASS=$((PASS+1))
  fi
  # ── AN UNMEASURED SPAWN COUNT CARRIES NO POSITIVE DIAGNOSIS (review 2-P2) ──────────────────
  # "the workers run and nothing lands" is a claim ABOUT SPAWNS. On an UNMEASURED count the STALLED
  # arm must not print it — that is the claim-without-a-measurement defect sign-reversed.
  _u="$(_drain 200 180 '')"   # PRDISP_SPAWNS set-but-empty => UNMEASURED
  case "$_u" in
    *"the workers run"*) echo "  ❌ an UNMEASURED spawn count still asserted 'the workers run': $_u"; FAIL=$((FAIL+1)) ;;
    *"cannot say whether any worker was started"*) echo "  ok an UNMEASURED count says so instead of asserting the workers run"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ the UNMEASURED stall arm produced no honest tail: $_u"; FAIL=$((FAIL+1)) ;;
  esac
  # …while a MEASURED positive still gets the land-problem diagnosis.
  _p="$(_drain 200 180 4)"
  case "$_p" in
    *"the workers run and nothing lands"*) echo "  ok a MEASURED positive count keeps the land-problem diagnosis"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ a measured positive count lost its land-problem diagnosis: $_p"; FAIL=$((FAIL+1)) ;;
  esac
  # ── THE MARKER CANNOT OUTLIVE THE DRAIN (review 1-P1, the stale-flag class) ────────────────
  # The whole drain-health block is gated on `LO_CHOICE=pr`, so its "drain alive" clear never runs
  # once the last un-owned PR is merged by a PEER box: `drain_stall_token` kept printing
  # `drain=DEADLOCK(passes=7,unowned=9,…)` forever — a false deadlock, and a false deadlock is how an
  # operator learns to ignore a real one. DRIVEN, not pinned: the block is extracted by its markers.
  _CLEAR_BLOCK="$(sed -n '/^ *# \[drain-clear:begin\]/,/^ *# \[drain-clear:end\]/p' "$ORCH")"
  if grep -q 'drain-stall' <<<"$_CLEAR_BLOCK"; then
    echo "  ok the drain-clear block was extracted from the controller"; PASS=$((PASS+1))
  else
    echo "  ❌ could not extract the drain-clear block (markers moved?) — the marker can go stale again"; FAIL=$((FAIL+1))
  fi
  _clearcase() { # _clearcase <UPN_WORK>  -> 'gone' | 'present'
    ( set -u
      O="$DO"; mkdir -p "$DO/state"
      printf 'at=%s\npasses=7\nage=240\nunowned=9\nspawns=0\nacts=2\n' "$(date +%s)" > "$DO/state/drain-stall"
      UPN_WORK="$1"
      eval "$_CLEAR_BLOCK"
      [ -e "$DO/state/drain-stall" ] && echo present || echo gone )
  }
  _c="$(_clearcase 0)";  [ "$_c" = "gone" ] \
    && { echo "  ok a measured ZERO un-owned PRs clears the escalation marker (no false DEADLOCK survives the drain)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ a measured zero un-owned PR left the marker behind — the status line keeps lying: $_c"; FAIL=$((FAIL+1)); }
  _c="$(_clearcase 9)";  [ "$_c" = "present" ] \
    && { echo "  ok un-owned PRs REMAIN => the marker is kept (the drain is still stalled)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ a still-stalled drain lost its marker: $_c"; FAIL=$((FAIL+1)); }
  # ⛔ FAIL-CLOSED: an UNREADABLE count is not "no un-owned PRs" and must never clear the escalation.
  _c="$(_clearcase '?')"; [ "$_c" = "present" ] \
    && { echo "  ok an UNREADABLE un-owned count does NOT clear the marker (fail-closed, not fail-open)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ an unreadable un-owned count cleared the escalation — a fail-open clear: $_c"; FAIL=$((FAIL+1)); }
  rm -f "$DO/state/drain-stall"
  # ── REPO-WIDE MERGE OBSERVATION (agent-infra#4650 / #2917) ──────────────────────────────────
  # `mp_recent_land` reads only this box's merge-one markers; a cloud T3 merge, an admin merge, a
  # peer box, or a gate-authority merge writes none, so the drain falsely read STALLED on a landing
  # repo (the Dec 31 192m incident on a MAX_LANES=0 controller). These legs DRIVE the shipped block
  # against a stub `gh` — no network, and every positive leg FAILS on the pre-fix controller.
  RGH="$TMP/rgh"; mkdir -p "$RGH"
  cat > "$RGH/gh" <<'GHSTUB'
#!/bin/bash
d="${GH_DIR:?}"
n=1; [ -f "$d/count" ] && n=$(( $(cat "$d/count") + 1 ))
printf '%s' "$n" > "$d/count"
printf '%s\n' "$*" >> "$d/args"
rcf=""; [ -f "$d/page$n.rc" ] && rcf="$d/page$n.rc"; [ -z "$rcf" ] && [ -f "$d/page.rc" ] && rcf="$d/page.rc"
rc=0; [ -n "$rcf" ] && rc="$(cat "$rcf")"
errf=""; [ -f "$d/page$n.err" ] && errf="$d/page$n.err"; [ -z "$errf" ] && [ -f "$d/page.err" ] && errf="$d/page.err"
[ -n "$errf" ] && cat "$errf" >&2
if [ -f "$d/page$n" ]; then cat "$d/page$n"; elif [ -f "$d/page" ]; then cat "$d/page"; fi
exit "$rc"
GHSTUB
  chmod +x "$RGH/gh"
  RD="$TMP/rdrainO"
  _rfix() { rm -rf "$TMP/rghd"; mkdir -p "$TMP/rghd"; }
  _rstat() { printf 'HTTP/2.0 %s\nX-Ratelimit-Remaining: 4000\n\n' "${1:-200 OK}"; }
  _rrow() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4"; }
  _ep() { echo $(( $(date +%s) - $1 * 60 )); }
  _rcalls() { cat "$TMP/rghd/count" 2>/dev/null || echo 0; }
  _rdrain() { # _rdrain <marker-age-min|''> [extra env via caller]
    ( set -u
      O="$RD"; LOG="$TMP/rdrain.log"; : > "$LOG"
      UPN_WORK=3; PRDISP_ACTS=3; PRDISP_SPAWNS=2
      MAX_LANES=0; MERGE_STALL_MIN=180; MERGE_PRIORITY_MAX_AGE_MIN=180
      OR="daniel-ospina/tortoise"; GH_DIR="$TMP/rghd"
      PATH="$RGH:$PATH"; export GH_DIR OR PATH
      . "$TMP/drain_helpers.sh"
      gh_bounded() { gh "$@"; }
      pl_streak_reset() { [ -n "${RESETLOG:-}" ] && printf 'reset\n' >> "$RESETLOG"; return 0; }
      mkdir -p "$RD/state"
      rm -f "$RD"/state/merged-*.done
      if [ -n "${1:-}" ]; then
        : > "$RD/state/merged-7777.done"
        python3 - "$1" "$RD/state/merged-7777.done" <<'PYEOF'
import os, sys, time
t = time.time() - int(sys.argv[1]) * 60
os.utime(sys.argv[2], (t, t))
PYEOF
      fi
      eval "$_DRAIN_BLOCK"
      cat "$LOG" )
  }
  _rprobe() { ( set -u; O="$RD"; OR="daniel-ospina/tortoise"; GH_DIR="$TMP/rghd"; PATH="$RGH:$PATH"; export GH_DIR OR PATH; . "$TMP/drain_helpers.sh"; gh_bounded(){ gh "$@"; }; repo_recent_land "$@" ) }
  _tkrd() { ( set -u; O="$RD"; OR="daniel-ospina/tortoise"; GH_DIR="$TMP/rghd"; PATH="$RGH:$PATH"; export GH_DIR OR PATH; . "$TMP/drain_helpers.sh"; . "$TMP/dt.sh"; gh_bounded(){ gh "$@"; }; drain_stall_token ) }
  _rcap() { ( set -u; O="$RD"; OR="daniel-ospina/tortoise"; GH_DIR="$TMP/rghd"; PATH="$RGH:$PATH"; export GH_DIR OR PATH; . "$TMP/drain_helpers.sh"; gh_bounded(){ gh "$@"; }; mp_recent_land(){ if [ -n "${LM_AGE:-}" ]; then echo $(( $(date +%s) - LM_AGE * 60 )); else printf ''; fi; }; eval "$_CAPB"; printf '%s' "${LAND_EPOCH:-}" ) }
  # (1) A fresh local marker still answers; no repo probe is spent on the API.
  _rfix; rm -rf "$RD"; mkdir -p "$RD/state"
  { _rstat; _rrow 14091 main "$(_ep 5)" "$(_ep 5)"; } > "$TMP/rghd/page"
  _o="$(_rdrain 5)"
  case "$_o" in *"drain alive"*"last land"*) echo "  ok a fresh local marker keeps the local drain-alive path"; PASS=$((PASS+1)) ;; *) echo "  ❌ fresh local marker: $_o"; FAIL=$((FAIL+1)) ;; esac
  [ "$(_rcalls)" = "0" ] && { echo "  ok a fresh local marker costs NO repo-merge API call (budget discipline)"; PASS=$((PASS+1)); } || { echo "  ❌ fresh local marker still called gh ($(_rcalls) call(s))"; FAIL=$((FAIL+1)); }
  rm -f "$TMP/reset.log"
  # (2) THE INCIDENT: a stale-but-present 192m marker (inside the 360m scan) + a 5m main merge.
  _rfix; rm -rf "$RD"; mkdir -p "$RD/state"
  printf 'at=%s\npasses=2\nage=192\nagesrc=measured\nunowned=3\nspawns=2\nacts=4\n' "$(( $(date +%s) - 200 ))" > "$RD/state/drain-stall"
  { _rstat; _rrow 17960 main "$(_ep 5)" "$(_ep 1)"; } > "$TMP/rghd/page"
  _o="$(RESETLOG="$TMP/reset.log" PL_MOD=1 _rdrain 192)"
  case "$_o" in *"drain alive"*"repo-wide merge #17960"*) echo "  ok stale-but-present 192m marker + recent main merge => drain alive (the 192m incident)"; PASS=$((PASS+1)) ;; *) echo "  ❌ 192m incident did not clear: $_o"; FAIL=$((FAIL+1)) ;; esac
  [ ! -e "$RD/state/drain-stall" ] && { echo "  ok the repo-wide merge CLEARS the sticky drain-stall marker"; PASS=$((PASS+1)); } || { echo "  ❌ sticky drain-stall marker survived a repo-wide merge"; FAIL=$((FAIL+1)); }
  grep -q 'reset' "$TMP/reset.log" 2>/dev/null && { echo "  ok the repo-wide merge also resets the inert streak"; PASS=$((PASS+1)); } || { echo "  ❌ repo-wide merge did not reset the inert streak"; FAIL=$((FAIL+1)); }
  grep -q 'pulls?state=closed&base=main' "$TMP/rghd/args" && grep -q 'per_page=100' "$TMP/rghd/args" \
    && { echo "  ok the probe asks the closed-pulls endpoint filtered to base=main (bounded page)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ the probe did not query closed pulls on main: $(cat "$TMP/rghd/args" 2>/dev/null)"; FAIL=$((FAIL+1)); }
  # (3) NO local marker at all + a remote cloud/T3 merge (MAX_LANES=0 central controller).
  _rfix; rm -rf "$RD"; mkdir -p "$RD/state"
  { _rstat; _rrow 17949 main "$(_ep 10)" "$(_ep 2)"; } > "$TMP/rghd/page"
  _o="$(_rdrain '')"
  case "$_o" in *"drain alive"*"repo-wide merge #17949"*) echo "  ok no local marker + remote cloud/T3 merge (MAX_LANES=0) => drain alive"; PASS=$((PASS+1)) ;; *) echo "  ❌ remote cloud/T3 merge not observed: $_o"; FAIL=$((FAIL+1)) ;; esac
  # (4) A controller gate-authority / admin merge (no merge-one marker) is observed the same way.
  _rfix; rm -rf "$RD"; mkdir -p "$RD/state"
  { _rstat; _rrow 18075 main "$(_ep 3)" "$(_ep 1)"; } > "$TMP/rghd/page"
  _o="$(_rdrain 240)"
  case "$_o" in *"drain alive"*"repo-wide merge #18075"*) echo "  ok a gate-authority/admin merge with no marker is observed on main"; PASS=$((PASS+1)) ;; *) echo "  ❌ gate-authority merge not observed: $_o"; FAIL=$((FAIL+1)) ;; esac
  # (5) A GENUINE stall: readable probe proves no completed merge into main inside the window.
  _rfix; rm -rf "$RD"; mkdir -p "$RD/state"
  { _rstat; _rrow 17000 main "$(_ep 400)" "$(_ep 390)"; _rrow 17001 main '-' "$(_ep 380)"; } > "$TMP/rghd/page"
  _o="$(_rdrain 200)"
  case "$_o" in
    *"drain alive"*) echo "  ❌ a readable no-recent-merge probe was reported drain alive: $_o"; FAIL=$((FAIL+1)) ;;
    *"DRAIN STALLED"*"repo-wide merge check: no completed PR merge into main inside 180m, measured"*) echo "  ok a readable probe with NO recent merge keeps the genuine stall and says it was measured repo-wide"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ genuine stall lost its measured repo-wide note: $_o"; FAIL=$((FAIL+1)) ;;
  esac
  # (6) Empty local markers + readable no-recent-merge => genuine stall, not an all-clear.
  _rfix; rm -rf "$RD"; mkdir -p "$RD/state"
  { _rstat; _rrow 17000 main "$(_ep 400)" "$(_ep 390)"; } > "$TMP/rghd/page"
  _o="$(_rdrain '')"
  case "$_o" in
    *"drain alive"*) echo "  ❌ empty local markers + measured absence was reported alive: $_o"; FAIL=$((FAIL+1)) ;;
    *"DRAIN STALLED"*"measured"*) echo "  ok empty local markers + measured repo-wide absence stays a genuine stall"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ empty-marker genuine stall lost its measured note: $_o"; FAIL=$((FAIL+1)) ;;
  esac
  # (7) FAIL-CLOSED: an unreadable API must fabricate NEITHER a land NOR an absence.
  _rfix; rm -rf "$RD"; mkdir -p "$RD/state"
  printf 'HTTP/2.0 500 Internal Server Error\nContent-Type: application/json\n\n{"message":"boom"}\n' > "$TMP/rghd/page"
  echo 1 > "$TMP/rghd/page.rc"; echo 'gh: HTTP 500: boom' > "$TMP/rghd/page.err"
  _o="$(_rdrain 200)"
  case "$_o" in
    *"drain alive"*) echo "  ❌ an unreadable API fabricated a recent land: $_o"; FAIL=$((FAIL+1)) ;;
    *"DRAIN STALLED"*"repo-wide merge check UNMEASURED (http-500)"*) echo "  ok an unreadable API stays a fail-closed stall and names the read as UNMEASURED"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ unreadable API lost its UNMEASURED note: $_o"; FAIL=$((FAIL+1)) ;;
  esac
  # (8) A rate-limited read sets the deferral and the next probe does NOT hammer the API.
  _rfix; rm -rf "$RD"; mkdir -p "$RD/state"
  printf 'HTTP/2.0 429 Too Many Requests\nX-Ratelimit-Remaining: 0\nRetry-After: 120\n\n{"message":"rate limit"}\n' > "$TMP/rghd/page"
  echo 1 > "$TMP/rghd/page.rc"; echo 'gh: rate limit exceeded' > "$TMP/rghd/page.err"
  _o="$(REPO_MERGE_CACHE_S=0 _rdrain 200)"
  case "$_o" in
    *"DRAIN STALLED"*"UNMEASURED (rate-limited)"*) echo "  ok a rate-limited probe is UNMEASURED and names the limit"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ rate-limited probe was not classified: $_o"; FAIL=$((FAIL+1)) ;;
  esac
  _du="$(cat "$RD/state/repo-merge-defer-until" 2>/dev/null || echo '')"
  is_numz() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }
  if is_numz "$_du" && [ "$_du" -gt "$(date +%s)" ]; then
    echo "  ok the rate-limit deferral window was recorded"; PASS=$((PASS+1))
  else
    echo "  ❌ rate-limit deferral was not recorded: '$_du'"; FAIL=$((FAIL+1))
  fi
  { _rstat; _rrow 18999 main "$(_ep 1)" "$(_ep 1)"; } > "$TMP/rghd/page"; rm -f "$TMP/rghd/page.rc" "$TMP/rghd/page.err"
  _o="$(REPO_MERGE_CACHE_S=0 _rdrain 200)"
  case "$_o" in
    *"drain alive"*) echo "  ❌ a deferred probe called through and fabricated an alive reading: $_o"; FAIL=$((FAIL+1)) ;;
    *"UNMEASURED (deferred)"*) echo "  ok a deferred probe waits out the window instead of hammering"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ deferred probe did not name its deferral: $_o"; FAIL=$((FAIL+1)) ;;
  esac
  [ "$(_rcalls)" = "1" ] && { echo "  ok the deferred cycle issued NO second gh call"; PASS=$((PASS+1)); } || { echo "  ❌ the deferred cycle called gh again ($(_rcalls) total)"; FAIL=$((FAIL+1)); }
  # (9) A FUTURE merged_at OR updated_at is refused and fails closed as UNMEASURED — neither a
  # fabricated land nor a fabricated measured absence. Driven directly against the probe so a
  # drain-side clamp cannot mask the refusal, and on the drain so the note reaches the operator.
  _rfix; rm -rf "$RD"; mkdir -p "$RD/state"; rm -f "$RD/state/repo-merge-defer-until"
  _fu=$(( $(date +%s) + 3600 ))
  { _rstat; _rrow 18000 main "$_fu" "$_fu"; } > "$TMP/rghd/page"
  _rp="$(REPO_MERGE_CACHE_S=0 _rprobe 180)"
  case "$_rp" in
    unmeasured*clock-future*) echo "  ok a future merged_at is refused and reported UNMEASURED (never a land or a measured absence)"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ future merged_at did not fail closed as unmeasured: $_rp"; FAIL=$((FAIL+1)) ;;
  esac
  _rfix; rm -rf "$RD/state/repo-merge-cache"
  { _rstat; _rrow 18001 main '-' "$_fu"; } > "$TMP/rghd/page"
  _rp="$(REPO_MERGE_CACHE_S=0 _rprobe 180)"
  case "$_rp" in
    unmeasured*clock-future*) echo "  ok a future updated_at alone also fails closed as UNMEASURED"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ future updated_at did not fail closed as unmeasured: $_rp"; FAIL=$((FAIL+1)) ;;
  esac
  _rfix; rm -rf "$RD/state/repo-merge-cache"
  { _rstat; _rrow 18002 main "$_fu" "$(_ep 5)"; } > "$TMP/rghd/page"
  _rp="$(REPO_MERGE_CACHE_S=0 _rprobe 180)"
  case "$_rp" in
    unmeasured*clock-future*) echo "  ok a future merged_at ALONE (past updated_at) isolates and refuses the merge timestamp"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ future merged_at alone was not refused: $_rp"; FAIL=$((FAIL+1)) ;;
  esac
  _rfix; rm -rf "$RD"; mkdir -p "$RD/state"
  { _rstat; _rrow 18002 main "$_fu" "$(_ep 5)"; } > "$TMP/rghd/page"
  _o="$(REPO_MERGE_CACHE_S=0 _rdrain 200)"
  case "$_o" in
    *"drain alive"*) echo "  ❌ a future merged_at was treated as a fresh land: $_o"; FAIL=$((FAIL+1)) ;;
    *"DRAIN STALLED"*"repo-wide merge check UNMEASURED (clock-future)"*) echo "  ok a future timestamp stays a fail-closed stall naming UNMEASURED (clock-future)"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ future timestamp produced no UNMEASURED verdict: $_o"; FAIL=$((FAIL+1)) ;;
  esac
  # (10) PAGINATION: page 1 (100 unmerged rows) cannot prove absence, so page 2 is read.
  _rfix; rm -rf "$RD"; mkdir -p "$RD/state"
  python3 - "$TMP/rghd/page1" "$(date +%s)" <<'PYEOF'
import sys
now = int(sys.argv[2])
with open(sys.argv[1], 'w') as f:
    f.write('HTTP/2.0 200 OK\nX-Ratelimit-Remaining: 4000\n\n')
    for i in range(100):
        f.write("%d\tmain\t-\t%d\n" % (20000 + i, now - 60))
PYEOF
  { _rstat; _rrow 18999 main "$(_ep 1)" "$(_ep 1)"; } > "$TMP/rghd/page2"
  _o="$(_rdrain 200)"
  case "$_o" in *"drain alive"*"repo-wide merge #18999"*) echo "  ok a full page without proof continues to page 2 and finds the merge"; PASS=$((PASS+1)) ;; *) echo "  ❌ pagination did not reach page 2: $_o"; FAIL=$((FAIL+1)) ;; esac
  [ "$(_rcalls)" = "2" ] && grep -q 'page=2' "$TMP/rghd/args" \
    && { echo "  ok the bounded pagination issued exactly 2 reads and requested page=2"; PASS=$((PASS+1)); } \
    || { echo "  ❌ expected 2 reads with page=2, got $(_rcalls): $(cat "$TMP/rghd/args" 2>/dev/null)"; FAIL=$((FAIL+1)); }
  # (11) PAGE CAP without proof is UNMEASURED, never "none" and never a fabricated land.
  _rfix; rm -rf "$RD"; mkdir -p "$RD/state"
  python3 - "$TMP/rghd/page" "$(date +%s)" <<'PYEOF'
import sys
now = int(sys.argv[2])
with open(sys.argv[1], 'w') as f:
    f.write('HTTP/2.0 200 OK\nX-Ratelimit-Remaining: 4000\n\n')
    for i in range(100):
        f.write("%d\tmain\t-\t%d\n" % (20000 + i, now - 60))
PYEOF
  _o="$(REPO_MERGE_MAX_PAGES=1 REPO_MERGE_CACHE_S=0 _rdrain 200)"
  case "$_o" in
    *"drain alive"*) echo "  ❌ a page-cap answer fabricated a land: $_o"; FAIL=$((FAIL+1)) ;;
    *"DRAIN STALLED"*"UNMEASURED (page-cap)"*) echo "  ok hitting the page cap without proof is UNMEASURED (never 'none')"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ page cap was not reported UNMEASURED: $_o"; FAIL=$((FAIL+1)) ;;
  esac
  # (12) THE GLOBAL-NEWEST PROOF stops after ONE page even when the page is full.
  _rfix; rm -rf "$RD"; mkdir -p "$RD/state"
  python3 - "$TMP/rghd/page" "$(date +%s)" <<'PYEOF'
import sys
now = int(sys.argv[2])
with open(sys.argv[1], 'w') as f:
    f.write('HTTP/2.0 200 OK\nX-Ratelimit-Remaining: 4000\n\n')
    f.write("18998\tmain\t%d\t%d\n" % (now - 30 * 60, now - 30 * 60))
    for i in range(99):
        f.write("%d\tmain\t-\t%d\n" % (20000 + i, now - 60 * 60))
PYEOF
  _o="$(_rdrain 200)"
  case "$_o" in *"drain alive"*"repo-wide merge #18998"*) echo "  ok a merge newer than the page's oldest updated_at proves global newest"; PASS=$((PASS+1)) ;; *) echo "  ❌ global-newest proof missed the merge: $_o"; FAIL=$((FAIL+1)) ;; esac
  [ "$(_rcalls)" = "1" ] && { echo "  ok global-newest proof stopped after ONE page"; PASS=$((PASS+1)); } || { echo "  ❌ global-newest proof made $(_rcalls) reads"; FAIL=$((FAIL+1)); }
  # (13) CACHE: a second reader inside the TTL spends no second API call.
  _rfix; rm -rf "$RD"; mkdir -p "$RD/state"
  { _rstat; _rrow 17960 main "$(_ep 5)" "$(_ep 5)"; } > "$TMP/rghd/page"
  _o="$(_rdrain 192)"
  { _rstat; _rrow 18999 main "$(_ep 1)" "$(_ep 1)"; } > "$TMP/rghd/page"
  _o2="$(_rdrain 192)"
  case "$_o" in *"#17960"*) : ;; *) echo "  ❌ cache leg first read failed: $_o"; FAIL=$((FAIL+1)) ;; esac
  case "$_o2" in *"#17960"*) : ;; *) echo "  ❌ cache leg second read did not reuse the cached answer: $_o2"; FAIL=$((FAIL+1)) ;; esac
  [ "$(_rcalls)" = "1" ] && { echo "  ok two readers inside the TTL made ONE gh call (cached answer reused)"; PASS=$((PASS+1)); } || { echo "  ❌ cache did not hold: $(_rcalls) calls"; FAIL=$((FAIL+1)); }
  # (14) A cached `none` for a NARROW window must refetch for a WIDER one (absence honesty).
  _rfix; rm -rf "$RD"; mkdir -p "$RD/state"
  { _rstat; _rrow 17000 main "$(_ep 300)" "$(_ep 290)"; } > "$TMP/rghd/page"
  _r1="$(_rprobe 180)"; _r2="$(_rprobe 360)"
  case "$_r1" in none*) echo "  ok a 300m-old merge is 'none' inside the 180m window"; PASS=$((PASS+1)) ;; *) echo "  ❌ narrow window probe: $_r1"; FAIL=$((FAIL+1)) ;; esac
  case "$_r2" in ok*) echo "  ok a wider window refetches a cached narrow 'none' and finds the 300m merge"; PASS=$((PASS+1)) ;; *) echo "  ❌ wider window reused a narrow 'none': $_r2"; FAIL=$((FAIL+1)) ;; esac
  [ "$(_rcalls)" = "2" ] && { echo "  ok the narrow-then-wide sequence made 2 reads (no false absence reused)"; PASS=$((PASS+1)); } || { echo "  ❌ narrow-then-wide made $(_rcalls) reads"; FAIL=$((FAIL+1)); }
  # (15) PERSISTENT STATUS: drain_stall_token self-heals on a repo-wide merge after `at`.
  _rfix; rm -rf "$RD"; mkdir -p "$RD/state"
  printf 'at=%s\npasses=3\nage=240\nunowned=9\nspawns=0\nacts=2\n' "$(( $(date +%s) - 600 ))" > "$RD/state/drain-stall"
  { _rstat; _rrow 17960 main "$(_ep 2)" "$(_ep 2)"; } > "$TMP/rghd/page"
  _tko="$(_tkrd)"
  if [ -z "$_tko" ] && [ ! -e "$RD/state/drain-stall" ]; then
    echo "  ok the cycle status token self-heals when a repo-wide merge lands after the marker"; PASS=$((PASS+1))
  else
    echo "  ❌ status token did not self-heal on a repo-wide merge: token='$_tko' marker=$([ -e "$RD/state/drain-stall" ] && echo present || echo gone)"; FAIL=$((FAIL+1))
  fi
  # …while a FUTURE merged_at must NOT delete the marker (the token has no drain-side age clamp, so
  # the probe's own refusal is the only guard here).
  _rfix; rm -rf "$RD"; mkdir -p "$RD/state"
  printf 'at=%s\npasses=3\nage=240\nunowned=9\nspawns=0\nacts=2\n' "$(( $(date +%s) - 600 ))" > "$RD/state/drain-stall"
  { _rstat; _rrow 18002 main "$(( $(date +%s) + 3600 ))" "$(_ep 5)"; } > "$TMP/rghd/page"
  _tko="$(_tkrd)"
  if [ -n "$_tko" ] && [ -e "$RD/state/drain-stall" ]; then
    echo "  ok a future merged_at does NOT self-heal the status token (marker kept)"; PASS=$((PASS+1))
  else
    echo "  ❌ a future merged_at deleted the drain-stall marker: token='$_tko' marker=$([ -e "$RD/state/drain-stall" ] && echo present || echo gone)"; FAIL=$((FAIL+1))
  fi
  # (16) `[cap] last_land` sees the repo-wide merge too, and still prefers a fresh local marker.
  _CAPB="$(sed -n '/^ *# \[cap-land:begin\]/,/^ *# \[cap-land:end\]/p' "$ORCH")"
  grep -q 'repo_recent_land' <<<"$_CAPB" \
    && { echo "  ok the cap-land block was extracted from the controller"; PASS=$((PASS+1)); } \
    || { echo "  ❌ could not extract the cap-land block (markers moved?)"; FAIL=$((FAIL+1)); }
  _rfix; rm -rf "$RD"; mkdir -p "$RD/state"
  { _rstat; _rrow 17960 main "$(_ep 2)" "$(_ep 2)"; } > "$TMP/rghd/page"
  _capout="$(LM_AGE=10 _rcap)"
  [ "$(_rcalls)" = "0" ] && [ -n "$_capout" ] && [ "$_capout" -ge $(( $(date +%s) - 11 * 60 )) ] && [ "$_capout" -le "$(date +%s)" ] \
    && { echo "  ok a fresh local marker answers last_land with no repo call"; PASS=$((PASS+1)); } \
    || { echo "  ❌ fresh local marker cap leg failed: epoch=$_capout calls=$(_rcalls)"; FAIL=$((FAIL+1)); }
  _rfix; rm -rf "$RD"; mkdir -p "$RD/state"
  { _rstat; _rrow 17960 main "$(_ep 2)" "$(_ep 2)"; } > "$TMP/rghd/page"
  _capout="$(LM_AGE=300 _rcap)"
  [ -n "$_capout" ] && [ "$_capout" -ge $(( $(date +%s) - 5 * 60 )) ] && [ "$_capout" -le "$(date +%s)" ] \
    && { echo "  ok a stale local marker makes last_land use the repo-wide merge epoch"; PASS=$((PASS+1)); } \
    || { echo "  ❌ stale local marker did not pick up repo-wide land: epoch=$_capout"; FAIL=$((FAIL+1)); }
  rm -f "$RD/state/drain-stall" "$RD/state/repo-merge-defer-until" "$RD/state/repo-merge-cache"
  # ── THE FUNNEL IS ACTUALLY HANDED THE SPAWN COUNT (review 7-P2) ─────────────────────────────
  # `lo_select` and `spawns_since` are each driven in isolation, so deleting the 11th argument at the
  # SHIPPED call site would keep every suite green while the funnel silently reverted to the
  # pre-#2590 acted-based wording — the exact regression this change removes.
  wpin "the funnel is handed the PR sweep's spawn count (the 11th argument is wired)" "$ORCH" \
       '"${PRDISP_REC:-unknown}" "${PRDISP_SPAWNS:-}"'
  # ⛔ A FUTURE LAND STAMP IS UNMEASURABLE, NOT A FRESH LAND (review cycle 3, P2). `find -mmin -N`
  # passes a future-stamped file, so clamping the negative age to 0 rendered a clock step-back as
  # "drain alive" — and after the release valve was removed this line is a stall's only signal.
  _out="$(_drain +30)"   # a stamp 30 minutes in the FUTURE
  case "$_out" in
    *"drain alive"*) echo "  ❌ a FUTURE land stamp printed 'drain alive' — an unread reading is not an all-clear: $_out"; FAIL=$((FAIL+1)) ;;
    *"UNMEASURED"*) echo "  ok a FUTURE land stamp is UNMEASURED — neither a stall nor an all-clear"; PASS=$((PASS+1)) ;;
    *"DRAIN STALL"*) echo "  ❌ a FUTURE land stamp printed a stall verdict (it is unmeasured, not stalled): $_out"; FAIL=$((FAIL+1)) ;;
    *) echo "  ❌ a FUTURE land stamp produced no verdict at all: $_out"; FAIL=$((FAIL+1)) ;;
  esac

  # ── THE PARKED EXCLUSION IS HEAD-KEYED (review cycle 3, P1) ──────────────────────────────────
  # The gate subtracts parked PRs from the un-owned count, so an exclusion that counts a marker's
  # EXISTENCE over-subtracts: a PR parked at an OLD head, then pushed, is WORKABLE while its marker
  # still sits on disk — and with one un-owned PR left that floored the count to 0 and OPENED the
  # issue path. Extract the block and DRIVE it: same head -> parked (1), different head -> not parked
  # (0), legacy/headless marker -> not parked (0, fail-closed).
  _PARK_BLOCK="$(sed -n '/^ *# \[parked-count:begin\]/,/^ *# \[parked-count:end\]/p' "$ORCH")"
  if grep -q 'SEL_PARKED' <<<"$_PARK_BLOCK"; then
    echo "  ok the parked-count block was extracted from the controller"; PASS=$((PASS+1))
  else
    echo "  ❌ could not extract the parked-count block (markers moved?)"; FAIL=$((FAIL+1))
  fi
  PO="$TMP/parkO"; mkdir -p "$PO/state"
  _parkn() { # _parkn <marker-content|''|__ABSENT__|__DIR__> <row-head> [<raw-row>]  -> SEL_PARKED on stdout
    ( set -u
      O="$PO"; SEL_ROWS=""; LOG="$TMP/park.log"; : > "$LOG"
      rm -rf "$TMP/parkO/state/parked-42"; rm -f "$PO"/state/parked-*; rm -f "$PO/state/last-open-prs"
      case "${1-__ABSENT__}" in
        __ABSENT__) : ;;
        __DIR__)    mkdir -p "$PO/state/parked-42" ;;
        *)          printf '%s\n' "$1" > "$PO/state/parked-42" ;;
      esac
      if [ -n "${3:-}" ]; then OPEN_ROWS="$3"; else OPEN_ROWS="42:${2:-}:2026-01-01T00:00:00Z"; fi
      pr_owned() { return 1; }   # an un-owned PR: only the park can exclude it
      eval "$_PARK_BLOCK"
      rm -rf "$TMP/parkO/state/parked-42"
      printf '%s' "$SEL_PARKED" )
  }
  _got="$(_parkn aaaa1111 aaaa1111)"; [ "$_got" = "1" ]     && { echo "  ok a park at THIS head excludes the PR (1)"; PASS=$((PASS+1)); }     || { echo "  ❌ a park at this head did not exclude it (got $_got, want 1)"; FAIL=$((FAIL+1)); }
  _got="$(_parkn aaaa1111 bbbb2222)"; [ "$_got" = "0" ]     && { echo "  ok a park from an OLD head does NOT exclude the pushed PR (a stale park is not a park)"; PASS=$((PASS+1)); }     || { echo "  ❌ a STALE park still excluded a pushed, workable PR (got $_got, want 0) — the issue path opens on real work"; FAIL=$((FAIL+1)); }
  _got="$(_parkn '' bbbb2222)"; [ "$_got" = "0" ]     && { echo "  ok a headless/legacy park marker does not exclude (fail-closed)"; PASS=$((PASS+1)); }     || { echo "  ❌ a headless park marker excluded a PR (got $_got, want 0)"; FAIL=$((FAIL+1)); }
  _got="$(_parkn __ABSENT__ '')"; [ "$_got" = "0" ]     && { echo "  ok #4753 absent marker + empty head fails closed (0)"; PASS=$((PASS+1)); }     || { echo "  ❌ absent marker + empty head excluded an unparked PR (got $_got, want 0)"; FAIL=$((FAIL+1)); }
  _got="$(_parkn '' '')"; [ "$_got" = "0" ]     && { echo "  ok #4753 empty marker + empty head fails closed (0)"; PASS=$((PASS+1)); }     || { echo "  ❌ empty marker + empty head excluded a PR (got $_got, want 0)"; FAIL=$((FAIL+1)); }
  _got="$(_parkn __DIR__ aaaa1111)"; [ "$_got" = "0" ]     && { echo "  ok #4753 directory marker + valid head fails closed (0)"; PASS=$((PASS+1)); }     || { echo "  ❌ directory marker excluded a PR (got $_got, want 0)"; FAIL=$((FAIL+1)); }
  _got="$(_parkn __DIR__ '')"; [ "$_got" = "0" ]     && { echo "  ok #4753 directory marker + empty head fails closed (0)"; PASS=$((PASS+1)); }     || { echo "  ❌ directory marker + empty head excluded a PR (got $_got, want 0)"; FAIL=$((FAIL+1)); }
  _got="$(_parkn $'aaaa1111\njunk' aaaa1111)"; [ "$_got" = "0" ]     && { echo "  ok #4753 multi-line marker fails closed (0)"; PASS=$((PASS+1)); }     || { echo "  ❌ multi-line marker excluded a PR (got $_got, want 0)"; FAIL=$((FAIL+1)); }
  _got="$(_parkn ' aaaa1111 ' aaaa1111)"; [ "$_got" = "0" ]     && { echo "  ok #4753 whitespace-padded marker fails closed (0)"; PASS=$((PASS+1)); }     || { echo "  ❌ whitespace-padded marker excluded a PR (got $_got, want 0)"; FAIL=$((FAIL+1)); }
  _got="$(_parkn 42 '' '42')"; [ "$_got" = "0" ]     && { echo "  ok #4753 colon-less listing row fails closed (0)"; PASS=$((PASS+1)); }     || { echo "  ❌ colon-less listing row excluded a PR (got $_got, want 0)"; FAIL=$((FAIL+1)); }

  rm -rf "$TMP/parkO/state/parked-42"; rm -f "$PO"/state/parked-* "$TMP/park-fifo.out"
  mkfifo "$TMP/parkO/state/parked-42"
  ( set -u
    O="$PO"; SEL_ROWS=""; LOG="$TMP/park.log"; : > "$LOG"
    OPEN_ROWS="42:aaaa1111:2026-01-01T00:00:00Z"
    pr_owned() { return 1; }
    eval "$_PARK_BLOCK"
    printf '%s' "$SEL_PARKED"
  ) > "$TMP/park-fifo.out" 2>/dev/null &
  _pfpid=$!; _pft=0
  while kill -0 "$_pfpid" 2>/dev/null && [ "$_pft" -lt 20 ]; do sleep 0.1; _pft=$(( _pft + 1 )); done
  _pfhung=0
  if kill -0 "$_pfpid" 2>/dev/null; then
    _pfhung=1; pkill -P "$_pfpid" 2>/dev/null || true; kill -9 "$_pfpid" 2>/dev/null || true
  fi
  wait "$_pfpid" 2>/dev/null || true
  _pfout="$(cat "$TMP/park-fifo.out" 2>/dev/null)"
  rm -rf "$TMP/parkO/state/parked-42" "$TMP/park-fifo.out"
  [ "$_pfhung" -eq 0 ] && [ "$_pfout" = "0" ]     && { echo "  ok #4753 FIFO marker fails closed without hanging [parked-count]"; PASS=$((PASS+1)); }     || { echo "  ❌ FIFO marker hung or excluded PR (hung=$_pfhung out='$_pfout')"; FAIL=$((FAIL+1)); }

  _pcat="$TMP/park-catspy"; rm -rf "$_pcat"; mkdir -p "$_pcat/bin"
  _REAL_CAT="$(command -v cat)"
  cat > "$_pcat/bin/cat" <<PCEOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$_pcat/cat.log"
exec "$_REAL_CAT" "\$@"
PCEOF
  chmod +x "$_pcat/bin/cat"
  : > "$_pcat/cat.log"
  _got="$(PATH="$_pcat/bin:$PATH" _parkn __ABSENT__ aaaa1111)"
  if [ "$_got" = "0" ] && [ ! -s "$_pcat/cat.log" ]; then
    echo "  ok #4753 zero-fork (#2293): absent marker skips cat cleanly (0 calls)"; PASS=$((PASS+1))
  else
    echo "  ❌ absent marker invoked cat or excluded PR (got=$_got log='$(cat "$_pcat/cat.log" 2>/dev/null)')"; FAIL=$((FAIL+1))
  fi
  : > "$_pcat/cat.log"
  _got="$(PATH="$_pcat/bin:$PATH" _parkn aaaa1111 aaaa1111)"
  if [ "$_got" = "1" ] && grep -q 'parked-42' "$_pcat/cat.log"; then
    echo "  ok #4753 non-vacuity control: present marker reaches cat spy (1 call)"; PASS=$((PASS+1))
  else
    echo "  ❌ cat spy non-vacuity control failed (got=$_got log='$(cat "$_pcat/cat.log" 2>/dev/null)')"; FAIL=$((FAIL+1))
  fi
  rm -rf "$_pcat"

  # ── THE HEADLESS SWEPT FALLBACK NEVER EXCLUDES PARKED PRs (#4756) ────────────────────────────
  # `SEL_ROWS` carries no head SHA (and marks every row `UNKNOWN` when `LO_SCAN=0`), so a
  # marker-existence park check in the swept fallback fails open on stale/empty markers and owned
  # parked PRs. Extract [select-population:begin..end] and drive both the absence pin and all
  # population branches directly against the shipped code (fail if extraction is empty).
  _SEL_POP_BLOCK="$(sed -n '/^ *# \[select-population:begin\]/,/^ *# \[select-population:end\]/p' "$ORCH")"
  if grep -q 'POP=swept' <<<"$_SEL_POP_BLOCK"; then
    echo "  ok #4756 select-population block was extracted from the controller"; PASS=$((PASS+1))
    _sel_pop_code="$(awk '!/^[[:space:]]*#/' <<<"$_SEL_POP_BLOCK")"
    if grep -q 'POP=swept' <<<"$_sel_pop_code" && ! grep -q 'parked-' <<<"$_sel_pop_code"; then
      echo "  ok #4756 [select-population] contains no marker-existence parked-* check"; PASS=$((PASS+1))
    else
      echo "  ❌ #4756 [select-population] still references parked-* (or stripped code empty)"; FAIL=$((FAIL+1))
    fi
    mkdir -p "$TMP/selpopO/state"
    _selpop() { # _selpop <nrows> <upn> <open_n> <sel_rows> <marker:__ABSENT__|''|sha> [pre_parked]
      ( set -u
        O="$TMP/selpopO"
        rm -f "$TMP/selpopO/state/parked-42"
        case "${5-__ABSENT__}" in
          __ABSENT__) : ;;
          '') : > "$TMP/selpopO/state/parked-42" ;;
          *)  printf '%s\n' "$5" > "$TMP/selpopO/state/parked-42" ;;
        esac
        _nrows="${1-}"
        UPN="${2-}"
        OPEN_N="${3-}"
        SEL_ROWS="${4-}"
        if [ "${6-}" = "__UNSET__" ]; then
          unset SEL_PARKED
        else
          SEL_PARKED="${6-0}"
        fi
        eval "$_SEL_POP_BLOCK"
        rm -f "$TMP/selpopO/state/parked-42"
        printf 'POP=%s SEL_TOTAL=%s OWN_N=%s UPN_WORK=%s SEL_PARKED=%s SEL_UNOWNED=%s FLOOR=%s\n' \
          "$POP" "$SEL_TOTAL" "$OWN_N" "$UPN_WORK" "$SEL_PARKED" "$SEL_UNOWNED" "${FLOOR_NOTE:+yes}" )
    }
    _sp_ck() { # _sp_ck <label> <expected> <args...>
      local _lbl="$1" _exp="$2" _got
      shift 2
      _got="$(_selpop "$@")"
      if [ "$_got" = "$_exp" ]; then
        echo "  ok $_lbl"; PASS=$((PASS+1))
      else
        echo "  ❌ $_lbl (got '$_got', want '$_exp')"; FAIL=$((FAIL+1))
      fi
    }
    _sp_row_u="$(printf '42\tfix/a\tfalse\tUNOWNED')"
    _sp_row_k="$(printf '42\tfix/a\tfalse\tUNKNOWN')"
    _sp_rows_mix="$(printf '41\tfix/o\tfalse\tOWN\n42\tfix/u\tfalse\tUNOWNED')"
    _sp_ck "#4756 swept + stale parked-42 stays fail-closed (UPN_WORK=1, SEL_PARKED=0)" \
      "POP=swept SEL_TOTAL=1 OWN_N=0 UPN_WORK=1 SEL_PARKED=0 SEL_UNOWNED=1 FLOOR=" \
      0 0 0 "$_sp_row_u" oldsha 0
    _sp_ck "#4756 swept + empty parked-42 stays fail-closed (UPN_WORK=1, SEL_PARKED=0)" \
      "POP=swept SEL_TOTAL=1 OWN_N=0 UPN_WORK=1 SEL_PARKED=0 SEL_UNOWNED=1 FLOOR=" \
      0 0 0 "$_sp_row_u" '' 0
    _sp_ck "#4756 swept + matching-head parked-42 stays fail-closed (headless SEL_ROWS)" \
      "POP=swept SEL_TOTAL=1 OWN_N=0 UPN_WORK=1 SEL_PARKED=0 SEL_UNOWNED=1 FLOOR=" \
      0 0 0 "$_sp_row_u" aaaa1111 0
    _sp_ck "#4756 swept LO_SCAN=0 UNKNOWN row + parked-42 stays fail-closed" \
      "POP=swept SEL_TOTAL=1 OWN_N=0 UPN_WORK=1 SEL_PARKED=0 SEL_UNOWNED=1 FLOOR=" \
      0 0 0 "$_sp_row_k" aaaa1111 0
    _sp_ck "#4756 swept floor boundary: parked-42 must NOT falsely trigger floor when UPN==SEL_UNOWNED" \
      "POP=swept SEL_TOTAL=2 OWN_N=1 UPN_WORK=1 SEL_PARKED=0 SEL_UNOWNED=1 FLOOR=" \
      0 1 1 "$_sp_rows_mix" aaaa1111 0
    _sp_ck "#4756 open-rows preserves pre-computed SEL_PARKED=1" \
      "POP=open-rows SEL_TOTAL=1 OWN_N=0 UPN_WORK=0 SEL_PARKED=1 SEL_UNOWNED=1 FLOOR=" \
      1 1 1 "$_sp_row_u" __ABSENT__ 1
    _sp_ck "#4756 open-rows tolerates unset SEL_PARKED under set -u" \
      "POP=open-rows SEL_TOTAL=1 OWN_N=0 UPN_WORK=1 SEL_PARKED=0 SEL_UNOWNED=0 FLOOR=" \
      1 1 1 "" __ABSENT__ __UNSET__
    _sp_ck "#4756 _nrows>0 with non-numeric UPN zeroes SEL_PARKED across POP=swept" \
      "POP=swept SEL_TOTAL=1 OWN_N=0 UPN_WORK=1 SEL_PARKED=0 SEL_UNOWNED=1 FLOOR=" \
      1 abc 1 "$_sp_row_u" __ABSENT__ 2
    _sp_ck "#4756 fallback zeroes pre-seeded SEL_PARKED" \
      "POP=fallback SEL_TOTAL=2 OWN_N=0 UPN_WORK=2 SEL_PARKED=0 SEL_UNOWNED=0 FLOOR=" \
      0 2 2 "" __ABSENT__ 5
    _sp_ck "#4756 _nrows>0 with non-numeric UPN & empty SEL_ROWS zeroes SEL_PARKED in fallback" \
      "POP=fallback SEL_TOTAL=2 OWN_N=0 UPN_WORK=abc SEL_PARKED=0 SEL_UNOWNED=0 FLOOR=" \
      1 abc 2 "" __ABSENT__ 2
  else
    echo "  ❌ could not extract select-population block from controller"; FAIL=$((FAIL+1))
  fi

  # ── THE FUNNEL'S ARITHMETIC CLOSES IN THE FLOOR BRANCH (review cycle 3, P2) ─────────────────
  # In the fail-closed floor the population IS the listing, so the swept set's parked count must not
  # be printed as an extra part: `26 PRs: 26 un-owned (0 owned, 5 parked)` does not add up.
  # ⛔ THE DEAD LINE THAT USED TO SIT HERE IS GONE (review cycle 5, P2 — measured). It read
  # `grep -q 'SEL_PARKED=0' <<<"$FLOOR_SRC" 2>/dev/null || true` BEFORE `_FLOOR_SRC` was assigned, so
  # every green run printed `line N: FLOOR_SRC: unbound variable` to stderr (and CI logged it): an
  # assertion-shaped statement that could never assert anything. The real assertion is the `if` below.
  _FLOOR_SRC="$(sed -n '/⛔ AND THE PARKED PART DIES WITH THE POPULATION/,/FLOOR_NOTE=/p' "$ORCH")"
  if grep -q 'SEL_PARKED=0' <<<"$_FLOOR_SRC"; then
    echo "  ok the fail-closed floor re-bases the parked part (funnel arithmetic closes)"; PASS=$((PASS+1))
  else
    echo "  ❌ the floor branch keeps the swept parked count — the funnel's parts no longer sum to its total"; FAIL=$((FAIL+1))
  fi
  # (F7) the documented `scan=` token must be an ARTIFACT, not a comment promise.
  wpin "the population line carries the scan STATUS (a documented token that exists)" "$ORCH" '[select] population=$POP scan=$LO_STATUS'
  # ── REVIEW R1, P1: the SCOPE-FILTERED fallback may never LOWER the gate ──────────────────────
  # With no open-PR rows the count is the whole listing ("assume nothing is owned") and SWEEP_LIST is
  # scope-filtered and EMPTY on any non-200 cycle (reset before the request, filled only on success;
  # the older "survives a non-200 sweep" claim here was false — #2126) — so a swept set reading fully
  # owned, or empty, is a normal state in exactly the cycle that fallback exists for. Taking its smaller
  # number opens the issue path on the defect this change removes, so the floor is pinned, together
  # with its own printed line.
  wpin "the swept fallback is FLOORED by the fail-closed count" "$ORCH" 'if is_num "${UPN:-}" && [ "$UPN" -gt "$UPN_WORK" ]; then'
  wpin "…and the floor is NAMED when it applies" "$ORCH" '⚠️ fail-closed floor: the listing answers'
  # ── REVIEW R1, P3: the parked subtraction is over UN-OWNED PRs only ─────────────────────────
  # UPN already excludes owned PRs; subtracting a PR that is both parked and owned removed a unit
  # that was never in the minuend, and with one un-owned PR left that opened the issue path.
  wpin "a parked PR is subtracted only when it is UN-OWNED" "$ORCH" 'if ! pr_owned "$_op" "$_osha" "$_obr"; then SEL_PARKED=$(( SEL_PARKED + 1 )); fi'
  # ── REVIEW R1, P2: a LOST funnel line is a HOLD, not a re-decision ─────────────────────────
  wpin "a funnel that printed nothing HOLDS (it never re-decides from the capacity gate)" "$ORCH" 'HOLDING: no issue work this cycle'
  if grep -qF 'LO_SELECT_DEFINED' "$ORCH"; then
    echo "  ✅ the fallback keys on AVAILABILITY (module present?), not on an empty line"; PASS=$((PASS+1))
  else
    echo "  ❌ the fallback keys on the funnel line being empty — a failed write would re-decide the cycle"; FAIL=$((FAIL+1))
  fi
  # ── REVIEW R1, P3: the stall tunable is normalised before it is compared ────────────────────
  # ⛔ THE PIN MUST NAME THE SHIPPED LINE, NOT THE COMMENT ABOUT THE OLD ONE (review cycle 3, P2): the
  # previous pin matched a comment quoting the BUGGY form, so deleting the real normalisation left it
  # green. Pin the assignment and the subject it feeds; the behaviour is driven separately below.
  wpin "MERGE_STALL_MIN is validated (a non-numeric value must not read as 'drain alive')" "$ORCH" '_stallraw="${MERGE_STALL_MIN:-180}"'
  wpin "…and the validation case reads the NORMALISED variable, never the bare name" "$ORCH" 'case "$_stallraw" in'
  # ── THE GATE HAS NO RELEASE ARM, AND THAT IS PINNED (owner ruling, 2026-10-18) ────────────────
  # "Only when NO un-owned PR remains may the dispatcher create new work by picking issues." A stalled
  # drain must therefore produce a NAME, never a release: an age-based release turns *PRs are not
  # landing* into *dispatch more issues*, which hides the stall behind fresh activity. The PR queue IS
  # the work, so the correct response to "nothing has landed in 4h" is to say so beside the gate.
  wpin "a long stall is NAMED beside the gate it explains" "$ORCH" '[dispatch] DRAIN STALLED — no PR merged in ${_lage}m'
  wpin "the PR sweep's terminal line is SCOPED to the PR sweep (issue lanes are spawned later)" "$ORCH" \
       'the PR sweep started no worker this pass'
  # ⛔ ABSENCE PIN against the release arm returning: no function here may take an AGE and return
  # "not held". `mp_reason`'s arguments are inputs to a HOLD; nothing in the selection path may read a
  # land age to decide that the gate should stop holding.
  # (the tokens are the ones such an arm would introduce — `released_until`, `mp_release`, a
  # `RELEASE_NOTE`; a bare word "released" appears in unrelated lock comments and is not a signal)
  if grep -qE 'released_until|mp_release|RELEASE_NOTE' "$ORCH"; then
    echo "  ❌ an age-based RELEASE of the un-owned gate is back — that reverses the owner's ruling (un-owned PRs first, no exception for a stalled drain)"; FAIL=$((FAIL+1))
  else
    echo "  ✅ no age-based release of the un-owned gate (absence pin — a stall is named, never released)"; PASS=$((PASS+1))
  fi
  # …and the stall datum is DIAGNOSTIC ONLY: it must not be handed to the gate or to lo_select.
  # ⛔ NO `producer | grep -q` (agent-infra#841/#864): `grep -q` exits at the first match, the producer
  # takes SIGPIPE, and under `pipefail` the pipeline returns 141 — so the test would silently invert.
  # Capture the source once, then test the capture.
  _stalluse="$(grep -E '_lage|MERGE_STALL_MIN' "$ORCH" 2>/dev/null || true)"
  if [ -n "$_stalluse" ] && grep -qE 'GATE_WHY|lo_select' <<<"$_stalluse"; then
    echo "  ❌ the stall age reaches the gate/selection — it may only be printed"; FAIL=$((FAIL+1))
  else
    echo "  ✅ the stall age is printed, never handed to the gate or to lo_select"; PASS=$((PASS+1))
  fi
  # ⛔ Parked PRs are subtracted from the gate's number (a PR no lane may touch must not latch the
  # issue path shut forever) — and the subtraction must be COMPUTED, not assumed.
  wpin "the gate's count subtracts parked (needs-a-human) PRs" "$ORCH" 'UPN_WORK=$(( UPN - SEL_PARKED ))'
  # ⛔ And the FUNNEL's verdict is authoritative over the issue path: a printed decision that the
  # gate can ignore is exactly the "printed claim with no artifact" failure this change removes.
  # ⛔ THE DEFAULT IS PART OF THE CONTRACT (#2126): `:-issue` read an UNSET funnel decision as
  # "dispatch issues" — a lost decision opened the work queue. `:-none` closes. The pin carries the
  # default so a silent revert to the fail-open spelling is RED.
  wpin "the printed funnel decision gates the issue path (and an UNSET decision CLOSES it)" "$ORCH" 'if [ "${LO_CHOICE:-none}" != "issue" ] && [ -z "$GATE_WHY" ]; then'
  # …and the one line that makes "busy" and "draining" different readings of the log.
  wpin "the issue path announces the block in one line" "$ORCH" '[dispatch] issues BLOCKED'
  # ⛔ The REVERT, pinned as an ABSENCE: passing the total open count is the exact regression this
  # section exists for, and a presence-only wpin cannot see it.
  if grep -qF 'mp_reason "${OPEN_N:-0}"' "$ORCH"; then
    echo "  ❌ the gate still receives the TOTAL open count — the self-cap is back"; FAIL=$((FAIL+1))
  else
    echo "  ✅ the gate no longer receives the total open count anywhere (absence pin)"; PASS=$((PASS+1))
  fi
  # ⛔ THE DISPOSITION LEDGER IS WRITTEN, NEVER READ (#2126 T6). The per-PR disposition sidecar records
  # what the drain DID; the moment it becomes an input to the count or the gate, the population that
  # decides whether issues may start is a narrower set than the one the owner's rule names — the
  # reopen #2099 forbids. Encoding it as "does the gate region mention the ledger at all" is what makes
  # this discriminating: a future `UPN_WORK=$(awk … prdisp …)` turns it RED.
  # (An awk RANGE here would be vacuous: the sweep sits between the count and the funnel, so a
  # region-based grep always finds the ledger. Two positional/structural pins instead.)
  _disp_ln="$(grep -nE 'prdisp|PRDISP' "$ORCH" | head -1 | cut -d: -f1)"
  _count_ln="$(grep -nF 'UPN="$(unowned_pr_count' "$ORCH" | head -1 | cut -d: -f1)"
  if [ -n "$_disp_ln" ] && [ -n "$_count_ln" ] && [ "$_disp_ln" -gt "$_count_ln" ] \
     && ! grep -qE '(UPN|UPN_WORK|SEL_PARKED)=.*(prdisp|PRDISP)|mp_reason.*(prdisp|PRDISP)' "$ORCH"; then
    echo "  ✅ the disposition ledger is never an input to the count/the gate (first use at $_disp_ln > count@$_count_ln)"; PASS=$((PASS+1))
  else
    echo "  ❌ the gate/count reads the disposition ledger (disp@${_disp_ln:-none} count@${_count_ln:-none}) — the gate would decide on a narrower population than the rule names"; FAIL=$((FAIL+1))
  fi
  # …and the ledger EXISTS, with the two things that make it usable across the sweep's subshell.
  wpin "the per-PR disposition ledger is truncated by the PARENT before the sweep" "$ORCH" ': > "$PRDISP" 2>/dev/null || { PRDISP=/dev/null; PRDISP_OK=0; }'
  # ⛔ THE PIN IS THE BODY, NOT THE SIGNATURE (review): a pin on `disp() { # disp <pr> …` was satisfied
  # by any comment quoting the signature, so deleting the function body left it green.
  wpin "…and the sweep records an act or a named wait per PR (the write, not the signature)" "$ORCH" '>> "$PRDISP"; } 2>/dev/null || true'
  # ⛔ THE PIN IS THE REPLACEMENT, NOT THE SIGNATURE (review cycle 2, P3): a pin on the `# dispreplace
  # <pr> …` comment line was satisfied by any comment quoting it, so emptying the body left it green.
  wpin "…and a second fact about one PR REPLACES its row (the ledger is one row per PR per cycle)" "$ORCH" '"$_dtmp" 2>/dev/null && mv "$_dtmp" "$PRDISP"'
  # ⛔ A ZERO ROW COUNT MUST NOT BE READ AS "NOTHING HAPPENED" (review cycle 2, P2): the `[pr]` line has a
  # named state for it, and the funnel is handed whether the count was MEASURED at all.
  wpin "…and a cycle with no record says UNKNOWN rather than naming a cause it cannot know" "$ORCH" 'PR actions are UNKNOWN, not zero'
  wpin "…and a zero row count names BOTH of its causes instead of asserting one" "$ORCH" 'either the listing returned no rows, or the record could not be written'
  wpin "…and the funnel is told whether the ledger was written at all" "$ORCH" '"${PRDISP_REC:-unknown}"'
  # ⛔ THE REASON NOW NAMES THE CAUSE (#2601): the old pin asserted the generic "unchanged — 304 — or
  # unreadable" string, which collapsed a bounded cache-skip, a failed listing and a cache-less 304
  # into one sentence an operator could not act on. The pin asserts the SUBSTITUTION — the cause is
  # interpolated — so a build that hard-codes one cause again fails here.
  wpin "…and the parent names every counted PR the sweep never saw" "$ORCH" 'no per-PR read this cycle (${SWEEP_CACHE_NOTE:-'
  wpin "…and the restorable actable set is persisted on every FULL sweep" "$ORCH" 'state/sweep-rows.tsv'
  wpin "…and the cycle states the PR path's outcome in one line" "$ORCH" '[pr] PR path:'
  wpin "…and a cycle that spawned NOTHING says so instead of implying work" "$ORCH" 'NO UNIT SPAWNED this cycle'
  wpin "the acting case has a catch-all arm (no class falls through silently)" "$ORCH" "no acting arm for class '"
  # ⛔ AN EMPTY VERDICT IS A READ FAILURE, NOT A CLASS (#3110). `check-class.py` prints a token on every
  # path, so `V` empty means the classifier never ANSWERED — and the residual arm then named the class
  # `<empty>` and re-read the same PR for ever (measured: `#10214 no acting arm for class '<empty>'`).
  # The assignment and its condition are pinned by their SOURCE TEXT; the log message carries its own
  # pin below, which is deliberate — the message names the classifier, so a re-word there is a change.
  wpin "…and an EMPTY classifier verdict is mapped to the NOCHECKS reading arm, not a class" "$ORCH" '      V="NOCHECKS"'
  wpin "…and the mapping is confined to the empty case (a real class is never overwritten)" "$ORCH" 'if [ -z "${V:-}" ]; then'
  wpin "…and the empty verdict is LOGGED with the classifier that produced it" "$ORCH" 'the classifier produced NO VERDICT (empty output from $_CK_PY)'
  # ⛔ `first #-` WAS A NONSENSE TOKEN (#2126). The first target may only be a PR a unit touched.
  if grep -qF '(first #${FIRST_PR:--})' "$ORCH"; then
    echo "  ❌ the blocked line still renders \`first #-\` (it names no PR, so it names nothing)"; FAIL=$((FAIL+1))
  else
    echo "  ✅ the blocked line names an ACTED PR, or says why there is none (absence pin: no \`first #-\`)"; PASS=$((PASS+1))
  fi
  # …and the count must not be trusted blindly: a malformed UPN falls back to the TOTAL (drain), not
  # to 0 (dispatch). `[ … -gt … ]` on a non-number ERRORS, and an errored test is FALSE = FAIL OPEN.
  _upn_guard="$(grep -cF 'is_num "${UPN:-}" ||' "$ORCH")"
  [ "${_upn_guard:-0}" = "2" ] \
    && { echo "  ✅ a malformed UPN is coerced twice (total open, then above-threshold) — both fail CLOSED"; PASS=$((PASS+1)); } \
    || { echo "  ❌ expected 2 fail-closed UPN coercions, found ${_upn_guard:-0} — a non-numeric count would ERR and OPEN the gate"; FAIL=$((FAIL+1)); }
  # …and the guard predicate must be `is_num`, not a digit-only `case`: the case pattern admits a
  # LEADING ZERO, which `[ … -gt … ]` reads as decimal, so `08` opened the gate.
  if grep -qF 'case "${UPN:-}" in' "$ORCH"; then
    echo "  ❌ a digit-only UPN guard is back — a leading-zero count (08) slips through it and OPENS the gate"; FAIL=$((FAIL+1))
  else
    echo "  ✅ the UPN guards use is_num, which rejects leading zeros (absence pin)"; PASS=$((PASS+1))
  fi
else
  echo "  ❌ the ownership functions did not extract to syntactically valid shell"; FAIL=$((FAIL+1))
fi

echo
echo "=== THE LANDING CLAIM: a per-PR exclusion the merge path takes BEFORE the review (agent-infra#1952) ==="
# ⛔ THE DEFECT THIS MEASURES. `refs/claims/<PR>-<sha12>` is content-addressed on the HEAD, so it
# says "another box is on this head", never "another box is landing this PR". Two boxes that see ONE
# PR at two DIFFERENT heads mint two distinct keys and each wins its own CAS (agent-infra#1908 named
# and measured that as row M3). Landing a merge is the single operation in #1908's table that does
# not tolerate at-least-once — `gh pr merge` is not pinned to a sha, so the second attempt lands a
# head nobody reviewed, against a signed marker bound to the old one. The fix is a SECOND ref,
# `refs/claims/pr-<N>`, and the two properties that matter are behavioural, not textual: the second
# box must be REFUSED whatever head it is looking at, and the ref must be a real CAS (fenced, and
# free again the moment the holder releases).
# ⛔ HERMETIC: the "origin" is a throwaway bare repo under $TMP. Nothing is pushed anywhere real.
CLAIMS="${CLAIMS_SH:-$HERE/claims.sh}"
LANDING="$TMP/landing"
if [ ! -f "$CLAIMS" ]; then
  echo "  ❌ missing $CLAIMS"; FAIL=$((FAIL+1))
else
  mkdir -p "$LANDING" || { echo "  ❌ could not create $LANDING"; FAIL=$((FAIL+1)); }
  git init -q --bare "$LANDING/origin.git" 2>/dev/null
  for _b in a b; do
    mkdir -p "$LANDING/box$_b"
    git -C "$LANDING/box$_b" init -q 2>/dev/null
    git -C "$LANDING/box$_b" remote add origin "$LANDING/origin.git" 2>/dev/null
  done
  # ⛔ THE CLAIM_* GLOBALS ARE SET BY DESIGN (a `$( )` capture would discard them), so the probe
  # reports through STDOUT and presents as ONE box per call: <rc> TAB <CLAIM_RESULT> TAB <CLAIM_COMMIT>.
  # A variable left in a subshell is the trap this avoids (see claim-exclusion's racer note).
  # PC_CLAIMS lets the non-vacuity case point the SAME probes at a mutated copy of claims.sh.
  # ⛔ THE BOX PATH IS PREPENDED TO THE CALL, not left to the caller: every public primitive takes
  # `<repo>` as its FIRST argument for API symmetry (claims.sh ignores it — every git call uses
  # CLAIM_REPO), so `pclaim a claim_pr_acquire 771001 600` is the whole call. Omitting it does not
  # error — it silently shifts the PR number into the TTL slot and mints `refs/claims/pr-600`
  # (measured). The prepending is what makes that arity trap unwritable here.
  pclaim() { # pclaim <box> <claims.sh fn> [args…]
    local _box="$1"; shift
    ( CLAIM_REPO="$LANDING/box$_box"; CLAIM_OWNER_ID="box$_box"
      export CLAIM_REPO CLAIM_OWNER_ID
      # shellcheck source=/dev/null
      . "${PC_CLAIMS:-$CLAIMS}" >/dev/null 2>&1
      "$1" "$CLAIM_REPO" "${@:2}" >/dev/null 2>&1
      printf '%s\t%s\t%s' "$?" "${CLAIM_RESULT:-<no result>}" "${CLAIM_COMMIT:-}" )
  }
  LPR=771001
  H1=0123456789abcdef0123456789abcdef01234567
  H2=fedcba9876543210fedcba9876543210fedcba98

  # ── L1: the row that replaces the measured gap ──────────────────────────────
  _r1="$(pclaim a claim_pr_acquire "$LPR" 600)"; _rc1="${_r1%%$'\t'*}"; _own1="${_r1##*$'\t'}"
  _r2="$(pclaim b claim_pr_acquire "$LPR" 600)"; _rc2="${_r2%%$'\t'*}"; _why2="${_r2#*$'\t'}"; _why2="${_why2%%$'\t'*}"
  eqv "L1 landing: the first box acquires the PR (rc=0)" "0" "$_rc1"
  eqv "L1 landing: a SECOND box is REFUSED the same PR (rc=1) — whatever head it is looking at" "1" "$_rc2"
  if grep -q 'held by' <<<"$_why2"; then
    echo "  ✅ L1 landing: the loser is told WHO holds the PR, so the refusal is actionable"; PASS=$((PASS+1))
  else
    echo "  ❌ L1 landing: the refusal does not name the holder — got [$_why2]"; FAIL=$((FAIL+1))
  fi
  if grep -qxF "refs/claims/pr-$LPR" <<<"$(git -C "$LANDING/boxa" ls-remote origin 'refs/claims/pr-*' 2>/dev/null | awk '{print $2}')"; then
    echo "  ✅ L1 landing: the key is refs/claims/pr-<PR> — an identity the per-head key cannot address"; PASS=$((PASS+1))
  else
    echo "  ❌ L1 landing: no refs/claims/pr-$LPR on the remote — the landing key was not minted"; FAIL=$((FAIL+1))
  fi

  # ── L2: the three keys are INDEPENDENT (no accidental collision, no accidental coupling) ──
  # ⛔ THE HEAD KEY MUST STAY PER-HEAD, and that is asserted here rather than assumed: #1952 adds a
  # SECOND ref for the landing path, it does not re-key review. A pushed update IS new work, so box
  # b taking `<N>-<H2>` while box a holds `<N>-<H1>` is still ALLOWED — what is now refused is
  # `pr-<N>` (L1). If a later change "fixes" the landing gap by tightening this key instead, rec 1
  # in claims.sh is reversed silently; this row goes red when that happens.
  _r3="$(pclaim a claim_acquire "$LPR" "$H1" 600)"; _rc3="${_r3%%$'\t'*}"
  _r4="$(pclaim b claim_acquire "$LPR" "$H2" 600)"; _rc4="${_r4%%$'\t'*}"
  eqv "L2 landing: a peer still takes <N>-<H2> while <N>-<H1> is held — the review key is NOT re-keyed by this fix" "0 0" "$_rc3 $_rc4"
  # …and a PR number is shared between the three namespaces, so the realistic collision is an ISSUE
  # claim of the same number. It must not be blocked by a LIVE landing claim on it.
  _r5="$(pclaim b claim_issue_acquire "$LPR" 600)"; _rc5="${_r5%%$'\t'*}"
  eqv "L2 landing: a peer still takes issue-<N> for the SAME number — the landing ref does not couple them" "0" "$_rc5"

  # ── L3: FENCING — a non-holder cannot delete the landing claim ──────────────
  _lose="$( ( CLAIM_REPO="$LANDING/boxb"; export CLAIM_REPO
              # shellcheck source=/dev/null
              . "$CLAIMS" >/dev/null 2>&1
              _claim_commit boxb "$(( $(date +%s) + 600 ))" ) )"
  _before="$(git -C "$LANDING/boxa" ls-remote origin "refs/claims/pr-$LPR" 2>/dev/null | awk '{print $1}')"
  _r6="$(pclaim b claim_pr_release "$LPR" "$_lose")"; _rc6="${_r6%%$'\t'*}"
  _after="$(git -C "$LANDING/boxa" ls-remote origin "refs/claims/pr-$LPR" 2>/dev/null | awk '{print $1}')"
  eqv "L3 landing: a non-holder's fenced release is REFUSED (rc=1)" "1" "$_rc6"
  eqv "L3 landing: the holder's landing claim is UNCHANGED by that attempt" "$_before" "$_after"

  # ── L4: RELEASE FREES THE PR — the ref is a lock with a lease, not a tombstone ──────────
  # ⛔ The statement the issue asks for is "acquired before the review, released AFTER THE MERGE".
  # A release that did not actually free the PR would make every PR landable exactly once, forever.
  _r7="$(pclaim a claim_pr_release "$LPR" "$_own1")"; _rc7="${_r7%%$'\t'*}"
  eqv "L4 landing: the HOLDER releases the landing claim after the merge (rc=0)" "0" "$_rc7"
  _r8="$(pclaim b claim_pr_acquire "$LPR" 600)"; _rc8="${_r8%%$'\t'*}"
  eqv "L4 landing: the released PR is claimable again — the NEXT head is landable by a peer" "0" "$_rc8"

  # ── L5: NON-VACUITY — L1 must be able to go red ─────────────────────────────
  # ⛔ The claim CAS is defeated by ONE character: a create push turned into a forced one makes every
  # acquisition succeed, and L1's whole point is that the second does NOT. Asserting the mutation
  # turns L1 non-exclusive is what proves L1 measures the CAS rather than something incidental
  # (a syntax error, an unreachable origin, a helper that silently did nothing).
  sed 's/_git push -q origin "\$commit:\$CLAIM_REF"/_git push -q --force origin "$commit:$CLAIM_REF"/' \
    "$CLAIMS" > "$TMP/claims-forced.sh" 2>/dev/null
  if grep -qF '_git push -q --force origin "$commit:$CLAIM_REF"' "$TMP/claims-forced.sh"; then
    PC_CLAIMS="$TMP/claims-forced.sh"
    FPR=771003
    _f1="$(pclaim a claim_pr_acquire "$FPR" 600)"; _frc1="${_f1%%$'\t'*}"
    _f2="$(pclaim b claim_pr_acquire "$FPR" 600)"; _frc2="${_f2%%$'\t'*}"
    PC_CLAIMS=""
    eqv "L5 non-vacuity: with the create push FORCED, BOTH boxes acquire the same PR — so L1 is not vacuous" "0 0" "$_frc1 $_frc2"
  else
    echo "  ❌ L5 non-vacuity: the create-push mutation did not apply, so L1's red-ability is unproven"; FAIL=$((FAIL+1))
  fi

  # ── L9: a FAILED head acquire must NOT carry the LANDING claim's commit ─────
  # ⛔ THE SECOND P2 OF THE 2026-10-17 REVIEW. `CLAIM_COMMIT` is a claims.sh GLOBAL, and merge-one.sh
  # takes `pr-<N>` FIRST (rc=0 leaves the landing commit in it) and the HEAD claim SECOND. When the
  # head acquire returns rc=2 from a pre-push branch (`could not build claim commit`, `push failed and
  # ref is unreadable`), the `*)` arm reads `CLAIM_COMMIT` as "the orphaned commit this attempt pushed"
  # and releases it. Without the entry-time reset in `_claim_acquire_at` that value was the LANDING
  # commit: the release fences on a commit belonging to another ref (always refused), the log names the
  # wrong sha, and the head claim it was supposed to free is NEVER released — up to ~50 min of every
  # box refusing that head. The fix (reset at ENTRY, so the value always means "the commit THIS attempt
  # may have pushed") is pinned here through an UNREADABLE registry, which is the shipped rc=2 path.
  CLAIM_COMMIT_PROBE() { # CLAIM_COMMIT_PROBE <claims.sh> <pr>
    local _c="$1" _p="$2"
    ( CLAIM_REPO="$LANDING/boxa"; CLAIM_OWNER_ID=boxa; export CLAIM_REPO CLAIM_OWNER_ID
      # shellcheck source=/dev/null
      . "$_c" >/dev/null 2>&1
      claim_pr_acquire "$CLAIM_REPO" "$_p" 600 >/dev/null 2>&1; _prc=$?
      CLAIM_REPO="$TMP/definitely-not-a-repo"; export CLAIM_REPO
      claim_acquire "$CLAIM_REPO" "$_p" "$H1" 600 >/dev/null 2>&1; _hrc=$?
      printf '%s\t%s\t%s' "$_prc" "$_hrc" "${CLAIM_COMMIT:-}" )
  }
  _p9="$(CLAIM_COMMIT_PROBE "$CLAIMS" 771004)"
  _prec9="${_p9%%$'\t'*}"; _rest9="${_p9#*$'\t'}"
  _hrc9="${_rest9%%$'\t'*}"; _own9="${_rest9#*$'\t'}"
  eqv "L9 landing: precondition — the landing claim is acquired (rc=0), so CLAIM_COMMIT holds a REAL commit" "0" "$_prec9"
  eqv "L9 landing: precondition — an UNREADABLE registry makes the head acquire rc=2" "2" "$_hrc9"
  if [ -z "$_own9" ]; then
    echo "  ✅ L9 landing: a failed head acquire leaves CLAIM_COMMIT EMPTY — merge-one.sh cannot fence the head release on the landing commit"; PASS=$((PASS+1))
  else
    echo "  ❌ L9 landing: the failed head acquire carried a STALE CLAIM_COMMIT (${_own9:0:12}) — the orphan release would fence on the LANDING ref's commit, be refused, and never free the head claim"; FAIL=$((FAIL+1))
  fi
  # …and L9 must be ABLE to go red: drop the entry-time reset, exactly the pre-fix shape.
  awk 'BEGIN{done=0} /^  CLAIM_COMMIT=""$/{ if (!done) { done=1; next } } { print }' \
    "$CLAIMS" > "$TMP/claims-stale-commit.sh" 2>/dev/null
  if ! grep -qx '  CLAIM_COMMIT=""' "$TMP/claims-stale-commit.sh" \
     && grep -qF 'CLAIM_REF="$ref"' "$TMP/claims-stale-commit.sh"; then
    _q9="$(CLAIM_COMMIT_PROBE "$TMP/claims-stale-commit.sh" 771005)"
    _qprec9="${_q9%%$'\t'*}"; _qrest9="${_q9#*$'\t'}"
    _qh9="${_qrest9%%$'\t'*}"; _qown9="${_qrest9#*$'\t'}"
    if [ "$_qprec9" = "0" ] && [ "$_qh9" = "2" ] && [ -n "$_qown9" ]; then
      echo "  ✅ L9 non-vacuity: with the entry-time reset REMOVED the head acquire carries the landing commit (${_qown9:0:12}) — so L9 is not vacuous"; PASS=$((PASS+1))
    else
      echo "  ❌ L9 non-vacuity: the reset-removal mutation applied but the probe still saw an empty CLAIM_COMMIT (pre=${_qprec9} head=${_qh9}) — L9's red-ability is unproven"; FAIL=$((FAIL+1))
    fi
  else
    echo "  ❌ L9 non-vacuity: the reset-removal mutation did not apply, so L9's red-ability is unproven"; FAIL=$((FAIL+1))
  fi

  # ── L6: merge-one.sh takes it FIRST, and releases it on EVERY exit ───────────
  # ⛔ A primitive nobody calls is not an exclusion. These are ORDER pins on the shipped script: the
  # acquisition must precede the paid reviewer (`run_agent` for the review prompt), and the EXIT trap
  # must release it — a landing claim taken but never released makes the PR unlandable fleet-wide for
  # the whole lease, strictly worse than the duplicate it prevents.
  _lacq="$(grep -n 'claim_pr_acquire "\$REPO" "\$PR"' "$MERGE" | head -1 | cut -d: -f1)"
  _lrev="$(grep -n '^# ── 1) fresh-context review' "$MERGE" | head -1 | cut -d: -f1)"
  if [ -n "$_lacq" ] && [ -n "$_lrev" ] && [ "$_lacq" -lt "$_lrev" ]; then
    echo "  ✅ L6 landing: merge-one.sh acquires the landing claim (line $_lacq) BEFORE the paid reviewer (line $_lrev)"; PASS=$((PASS+1))
  else
    echo "  ❌ L6 landing: the landing claim is acquired at [$_lacq] but the reviewer block starts at [$_lrev] — the second box would pay for a review it cannot land"; FAIL=$((FAIL+1))
  fi
  if grep -qF 'release_claim_bounded; release_pr_claim_bounded; rm -f "$CLAIM"' "$MERGE"; then
    echo "  ✅ L6 landing: the EXIT trap releases BOTH claims (head first, then the PR-wide ref, lock last)"; PASS=$((PASS+1))
  else
    echo "  ❌ L6 landing: the EXIT trap does not release the landing claim — a taken-but-unreleased pr-<N> freezes the PR for the whole lease"; FAIL=$((FAIL+1))
  fi
  # …and the refusal path must exit BEFORE the reviewer rather than at the end of the run.
  if awk '/landing claim REFUSED/{f=1} f&&/^ *exit 0/{print "early"; exit} f&&/1\) fresh-context review/{exit}' "$MERGE" | grep -q early; then
    echo "  ✅ L6 landing: a refused landing claim exits before the review, so the loser pays nothing"; PASS=$((PASS+1))
  else
    echo "  ❌ L6 landing: the refusal does not exit promptly — a refused box would still run the paid review"; FAIL=$((FAIL+1))
  fi
  # The old deployed claims.sh (no claim_pr_acquire) must be a NAMED state in the log, not silence.
  if grep -qF 'defines no claim_pr_acquire' "$MERGE"; then
    echo "  ✅ L6 landing: a pre-#1952 \$O/claims.sh is reported in the log with its remedy, never silently degraded"; PASS=$((PASS+1))
  else
    echo "  ❌ L6 landing: a missing claim_pr_acquire degrades silently — the box cannot tell it lost the per-PR fence"; FAIL=$((FAIL+1))
  fi

  # ── L7: the WIRING, DRIVEN — a static pin cannot see a branch that never runs ──────────
  # ⛔ L6 proves the code is ORDERED correctly; it does not prove the block EXECUTES. So extract
  # `release_pr_claim_bounded` plus the landing block from the shipped merge-one.sh and run it
  # against a stubbed `$O/claims.sh` that answers a chosen rc. Each arm of the `case` is a real
  # consequence: a refusal must exit BEFORE the review (nothing paid), and a success must leave the
  # PR-wide ref RELEASED on the way out (a claim that outlives its worker freezes the PR for the
  # whole lease — strictly worse than the duplicate it prevents).
  _ls="$(grep -n '^if \[ -f "\$_M1_MOD/claims.sh" \]; then' "$MERGE" | head -1 | cut -d: -f1)"
  # ⛔ THE END ANCHOR IS THE NEXT BLOCK, NOT THE TRAP LINE. Anchoring the extraction on the trap made
  # a MISSING trap read as "could not extract" — the right verdict for the wrong reason, and it
  # named the extraction rather than the defect. The head-claim block always follows, so that is the
  # boundary; the trap itself is then asserted separately, by name.
  _lh="$(grep -nF 'if [ -n "${HEAD:-}" ] && [ -f "$_M1_MOD/claims.sh" ]; then' "$MERGE" | head -1 | cut -d: -f1)"
  if [ -n "$_ls" ] && [ -n "$_lh" ] && [ "$_ls" -lt "$_lh" ]; then
    # ⛔ `_M1_MOD` IS PREPENDED, NOT ASSUMED (fresh-context review of #3846). The shipped landing block
    # resolves its module home from `$_M1_MOD` (the work root, declared ABOVE the extracted range), so
    # the driven fragment needs that name bound — otherwise every arm below reads `[ -f "/claims.sh" ]`,
    # skips the block, and PASSES BY ABSENCE. Binding it to the sandbox's own `O` is what the drivers
    # below already intend.
    { echo '_M1_MOD="${_M1_MOD:-$O}"'
      sed -n '/^release_pr_claim_bounded() {/,/^}/p' "$MERGE"
      sed -n "${_ls},$((_lh - 1))p" "$MERGE"; } > "$TMP/landdrive.sh"
  else
    : > "$TMP/landdrive.sh"
  fi
  if bash -n "$TMP/landdrive.sh" 2>/dev/null && grep -q 'claim_pr_acquire "\$REPO"' "$TMP/landdrive.sh"; then
    if grep -qF 'trap '\''release_pr_claim_bounded; rm -f "$CLAIM"'\'' EXIT' "$TMP/landdrive.sh"; then
      echo "  ✅ L7 landing: the landing block WIDENS the EXIT trap itself, before anything inside it can exit"; PASS=$((PASS+1))
    else
      echo "  ❌ L7 landing: the landing block does not set its own EXIT trap — every refusal and park after it would strand pr-<N> for the whole lease"; FAIL=$((FAIL+1))
    fi
    # ⛔ AND IT MUST BE WIDENED **ABOVE THE ACQUIRE**. Presence alone is not the property: installed
    # below `claim_pr_acquire` (where this shipped, P2 of the 2026-10-17 review) there is a window in
    # which the remote ref ALREADY EXISTS and the trap in force is still the old `rm -f "$CLAIM"`, so
    # a TERM there strands pr-<N> for the whole lease. Order pin, on the shipped script.
    _ltrap="$(grep -nF 'trap '\''release_pr_claim_bounded; rm -f "$CLAIM"'\'' EXIT' "$MERGE" | head -1 | cut -d: -f1)"
    if [ -n "$_ltrap" ] && [ -n "$_lacq" ] && [ "$_ltrap" -lt "$_lacq" ]; then
      echo "  ✅ L7 landing: the widened trap is installed at line $_ltrap, ABOVE the acquire at line $_lacq — no unguarded window"; PASS=$((PASS+1))
    else
      echo "  ❌ L7 landing: the widened trap is at [$_ltrap] but the acquire is at [$_lacq] — a TERM in between runs the OLD trap and strands pr-<N> for the whole lease"; FAIL=$((FAIL+1))
    fi
    # drive_landing <rc> — run the extracted block with a claims.sh stub that returns <rc>.
    # ⛔ `trap - EXIT` FIRST: a `( )` subshell that inherited this suite's `rm -rf "$TMP"` trap would
    # delete the sandbox on exit — and the block is supposed to REPLACE that trap, so the reset also
    # proves the widening happens before any exit inside it.
    drive_landing() {
      local rcode="$1" d="$TMP/land-$1"
      rm -rf "$d"; mkdir -p "$d/O/state"
      cat > "$d/O/claims.sh" <<SH
claim_pr_acquire() { CLAIM_COMMIT=deadbeefcafe; CLAIM_RESULT="acquired refs/claims/pr-\$2"; return $rcode; }
claim_pr_release() { echo "released \$2" >> "$d/released"; return 0; }
SH
      ( set +e
        trap - EXIT
        O="$d/O"; PR=9001; REPO="$d/repo"; L="$d/merge"; CLAIM="$d/O/state/mergeclaim-9001.lock"
        PR_OWN=""; PR_RC=0; CROSS_OWN=""; CROSS_RC=0
        # shellcheck source=/dev/null
        . "$TMP/landdrive.sh"
        echo fell-through-into-the-review ) > "$d/out" 2>&1
      echo "$?" > "$d/rc"
    }
    drive_landing 1
    eqv "L7 landing (driven): a REFUSED landing claim makes merge-one.sh exit 0 before the review" "0" "$(cat "$TMP/land-1/rc")"
    if grep -qF 'fell-through-into-the-review' "$TMP/land-1/out"; then
      echo "  ❌ L7 landing (driven): rc=1 fell THROUGH the block — the loser would run the paid review anyway"; FAIL=$((FAIL+1))
    else
      echo "  ✅ L7 landing (driven): rc=1 never reaches the review (the loser pays nothing)"; PASS=$((PASS+1))
    fi
    if grep -q 'landing claim REFUSED' "$TMP/land-1/merge.log" 2>/dev/null; then
      echo "  ✅ L7 landing (driven): the refusal names the holder in the worker's own log"; PASS=$((PASS+1))
    else
      echo "  ❌ L7 landing (driven): no 'landing claim REFUSED' line in the log — an operator would see an unexplained exit"; FAIL=$((FAIL+1))
    fi
    if [ -e "$TMP/land-1/released" ]; then
      echo "  ❌ L7 landing (driven): a REFUSED claim was released — releasing a ref this box never held is how a loser deletes a winner's claim"; FAIL=$((FAIL+1))
    else
      echo "  ✅ L7 landing (driven): a refused claim is left alone (nothing to fence on, nothing deleted)"; PASS=$((PASS+1))
    fi
    drive_landing 0
    if grep -q 'landing claim: acquired' "$TMP/land-0/merge.log" 2>/dev/null; then
      echo "  ✅ L7 landing (driven): an ACQUIRED landing claim is recorded with its lease in the log"; PASS=$((PASS+1))
    else
      echo "  ❌ L7 landing (driven): an acquired claim is not logged — the fleet's only record of who holds the PR is missing"; FAIL=$((FAIL+1))
    fi
    eqv "L7 landing (driven): the EXIT trap RELEASES the landing claim (a claim that outlives its worker freezes the PR)" "released 9001" "$(cat "$TMP/land-0/released" 2>/dev/null)"
    # ── L8: THE WINDOW ITSELF, DRIVEN — a TERM *during* the acquire ───────────────────────────────
    # ⛔ L6/L7 pin the ORDER; neither can see what a signal does inside the window. The stub below
    # TERMs its own process from inside `claim_pr_acquire` — i.e. AFTER the remote CAS has succeeded
    # and BEFORE the caller can run any `case` arm — which is exactly the shape the P2 finding
    # described. merge-one.sh's TERM handler (`trap 'exit 143' TERM`) is installed here because the
    # extracted range starts below it. A claim that exists on the remote and is never released is
    # the failure: `pr-<N>` stays held for the whole lease and no box can land the PR.
    # ⛔ `$BASHPID`, NOT `$$`: inside a `( )` subshell `$$` is still the PARENT suite's pid, so the
    # first version of this test TERM'd the test runner itself. The signal has to land on the process
    # running the block — which is what a launchd/systemd TERM lands on in production.
    drive_landing_term() {
      local d="$TMP/land-term"
      rm -rf "$d"; mkdir -p "$d/O/state"
      cat > "$d/O/claims.sh" <<SH
claim_pr_acquire() { CLAIM_COMMIT=deadbeefcafe; CLAIM_RESULT="acquired refs/claims/pr-\$2"; kill -TERM \$BASHPID; return 0; }
claim_pr_release() { echo "released \$2" >> "$d/released"; return 0; }
SH
      ( set +e
        trap - EXIT
        trap 'exit 143' TERM
        O="$d/O"; PR=9001; REPO="$d/repo"; L="$d/merge"; CLAIM="$d/O/state/mergeclaim-9001.lock"
        PR_OWN=""; PR_RC=0; CROSS_OWN=""; CROSS_RC=0; CLAIM_COMMIT=""
        # shellcheck source=/dev/null
        . "$TMP/landdrive.sh"
        echo fell-through-into-the-review ) > "$d/out" 2>&1
      echo "$?" > "$d/rc"
    }
    drive_landing_term
    eqv "L8 landing (driven): a TERM inside claim_pr_acquire terminates the worker (exit 143)" "143" "$(cat "$TMP/land-term/rc")"
    eqv "L8 landing (driven): …and the landing claim it HAD ALREADY PUSHED is released on the way out" "released 9001" "$(cat "$TMP/land-term/released" 2>/dev/null)"
    if grep -qF 'fell-through-into-the-review' "$TMP/land-term/out"; then
      echo "  ❌ L8 landing (driven): the TERM did not terminate the worker — it resumed the command loop"; FAIL=$((FAIL+1))
    else
      echo "  ✅ L8 landing (driven): the TERM does not resume the block (no review is paid after it)"; PASS=$((PASS+1))
    fi

    # ── L10: a STALE CLAIM_COMMIT must not become the landing release fence ────────────────────
    # ⛔ THE FALLBACK THAT CLOSES L8's WINDOW HAS A SUCCESSOR PROBLEM, AND THIS PINS IT. Once the
    # landing `case` has run, `PR_OWN` is authoritative — but `CLAIM_COMMIT` is a claims.sh GLOBAL that
    # the HEAD claim (which runs below the landing block) overwrites. On a landing attempt that pushed
    # NOTHING (rc=2 from a pre-push branch) an ungated fallback would read the HEAD commit as the
    # landing release fence: the release is refused by `--force-with-lease` (the lease names a commit
    # belonging to another ref), the log blames a claim that is not this one, and an operator chasing
    # it is sent to the wrong ref. Driven: run the block with rc=2 and no commit, then simulate the
    # head acquire having set CLAIM_COMMIT, and exit THROUGH the trap. The release must NOT happen;
    # the same run in the UNGATED shape (PR_RESOLVED never set) must release, which is what makes this
    # assertion discriminate rather than pass by absence.
    drive_landing_stale() { # drive_landing_stale <resolved:0|1> <dir>
      local resolved="$1" d="$2"
      rm -rf "$d"; mkdir -p "$d/O/state"
      cat > "$d/O/claims.sh" <<SH
claim_pr_acquire() { CLAIM_COMMIT=""; CLAIM_RESULT="could not build claim commit"; return 2; }
claim_pr_release() { echo "released \$3" >> "$d/released"; return 0; }
SH
      ( set +e
        trap - EXIT
        O="$d/O"; PR=9001; REPO="$d/repo"; L="$d/merge"; CLAIM="$d/O/state/mergeclaim-9001.lock"
        PR_OWN=""; PR_RC=0; CROSS_OWN=""; CROSS_RC=0; CLAIM_COMMIT=""
        # shellcheck source=/dev/null
        . "$TMP/landdrive.sh"
        # the window/classifier mark is the object under test: 1 = the landing case already ran.
        PR_RESOLVED="$resolved"
        # …and the HEAD claim, which runs AFTER the landing block, overwrites the global.
        CLAIM_COMMIT=HEADCOMMITdeadbeef
        exit 0 ) > "$d/out" 2>&1
    }
    drive_landing_stale 1 "$TMP/land-stale"
    if [ -e "$TMP/land-stale/released" ]; then
      echo "  ❌ L10 landing (driven): a CLASSIFIED landing attempt (rc=2, nothing pushed) released on the HEAD claim's commit $(cat "$TMP/land-stale/released") — the doomed release names the wrong ref and the wrong claim"; FAIL=$((FAIL+1))
    else
      echo "  ✅ L10 landing (driven): once the landing case has run, a later CLAIM_COMMIT cannot supply the release fence — nothing of the head claim is touched"; PASS=$((PASS+1))
    fi
    drive_landing_stale 0 "$TMP/land-window"
    if grep -qF 'HEADCOMMITdeadbeef' "$TMP/land-window/released" 2>/dev/null; then
      echo "  ✅ L10 non-vacuity: in the SIGNAL WINDOW (before the case runs) the same CLAIM_COMMIT IS used as the fence — so L10's red-ability is real, and the two states are distinguishable"; PASS=$((PASS+1))
    else
      echo "  ❌ L10 non-vacuity: with the landing attempt still UNCLASSIFIED the fallback did not fire — the window L8 exists for is unguarded, so L10 proves nothing"; FAIL=$((FAIL+1))
    fi
  else
    echo "  ❌ L7 landing (driven): could not extract the landing block from merge-one.sh — the wiring is unproven"; FAIL=$((FAIL+1))
  fi
fi

# ── L11: THE RAIL MUST ACTUALLY RECEIVE THE HOLD-PROOF TOKEN ─────────────────────────────────
# ⛔ NOTHING ELSE IN THIS TREE CAN SEE THIS, AND THE FAILURE IS TOTAL (agent-infra#2095 review, P0).
# `admin-merge.sh:11738` refuses EVERY merge with `REFUSED [hold-proof] … reason=no-token` when
# `CLAIM_ACTION_CLAIMS_SH` arrives but `CLAIM_ACTION_HEAD_TOKEN` does not — an outage of the fleet's
# only merge path, on all three ingresses (the controller's `merge-<PR>`, `fix-one.sh`'s re-review,
# `chain-merge.sh`), reported by the rail as a CLAIMS fault. `claim-action-proof.test.sh` drives
# `claim_action_proof` DIRECTLY and never runs `merge-one.sh`, so it cannot catch this; L7 extracts
# the LANDING block, which stops above the rail invocation. The shape that shipped was an
# UNPINNED PASS-THROUGH, which is why every other suite stayed green over it.
# ⛔ AND THE SHAPE IS INVISIBLE BY CONSTRUCTION: bash ends a `\`-continued command list at an
# unescaped newline following a line that is ENTIRELY a comment, and the element that comment line
# follows is then DISCARDED. So a comment placed after `CLAIM_ACTION_HEAD_TOKEN="${CROSS_OWN:-}" \`
# swallowed the TOKEN while every element BELOW the comment still arrived — the rail's
# `[ -n "$CLAIM_ACTION_CLAIMS_SH" ]` gate was still entered and the refusal still fired.
# Two arms: a STATIC guard (no comment inside the element list, so re-introducing one reddens by
# name) and a DRIVEN one (a stub `$RAIL` records the env it was actually handed — `hardware`, not a
# grep over the source, because a grep cannot see what bash does with the continuation).
_rb_s="$(grep -n 'if ( cd "$REPO" && \\' "$MERGE" | head -1 | cut -d: -f1)"
_rb_e="$(grep -nF 'bash "$RAIL" "$PR" --repo "$OR" -- --squash ) >> "$L.log" 2>&1; then' "$MERGE" | head -1 | cut -d: -f1)"
if [ -n "$_rb_s" ] && [ -n "$_rb_e" ] && [ "$_rb_s" -lt "$_rb_e" ]; then
  # (a) STATIC: nothing between the anchor and the rail invocation may be a comment line.
  if sed -n "$((_rb_s + 1)),${_rb_e}p" "$MERGE" | grep -qE '^[[:space:]]*#'; then
    echo "  ❌ L11 the rail invocation carries a COMMENT inside its \`\\\`-continued element list (merge-one.sh:$_rb_s-$_rb_e) — bash DISCARDS the element above it, so a comment after an assignment silently swallows that assignment"; FAIL=$((FAIL+1))
  else
    echo "  ✅ L11 no comment sits inside the rail invocation's continued element list — every element survives"; PASS=$((PASS+1))
  fi
  # (b) DRIVEN: extract the invocation verbatim, bind what the real caller binds, and let a stub
  # `$RAIL` print what it received. The `then` body is not part of the pin — substituting `:` keeps
  # the extract to the CONDITION that builds the environment, which is the object under test.
  { echo '_M1_MOD="${_M1_MOD:-$O}"'
    sed -n "${_rb_s},${_rb_e}p" "$MERGE"
    echo '    :'
    echo 'fi'; } > "$TMP/raildrive.sh"
  # drive_rail <cross_own> <dir> — CROSS_OWN is the fencing token the caller computed; passing it in
  # (rather than setting it inside) is what makes the EMPTY case a real non-vacuity control.
  drive_rail() {
    local cross="$1" d="$2"
    rm -rf "$d"; mkdir -p "$d/O/state" "$d/repo"
    # The stub prints UNSET differently from EMPTY on purpose: an empty token is DELIBERATE here (a
    # lane that reached the rail without a head claim cannot prove ownership, and the rail must
    # refuse it), while an UNSET one means the assignment was discarded — which is the defect.
    cat > "$d/rail.sh" <<'SH'
printf 'head_token=[%s] claims_sh=[%s] repo=[%s]\n' \
  "${CLAIM_ACTION_HEAD_TOKEN-<UNSET>}" "${CLAIM_ACTION_CLAIMS_SH-<UNSET>}" "${CLAIM_ACTION_REPO-<UNSET>}"
SH
    ( trap - EXIT
      O="$d/O"; REPO="$d/repo"; PR=9001; OR=acme/widget; RAIL="$d/rail.sh"
      L="$d/merge"; RC_N=1; CROSS_OWN="$cross"
      # shellcheck source=/dev/null
      . "$TMP/raildrive.sh" ) > "$d/out" 2>&1
  }
  if bash -n "$TMP/raildrive.sh" 2>/dev/null \
     && grep -qF 'CLAIM_ACTION_HEAD_TOKEN="${CROSS_OWN:-}"' "$TMP/raildrive.sh"; then
    drive_rail deadbeefcafe "$TMP/rail-tok"
    # ⛔ THE STUB'S OUTPUT LANDS IN `$L.log`, NOT ON THE SUITE'S STDOUT: the shipped invocation
    # redirects its whole subshell there, so that log IS the rail's witness — the same place an
    # operator would read the refusal from.
    _rseen="$(grep -m1 '^head_token=' "$TMP/rail-tok/merge.log" 2>/dev/null)"
    if [ -z "$_rseen" ]; then
      echo "  ❌ L11 the stub rail was never invoked by the extracted block — the pin proves nothing"; FAIL=$((FAIL+1))
    else
      case "$_rseen" in
        *'head_token=[deadbeefcafe]'*) echo "  ✅ L11 the rail RECEIVES CLAIM_ACTION_HEAD_TOKEN (the hold-proof fencing token) from merge-one.sh"; PASS=$((PASS+1)) ;;
        *) echo "  ❌ L11 the rail did NOT receive the head claim token — got [$_rseen] while CROSS_OWN=deadbeefcafe. admin-merge.sh:11738 then refuses EVERY merge with 'REFUSED [hold-proof] … reason=no-token'"; FAIL=$((FAIL+1)) ;;
      esac
      case "$_rseen" in
        *"claims_sh=[$TMP/rail-tok/O/claims.sh]"*) echo "  ✅ L11 …and CLAIM_ACTION_CLAIMS_SH beside it (which is WHY a lost token reaches the rail's gate instead of skipping it)"; PASS=$((PASS+1)) ;;
        *) echo "  ❌ L11 CLAIM_ACTION_CLAIMS_SH did not reach the rail — got [$_rseen]"; FAIL=$((FAIL+1)) ;;
      esac
      case "$_rseen" in
        *"repo=[$TMP/rail-tok/repo]"*) echo "  ✅ L11 …and CLAIM_ACTION_REPO, so the proof is bound to the repo being merged"; PASS=$((PASS+1)) ;;
        *) echo "  ❌ L11 CLAIM_ACTION_REPO did not reach the rail — got [$_rseen]"; FAIL=$((FAIL+1)) ;;
      esac
    fi
    # NON-VACUITY: an empty CROSS_OWN must reach the rail as an EMPTY token, NOT as `<UNSET>`. If the
    # three arms above could pass from the driver's own environment rather than through the block,
    # this reads `<UNSET>` too and reddens — and separately, the deliberate empty-token refusal is
    # pinned as a behaviour rather than left to a comment.
    drive_rail "" "$TMP/rail-empty"
    _rese="$(grep -m1 '^head_token=' "$TMP/rail-empty/merge.log" 2>/dev/null)"
    case "$_rese" in
      *'head_token=[]'*) echo "  ✅ L11 non-vacuity: an EMPTY CROSS_OWN reaches the rail as an empty token (refused by the rail), not as an unset one"; PASS=$((PASS+1)) ;;
      *) echo "  ❌ L11 non-vacuity: an empty CROSS_OWN did not present as an empty token — got [$_rese], so the three arms above may be passing from the driver's environment, not through the block"; FAIL=$((FAIL+1)) ;;
    esac
  else
    echo "  ❌ L11 could not extract the rail invocation from merge-one.sh (anchors: [$_rb_s]/[$_rb_e]) — the hold-proof's delivery is unproven"; FAIL=$((FAIL+1))
  fi
else
  echo "  ❌ L11 could not locate the rail invocation in merge-one.sh (anchors: [$_rb_s]/[$_rb_e]) — an anchor moved, so the hold-proof's delivery is unproven rather than passing"; FAIL=$((FAIL+1))
fi

echo "=== NO TIME BOUND, NO AGE-BASED RELEASE (owner ruling, 2026-10-18 — #2099) ==="
# ⛔ THIS SECTION REPLACES agent-infra#2040's bounded-gate suite. #2040 built an age/land/youngest-evidence
# RELEASE of the merge-priority gate; the owner's ruling has no such arm ("Only when NO un-owned PR
# remains may the dispatcher create new work by picking issues"), so the machinery — mp_reason's
# evidence clauses, mp_release, mp_bound_released, mp_released_until/marker, mp_block_marker and
# unowned_youngest_age_min — was removed at merge. What replaces it is a NAME for a stalled drain
# plus an ABSENCE PIN below, so the arm cannot return silently.
if grep -qE 'mp_release|mp_bound_released|mp_released_until|mp_released_marker|mp_block_marker|released_until' "$ORCH"; then
  echo "  ❌ the age-based RELEASE machinery is back in the controller — that reverses #2099"; FAIL=$((FAIL+1))
else
  echo "  ✅ no release machinery in the controller (absence pin over the whole file)"; PASS=$((PASS+1))
fi
# …and the GATE ITSELF is driven with that tunable set to a pathological value: a release arm keyed on
# it would return EMPTY here, which these two cases would catch.
MERGE_PRIORITY_MAX_AGE_MIN=1
ck "the tunable cannot release the gate: 3 un-owned with a 1m window -> still DRAIN" 3 1 1 gate
ck "…and with no lane at all"                                                        3 0 0 gate

echo "=== the repo surface: derived from the checkout, never a standing literal (P1 of the epilogue) ==="
# The guard counted ANOTHER repo's PR queue for hours because `OR` was an independent literal. The
# parse is the fix, so it is DRIVEN — every shape, including the ones that must be REFUSED.
SLUG="$HERE/repo-slug.sh"
if bash -n "$SLUG" 2>/dev/null; then
  _slug() { ( . "$SLUG"; repo_slug_from_remote "$1" ); }
  eqv "https origin -> owner/name"                    "acme/widget" "$(_slug https://github.com/acme/widget.git)"
  eqv "https origin without .git -> owner/name"        "acme/widget" "$(_slug https://github.com/acme/widget)"
  eqv "scp-style ssh origin -> owner/name"             "acme/widget" "$(_slug git@github.com:acme/widget.git)"
  eqv "ssh:// origin with a user -> owner/name"        "acme/widget" "$(_slug ssh://git@github.com/acme/widget.git)"
  eqv "a LOCAL PATH remote is REFUSED (empty)"         ""            "$(_slug /tmp/foo)"
  eqv "a file:// remote is REFUSED (empty)"            ""            "$(_slug file:///srv/mirror.git)"
  eqv "a remote with no owner is REFUSED (empty)"      ""            "$(_slug https://github.com/widget.git)"
  eqv "an empty remote is REFUSED (empty)"             ""            "$(_slug '')"
  eqv "an ssh:// origin with an explicit PORT -> owner/name" "acme/widget" "$(_slug ssh://git@github.com:22/acme/widget.git)"
  eqv "an http origin on a self-hosted port -> owner/name"   "owner/name"  "$(_slug http://ghe.local:8080/owner/name.git)"
  eqv "a deep path (…/owner/name/tree/main) is REFUSED"      ""           "$(_slug https://github.com/owner/name/tree/main)"
  eqv "a QUERY string is REFUSED, never carried into gh --repo" ""        "$(_slug 'https://github.com/acme/widget?tab=1')"
  eqv "a .git/ remote (slash AFTER .git) -> owner/name"      "acme/widget" "$(_slug https://github.com/acme/widget.git/)"
  eqv "https with a user:token authority -> owner/name"       "acme/widget" "$(_slug https://user:tok@github.com/acme/widget.git)"
  eqv "an explicit OR that is not owner/name is REFUSED"      ""            "$( ( . "$SLUG"; derive_or "$HERE/../.." garbage ) )"
  # ⛔ AND THE RETURN CODE SAYS WHICH FAILURE IT IS (review round 8, P1). Conflated with "the origin
  # cannot be parsed", an invalid pin fell back to the hardcoded literal — #2040 itself — so rc 2 is
  # the whole difference between "refuse the operator's typo" and "grade a repo nobody named".
  eqv "an invalid explicit OR returns rc=2 (a config error, not an underivable origin)" \
      "rc=2" "$( ( . "$SLUG"; derive_or "$HERE/../.." garbage ) >/dev/null 2>&1; echo "rc=$?" )"
  eqv "a valid explicit OR returns rc=0" \
      "rc=0" "$( ( . "$SLUG"; derive_or "$HERE/../.." other/repo ) >/dev/null 2>&1; echo "rc=$?" )"
  # …and an explicit OR still WINS over the checkout (a cell that grades another queue says so).
  eqv "an explicit OR overrides the checkout"          "other/repo"  "$( ( . "$SLUG"; derive_or "$HERE/../.." other/repo ) )"
else
  echo "  FAIL repo-slug.sh does not parse"; FAIL=$((FAIL+1))
fi

echo
echo "=== CROSS-PARSER LOCKSTEP: the supervisor's check-time parser and repo-slug.sh agree ==="
# ⛔ TWO PARSERS EXIST ON PURPOSE, AND THEY MUST ANSWER THE SAME (review finding P2-3 for #2124).
# `repo-slug.sh` is what the CONTROLLER and the POOL read; `cloud-cell-supervisor.sh` has its own
# `queue_repo_from_url`, kept separate because its answer is interpolated into a tmux command string
# and must satisfy `safe_argv` BY CONSTRUCTION, at a lifecycle point (`check`/`start`) that runs
# before `$O` is seeded. What must NOT happen is the two drifting apart: the supervisor's parse is
# the value that reaches the controller session as `OR`, and `orch-loop.sh` uses an explicit `OR` AS
# GIVEN (OR_EXPLICIT wins), so a divergence is decided by the parser nobody re-checks.
# So both SHIPPED functions are DRIVEN over one shape table. An empty extraction cannot pass: every
# row asserts an EXPECTED value, not merely that the two agree, so a missing function (empty output)
# reddens row one.
# ⛔ AND THE TABLE COVERS THE FAMILY THE GATE WAS BLIND TO (review round 2, P2). The 22 rows below held
# while both parsers still DISAGREED on a leading EMPTY path segment: `queue_repo_from_url` normalised
# `git@host:/owner/name.git` / `https://host//owner/name.git` into a slug, while `repo-slug.sh` refused
# them (`/*`). That is why the last four rows exist — each is a shape an operator can produce and each
# is asserted as a REFUSAL, so a parser that starts repairing the segment again reddens HERE instead of
# shipping a green "the two agree" over two different answers.
CSUP="$HERE/../cloud-cell-supervisor.sh"   # scripts/cloud-cell-supervisor.sh, beside the harness dir
_ifn="$(sed -n '/^queue_repo_from_url()/,/^}/p' "$CSUP" 2>/dev/null)"
if [ -z "$_ifn" ] || ! bash -n "$CSUP" 2>/dev/null; then
  echo "  ❌ could not extract queue_repo_from_url from $CSUP — the cross-parser lockstep is ungraded"
  FAIL=$((FAIL+1))
else
  _sup() { ( eval "$_ifn"; queue_repo_from_url "$1" ); }
  _slugx() { ( . "$SLUG"; repo_slug_from_remote "$1" ); }
  # shape|expected  (an empty expected = MUST BE REFUSED by both)
  while IFS='|' read -r _shp _want; do
    [ -n "$_shp" ] || continue
    case "$_shp" in '#'*) continue ;; esac            # in-table comment, not a shape
    _a="$(_slugx "$_shp")"; _b="$(_sup "$_shp")"
    if [ "$_a" = "$_want" ] && [ "$_b" = "$_want" ]; then
      echo "  ok [$_shp] -> ${_want:-<refused>} in both parsers"; PASS=$((PASS+1))
    else
      echo "  ❌ [$_shp] want '${_want:-<refused>}' — repo-slug.sh said '${_a:-<refused>}', supervisor said '${_b:-<refused>}'"
      FAIL=$((FAIL+1))
    fi
  done <<'SHAPES'
https://github.com/acme/widget.git|acme/widget
https://github.com/acme/widget|acme/widget
git@github.com:acme/widget.git|acme/widget
ssh://git@github.com/acme/widget.git|acme/widget
ssh://git@github.com:22/acme/widget.git|acme/widget
http://ghe.local:8080/owner/name.git|owner/name
https://user:tok@github.com/acme/widget.git|acme/widget
https://github.com/acme/widget.git/|acme/widget
git@github.com:acme/widget|acme/widget
https://github.com/widget.git|
https://github.com/owner/name/tree/main|
https://github.com/acme/widget?tab=1|
https://github.com/acme/widget//|
https:///acme/widget.git|
/tmp/foo|
file:///srv/mirror.git|
file://localhost/acme/widget|
ftp://host/acme/widget|
s3://bucket/o/r.git|
/home/u@srv:o/r.git|
rel/path@host:o/r|
user@host:22/acme/widget.git|
# ⛔ LEADING EMPTY PATH SEGMENT — one family, refused by BOTH (review round 2, P2). These four diverged:
# the supervisor repaired the empty segment and derived a slug, repo-slug.sh refused it.
git@github.com:/acme/widget.git|
git@host:/o/r|
https://github.com//acme/widget.git|
ssh://git@github.com:22//acme/widget.git|
SHAPES
fi

echo
echo "=== the PR listing carries the HEAD REF end-to-end (the jq is DRIVEN) ==="
# ⛔ THE ROW FORMAT IS WHAT MAKES OWNERSHIP ANSWERABLE: the live predicate is "a process is in a
# checkout of this PR's head ref", so the head ref has to ride the SAME listing as the count. Drive the
# SHIPPED jq program against real JSON — a revert to `number,headRefOid` rows would leave the branch
# empty and every PR un-owned-by-branch, which is the failure this change removes.
_JQ_PROG="$(grep -o -- "--jq '[^']*'" "$ORCH" | grep 'headRefName' | head -1 | sed "s/^--jq '//; s/'$//")"
if [ -n "$_JQ_PROG" ] && command -v jq >/dev/null 2>&1; then
  eqv "the shipped --jq emits number:headOid:headRef for a normal row" "1 7:abc:feat/x" \
      "$(printf '%s' '[{"number":7,"headRefOid":"abc","headRefName":"feat/x"}]' | jq -r "$_JQ_PROG")"
  case "$(grep -o -- '--json number,headRefOid[,a-zA-Z]*' "$ORCH" | head -1)" in
    *headRefName*) echo "  ok the PR listing ASKS for headRefName in the same read (no second, drifting snapshot)"; PASS=$((PASS+1)) ;;
    *) echo "  FAIL the PR listing does not request headRefName — the predicate is unanswerable"; FAIL=$((FAIL+1)) ;;
  esac
else
  echo "  FAIL the shipped --jq (or jq itself) is unavailable — the predicate's input is unverifiable"; FAIL=$((FAIL+1))
fi

echo "=== the land probe is DRIVEN, not described (the stall line reads it) ==="
# ⛔ `unowned_youngest_age_min` was removed at merge with #2040's release arm (see the absence pin
# above); `mp_recent_land` SURVIVES because the `DRAIN STALLED` diagnostic and `[cap] last_land=`
# both read it, so it must stay driven rather than described.
# ⛔ DRIVEN, NOT DESCRIBED: neither probe was executed by any suite, so a wrong default dir, a wrong
# glob or a wrong token parse stayed green. The fixture is built from the SHIPPED functions and their
# real dependencies (is_num, the mtime reader, the ownership arms) — a missing one makes `bash -n` or
# the probe itself fail loudly instead of returning a plausible empty answer.
{
  ex file_mtime_epoch; ex pr_owned; ex claim_foreign_live; ex claim_selection_verdict; ex claim_live; ex claim_lease_live
  ex unowned_scan; ex unowned_pr_count; ex mp_recent_land
  grep -E '^is_num\(\) \{' "$ORCH"; grep -E '^_this_host\(\) \{' "$ORCH"
} > "$TMP/pr_all.sh"
if bash -n "$TMP/pr_all.sh" 2>/dev/null; then
  PO="$TMP/probeO"; mkdir -p "$PO/state"
  # A REGISTRY THAT ANSWERED AND HOLDS NOTHING (agent-infra#2466): without it the PRs here read
  # `claim-unreadable` and every count is 0 — which is correct behaviour and the wrong fixture.
  : > "$PO/state/claims-snapshot"
  _probe() { ( O="$PO"; WSESS=""; . "$HERE/claims.sh"; . "$TMP/pr_all.sh"; "$@" ); }
  # (1) a landed PR is evidence of progress; nothing else is.
  eqv "no state/merged-*.done -> no land recorded" "" "$(_probe mp_recent_land)"
  : > "$PO/state/merged-1.done"
  [ -n "$(_probe mp_recent_land)" ] \
    && { echo "  ok a state/merged-<PR>.done IS read as a land (dir default, glob, mtime)"; PASS=$((PASS+1)); } \
    || { echo "  FAIL mp_recent_land did not see state/merged-1.done"; FAIL=$((FAIL+1)); }
  # (2) THE ROW FORMAT (`<pr>:<head-sha>:<head-ref>`). The head REF is what makes the live predicate
  # answerable, and the marker key is (pr, head). Both are driven here against the SHIPPED parser.
  printf '7:aaaaaaaaaaaaaaaaaaaa:fix/7-thing 8:bbbbbbbbbbbbbbbbbbbb:fix/8-thing\n' > "$PO/state/last-open-prs"
  # ⛔ THE 3-FIELD ROW: `needsfix-<pr>-<head>` must still match when the row carries a third field.
  # Parsed as `sha="<head>:<ref>"` the marker never matches, so EVERY PR reads unowned and the gate's
  # input is inflated — measured in review.
  : > "$PO/state/needsfix-8-bbbbbbbbbbbbbbbbbbbb"
  # ⛔ AND A MARKER IS NOT OWNERSHIP (the whole change): the 3-field row must PARSE, and the marker
  # must still leave the PR un-owned — a marker authorises a spawn, it does not prove one ran.
  eqv "a 3-FIELD row parses and its findings MARKER alone does not own it (both unowned)" "2" "$(_probe unowned_pr_count 2)"
  rm -f "$PO/state/needsfix-8-bbbbbbbbbbbbbbbbbbbb"
  # …and the HEAD REF alone owns a PR whose branch a live process holds (the whole change): the
  # fixture's live table stands in for the process, as in the ownership section above.
  printf 'fix/7-thing\t/repo/.worktrees/x\t1234\t/repo/.worktrees/x\n' > "$PO/state/live.tsv"
  eqv "a 3-FIELD row whose HEAD REF is held by a live process reads OWNED" "1" \
      "$( ( O="$PO"; LO_SCAN=1; LO_LIVE="$PO/state/live.tsv"; . "$HERE/claims.sh"; . "$TMP/pr_all.sh"; . "$LO"; unowned_pr_count 2 ) )"
  rm -f "$PO/state/live.tsv"
  # ⛔ THE OLDER-ROW TOLERANCE IS KEPT, RE-POINTED: a 2-field row has no branch, so only the local
  # arms can own it — it must parse, never crash and never invent a branch.
  printf '9:cccccccccccccccccccc\n' > "$PO/state/last-open-prs"
  eqv "a 2-FIELD (older-format) row is tolerated (no branch -> both unowned)" "1" "$(_probe unowned_pr_count 1)"
  printf '%s\n' "9" > "$PO/state/last-open-prs"
  eqv "a 1-FIELD row is tolerated too (no crash)" "1" "$(_probe unowned_pr_count 1)"
else
  echo "  FAIL the probe functions did not extract to syntactically valid shell"; FAIL=$((FAIL+1))
fi

echo
echo "=== the dispatch funnel: decomposes, bounds its record's age, and never fabricates ==="
ex dispatch_funnel > "$TMP/fn_dispatch_funnel.sh"
if bash -n "$TMP/fn_dispatch_funnel.sh" 2>/dev/null; then
  FO="$TMP/funnelO"; mkdir -p "$FO/state"
  _funnel() { ( O="$FO"; FUNNEL_MAX_AGE_MIN=30; . "$TMP/fn_dispatch_funnel.sh"; dispatch_funnel "$@" ); }
  # (1) NO record: says UNRECORDED, never "backlog empty" and never a decomposition it lacks.
  out="$(_funnel 0 "READ(223)(9m)" "" 1000000000)"
  case "$out" in *UNRECORDED*) echo "  ok a missing funnel record reads UNRECORDED, not as an empty funnel"; PASS=$((PASS+1)) ;;
    *) echo "  FAIL a missing record produced: $out"; FAIL=$((FAIL+1)) ;; esac
  case "$out" in "[dispatch] [dispatch]"*) echo "  FAIL the line carries the [dispatch] prefix twice"; FAIL=$((FAIL+1)) ;;
    "[dispatch] "*) echo "  ok exactly one [dispatch] prefix (the call sites no longer add their own)"; PASS=$((PASS+1)) ;;
    *) echo "  FAIL the line is not prefixed [dispatch]: $out"; FAIL=$((FAIL+1)) ;; esac
  # (2) a REAL record decomposes: listed -> per-reason counts -> dispatched, and names the held gate.
  printf 'listed=223 judged=6 queued=0 collision=0 landed=0 unjudged=6 skipped_checked=0 skipped_dispatched=0 not_reached=217 limit=6 stop=limit reconciled=1 at=%s\n' 1000000000 > "$FO/state/refresh-funnel"
  printf '1\n2\n3\n' > "$FO/candidates.txt"
  out="$(_funnel 2 "READ(223)(9m)" "load=9>=max_load=8" 1000000000)"
  case "$out" in
    "[dispatch] 223 candidates -> 0 queued, 0 peer-owned (claim), 0 already landed, 6 unjudged (pre-flight), 0 blacklisted (checked), 0 already dispatched, 217 not reached (slot limit: 6 slot(s) filled) -> 2 dispatched | held: load=9>=max_load=8"*)
      echo "  ok the funnel decomposes the pool and names the held gate"; PASS=$((PASS+1)) ;;
    *) echo "  FAIL unexpected funnel line: $out"; FAIL=$((FAIL+1)) ;;
  esac
  # (2b) ⛔ `skipped_landed` IS PART OF THE SUM AND MUST BE PRINTED (review P2, cycle 6). The reader
  # gained the arm in the same PR that taught the WRITER the key, and no fixture drove it: deleting
  # the arm kept this suite green while the line went back to printing parts that sum SHORT of
  # `listed` beside `reconciled=1` — the measured listed=20 / parts=17 shape. The fixture below is
  # the only record in this file that carries the key, so the arm is what makes it pass.
  printf 'listed=20 judged=6 queued=1 collision=0 landed=1 unjudged=4 skipped_checked=0 skipped_dispatched=0 skipped_landed=3 not_reached=11 limit=6 reconciled=1 at=%s\n' 1000000000 > "$FO/state/refresh-funnel"
  out="$(_funnel 0 "READ(20)(1m)" "" 1000000000)"
  case "$out" in
    *"3 already landed (skipped)"*) echo "  ok the funnel reader PRINTS skipped_landed (so the parts sum to listed)"; PASS=$((PASS+1)) ;;
    *) echo "  FAIL a record carrying skipped_landed printed: $out"; FAIL=$((FAIL+1)) ;; esac
  case "$out" in
    *UNRECONCILED*) echo "  FAIL a reconciled record with skipped_landed was flagged UNRECONCILED"; FAIL=$((FAIL+1)) ;;
    *) echo "  ok …and a reconciled record carrying it is not flagged UNRECONCILED"; PASS=$((PASS+1)) ;; esac
  # (3) an UNRECONCILED record is labelled, never rendered as a clean decomposition.
  printf 'listed=223 judged=6 queued=1 collision=0 landed=0 unjudged=1 skipped_checked=0 skipped_dispatched=0 not_reached=217 limit=6 stop=limit reconciled=0 at=%s\n' 1000000000 > "$FO/state/refresh-funnel"
  case "$(_funnel 0 "READ(223)" "" 1000000000)" in *UNRECONCILED*) echo "  ok a record whose parts do not sum is labelled UNRECONCILED"; PASS=$((PASS+1)) ;;
    *) echo "  FAIL an unreconciled record was rendered as clean"; FAIL=$((FAIL+1)) ;; esac
  # (4) AGE-BOUNDED: an old record is REPLACED by its age, never presented as this cycle's numbers.
  printf 'listed=223 judged=6 queued=0 collision=0 landed=0 unjudged=6 skipped_checked=0 skipped_dispatched=0 not_reached=217 limit=6 stop=limit reconciled=1 at=%s\n' $(( 1000000000 - 3600 )) > "$FO/state/refresh-funnel"
  out="$(_funnel 0 "READ(223)")"
  case "$out" in *STALE*) echo "  ok a stale funnel record reads STALE(<age>), not as a fresh decomposition"; PASS=$((PASS+1)) ;;
    *) echo "  FAIL a one-hour-old record printed as this cycle's: $out"; FAIL=$((FAIL+1)) ;; esac
  # (5) A record with NO age field is not "fresh" either — unverifiable is STALE (review round 5).
  printf 'listed=223 judged=6 queued=0 collision=0 landed=0 unjudged=6 skipped_checked=0 skipped_dispatched=0 not_reached=217 limit=6 stop=limit reconciled=1\n' > "$FO/state/refresh-funnel"
  out="$(_funnel 0 "READ(223)")"
  case "$out" in *"STALE(age unknown"*) echo "  ok a record with no usable at= reads STALE(age unknown)"; PASS=$((PASS+1)) ;;
    *) echo "  FAIL a record with no at= printed as this cycle's: $out"; FAIL=$((FAIL+1)) ;; esac
  # (6) …and a FUTURE at= (a clock step-back) is unverifiable too, never "0m old".
  printf 'listed=223 judged=6 queued=0 collision=0 landed=0 unjudged=6 skipped_checked=0 skipped_dispatched=0 not_reached=217 limit=6 stop=limit reconciled=1 at=%s\n' 1000009999 > "$FO/state/refresh-funnel"
  out="$(_funnel 0 "READ(223)" "" 1000000000)"
  case "$out" in *"STALE(age unknown"*) echo "  ok a FUTURE at= is unverifiable (STALE), not a fresh 0m-old decomposition"; PASS=$((PASS+1)) ;;
    *) echo "  FAIL a future at= was read as fresh: $out"; FAIL=$((FAIL+1)) ;; esac
  # (7) ABSENT reconciled= is not "reconciled" — only a writer that recorded 1 has shown the sum.
  printf 'listed=223 judged=6 queued=0 collision=0 landed=0 unjudged=6 skipped_checked=0 skipped_dispatched=0 not_reached=217 limit=6 stop=limit at=%s\n' 1000000000 > "$FO/state/refresh-funnel"
  out="$(_funnel 0 "READ(223)" "" 1000000000)"
  case "$out" in *UNRECONCILED*) echo "  ok a record with no reconciled= field is UNRECONCILED (unverified, not clean)"; PASS=$((PASS+1)) ;;
    *) echo "  FAIL a record with no reconciliation was rendered as clean: $out"; FAIL=$((FAIL+1)) ;; esac
  # (8) an EXISTING but empty record is UNRECORDED(unreadable), not "no pass has recorded one yet".
  : > "$FO/state/refresh-funnel"
  out="$(_funnel 0 "READ(223)" "" 1000000000)"
  case "$out" in *"exists but is unreadable"*) echo "  ok an empty record is reported as unreadable, not as 'no pass yet'"; PASS=$((PASS+1)) ;;
    *) echo "  FAIL an empty record produced: $out"; FAIL=$((FAIL+1)) ;; esac
  # (9) PEER-HELD IS ITS OWN PART, NEVER "not reached (limit)" (review finding P2-1 for #2124). A
  # candidate a recent pass recorded as peer-held is WALKED PAST at no network cost. Until this part
  # existed it was counted nowhere, so the DERIVED `not_reached` bucket absorbed it — and that bucket
  # is the one rendered as "N not reached (limit)", i.e. "raise LIMIT", beside a `limit=` printed at
  # its real value. The record below is the ordinary four-box case: 40 held, 4 judged, 179 remainder.
  printf 'listed=223 judged=4 queued=4 collision=0 landed=0 unjudged=0 skipped_checked=0 skipped_dispatched=0 skipped_collided=40 not_reached=179 limit=24 stop=limit reconciled=1 at=%s\n' 1000000000 > "$FO/state/refresh-funnel"
  out="$(_funnel 4 "READ(223)(9m)" "" 1000000000)"
  case "$out" in
    *"40 peer-held (ledger skip)"*"179 not reached (slot limit: 24 slot(s) filled)"*)
      echo "  ok peer-held work is its own part, and not_reached names the SLOT budget that stopped it"; PASS=$((PASS+1)) ;;
    *"179 not reached (slot limit"*) echo "  FAIL peer-held rows were absorbed into not reached: $out"; FAIL=$((FAIL+1)) ;;
    *) echo "  FAIL the funnel did not render the peer-held part: $out"; FAIL=$((FAIL+1)) ;; esac
  # ── agent-infra#2183: THE LARGEST BUCKET MUST CARRY A MEASURED CAUSE ────────────────────────
  # `not_reached` is DERIVED, so before `stop=` existed this line asserted `(limit)` — "raise LIMIT" —
  # about a pass whose `limit=` it printed at its real value in the same sentence, and whose actual
  # stop was usually the RUN BUDGET (pre-flight runs, a different budget). Measured on cell-1,
  # 2026-10-20: 183 of 195 candidates "not reached (limit)" where twelve pre-flight runs could not
  # answer. Each case below drives THE SHIPPED READER over a record written by THE SHIPPED WRITER's
  # key set, so a reader that keeps printing `(limit)` reddens.
  printf 'listed=195 judged=12 queued=0 collision=0 landed=0 unjudged=12 skipped_checked=0 skipped_dispatched=0 skipped_collided=0 not_reached=183 limit=6 reconciled=1 stop=run_budget unusable=issue-assignee-holder:12 checked_released=3 checked_unjustified=5 stop_conflict=0 reason_conflict=0 skipped_checked_claim_unknown=5 at=%s\n' 1000000000 > "$FO/state/refresh-funnel"
  out="$(_funnel 0 "READ(195)" "" 1000000000)"
  case "$out" in
    *"183 not reached (run budget: 12 pre-flight run(s) spent, 12 unjudged)"*)
      echo "  ok the not-reached bucket names the RUN BUDGET and the runs it spent (not '(limit)')"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ the not-reached bucket still does not name its measured cause: $out"; FAIL=$((FAIL+1)) ;; esac
  case "$out" in
    *"(limit)"*) echo "  ❌ the line still asserts '(limit)' beside a pass stopped on the run budget: $out"; FAIL=$((FAIL+1)) ;;
    *) echo "  ok no invented '(limit)' cause is printed"; PASS=$((PASS+1)) ;; esac
  case "$out" in
    *"— failing surface: issue-assignee-holder:12"*)
      echo "  ok the failing SURFACE is named with its occurrence count"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ the record does not say WHICH surface could not be read: $out"; FAIL=$((FAIL+1)) ;; esac
  case "$out" in
    *"— 3 released from checked"*"— UNPROVEN suppression: 5 checked entr(ies) with no proven fact"*)
      echo "  ok the release and the UNPROVEN suppression are both shown, not folded into the totals"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ the release/unproven facts are missing from the line: $out"; FAIL=$((FAIL+1)) ;; esac
  # ⛔ A FAILED REWRITE IS NOT "NOTHING WAS RELEASED" (review P2, #2183). The writer publishes
  # `checked_released=-` when the atomic `checked.txt` rewrite failed — the entries ARE still
  # suppressed and their number is unknown. Rendering that as nothing made a failed release
  # indistinguishable from a quiet pass on the one line an operator reads; the only contradicting
  # evidence was a WARN in the refresh log, which the dispatch reader never sees.
  printf 'listed=195 judged=0 queued=0 collision=0 landed=0 unjudged=0 skipped_checked=0 skipped_dispatched=0 not_reached=195 limit=6 reconciled=1 stop=limit checked_released=- at=%s\n' 1000000000 > "$FO/state/refresh-funnel"
  out="$(_funnel 0 "READ(195)" "" 1000000000)"
  case "$out" in
    *"— released from checked: UNKNOWN (the count was not recorded"*)
      echo "  ok a failed release rewrite is rendered UNKNOWN, never as a quiet pass"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ a failed release rewrite was silently dropped from the line: $out"; FAIL=$((FAIL+1)) ;; esac
  case "$out" in
    *"0 released from checked"*) echo "  FAIL an unknown release count was rendered as 0: $out"; FAIL=$((FAIL+1)) ;;
    *) echo "  ok an unknown release count is never rendered as a number"; PASS=$((PASS+1)) ;; esac
  # ⛔ A BOUND THAT BINDS EVERY CYCLE IS A MEASUREMENT, NOT SILENCE (review E-P2, cycle 2). The reaper
  # published `deferred=` in `state/checked-reap` and NOTHING read it, so a cell whose release cap was
  # too small for its `checked.txt` looked exactly like a cell with nothing to release — the one reading
  # that says "raise CHECKED_RELEASE_MAX" was measurable and unshown.
  printf 'listed=195 judged=0 queued=0 collision=0 landed=0 unjudged=0 skipped_checked=0 skipped_dispatched=0 not_reached=195 limit=6 reconciled=1 stop=limit checked_released=24 checked_unjustified=0 checked_deferred=6 at=%s\n' 1000000000 > "$FO/state/refresh-funnel"
  out="$(_funnel 0 "READ(195)" "" 1000000000)"
  case "$out" in
    *"— 6 checked entr(ies) deferred by the release cap"*)
      echo "  ok a cap-deferred residue is SHOWN (the number the reaper published is finally read)"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ the release cap's deferred residue is still unreadable from the line: $out"; FAIL=$((FAIL+1)) ;; esac
  # ⛔ A REFUSED CLASSIFICATION IS A STATEMENT, NOT AN ABSENT TAIL (review E-P2, cycle 3). Every
  # refusal records `unjustified=-`, and `-` rendered as nothing — so a permanently undecodable
  # `.pr_brs`, whose refusal repeats BY DESIGN, produced a line byte-for-byte identical to a healthy
  # quiet pass: #2183's own defect one layer in. The refusal names the fact it could not read.
  printf 'listed=195 judged=0 queued=0 collision=0 landed=0 unjudged=0 skipped_checked=0 skipped_dispatched=0 not_reached=195 limit=6 reconciled=1 stop=limit checked_released=0 checked_unjustified=- checked_refused=pr-brs-unreadable at=%s\n' 1000000000 > "$FO/state/refresh-funnel"
  out="$(_funnel 0 "READ(195)" "" 1000000000)"
  case "$out" in
    *"checked classification REFUSED this pass (pr-brs-unreadable)"*)
      echo "  ok a refused classification NAMES the fact it could not read"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ a refused classification is still silent on the operator line: $out"; FAIL=$((FAIL+1)) ;; esac
  # ⛔ AND THE NEGATIVE DIRECTION: a healthy record must NOT grow the refusal tail (review A-P3,
  # cycle 4). Without this, weakening the `''|none) : ;;` arm renders REFUSED on every line and the
  # suite stays green — the overclaim the cycle-3 log made about "both directions".
  printf 'listed=195 judged=0 queued=0 collision=0 landed=0 unjudged=0 skipped_checked=0 skipped_dispatched=0 not_reached=195 limit=6 reconciled=1 stop=limit checked_released=0 checked_unjustified=0 checked_refused=none checked_sort_failed=0 at=%s\n' 1000000000 > "$FO/state/refresh-funnel"
  out="$(_funnel 0 "READ(195)" "" 1000000000)"
  case "$out" in
    *"REFUSED"*) echo "  ❌ a healthy pass (checked_refused=none) grew an invented refusal: $out"; FAIL=$((FAIL+1)) ;;
    *) echo "  ok a healthy pass never renders a refusal (the sentinel is read, not just carried)"; PASS=$((PASS+1)) ;; esac
  case "$out" in
    *"DID NOT RUN"*) echo "  ❌ a healthy pass (checked_sort_failed=0) grew an invented release failure: $out"; FAIL=$((FAIL+1)) ;;
    *) echo "  ok a healthy pass never renders a failed release"; PASS=$((PASS+1)) ;; esac
  # ⛔ AND A RELEASE THAT COULD NOT RUN IS NOT A CAP THAT BOUND (review E-P2, cycle 3): the failed sort
  # left every row `unknown`, and the only line an operator reads named CHECKED_RELEASE_MAX.
  printf 'listed=195 judged=0 queued=0 collision=0 landed=0 unjudged=0 skipped_checked=0 skipped_dispatched=0 not_reached=195 limit=6 reconciled=1 stop=limit checked_released=0 checked_unjustified=0 checked_sort_failed=1 at=%s\n' 1000000000 > "$FO/state/refresh-funnel"
  out="$(_funnel 0 "READ(195)" "" 1000000000)"
  case "$out" in
    *"checked release DID NOT RUN (the release sort failed)"*)
      echo "  ok a release that could not run says so, instead of blaming the cap"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ a failed release sort is still invisible (or blamed on the cap): $out"; FAIL=$((FAIL+1)) ;; esac
  case "$out" in
    *"deferred by the release cap"*) echo "  ❌ a failed release sort was rendered as a binding cap: $out"; FAIL=$((FAIL+1)) ;;
    *) echo "  ok a failed release sort never renders as a cap measurement"; PASS=$((PASS+1)) ;; esac
  printf 'listed=195 judged=0 queued=0 collision=0 landed=0 unjudged=0 skipped_checked=0 skipped_dispatched=0 not_reached=195 limit=6 reconciled=1 stop=limit checked_released=3 checked_unjustified=0 checked_deferred=0 at=%s\n' 1000000000 > "$FO/state/refresh-funnel"
  out="$(_funnel 0 "READ(195)" "" 1000000000)"
  case "$out" in
    *"deferred by the release cap"*) echo "  ❌ a quiet pass (deferred=0) grew an invented cap warning: $out"; FAIL=$((FAIL+1)) ;;
    *) echo "  ok a quiet pass (deferred=0) says nothing about the cap"; PASS=$((PASS+1)) ;; esac
  # a record that predates `stop=` must not be handed an invented cause
  printf 'listed=223 judged=6 queued=0 collision=0 landed=0 unjudged=6 skipped_checked=0 skipped_dispatched=0 not_reached=217 limit=6 reconciled=1 at=%s\n' 1000000000 > "$FO/state/refresh-funnel"
  out="$(_funnel 0 "READ(223)" "" 1000000000)"
  case "$out" in
    *"217 not reached (cause not recorded)"*) echo "  ok a record with no stop= says the cause was NOT RECORDED (no invented reason)"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ a record with no stop= was given a cause it never recorded: $out"; FAIL=$((FAIL+1)) ;; esac
  # the CHECKED breakdown: the suppression finally says why it suppressed
  printf 'listed=195 judged=0 queued=0 collision=0 landed=0 unjudged=0 skipped_checked=40 skipped_dispatched=0 skipped_collided=0 not_reached=155 limit=6 reconciled=1 stop=limit skipped_checked_queued=7 skipped_checked_dispatched=20 skipped_checked_pr=3 skipped_checked_lane=2 skipped_checked_claim=5 skipped_checked_claim_unknown=1 skipped_checked_deferred=1 skipped_checked_unknown=1 at=%s\n' 1000000000 > "$FO/state/refresh-funnel"
  out="$(_funnel 0 "READ(195)" "" 1000000000)"
  case "$out" in
    *"40 blacklisted (checked: queued 7, dispatched 20, pr 3, lane 2, claim 5, claim-unknown 1, deferred 1, unknown 1)"*)
      echo "  ok the checked suppression publishes the keep-fact breakdown (it sums to 40)"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ the checked bucket still hides WHY it suppressed: $out"; FAIL=$((FAIL+1)) ;; esac
  case "$out" in
    *"UNPROVEN suppression"*) echo "  FAIL a record with checked_unjustified unset grew an invented unproven count: $out"; FAIL=$((FAIL+1)) ;;
    *) echo "  ok a record with no checked_unjustified= invents no unproven count"; PASS=$((PASS+1)) ;; esac
  # ⛔ A QUEUED ENTRY IS NOT A SUPPRESSED ONE (#3110). The 151 measured on the live box were COUNTED
  # inside `blacklisted`, the bucket an operator reads as "nothing to do" — while they are the dispatch
  # backlog (CLEAN-judged, still in candidates.txt awaiting the issue path). The line must SAY so,
  # name its referent (the number it is a part of, not the pool), and must NOT say it when the
  # `blacklisted` part was never rendered (an older writer's record with no `skipped_checked=`).
  case "$out" in
    *"— 7 of the 40 blacklisted are the DISPATCH BACKLOG"*)
      echo "  ok the queued entries are named as the DISPATCH BACKLOG, with their referent"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ the 7 queued entries still read as one more kind of suppression: $out"; FAIL=$((FAIL+1)) ;; esac
  printf 'listed=195 judged=0 queued=0 collision=0 landed=0 unjudged=0 skipped_dispatched=0 not_reached=195 limit=6 reconciled=1 stop=limit skipped_checked_queued=7 at=%s\n' 1000000000 > "$FO/state/refresh-funnel"
  out="$(_funnel 0 "READ(195)" "" 1000000000)"
  case "$out" in
    *"DISPATCH BACKLOG"*) echo "  ❌ a backlog was named with no blacklisted bucket on the line to name it against: $out"; FAIL=$((FAIL+1)) ;;
    *) echo "  ok no queued count grows a backlog sentence for a bucket that was never rendered"; PASS=$((PASS+1)) ;; esac
  # ⛔ A CAUSE/RESIDUE CONTRADICTION IS ITS OWN STATEMENT, never "the parts do not sum".
  printf 'listed=195 judged=0 queued=0 collision=0 landed=0 unjudged=0 skipped_checked=0 skipped_dispatched=0 not_reached=183 limit=6 reconciled=1 stop=none stop_conflict=1 at=%s\n' 1000000000 > "$FO/state/refresh-funnel"
  out="$(_funnel 0 "READ(195)" "" 1000000000)"
  case "$out" in
    *"— STOP CONTRADICTION (the recorded cause and the residue disagree)"*)
      echo "  ok a stop/residue contradiction is named as a CAUSE disagreement"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ a contradiction was not reported: $out"; FAIL=$((FAIL+1)) ;; esac
  case "$out" in
    *UNRECONCILED*) echo "  ❌ a pass whose parts DO sum was accused of an arithmetic failure: $out"; FAIL=$((FAIL+1)) ;;
    *) echo "  ok the contradiction does not change the reconciled= wording (the parts did sum)"; PASS=$((PASS+1)) ;; esac
  # (9b) A RECORD WITHOUT THE KEY INVENTS NO ZERO: an older writer's record must not grow a part it
  # never counted, because "0 peer-held" beside 217 not-reached would be a claim about a pass that
  # could not make it. The part is simply absent.
  printf 'listed=223 judged=6 queued=0 collision=0 landed=0 unjudged=6 skipped_checked=0 skipped_dispatched=0 not_reached=217 limit=6 stop=limit reconciled=1 at=%s\n' 1000000000 > "$FO/state/refresh-funnel"
  out="$(_funnel 0 "READ(223)" "" 1000000000)"
  case "$out" in *"peer-held (ledger skip)"*) echo "  FAIL a record with no skipped_collided= grew an invented peer-held part: $out"; FAIL=$((FAIL+1)) ;;
    *) echo "  ok a record predating skipped_collided= renders no peer-held part (no invented zero)"; PASS=$((PASS+1)) ;; esac
  # (9c) ⛔ BOTH BUCKETS AT ONCE (the merge union). `skipped_landed` (this branch) and
  # `skipped_collided` (main) are independent counters and the reader has one arm each; a resolution
  # that took either side alone would drop one arm, and the parts would print SHORT of `listed`
  # beside `reconciled=1` — the measured listed=20/parts=17 shape. 3 landed + 40 collided + 4 judged
  # leaves 176 against a pool of 223, so this fixture ONLY renders cleanly when BOTH arms exist.
  # ⛔ `stop=limit` IS PART OF THIS FIXTURE TOO, for the same reason the writer fixtures set it: the
  # reader's #2183 cause map has no bare `(limit)` arm at all, so a record without `stop=` renders
  # `(cause not recorded)` and this decomposition assertion would fail on a green writer.
  printf 'listed=223 judged=4 queued=4 collision=0 landed=0 unjudged=0 skipped_checked=0 skipped_dispatched=0 skipped_landed=3 skipped_collided=40 not_reached=176 limit=24 reconciled=1 stop=limit at=%s\n' 1000000000 > "$FO/state/refresh-funnel"
  out="$(_funnel 4 "READ(223)(9m)" "" 1000000000)"
  case "$out" in
    *"3 already landed (skipped)"*"40 peer-held (ledger skip)"*"176 not reached (slot limit: 24 slot(s) filled)"*)
      echo "  ok the reader keeps BOTH skip buckets, so a merged record decomposes in full"; PASS=$((PASS+1)) ;;
    *) echo "  FAIL a record carrying both skip buckets did not decompose: $out"; FAIL=$((FAIL+1)) ;; esac
else
  echo "  FAIL dispatch_funnel did not extract to syntactically valid shell"; FAIL=$((FAIL+1))
fi

echo
echo "=== #2132: a head nobody reviewed is NEEDS-REVIEW, never a fixer authorisation ==="
# ⛔ THE PRODUCER AND THE CONSUMER ARE EXTRACTED FROM THE LIVE SCRIPTS (merge-one.sh writes the
# state, orch-loop.sh acts on it), never copied here — a copy would keep passing after the shipped
# pair drifted apart, which is the defect this section exists to catch. Both are DRIVEN, because a
# grep cannot tell a live arm from one neutered to `if false` (the inert-enforcer class).
{
  grep -m1 '^is_limit() {' "$MERGE"
  grep -m1 '^is_num() {' "$MERGE"
  awk '/^verdict_class\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$MERGE"
  # ⛔ THE SEVERITY DERIVATION IS PART OF THE PRODUCER (agent-infra#4241): `review_state_record`'s
  # advisory arm is decided by what this function prints, so it is extracted (never re-typed) exactly
  # like the class helper above — a copy here would keep passing after the shipped pair drifted.
  awk '/^finding_severity\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$MERGE"
  awk '/^review_state_record\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$MERGE"
  awk '/^review_state_clear\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$MERGE"
  # ⛔ THE SHARED (PR, head) REVIEW BUDGET IS PART OF THE PRODUCER NOW (agent-infra#2971): the
  # verdict-less branch Spends `state/reviewdisp-<PR>` through these helpers instead of its own
  # private counter, so an extraction without them leaves `rev_budget_spend` undefined (127) and the
  # branch silently writes a marker but never counts or parks — the unbounded loop, wearing a green
  # face. Extracted, never stubbed, for the same reason as the two functions above.
  sed -n '/# \[revbudget:begin\]/,/# \[revbudget:end\]/p' "$MERGE" | sed '1d;$d'
} > "$TMP/reviewstate.sh"
ex review_gate_state > "$TMP/fn_review_gate_state.sh"
# ⛔ NON-EMPTY AND DEFINED, not merely `bash -n`-clean (P2, first review round): `bash -n` on an EMPTY
# file exits 0, so a renamed/moved function extracted to nothing and the whole section its `&&` guard
# then SKIPPED its assertions — a suite that passes by testing nothing, the same false-PASS shape this
# file's own drifts guards exist for. The definition greps make the extraction falsifiable.
_rs_sz="$(wc -c < "$TMP/reviewstate.sh" | tr -d ' ')"; _rgs_sz="$(wc -c < "$TMP/fn_review_gate_state.sh" | tr -d ' ')"
if [ "${_rs_sz:-0}" -gt 0 ] && [ "${_rgs_sz:-0}" -gt 0 ] \
   && grep -q '^verdict_class() {' "$TMP/reviewstate.sh" \
   && grep -q '^finding_severity() {' "$TMP/reviewstate.sh" \
   && grep -q '^review_state_record() {' "$TMP/reviewstate.sh" \
   && grep -q '^review_state_clear() {' "$TMP/reviewstate.sh" \
   && grep -q '^rev_budget_spend() {' "$TMP/reviewstate.sh" \
   && grep -q '^review_gate_state() {' "$TMP/fn_review_gate_state.sh" \
   && bash -n "$TMP/reviewstate.sh" 2>/dev/null && bash -n "$TMP/fn_review_gate_state.sh" 2>/dev/null; then
  RS="$TMP/rso"; mkdir -p "$RS/state"
  _vc() { ( . "$TMP/reviewstate.sh"; verdict_class "$1" ); }
  # _rs <class> <head> [max] — drive the PRODUCER exactly as merge-one.sh's `*)` arm calls it. The
  # park stub mirrors the REAL park() in merge-one.sh (which writes `parked-<PR>` = the head plus the
  # reason): a stub that wrote only the reason would let a park pass here and land nowhere in
  # production, which is the inert-enforcer shape this section exists to catch.
  _rs() {
    ( O="$RS"; L="$RS/merge.log"; PR=2132; HEAD="$2"; MAX_REVIEW_TRIES="${3:-3}"
      park() { printf '%s\n' "$*" > "$RS/parkreason"; [ -n "${HEAD:-}" ] && printf '%s\n' "$HEAD" > "$RS/state/parked-$PR"; }
      . "$TMP/reviewstate.sh"; review_state_record "$1" )
  }
  # _rs_sev <class> <severity> <head> [max] — the same producer WITH the severity argument the
  # shipped `*)` arm passes (agent-infra#4241). Kept beside `_rs` so the no-severity call shape stays
  # driven: the second argument is optional and its ABSENCE must keep the legacy blocking behaviour.
  _rs_sev() {
    ( O="$RS"; L="$RS/merge.log"; PR=2132; HEAD="$3"; MAX_REVIEW_TRIES="${4:-3}"
      park() { printf '%s\n' "$*" > "$RS/parkreason"; [ -n "${HEAD:-}" ] && printf '%s\n' "$HEAD" > "$RS/state/parked-$PR"; }
      . "$TMP/reviewstate.sh"; review_state_record "$1" "$2" )
  }
  # _fs <verdict-line> — the shipped severity derivation, driven on the line the reviewer writes.
  _fs() { ( . "$TMP/reviewstate.sh"; finding_severity "$1" ); }
  # _rgs <pr> <head> — drive the CONSUMER's classifier against the same state dir.
  _rgs() { ( O="$RS"; . "$TMP/fn_review_gate_state.sh"; review_gate_state "$1" "$2" ); }
  # _rc <head> — drive the CLEAR path (verified evidence) against the same state dir.
  _rc() { ( O="$RS"; L="$RS/merge.log"; PR=2132; HEAD="$1"; . "$TMP/reviewstate.sh"; review_state_clear ); }
  # ⛔ AND THE SHARED (PR, head) RECORD (agent-infra#2971): `reviewdisp-<PR>` is the ONE review budget
# — the controller spends it on dispatch, merge-one.sh spends it on a verdict-less run — so a
# leftover record here would make a later "one timeout" drive read as a cap that had been hit.
_clean() { rm -f "$RS"/state/needsfix-* "$RS"/state/needsreview-* "$RS"/state/advisory-* "$RS"/state/parked-* "$RS"/state/reviewcount-* "$RS"/state/reviewdisp-* "$RS/parkreason"; : > "$RS/merge.log"; }

  eqv "an ISSUES verdict is a FIXER state" "ISSUES" "$(_vc 'ISSUES 3')"
  eqv "a CLEAN verdict keeps its own class" "CLEAN" "$(_vc 'CLEAN https://github.com/o/r/pull/1#issuecomment-9')"
  eqv "an EMPTY final line is NO-VERDICT, not ISSUES" "NO-VERDICT" "$(_vc '')"
  eqv "an unparseable final line is NO-VERDICT too" "NO-VERDICT" "$(_vc 'I read it and I think it is fine')"
  # ⛔ THE COUNT IS PART OF THE VERDICT (review round 3, P3). `ISSUES 0` is a reviewer saying they
  # found NOTHING — the pre-fix prefix match turned it into a fixer authorisation, spending a
  # MAX_FIX_TRIES attempt on a head with nothing to fix. A bare `ISSUES` is unparseable, and a
  # 10-digit count must not reach `-ge` (it errs FALSE on bash 3.2).
  eqv "ISSUES 0 is NO-VERDICT (nothing to fix, so no fixer)" "NO-VERDICT" "$(_vc 'ISSUES 0')"
  eqv "a bare ISSUES with no count is NO-VERDICT" "NO-VERDICT" "$(_vc 'ISSUES')"
  eqv "a two-digit count is still ISSUES" "ISSUES" "$(_vc 'ISSUES 12')"
  # ⛔ A SEPARATOR BEFORE THE COUNT IS A FORMAT VARIANT, NOT AN ABSENCE (review round 7, P3).
  eqv "ISSUES: 3 is a verdict with findings" "ISSUES" "$(_vc 'ISSUES: 3')"
  eqv "ISSUES - 2 is a verdict with findings" "ISSUES" "$(_vc 'ISSUES - 2')"
  eqv "an absurd count is NO-VERDICT (no arithmetic on an unbounded value)" "NO-VERDICT" "$(_vc 'ISSUES 9999999999999')"

  # ⛔ THE EXTRACTOR IS TAKEN FROM THE SHIPPED SCRIPT AND EVALUATED — NOT RE-TYPED (review round 8,
  # P2). The first form re-typed the pattern here, so reverting merge-one.sh's expression left the
  # whole suite green: a pin over a COPY, the exact false PASS the round-8 finding was about. This
  # evaluates the producer's own `LAST=` line, so the two cannot drift apart again.
  # ⛔ THE EXTRACTOR'S SHAPE MOVED AND THIS PIN DID NOT FOLLOW IT (round-26 review of #2132 replaced
  # `LAST="$(grep -aE …)"` with a BUILTIN `while read` loop, so a shimmed grep/tail cannot fabricate a
  # verdict). This pin still grepped for the OLD expression, and its `else` arm returned an EMPTY
  # string — so all six rows below read `expected […], got []` on a tree whose extractor is correct.
  # That is a red which names nothing, and it sat on `main` for two merges: `main`'s `bash-suites` was
  # red (499 passed, 6 failed) for a reason no PR caused.
  # ⛔ THE BLOCK IS LOCATED BY A RANGE THAT CANNOT RUN AWAY, AND IT MUST PARSE ON ITS OWN (#3849 review,
  # P1 — the first version of this fix shipped both defects). That version used
  # `sed -n '/^LAST=""$/,/^done < "\$L\.log"$/p'`, but merge-one.sh INDENTS its `done` line by two
  # spaces, so the end anchor never matched: the range ran to EOF and handed 1,007 lines to `eval`.
  # It still went GREEN because (a) the runaway tail happens to contain the block's closing `fi`, and
  # (b) bash executes the parseable PREFIX of an `eval` before erroring — so 506/0 rested on an
  # accident of the file's current text, plus six `syntax error near unexpected token 'fi'` lines on
  # stderr that nothing graded. The extraction now walks to the `fi` that CLOSES the `if [ -f "$L.log" ]`
  # arm, refuses to run past 80 lines, and the row below requires the result to parse standalone
  # (`bash -n`) — so a broken anchor or a widened shape reds a NAMED row instead of feeding eval
  # unrelated top-level statements (`echo "[merge $PR] verdict: …" >> "$L.log"` and the `case`
  # mapping are three lines past the block).
  # ⛔ ONE BOUND, ONE ROW (#3849 review round 2, P2). The first version of this pin also carried a
  # separate `BOUNDED` row written as `[ line-count -le 40 ]` — which was GREEN on an EMPTY extraction
  # (0 ≤ 40), i.e. green on the exact "reads nothing" failure the row was named for, while a CORRECT
  # 45-line block (a future arm with comments) reddened it. Two bounds for one property, and the
  # weaker of the two was the one asserted. ONE constant now: the awk caps the extraction at 80 lines
  # — six times the block's 13, so honest growth has room and only a RUNAWAY is refused — and prints
  # NOTHING when it cannot close, so `MISSING` is that outcome and one row names all three states.
  _last_src="$(awk '
    /^LAST=""$/ { emit = 1 }
    emit { buf = buf $0 "\n"; n++ }
    emit && /^[[:space:]]*done < "\$L\.log"[[:space:]]*$/ { saw_done = 1 }
    saw_done && /^[[:space:]]*fi[[:space:]]*$/ { print buf; exit }
    n > 80 { exit }
  ' "$MERGE" 2>/dev/null)"
  _last_state="MISSING"
  if [ -n "$_last_src" ]; then
    if printf '%s\n' "$_last_src" | bash -n 2>/dev/null; then _last_state="located"
    else _last_state="UNBALANCED"; fi
  fi
  if [ "$_last_state" = "located" ]; then
    _last_of() {
      ( L="$TMP/extract"; printf '%s\n' "$1" > "$TMP/extract.log"
        eval "$_last_src"
        printf '%s' "${LAST:-}" )
    }
  else
    _last_of() { printf '%s' ''; }
  fi
  eqv "the shipped verdict extractor block is LOCATED, SELF-CONTAINED and BOUNDED in merge-one.sh" \
      "located" "$_last_state"
  eqv "the shipped verdict extractor accepts ISSUES 3" "ISSUES 3" "$(_last_of 'ISSUES 3')"
  eqv "…accepts ISSUES: 3" "ISSUES: 3" "$(_last_of 'ISSUES: 3')"
  eqv "…accepts ISSUES - 2" "ISSUES - 2" "$(_last_of 'ISSUES - 2')"
  # ⛔ THE PRODUCER ACCEPTS SIX SEPARATOR FORMS AND THIS PIN DROVE THREE (#3849 review round 2, P3).
  # `merge-one.sh` states the two halves are pinned "against every accepted form"; deleting the
  # `|ISSUES-*` arm or the `|CLEAN:*|CLEAN-*` arms left this suite 8/8 GREEN, because `ISSUES - 2`
  # matches through `ISSUES[[:space:]]*` and not through `ISSUES-*`. The consequence of the gap is the
  # #2132 loop itself: a reviewer's `ISSUES-3` would read NO-VERDICT, the fixer would be withheld, and
  # nothing here would red. Each arm is named by its own row now.
  eqv "…accepts ISSUES-3 (the \`ISSUES-*\` arm)" "ISSUES-3" "$(_last_of 'ISSUES-3')"
  eqv "…accepts CLEAN: with its URL (the \`CLEAN:*\` arm)" "CLEAN: https://github.com/o/r/pull/1#issuecomment-9" "$(_last_of 'CLEAN: https://github.com/o/r/pull/1#issuecomment-9')"
  eqv "…accepts CLEAN-ok (the \`CLEAN-*\` arm)" "CLEAN-ok" "$(_last_of 'CLEAN-ok')"
  eqv "…and an ISSUES-3 line CLASSIFIES as findings (the two halves agree)" "ISSUES" "$(_vc "$(_last_of 'ISSUES-3')")"
  eqv "…accepts a CLEAN line with its URL" "CLEAN https://github.com/o/r/pull/1#issuecomment-9" "$(_last_of 'CLEAN https://github.com/o/r/pull/1#issuecomment-9')"
  eqv "…ignores earlier noise and takes the LAST verdict" "ISSUES 2" "$(_last_of 'ISSUES 5
noise
ISSUES 2')"
  eqv "…and an ISSUES: 3 line now CLASSIFIES as findings (the two halves agree)" "ISSUES" "$(_vc "$(_last_of 'ISSUES: 3')")"
  # (1) CONTROL: findings at a head authorise a fixer and write NO stale-evidence marker.
  _clean; _rs ISSUES aaaa1111
  done_issues=1
  [ -f "$RS/state/needsfix-2132-aaaa1111" ] && [ ! -f "$RS/state/needsreview-2132-aaaa1111" ] || done_issues=0
  [ "$done_issues" = "1" ] \
    && { echo "  ✅ a reviewer's FINDINGS record the fixer marker (and no stale-evidence marker)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ ISSUES did not leave exactly the fixer marker — fixer=$( [ -f "$RS/state/needsfix-2132-aaaa1111" ] && echo yes || echo no) needsreview=$( [ -f "$RS/state/needsreview-2132-aaaa1111" ] && echo yes || echo no)"; FAIL=$((FAIL+1)); }
  eqv "…and the controller classifies that head NEEDS-FIX" "NEEDS-FIX" "$(_rgs 2132 aaaa1111)"

  # (2) THE DEFECT (#2132): a reviewer that produced NO verdict left a FIXER marker, so the
  # controller spent a MAX_FIX_TRIES attempt on a head nobody had reviewed — the fixer pushed, the
  # push invalidated the signed review by design, and the PR could never converge. The remedy for a
  # no-verdict head is another REVIEW; it must never authorise a fixer.
  _clean; _rs NO-VERDICT bbbb2222
  if [ -f "$RS/state/needsreview-2132-bbbb2222" ] && [ ! -f "$RS/state/needsfix-2132-bbbb2222" ]; then
    echo "  ✅ a reviewer that produced NO verdict records stale evidence — NOT a fixer authorisation"; PASS=$((PASS+1))
  else
    echo "  ❌ a no-verdict head wrote the FIXER marker (needsfix=$( [ -f "$RS/state/needsfix-2132-bbbb2222" ] && echo yes || echo no), needsreview=$( [ -f "$RS/state/needsreview-2132-bbbb2222" ] && echo yes || echo no)) — the controller would burn fixer attempts on an unreviewed head"; FAIL=$((FAIL+1))
  fi
  eqv "…and the controller classifies that head NEEDS-REVIEW" "NEEDS-REVIEW" "$(_rgs 2132 bbbb2222)"
  # (3) INERT-BY-ABSENCE: with no marker at all the controller must NOT authorise a fixer. "Nothing
  # says findings exist" is not "findings exist", and the fail-closed direction is the re-review.
  eqv "no marker at all reads NEEDS-REVIEW (fail-closed, never a fixer)" "NEEDS-REVIEW" "$(_rgs 2132 cccc3333)"

  # ── (3b) THE SEVERITY SPLIT (agent-infra#4241) ────────────────────────────────────────────────
  # ⛔ A COSMETIC (P3) FINDING MUST NOT AUTHORISE A PUSH. The marker this arm writes is the SOLE
  # fixer authorisation, so writing it for a P3 authorises a push — and the push moves the head and
  # invalidates the signed review record that was already fine. Measured: 3 consecutive cosmetic fix
  # commits on tortoise #14623, and #14645 went ai-review-gate=pass -> red BECAUSE a fixer pushed to a
  # green PR. The split is driven from the shipped production line (`finding_severity`) into the
  # shipped writer and back out through the shipped reader, so no half can drift.
  eqv "a P3-only verdict line derives ADVISORY" "ADVISORY" "$(_fs 'ISSUES 2 P3')"
  eqv "…the separator variant too (ISSUES: 2 P3)" "ADVISORY" "$(_fs 'ISSUES: 2 P3')"
  eqv "…and a wrapped rank (**P3**)" "ADVISORY" "$(_fs 'ISSUES 2 **P3**')"
  eqv "a P2 verdict line derives BLOCKING" "BLOCKING" "$(_fs 'ISSUES 2 P2')"
  eqv "a P1 verdict line derives BLOCKING" "BLOCKING" "$(_fs 'ISSUES 1 P1')"
  # ⛔ FAIL CLOSED ON THE LEGACY SHAPE (the issue's third requirement): a count with NO rank, and a
  # rank the helper never emits, must behave EXACTLY as before. An absent rank read as "cosmetic"
  # would turn a format drift into a silent downgrade of the whole gate.
  eqv "a severity-less legacy line (ISSUES 3) derives BLOCKING" "BLOCKING" "$(_fs 'ISSUES 3')"
  eqv "a line mixing P3 with P1 derives BLOCKING (the highest rank wins)" "BLOCKING" "$(_fs 'ISSUES 2 P3 P1')"
  # ⛔ A PUNCTUATION-JOINED ENUMERATION IS THE MEASURED FAIL-OPEN (fresh-context review of #4241, P2):
  # the first version judged only a token's first two characters, so `P3,P1` / `P3/P1` / `P3-P2`
  # derived ADVISORY and a real P1 got NO fixer. One row per join shape.
  eqv "a comma-joined P3,P1 derives BLOCKING" "BLOCKING" "$(_fs 'ISSUES 2 P3,P1')"
  eqv "a slash-joined P3/P2 derives BLOCKING" "BLOCKING" "$(_fs 'ISSUES 2 P3/P2')"
  eqv "a dash-joined P3-P2 derives BLOCKING" "BLOCKING" "$(_fs 'ISSUES 2 P3-P2')"
  # ⛔ A RANK IS TOKEN-SHAPED AT ITS END TOO (second cycle of that review, P2). `P1s)` is prose, not a
  # rank, and reading it as one left a P3-only review BLOCKING — the #4241 harm intact, one token
  # over. The one residual is recorded in the rows below, not left to chance: a rank-shaped token
  # inside prose (`no P1/P2`) still reads as blocking — the FAIL-CLOSED direction, deliberately (a
  # false blocking costs a fixer round; a false `P3` would ship an unfixed defect), and the reviewer
  # prompt now forbids prose on that line for exactly this reason.
  eqv "a negated mention 'no P1s' does not block (P1s is not a rank token)" "ADVISORY" "$(_fs 'ISSUES 2 P3 (no P1s)')"
  # ⛔ A PLURAL RANK IS PROSE TOO, SO IT DEMOTES — AND THAT IS PINNED HERE, NOT LEFT TO ACCIDENT (third
  # review cycle of #4241, P3 — MEASURED). `ISSUES 3 P1s, P3` derives ADVISORY: the plural token is not
  # a rank (the same alnum-flank rule as `P1s)` above), so only the real `P3` is read and a set that
  # MEANT "several P1s plus a cosmetic" gets no fixer. Recorded as a DECLARED RESIDUAL, deliberately
  # NOT fixed: telling a plural rank from a NEGATED mention (`(no P1s)`, the row above) needs a
  # preceding-token negator scan, and that rule has to exist in BOTH readers (`finding_severity` here
  # and `lane-merge.sh::log_verdict_is_advisory`) — two token loops, when every parity failure in the
  # last four rounds came from a one-shape asymmetry between exactly those two. The DIRECTION is the
  # safe one: a withheld fixer parks the head with a review round still to spend, while a mis-read `P3`
  # authorises the very push #4241 removes. The reviewer prompt forbids prose on this line, so the
  # shape should never be emitted; the row exists so the behaviour cannot change unnoticed.
  eqv "RESIDUAL: 'ISSUES 3 P1s, P3' reads ADVISORY (a plural rank is prose — the safe direction)" "ADVISORY" "$(_fs 'ISSUES 3 P1s, P3')"
  eqv "RESIDUAL: 'no P1/P2' still reads BLOCKING (fail-closed, prose forbidden on that line)" "BLOCKING" "$(_fs 'ISSUES 2 P3 (no P1/P2 findings)')"
  eqv "a trailing-colon rank is still a rank" "ADVISORY" "$(_fs 'ISSUES 2 P3:')"
  eqv "a P30-style token is not a rank (fail closed)" "BLOCKING" "$(_fs 'ISSUES 2 P30')"
  # ⛔ ONLY `P3` MAY EVER BE COSMETIC (fresh review of #4241, P1 — MEASURED FAIL-OPEN). Judging only the
  # `P1`/`P2` pair IGNORED every other rank, so `ISSUES 2 P0 P3` derived ADVISORY and a P0
  # (security/data-loss) finding set got NO fixer: the #4241 harm exactly one severity class up, which
  # is the direction that must never fail. One row per out-of-vocabulary rank class.
  eqv "a P0 rank is BLOCKING (an unlisted rank must never demote)" "BLOCKING" "$(_fs 'ISSUES 2 P0 P3')"
  eqv "…and a lone P0" "BLOCKING" "$(_fs 'ISSUES 1 P0')"
  eqv "…and a wrapped P0 ((P0))" "BLOCKING" "$(_fs 'ISSUES 2 P3 (P0)')"
  eqv "a P4 rank is BLOCKING too (outside the vocabulary, fail closed)" "BLOCKING" "$(_fs 'ISSUES 2 P4 P3')"
  eqv "…and a punctuation-joined P3,P0" "BLOCKING" "$(_fs 'ISSUES 2 P3,P0')"
  eqv "a non-ISSUES line derives BLOCKING (never advisory by default)" "BLOCKING" "$(_fs 'CLEAN https://x/y')"
  # (a) P3-ONLY: an advisory marker, NO fixer marker, and the controller does NOT authorise a fixer.
  _clean; _rs_sev ISSUES ADVISORY a3a3a3a3
  if [ -f "$RS/state/advisory-2132-a3a3a3a3" ] && [ ! -f "$RS/state/needsfix-2132-a3a3a3a3" ]; then
    echo "  ✅ a P3-ONLY finding set writes an ADVISORY record and NOT the fixer marker"; PASS=$((PASS+1))
  else
    echo "  ❌ a P3-only finding set wrote the FIXER marker (needsfix=$( [ -f "$RS/state/needsfix-2132-a3a3a3a3" ] && echo yes || echo no), advisory=$( [ -f "$RS/state/advisory-2132-a3a3a3a3" ] && echo yes || echo no)) — a cosmetic nit would authorise a push over a certified branch"; FAIL=$((FAIL+1))
  fi
  eqv "…and the controller classifies that P3-only head NEEDS-REVIEW (no fixer)" "NEEDS-REVIEW" "$(_rgs 2132 a3a3a3a3)"
  # (a2) ⛔ AN ADVISORY MUST NOT SUPERSEDE A SAME-HEAD FINDINGS VERDICT, AND THAT IS THE ONE CASE THE
  # ROWS ABOVE DO NOT SEED (fresh review of #4241, P2). The `ISSUES` arm prunes `needsfix-<PR>-*`
  # UNCONDITIONALLY and the advisory arm runs AFTER the prune, so a second review at an UNCHANGED head
  # that disagreed DOWNWARDS deleted the marker a different reviewer had written for that SAME head —
  # the sole fixer authorisation — and replaced it with an advisory record claiming "P3-ONLY findings
  # at head=H", false at a head carrying a P1. Two reviewers disagreeing on rank is the NORMAL case
  # (`MAX_REVIEW_TRIES` exists for it) and only the LOWER opinion survived. Same rule the NO-VERDICT
  # arm already applies one arm down: a weaker artifact does not supersede a findings verdict here.
  _clean; _rs_sev ISSUES BLOCKING e1e1e1e1
  _rs_sev ISSUES ADVISORY e1e1e1e1
  if [ -f "$RS/state/needsfix-2132-e1e1e1e1" ] && [ ! -f "$RS/state/advisory-2132-e1e1e1e1" ]; then
    echo "  ✅ an ADVISORY at a head that ALREADY carries findings keeps NEEDS-FIX (the weaker verdict never demotes the authorisation)"; PASS=$((PASS+1))
  else
    echo "  ❌ an ADVISORY verdict DELETED the same-head findings marker (needsfix=$( [ -f "$RS/state/needsfix-2132-e1e1e1e1" ] && echo yes || echo no), advisory=$( [ -f "$RS/state/advisory-2132-e1e1e1e1" ] && echo yes || echo no)) — a cosmetic second opinion erased a real finding's fixer"; FAIL=$((FAIL+1))
  fi
  eqv "…and the controller still classifies that head NEEDS-FIX" "NEEDS-FIX" "$(_rgs 2132 e1e1e1e1)"
  # CONTROL: the restoration is scoped to the SAME head — an advisory at head B must not preserve a
  # findings marker left at head A (nothing was recorded about B).
  _clean; _rs_sev ISSUES BLOCKING e2e2e2e2
  _rs_sev ISSUES ADVISORY e3e3e3e3
  if [ -f "$RS/state/advisory-2132-e3e3e3e3" ] && [ ! -f "$RS/state/needsfix-2132-e3e3e3e3" ]; then
    echo "  ✅ …while an advisory at a NEW head is a plain advisory (the restore is head-keyed, never PR-wide)"; PASS=$((PASS+1))
  else
    echo "  ❌ the findings restore leaked ACROSS heads (needsfix-e3e3e3e3=$( [ -f "$RS/state/needsfix-2132-e3e3e3e3" ] && echo yes || echo no)) — an old head's findings marker now authorises a push at a head nobody reported on"; FAIL=$((FAIL+1))
  fi
  # ⛔ A VERDICT-LESS RUN AT THE SAME HEAD MUST NOT ERASE THE ADVISORY (round 6 of that review, P2 —
  # MEASURED). The NO-VERDICT arm's own early return guards `needsfix-<PR>-<HEAD>` only, so at a
  # P3-only head it pruned `advisory-<PR>-*` UNCONDITIONALLY — deleting the record of a review that
  # DID happen — and then parked with "the reviewer produced NO usable verdict … Nothing was reviewed
  # at this head" plus the reviewer-budget remedy. Both are false when a P3-only verdict exists: the
  # remedy is a human deciding on the nits. The marker is read before the prune and restored after.
  _clean; _rs_sev ISSUES ADVISORY a7a7a7a7
  _rs_sev NO-VERDICT ADVISORY a7a7a7a7
  if [ -f "$RS/state/advisory-2132-a7a7a7a7" ]; then
    echo "  ✅ a verdict-less run at a P3-only head KEEPS the advisory (the review that DID happen is not erased)"; PASS=$((PASS+1))
  else
    echo "  ❌ a verdict-less run DELETED the same-head advisory — the P3 findings are gone and the park now claims nothing was reviewed at a head that was"; FAIL=$((FAIL+1))
  fi
  # …and the park reason it leaves when the budget IS spent must say so, not blame the reviewer. Driven
  # at the cap (3rd attempt) so the `park` branch is the one taken.
  _clean; _rs_sev ISSUES ADVISORY a8a8a8a8
  _rs_sev NO-VERDICT ADVISORY a8a8a8a8 1 >/dev/null 2>&1 || true
  if [ -f "$RS/parkreason" ] && grep -q 'ALREADY CARRIES A P3-ONLY' "$RS/parkreason"; then
    echo "  ✅ …and the park reason names the advisory instead of claiming nothing was reviewed"; PASS=$((PASS+1))
  else
    echo "  ❌ the park reason at an advisory head does not name the advisory (reason=[$( [ -f "$RS/parkreason" ] && tr '\n' ' ' < "$RS/parkreason" | cut -c1-160 || echo none)]) — the operator is told the reviewer failed and given a budget remedy for a review that produced a usable verdict"; FAIL=$((FAIL+1))
  fi
  # (b) P2: unchanged — the fixer is still authorised, so the split did not weaken the gate.
  _clean; _rs_sev ISSUES BLOCKING b2b2b2b2
  if [ -f "$RS/state/needsfix-2132-b2b2b2b2" ] && [ ! -f "$RS/state/advisory-2132-b2b2b2b2" ]; then
    echo "  ✅ a BLOCKING (P1/P2) finding set still writes the fixer marker (the gate is not weakened)"; PASS=$((PASS+1))
  else
    echo "  ❌ a BLOCKING finding set did not write the fixer marker (needsfix=$( [ -f "$RS/state/needsfix-2132-b2b2b2b2" ] && echo yes || echo no)) — the #4241 split weakened the gate"; FAIL=$((FAIL+1))
  fi
  eqv "…and the controller classifies that blocking head NEEDS-FIX" "NEEDS-FIX" "$(_rgs 2132 b2b2b2b2)"
  # (c) FAIL CLOSED: an unknown/absent severity argument must not demote the marker.
  _clean; _rs_sev ISSUES "" c9c9c9c9
  if [ -f "$RS/state/needsfix-2132-c9c9c9c9" ] && [ ! -f "$RS/state/advisory-2132-c9c9c9c9" ]; then
    echo "  ✅ an EMPTY severity is BLOCKING (an allow-list, never whatever the caller passed)"; PASS=$((PASS+1))
  else
    echo "  ❌ an empty severity demoted the marker to advisory — a fail-open severity read"; FAIL=$((FAIL+1))
  fi
  _clean; _rs_sev ISSUES "p3-ish" c8c8c8c8
  if [ -f "$RS/state/needsfix-2132-c8c8c8c8" ]; then
    echo "  ✅ an unrecognised severity is BLOCKING too (fail closed on a value the helper never emits)"; PASS=$((PASS+1))
  else
    echo "  ❌ an unrecognised severity did not write the fixer marker"; FAIL=$((FAIL+1))
  fi
  # (d) A verified CLEAN supersedes the advisory at the same head (one state per PR, always NOW).
  _clean; _rs_sev ISSUES ADVISORY d7d7d7d7; _rc d7d7d7d7
  [ ! -f "$RS/state/advisory-2132-d7d7d7d7" ] \
    && { echo "  ✅ a verified CLEAN clears the advisory record at that head"; PASS=$((PASS+1)); } \
    || { echo "  ❌ the advisory record survived a verified CLEAN (a state that contradicts the signed record)"; FAIL=$((FAIL+1)); }
  # (e) ⛔ AN ADVISORY MUST NOT ZERO THE PER-HEAD REVIEW BUDGET (fresh-context review of #4241, P2). The
  # head does NOT move on a cosmetic verdict, so `reviewdisp-<PR>` — the ONE bound on re-reviews at an
  # unchanged head (MAX_REVIEW_TRIES) — is the only thing that stops the same P3 being re-reviewed
  # until the coarser per-PR ceiling runs out. Zeroing it here made `review_disp_decide` answer
  # `ALLOW 0` for ever at that head. The blocking arm still resets it: its fixer PUSHES, and a push
  # re-arms the budget by changing the key.
  _clean; printf 'aaaa1111 2\n' > "$RS/state/reviewdisp-2132"
  _rs_sev ISSUES ADVISORY aaaa1111
  if [ "$(cat "$RS/state/reviewdisp-2132" 2>/dev/null)" = "aaaa1111 2" ]; then
    echo "  ✅ a P3-only verdict LEAVES the per-head review budget standing (the re-review loop stays bounded)"; PASS=$((PASS+1))
  else
    echo "  ❌ a P3-only verdict zeroed reviewdisp-<PR> (was [aaaa1111 2], now [$(cat "$RS/state/reviewdisp-2132" 2>/dev/null)]) — MAX_REVIEW_TRIES is inert at that head"; FAIL=$((FAIL+1))
  fi
  _clean; printf 'bbbb1111 1\n' > "$RS/state/reviewdisp-2132"
  _rs_sev ISSUES BLOCKING bbbb1111
  if [ ! -f "$RS/state/reviewdisp-2132" ]; then
    echo "  ✅ …while a BLOCKING verdict still resets it (its fixer pushes, and a push re-arms the budget)"; PASS=$((PASS+1))
  else
    echo "  ❌ a blocking verdict no longer resets the re-review budget ([$(cat "$RS/state/reviewdisp-2132" 2>/dev/null)] survived)"; FAIL=$((FAIL+1))
  fi
  # (f) THE LANE'S OWN FIXER AUTHORISATION APPLIES THE SAME RULE (agent-infra#4241). `lane-merge.sh`
  # classifies the SAME verdict line to decide FIX_REQUIRED, so a P3-only line must not read as a fix
  # list there either — otherwise the lane path still authorises the push this issue is about. Driven
  # from the shipped functions (extracted, never re-typed) and parsed as a TOKEN, so `P30` — which the
  # producer calls blocking — cannot disagree with it.
  # ⛔ THE VERDICT-LINE SELECTOR IS PART OF THE RULE NOW (parity P2): the producer tolerates
  # `ISSUES: 3` and refuses `ISSUES 0`, while the lane anchored on `^ISSUES <digits>` — one line, two
  # answers. All three lane helpers are extracted TOGETHER (the advisory reader calls the other two) and
  # driven over the same rows below, so the two paths cannot drift by construction.
  LANE="${LANE:-$(dirname "$ORCH")/lane-merge.sh}"
  awk '/^(verdict_line_has_issues|last_issues_verdict_line|log_verdict_is_advisory)\(\) \{/{f=1} f{print} f&&/^\}/{f=0}' "$LANE" > "$TMP/fn_lva.sh" 2>/dev/null
  if [ -s "$TMP/fn_lva.sh" ] \
     && grep -q '^verdict_line_has_issues() {' "$TMP/fn_lva.sh" \
     && grep -q '^last_issues_verdict_line() {' "$TMP/fn_lva.sh" \
     && grep -q '^log_verdict_is_advisory() {' "$TMP/fn_lva.sh" && bash -n "$TMP/fn_lva.sh" 2>/dev/null; then
    _lva() { ( . "$TMP/fn_lva.sh"; log_verdict_is_advisory "$1" ); }
    _lvap() { ( . "$TMP/fn_lva.sh"; last_issues_verdict_line "$1" >/dev/null ); }
    _lvafile() { printf '%s\n' "$2" > "$1"; }
    _lvafile "$TMP/lva-p3.log" 'ISSUES 2 P3'
    _lvafile "$TMP/lva-p30.log" 'ISSUES 2 P30'
    _lvafile "$TMP/lva-join.log" 'ISSUES 2 P3,P1'
    _lvafile "$TMP/lva-legacy.log" 'ISSUES 3'
    _lvafile "$TMP/lva-colon.log" 'ISSUES: 2 P3'
    _lvafile "$TMP/lva-p0.log" 'ISSUES 2 P0 P3'
    _lvafile "$TMP/lva-zero.log" 'ISSUES 0'
    _lvafile "$TMP/lva-two.log" "$(printf 'ISSUES 2\nISSUES 0')"
    _lva "$TMP/lva-p3.log" && { echo "  ✅ lane-merge.sh: a P3-only verdict is advisory (no fixer round)"; PASS=$((PASS+1)); } || { echo "  ❌ lane-merge.sh still reads a P3-only verdict as a fix list"; FAIL=$((FAIL+1)); }
    _lva "$TMP/lva-p30.log" && { echo "  ❌ lane-merge.sh reads \`P30\` as a rank — it disagrees with finding_severity()"; FAIL=$((FAIL+1)); } || { echo "  ✅ lane-merge.sh: \`P30\` is not a rank (agrees with the producer, fail closed)"; PASS=$((PASS+1)); }
    _lva "$TMP/lva-join.log" && { echo "  ❌ lane-merge.sh reads a punctuation-joined P3,P1 as advisory (a P1 would get no fixer)"; FAIL=$((FAIL+1)); } || { echo "  ✅ lane-merge.sh: a punctuation-joined P3,P1 is BLOCKING"; PASS=$((PASS+1)); }
    _lva "$TMP/lva-legacy.log" && { echo "  ❌ lane-merge.sh reads a RANK-LESS legacy line as advisory (silent downgrade)"; FAIL=$((FAIL+1)); } || { echo "  ✅ lane-merge.sh: a rank-less legacy line stays BLOCKING"; PASS=$((PASS+1)); }
    # ⛔ PARITY IS DRIVEN, NOT CLAIMED (parity P2, MEASURED). Before this fix: `ISSUES: 2 P3` was
    # ADVISORY for the producer and BLOCKING for the lane (the lane path still authorised the cosmetic
    # push #4241 is about), `ISSUES 2 P0 P3` was ADVISORY for BOTH (a P0 got no fixer), and `ISSUES 0`
    # was NO-VERDICT for the producer and FIX_REQUIRED for the lane (a fixer on a clean head). Each row
    # below drives the producer AND the lane over the same line.
    # ⛔ AND EACH ROW IS AN `if`, NOT AN `A && ❌ || B && ✅ || ❌` CHAIN (fresh review of #4241, P3 —
    # MEASURED). With equal-precedence left-associative `&&`/`||` that shape parses as
    # `((A&&B)||C)&&D||E`, so on the branch where the lane DID read the line as advisory the row printed
    # the ❌ AND the ✅ "parity for BOTH paths" line and incremented PASS alongside FAIL — a false ✅ in
    # the block whose whole subject is that parity is measured, asserting a parity it never evaluated.
    if [ "$(_fs 'ISSUES: 2 P3')" = "ADVISORY" ] && _lva "$TMP/lva-colon.log"; then
      echo "  ✅ parity: 'ISSUES: 2 P3' is ADVISORY for BOTH the producer and the lane"; PASS=$((PASS+1))
    else
      echo "  ❌ parity broken on 'ISSUES: 2 P3' — producer=[$(_fs 'ISSUES: 2 P3')] lane_advisory=$( _lva "$TMP/lva-colon.log" && echo yes || echo no)"; FAIL=$((FAIL+1))
    fi
    if [ "$(_fs 'ISSUES 2 P0 P3')" = "BLOCKING" ] && ! _lva "$TMP/lva-p0.log"; then
      echo "  ✅ parity: 'ISSUES 2 P0 P3' is BLOCKING for BOTH paths (fail closed on an unlisted rank)"; PASS=$((PASS+1))
    else
      echo "  ❌ parity broken on 'ISSUES 2 P0 P3' — producer=[$(_fs 'ISSUES 2 P0 P3')] lane_advisory=$( _lva "$TMP/lva-p0.log" && echo yes || echo no)"; FAIL=$((FAIL+1))
    fi
    # ⛔ THE COUNT-GLUED FORMS WERE THE HOLE IN THIS MATRIX (fresh review of #4241, P3 — MEASURED).
    # The producer required a rank to START its whitespace token while the lane scanned the line with a
    # boundary, so `ISSUES 2,P3` was BLOCKING for the producer (a cosmetic push) and ADVISORY for the
    # lane: 28 of 240 separator×rank shapes disagreed at that head, 0 after the producer's P3 test took
    # the blocking test's boundary shape. These rows ARE the matrix for that shape; they red before the
    # fix and are why "one rule, cannot drift apart" is now a property rather than a claim.
    _glued_i=0
    for _gl in 'ISSUES 2,P3' 'ISSUES: 2-P3' 'ISSUES 2_P3' 'ISSUES 2/P3' 'ISSUES (2)P3' 'ISSUES 2 -P3' 'ISSUES 2 (P3' 'ISSUES 2)P3'; do
      _glued_i=$(( _glued_i + 1 ))
      _lvafile "$TMP/lva-glued-$_glued_i.log" "$_gl"
      if [ "$(_fs "$_gl")" = "ADVISORY" ] && _lva "$TMP/lva-glued-$_glued_i.log"; then
        echo "  ✅ parity: '$_gl' is ADVISORY for BOTH paths (a count-glued cosmetic rank is still cosmetic)"; PASS=$((PASS+1))
      else
        echo "  ❌ parity broken on '$_gl' — producer=[$(_fs "$_gl")] lane_advisory=$( _lva "$TMP/lva-glued-$_glued_i.log" && echo yes || echo no)"; FAIL=$((FAIL+1))
      fi
    done
    # …and glued to ANOTHER rank it blocks on BOTH sides: the demotion is P3-ONLY, never a rank class.
    _lvafile "$TMP/lva-gluedmix.log" 'ISSUES 2,P3,P1'
    if [ "$(_fs 'ISSUES 2,P3,P1')" = "BLOCKING" ] && ! _lva "$TMP/lva-gluedmix.log"; then
      echo "  ✅ parity: 'ISSUES 2,P3,P1' is BLOCKING for BOTH paths (a glued P1 still blocks)"; PASS=$((PASS+1))
    else
      echo "  ❌ parity broken on 'ISSUES 2,P3,P1' — producer=[$(_fs 'ISSUES 2,P3,P1')] lane_advisory=$( _lva "$TMP/lva-gluedmix.log" && echo yes || echo no)"; FAIL=$((FAIL+1))
    fi
    # ⛔ AND AN ALNUM-GLUED RANK IS NOT A RANK ON **EITHER** SIDE (fresh review of #4241, P3 —
    # MEASURED). The producer's blocking test had lost its left boundary while the lane's kept it, so
    # `ISSUES 2 P3 xP1` / `… 2P1` / `… 9P2` read BLOCKING there and ADVISORY here: 98 of 1848
    # wider-token shapes, 0 in the reverse direction. Safe-sided, but it is the same asymmetry the
    # count-glued rows above exist to close, one token over — and `P1s` already settles that a rank
    # with an alnum on its flank is prose. Both sides now scan with the SAME shape, so these rows
    # red if either loses its boundary.
    _alnum_i=0
    for _al in 'ISSUES 2 P3 xP1' 'ISSUES 2 P3 2P1' 'ISSUES 2 P3 9P2' 'ISSUES 2 P3 aP2'; do
      _alnum_i=$(( _alnum_i + 1 ))
      _lvafile "$TMP/lva-alnum-$_alnum_i.log" "$_al"
      if [ "$(_fs "$_al")" = "ADVISORY" ] && _lva "$TMP/lva-alnum-$_alnum_i.log"; then
        echo "  ✅ parity: '$_al' is ADVISORY for BOTH paths (an alnum-glued token is not a rank)"; PASS=$((PASS+1))
      else
        echo "  ❌ parity broken on '$_al' — producer=[$(_fs "$_al")] lane_advisory=$( _lva "$TMP/lva-alnum-$_alnum_i.log" && echo yes || echo no)"; FAIL=$((FAIL+1))
      fi
    done
    # …and the PLURAL-rank residual above is measured on BOTH sides, so it cannot become a lane-only
    # difference (a plural rank is prose by the same alnum-flank rule, so only the `P3` is read).
    _lvafile "$TMP/lva-plural.log" 'ISSUES 3 P1s, P3'
    if [ "$(_fs 'ISSUES 3 P1s, P3')" = "ADVISORY" ] && _lva "$TMP/lva-plural.log"; then
      echo "  ✅ parity: 'ISSUES 3 P1s, P3' is ADVISORY for BOTH paths (declared residual: a plural rank is prose, the safe direction)"; PASS=$((PASS+1))
    else
      echo "  ❌ parity broken on 'ISSUES 3 P1s, P3' — producer=[$(_fs 'ISSUES 3 P1s, P3')] lane_advisory=$( _lva "$TMP/lva-plural.log" && echo yes || echo no)"; FAIL=$((FAIL+1))
    fi
    # …and the CONTROL for that boundary: a rank behind PUNCTUATION still blocks on both sides, so the
    # rows above cannot be satisfied by simply deleting the blocking test.
    _lvafile "$TMP/lva-punct.log" 'ISSUES 2 (P1) P3'
    if [ "$(_fs 'ISSUES 2 (P1) P3')" = "BLOCKING" ] && ! _lva "$TMP/lva-punct.log"; then
      echo "  ✅ parity: 'ISSUES 2 (P1) P3' is BLOCKING for BOTH paths (a punctuation-bounded rank is a rank)"; PASS=$((PASS+1))
    else
      echo "  ❌ parity broken on 'ISSUES 2 (P1) P3' — producer=[$(_fs 'ISSUES 2 (P1) P3')] lane_advisory=$( _lva "$TMP/lva-punct.log" && echo yes || echo no)"; FAIL=$((FAIL+1))
    fi
    # ⛔ `ISSUES 0` IS "FOUND NONE", NOT A FIX LIST (parity P2 — the #2132 class on the lane path):
    # the producer reads NO-VERDICT and re-reviews; a bare `[0-9]+` match told the lane FIX_REQUIRED.
    if [ "$(_vc 'ISSUES 0')" = "NO-VERDICT" ] && ! _lvap "$TMP/lva-zero.log"; then
      echo "  ✅ parity: 'ISSUES 0' is NO-VERDICT for both paths (a count of zero is not a fix list)"; PASS=$((PASS+1))
    else
      echo "  ❌ parity broken on 'ISSUES 0' — producer=[$(_vc 'ISSUES 0')] lane_findings=$( _lvap "$TMP/lva-zero.log" && echo yes || echo no)"; FAIL=$((FAIL+1))
    fi
    # ⛔ AND THE LAST VERDICT LINE WINS, as it does for the producer: `ISSUES 2` followed by `ISSUES 0`
    # is NO-VERDICT there, so the lane must not read the older line as a live fix list.
    if _lvap "$TMP/lva-two.log"; then
      echo "  ❌ lane-merge.sh read an OLDER 'ISSUES 2' line after a newer 'ISSUES 0'"; FAIL=$((FAIL+1))
    else
      echo "  ✅ the lane reads the reviewer's LAST verdict line, like the producer"; PASS=$((PASS+1))
    fi
  else
    echo "  ❌ lane-merge.sh's verdict-line helpers could not be extracted — the lane path's severity rule is UNPROVEN, never green"; FAIL=$((FAIL+1))
  fi
  # (f) ⛔ THE SECOND VERDICT-LESS PARK PATH IS ADVISORY-AWARE TOO (round 7 of that review, P2 —
  # MEASURED). `review_abandoned_record` is what the EXIT trap calls when a reviewer run died without a
  # verdict, and the advisory design DELIBERATELY preserves `reviewdisp-<PR>` — which makes an advisory
  # head exactly the head that sits at MAX_REVIEW_TRIES, so a crash lands this reason on it. It used to
  # say "nothing was reviewed here" and name a reviewer budget for a head holding a usable P3-only
  # verdict, and its lift command left `reviewdisp` at the cap, so "accept the nits" re-parked on the
  # next cycle. Driven from the SHIPPED function (with the shipped budget helpers), not by grep.
  awk '/^review_abandoned_record\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$MERGE" > "$TMP/abandoned.sh"
  if grep -q '^review_abandoned_record() {' "$TMP/abandoned.sh" && bash -n "$TMP/abandoned.sh" 2>/dev/null; then
    RA="$TMP/rao"; rm -rf "$RA"; mkdir -p "$RA/state"; : > "$RA/merge.log"
    printf 'aaa7 3\n' > "$RA/state/reviewdisp-2132"; printf 'P3-ONLY\n' > "$RA/state/advisory-2132-aaa7"
    ( O="$RA"; L="$RA/merge.log"; PR=2132; HEAD=aaa7; MAX_REVIEW_TRIES=3; LAST=""; REV_STARTED=1; REV_RECORDED=0
      park() { printf '%s\n' "$*" > "$RA/parkreason"; }
      . "$TMP/reviewstate.sh"; . "$TMP/abandoned.sh"; review_abandoned_record ) >/dev/null 2>&1 || true
    # ⚠ THE REASON IS BUILT WITH DOUBLE QUOTES, so `$PR`/`$O` are ALREADY EXPANDED in it: assert on the
    # CONCRETE path the operator is told to remove (`reviewdisp-2132`), never on the literal `$PR`.
    if [ -f "$RA/parkreason" ] && grep -q 'ALREADY CARRIES A P3-ONLY' "$RA/parkreason" && grep -q 'reviewdisp-2132' "$RA/parkreason"; then
      echo "  ✅ a crashed reviewer at an ADVISORY head parks with the advisory named and a lift command that clears the bound"; PASS=$((PASS+1))
    else
      echo "  ❌ the abandoned-run park at an advisory head does not name it / its lift command cannot un-park (reason=[$( [ -f "$RA/parkreason" ] && tr '\n' ' ' < "$RA/parkreason" | cut -c1-200 || echo none)])"; FAIL=$((FAIL+1))
    fi
    # CONTROL: with NO advisory, the original sentence and the budget remedy are still what is written.
    rm -f "$RA/parkreason" "$RA/state/advisory-2132-aaa7"
    ( O="$RA"; L="$RA/merge.log"; PR=2132; HEAD=aaa7; MAX_REVIEW_TRIES=3; LAST=""; REV_STARTED=1; REV_RECORDED=0
      park() { printf '%s\n' "$*" > "$RA/parkreason"; }
      . "$TMP/reviewstate.sh"; . "$TMP/abandoned.sh"; review_abandoned_record ) >/dev/null 2>&1 || true
    if [ -f "$RA/parkreason" ] && grep -q 'nothing was reviewed here' "$RA/parkreason" && ! grep -q 'ADVISORY' "$RA/parkreason"; then
      echo "  ✅ …while a head with NO advisory keeps the original reason (the branch is the marker, not a rewrite)"; PASS=$((PASS+1))
    else
      echo "  ❌ the non-advisory abandoned-run reason changed (reason=[$( [ -f "$RA/parkreason" ] && tr '\n' ' ' < "$RA/parkreason" | cut -c1-200 || echo none)])"; FAIL=$((FAIL+1))
    fi
  else
    echo "  ❌ review_abandoned_record could not be extracted — the second verdict-less park path is UNPROVEN, never green"; FAIL=$((FAIL+1))
  fi
  # (g) ⛔ THE REVIEW-CAP PARK REASON IS ADVISORY-AWARE (fresh review of #4241, P3). With the per-head
  # budget deliberately preserved, a P3-only head reaches REVIEW-CAP as its deterministic terminal, and
  # the standard reason then asserts the reviewer "never produced a usable verdict" — false (it did)
  # — and prints a reviewer-budget remedy that only re-arms the same cycles. A presence pin, so the
  # discriminator cannot be deleted while the rest of the suite stays green.
  # ⛔ THE PIN NAMES THE **TEST**, NOT A STRING THE REMEDY ALSO CARRIES (fresh review of #4241, P3 —
  # MEASURED). It used to grep for `state/advisory-$PR-${HEAD_N:-}`, which also appears in the SAME
  # arm's `_cap_why` rm-recipe — so replacing the discriminator with `if false; then` left the pin
  # GREEN while a P3-only head parked claiming "the reviewer never produced a usable verdict".
  # `[ -f "$O/state/advisory-$PR-${HEAD_N:-}" ]` is the file TEST itself and appears nowhere else.
  if grep -qF '[ -f "$O/state/advisory-$PR-${HEAD_N:-}" ]' "$ORCH"; then
    echo "  ✅ orch-loop.sh's REVIEW-CAP reason reads the advisory marker (no false 'no usable verdict' at a P3-only head)"; PASS=$((PASS+1))
  else
    echo "  ❌ the REVIEW-CAP park reason does not read the advisory marker — a P3-only head parks with a false diagnosis"; FAIL=$((FAIL+1))
  fi
  # (g2) ⛔ AND THE REVIEW-**CEILING** REASON IS ADVISORY-AWARE, DRIVEN (fresh review of #4241, P3).
  # An advisory head is REACHABLE on that arm: it reads NEEDS-REVIEW, its per-head budget is preserved,
  # and the ceiling is keyed per PR — so head A spends most of the rounds and a later P3-only head H
  # parks there with `stale_findings=0` beside a verdict that DID exist. `review_round_remaining` counts
  # `needsfix-*` only, so the advisory record is invisible to it; the marker at the head is the only
  # discriminator. Driven, not pinned: a presence pin cannot tell a live discriminator from one neutered
  # to `if false`.
  { ex review_round_remaining; ex review_ceiling_line; ex review_ceiling_reason; } > "$TMP/fn_ceiling.sh"
  if grep -q '^review_ceiling_reason() {' "$TMP/fn_ceiling.sh" && grep -q '^review_ceiling_line() {' "$TMP/fn_ceiling.sh" && bash -n "$TMP/fn_ceiling.sh" 2>/dev/null; then
    CO="$TMP/ceilO"; mkdir -p "$CO/state"
    _creason() { ( O="$CO"; . "$TMP/fn_ceiling.sh"; review_ceiling_reason "$@" ); }
    : > "$CO/state/advisory-2132-c0c0c0c0"
    _r_adv="$(_creason 2132 c0c0c0c0 10 10)"
    if grep -qi 'ADVISORY' <<<"$_r_adv" && ! grep -qi 'no usable verdict' <<<"$_r_adv" && grep -qF 'stale_findings=0' <<<"$_r_adv"; then
      echo "  ✅ an ADVISORY head parked at the REVIEW CEILING gets the truth (no 'no usable verdict', the marker named) — the human remedy, not a reviewer-budget one"; PASS=$((PASS+1))
    else
      echo "  ❌ the REVIEW-CEILING reason still gives a P3-only head the no-usable-verdict diagnosis: [$(printf '%s' "$_r_adv" | cut -c1-220)]"; FAIL=$((FAIL+1))
    fi
    rm -f "$CO/state/advisory-2132-c0c0c0c0"
    _r_plain="$(_creason 2132 c0c0c0c0 10 10)"
    if grep -qi 'no usable verdict' <<<"$_r_plain" && ! grep -qF "this head's verdict is P3-ONLY" <<<"$_r_plain"; then
      echo "  ✅ …while a head with NO advisory record keeps the no-verdict diagnosis (the discriminator is the marker, not the wording)"; PASS=$((PASS+1))
    else
      echo "  ❌ the no-advisory branch lost its diagnosis (the discriminator fires without its marker): [$(printf '%s' "$_r_plain" | cut -c1-220)]"; FAIL=$((FAIL+1))
    fi
    : > "$CO/state/advisory-2132-c1c1c1c1"
    _r_other="$(_creason 2132 d0d0d0d0 10 10)"
    if grep -qi 'no usable verdict' <<<"$_r_other"; then
      echo "  ✅ …and it is HEAD-KEYED: an advisory record at another head does not change this head's diagnosis"; PASS=$((PASS+1))
    else
      echo "  ❌ the ceiling reason read an advisory record from ANOTHER head"; FAIL=$((FAIL+1))
    fi
    rm -f "$CO/state/advisory-2132-c1c1c1c1"
    # (g3) ⛔ THE ADVISORY TAIL MUST NOT CONTRADICT THE SAME SENTENCE'S OWN COUNT (fresh review of
    # #4241, P3 — MEASURED). It asserted "which is why stale_findings reads 0" UNCONDITIONALLY while
    # `_rcl` carries `$(review_round_remaining)` — so a PR whose EARLIER head left a `needsfix-*`
    # marker and whose live head carries an advisory record printed `stale_findings=1 heads=aaaa1111`
    # and, twelve words later, "which is why stale_findings reads 0". A reason that refutes itself
    # teaches the operator the field is noise. Driven, not pinned: the 0-case row above cannot see it.
    : > "$CO/state/advisory-2132-c0c0c0c0"; : > "$CO/state/needsfix-2132-aaaa1111"
    _r_stale="$(_creason 2132 c0c0c0c0 10 10)"
    if grep -qF 'stale_findings=1' <<<"$_r_stale" && ! grep -qF 'stale_findings reads 0' <<<"$_r_stale" && grep -qF 'P3-ONLY' <<<"$_r_stale"; then
      echo "  ✅ …and an advisory head that ALSO carries an earlier head's findings does NOT claim stale_findings reads 0 (the count cannot contradict itself)"; PASS=$((PASS+1))
    else
      echo "  ❌ the ADVISORY reason contradicts its own stale_findings reading: [$(printf '%s' "$_r_stale" | cut -c1-260)]"; FAIL=$((FAIL+1))
    fi
    rm -f "$CO/state/advisory-2132-c0c0c0c0" "$CO/state/needsfix-2132-aaaa1111"
    # ⛔ AND THE REASON IS WIRED TO THE ARM THAT PARKS (fresh review of #4242, P2 — MEASURED). Every row
    # above drives the FUNCTION, and the (c4u) row in pr-dispatch renders it too — so reverting the call
    # site to the pre-change expression makes `review_ceiling_reason` DEAD CODE (only a comment names it)
    # while all four suites stay green, and no operator can ever see the advisory-aware diagnosis. This
    # PR added a call-site pin for the severity argument and a presence pin for the REVIEW-CAP marker;
    # the ceiling arm had no equivalent. Pin the exact call, then prove the pin live by reverting it.
    # ⛔ THE PIN IS LINE-ANCHORED, NOT MERELY COMMENT-STRIPPED (fresh reviews of #4247, two P2s —
    # MEASURED). v1 grepped `"$ORCH"` unstripped, so a comment quoting the invocation satisfied it. v2
    # stripped line-LEADING comments only — and this file has hundreds of lines whose `#` FOLLOWS code,
    # so ONE INLINE comment (`code … # was: _rcl="$(review_ceiling_reason "$PR" "${HEAD_N:-}"
    # "$_rrn" "${MAX_REVIEW:-10}")"`) moved the block from 2 passed to 3 passed over a REVERTED arm,
    # because the mutant's trigger was inside that comment too, so it rewrote the prose rather than the
    # (already reverted) code: it certified the vacuity it exists to catch, one strip-rule away. An ERE
    # anchored at the START of the line cannot be satisfied by a trailing comment, and the mutants keep
    # their own anchor, so prose cannot absorb a mutation.
    # ⛔ THE PIN CHECKS THE *CONSUMPTION*, NOT JUST THE ASSIGNMENT (fresh review of #4249, P3 — MEASURED).
    # The row's label claims the arm "PARKS the reason review_ceiling_reason builds", but a presence-only
    # grep for the assignment stayed GREEN when the consumer was rewritten to park a LITERAL —
    # `park_ctrl "$PR" "${HEAD_N:-}" "a literal reason"` measured every row green. That is exactly the
    # dead-code outcome this pin exists to prevent: the function is computed and then thrown away, and no
    # operator ever sees it. So the predicate requires BOTH legs — the ACTIVE assignment, AND the ACTIVE
    # `park_ctrl` call that passes `"$_rcl"` — and BOTH legs are line-anchored, so neither can be
    # satisfied by a `#`-commented line.
    _ceil_code="$TMP/ceilwire.code.sh"
    grep -v '^[[:space:]]*#' "$ORCH" > "$_ceil_code"
    _ceil_build='^[[:space:]]*_rcl="\$\(review_ceiling_reason "\$PR" "\$\{HEAD_N:-\}" "\$_rrn" "\$\{MAX_REVIEW:-10\}"\)"'
    _ceil_park='^[[:space:]]*if park_ctrl "\$PR" "\$\{HEAD_N:-\}" "\$_rcl"; then'
    # ONE predicate, applied to the shipped tree, to EVERY mutant, and to the negative control below —
    # so a mutant cannot be graded by a different rule than the one it is supposed to defeat.
    _ceil_wired() { grep -qE "$_ceil_build" "$1" && grep -qE "$_ceil_park" "$1"; }
    if _ceil_wired "$_ceil_code"; then
      echo "  ✅ orch-loop.sh's REVIEW-CEILING arm PARKS the reason review_ceiling_reason builds (it is assigned AND consumed by park_ctrl — the advisory-aware one is wired, not dead code)"; PASS=$((PASS+1))
    else
      echo "  ❌ the REVIEW-CEILING arm no longer both BUILDS the reason with review_ceiling_reason and PARKS it — the advisory-aware diagnosis is DEAD CODE (a reason computed and discarded is the same harm): the function is driven by these rows and rendered by (c4u), so the suite stays green while no operator ever sees it"; FAIL=$((FAIL+1))
    fi
    # MUTANT: revert ONLY that call site (to the pre-change `review_ceiling_line` shape) and require the
    # pin above to red. Two reverts, because the row makes two claims: the BUILD (the call) and the
    # PARK (the reason reaches park_ctrl).
    # ⛔ NO `sed -i` HERE (fresh review of #4247, P2 — MEASURED). A bare `sed -i` is GNU-only, so
    # `scripts/check-portability-traps.sh` refuses this suite (`sed-in-place-gnu: baseline=0 live=1`) and
    # reds `bash-suites`; on the owner's macOS box BSD sed consumes the SCRIPT as the backup extension,
    # edits nothing, and `2>/dev/null || true` swallows the error.
    # ⛔ THE REVERT IS AN INDEPENDENT TRANSFORM, NEVER `grep -vE <the predicate's own pattern>` (fresh
    # review of #4249, measured round 2). `grep -vE P | grep -qE P` is unsatisfiable for every input, so
    # that draft printed "the pin is live" over a file whose call had ALREADY been removed — the exact
    # silent-✅ class this PR exists to kill. Each mutant below SUBSTITUTES the protected text and COUNTS
    # the lines it rewrote (`_m1`/`_m2`/`_m3`): 0 means the transform no-opped (VACUOUS) and >1 means it
    # touched more than the call, and both are failures rather than a green row.
    # ⛔ NO `sub()` STRIPPING THE 4TH ARG (fix of this PR's own earlier mutant — MEASURED: 0 MATCHES).
    # It read `sub(/ "\$\{MAX_REVIEW:-10\}"$/, "")`, which requires END-OF-LINE right after the closing
    # quote — while the shipped line ends `"${MAX_REVIEW:-10}")"`. So it matched NOTHING, and had it
    # ever fired it would have produced a THREE-arg call that never existed. The substitution alone IS
    # the pre-change shape, exactly as #4242 (e96e769bc:648) replaced it. An inert transform inside the
    # very mutant that proves non-vacuity is the same false confidence this PR exists to close one level
    # up, so the rewrite's OUTPUT is asserted below rather than believed.
    # ⛔ NO `awk -v` FOR THE PATTERNS, AND NO `\$` INSIDE AN AWK STRING (fresh review of #4247, two P2s/
    # P3s — MEASURED). `awk -v` runs ESCAPE PROCESSING on the assignment, so a pattern carrying
    # `\$ \( \{ \}` arrived stripped: `$` became an END-OF-LINE anchor mid-pattern and `(` a group,
    # i.e. UNSATISFIABLE — the pin stayed green (grep does not eat backslashes) while BOTH mutants
    # matched nothing. And `\$` inside an awk STRING constant is undefined (gawk/nawk drop it, mawk keeps
    # it), so the park mutant's replacement was byte-different per implementation. Both rewrites are bash
    # line loops over the SAME line-anchored patterns the pin uses, so a mutant cannot be absorbed by
    # prose the pin ignores.
    _m1=0
    while IFS= read -r _l; do
      if [[ "$_l" =~ $_ceil_build ]]; then
        printf '%s\n' "${_l/review_ceiling_reason/review_ceiling_line}"; _m1=$((_m1+1))
      else printf '%s\n' "$_l"; fi
    done < "$_ceil_code" > "$TMP/ceilwire.mut.sh"
    if [ "$_m1" -ne 1 ] || [ ! -s "$TMP/ceilwire.mut.sh" ]; then
      echo "  ❌ MUTANT: the build-call revert rewrote ${_m1} line(s), not exactly 1 — the mutation either never happened or touched more than the call, so this row would certify a pin it never tested"; FAIL=$((FAIL+1))
    elif _ceil_wired "$TMP/ceilwire.mut.sh"; then
      echo "  ❌ MUTANT: the ceiling-wiring pin survives reverting the call site — it is matching something other than the shipped call (VACUOUS)"; FAIL=$((FAIL+1))
    else
      echo "  ✅ MUTANT: reverting the ceiling arm's call to review_ceiling_line makes the wiring pin red (the pin is live)"; PASS=$((PASS+1))
    fi
    # …and the transform's OUTPUT is graded, not believed: the pre-change call must APPEAR in the mutant
    # and be ABSENT from the unmutated capture (so a no-op cannot satisfy it either direction).
    if grep -qF '_rcl="$(review_ceiling_line "$PR" "${HEAD_N:-}" "$_rrn" "${MAX_REVIEW:-10}")"' "$TMP/ceilwire.mut.sh" \
       && ! grep -qF '_rcl="$(review_ceiling_line "$PR" "${HEAD_N:-}" "$_rrn" "${MAX_REVIEW:-10}")"' "$_ceil_code"; then
      echo "  ✅ MUTANT: the rewrite yields EXACTLY the pre-change call shape (4 args, as #4242 left it) — a transform that silently no-ops or drops an argument cannot satisfy this"; PASS=$((PASS+1))
    else
      echo "  ❌ MUTANT: the revert did not produce the pre-change 4-arg call shape (in mutant=$(grep -qF '_rcl="$(review_ceiling_line "$PR" "${HEAD_N:-}" "$_rrn" "${MAX_REVIEW:-10}")"' "$TMP/ceilwire.mut.sh" && echo yes || echo no), already in source=$(grep -qF '_rcl="$(review_ceiling_line "$PR" "${HEAD_N:-}" "$_rrn" "${MAX_REVIEW:-10}")"' "$_ceil_code" && echo yes || echo no)) — a transform that silently no-ops (or drops an argument) proves nothing about the pin"; FAIL=$((FAIL+1))
    fi
    _m2=0
    while IFS= read -r _l; do
      if [[ "$_l" =~ $_ceil_park ]]; then
        printf '%sif park_ctrl "$PR" "${HEAD_N:-}" "$(review_ceiling_line "$PR" "${HEAD_N:-}" "$_rrn" "${MAX_REVIEW:-10}")"; then\n' "${_l%%if park_ctrl*}"; _m2=$((_m2+1))
      else printf '%s\n' "$_l"; fi
    done < "$_ceil_code" > "$TMP/ceilwire.parkmut.sh"
    if [ "$_m2" -ne 1 ] || [ ! -s "$TMP/ceilwire.parkmut.sh" ]; then
      echo "  ❌ MUTANT: the park-site revert rewrote ${_m2} line(s), not exactly 1 — the mutation either never happened or touched more than the call, so this row would certify a pin it never tested"; FAIL=$((FAIL+1))
    elif _ceil_wired "$TMP/ceilwire.parkmut.sh"; then
      echo "  ❌ MUTANT: the reason can be computed and DISCARDED (the park pin survives) — the row claims the arm PARKS it, so it must red"; FAIL=$((FAIL+1))
    else
      echo "  ✅ MUTANT: parking a freshly-computed line instead of \$_rcl makes the row red (the reason must REACH the park, not merely be built)"; PASS=$((PASS+1))
    fi
    # MUTANT (CONSUMER leg — the exact mutation that defeated the presence-only draft, fresh review of
    # #4249 P3, MEASURED): park a LITERAL instead of `$_rcl`. The assignment leg still matches, so ONLY
    # the consumption leg can red this — which is the whole claim the row's label makes.
    _m3=0
    while IFS= read -r _l; do
      if [[ "$_l" =~ $_ceil_park ]]; then
        printf '%sif park_ctrl "$PR" "${HEAD_N:-}" "a literal reason"; then\n' "${_l%%if park_ctrl*}"; _m3=$((_m3+1))
      else printf '%s\n' "$_l"; fi
    done < "$_ceil_code" > "$TMP/ceilwire.litmut.sh"
    if [ "$_m3" -ne 1 ] || [ ! -s "$TMP/ceilwire.litmut.sh" ]; then
      echo "  ❌ MUTANT (consumer leg): the literal-park rewrite rewrote ${_m3} line(s), not exactly 1 — park_ctrl's \$_rcl argument was not found, so the CONSUMPTION is UNPROVEN"; FAIL=$((FAIL+1))
    elif _ceil_wired "$TMP/ceilwire.litmut.sh"; then
      echo "  ❌ MUTANT (consumer leg): the wiring pin survives parking a LITERAL reason — it matches the ASSIGNMENT but not the CONSUMPTION, so review_ceiling_reason can be dead code while the suite is green"; FAIL=$((FAIL+1))
    else
      echo "  ✅ MUTANT (consumer leg): parking a LITERAL instead of \$_rcl makes the wiring pin red (the pin proves the reason is CONSUMED, not merely built)"; PASS=$((PASS+1))
    fi
    # NEGATIVE CONTROL: a COMMENT quoting the same call must NOT satisfy the pin (measured: the text-grep
    # draft passed on a commented-out arm, so the arm could be dead while green). The control CARRIES the
    # shipped PARK line, so the only thing it lacks is the ACTIVE assignment — otherwise the row would
    # pass for the wrong reason (an absent park, not a prose-satisfied build).
    _ceil_parkline=""
    while IFS= read -r _l; do
      if [[ "$_l" =~ $_ceil_park ]]; then _ceil_parkline="$_l"; break; fi
    done < "$_ceil_code"
    { printf '%s\n' '# _rcl="$(review_ceiling_reason "$PR" "${HEAD_N:-}" "$_rrn" "${MAX_REVIEW:-10}")"'
      printf '%s\n' "$_ceil_parkline"; } > "$TMP/ceilwire.comment.sh"
    if [ -z "$_ceil_parkline" ]; then
      echo "  ❌ NEGATIVE CONTROL: the control carries no PARK line, so it cannot isolate the assignment — the row would pass for the wrong reason"; FAIL=$((FAIL+1))
    elif _ceil_wired "$TMP/ceilwire.comment.sh"; then
      echo "  ❌ the ceiling-wiring pin is satisfied by a COMMENT quoting the call — it does not prove the arm is wired"; FAIL=$((FAIL+1))
    else
      echo "  ✅ the ceiling-wiring pin refuses a COMMENT-quoted call (it cannot be satisfied by prose)"; PASS=$((PASS+1))
    fi
  else
    echo "  ❌ could not extract review_ceiling_reason from orch-loop.sh — the ceiling's advisory discriminator is UNPROVEN, never green"; FAIL=$((FAIL+1))
  fi
  # (4) BOUNDED: a reviewer that never returns a verdict must not buy an unbounded run of PAID
  # reviews (the #1717 class, one input over). The count is per HEAD, so a push re-arms it.
  _clean; _rs NO-VERDICT dddd4444; _rs NO-VERDICT dddd4444
  [ -f "$RS/state/needsreview-2132-dddd4444" ] && [ ! -f "$RS/state/parked-2132" ] \
    && { echo "  ✅ a second no-verdict at the SAME head is still a re-review, not yet a park"; PASS=$((PASS+1)); } \
    || { echo "  ❌ the re-review loop did not survive its second attempt at one head (parked=$( [ -f "$RS/state/parked-2132" ] && echo yes || echo no))"; FAIL=$((FAIL+1)); }
  _rs NO-VERDICT dddd4444
  if [ "$(cat "$RS/state/parked-2132" 2>/dev/null)" = "dddd4444" ] && [ ! -f "$RS/state/needsreview-2132-dddd4444" ] \
     && grep -qi 'no usable verdict' "$RS/parkreason" 2>/dev/null; then
    echo "  ✅ MAX_REVIEW_TRIES PARKS the head — bounded, with a reason naming that NOTHING was reviewed"; PASS=$((PASS+1))
  else
    echo "  ❌ the no-verdict loop is UNBOUNDED (parked=[$(cat "$RS/state/parked-2132" 2>/dev/null)] marker=$( [ -f "$RS/state/needsreview-2132-dddd4444" ] && echo yes || echo no) reason=[$(cat "$RS/parkreason" 2>/dev/null | cut -c1-60)])"; FAIL=$((FAIL+1))
  fi
  # (5) …and the bound belongs to the HEAD: a new push retries instead of inheriting the cap.
  _rs NO-VERDICT eeee5555
  [ -f "$RS/state/needsreview-2132-eeee5555" ] \
    && { echo "  ✅ a NEW head re-arms the re-review budget (it does not inherit the previous head's cap)"; PASS=$((PASS+1)); } \
    || { echo "  ❌ a new head inherited the old head's re-review count and was parked without an attempt"; FAIL=$((FAIL+1)); }
  # (5b) ⛔ A PARK MUST NOT LEAVE SUPERSEEDED MARKERS BEHIND (review round 5, P2). The park branch used
  # to remove only the marker AT the parked head, so residue at another head was counted by report.sh
  # as "stalled on evidence" while the SAME PR was also counted by the parked line — one PR, two
  # queues, two remedies. MAX_REVIEW_TRIES=1 makes the first run park; the earlier marker must be gone.
  _clean; _rs NO-VERDICT 1111aaaa; _rs NO-VERDICT 2222bbbb 1
  _residue="$(ls "$RS/state/" | grep '^needsreview-2132-' || true)"
  if [ "$(cat "$RS/state/parked-2132" 2>/dev/null)" = "2222bbbb" ] && [ -z "$_residue" ]; then
    echo "  ✅ a PARK removes the PR's whole marker set (no superseded-head residue left for report.sh to double-count)"; PASS=$((PASS+1))
  else
    echo "  ❌ the park left residue (parked=[$(cat "$RS/state/parked-2132" 2>/dev/null)] markers=[${_residue:-none}])"; FAIL=$((FAIL+1))
  fi
  # (5b) ⛔ A USABLE VERDICT RESETS THE VERDICT-LESS COUNTER (review round 10, P2). The counter bounds
  # CONSECUTIVE verdict-less runs; without a reset, N-1 timeouts followed by a verified CLEAN (or by
  # findings) still parked the head on the next timeout, with a reason claiming nothing had been
  # reviewed at a head that had been. Both resets are driven.
  _clean; _rs NO-VERDICT 9999aaaa; _rs NO-VERDICT 9999aaaa; _rc 9999aaaa
  _rs NO-VERDICT 9999aaaa
  if [ ! -f "$RS/state/parked-2132" ] && [ "$(cat "$RS/state/reviewdisp-2132" 2>/dev/null | awk '{print $2}')" = "1" ]; then
    echo "  ✅ a verified CLEAN resets the verdict-less counter (one timeout after it does not park)"; PASS=$((PASS+1))
  else
    echo "  ❌ the counter survived a verified CLEAN (parked=$(cat "$RS/state/parked-2132" 2>/dev/null) count=$(cat "$RS/state/reviewdisp-2132" 2>/dev/null))"; FAIL=$((FAIL+1))
  fi
  _clean; _rs NO-VERDICT 7777bbbb; _rs NO-VERDICT 7777bbbb; _rs ISSUES 7777bbbb
  rm -f "$RS/state/needsfix-2132-7777bbbb"; : > "$RS/state/fixspend-2132-7777bbbb"
  _rs NO-VERDICT 7777bbbb
  if [ ! -f "$RS/state/parked-2132" ] && [ "$(cat "$RS/state/reviewdisp-2132" 2>/dev/null | awk '{print $2}')" = "1" ]; then
    echo "  ✅ a FINDINGS verdict resets it too (a fixer is the remedy, not a park)"; PASS=$((PASS+1))
  else
    echo "  ❌ the counter survived a findings verdict (parked=$(cat "$RS/state/parked-2132" 2>/dev/null) count=$(cat "$RS/state/reviewdisp-2132" 2>/dev/null))"; FAIL=$((FAIL+1))
  fi
  # ⛔ THE TWO PREDICATES ARE SPELLING-INDEPENDENT ON PURPOSE (found by the #3174 reviewer). They
  # used to be `grep -qF 'review_state_record "$(verdict_class "$LAST")'` and
  # `! grep -qF 'touch "$O/state/needsfix-$PR-$HEAD"'`, which grade the VERB instead of the EFFECT:
  # measured, a `*)` arm that keeps the classifier call and adds `: > "$O/state/needsfix-$PR-$HEAD"`
  # still printed this assertion's ✅ line (476 passed, 0 failed) — the pre-#2132 defect intact and
  # the suite green. `: >` is not exotic: merge-one.sh uses it in its own marker writes and this
  # suite uses it to mint markers. The MARKER PATH is the invariant, so the absence test names the
  # path; and the classifier call must be a LIVE line, so comments are stripped first (a commented-
  # out call satisfied the old substring test).
  #   shipped  → 0 refs to state/needsfix-, 1 live classifier call          → ✅
  #   mut1     → touch …/needsfix-…, no classifier call                     → ❌ wiring
  #   mut4     → classifier call KEPT + `: > …/needsfix-…`                  → ❌ wiring
  # ⛔ AND BOTH ARMS MUST COME FROM THE ONE `case` THAT DISPATCHES ON THE REVIEWER'S VERDICT
  # (agent-infra#3174). merge-one.sh holds MORE THAN ONE arm that opens `  *)` at column 4 — the
  # check-carry `case "$CC_RC"` does (`  *)` at 1165), and its body closes on `    fi ;;`, NOT on
  # `    ;;`. An unanchored /^  \*\)$/ therefore started at THAT arm, its terminator never matched,
  # and the capture ran on past that `esac` to the next `    ;;` — 1061 lines that CONTAIN the CLEAN
  # arm's own `review_state_clear` (so the arm-membership test below read it as "in the no-verdict
  # arm") and EXCLUDE the `*)` arm's classifier call (so the wiring test below read the classifier as
  # absent). Both assertions inverted on a CORRECT tree: measured 2 red of 474 at origin/main
  # 6da181ef, while every neighbouring assertion about the same two arms passed. This suite's
  # contract is an assertion that fails on the BROKEN tree, so an extractor that fails on a correct
  # one is a defect in the extractor, not in merge-one.sh — which routes through the classifier at
  # line 2234 exactly as #2132 requires and carries no unconditional fixer marker.
  # Anchor: the no-verdict arm is the first `  *)` that FOLLOWS the `CLEAN*)` arm, and each arm ends
  # at the first `    ;;` after its OWN opening line.
  _clean_ln="$(awk '/^  CLEAN\*\)$/{print NR; exit}' "$MERGE")"
  _star_ln="$(awk -v c="${_clean_ln:-0}" '/^  \*\)$/ && NR>c {print NR; exit}' "$MERGE")"
  : > "$TMP/merge_clean_arm.sh"; : > "$TMP/merge_star_arm.sh"
  _arms_ok=1
  if [ -n "${_clean_ln:-}" ] && [ -n "${_star_ln:-}" ]; then
    awk -v s="$_clean_ln" 'NR>=s{print} NR>s && /^    ;;$/{exit}' "$MERGE" > "$TMP/merge_clean_arm.sh"
    awk -v s="$_star_ln"  'NR>=s{print} NR>s && /^    ;;$/{exit}' "$MERGE" > "$TMP/merge_star_arm.sh"
    # An arm carries at least its opening AND its terminating line. A 1-line capture means the
    # terminator was never found, and every grep below would then answer about a fragment.
    [ "$(awk 'END{print NR+0}' "$TMP/merge_clean_arm.sh")" -ge 2 ] \
      && [ "$(awk 'END{print NR+0}' "$TMP/merge_star_arm.sh")" -ge 2 ] || _arms_ok=0
  else
    _arms_ok=0
  fi
  if [ "$_arms_ok" -ne 1 ]; then
    echo "  ❌ merge-one.sh's no-verdict arm could not be extracted (CLEAN arm at ${_clean_ln:-none}, no-verdict arm at ${_star_ln:-none}) — the wiring is UNPROVEN, never green"; FAIL=$((FAIL+1))
  # ⛔ NO `producer | grep -q` (#841/#864): the SHAPE is refused repo-wide by
  # `scripts/check-no-sigpipe-grep.sh`, and that guard is what reddened main in #3030. Where `pipefail`
  # IS open — the producer then takes SIGPIPE once `grep -q` exits at its first match — the inversion
  # needs the payload to outrun the pipe buffer after the match; ⛔ THIS file runs `set -u` only, so it
  # is not reachable HERE, and the capture is taken for the shape. It is behaviour-identical either
  # way: `-v`'s line selection and `-qF`'s per-line substring semantics are preserved exactly, because
  # the pattern holds no newline and can therefore never span a line boundary, and an empty capture
  # matches nothing — as the empty pipeline matched nothing.
  elif _star_body="$(grep -v '^[[:space:]]*#' "$TMP/merge_star_arm.sh")" \
    && grep -qF 'review_state_record "$(verdict_class "$LAST")"' <<<"$_star_body" \
     && ! grep -q 'state/needsfix-' "$TMP/merge_star_arm.sh"; then
    echo "  ✅ merge-one.sh's verdict arm routes through the classifier (no unconditional fixer marker)"; PASS=$((PASS+1))
  else
    echo "  ❌ merge-one.sh's verdict arm does not route through the classifier, or still writes the fixer marker unconditionally"; FAIL=$((FAIL+1))
  fi
  # ⛔ AND THE SEVERITY RIDES THAT CALL (agent-infra#4241; fresh-context review, P3). The rows above
  # drive the producer, the writer and the reader as three separate pieces — so the call site could be
  # reverted to the pre-change ONE-argument form and every one of them would stay GREEN while the
  # whole split is INERT. That is the same false-PASS shape the comment above measures for the marker
  # write, one line over. Asserted PRESENT (so its removal reddens), on the arm body with comments
  # stripped, so a commented-out call cannot satisfy it.
  if [ "$_arms_ok" = 1 ] && _star_body="$(grep -v '^[[:space:]]*#' "$TMP/merge_star_arm.sh")" \
     && grep -qF 'review_state_record "$(verdict_class "$LAST")" "$(finding_severity "$LAST")"' <<<"$_star_body"; then
    echo "  ✅ …and the arm PASSES \$(finding_severity …) to the writer (a one-argument call would make the split inert)"; PASS=$((PASS+1))
  else
    echo "  ❌ the verdict arm does not pass \$(finding_severity …) to review_state_record — the #4241 severity split would be inert"; FAIL=$((FAIL+1))
  fi
  # (7) ⛔ THE CLEAR ARM (#2132 Required item 4): a COMPLETED review at the new head clears the
  # state. Without this assertion the clear sites could be deleted outright and the suite stayed
  # green — i.e. the half of the requirement that makes the state temporary was untested.
  _clean; _rs NO-VERDICT ffff6666
  _marker_before=$([ -f "$RS/state/needsreview-2132-ffff6666" ] && echo yes || echo no)
  # ⛔ AND A FINDINGS MARKER AT THAT HEAD MUST GO TOO (review round 6, P2): a CLEAN verdict with a
  # verified marker is the LATEST verdict at the head, and `review_gate_state()` reads only `needsfix`,
  # so a leftover findings marker authorised a fixer for a head just reviewed CLEAN.
  : > "$RS/state/needsfix-2132-ffff6666"
  _rc ffff6666
  if [ "$_marker_before" = "yes" ] && [ ! -e "$RS/state/needsreview-2132-ffff6666" ] \
     && [ ! -e "$RS/state/needsfix-2132-ffff6666" ] \
     && [ "$(_rgs 2132 ffff6666)" = "NEEDS-REVIEW" ]; then
    echo "  ✅ verified evidence CLEARS the stale-evidence AND the findings state at that head (the head stops authorising a fixer)"; PASS=$((PASS+1))
  else
    echo "  ❌ the clear path left state behind (needsreview=$([ -e "$RS/state/needsreview-2132-ffff6666" ] && echo yes || echo no) needsfix=$([ -e "$RS/state/needsfix-2132-ffff6666" ] && echo yes || echo no) class=$(_rgs 2132 ffff6666))"; FAIL=$((FAIL+1))
  fi
  # (7c2) ⛔ THE SPEND RECORD DIES WITH THE CLEAR (review round 7, P2): it exists only to authorise
  # `refund_bailed_fixer` restoring the findings state at that head, so keeping it let a later bail at
  # the same head MINT a `needsfix` marker at a head with a signed CLEAN marker.
  _clean; : > "$RS/state/needsreview-2132-5555dddd"; : > "$RS/state/fixspend-2132-5555dddd"
  _rc 5555dddd
  if [ ! -e "$RS/state/fixspend-2132-5555dddd" ]; then
    echo "  ✅ the clear also consumes the spend record (a later bail cannot mint findings at a CLEAN head)"; PASS=$((PASS+1))
  else
    echo "  ❌ the spend record survived the clear — a later bail would restore a findings marker at a head with a signed CLEAN verdict"; FAIL=$((FAIL+1))
  fi
  # (7c) ⛔ A VERDICT-LESS RUN MUST NOT SUPERSEDE FINDINGS AT THE SAME HEAD (review round 6, P3):
  # nothing was pushed, so it carries no information about the head — and the old code deleted the
  # findings marker and then parked with a reason claiming nothing had been reviewed.
  _clean; _rs ISSUES 3333cccc; _rs NO-VERDICT 3333cccc; _rs NO-VERDICT 3333cccc; _rs NO-VERDICT 3333cccc
  if [ -f "$RS/state/needsfix-2132-3333cccc" ] && [ ! -f "$RS/state/parked-2132" ] \
     && [ "$(_rgs 2132 3333cccc)" = "NEEDS-FIX" ]; then
    echo "  ✅ a no-verdict run at a head that already has FINDINGS keeps NEEDS-FIX (and spends no re-review budget)"; PASS=$((PASS+1))
  else
    echo "  ❌ no-verdict runs erased the findings state at the same head (needsfix=$([ -f "$RS/state/needsfix-2132-3333cccc" ] && echo yes || echo no) parked=$(cat "$RS/state/parked-2132" 2>/dev/null) class=$(_rgs 2132 3333cccc))"; FAIL=$((FAIL+1))
  fi
  # (7b) …and the clear is CALLED, and only AFTER the signed marker verified: a clear above the
  # `marker_ok` guard would let a bare rc=0 (record-review ran but posted no verifiable marker) read
  # as a satisfied head and erase the evidence queue's only record of it.
  _guard_ln="$(grep -n 'if \[ "$marker_ok" -ne 1 \]' "$MERGE" | head -1 | cut -d: -f1)"
  _clear_ln="$(grep -n '^    review_state_clear$' "$MERGE" | head -1 | cut -d: -f1)"
  # ⛔ IF, NOT CASE (review round 2, P2). The first form was `case "x:y" in ''*|*:'' )`, and inside a
  # `case` PATTERN the quotes are stripped — `''*` IS `*`, which matched every value, so the failure
  # arm always ran: a permanent red over a correct tree, and a real ordering regression would print
  # the same line. Two explicit emptiness tests are the only way to say "either anchor is missing".
  # ⛔ AND ARM MEMBERSHIP IS PART OF THE CONTRACT (review round 4, P2). Line order alone accepts the
  # call ANYWHERE below the guard — including the `*)` arm, where every no-verdict run would delete
  # the marker it just wrote and a verified review would clear nothing, with the suite green. The
  # clear must be in the CLEAN arm and absent from the no-verdict arm; both arms are extracted above
  # from the shipped file, so this cannot be satisfied by a copy.
  if [ -z "${_guard_ln:-}" ] || [ -z "${_clear_ln:-}" ]; then
    echo "  ❌ could not locate the marker_ok guard and the review_state_clear call site in merge-one.sh"; FAIL=$((FAIL+1))
  elif [ "${_clear_ln}" -le "${_guard_ln}" ]; then
    echo "  ❌ the clear is invoked at line $_clear_ln, not after the marker_ok guard at line $_guard_ln — an unverified record would read as a clean head"; FAIL=$((FAIL+1))
  elif [ "$_arms_ok" -ne 1 ]; then
    echo "  ❌ the CLEAN and no-verdict arms could not be extracted from merge-one.sh — arm membership is UNPROVEN, not green"; FAIL=$((FAIL+1))
  elif ! grep -q '^    review_state_clear$' "$TMP/merge_clean_arm.sh"; then
    echo "  ❌ review_state_clear is NOT in the CLEAN arm — a verified review would clear nothing"; FAIL=$((FAIL+1))
  elif grep -q '^    review_state_clear$' "$TMP/merge_star_arm.sh"; then
    echo "  ❌ review_state_clear is in the NO-VERDICT arm — every no-verdict run would delete the marker it just wrote"; FAIL=$((FAIL+1))
  else
    echo "  ✅ the clear is in the CLEAN arm, ABSENT from the no-verdict arm, and reached only AFTER the marker verifies (line $_clear_ln > guard $_guard_ln)"; PASS=$((PASS+1))
  fi
  # (8) ⛔ NO ACCUMULATION (#2132 review round 1, P2): the marker set describes NOW. One marker per
  # PR — a head that advances must not leave the previous head's marker behind for report.sh to
  # count, or the published number could never fall back to 0.
  _clean; _rs NO-VERDICT 1111aaaa; _rs NO-VERDICT 2222bbbb
  _old=$([ -f "$RS/state/needsreview-2132-1111aaaa" ] && echo yes || echo no)
  _new=$([ -f "$RS/state/needsreview-2132-2222bbbb" ] && echo yes || echo no)
  if [ "$_old" = "no" ] && [ "$_new" = "yes" ]; then
    echo "  ✅ a new head REPLACES the previous head's stale-evidence marker (the set cannot only grow)"; PASS=$((PASS+1))
  else
    echo "  ❌ stale-evidence markers accumulate: old-head marker=$_old, current-head marker=$_new"; FAIL=$((FAIL+1))
  fi
  # (8b) ⛔ THE FINDINGS POPULATION IS ONE PER PR TOO (review rounds 7-9). A PR that collects findings
  # at several heads used to keep a marker for every head for its whole life — inert (both readers are
  # head-keyed) but an untested claim until here, and a state directory that only grows. Both writers of
  # an old head now prune: the ISSUES verdict and a NO-VERDICT run at a NEW head (which must keep the
  # same-head marker, so it prunes only after its early return).
  _clean; _rs ISSUES 3333dddd; _rs ISSUES 4444eeee
  _nf="$(ls "$RS/state/" 2>/dev/null | grep -c '^needsfix-2132-' || true)"
  if [ "$_nf" = "1" ] && [ -f "$RS/state/needsfix-2132-4444eeee" ] && [ ! -e "$RS/state/needsfix-2132-3333dddd" ]; then
    echo "  ✅ a new head REPLACES the previous head's FINDINGS marker (one marker per PR)"; PASS=$((PASS+1))
  else
    echo "  ❌ findings markers accumulate (count=$_nf kept=$(ls "$RS/state" | tr '\n' ' '))"; FAIL=$((FAIL+1))
  fi
  _clean; _rs ISSUES 5555gggg; _rs NO-VERDICT 6666hhhh
  _nf2="$(ls "$RS/state/" 2>/dev/null | grep -c '^needsfix-2132-' || true)"
  if [ "$_nf2" = "0" ] && [ -f "$RS/state/needsreview-2132-6666hhhh" ]; then
    echo "  ✅ a NO-VERDICT run at a NEW head prunes the old head's FINDINGS marker (the two writers agree)"; PASS=$((PASS+1))
  else
    echo "  ❌ an old findings marker survived a no-verdict run at a new head (needsfix count=$_nf2)"; FAIL=$((FAIL+1))
  fi
  # (9) ⛔ AND THE PUBLISHED COUNT IS OPEN-PRs-ONLY (#2132 review round 1, P2). Driven against a real
  # report.sh run with a stub `gh`: two markers exist, only ONE belongs to an open PR, so the line must
  # read 1 — a raw file count would read 2 and could never return to the 0 indicator (b) asks for.
  RPT="$TMP/rpt"; mkdir -p "$RPT/state" "$RPT/repo" "$TMP/ghstub"
  # ⛔ THE FIXTURE CHECKOUT MUST BE A REAL CHECKOUT, and every arm below needs it (measured — all of
  # (9)–(9c4) were RED before this line existed). `report.sh` stopped accepting a bare directory: its
  # `REPO` goes through `repo-slug.sh`'s `resolve_repo`, which PROVES `git rev-parse --show-toplevel`
  # answers and refuses by name otherwise, because a REPO that is not the intended checkout is how a
  # box graded the wrong repo silently (#2040/#3521). A plain `mkdir` therefore made report.sh exit 2
  # before ANY queue line — the arms then read `[]` and were red for a reason that had nothing to do
  # with the counting they pin. `git init` is the smallest thing that satisfies the check: the
  # counting arms never ask the checkout for a commit, a remote or a ref.
  git init -q "$RPT/repo"
  # ⛔ TWO markers for the SAME open PR and one for a PR that is not open (review round 2, P2): a
  # file count would print 3, an open-PR-only count prints 2, and the correct per-PR count prints 1.
  # The controller used to be able to leave two markers for one PR; report.sh must not report that as
  # two stalls even if a peer box does it.
  : > "$RPT/state/needsreview-6001-aaa"; : > "$RPT/state/needsreview-6001-bbb"; : > "$RPT/state/needsreview-6999-ccc"
  cat > "$TMP/ghstub/gh" <<'GHOPEN'
#!/bin/bash
case "$*" in *"--state open"*) printf '6001:head1\n6002:head2\n' ;; esac
exit 0
GHOPEN
  chmod +x "$TMP/ghstub/gh"
  _rpt_line="$( O="$RPT" REPO="$RPT/repo" PATH="$TMP/ghstub:$PATH" bash "$REPORT" 2 2>/dev/null | grep 'stale evidence' )"
  eqv "report.sh counts STALLED PRs — open, and one per PR (not per marker file)" "  stale evidence (needs re-review): 1" "$_rpt_line"
  # (9b) …and an UNREADABLE open-PR list must not print a confident 0. A stub that FAILS the list
  # read stands in for a rate-limited or offline box.
  cat > "$TMP/ghstub/gh" <<'GHFAIL'
#!/bin/bash
exit 1
GHFAIL
  chmod +x "$TMP/ghstub/gh"
  _rpt_fail="$( O="$RPT" REPO="$RPT/repo" PATH="$TMP/ghstub:$PATH" bash "$REPORT" 2 2>/dev/null | grep 'stale evidence' )"
  case "$_rpt_fail" in
    *"could not read"*) echo "  ✅ an unreadable open-PR list prints <could not read> with the raw marker count, never a confident 0"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ an unreadable open-PR list printed [$_rpt_fail] — a blind read must not read as a clean queue"; FAIL=$((FAIL+1)) ;;
  esac
  # (9c2) …and a marker whose PR is PARKED at that head belongs to the line above, not this one
  # (review round 3, P2): one PR in two queues with two different remedies is how an operator ends up
  # re-reviewing a PR that is waiting for a human. ⛔ Evaluated over the PR's WHOLE marker set (review
  # round 4, P3): checking only the first marker the glob visits let a superseded marker plus a marker
  # at the parked head be counted in BOTH queues.
  : > "$RPT/state/needsreview-6002-aaa"; : > "$RPT/state/needsreview-6002-ddd"
  printf '%s\n' ddd > "$RPT/state/parked-6002"
  cat > "$TMP/ghstub/gh" <<'GHOPEN2'
#!/bin/bash
case "$*" in *"--state open"*) printf '6001:head1\n6002:ddd\n' ;; esac
exit 0
GHOPEN2
  chmod +x "$TMP/ghstub/gh"
  _rpt_parked="$( O="$RPT" REPO="$RPT/repo" PATH="$TMP/ghstub:$PATH" bash "$REPORT" 2 2>/dev/null | grep 'stale evidence' )"
  eqv "…and a PR parked at ANY of its marked heads is counted as parked, not as stalled on evidence" "  stale evidence (needs re-review): 1" "$_rpt_parked"
  # (9c2b) ⛔ THE PARKED COUNT IS PINNED TOO (review round 7, P3 — the suite was blind to a
  # regression of exactly the attribution round 9 fixed: case b must read 1, not 0).
  eqv "a park at the LIVE head counts as parked" "1" "$(printf '%s\n' "$( O="$RPT" REPO="$RPT/repo" PATH="$TMP/ghstub:$PATH" bash "$REPORT" 2 2>/dev/null)" | sed -n 's/^  parked (needs a human): \([0-9][0-9]*\).*/\1/p' | head -1)"
  # (9c3) ⛔ AND THE PARKED LINE IS PRINTED EXACTLY ONCE (review round 7, P2): the superseded-park fix
  # left the raw echo above the adjusted one, so two contradictory numbers for one quantity appeared
  # in the same block — and NOTHING pinned that line, which is why the suite was green over it.
  # A park at a head no marker names is superseded (re-armed): counted under the parked line with its
  # own number, NOT as a stall.
  printf '%s\n' oldhead > "$RPT/state/parked-6002"
  # 6002 carries a marker at a NEW head while its park names an OLD one, so the PR is being worked;
  # 6001's markers are removed so the stale count isolates this case. The stub must report 6002's LIVE
  # head as `newhead` — the classification compares the park against the listed head (review round 7).
  rm -f "$RPT/state/needsreview-6001-aaa" "$RPT/state/needsreview-6001-bbb"
  : > "$RPT/state/needsreview-6002-newhead"
  cat > "$TMP/ghstub/gh" <<'GHOPEN3'
#!/bin/bash
case "$*" in *"--state open"*) printf '6001:head1\n6002:newhead\n' ;; esac
exit 0
GHOPEN3
  chmod +x "$TMP/ghstub/gh"
  _rpt_superseded="$( O="$RPT" REPO="$RPT/repo" PATH="$TMP/ghstub:$PATH" bash "$REPORT" 2 2>/dev/null )"
  eqv "the parked line is printed EXACTLY once" "1" "$(printf '%s\n' "$_rpt_superseded" | grep -c 'parked (needs a human)')"
  case "$_rpt_superseded" in
    *"parked (needs a human): 0 (1 at a superseded head"*)
      echo "  ✅ a park at a head no marker names is SUPERSEDED, not 'needs a human'"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ the superseded park was not attributed correctly: [$(printf '%s\n' "$_rpt_superseded" | grep 'parked (needs' | tr '\n' '|')] stale=[$(printf '%s\n' "$_rpt_superseded" | grep 'stale evidence')]"; FAIL=$((FAIL+1)) ;;
  esac
  # ⛔ AND IT IS NOT COUNTED AS STALE EITHER (review round 10 final pass): the message claimed "the
  # stale count stays 0" while only the parked prefix was matched, so a regression that counted a
  # parked-at-one-head, marked-at-another PR in BOTH queues stayed green. Both lines are asserted now.
  eqv "…and a SUPERSEDED park is not counted as stale evidence" "  stale evidence (needs re-review): 0" "$(printf '%s\n' "$_rpt_superseded" | grep 'stale evidence')"
  rm -f "$RPT/state/parked-6002" "$RPT/state/needsreview-6002-newhead"
  rm -f "$RPT/state/parked-6002" "$RPT/state/needsreview-6002-aaa" "$RPT/state/needsreview-6002-ddd"
  # (9c) …and a REPO that is not a CHECKOUT is its OWN state, not 0 (review round 2, P1; re-pinned
  # when `REPO` moved behind `repo-slug.sh`'s `resolve_repo`). The old form read report.sh's own
  # `[ ! -d "$REPO" ]` arm, which is now UNREACHABLE: `resolve_repo` proves the operator's value is a
  # checkout before any queue read and refuses by name otherwise, so a bogus REPO is a CONFIGURATION
  # error rather than a degraded environment. The property this arm exists for is unchanged, and it is
  # now asserted where it happens: a read that cannot start prints NEITHER `open PRs: 0` NOR
  # `stale evidence …: 0`, and the refusal names REPO so the operator is not left to invent a third
  # way to set it.
  _rpt_norepo_out="$( O="$RPT" REPO="$RPT/does-not-exist" bash "$REPORT" 2>"$TMP/rpt-norepo.err" )"; _rpt_norepo_rc=$?
  # ⛔ A HERE-STRING, NOT A PIPE INTO A QUIET grep (#841/#864 — and this suite's own file is scanned
  # by scripts/check-no-sigpipe-grep.sh, a HARD gate: the piped form here was refused as an undeclared
  # SIGPIPE idiom, which reds the `sigpipe-grep` job for a defect in a test). Under `set -o pipefail`
  # the piped form fails the pipeline when printf takes SIGPIPE, and the `!` in front of it then flips
  # that failure to TRUE — the arm would pass for the wrong reason. The here-string cannot.
  if [ "$_rpt_norepo_rc" -eq 2 ] \
     && ! grep -qE 'open PRs: 0|stale evidence \(needs re-review\): 0' <<<"$_rpt_norepo_out" \
     && grep -q 'REPO=.* is not a git checkout' "$TMP/rpt-norepo.err"; then
    echo "  ✅ with no repo checkout report.sh REFUSES by name (rc 2) — it never prints a confident 0"; PASS=$((PASS+1))
  else
    echo "  ❌ an unreadable environment produced rc=$_rpt_norepo_rc [$_rpt_norepo_out] [$(head -1 "$TMP/rpt-norepo.err")] — expected the named refusal and no confident 0"; FAIL=$((FAIL+1))
  fi
  # (9c4) ⛔ AND ON THE DEGRADED PATHS THE PARKED COUNT NAMES ITS OWN PROVENANCE (landing-review note,
  # P3). Attribution needs the OPEN LISTING — it is the only source of a PR's live head — so where the
  # listing cannot be read the number that gets printed is the raw `parked-*` FILE count and a
  # superseded park is indistinguishable from a current one. Printing it UNLABELLED presents an
  # inflated human queue as a measured one; the stale line on the same path already names its
  # degradation, so the parked line must too. Driven, not grepped: two parks exist, NEITHER of which
  # can be attributed on these paths (that is the whole reason the count is raw).
  # ⛔ TWO DEGRADED PATHS, AND BOTH ARE DRIVEN (review of this delta, P2 — a first cut of this block
  # said "one degraded path now, not two", which was FALSE). `resolve_repo` retired the missing-
  # CHECKOUT half of report.sh's `norepo` test ([ ! -d "$REPO" ] can no longer be true — that state is
  # the refusal asserted in (9c) above), but the state itself is still reachable through the OTHER
  # half, `! command -v gh`, and it prints the raw count with its own note (report.sh:285). No arm run
  # by this suite drove that branch any more: every other `bash "$REPORT"` call here either puts a
  # `gh` stub on PATH or fails at `REPO`, so the note had become unpinned.
  printf '%s\n' livehead > "$RPT/state/parked-6001"
  printf '%s\n' oldhead > "$RPT/state/parked-6999"
  # ⛔ "NO gh" MUST BE CONSTRUCTED, NOT HOPED FOR. On every host this suite runs on (a CI runner, a
  # cell, a laptop with the CLI installed) `command -v gh` succeeds, so simply not adding a stub still
  # exercises the READABLE path while the arm passes. Filtering PATH directories cannot express it
  # either: `gh` sits in `/usr/bin` beside `git`, and `resolve_repo` needs `git`. So the fixture is
  # ONE bin dir of symlinks to every entry on PATH except `gh` — the shell, git and the coreutils all
  # resolve, `command -v gh` fails. The three facts the run depends on are then ASSERTED (git and bash
  # present, gh absent), so a host where this construction silently produced nothing is a fixture
  # failure rather than a green arm over the wrong branch.
  NOGH_BIN="$TMP/nogh-bin"; rm -rf "$NOGH_BIN"; mkdir -p "$NOGH_BIN"
  _nogh_ifs="$IFS"; IFS=:
  for _nogh_d in $PATH; do
    [ -n "$_nogh_d" ] && [ -d "$_nogh_d" ] || continue
    for _nogh_f in "$_nogh_d"/*; do
      _nogh_n="${_nogh_f##*/}"
      [ "$_nogh_n" = gh ] && continue
      [ -e "$NOGH_BIN/$_nogh_n" ] && continue
      ln -s "$_nogh_f" "$NOGH_BIN/$_nogh_n" 2>/dev/null || true
    done
  done
  IFS="$_nogh_ifs"
  if [ -x "$NOGH_BIN/git" ] && [ -x "$NOGH_BIN/bash" ] && [ ! -x "$NOGH_BIN/gh" ]; then
    _rpt_nogh_out="$( O="$RPT" REPO="$RPT/repo" PATH="$NOGH_BIN" bash "$REPORT" 2 2>/dev/null )"
    # ⛔ THE ARM MUST IDENTIFY THE BRANCH, NOT JUST THE SENTENCE (review cycle 3, P2 — measured).
    # Both degraded paths print a raw-count note, so `*" 2  (raw marker count"*` matched either: the
    # reviewer deleted report.sh's whole `norepo)` case and this arm stayed GREEN on the `*)`
    # (unreadable-listing) branch, whose note ends "from an unreadable listing" instead. The `norepo`
    # branch is the one that also degrades the STALE line to `<needs a repo checkout and gh>`, so both
    # fragments are required here — the parked note's own wording AND that stale line.
    case "$_rpt_nogh_out" in
      *"parked (needs a human): 2  (raw marker count"*"without a repo checkout and gh"*"stale evidence (needs re-review): <needs a repo checkout and gh>"*)
        echo "  ✅ with no gh on PATH the parked line KEEPS the count (2) and says it is RAW — on the norepo branch, which the stale line names"; PASS=$((PASS+1)) ;;
      *)
        echo "  ❌ the no-gh run did not read as the norepo branch: [$(printf '%s\n' "$_rpt_nogh_out" | grep -E 'parked \(needs a human\)|stale evidence' | tr '\n' ' ')] — expected the RAW count plus the norepo stale line"; FAIL=$((FAIL+1)) ;;
    esac
  else
    echo "  ❌ could not build a gh-less PATH (git=$([ -x "$NOGH_BIN/git" ] && echo yes || echo no) bash=$([ -x "$NOGH_BIN/bash" ] && echo yes || echo no) gh=$([ -x "$NOGH_BIN/gh" ] && echo present || echo absent)) — the no-gh arm is unproven"; FAIL=$((FAIL+1))
  fi
  cat > "$TMP/ghstub/gh" <<'GHFAIL2'
#!/bin/bash
exit 1
GHFAIL2
  chmod +x "$TMP/ghstub/gh"
  _rpt_unread_parked="$( O="$RPT" REPO="$RPT/repo" PATH="$TMP/ghstub:$PATH" bash "$REPORT" 2 2>/dev/null | grep 'parked (needs a human)' )"
  case "$_rpt_unread_parked" in
    *" 2  (raw marker count"*) echo "  ✅ with an unreadable open-PR list the parked line keeps the count (2) and says it is RAW too"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ with an unreadable open-PR list the parked line printed [$_rpt_unread_parked] — expected '2' plus a raw-provenance note"; FAIL=$((FAIL+1)) ;;
  esac
  rm -f "$RPT/state/parked-6001" "$RPT/state/parked-6999"
  wpin "orch-loop.sh classifies the red gate before dispatching" "$ORCH" '_rgs="$(review_gate_state "$PR" "${HEAD_N:-}")"'
  wpin "…and authorises a fixer ONLY on NEEDS-FIX" "$ORCH" '[ "$_rgs" = "NEEDS-FIX" ]'
  # ⛔ ONE WRITER (review round 3, P2; widened round 4, P3): the controller must never WRITE the
  # stale-evidence state — it cannot see the review store, so a marker from there asserts a property
  # it cannot measure (it published the state for brand-new unreviewed PRs and for heads whose signed
  # marker had just verified). Pinning the `touch` IDIOM left `printf … > path`, `: > path` and `>>`
  # free to reintroduce it, so this pins the target PATH: every non-comment line in orch-loop.sh that
  # names `needsreview` must be an `rm -f` (a delete, which is allowed).
  _sr_bad="$(grep -nE '(touch|>>|>|:)[[:space:]]*"?\$O/state/needsreview|(cp|install|ln)[^;|&]*needsreview' "$ORCH" | grep -v '^[0-9]*: *#' || true)"
  if [ -n "$_sr_bad" ]; then
    echo "  ❌ orch-loop.sh WRITES needsreview state — the controller cannot see whether evidence exists, so that marker asserts an unmeasured property: [$(printf '%s' "$_sr_bad" | head -1)]"; FAIL=$((FAIL+1))
  else
    echo "  ✅ orch-loop.sh never writes the stale-evidence state (no write redirect/touch/copy targets it; merge-one.sh is the single writer)"; PASS=$((PASS+1))
  fi
  # (9d) ⛔ AND ON THE GREEN ARM THE EVIDENCE SWEEP IS AUTHORITY-GUARDED (review round 5, P1 — a
  # regression this branch introduced and this assertion now pins).
  # ⛔ POLARITY, NOT PRESENCE (review round 6, P3): the first form only asked whether the WORD
  # `MERGE_AUTHORITY` appeared on the line, so `= "rail"` (the inverse — deletes exactly where GREEN
  # does not imply evidence) and the `||` typo both passed. The exact form is pinned.
  awk '/^      GREEN\)$/{f=1} f&&/^        if \[ "\$MERGE_AUTHORITY" = "rail" \]/{exit} f' "$ORCH" > "$TMP/green_arm.sh"
  if ! grep -qF '[ "$MERGE_AUTHORITY" = "gate" ] && rm -f "$O/state/needsreview-$PR-"*' "$TMP/green_arm.sh"; then
    echo "  ❌ the GREEN arm's needsreview sweep is not the exact gate-authority form (inverted, \`||\`, or missing) — on a rail repo GREEN does not imply evidence, so any other polarity deletes a TRUE state"; FAIL=$((FAIL+1))
  else
    echo "  ✅ the GREEN arm's stale-evidence sweep is exactly the gate-authority form"; PASS=$((PASS+1))
  fi
  # (9d2) …and the prune is CALLED (review round 6, P3): the function is defined and driven by (12),
  # but deleting its one call site left every assertion green — an inert enforcer.
  wpin "the orphan prune is CALLED once per cycle, against the listing the cycle already read" "$ORCH" 'prune_orphan_markers "$OPEN_ROWS" "${_nrows:-0}"'
  # (10) ⛔ A BAIL MUST NOT MANUFACTURE A FINDINGS MARKER (review round 4, P3). `refund_bailed_fixer … 1`
  # used to `touch needsfix-*` unconditionally, so a bail written by the CI-red or CONFLICTING arm —
  # neither of which consumes a findings marker — refunded on a later gate-red cycle INVENTED one, and
  # since #2132 that marker is the sole fixer authorisation. The restore is now gated on
  # `fixspend-<PR>-<head>`, which only the consuming spawn writes. Driven, both ways.
  { grep -m1 '^is_num() {' "$ORCH"; ex refund_bailed_fixer; } > "$TMP/refund_fix.sh"
  if grep -q 'refund_bailed_fixer()' "$TMP/refund_fix.sh"; then
    RF="$TMP/rfx"; mkdir -p "$RF/state"
    _rf() { ( O="$RF"; LOG="$RF/log"; . "$TMP/refund_fix.sh"; refund_bailed_fixer 4242 cafe0001 "$1" ); }
    rm -f "$RF/state/"*; : > "$RF/state/fixbail-4242-cafe0001"; echo 2 > "$RF/state/fixcount-4242"
    _rf 1
    if [ -f "$RF/state/needsfix-4242-cafe0001" ]; then
      echo "  ❌ a bail with NO recorded spend still manufactured a findings marker"; FAIL=$((FAIL+1))
    else
      echo "  ✅ a bail that consumed no findings marker does NOT manufacture one"; PASS=$((PASS+1))
    fi
    rm -f "$RF/state/"*; : > "$RF/state/fixbail-4242-cafe0001"; : > "$RF/state/fixspend-4242-cafe0001"; echo 2 > "$RF/state/fixcount-4242"
    _rf 1
    if [ -f "$RF/state/needsfix-4242-cafe0001" ] && [ ! -f "$RF/state/fixspend-4242-cafe0001" ]; then
      echo "  ✅ …and a bail that DID consume one restores it, consuming the spend record"; PASS=$((PASS+1))
    else
      echo "  ❌ a bail with a recorded spend did not restore the findings marker (or left the spend record)"; FAIL=$((FAIL+1))
    fi
  else
    echo "  ❌ could not extract refund_bailed_fixer from orch-loop.sh"; FAIL=$((FAIL+1))
  fi
  # (11) ⛔ THE SPEND RECORD MUST BE WRITTEN BEFORE THE SPAWN (review round 5, residual 1).  # `fix-one.sh` starts concurrently inside the spawn and can write `fixbail-*` in its first
  # milliseconds; `refund_bailed_fixer` then refuses a restore (no spend on record) and withholds the
  # findings marker — fail-closed, but one review paid for nothing. A comment cannot hold that order,
  # so the SOURCE order is pinned: the write is the first line of that arm, the spawn within 3 lines.
  # ⛔ THE PIN MATCHES THE SPAWN *ARM*, NOT THE LAUNCHER (merge of origin/main, #2170): main replaced
  # `tmux new-session -d -s fix-<PR>` with `wt_spawn "fix-$PR"` (the durable worker terminal), and a
  # pattern pinned to the retired launcher found NO spawn at all — the assertion then failed for the
  # wrong reason and, worse, would have stopped constraining the ORDER the moment the form changed
  # again. Both forms are accepted so the property (write strictly precedes spawn, within 3 lines) is
  # what is pinned, not the launcher's name.
  # ⛔ THE PRODUCER IS NOW `spend_book … fixcount 1` (review P2, #4126 round 3), NOT A BARE REDIRECT.
  # The write moved into the shipped `spend_book` because the SAME record must also name the counter
  # that spawn charged, and a `: > fixspend-…` beside a `spend_book … fixcount 0` would have made the
  # findings-restore proof and the budget attribution two unsynchronised facts. The PROPERTY this pin
  # stands for is unchanged — the record is written strictly BEFORE the spawn, within 3 lines — so the
  # pattern follows the shipped form instead of being retired. The `1` is load-bearing: it is the
  # argument that re-asserts `fixspend-<PR>-<HEAD>` at all, so it is part of the pattern.
  _fs_w="$(grep -n '^ *spend_book "\$PR" "\$HEAD_N" fixcount 1$' "$ORCH" | head -1 | cut -d: -f1)"
  _fs_s=""
  if [ -n "${_fs_w:-}" ]; then
    _fs_s="$(awk -v w="$_fs_w" 'NR>w && (/if tmux new-session -d -s "fix-\$PR"/ || /if wt_spawn "fix-\$PR"/){print NR; exit}' "$ORCH")"
  fi
  if [ -z "${_fs_w:-}" ] || [ -z "${_fs_s:-}" ] || [ "$(( _fs_s - _fs_w ))" -gt 3 ]; then
    echo "  ❌ the fixspend record is not written immediately BEFORE the fixer spawn (write=${_fs_w:-<none>} spawn=${_fs_s:-<none>}) — a concurrent fix-one.sh can record its bail first and the findings marker is then withheld"; FAIL=$((FAIL+1))
  else
    echo "  ✅ the spend record is written BEFORE the spawn (write line $_fs_w, spawn line $_fs_s) — a concurrent bail cannot race it"; PASS=$((PASS+1))
  fi
  # (11b) ⛔ AND THE PRODUCER'S `1` REALLY RE-ASSERTS THE FINDINGS PROOF, DRIVEN — the pin above would
  # stay green if `spend_book` ignored its 4th argument, which is exactly the restore authorisation the
  # whole `fixspend` marker exists to carry. Both directions, ON ONE KEY: `1` writes it, and a SECOND
  # booking at the SAME (PR, head) with `0` CLEARS it.
  # ⛔ THE TWO DIRECTIONS MUST SHARE THE KEY (fresh-context review, P3 — #4126). This row used to book
  # PR `71` with `1` and PR `72` with `0`, then assert `[ ! -f fixspend-72-… ]`. Nothing ever created
  # `72`'s file, so the CLEAR half could not fail: mutating `spend_book` to drop its
  # `rm -f "$O/state/fixspend-$pr-$head"` left this row GREEN while the behaviour the message claims
  # ("0 CLEARS it") was gone. And no other suite covers it — `selftest.sh` (b2)/(b3) and
  # `red-fixer.test.sh` (3c2) all READ `spendcount`, none seeds a `fixspend` and books a second time at
  # the same key. That clear is not decoration: it is the round-4 P3 fix this PR carries — a record
  # left by an EARLIER spawn at this head would make `refund_bailed_fixer … 1` restore a findings marker
  # for a bail that consumed none, a manufactured fixer authorisation (agent-infra#2132). So the
  # transition is what is driven, and its first half is recorded from inside the run so the WRITE
  # direction keeps its own attributable mutant.
  ex spend_book > "$TMP/fn_spend_book.sh"
  if grep -q '^spend_book() {' "$TMP/fn_spend_book.sh"; then
    mkdir -p "$TMP/sbO/state"
    : > "$TMP/sb.steps"
    ( O="$TMP/sbO"; . "$TMP/fn_spend_book.sh"
      spend_book 71 cafe0001 fixcount 1
      if [ -f "$O/state/fixspend-71-cafe0001" ]; then printf 'wrote\n' >> "$TMP/sb.steps"; fi
      spend_book 71 cafe0001 fixcount 0 )
    if grep -qx 'wrote' "$TMP/sb.steps" \
       && [ ! -f "$TMP/sbO/state/fixspend-71-cafe0001" ] \
       && [ "$(cat "$TMP/sbO/state/spendcount-71-cafe0001" 2>/dev/null)" = "fixcount" ]; then
      echo "  ✅ spend_book's 4th argument decides the findings proof (1 writes it, a second booking with 0 CLEARS it at the SAME key), and the record names the counter"; PASS=$((PASS+1))
    else
      echo "  ❌ spend_book did not honour its 4th argument, did not record the counter, or did not CLEAR the findings proof on a re-booking (wrote=$([ -s "$TMP/sb.steps" ] && echo yes || echo no) left=$([ -f "$TMP/sbO/state/fixspend-71-cafe0001" ] && echo yes || echo no) rec=[$(cat "$TMP/sbO/state/spendcount-71-cafe0001" 2>/dev/null)])"; FAIL=$((FAIL+1))
    fi
  else
    echo "  ❌ could not extract spend_book from orch-loop.sh"; FAIL=$((FAIL+1))
  fi
  # (12) ⛔ THE ORPHAN PRUNE, DRIVEN (review round 5, residual 1 — it was unpinned and a future edit
  # that dropped the row-count guard would turn "unreadable listing" into "delete every marker").
  ex prune_orphan_markers > "$TMP/fn_prune_orphan.sh"
  if grep -q '^prune_orphan_markers() {' "$TMP/fn_prune_orphan.sh"; then
    PO="$TMP/pruneO"; mkdir -p "$PO/state"
    : > "$PO/state/needsreview-6001-aaa"; : > "$PO/state/needsreview-6999-bbb"; : > "$PO/state/fixspend-6001-ccc"
    # The listing is written AFTER these markers, so they are all older than it (the cycle boundary).
    sleep 1; : > "$PO/state/last-open-prs"
    ( O="$PO"; . "$TMP/fn_prune_orphan.sh"; prune_orphan_markers '6001:head1:br1' 1 )
    if [ -f "$PO/state/needsreview-6001-aaa" ] && [ -f "$PO/state/fixspend-6001-ccc" ] && [ ! -e "$PO/state/needsreview-6999-bbb" ]; then
      echo "  ✅ the orphan prune keeps an OPEN PR's markers and deletes a PR that left the listing"; PASS=$((PASS+1))
    else
      echo "  ❌ the orphan prune kept=$(ls "$PO/state" | tr '\n' ' ') — expected 6001's two markers kept and 6999 deleted"; FAIL=$((FAIL+1))
    fi
    # (12b) ⛔ A FAILED LISTING DELETES NOTHING. Two independent guards spare the markers when the
    # listing is absent — the explicit `-e last-open-prs` early return AND the `-ot` test (POSIX: `-ot`
    # against a missing file is FALSE, so every marker is skipped). This assertion pins the OUTCOME,
    # not which line produced it: an early return only optimises, and the outcome is what must hold.
    rm -f "$PO/state/last-open-prs"; : > "$PO/state/needsreview-6999-bbb"
    ( O="$PO"; . "$TMP/fn_prune_orphan.sh"; prune_orphan_markers '' 0 )
    if [ -f "$PO/state/needsreview-6999-bbb" ] && [ -f "$PO/state/needsreview-6001-aaa" ]; then
      echo "  ✅ …and a FAILED listing (no last-open-prs) deletes NOTHING — an unreadable read is not 'no PRs open'"; PASS=$((PASS+1))
    else
      echo "  ❌ a failed listing deleted markers (kept=$(ls "$PO/state" | tr '\n' ' ')) — a blind read would wipe the whole queue"; FAIL=$((FAIL+1))
    fi
    # (12c) ⛔ A MARKER WRITTEN AFTER THE LISTING MUST SURVIVE (review round 6, P3): the prune runs
    # hundreds of lines after the listing is read, so a marker for a PR that appeared in between (a
    # lane's brand-new PR via chain-merge.sh → merge-one.sh) is TRUE and the rows cannot contain it.
    # ⛔ THE LISTING MUST EXIST FOR THIS TO TEST ANYTHING (review round 8, P2): the first form wrote
    # `last-open-prs.keep`, so `prune_orphan_markers` returned at its missing-file guard and the `-ot`
    # freshness guard was never reached — deleting that guard left the suite green. The listing is
    # created AFTER the fresh marker now, and its inverse is driven too (an OLD marker absent from the
    # rows IS deleted).
    : > "$PO/state/last-open-prs"
    sleep 1; : > "$PO/state/needsreview-7777-late"
    ( O="$PO"; . "$TMP/fn_prune_orphan.sh"; prune_orphan_markers '6001:head1:br1' 1 )
    if [ -f "$PO/state/needsreview-7777-late" ]; then
      echo "  ✅ a marker written AFTER the listing is read survives the prune (the listing could not have seen it)"; PASS=$((PASS+1))
    else
      echo "  ❌ the prune deleted a marker newer than the listing — a same-cycle true state was lost"; FAIL=$((FAIL+1))
    fi
    # …and the inverse: an OLD marker for a PR absent from the rows IS removed, so the `-ot` guard is
    # doing the sparing in the case above rather than shielding everything.
    : > "$PO/state/needsreview-8888-old"; sleep 1; : > "$PO/state/last-open-prs"
    ( O="$PO"; . "$TMP/fn_prune_orphan.sh"; prune_orphan_markers '6001:head1:br1' 1 )
    if [ ! -e "$PO/state/needsreview-8888-old" ]; then
      echo "  ✅ …while an OLD marker for a PR absent from the rows IS deleted (the freshness guard is the one sparing markers)"; PASS=$((PASS+1))
    else
      echo "  ❌ an old orphan marker survived — the prune is shielding everything, not just same-cycle markers"; FAIL=$((FAIL+1))
    fi
    # (12f) ⛔ `needsfix-*` IS ORPHAN-PRUNED TOO (review round 9): it was the one marker family the glob
    # omitted, so a PR that closed out of band kept its findings marker for the life of `$O`.
    rm -f "$PO/state/"*; : > "$PO/state/needsfix-6999-eee"; sleep 1; : > "$PO/state/last-open-prs"
    ( O="$PO"; . "$TMP/fn_prune_orphan.sh"; prune_orphan_markers '6001:head1:br1' 1 )
    if [ ! -e "$PO/state/needsfix-6999-eee" ]; then
      echo "  ✅ the orphan prune also deletes a departed PR's FINDINGS marker"; PASS=$((PASS+1))
    else
      echo "  ❌ a departed PR's needsfix marker survived the prune (the family leaks)"; FAIL=$((FAIL+1))
    fi
    # (12g) …and a MALFORMED row count refuses to prune (fail closed, not "empty set").
    : > "$PO/state/needsreview-6999-fff"; sleep 1; : > "$PO/state/last-open-prs"
    ( O="$PO"; . "$TMP/fn_prune_orphan.sh"; prune_orphan_markers '' 'x1' )
    if [ -e "$PO/state/needsreview-6999-fff" ]; then
      echo "  ✅ a MALFORMED row count prunes nothing (garbage is not read as 'no open PRs')"; PASS=$((PASS+1))
    else
      echo "  ❌ a malformed row count deleted markers — garbage was coerced to the destructive reading"; FAIL=$((FAIL+1))
    fi
    # (12h) ⛔ A NAME OUTSIDE THE FAMILIES IS SPARED (review round 10 final pass): `sed` without `-n`
    # echoed every non-matching basename as if it were a PR id, so such a file was DELETED as an
    # orphan — a delete-direction bug in the one function that is supposed to fail closed.
    # ⛔ AND THE FAMILIES MUST BE ONE EDIT IN TWO PLACES (review of #2664, P3): the `for mf in …` glob and
    # the `sed -En` alternation are TWO halves of one predicate. Adding only the glob yields `mp=""` →
    # `continue` → the file is never removed, and one stale file per abandoned PR accumulates silently
    # for ever — the exact leak the reviewcount pin was added for. So every family is seeded here.
    rm -f "$PO/state/"*; : > "$PO/state/needsfix-note.txt"; : > "$PO/state/reviewcount-6999"
    : > "$PO/state/reviewdisp-6999"; : > "$PO/state/reviewathead-6999"; : > "$PO/state/advisory-6999-a99"; sleep 1; : > "$PO/state/last-open-prs"
    ( O="$PO"; . "$TMP/fn_prune_orphan.sh"; prune_orphan_markers '' 0 )
    if [ -e "$PO/state/needsfix-note.txt" ] && [ ! -e "$PO/state/reviewcount-6999" ] \
       && [ ! -e "$PO/state/reviewdisp-6999" ] && [ ! -e "$PO/state/reviewathead-6999" ] \
       && [ ! -e "$PO/state/advisory-6999-a99" ]; then
      echo "  ✅ a name outside the marker families is SPARED, while a departed PR's reviewcount AND the review budgets (reviewdisp/reviewathead) AND the advisory record are pruned"; PASS=$((PASS+1))
    else
      echo "  ❌ the prune mis-handled names outside the families (note=$( [ -e "$PO/state/needsfix-note.txt" ] && echo kept || echo DELETED) reviewcount=$( [ -e "$PO/state/reviewcount-6999" ] && echo kept || echo deleted) reviewdisp=$( [ -e "$PO/state/reviewdisp-6999" ] && echo kept || echo deleted) reviewathead=$( [ -e "$PO/state/reviewathead-6999" ] && echo kept || echo deleted) advisory=$( [ -e "$PO/state/advisory-6999-a99" ] && echo KEPT-leak || echo deleted)) — the glob and the sed alternation are two halves of one predicate, so a family seeded in ONE half only leaks for ever"; FAIL=$((FAIL+1))
    fi
    # (12d) ⛔ AN EMPTY BUT SUCCESSFUL LISTING PRUNES (review round 7, P3): n=0 with `last-open-prs`
    # present means "this repo has no open PRs", where every marker is orphaned — the drained state.
    # (12e) …and a TRUNCATED listing (n at the 300-row cap) prunes NOTHING, because the rows may omit
    # open PRs.
    rm -f "$PO/state/"*; : > "$PO/state/needsreview-6999-bbb"; sleep 1; : > "$PO/state/last-open-prs"
    ( O="$PO"; . "$TMP/fn_prune_orphan.sh"; prune_orphan_markers '' 0 )
    if [ ! -e "$PO/state/needsreview-6999-bbb" ]; then
      echo "  ✅ an EMPTY but SUCCESSFUL listing prunes orphans (the drained state does not leak)"; PASS=$((PASS+1))
    else
      echo "  ❌ an empty successful listing pruned nothing — markers leak forever on a drained box"; FAIL=$((FAIL+1))
    fi
    # (12e): the marker is OLDER than the listing, so only the 300-row cap can spare it.
    : > "$PO/state/needsreview-6999-bbb"; sleep 1; : > "$PO/state/last-open-prs"
    ( O="$PO"; . "$TMP/fn_prune_orphan.sh"; prune_orphan_markers '6001:h:br' 300 )
    if [ -e "$PO/state/needsreview-6999-bbb" ]; then
      echo "  ✅ a TRUNCATED listing (row count at the 300 cap) prunes NOTHING — an omitted open PR keeps its marker"; PASS=$((PASS+1))
    else
      echo "  ❌ a truncated listing pruned a marker — an open PR outside the cap lost its state"; FAIL=$((FAIL+1))
    fi
  else
    echo "  ❌ could not extract prune_orphan_markers from orch-loop.sh"; FAIL=$((FAIL+1))
  fi
  # (13) …and the SPEND sweep still exists on the GREEN arm (review round 5, residual 2): losing it
  # silently restores the monotonic state/ growth round 5 fixed, and nothing else would notice.
  wpin "the GREEN arm still sweeps the local spend record" "$TMP/green_arm.sh" 'rm -f "$O/state/fixspend-$PR-"*'
  # ⛔ AND THE TERMINAL (MERGED|CLOSED) SWEEP CARRIES THE ADVISORY FAMILY TOO (fresh review of #4241,
  # P3 — NOTHING covered `orch-loop.sh`'s MERGED|CLOSED arm at all). A presence pin, and NAMED as one:
  # the arm sits inside the controller's per-PR cycle and no fixture here drives that cycle. It still
  # catches deletion of the half — the leak class the orphan-prune row above now drives behaviourally
  # for the prune half. The PR-wide form is unique to that arm (the REVIEW-CAP remedy names the
  # head-keyed form), so the pin cannot be satisfied by prose elsewhere.
  wpin "a MERGED/CLOSED PR's advisory record is swept with the rest of its evidence state" "$ORCH" '"$O/state/advisory-$PR-"*'

  wpin "report.sh surfaces the stale-evidence queue (indicator b)" "$REPORT" 'stale evidence (needs re-review)'
else
  echo "  ❌ the verdict/state functions did not extract to syntactically valid shell from merge-one.sh / orch-loop.sh"; FAIL=$((FAIL+1))
fi

echo "=== the WRITER's funnel arithmetic: every unroutable row has its own bucket (review P2-1) ==="
# ⛔ THE READER ABOVE GRADES A HAND-WRITTEN RECORD. That leaves the WRITER ungraded on the one
# property the reader renders: `not_reached` is DERIVED (listed − the skip buckets − judged), so an
# arm that walks a row out of the funnel WITHOUT incrementing its own counter does not merely lose a
# number — it INFLATES `not_reached`, which the dispatch line prints as `N not reached (limit)`.
# The block below is EXTRACTED from the shipped refresh-candidates.sh and DRIVEN with counters this
# test sets: a row that leaves via the collision ledger must appear as `skipped_collided=` and must
# NOT appear in `not_reached=`.
REFRESH="$HERE/refresh-candidates.sh"
awk '/^FUNNEL_LISTED="\$\{POOL_ROWS/{f=1} f&&/^# ── persist what this pass learned/{exit} f' "$REFRESH" > "$TMP/fn_funnel_write.sh"
if [ -s "$TMP/fn_funnel_write.sh" ] && bash -n "$TMP/fn_funnel_write.sh" 2>/dev/null; then
  WFO="$TMP/funnelWO"; mkdir -p "$WFO/state"
  # POOL_ROWS=. 223 rows; 40 of them walked past on the collision ledger; 4 judged (all queued).
  # A correct writer publishes skipped_collided=40 and not_reached=179. The pre-fix writer counted
  # the 40 nowhere, so it published not_reached=219 — the number the operator reads as "raise LIMIT".
  # ⛔ BOTH SKIP BUCKETS ARE SET EXPLICITLY, because the extraction starts AT `FUNNEL_LISTED=` and so
  # does not carry the initialiser block above it — under this file's `set -u` an unset bucket is an
  # unbound variable that aborts the record write. `skipped_landed` (main) and `skipped_collided` are
  # INDEPENDENT counters in the sum, so both are named here.
  # ⛔ `STOP=limit` IS PART OF THE FIXTURE, not decoration: without it the writer would see the
  # DEFAULT `stop=none` beside a non-zero residue and fire the new cause/residue falsifier, turning
  # this arithmetic assertion into a false red. The fixture describes a pass stopped on its SLOT
  # budget, which is exactly what `not_reached=179` beside `limit=24` means.
  _funnel_write() { ( O="$WFO"; POOL_ROWS=223; SKIP_CHECKED=0; SKIP_DISPATCHED=0; SKIP_LANDED=0; SKIP_COLLIDED=40 \
      judged=4; V_QUEUED=4; V_COLLISION=0; V_LANDED=0; V_UNJUDGED=0; LIMIT=24; STOP=limit;
      . "$TMP/fn_funnel_write.sh" >/dev/null 2>&1 ) ; }
  _funnel_write
  rec="$(cat "$WFO/state/refresh-funnel" 2>/dev/null || true)"
  case "$rec" in
    *skipped_collided=40*not_reached=179*reconciled=1*)
      echo "  ok the writer counts a ledger walk-past in its own bucket, and not_reached stays the LIMIT remainder"; PASS=$((PASS+1)) ;;
    *not_reached=219*)
      echo "  ❌ the writer absorbed 40 peer-held rows into not_reached (=219) — the reader renders that as 'not reached (limit)'"; FAIL=$((FAIL+1)) ;;
    *) echo "  ❌ the writer published [$rec] (want skipped_collided=40 not_reached=179 reconciled=1)"; FAIL=$((FAIL+1)) ;; esac
  # ⛔ AND THE MERGE'S OTHER HALF: `skipped_landed` is subtracted from `not_reached` too, so the record
  # must still CARRY it (as 0 here) — a resolution that took main's side alone would drop the key from
  # the writer while the reader kept reading it, which is the "two halves disagree about the
  # vocabulary" shape the reader-side pin (2b) exists for. Graded on the KEY, not its value: this
  # fixture walks nothing past the landed arm.
  case "$rec" in
    *skipped_landed=0*) echo "  ok the writer still publishes skipped_landed beside skipped_collided (both are in the sum)"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ the writer dropped skipped_landed from its record: [$rec]"; FAIL=$((FAIL+1)) ;; esac
  # …and a record carrying BOTH buckets must reconcile: 3 landed + 40 collided + 4 judged = 223 leaves
  # not_reached=176. This is the union's arithmetic, which neither side alone publishes.
  ( O="$WFO"; POOL_ROWS=223; SKIP_CHECKED=0; SKIP_DISPATCHED=0; SKIP_LANDED=3; SKIP_COLLIDED=40 \
    judged=4; V_QUEUED=4; V_COLLISION=0; V_LANDED=0; V_UNJUDGED=0; LIMIT=24;
    . "$TMP/fn_funnel_write.sh" >/dev/null 2>&1 )
  rec2="$(cat "$WFO/state/refresh-funnel" 2>/dev/null || true)"
  case "$rec2" in
    *skipped_landed=3*skipped_collided=40*not_reached=176*reconciled=1*)
      echo "  ok a record carrying BOTH skip buckets reconciles (3 landed + 40 collided + 4 judged -> 176 not reached)"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ both buckets did not reconcile: [$rec2] (want skipped_landed=3 skipped_collided=40 not_reached=176 reconciled=1)"; FAIL=$((FAIL+1)) ;; esac
  # The counter must also be ARMED, not merely summed: 40 rows walked past must leave 40 behind. A
  # writer that published the key while its walk-past arm incremented nothing reconciles by luck
  # (the omitted rows land inside the derived remainder) and this suite would call it clean.
  case "$rec" in
    *skipped_collided=0*) echo "  ❌ skipped_collided published as 0 after 40 rows were given to the walk-past arm"; FAIL=$((FAIL+1)) ;;
    *) echo "  ok the walk-past arm feeds the bucket it publishes"; PASS=$((PASS+1)) ;; esac
  # ── agent-infra#2183: THE TWO NEW FALSIFIERS, EACH ON ITS OWN KEY ────────────────────────────
  # ⛔ `stop=none` beside a non-zero residue means the walk claims it reached the END of the pool and
  # also that candidates were left unreached. That is a CAUSE disagreement; the parts still sum, so
  # `reconciled` must be left ALONE — an operator told "the parts do not sum" would go looking for an
  # arithmetic bug that is not there.
  ( O="$WFO"; POOL_ROWS=223; SKIP_CHECKED=0; SKIP_DISPATCHED=0; SKIP_LANDED=0; SKIP_COLLIDED=40;
    judged=4; V_QUEUED=4; V_COLLISION=0; V_LANDED=0; V_UNJUDGED=0; LIMIT=24; STOP=none;
    . "$TMP/fn_funnel_write.sh" >/dev/null 2>&1 )
  rec="$(cat "$WFO/state/refresh-funnel" 2>/dev/null || true)"
  case "$rec" in
    *reconciled=1*stop_conflict=1*) echo "  ok a cause/residue contradiction sets stop_conflict=1 and leaves reconciled alone"; PASS=$((PASS+1)) ;;
    *reconciled=0*) echo "  ❌ a cause/residue contradiction was published as a PARTS-SUM failure (reconciled=0): [$rec]"; FAIL=$((FAIL+1)) ;;
    *) echo "  ❌ the cause/residue contradiction was not recorded: [$rec]"; FAIL=$((FAIL+1)) ;; esac
  # …and with `stop=none` and NO residue there is no contradiction at all (the falsifier is not a
  # constant).
  ( O="$WFO"; POOL_ROWS=4; SKIP_CHECKED=0; SKIP_DISPATCHED=0; SKIP_LANDED=0; SKIP_COLLIDED=0;
    judged=4; V_QUEUED=4; V_COLLISION=0; V_LANDED=0; V_UNJUDGED=0; LIMIT=24; STOP=none;
    . "$TMP/fn_funnel_write.sh" >/dev/null 2>&1 )
  rec="$(cat "$WFO/state/refresh-funnel" 2>/dev/null || true)"
  case "$rec" in
    *reconciled=1*stop_conflict=0*) echo "  ok a walk that reached the end published no contradiction (the falsifier is not constant)"; PASS=$((PASS+1)) ;;
    *) echo "  ❌ a clean end-of-pool pass was flagged: [$rec]"; FAIL=$((FAIL+1)) ;; esac
  # ⛔ A BROKEN CHECKED BREAKDOWN IS ALSO NOT A POOL-SUM FAILURE: eight reason counters that do not
  # add up to skipped_checked is a hole in THIS accounting, and the pool's parts still sum.
  ( O="$WFO"; POOL_ROWS=223; SKIP_CHECKED=5; SKIP_DISPATCHED=0; SKIP_LANDED=0; SKIP_COLLIDED=0;
    judged=0; V_QUEUED=0; V_COLLISION=0; V_LANDED=0; V_UNJUDGED=0; LIMIT=24; STOP=limit;
    SKIP_CHECKED_QUEUED=1; SKIP_CHECKED_UNKNOWN=0;
    . "$TMP/fn_funnel_write.sh" >/dev/null 2>&1 )
  rec="$(cat "$WFO/state/refresh-funnel" 2>/dev/null || true)"
  case "$rec" in
    *reconciled=1*reason_conflict=1*) echo "  ok a checked breakdown that does not sum sets reason_conflict=1, not reconciled=0"; PASS=$((PASS+1)) ;;
    *reconciled=0*) echo "  ❌ a broken checked breakdown was published as a POOL parts-sum failure: [$rec]"; FAIL=$((FAIL+1)) ;;
    *) echo "  ❌ a broken checked breakdown went unreported: [$rec]"; FAIL=$((FAIL+1)) ;; esac
  # …and the ARM ITSELF is pinned at the source, because a writer can be correct while the arm that
  # matters still bypasses it (add a new `continue` above `judged++` and nothing here would notice).
  wpin "the collision-ledger walk-past increments SKIP_COLLIDED" "$REFRESH" 'SKIP_COLLIDED=$((SKIP_COLLIDED + 1))'
else
  echo "  ❌ could not extract the funnel-record block from refresh-candidates.sh (or it is not valid shell) — the writer's arithmetic is ungraded"; FAIL=$((FAIL+1))
fi

# ── THE GATE VECTOR: every arm that fired, with the winner UNCHANGED (#2924 indicator (a), #2927) ──
# ⛔ THE MEASURED DEFECT THIS GRADES. `GATE_WHY` is one string assigned by an `elif` chain, so the
# first arm that fires MASKS every arm behind it — and the first is `merge-priority`, which is set
# whenever any workable un-owned PR exists. Measured 2026-10-27: 349/384 cycles named merge-priority
# with 25 free lane slots, 88.5% of those gated cycles ALSO had a capacity gate that would have
# refused, and 64 were refused while `ci-queue=ok`. An operator reading the line could not tell
# "waiting for the PR sweep" (healthy) from "throttled by a gate" (the defect).
# The block is EXTRACTED from the live controller, never mirrored, so a reformat or a replaced arm
# fails here instead of silently ungrading the suite.
echo
echo "══ the gate vector: EVERY arm that fired, and the winner is exactly what the old chain chose"
GV="$(sed -n '/# \[gatevec:begin\]/,/# \[gatevec:end\]/p' "$ORCH" | sed '1d;$d')"
if [ "$(printf '%s' "$GV" | grep -c .)" -lt 10 ]; then
  echo "  ❌ could not extract the gate-vector block from $ORCH — the idle reason is ungraded"; FAIL=$((FAIL+1))
else
  gv() { # gv [VAR=value ...] -> "GATE_WHY<TAB>GATE_VEC"; sane defaults, then the caller's overrides
    ( GATE_WHY=""; UPN=0; UPN_WORK=0; SEL_TOTAL=0; OPEN_N=0
      # ⛔ THE CYCLE COMPUTES THESE BEFORE THE VECTOR BLOCK, so the rig must model them too: without
      # them `set -u` aborts the whole eval and EVERY arm below reads as a failure for one cause that
      # is not the arm's (measured: 13 assertions red on an unbound variable).
      MP_PRIORITY=""; CASCADE_ISSUE_SLOTS=""
      FORK_STARVED=0; FORK_WHY=""; CAP_FORK_BOUND_SELF=""; FORK_PROCS=100; FORK_MAX=4000
      LANES_UNKNOWN=0; LANES=0; MAX_LANES=20; L=1; MAX_LOAD=12
      CAP_STATE=ok; CAP_PLACE=""; CAP_BOUND=none
      CIQ=1; CIQ_RC=1; CIQ_VER="ok(queued=3 running=1 runners=20 ceiling=40)"
      SWTOTAL=0; SWFREE=99999; MIN_SWAP_FREE=600; MEM_UNKNOWN=0; MEMAVAIL_MB=4096; MIN_MEM_FREE_MB=512
      for _a in "$@"; do export "$_a"; done
      eval "$GV"
      printf '%s\t%s\t%s\n' "${GATE_WHY:-<open>}" "${GATE_VEC:-<EMPTY>}" "${LF_VERDICT:-<unset>}" )
  }
  _t="$(gv)"; _why="$(printf '%s' "$_t" | cut -f1)"; _vec="$(printf '%s' "$_t" | cut -f2)"
  [ "$_why" = "<open>" ] && echo "  ok (v1) a box with no gate reports NO winner" && PASS=$((PASS+1)) \
    || { echo "  ❌ (v1) a clean box reported a winner: $_why"; FAIL=$((FAIL+1)); }
  # ⛔ EVERY ARM IS ON THE LINE, in evaluation order, on the IDLE case. Eleven tokens is the arm count
  # this block has; an arm DELETED from the vector while its predicate stays reddens here.
  _missing=""
  for _arm in 'merge-priority' 'landing-floor=' 'fork=' 'fork_bound=' 'lanes=' 'load=' 'placement=' 'ci-queue=' 'slots=' 'swap=' 'mem='; do
    case "$_vec" in *"$_arm"*) ;; *) _missing="$_missing $_arm" ;; esac
  done
  [ -z "$_missing" ] && echo "  ok (v2) every gate arm has its own verdict on the idle line" && PASS=$((PASS+1)) \
    || { echo "  ❌ (v2) the vector does not name:$_missing"; FAIL=$((FAIL+1)); }
  # ⛔ THE MEASURED CO-BINDING CASE (#2924 indicator (b)). merge-priority fires AND the queue is deep
  # AND slots are free. The winner must STILL be merge-priority — the vector is additive, never a
  # change of decision — while the queue arm is now VISIBLE beside it.
  # ⛔ THE ASSERTION WAS INVERTED BY THE OWNER'S REFINEMENT (2026-11-04): `merge-priority` now
  # ORDERS and no longer DECIDES, so the winner here must be the CAPACITY arm it used to mask — and
  # the priority must still be legible on the vector. The old form asserted that merge-priority WON,
  # i.e. it pinned the barrier the refinement removes; keeping it would have made the suite demand
  # the defect back.
  _t="$(gv MP_PRIORITY='merge-priority(2 un-owned of 15 open PR(s) — PRs before issues)' UPN_WORK=2 CIQ=1 CIQ_RC=0 \
           CIQ_VER='deep(queued=44 running=5 runners=~3 ceiling=6)' LANES=3 MAX_LANES=20)"
  _why="$(printf '%s' "$_t" | cut -f1)"; _vec="$(printf '%s' "$_t" | cut -f2)"
  case "$_why" in
    merge-priority*) echo "  ❌ (v3) merge-priority DECIDED the cycle again — the barrier is back (winner: $_why)"; FAIL=$((FAIL+1)) ;;
    ci-queue*) echo "  ok (v3) the priority ORDERS and the capacity arm it masked now decides the cycle" && PASS=$((PASS+1)) ;;
    *) echo "  ❌ (v3) the winner is neither the capacity arm nor merge-priority: $_why"; FAIL=$((FAIL+1)) ;; esac
  case "$_vec" in
    *'merge-priority('*) echo "  ok (v4) …and merge-priority is in the vector" && PASS=$((PASS+1)) ;;
    *) echo "  ❌ (v4) merge-priority is missing from the vector: $_vec"; FAIL=$((FAIL+1)) ;; esac
  case "$_vec" in
    *'ci-queue=REFUSE('*) echo "  ok (v5) …and the capacity gate it MASKED is now visible too (the 2026-10-27 shape)" && PASS=$((PASS+1)) ;;
    *) echo "  ❌ (v5) the mask is back — a co-binding ci-queue refusal is invisible: $_vec"; FAIL=$((FAIL+1)) ;; esac
  case "$_vec" in
    *'slots=17 free of 20'*) echo "  ok (v6) …and the free lane slots it was throttled WITH (17 of 20)" && PASS=$((PASS+1)) ;;
    *) echo "  ❌ (v6) the free-slot count is not on the line: $_vec"; FAIL=$((FAIL+1)) ;; esac
  # ⛔ FIRST-WINS IS THE OLD CHAIN'S SEMANTICS, and it is the half a naive rewrite breaks: with the
  # load arm and the lanes arm both firing, the winner must be the EARLIER one (load), not the last.
  _why="$(gv LANES=20 MAX_LANES=20 L=13 MAX_LOAD=12 | cut -f1)"
  case "$_why" in
    load=*) echo "  ok (v7) two arms firing ⇒ the EARLIER one wins, exactly as the elif chain did" && PASS=$((PASS+1)) ;;
    *) echo "  ❌ (v7) the arm ORDER changed (winner: $_why)"; FAIL=$((FAIL+1)) ;; esac
  # ⛔ THE DRIFT GUARD, and it is STRUCTURAL rather than prose: every arm that can ASSIGN `GATE_WHY`
  # must also write its verdict to `GATE_VEC` in the SAME block, within three lines. A new arm added
  # without its token reddens here — which is the only way this stays true as arms are added, and the
  # exact defect that produced #2924 (a gate whose own report did not exist).
  printf '%s\n' "$GV" > "$TMP/gv-block.sh"
  if python3 - "$TMP/gv-block.sh" <<'ARMS'
import sys
lines = open(sys.argv[1]).read().splitlines()
bad = []
n = 0
for i, ln in enumerate(lines):
    if 'GATE_WHY="${GATE_WHY:-' in ln:
        n += 1
        window = " ".join(lines[i:i + 3])
        if "GATE_VEC=" not in window:
            bad.append(i + 1)
print("ARMS=%d BAD=%s" % (n, ",".join(map(str, bad)) or "none"))
sys.exit(1 if bad or n < 9 else 0)
ARMS
  then echo "  ok (v8) all $(grep -c 'GATE_WHY="\${GATE_WHY:-' <<<"$GV") GATE_WHY arms write a GATE_VEC verdict beside them" && PASS=$((PASS+1))
  else echo "  ❌ (v8) an arm assigns GATE_WHY without a vector verdict — it can fire invisibly"; FAIL=$((FAIL+1)); fi
  # ⛔ NO `elif AMONG THE VECTORED ARMS: a chain is how the mask comes back (#2924). The winner is
  # chosen by `GATE_WHY="${GATE_WHY:-…}"`, which is order-preserving and chain-free.
  if grep -qE '^[[:space:]]*elif ' <<<"$GV"; then
    echo "  ❌ (v9) an \`elif\` is back inside the vector block — the first arm masks the rest again"; FAIL=$((FAIL+1))
  else echo "  ok (v9) the arms are independent guards, not a masking chain"; PASS=$((PASS+1)); fi
  # ── THE LANDING FLOOR: A WIP LIMIT ON TOTAL OPEN PRs (2026-11-03) ────────────────────────────
  # ⛔ WHAT THIS GRADES AND WHY IT NEEDS ITS OWN TESTS: `merge-priority` counts UN-OWNED PRs, and a
  # lane CLAIMS the PR it opens — so producing more work drives the gate's own input toward zero.
  # Measured 2026-11-03: 68 open on agent-infra and 37 on tortoise read `merge-priority=clear` while
  # the 2h ratio was 14 opened : 3 merged. The floor reads TOTAL open, which no other arm does.
  _why="$(gv OPEN_N=68 LANDING_FLOOR=25 | cut -f1)"
  case "$_why" in
    landing-floor\(68*) echo "  ok (v10) the landing floor CLOSES the issue path on total WIP (68 >= 25)" && PASS=$((PASS+1)) ;;
    *) echo "  ❌ (v10) 68 open PRs did not arm the landing floor (winner: $_why)"; FAIL=$((FAIL+1)) ;; esac
  _why="$(gv OPEN_N=4 LANDING_FLOOR=25 | cut -f1)"
  [ "$_why" = "<open>" ] && echo "  ok (v11) below the floor the issue path stays OPEN (4 < 25)" && PASS=$((PASS+1)) \
    || { echo "  ❌ (v11) a drained queue was still gated: $_why"; FAIL=$((FAIL+1)); }
  # ⛔ THE BOUNDARY IS INCLUSIVE, and it is the off-by-one that decides a whole fleet's mode.
  _why="$(gv OPEN_N=25 LANDING_FLOOR=25 | cut -f1)"
  case "$_why" in
    landing-floor\(25*) echo "  ok (v12) the boundary is inclusive (25 >= 25 arms the floor)" && PASS=$((PASS+1)) ;;
    *) echo "  ❌ (v12) the floor boundary is off by one (25 vs 25 gave: $_why)"; FAIL=$((FAIL+1)) ;; esac
  # ⛔ POLARITY, BOTH ARMS FAIL CLOSED: an unreadable count must DRAIN, never open the gate. The
  # leading-zero case is the specific trap this file has been bitten by (`[ 08 -ge 25 ]` reads 8).
  _why="$(gv OPEN_N='' LANDING_FLOOR=25 | cut -f1)"
  case "$_why" in
    landing-floor\(open*) echo "  ok (v13) an UNREADABLE open count drains (fails closed)" && PASS=$((PASS+1)) ;;
    *) echo "  ❌ (v13) an unreadable count OPENED the issue path: $_why"; FAIL=$((FAIL+1)) ;; esac
  _why="$(gv OPEN_N=08 LANDING_FLOOR=25 | cut -f1)"
  case "$_why" in
    landing-floor\(open*) echo "  ok (v14) a leading-zero count is UNREADABLE, not 8 (the base-0 trap)" && PASS=$((PASS+1)) ;;
    *) echo "  ❌ (v14) a leading-zero count was read as a valid number: $_why"; FAIL=$((FAIL+1)) ;; esac
  # ⛔ AN OUT-OF-RANGE COUNT IS THE ARM'S ONE REMAINING FAIL-OPEN INPUT: `[` ERRORS at or above 2^63
  # and an ERRORED test is FALSE, which OPENS the gate. `is_limit` bounds it in the loop, but it is
  # NOT in scope inside this extracted block — so the bound must live in the block, and it is graded
  # here rather than trusted.
  _why="$(gv OPEN_N=99999999999999999999 LANDING_FLOOR=25 | cut -f1)"
  case "$_why" in
    landing-floor\(open*) echo "  ok (v16) an out-of-range count drains instead of erroring the test open" && PASS=$((PASS+1)) ;;
    *) echo "  ❌ (v16) a 2^63+ count OPENED the gate (errored test read as FALSE): $_why"; FAIL=$((FAIL+1)) ;; esac
  # ⛔ THE EMERGENCY DOOR MUST COVER **EVERY** BRANCH (review round 3, P2). It used to live in the
  # deepest `else`, so the fail-closed branches never consulted it — the arm's stated contract was
  # false on 3 of 5 branches. These two cases drive the door from the UNREADABLE and out-of-range
  # branches specifically, which is where a broken listing actually lands.
  _t="$( ( GATE_WHY=""; UPN=0; UPN_WORK=0; SEL_TOTAL=0; OPEN_N=''; FORK_STARVED=0; FORK_WHY=""
         MP_PRIORITY=""; CASCADE_ISSUE_SLOTS=""
         CAP_FORK_BOUND_SELF=""; FORK_PROCS=100; FORK_MAX=4000; LANES_UNKNOWN=0; LANES=0; MAX_LANES=20
         L=1; MAX_LOAD=12; CAP_STATE=ok; CAP_PLACE=""; CAP_BOUND=none; CIQ=0; CIQ_RC=1; CIQ_VER=""
         SWTOTAL=0; SWFREE=99999; MIN_SWAP_FREE=600; MEM_UNKNOWN=0; MEMAVAIL_MB=4096; MIN_MEM_FREE_MB=512
         LANDING_FLOOR=25; O=/nonexistent; BATCH=1
         floor_emergency() { printf 'red-tree(#1234)'; }
         eval "$GV" >/dev/null 2>&1
         printf '%s\t%s\n' "${GATE_WHY:-<open>}" "${GATE_VEC:-}" ) )"
  _why="$(printf '%s' "$_t" | cut -f1)"; _vec="$(printf '%s' "$_t" | cut -f2)"
  [ "$_why" = "<open>" ] && echo "  ok (v19) the emergency door covers the UNREADABLE branch too" && PASS=$((PASS+1)) \
    || { echo "  ❌ (v19) an emergency did not stand the floor down on an UNREADABLE count: $_why"; FAIL=$((FAIL+1)); }
  _t="$( ( GATE_WHY=""; UPN=0; UPN_WORK=0; SEL_TOTAL=0; OPEN_N=99999999999999999999; FORK_STARVED=0
         MP_PRIORITY=""; CASCADE_ISSUE_SLOTS=""
         FORK_WHY=""; CAP_FORK_BOUND_SELF=""; FORK_PROCS=100; FORK_MAX=4000; LANES_UNKNOWN=0
         LANES=0; MAX_LANES=20; L=1; MAX_LOAD=12; CAP_STATE=ok; CAP_PLACE=""; CAP_BOUND=none
         CIQ=0; CIQ_RC=1; CIQ_VER=""; SWTOTAL=0; SWFREE=99999; MIN_SWAP_FREE=600; MEM_UNKNOWN=0
         MEMAVAIL_MB=4096; MIN_MEM_FREE_MB=512; LANDING_FLOOR=25; O=/nonexistent; BATCH=1
         floor_emergency() { printf 'red-tree(#1234)'; }
         eval "$GV" >/dev/null 2>&1
         printf '%s\t%s\n' "${GATE_WHY:-<open>}" "${GATE_VEC:-}" ) )"
  _why="$(printf '%s' "$_t" | cut -f1)"
  [ "$_why" = "<open>" ] && echo "  ok (v20) …and the out-of-range branch too" && PASS=$((PASS+1)) \
    || { echo "  ❌ (v20) an emergency did not stand the floor down on an out-of-range count: $_why"; FAIL=$((FAIL+1)); }
  # ⛔ THE RED-TREE / P0 DOOR IS A CALL, NOT A COMMENT: with `floor_emergency` in scope and returning a
  # reason, the floor must STAND DOWN. Driven by supplying the function the block calls.
  _why="$( gv OPEN_N=68 LANDING_FLOOR=25 )"  # baseline: no floor_emergency in scope => the floor arms
  case "$_why" in
    landing-floor*) : ;;  # baseline only — the assertion is the stand-down below
    *) echo "  ❌ (v17) baseline: the floor did not arm without an emergency (winner: $_why)"; FAIL=$((FAIL+1)) ;; esac
  _t="$( GVX=1; ( GATE_WHY=""; UPN=0; UPN_WORK=0; SEL_TOTAL=0; OPEN_N=68; FORK_STARVED=0; FORK_WHY=""
         MP_PRIORITY=""; CASCADE_ISSUE_SLOTS=""
         CAP_FORK_BOUND_SELF=""; FORK_PROCS=100; FORK_MAX=4000; LANES_UNKNOWN=0; LANES=0; MAX_LANES=20
         L=1; MAX_LOAD=12; CAP_STATE=ok; CAP_PLACE=""; CAP_BOUND=none; CIQ=0; CIQ_RC=1; CIQ_VER=""
         SWTOTAL=0; SWFREE=99999; MIN_SWAP_FREE=600; MEM_UNKNOWN=0; MEMAVAIL_MB=4096; MIN_MEM_FREE_MB=512
         LANDING_FLOOR=25; O=/nonexistent; BATCH=1
         floor_emergency() { printf 'red-tree(#1234)'; }
         eval "$GV" >/dev/null 2>&1
         printf '%s\t%s\n' "${GATE_WHY:-<open>}" "${GATE_VEC:-}" ) )"
  _why="$(printf '%s' "$_t" | cut -f1)"; _vec="$(printf '%s' "$_t" | cut -f2)"
  if [ "$_why" = "<open>" ]; then
    echo "  ok (v17) a red-tree emergency STANDS THE FLOOR DOWN (the door is real, not a claim)" && PASS=$((PASS+1))
  else
    echo "  ❌ (v17) a red-tree emergency did not stop the floor: winner=$_why"; FAIL=$((FAIL+1))
  fi
  case "$_vec" in
    *'landing-floor=exempt('*) echo "  ok (v18) …and the exemption is NAMED in the vector, not silent" && PASS=$((PASS+1)) ;;
    *) echo "  ❌ (v18) the floor stood down without naming why: $_vec"; FAIL=$((FAIL+1)) ;; esac
  # ⛔ FIRST-WINS IS PRESERVED: the floor is ADDITIVE. When merge-priority already holds the gate, the
  # floor must not steal the label — the operator must keep seeing the ORIGINAL reason.
  _why="$(gv GATE_WHY='merge-priority(3 un-owned of 68 open PR(s) — PRs before issues)' OPEN_N=68 LANDING_FLOOR=25 | cut -f1)"
  case "$_why" in
    merge-priority*) echo "  ok (v15) the floor never displaces an earlier winner (merge-priority keeps the label)" && PASS=$((PASS+1)) ;;
    *) echo "  ❌ (v15) the floor changed the WINNER instead of adding an arm (winner: $_why)"; FAIL=$((FAIL+1)) ;; esac
  # ⛔ THE VISIBILITY LINE IS THE ARTIFACT. A silent threshold is the same defect class as a silent
  # reaper, so the cycle's numbers are pinned at the SOURCE, not merely described in a comment.
  wpin "the cycle logs OPEN_PRS/FLOOR/FLOOR_VERDICT/MODE every cycle" "$ORCH" 'OPEN_PRS=${OPEN_N:-?}@${OR:-?} FLOOR=${LF_M:-${LANDING_FLOOR:-?}} FLOOR_VERDICT=${LF_VERDICT:-?} → MODE('
  # ⛔ THE EXEMPTION MUST BE NAMED ON THE DISPATCH PATH (review round 4, P2). `GATE_VEC` prints only on
  # the idle path, so an exempted cycle that then DISPATCHED showed `MODE(produce) BINDING(none)` with
  # the reason nowhere — the silent-threshold defect, one field over. v21 drives the exemption and
  # asserts it is named in the vector, which is what feeds `FLOOR_VERDICT`.
  _t="$( ( GATE_WHY=""; UPN=0; UPN_WORK=0; SEL_TOTAL=0; OPEN_N=68; FORK_STARVED=0; FORK_WHY=""
         MP_PRIORITY=""; CASCADE_ISSUE_SLOTS=""
         CAP_FORK_BOUND_SELF=""; FORK_PROCS=100; FORK_MAX=4000; LANES_UNKNOWN=0; LANES=0; MAX_LANES=20
         L=1; MAX_LOAD=12; CAP_STATE=ok; CAP_PLACE=""; CAP_BOUND=none; CIQ=0; CIQ_RC=1; CIQ_VER=""
         SWTOTAL=0; SWFREE=99999; MIN_SWAP_FREE=600; MEM_UNKNOWN=0; MEMAVAIL_MB=4096; MIN_MEM_FREE_MB=512
         LANDING_FLOOR=25; O=/nonexistent; BATCH=1
         floor_emergency() { printf 'red-tree(#1234)'; }
         eval "$GV" >/dev/null 2>&1
         printf '%s\t%s\n' "${GATE_WHY:-<open>}" "${LF_VERDICT:-<unset>}" ) )"
  _v="$(printf '%s' "$_t" | cut -f2)"
  case "$_v" in
    exempt*) echo "  ok (v21) an exempted cycle NAMES the exemption (so the log can print it)" && PASS=$((PASS+1)) ;;
    *) echo "  ❌ (v21) the exemption is unnamed, so an exempted dispatch reads BINDING(none): [$_v]"; FAIL=$((FAIL+1)) ;; esac
  # ⛔ ALL FIVE VERDICT PATHS MUST CARRY `LF_VERDICT`, NOT JUST THE EXEMPT ONE (review round 5, P2).
  # The line prints `FLOOR_VERDICT=${LF_VERDICT:-?}`, so a path that forgets to set it prints `?` on
  # EVERY ordinary cycle — and v21 alone did not notice (measured: dropping LF_VERDICT from REFUSE,
  # ok and both fail-closed branches left the whole suite green). One assertion per path, driven
  # through the same extracted block.
  for _c in '68|REFUSE(' '4|ok(' "''|UNKNOWN" '99999999999999999999|UNKNOWN(out-of-range)'; do
    _lf="${_c%%|*}"; _want="${_c#*|}"
    case "$_want" in REFUSE\(|ok\() _want="$_want" ;;
      UNKNOWN\(out-of-range) _want='UNKNOWN(out-of-range)' ;;
      UNKNOWN) _want='UNKNOWN' ;;
    esac
    _got="$(gv OPEN_N="$_lf" LANDING_FLOOR=25 | cut -f3)"
    case "$_got" in
      "$_want"*) echo "  ok (v22) OPEN_N='${_lf}' sets LF_VERDICT=$_want (the printed field is never '?')" && PASS=$((PASS+1)) ;;
      *) echo "  ❌ (v22) OPEN_N='${_lf}' left LF_VERDICT=[$_got], expected [${_want}...] — the cycle line would print FLOOR_VERDICT=?"; FAIL=$((FAIL+1)) ;; esac
  done
  # ── the two mutants ────────────────────────────────────────────────────────────────────────────
  mut_gv() { # <name> <old> <new> -> path to the mutant block
    printf '%s\n' "$GV" > "$TMP/gv-$1.in"
    python3 - "$TMP/gv-$1.in" "$TMP/gv-$1.sh" "$2" "$3" <<'MUT'
import sys
src = open(sys.argv[1]).read(); old, new = sys.argv[3], sys.argv[4]
assert old in src, "mutation target not found: " + old
open(sys.argv[2], "w").write(src.replace(old, new))
MUT
    printf '%s' "$TMP/gv-$1.sh"
  }
  # (m1) RESTORE THE OLD BEHAVIOUR: the vector is not built at all (as a chain that only names its
  # winner). (v5) is the arm that must redden.
  _m="$(mut_gv novec 'GATE_VEC="$GATE_VEC ' 'GATE_VEC_UNUSED="${GATE_VEC:-}' 2>/dev/null)"
  if [ -n "$_m" ] && [ -f "$_m" ]; then
    GV="$(cat "$_m")"
    _vec="$(gv GATE_WHY='merge-priority(2 un-owned PR(s))' UPN_WORK=2 CIQ=1 CIQ_RC=0 \
               CIQ_VER='deep(queued=44 running=5 runners=~3 ceiling=6)' LANES=3 MAX_LANES=20 | cut -f2)"
    case "$_vec" in
      *'ci-queue=REFUSE('*) echo "  ❌ (m1) the no-vector mutant STILL reports the masked arm — (v5) is not load-bearing"; FAIL=$((FAIL+1)) ;;
      *) echo "  ok (m1) FAILS when the vector is removed: a co-binding capacity refusal goes invisible again"; PASS=$((PASS+1)) ;;
    esac
  else echo "  ❌ (m1) could not build the no-vector mutant"; FAIL=$((FAIL+1)); fi
  # (m2) RESTORE THE CHAIN: EVERY arm assigns unconditionally — which is exactly what a chain does —
  # so the LAST arm that fires wins instead of the first. (v7) is the arm that must redden.
  printf '%s\n' "$GV" > "$TMP/gv-lastwins.sh"
  if python3 - "$TMP/gv-lastwins.sh" <<'MUT2'
import sys
p = sys.argv[1]; s = open(p).read()
n = s.count('GATE_WHY="${GATE_WHY:-')
assert n >= 9, "only %d arms to rewrite" % n
open(p, 'w').write(s.replace('GATE_WHY="${GATE_WHY:-', 'GATE_WHY="'))
MUT2
  then
    GV="$(cat "$TMP/gv-lastwins.sh")"
    _why="$(gv LANES=20 MAX_LANES=20 L=13 MAX_LOAD=12 | cut -f1)"
    case "$_why" in
      load=*) echo "  ❌ (m2) the last-wins mutant still reports the EARLIER arm — (v7) does not test the order"; FAIL=$((FAIL+1)) ;;
      *) echo "  ok (m2) FAILS when an arm stops honouring first-wins (winner became '$_why')"; PASS=$((PASS+1)) ;;
    esac
  else echo "  ❌ (m2) could not build the last-wins mutant"; FAIL=$((FAIL+1)); fi
  GV="$(sed -n '/# \[gatevec:begin\]/,/# \[gatevec:end\]/p' "$ORCH" | sed '1d;$d')"
fi

# ── #2833 Track 2: prune_orphan_markers glob vs sed -En alternation parity ──────────────────────
echo
echo "=== prune_orphan_markers glob vs sed -En parity (#2833 Track 2) ==="
_pm_glob="$(sed -n '/^prune_orphan_markers()/,/^}/p' "$ORCH" \
  | grep 'for mf in' | grep -oE '[a-z]+-\*' | sed 's/-\*$//' | sort -u | tr '\n' ' ')"
_pm_sed="$(sed -n '/^prune_orphan_markers()/,/^}/p' "$ORCH" \
  | grep 'sed -En' | grep -oE '\([a-z|]+\)' | tr -d '()' | tr '|' '\n' | sort -u | tr '\n' ' ')"
if [ -n "$_pm_glob" ] && [ "$_pm_glob" = "$_pm_sed" ]; then
  echo "  ok prune_orphan_markers glob and sed -En alternation match exactly (${_pm_glob% })"
  PASS=$((PASS+1))
else
  echo "  ❌ prune_orphan_markers glob/sed mismatch: glob=[$_pm_glob] sed=[$_pm_sed]"
  FAIL=$((FAIL+1))
fi
for _pm_key in transportrefund revbail revtransportrefund; do
  case " $_pm_glob " in
    *" $_pm_key "*)
      echo "  ok $_pm_key is registered in BOTH prune_orphan_markers glob and sed -En"
      PASS=$((PASS+1)) ;;
    *)
      echo "  ❌ $_pm_key missing from prune_orphan_markers"
      FAIL=$((FAIL+1)) ;;
  esac
done

# ── #4416: cross-site sweep parity for revbail & revtransportrefund ──────────────────────────────
echo
echo "=== cross-site sweep parity for revbail & revtransportrefund (#4416) ==="
for _sw_pair in \
  "orch-loop.sh:$ORCH" \
  "merge-one.sh:$(dirname "$ORCH")/merge-one.sh" \
  "cloud-cell-doctor.sh:$(dirname "$ORCH")/cloud-cell-doctor.sh"; do
  _sw_name="${_sw_pair%%:*}"; _sw_path="${_sw_pair#*:}"
  for _sw_key in revbail revtransportrefund; do
    if grep -qE "rm -f.*${_sw_key}-" "$_sw_path"; then
      echo "  ok $_sw_name sweeps ${_sw_key}-*"
      PASS=$((PASS+1))
    else
      echo "  ❌ $_sw_name missing sweep for ${_sw_key}-*"
      FAIL=$((FAIL+1))
    fi
  done
done

echo
# Drive the shipped sweep verdict with a controlled clock and snapshot publisher.
mid_sweep_claim_refresh() (
  . "$HERE/claims.sh"
  eval "$(ex refresh_sweep_claim_snapshot; ex claim_selection_verdict)"
  O="$TMP/mid-sweep"
  LOG="$O/log"
  mkdir -p "$O/state"
  CLAIM_SNAPSHOT_MAX_AGE=900
  local fixture_now=1449 refreshes=0 result mode="$1" head=0123456789abcdef
  date() { printf '%s\n' "$fixture_now"; }
  claim_snapshot() {
    refreshes=$((refreshes + 1))
    CLAIM_SNAPSHOT_FETCH=ok
    CLAIM_SNAPSHOT_WRITE=ok
    case "$mode" in
      fetch) CLAIM_SNAPSHOT_FETCH=failed ;;
      write) CLAIM_SNAPSHOT_WRITE=failed; return 0 ;;
    esac
    printf '#claim-snapshot\t%s\t%s\t0\n' "$fixture_now" "$CLAIM_SNAPSHOT_FETCH" > "$1"
  }
  printf '#claim-snapshot\t1000\tok\t0\n' > "$O/state/claims-snapshot"
  claim_selection_verdict 1 "$head" sweep && [ "$refreshes" = 0 ] || return 1
  fixture_now=1450
  result=0
  claim_selection_verdict 2 "$head" sweep || result=$?
  [ "$refreshes" = 1 ] || return 1
  if [ "$mode" = ok ]; then
    [ "$result:$CLAIM_SEL_VERDICT" = '0:claim-absent' ] || return 1
    fixture_now=1901
    claim_selection_verdict 3 "$head" sweep && [ "$refreshes" = 2 ]
  else
    [ "$result:$CLAIM_SEL_VERDICT" = '2:claim-unreadable' ] || return 1
    fixture_now=1451
    result=0
    claim_selection_verdict 3 "$head" sweep || result=$?
    [ "$result:$CLAIM_SEL_VERDICT:$refreshes" = '2:claim-unreadable:1' ]
  fi
)
for refresh_mode in ok fetch write; do
  if mid_sweep_claim_refresh "$refresh_mode"; then
    echo "  ✅ mid-sweep claims refresh ($refresh_mode)"
    PASS=$((PASS+1))
  else
    echo "  ❌ mid-sweep claims refresh ($refresh_mode)"
    FAIL=$((FAIL+1))
  fi
done

echo "================ RESULT: $PASS passed, $FAIL failed ================"
[ "$FAIL" -eq 0 ]
