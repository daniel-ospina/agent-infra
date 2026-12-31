> **Source:** Canonical copy at `skills/code-review/references/fixer-loop.md`.

# Fixer Loop — Reference

Review reconciliation and repair dispatch for Step 6 of the main `code-review` skill.

## Precondition

Initialize once per review. Run L0 on the Step 6 findings, using `[]` for an
empty review. Only a full review with `FIXER_ENABLED == true` and actionable
blockers may dispatch repairs. Return nested scans to the same controller at
L6.1 so a fresh review cannot drop pending classes or reset the cycle count.

## Gate-clearing rule

A cycle clears the gate **only** when a fresh reviewer pass on the latest commit returns zero issues. The implementation_agent's self-report — "DONE", "no-op", "tests green" — is necessary but never sufficient: L6 must re-run `code_review_pattern_scan` on the fix commit and observe an empty issue array before `EXIT_REASON="clean"`. If the fixer pushed any commit this cycle, the regression scan MUST run before exit. "Fixer says done → exit" is NOT clean; "Fixer pushed fix → pattern_scan re-ran on fix commit → pattern_scan returned zero issues → exit" IS clean. (The Stage-2 double-gate after loop exit further verifies NVIDIA-routed agents' issues against an independent Claude pass.)

> **Notation note:** MCP tool calls (`mcp__ai-workflow-tools__implementation_agent`, `mcp__ai-workflow-tools__code_review_pattern_scan`) are invoked by Claude as orchestrator — results are in Claude's working context, not bash variables. Bash commands run via the Bash tool. UPPERCASE variable names span both; the distinction is enforced at implementation time.

## Step 6.5 — Serialize surviving issues

Serialize every Step 6 finding without dropping `origin`, `file` or `outcome`. If attribution
is missing, return to the reviewer for the evidence before dispatching a repair.

```bash
SURVIVING_ISSUES_JSON='[{"severity":"P1","origin":"diff","file":"skills/code-review/SKILL.md","outcome":"A pending fix can be reported clean","location":"skills/code-review/SKILL.md:42","description":"The verdict ignores pending fixes","suggestion":"Require a fresh verdict"}]'
```

## Pre-loop setup

```bash
SKIP_LOOP=false
EXIT_REASON=""
WORKTREE_CREATED=false

# A failed fetch can leave a partial list that would demote real blockers to follow-ups.
ALLOWLIST_JSON='[]'
if DIFF_FILES=$(gh pr diff "$PR_NUMBER" --name-only); then
  ALLOWLIST_JSON=$(python3 -c "
import sys, json
print(json.dumps([l.rstrip() for l in sys.stdin if l.strip()]))
" <<< "$DIFF_FILES") || ALLOWLIST_JSON='[]'
else
  EXIT_REASON="git-error"; SKIP_LOOP=true
fi
if [ "$SKIP_LOOP" != true ] && { [ -z "${ALLOWLIST_JSON//[[:space:]]/}" ] || [ "${ALLOWLIST_JSON//[[:space:]]/}" = "[]" ]; }; then
  echo "[code-review] the changed-file allowlist is EMPTY or the fetch failed -- UNAVAILABLE, not 'no files changed'. The attribution check cannot run, so no finding could be verified against this change." >&2
  EXIT_REASON="git-error"; SKIP_LOOP=true
fi

# #838 — adversarial domain: set to 1 iff the change declares a threat surface —
# a `**Threat classes**` sub-block of a `### Review Scope Contract` (what
# task-workflow-standard writes) or a legacy `### Adversarial Threat Surface`
# scoping declaration. Drives the 2-cycle bound in L1 and the `adversarial-capped`
# exit. Unset/0 -> the class's own cap.
ADVERSARIAL_BOUND=${ADVERSARIAL_BOUND:-0}

# #1537 — the ceiling is the CHANGE's own, so the loop needs the class Step 3.6
# resolved. Unset → L1 fails safe to the widest class's cap and RECORDS that it did.
RISK_CLASS="${RISK_CLASS:-}"

# #1537 -- ONE copy of the disposition helper, used by L0 (before the loop) and by L6.1 (every
# cycle). Two copies drifted within the hour when this was first written (a missing initialiser
# made every attributable finding fall through as a follow-up), so there is exactly one.
# A shell twin of `extensions/loop-enforcer/review-scale.ts::dispositionOf`; the equivalence is
# pinned by review-scale.test.ts, which EXECUTES this function and compares verdicts.
disposition_json() { # <issues-json> <allowlist-json> [pending-json] [follow-ups-json] [clear-pending] [coverage-verified] -> {"blocking":[...],"follow_ups":[...],"actionable":bool}
  python3 -c "
import sys, json, re
issues = json.loads(sys.argv[1] or '[]')
allow = json.loads(sys.argv[2] or '[]')
# Match String.trim(): Python's default strip leaves U+FEFF on a cited path.
JS_SPACE = ('\t\n\v\f\r \xa0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006'
            '\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000\ufeff')
# Path normalisation MUST match review-scale.ts::normalisePath exactly: strip any number of
# leading './' groups, then leading '/'. lstrip('./') is a CHARACTER SET, not a prefix -- it
# mangles a leading-dot path ('.github/workflows/ci.yml' -> 'github/...') and disagrees with
# the module, which the twin-equivalence pin catches.
changed = {re.sub(r'^(\./)+', '', p.strip(JS_SPACE)).lstrip('/') for p in allow if p.strip(JS_SPACE)}
# Executable/protocol documents (#4384) MUST match review-scale.ts::EXECUTABLE_DOC_PATHS verbatim.
EXEC = (r'(^|/)AGENTS\.md$', r'^(templates|skills|\.github|\.husky|enforcement|docs/ops)/',
        r'^(MEMORY|VENDOR)\.md$', r'^config/(surface-manifest|ci-surfaces)\.yml$')
def is_executable_doc(raw):
    n = re.sub(r'^(\./)+', '', str(raw or '').strip(JS_SPACE)).lstrip('/')
    return bool(n) and any(re.search(rx, n) for rx in EXEC)
def traversal(raw):
    # Refused BEFORE attribution: a climbing path would otherwise be graded by what it normalises to.
    t = str(raw or '').strip(JS_SPACE)
    if not t:
        return False
    if t.startswith('~') or re.search(r'[\x00-\x1f\x7f]', t) or '//' in t:
        return True
    return '..' in t.split('/')
blocking, follow_ups = [], []
actionable = True
for f in issues:
    if not isinstance(f, dict):
        # Fail closed: an entry the disposition cannot read is MALFORMED, and a malformed
        # finding is blocking. A dropped entry would be a fail-open deferral -- found in
        # review round 3, where the twin returned it in neither list.
        actionable = False
        blocking.append({'malformed_value': f, 'disposition': 'blocking', 'disposition_reason': 'non-object finding (malformed - treated as blocking)'})
        continue
    origin = str(f.get('origin') or '').strip(JS_SPACE).lower()
    outcome = str(f.get('outcome') or '').strip(JS_SPACE)
    verdict, reason = 'blocking', ''
    attributed = False
    # Stringifying a malformed path can turn a blocker into an out-of-scope follow-up.
    if any(f.get(k) is not None and not isinstance(f[k], str) for k in ('origin', 'severity', 'file', 'outcome')):
        reason = 'non-text decision field (malformed - treated as blocking)'
    elif not origin:
        verdict, reason = 'blocking', 'no origin declared (malformed - treated as blocking)'
    elif origin == 'process':
        verdict, reason = 'follow_up', 'about the change own process prose - resolve by DELETION'
    elif origin == 'pre-existing':
        verdict, reason = 'follow_up', 'pre-existing code the change does not touch - file an issue'
    elif origin not in ('diff', 'annotation'):
        verdict, reason = 'blocking', 'unknown origin (malformed - treated as blocking)'
    elif origin == 'annotation':
        rawfile = str(f.get('file') or '').strip(JS_SPACE)
        if traversal(rawfile):
            verdict, reason = 'blocking', 'cites a path that escapes the tree - refused before attribution (malformed - treated as blocking)'
        elif 'file' in f and (f['file'] is None or not rawfile or re.fullmatch(r'[./]+', rawfile)):
            verdict, reason = 'blocking', 'blank, null, or dot/slash-only annotation path (malformed - treated as blocking)'
        elif not rawfile:
            verdict, reason = 'follow_up', 'annotation finding cites no file - not attributable; file an issue'
        elif not is_executable_doc(rawfile):
            verdict, reason = 'follow_up', 'internal annotation - P3 by category; resolve by DELETION'
        else:
            # An executable/protocol document is contract text: ordinary fail-closed rules apply.
            norm_rawfile = re.sub(r'^(\./)+', '', rawfile).lstrip('/')
            if not changed:
                verdict, reason = 'blocking', 'the changed-file set is UNAVAILABLE - attribution cannot be checked (fail closed)'
            elif norm_rawfile not in changed:
                verdict, reason = 'follow_up', 'not attributable to this change - file an issue'
            elif not outcome:
                verdict, reason = 'blocking', 'no outcome declared (malformed - treated as blocking)'
            elif outcome.lower() == 'none':
                verdict, reason = 'follow_up', 'outcome: none - a suggestion, recorded'
            elif str(f.get('severity') or '').strip(JS_SPACE).upper() == 'P3':
                verdict, reason = 'follow_up', 'P3 - recorded, never blocking'
            else:
                attributed = True
                reason = 'about this change and names a wrong outcome: ' + outcome
    else:
        cited = str(f.get('file') or '').strip(JS_SPACE)
        norm_cited = re.sub(r'^(\./)+', '', cited).lstrip('/')
        if 'file' in f and (f['file'] is None or not cited or re.fullmatch(r'[./]+', cited)):
            verdict, reason = 'blocking', 'blank, null, or dot/slash-only diff path (malformed - treated as blocking)'
        elif not cited:
            verdict, reason = 'follow_up', 'not attributable to this change - file an issue'
        elif not changed:
            verdict, reason = 'blocking', 'the changed-file set is UNAVAILABLE - attribution cannot be checked (fail closed)'
        elif norm_cited not in changed:
            verdict, reason = 'follow_up', 'not attributable to this change - file an issue'
        elif not outcome:
            verdict, reason = 'blocking', 'no outcome declared (malformed - treated as blocking)'
        elif outcome.lower() == 'none':
            verdict, reason = 'follow_up', 'outcome: none - a suggestion, recorded'
        elif str(f.get('severity') or '').strip(JS_SPACE).upper() == 'P3':
            verdict, reason = 'follow_up', 'P3 - recorded, never blocking'
        else:
            attributed = True
            reason = 'about this change and names a wrong outcome: ' + outcome
    if verdict == 'blocking' and not attributed:
        actionable = False
    (blocking if verdict == 'blocking' else follow_ups).append({**f, 'disposition': verdict, 'disposition_reason': reason})
# A partial scan does not resolve another class by omission. Match each prior
# pending blocker one-to-one against fresh blockers from this scan only,
# preserving distinct severities, origins, classes, and duplicate occurrences.
prior = json.loads(sys.argv[3]) if len(sys.argv) > 3 else []
clear_pending = len(sys.argv) > 5 and sys.argv[5] == 'true'
coverage_verified = sys.argv[6] == 'true' if len(sys.argv) > 6 else True
if not coverage_verified:
    actionable = False
if (clear_pending and bool(changed) and sys.argv[1] and isinstance(issues, list)
        and actionable):
    prior = []
fresh = list(blocking)
used = set()
def norm_path(raw):
    return re.sub(r'^(\./)+', '', str(raw or '').strip(JS_SPACE)).lstrip('/')
def pending_matches(old, cur, exact_loc=True):
    if not isinstance(old, dict):
        return False
    if not isinstance(old.get('outcome'), str) or not old.get('outcome').strip(JS_SPACE):
        return False
    if not str(old.get('origin') or '').strip(JS_SPACE) or not str(old.get('severity') or '').strip(JS_SPACE):
        return False
    if (norm_path(old.get('file')) != norm_path(cur.get('file'))
            or (exact_loc and str(old.get('location') or '').strip(JS_SPACE) != str(cur.get('location') or '').strip(JS_SPACE))
            or old.get('outcome').strip(JS_SPACE) != str(cur.get('outcome') or '').strip(JS_SPACE)
            or str(old.get('severity')).strip(JS_SPACE).upper() != str(cur.get('severity') or '').strip(JS_SPACE).upper()
            or str(old.get('origin')).strip(JS_SPACE).lower() != str(cur.get('origin') or '').strip(JS_SPACE).lower()):
        return False
    old_class = old.get('defect_class')
    cur_class = cur.get('defect_class')
    if (old_class is not None and not isinstance(old_class, str)) or (cur_class is not None and not isinstance(cur_class, str)):
        return False
    return not old_class or old_class == cur_class
indexed_prior = list(enumerate(prior))
matched_prior = set()
for classified in (True, False):
    for exact_desc in (True, False):
        for idx, old in indexed_prior:
            if idx in matched_prior:
                continue
            is_classified = isinstance(old, dict) and bool(old.get('defect_class'))
            if is_classified != classified:
                continue
            candidates = [i for i, cur in enumerate(fresh)
                          if i not in used and pending_matches(old, cur)
                          and (not exact_desc or (bool(old.get('description')) and old.get('description') == cur.get('description')))]
            if len(candidates) == 1:
                used.add(candidates[0])
                matched_prior.add(idx)
            elif len(candidates) > 1 and (classified or (exact_desc and len({fresh[i].get('defect_class') for i in candidates}) == 1)):
                used.add(candidates[0])
                matched_prior.add(idx)
# After exact matches, accept a moved citation only if both sides identify each other uniquely.
def same_file_line_loc(row):
    loc = row.get('location')
    match = isinstance(loc, str) and re.fullmatch(r'^(.+?):(L?[1-9][0-9]*(?::[1-9][0-9]*)?(?:-L?[1-9][0-9]*(?::[1-9][0-9]*)?)?)$', loc)
    return bool(match) and norm_path(match[1]) == norm_path(row.get('file'))

def shifted_matches(old, cur):
    return (pending_matches(old, cur, exact_loc=False)
            and same_file_line_loc(old) and same_file_line_loc(cur)
            and isinstance(old.get('description'), str) and bool(old['description'].strip(JS_SPACE))
            and old['description'] == cur.get('description'))

# Exact matches can survive rewording. Count every unresolved tie before accepting a move.
shifted = {idx: [i for i, cur in enumerate(fresh)
                 if i not in used and (pending_matches(old, cur) or shifted_matches(old, cur))]
           for idx, old in indexed_prior if idx not in matched_prior}
for idx, cands in shifted.items():
    if len(cands) == 1:
        cand = cands[0]
        competing = [j for j, options in shifted.items() if cand in options]
        if len(competing) == 1 and not pending_matches(prior[idx], fresh[cand]):
            matched_prior.add(idx)
            used.add(cand)
for idx, old in indexed_prior:
    if idx not in matched_prior:
        blocking.append(old)
        actionable = False
for old in json.loads(sys.argv[4]) if len(sys.argv) > 4 else []:
    if old not in follow_ups:
        follow_ups.append(old)
print(json.dumps({'blocking': blocking, 'follow_ups': follow_ups, 'actionable': actionable and bool(blocking)}))
" "$1" "$2" "${3:-[]}" "${4:-[]}" "${5:-false}" "${6:-true}"
}

# The ceiling is THIS change's own (#1537) — `proportional-gates` §Review Cycles owns the
# numbers, and Step 3.6 already resolved RISK_CLASS before dispatch. A flat 10 is not a
# proportional bound: it is a default to max. `review-scale.ts::cycleCapForClass` is the
# executable reader; this `case` is its shell twin and MUST agree with it.
# Resolved HERE, in the pre-loop setup, and not inside L1: a pre-loop landing (L0) and an
# aborted allowlist exit before L1 ever runs, and a record that then falls back to a bare 10
# contradicts the `risk_class` it writes beside it (found in review round 3).
# Normalised the way review-scale.ts::cycleCapForClass normalises it (`trim().toLowerCase()`):
# the twin and the module MUST agree, and a verbatim match made `LOW` (cap 0) diverge from
# `LOW` (cap 10, "unresolved") -- found in review round 4.
RISK_CLASS="$(printf '%s' "${RISK_CLASS:-}" | tr '[:upper:]' '[:lower:]' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
case "${RISK_CLASS:-}" in
  low)         CLASS_BOUND=0 ;;
  low-medium)  CLASS_BOUND=3 ;;
  medium-high) CLASS_BOUND=5 ;;
  high)        CLASS_BOUND=10 ;;
  *)
    CLASS_BOUND=10
    echo "[code-review] RISK_CLASS unset or unrecognised ('${RISK_CLASS:-}') — Step 3.6 must resolve it before the loop; failing safe to the widest class's cap, and the exit record says so" >&2
    RISK_CLASS="unresolved" ;;
esac

# implementation_agent requires positive integer issue_number.
# Fall back to PR_NUMBER when no linked issue — uses issue_number for logging only.
ISSUE_NUMBER_SAFE=${ISSUE_NUMBER:-$PR_NUMBER}
```

## Initialize

Outside an active repair, `PENDING_ISSUES_JSON` is the authoritative set of
unresolved blockers (`[]` when landed) and `DISPATCH_ISSUES_JSON` is `[]`.
Only from L1 dispatch until L6.1 reconciliation do the two lists partition
the live blockers. Recover both on interruption. L0 and L6.1 publish the
reconciled set immediately, before any later step can stop the loop.
Keep the latest scan until that publication. After a repair, only a fresh
changed-file list verified at the fixed head can establish attribution.

On handoff, recover the completed fix count from inherited counters and this PR's
fixer commits. Use the highest count or cycle number, and fail closed if history
or inherited state is unreadable. Carry pending and dispatched blockers into L0. Discard inherited
proof and stop before dispatch past a checkpoint unless the prior cycle's proof
can be verified in this session.

Research in dispatches 1–3 and progress in cycles 1–2 may contain ordinary LF; from
three completed fixes (cycle 3's checkpoint onward), authorizing dispatch 4+ requires
single-line values for every proof field (including cycle 3's research and progress)
to match review-scale.ts. L6 accepts the raw review record or all four individual
fields. If both are present they must agree exactly.

```bash
UNRECONCILED_SCAN_JSON="${SURVIVING_ISSUES_JSON-[]}"
UNRECONCILED_ALLOWLIST_JSON="${ALLOWLIST_JSON-[]}"
REVIEW_FIELDS=(APPROACH_CYCLE APPROACH_CHECK APPROACH_CLASS APPROACH_EVIDENCE)
JOINT_FIELDS=(
  "${REVIEW_FIELDS[@]}"
  DIAGNOSIS_CYCLE DIAGNOSIS_CLASS DIAGNOSIS_CAUSE DIAGNOSIS_SOURCE DIAGNOSIS_ALTERNATIVE
  DIAGNOSIS_ACTION DIAGNOSIS_REASON DIAGNOSIS_TARGET DIAGNOSIS_STOPPING_INVARIANT
  APPROACH_REFUTATION APPROACH_REFUTATION_EVIDENCE
)
if [ "$SKIP_LOOP" != true ]; then EXIT_REASON=""; fi
abort_cycle() {
  unset NEXT_FILES_CHANGED
  unset SCAN_SCOPE SCAN_VERIFIED_HEAD FULL_DIFF_VERIFIED L0_CLEAR_PENDING PRIOR_BLOCKERS_JSON
  CYCLE=$LOOP_CYCLES
  EXIT_REASON="$1"
}
full_diff_verified_for() {
  [ "${SCAN_SCOPE:-}" = "full-diff" ] && [ "${SCAN_VERIFIED_HEAD:-}" = "$1" ]
}
read_fixer_history() {
  local count all
  # Protect empty final headlines from command substitution's newline trimming.
  PR_COMMIT_LINES=$(gh pr view "$PR_NUMBER" --json commits --jq '.commits[].messageHeadline' && printf .) || return 1
  PR_COMMIT_LINES="${PR_COMMIT_LINES%.}"
  PR_COMMIT_LINES="${PR_COMMIT_LINES%$'\n'}"
  # A full first page can hide later fixes. Require the same prefix on the paginated read.
  count=$(wc -l <<< "$PR_COMMIT_LINES") || return 1
  if [ "$count" -ge 100 ]; then
    all=$(gh api graphql --paginate -F owner='{owner}' -F repo='{repo}' -F number="$PR_NUMBER" \
      -f query='query($owner: String!, $repo: String!, $number: Int!, $endCursor: String) {
        repository(owner: $owner, name: $repo) {
          pullRequest(number: $number) {
            commits(first: 100, after: $endCursor) {
              nodes { commit { messageHeadline } }
              pageInfo { hasNextPage endCursor }
            }
          }
        }
      }' --jq '.data.repository.pullRequest.commits.nodes[].commit.messageHeadline' && printf .) || return 1
    all="${all%.}"
    all="${all%$'\n'}"
    python3 -c 'import sys; a, b = sys.argv[1], sys.argv[2]; raise SystemExit(0 if b == a or b.startswith(a + "\n") else 1)' "$PR_COMMIT_LINES" "$all" || return 1
    PR_COMMIT_LINES="$all"
  fi
}
if [ "$SKIP_LOOP" != true ]; then
  if ! read_fixer_history; then
    EXIT_REASON="git-error"; SKIP_LOOP=true
  elif init_out=$(python3 - "$PR_NUMBER" "$PR_COMMIT_LINES" "${PENDING_ISSUES_JSON-[]}" \
      "${DISPATCH_ISSUES_JSON-[]}" "${FOLLOW_UPS_JSON-[]}" "${CYCLE:-}" "${LOOP_CYCLES:-}" "${PRIOR_CYCLES:-}" <<'PY_INIT'
import json, re, sys

def reject_constant(value):
    raise SystemExit(1)

def valid_findings(raw):
    rows = json.loads(raw, parse_constant=reject_constant)
    if not isinstance(rows, list) or not all(isinstance(row, dict) for row in rows):
        raise SystemExit(1)
    return rows

pr, headlines, pending, dispatched, follow_ups, cycle_val, loop_cycles_val, prior_cycles_val = sys.argv[1:]
if not re.fullmatch(r"[1-9][0-9]*", pr):
    raise SystemExit(1)
pending = valid_findings(pending)
dispatched = valid_findings(dispatched)
valid_findings(follow_ups)
merged = []
for row in pending + dispatched:
    if row not in merged:
        merged.append(row)
if any(value and not re.fullmatch(r"0|[1-9][0-9]*", value) for value in (cycle_val, loop_cycles_val, prior_cycles_val)):
    raise SystemExit(1)

fixer = re.compile(rf"fix\(code-review\): automated fixer cycle ([1-9][0-9]*) (?:—|–|--|-) PR #{pr}")
cycles = set()
for line in headlines.split("\n"):
    match = fixer.fullmatch(line)
    if match:
        cycles.add(int(match[1]))
# L1 increments CYCLE speculatively. Only use it for callers without a completed counter.
shell_counters = (loop_cycles_val, prior_cycles_val) if loop_cycles_val else (cycle_val, prior_cycles_val)
completed = max(len(cycles), max(cycles, default=0), *(int(value or 0) for value in shell_counters))
# L1 increments in signed shell arithmetic. A wrap would bypass the checkpoint.
if completed >= 2**63 - 1:
    raise SystemExit(1)
print(completed, json.dumps(merged, allow_nan=False), sep="\t")
PY_INIT
  ) && next_before=$(python3 -c '
import json, sys
def reject_constant(value):
    raise SystemExit(1)
rows = json.loads(sys.argv[1], parse_constant=reject_constant)
if not isinstance(rows, list):
    raise SystemExit(1)
print(len(rows))
' "${SURVIVING_ISSUES_JSON-}"); then
    IFS=$'\t' read -r recovered recovered_pending <<< "$init_out"
    PENDING_ISSUES_JSON="$recovered_pending"
    DISPATCH_ISSUES_JSON='[]'
    RESOLVED_PRIOR_CYCLES="$recovered"
    FIXER_ISSUES_BEFORE="$next_before"
    CYCLE="$RESOLVED_PRIOR_CYCLES"
    LOOP_CYCLES="$RESOLVED_PRIOR_CYCLES"
  else
    EXIT_REASON="tool-unavailable"; SKIP_LOOP=true
  fi
fi
unset RESEARCH_CYCLE RESEARCH_SOURCE RESEARCH_DIRECTION PROGRESS_EVIDENCE CYCLE_FILE_COUNT
unset APPROACH_CHECK_RAW "${JOINT_FIELDS[@]}" BOUND
unset SCAN_SCOPE SCAN_VERIFIED_HEAD FULL_DIFF_VERIFIED L0_CLEAR_PENDING
CHECKPOINTS_JSON='[]'
unset NEXT_FILES_CHANGED
FILES_CHANGED_PER_CYCLE_JSON='[]'
ISSUES_PER_CYCLE_JSON='[]'
BLOCKING_PER_CYCLE_JSON='[]'
BLOCKING_ISSUES_JSON='[]'
FOLLOW_UPS_JSON="${FOLLOW_UPS_JSON-[]}"
LANDED=0
PREV_FINGERPRINTS_JSON='[]'
STALL_RECURRENCE=0
STALL_NEW_COUNT=0
DETECTOR_FIRED=""
STALL_THRESHOLD="${STALL_THRESHOLD:-0.8}"

JOINT_VALIDATOR='
    const [cycle, raw] = process.argv.slice(1);
    const e = process.env;
    const text = s => typeof s === "string" && s.trim().length > 0 && !/[\u0000-\u001f\u007f-\u009f\u2028\u2029]/.test(s);
    const required = [e.RESEARCH_SOURCE, e.RESEARCH_DIRECTION, e.PROGRESS_EVIDENCE,
      e.APPROACH_CLASS, e.APPROACH_EVIDENCE, e.DIAGNOSIS_CAUSE, e.DIAGNOSIS_REASON,
      e.DIAGNOSIS_SOURCE, e.DIAGNOSIS_ALTERNATIVE];
    const refutation = [e.APPROACH_REFUTATION, e.APPROACH_REFUTATION_EVIDENCE];
    const bounds = [e.DIAGNOSIS_TARGET, e.DIAGNOSIS_STOPPING_INVARIANT];
    if (e.APPROACH_CYCLE !== cycle || e.DIAGNOSIS_CYCLE !== cycle ||
        !["sound", "whack-a-mole-reframe"].includes(e.APPROACH_CHECK) ||
        e.DIAGNOSIS_CLASS !== e.APPROACH_CLASS ||
        ![...bounds, ...refutation].every(s => s === undefined || text(s))) process.exit(1);
    if (e.DIAGNOSIS_ACTION === "change-direction") required.push(...bounds);
    else if (e.DIAGNOSIS_ACTION !== "continue") process.exit(1);
    else if (e.APPROACH_CHECK !== "sound") required.push(...refutation);
    if (!required.every(text)) process.exit(1);
    const issues = JSON.parse(raw);
    if (!Array.isArray(issues)) process.exit(1);
    const dispatch = [], pending = [];
    for (const issue of issues) {
      if (issue.defect_class === e.APPROACH_CLASS) dispatch.push(issue);
      else pending.push(issue);
    }
    if (!dispatch.length) process.exit(1);
    console.log(JSON.stringify(dispatch) + "\t" + JSON.stringify(pending));
  '

parse_approach_check_record() {
  local record
  export "${REVIEW_FIELDS[@]}"
  record=$(node -e '
    const fields = new Map();
    const keys = ["APPROACH_CYCLE", "APPROACH_CHECK", "APPROACH_CLASS", "APPROACH_EVIDENCE"];
    const supplied = keys.filter(k => process.env[k] !== undefined);
    if (process.argv.length === 1) {
      if (supplied.length !== keys.length) process.exit(1);
      for (const k of keys) fields.set(k, process.env[k]);
    } else for (const line of process.argv[1].split("\n")) {
      const split = line.indexOf(": ");
      const key = line.slice(0, split), value = line.slice(split + 2);
      if (split < 0 || fields.has(key)) process.exit(1);
      fields.set(key, value);
    }
    if (supplied.some(k => fields.get(k) !== process.env[k]) ||
        [...fields.values()].some(v => !v.trim() || /[\u0000-\u001f\u007f-\u009f\u2028\u2029]/.test(v))) process.exit(1);
    const cycle = fields.get("APPROACH_CYCLE"), verdict = fields.get("APPROACH_CHECK");
    const name = fields.get("APPROACH_CLASS"), evidence = fields.get("APPROACH_EVIDENCE");
    if (fields.size !== 4 || !/^[1-9][0-9]*$/.test(cycle) || !Number.isSafeInteger(Number(cycle)) ||
        !["sound", "whack-a-mole-reframe"].includes(verdict) || !name || !evidence) process.exit(1);
    console.log([cycle, verdict, name, evidence].join("\t"));
  ' -- ${APPROACH_CHECK_RAW+"$APPROACH_CHECK_RAW"}) || return 1
  IFS=$'\t' read -r APPROACH_CYCLE APPROACH_CHECK APPROACH_CLASS APPROACH_EVIDENCE <<< "$record"
}

reconcile_review() {
  local key supplied_count=0
  for key in "${REVIEW_FIELDS[@]}"; do
    if [[ ${!key+x} ]]; then (( ++supplied_count )); fi
  done
  if [[ ${APPROACH_CHECK_RAW+x} ]] || (( supplied_count )); then
    if ! (( supplied_count == 0 || supplied_count == 4 )) || ! parse_approach_check_record; then
      unset "${JOINT_FIELDS[@]}"
      APPROACH_CHECK=invalid
    fi
  fi
  unset APPROACH_CHECK_RAW
}

verify_heads() {
  local live worktree
  [[ "$1" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || return 1
  if [ "$WORKTREE_CREATED" = true ]; then
    worktree=$(git -C "$WORKTREE_PATH" rev-parse HEAD) || return 1
    [ "$worktree" = "$1" ] || return 1
  fi
  live=$(gh pr view "$PR_NUMBER" --json headRefOid --jq '.headRefOid') || return 1
  [ "$1" = "$live" ]
}
```

## L0 — Disposition the Step 6 findings BEFORE the loop (#1537)

Initial Step 4 reviews cover the full PR diff and preserve pending blockers
from the handoff. A standalone `--re-review`
(`RE_REVIEW=true`) can report blockers from a delta. To land with zero blockers,
it must cover the full diff at `$REVIEWED_HEAD` and set `SCAN_SCOPE=full-diff`
and `SCAN_VERIFIED_HEAD="$REVIEWED_HEAD"` after `## Initialize`.
Low requires a concrete blocker even on the first repair.

```bash
FULL_DIFF_VERIFIED=false
L0_CLEAR_PENDING=false
if [ "${RE_REVIEW:-false}" != true ]; then
  FULL_DIFF_VERIFIED=true
elif full_diff_verified_for "${REVIEWED_HEAD:-}"; then
  FULL_DIFF_VERIFIED=true
  L0_CLEAR_PENDING=true
fi
if [ "$SKIP_LOOP" != "true" ]; then
  if ! verify_heads "${REVIEWED_HEAD:-}"; then
    EXIT_REASON="git-error"; SKIP_LOOP=true
  elif ! DISPOSITION=$(disposition_json "$SURVIVING_ISSUES_JSON" "$ALLOWLIST_JSON" "${PENDING_ISSUES_JSON-[]}" "${FOLLOW_UPS_JSON-[]}" "$L0_CLEAR_PENDING" "$FULL_DIFF_VERIFIED") ||
       ! NEXT_BLOCKING=$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])['blocking']))" "$DISPOSITION") ||
       ! NEXT_FOLLOW_UPS=$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])['follow_ups']))" "$DISPOSITION") ||
       ! NEXT_ACTIONABLE=$(python3 -c 'import json,sys; v=json.loads(sys.argv[1])["actionable"]; assert isinstance(v, bool); print("true" if v else "false")' "$DISPOSITION"); then
    EXIT_REASON="tool-unavailable"; SKIP_LOOP=true
  elif [ "$NEXT_BLOCKING" = "[]" ] && [ "$FULL_DIFF_VERIFIED" != true ]; then
    EXIT_REASON="tool-unavailable"; SKIP_LOOP=true
  fi
fi
if [ "$SKIP_LOOP" != true ]; then
  BLOCKING_ISSUES_JSON="$NEXT_BLOCKING"
  FOLLOW_UPS_JSON="$NEXT_FOLLOW_UPS"
  PENDING_ISSUES_JSON="$BLOCKING_ISSUES_JSON"
  DISPATCH_ISSUES_JSON='[]'
  UNRECONCILED_SCAN_JSON='[]'
  UNRECONCILED_ALLOWLIST_JSON='[]'
  ACTIONABLE="$NEXT_ACTIONABLE"
  SURVIVING_ISSUES_JSON="$BLOCKING_ISSUES_JSON"
  if [ "$BLOCKING_ISSUES_JSON" = "[]" ]; then
    LANDED=1
    if [ "$FOLLOW_UPS_JSON" = "[]" ]; then EXIT_REASON="clean"; else EXIT_REASON="proportional-capped"; fi
    SKIP_LOOP=true
  elif [ "$FIXER_ENABLED" != true ] || [ "${RE_REVIEW:-false}" = true ]; then
    SKIP_LOOP=true
  fi
fi
unset SCAN_SCOPE SCAN_VERIFIED_HEAD FULL_DIFF_VERIFIED L0_CLEAR_PENDING
```

Create a repair checkout only for actionable blockers. A follow-up-only review
can land even if the PR branch is already checked out.

```bash
if [ "$SKIP_LOOP" != true ] && [ "$ACTIONABLE" = true ]; then
  WORKTREE_PATH="${PWD}/.worktrees/code-review-fixer-${PR_NUMBER}-$$"
  if PR_BRANCH=$(gh pr view "$PR_NUMBER" --json headRefName --jq '.headRefName') &&
     [ -n "$PR_BRANCH" ] && git worktree add "$WORKTREE_PATH" "$PR_BRANCH"; then
    WORKTREE_CREATED=true
  else
    EXIT_REASON="git-error"; SKIP_LOOP=true
  fi
fi
```

## Loop (skip entirely if SKIP_LOOP=true)

### L1 — Exit conditions
```bash
CYCLE=$((CYCLE + 1))
# Initial checkpoints from proportional-gates. Declared threats require earlier proof.
# adversarial-bound: cap=2
BOUND=$CLASS_BOUND
if [ "${ADVERSARIAL_BOUND:-0}" = "1" ] && [ "$BOUND" -gt 2 ]; then BOUND=2; fi
DISPATCH_ISSUES_JSON="$SURVIVING_ISSUES_JSON"
PENDING_ISSUES_JSON='[]'
joint_review_allows_repair() {
  if (( CYCLE <= 3 )); then
    if (( CYCLE == 1 || CYCLE <= BOUND )); then return 0; fi
    node -e '
      if (process.argv.slice(1).some(v => !v.trim() || /[\u0000-\u0009\u000b-\u001f\u007f-\u009f\u2028\u2029]/.test(v))) process.exit(1);
    ' -- "${RESEARCH_SOURCE:-}" "${RESEARCH_DIRECTION:-}" "${PROGRESS_EVIDENCE:-}"
    return $?
  fi
  local partition
  export RESEARCH_SOURCE RESEARCH_DIRECTION PROGRESS_EVIDENCE "${JOINT_FIELDS[@]}"
  partition=$(node -e "$JOINT_VALIDATOR" -- "$((CYCLE - 1))" "$SURVIVING_ISSUES_JSON") || return 1
  IFS=$'\t' read -r DISPATCH_ISSUES_JSON PENDING_ISSUES_JSON <<< "$partition"
}
if [ "${ACTIONABLE:-}" != true ] || { (( CYCLE > BOUND || CYCLE > 3 )) && ! {
  { [ "$RISK_CLASS" = low ] || [ "$RISK_CLASS" = low-medium ] ||
    [ "$RISK_CLASS" = medium-high ] || [ "$RISK_CLASS" = high ]; } &&
  [[ ( "$CYCLE" = 1 ||
       ( "${RESEARCH_CYCLE:-}" = "$((CYCLE - 1))" && "${CYCLE_FILE_COUNT:-}" =~ ^[1-9][0-9]*$ ) ) ]] &&
  joint_review_allows_repair
}; }; then
  CYCLE=$LOOP_CYCLES
  DISPATCH_ISSUES_JSON='[]'
  PENDING_ISSUES_JSON="$SURVIVING_ISSUES_JSON"
  if [ "$BOUND" -eq 0 ]; then EXIT_REASON="no-loop-budget"
  elif [ "${ADVERSARIAL_BOUND:-0}" = "1" ] && [ "$BOUND" -eq 2 ]; then EXIT_REASON="adversarial-capped"
  elif [ "$BOUND" -eq 10 ]; then EXIT_REASON="cycle-cap"
  else EXIT_REASON="proportional-capped"; fi
  break
fi
unset RESEARCH_CYCLE RESEARCH_SOURCE RESEARCH_DIRECTION ACTIONABLE
PR_STATE=$(gh pr view $PR_NUMBER --json state --jq '.state' 2>/dev/null || echo "UNKNOWN")
if [ "$PR_STATE" != "OPEN" ]; then CYCLE=$LOOP_CYCLES; EXIT_REASON="pr-closed"; break; fi
```

**Before each fix**, invoke `research` on the remaining wrong outcome. Check recorded decisions first.
Set `RESEARCH_SOURCE` to the primary reference and `RESEARCH_DIRECTION` to the decision it supports.
Include that decision in the fixer brief. If research cannot supply both, stop before dispatch with `tool-unavailable`.
L1 increments before checking. Cycle 4 is the first dispatch requiring the joint proof
from three completed fixes, even if the class checkpoint is later. Only dispatch the
exact, case-sensitive class covered by both records. Keep missing or other classes in
`PENDING_ISSUES_JSON` and retain the full `SURVIVING_ISSUES_JSON` on abort. Only set
`SCAN_SCOPE=full-diff` and `SCAN_VERIFIED_HEAD="$FIX_HEAD"` when the fresh L6 scan
covers the entire `gh pr diff $PR_NUMBER` at `$FIX_HEAD` and rechecks both pending and dispatched blockers.
When all fresh blockers are actionable, a verified full-diff scan clears resolved
pending and dispatched blockers and keeps the fresh blockers actionable. With zero
blockers it lands as `clean` or, if follow-ups remain, `proportional-capped`.
Malformed or unattributed blockers make even a verified scan non-actionable.
Such scans and partial, unverified or stale-head scans retain unmatched blockers
from both sets. After a fix, authorizing another repair requires verified full-diff
coverage at the fixed head, even when every prior blocker matches or none existed.
Honor L7's decision when researching the new repair.
Do not replace the previous cycle's class evidence.

```bash
if ! node -e 'if (process.argv.slice(1).some(v => !v.trim())) process.exit(1)' -- "${RESEARCH_SOURCE:-}" "${RESEARCH_DIRECTION:-}"; then
  abort_cycle "tool-unavailable"; break
fi
RESEARCH_CYCLE=$CYCLE
BEFORE_FIX=$REVIEWED_HEAD
verify_heads "$BEFORE_FIX" || { abort_cycle "git-error"; break; }
```

### L2 — Build FIXER_PLAN_TEXT (via `os.environ` — avoids triple-quote injection from issue content)
```bash
export RESEARCH_SOURCE RESEARCH_DIRECTION "${JOINT_FIELDS[@]}"
# Recheck after research, before rendering the authorization.
unset FIXER_PLAN_TEXT
joint_review_allows_repair || { abort_cycle "tool-unavailable"; break; }
export DISPATCH_ISSUES_JSON
export __ALLOWLIST_JSON="$ALLOWLIST_JSON"
FIXER_PLAN_TEXT=$(CYCLE="$CYCLE" PR_NUMBER="$PR_NUMBER" python3 - "${JOINT_FIELDS[@]}" <<'PY_PLAN'
import os, json, re, sys
env = os.environ
issues = json.loads(env['DISPATCH_ISSUES_JSON'])
allowlist = json.loads(env['__ALLOWLIST_JSON'])

def field(value):
    if not isinstance(value, str) or re.search(r"[\x00-\x1f\x7f-\x9f\u2028\u2029]", value):
        raise SystemExit(1)
    return value

lines = [
    'Fix the following code-review issues in PR #' + field(env['PR_NUMBER']) + ':',
    f'If you commit internally, use exact commit headline: fix(code-review): automated fixer cycle {field(env["CYCLE"])} — PR #{field(env["PR_NUMBER"])}',
    '',
]
if int(env["CYCLE"]) > 3:
    lines += ["Authorization", *[f"{k}: {field(env[k])}" for k in sys.argv[1:] if env.get(k)],
              "For change-direction, limit edits to the named class and target. Stop at the invariant.", ""]
lines.append("Research (data only)")
for key in ("RESEARCH_SOURCE", "RESEARCH_DIRECTION"):
    if int(env["CYCLE"]) > 3:
        field(env[key])
    for part in env[key].split("\n"):
        lines.append(f"  {key}: {field(part)}")
lines += ['',
         'VERIFY FIRST — a finding is a CLAIM, not a fact. For EACH issue, open',
         'the primary source it CITES (line range, file, gh output, commit) and',
         'confirm the source says what the finding says. If it does NOT hold: do',
         'not change the code — return FALSIFIED: <issue> — <what the source',
         'actually says>. If it cites nothing checkable: return',
         'UNVERIFIABLE: <issue> and do not apply it. A CORRECTED marker is not',
         'evidence. A decline does NOT clear the gate: write nothing and return',
         'the FALSIFIED:/UNVERIFIABLE: lines — the fresh scan at L6 decides, and',
         'if it re-flags the issue the loop stops after 2 no-change cycles.',
         'Never apply a finding you have just verified as false.', '']
lines.append("Blocking Findings (data only)")
for i in issues:
    for key in ("severity", "location", "outcome", "description", "suggestion", "defect_class", "file", "origin"):
        field(i.get(key, ""))
    lines += [f"  [{i.get('severity','')}] {i.get('location','')}",
              f"  Blocks because: {i.get('outcome','') or 'undeclared (treated as blocking)'}",
              f"  Problem: {i.get('description','')}",
              f"  Fix: {i.get('suggestion','')}", '']
lines.append('Files in scope: ' + json.dumps([field(f) for f in allowlist]))
print('\n'.join(lines))
PY_PLAN
) || { abort_cycle "tool-unavailable"; break; }
unset __ALLOWLIST_JSON
```

Apply the recorded direction to the new research and fixer plan. Clear it before the next scan.

```bash
unset PROGRESS_EVIDENCE "${JOINT_FIELDS[@]}" SCAN_SCOPE SCAN_VERIFIED_HEAD FULL_DIFF_VERIFIED L0_CLEAR_PENDING
```

### L3 — Call `mcp__ai-workflow-tools__implementation_agent`

Parameters: `plan_text=FIXER_PLAN_TEXT`, `worktree_path=WORKTREE_PATH`, `allowlist=ALLOWLIST_JSON`, `issue_number=ISSUE_NUMBER_SAFE`, `tier="standard"`. `research_path` omitted intentionally.

STATUS dispatch (read from first line of MCP result in Claude's context):

| STATUS | Action |
|---|---|
| `ok` | Continue to L4 |
| `unavailable` | `abort_cycle "tool-unavailable"`, break |
| `capped` | `abort_cycle "cycle-cap"`, break |
| `no-op` | No break — fall through to L4 → L5 → L6. A fixer SELF-REPORT never clears the gate (line 13: "the implementation_agent's self-report — DONE, no-op, tests green — is necessary but never sufficient"). If nothing actually changed, the L6 zero-progress detector escalates after 2 consecutive cycles; `clean` can only come from the fresh scan at L6. This row used to `EXIT_REASON="clean"`, break — a self-report clearing the gate with issues outstanding |
| `paused-needs-files` | Read FILES_NEEDED section; if absent/empty, proceed with current allowlist (no retry); if non-empty, merge into allowlist and retry L3 once |

Read FILES_WRITTEN section (comma-separated). Set `FILES_WRITTEN_CSV` from Claude's context, then:

```bash
CYCLE_FILE_COUNT=$(python3 -c '
import sys
items = [p.strip() for p in sys.argv[1].split(",")]
print(sum(1 for p in items if p and p != "(none)"))
' "${FILES_WRITTEN_CSV:-}") || { abort_cycle "tool-unavailable"; break; }
```

### L4 — Detect changes and stage/commit

`implementation_agent` may commit internally. Internally committed repairs must use
the exact cycle and PR headline from L2 that L5 verifies. Have it stage new files by name.
An untracked path in the repair checkout may be the other half of a rename.
Stop for reconciliation before committing a partial repair.

```bash
# Git reports text deletions and source files even when their MIME type isn't text/*.
python3 - "$WORKTREE_PATH" <<'PY_STAGE' || { abort_cycle "git-error"; break; }
import subprocess, sys
git = ["git", "-C", sys.argv[1]]
if subprocess.check_output([*git, "ls-files", "--others", "--exclude-standard", "-z"]):
    raise SystemExit("Review untracked files before committing")
def text_paths(*flags):
    changes = subprocess.check_output([*git, "diff", "--no-renames", "--numstat", "-z", *flags])
    for entry in changes.split(b"\0"):
        if entry:
            added, removed, path = entry.split(b"\t", 2)
            if b"-" in (added, removed):
                raise SystemExit("Review binary changes before pushing")
            yield path

# A staged deletion has no index entry left to add.
paths = list(text_paths())
if paths:
    subprocess.run([*git, "--literal-pathspecs", "add", "--", *paths], check=True)
list(text_paths("--cached"))
PY_STAGE
git -C "$WORKTREE_PATH" diff --quiet || { abort_cycle "git-error"; break; }
if git -C "$WORKTREE_PATH" diff --cached --quiet; then
  :
elif [ "$?" -eq 1 ]; then
  git -C "$WORKTREE_PATH" commit -F - <<< "fix(code-review): automated fixer cycle $CYCLE — PR #$PR_NUMBER" \
    || { abort_cycle "git-error"; break; }
else
  abort_cycle "git-error"; break
fi
# No changes and internally committed fixes both fall through to L5 and the fresh scan.
```

### L5 — Push

```bash
if git -C "$WORKTREE_PATH" diff --quiet "$BEFORE_FIX" HEAD; then
  CYCLE_FILE_COUNT=0
elif [ "$?" -eq 1 ]; then
  COMMIT_HEADLINES=$(git -C "$WORKTREE_PATH" log --format=%s "${BEFORE_FIX}..HEAD") \
    || { abort_cycle "git-error"; break; }
  grep -Fx -- "fix(code-review): automated fixer cycle $CYCLE — PR #$PR_NUMBER" <<< "$COMMIT_HEADLINES" >/dev/null \
    || { abort_cycle "git-error"; break; }
else
  abort_cycle "git-error"; break
fi
FIX_HEAD=$(git -C "$WORKTREE_PATH" rev-parse HEAD) || { abort_cycle "git-error"; break; }
git -C "$WORKTREE_PATH" push origin HEAD || { abort_cycle "push-failed"; break; }
verify_heads "$FIX_HEAD" || { abort_cycle "git-error"; break; }
```

### L6 — Update count, re-review (pattern_scan only), stall detection

```bash
NEXT_FILES_CHANGED=$(python3 -c '
import json, sys
print(json.dumps(json.loads(sys.argv[1]) + [int(sys.argv[2])]))
' "$FILES_CHANGED_PER_CYCLE_JSON" "$CYCLE_FILE_COUNT") || { abort_cycle "tool-unavailable"; break; }
ZERO_PROGRESS=$(python3 -c '
import json, sys
print("true" if json.loads(sys.argv[1])[-2:] == [0, 0] else "false")
' "$NEXT_FILES_CHANGED") || { abort_cycle "tool-unavailable"; break; }
if [ "$ZERO_PROGRESS" != "true" ] && [ "$ZERO_PROGRESS" != "false" ]; then
  abort_cycle "tool-unavailable"; break
fi
if [ "$ZERO_PROGRESS" = "true" ]; then
  FILES_CHANGED_PER_CYCLE_JSON="$NEXT_FILES_CHANGED"
  DETECTOR_FIRED="zero-progress"; STALL_RECURRENCE=None; abort_cycle "zero-progress"; break
fi
```

For the third and every later completed fix, have a fresh reviewer inspect the current
diff and a compact prior defect-class summary (observations only). For remaining blockers
collect a separate record, outside `PATTERN_SCAN_RAW`, with these single-line fields:

```text
APPROACH_CYCLE: <completed fix number>
APPROACH_CHECK: sound | whack-a-mole-reframe
APPROACH_CLASS: <defect class>
APPROACH_EVIDENCE: <structural evidence from the code or a reproduction>
```

Store those four lines as `APPROACH_CHECK_RAW` without a trailing newline. Never infer a missing
verdict or resolve conflicting verdicts as sound. Include a distinct lens when available
in the evidence. Keep the findings parser and clean verdict unchanged.

For every nested re-review, regardless of file count, run a fresh full-diff review at `$FIX_HEAD`.
Skip standalone Smart Re-Review. Call `mcp__ai-workflow-tools__code_review_pattern_scan` with `gh pr diff $PR_NUMBER`. Store result as `PATTERN_SCAN_RAW`. Use a fresh result from this head only. Require
`NO ISSUES FOUND` alone or one or more Step 4 `ISSUE:` blocks with single-line fields,
including origin, file and outcome. From cycle 3 include `defect_class: <class>` on
each `ISSUE:` block. Keep the class spelling exact. Flat blocks must start with severity. An unavailable
or malformed scan leaves the previous blockers in place. Stop on a failed scan.

Set `SCAN_SCOPE=full-diff` and `SCAN_VERIFIED_HEAD="$FIX_HEAD"` only if this fresh
scan reviewed the entire `gh pr diff $PR_NUMBER` at `$FIX_HEAD` and rechecked all
pending and dispatched blockers. Leave both unset for narrowed, partial or unverified scans.
When all fresh blockers are actionable, a verified full-diff scan clears resolved
pending and dispatched blockers and keeps the fresh blockers actionable. With zero
blockers it lands as `clean` or, if follow-ups remain, `proportional-capped`.
Malformed or unattributed blockers make even a verified scan non-actionable.
Such scans and partial, unverified or stale-head scans retain unmatched blockers
from both sets. After a fix, authorizing another repair requires verified full-diff
coverage at the fixed head, even when every prior blocker matches or none existed.
Without verified coverage, stop a zero-blocker result before recording the cycle.

```bash
verify_heads "$FIX_HEAD" || { abort_cycle "git-error"; break; }
CURRENT_ISSUES_JSON=$(PATTERN_SCAN_RAW="${PATTERN_SCAN_RAW:-}" python3 - <<'PY_SCAN'
import os, json, re
JS_SPACE = ('\t\n\v\f\r \xa0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006'
            '\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000\ufeff')
text = os.environ["PATTERN_SCAN_RAW"].replace("\r\n", "\n")
if re.search(r"[\x00-\x09\x0b-\x1f\x7f-\x9f\u2028\u2029]", text):
    raise SystemExit(1)
text = text.lstrip()
if text.strip() == "NO ISSUES FOUND":
    print("[]")
    raise SystemExit
if text.startswith("ISSUE:"):
    blocks = re.split(r"(?m)^[ \t]*ISSUE:[ \t]*\r?$", text)
    if blocks.pop(0).strip() or not blocks:
        raise SystemExit(1)
elif text.startswith("severity:"):
    blocks = re.split(r"\n(?=[ \t]*severity:)", text)
else:
    raise SystemExit(1)
issues = []
for block in blocks:
    issue = {}
    for line in block.split("\n"):
        if not line.strip():
            continue
        key, sep, value = line.lstrip().partition(":")
        if not sep or not re.fullmatch(r"[a-z_]+", key) or key in issue:
            raise SystemExit(1)
        # Preserve class identity for L1. Only the separator space is syntax.
        issue[key] = value.removeprefix(" ") if key == "defect_class" else value.strip(JS_SPACE)
    if not all(issue.get(k) for k in ("severity", "origin", "file", "outcome", "location", "description")):
        raise SystemExit(1)
    if "defect_class" in issue and not issue["defect_class"].strip(JS_SPACE):
        raise SystemExit(1)
    issues.append(issue)
print(json.dumps(issues))
PY_SCAN
) || { abort_cycle "tool-unavailable"; break; }
UNRECONCILED_SCAN_JSON="$CURRENT_ISSUES_JSON"
UNRECONCILED_ALLOWLIST_JSON='[]'
```

### L6.1 — Finding disposition: what BLOCKS, what is a FOLLOW-UP (#1537)

The loop iterates on **blocking** findings only. The rule is OWNED by `skills/code-review/SKILL.md`
§"Finding disposition — what BLOCKS, what is a FOLLOW-UP"; this file does not restate it. The
executable form is `disposition_json()` in the pre-loop setup above — ONE copy, a shell twin of
`extensions/loop-enforcer/review-scale.ts::dispositionOf`, whose agreement with the module is
pinned by `review-scale.test.ts` (it EXECUTES the helper and compares verdicts, including the
fail-closed arms: an absent `origin`/`outcome` and an unreadable changed-file set all stay
BLOCKING). L6 requires the disposition fields before accepting the scan.

```bash
verify_heads "$FIX_HEAD" || { abort_cycle "git-error"; break; }
if DIFF_FILES=$(gh pr diff "$PR_NUMBER" --name-only); then
  CHANGED_FILES_JSON=$(python3 -c "
import sys, json
print(json.dumps([l.rstrip() for l in sys.stdin if l.strip()]))
" <<< "$DIFF_FILES") || { abort_cycle "git-error"; break; }
else
  abort_cycle "git-error"; break
fi
verify_heads "$FIX_HEAD" || { abort_cycle "git-error"; break; }
if [ -z "${CHANGED_FILES_JSON//[[:space:]]/}" ] || [ "${CHANGED_FILES_JSON//[[:space:]]/}" = "[]" ]; then
  abort_cycle "git-error"; break
fi
UNRECONCILED_ALLOWLIST_JSON="$CHANGED_FILES_JSON"
FULL_DIFF_VERIFIED=false
if full_diff_verified_for "$FIX_HEAD"; then
  FULL_DIFF_VERIFIED=true
fi
PRIOR_BLOCKERS_JSON=$(python3 - "${PENDING_ISSUES_JSON-[]}" "${DISPATCH_ISSUES_JSON-[]}" <<'PY_PRIOR'
import json, sys

def reject_constant(value):
    raise ValueError(value)

pending, dispatched = [json.loads(raw, parse_constant=reject_constant) for raw in sys.argv[1:]]
if not isinstance(pending, list) or not isinstance(dispatched, list):
    raise SystemExit(1)
prior = pending + dispatched
if not all(isinstance(row, dict) for row in prior):
    raise SystemExit(1)
print(json.dumps(prior, allow_nan=False))
PY_PRIOR
) || { abort_cycle "tool-unavailable"; break; }
DISPOSITION=$(disposition_json "$CURRENT_ISSUES_JSON" "$CHANGED_FILES_JSON" "$PRIOR_BLOCKERS_JSON" "${FOLLOW_UPS_JSON-[]}" "$FULL_DIFF_VERIFIED" "$FULL_DIFF_VERIFIED") || { abort_cycle "tool-unavailable"; break; }
NEXT_BLOCKING=$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])['blocking']))" "$DISPOSITION") || { abort_cycle "tool-unavailable"; break; }
NEXT_FOLLOW_UPS=$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])['follow_ups']))" "$DISPOSITION") || { abort_cycle "tool-unavailable"; break; }
NEXT_ACTIONABLE=$(python3 -c 'import json,sys; v=json.loads(sys.argv[1])["actionable"]; assert isinstance(v, bool); print("true" if v else "false")' "$DISPOSITION") || { abort_cycle "tool-unavailable"; break; }
if [ "$NEXT_BLOCKING" = "[]" ] && [ "$FULL_DIFF_VERIFIED" != true ]; then
  abort_cycle "tool-unavailable"; break
fi
BLOCKING_ISSUES_JSON="$NEXT_BLOCKING"
FOLLOW_UPS_JSON="$NEXT_FOLLOW_UPS"
PENDING_ISSUES_JSON="$BLOCKING_ISSUES_JSON"
DISPATCH_ISSUES_JSON='[]'
UNRECONCILED_SCAN_JSON='[]'
UNRECONCILED_ALLOWLIST_JSON='[]'
if [ -n "${NEXT_FILES_CHANGED:-}" ]; then FILES_CHANGED_PER_CYCLE_JSON="$NEXT_FILES_CHANGED"; fi
unset NEXT_FILES_CHANGED
LOOP_CYCLES=$CYCLE
REVIEWED_HEAD=$FIX_HEAD
SURVIVING_ISSUES_JSON="$BLOCKING_ISSUES_JSON"
unset SCAN_SCOPE SCAN_VERIFIED_HEAD PRIOR_BLOCKERS_JSON
```

**A verified full-diff scan clears the gate with zero blocking findings.** When no blocking finding
remains, the loop does **not** start another round: it records the follow-ups, and the agent files
each one as an owned issue — naming its number in the PR comment — before the exit is honoured (`land`
under SKILL.md §"Progress checkpoints"). A follow-up is *deferred*, never
*dropped*: it is carried into the PR comment and `cycle-status.yaml` either way.

Record the scan and its counts before honoring a landing or an invalid assessment.

Append this cycle's counts — TOTAL in `issues_per_cycle`, **blocking** in `blocking_per_cycle`,
because the blocking count is the one that drives the loop. **Without this, `ISSUES_PER_CYCLE_JSON` stays `[]` forever, `honest-stuck`'s `len(...) < 3` guard is permanently true, and that layer can never fire** — which is how it went unnoticed until a review found the layer was documented as live but was dead code.

```bash
export __IPC="$ISSUES_PER_CYCLE_JSON"
export __BPC="$BLOCKING_PER_CYCLE_JSON"
export __CUR="$CURRENT_ISSUES_JSON"
export __BLC="$BLOCKING_ISSUES_JSON"
RESULT=$(python3 -c "
import os, json
ipc = json.loads(os.environ['__IPC'] or '[]')
bpc = json.loads(os.environ['__BPC'] or '[]')
ipc.append(len(json.loads(os.environ['__CUR'] or '[]')))
bpc.append(len(json.loads(os.environ['__BLC'] or '[]')))
print(json.dumps({'all': ipc, 'blocking': bpc}))
") || { unset __IPC __BPC __CUR __BLC __RESULT FULL_DIFF_VERIFIED; EXIT_REASON="tool-unavailable"; break; }
export __RESULT="$RESULT"
NEXT_IPC=$(python3 -c "import json,os; print(json.dumps(json.loads(os.environ['__RESULT'])['all']))") || { unset __IPC __BPC __CUR __BLC __RESULT FULL_DIFF_VERIFIED; EXIT_REASON="tool-unavailable"; break; }
NEXT_BPC=$(python3 -c "import json,os; print(json.dumps(json.loads(os.environ['__RESULT'])['blocking']))") || { unset __IPC __BPC __CUR __BLC __RESULT FULL_DIFF_VERIFIED; EXIT_REASON="tool-unavailable"; break; }
ISSUES_PER_CYCLE_JSON="$NEXT_IPC"
BLOCKING_PER_CYCLE_JSON="$NEXT_BPC"
unset __IPC __BPC __CUR __BLC __RESULT
```

Fingerprint stall detection (all multi-field JSON via `os.environ` — avoids bash double-quote injection):

```bash
export __CURR_ISSUES="$BLOCKING_ISSUES_JSON"
export __PREV_FPS="$PREV_FINGERPRINTS_JSON"
export __STALL_THRESHOLD="$STALL_THRESHOLD"
export __COUNTS="$BLOCKING_PER_CYCLE_JSON"
STALL_RESULT=$(python3 - <<'PY_STALL'
import os, json, hashlib
current_issues = json.loads(os.environ['__CURR_ISSUES'])
prev_fps = set(json.loads(os.environ['__PREV_FPS']))
# Wording can change while the location and severity stay the same.
current_fps = {hashlib.sha256((i.get('location', '') + ':' + i.get('severity', '')).encode()).hexdigest()
               for i in current_issues}
recurrence = len(current_fps & prev_fps) / len(prev_fps) if prev_fps else 0.0
counts = json.loads(os.environ['__COUNTS'])
threshold = float(os.environ['__STALL_THRESHOLD'])
if not 0 < threshold <= 1:
    raise SystemExit(1)
detector = ''
if counts[-1]:
    if len(counts) >= 3 and counts[-3] <= counts[-2] <= counts[-1]:
        detector = 'honest-stuck'
    elif recurrence >= threshold:
        detector = 'fingerprint-stall'
print(recurrence, len(current_fps - prev_fps), json.dumps(sorted(current_fps)), detector, sep='\t')
PY_STALL
) || { unset FULL_DIFF_VERIFIED; EXIT_REASON="tool-unavailable"; break; }
unset __CURR_ISSUES __PREV_FPS __STALL_THRESHOLD __COUNTS
IFS=$'\t' read -r STALL_RECURRENCE STALL_NEW_COUNT PREV_FINGERPRINTS_JSON DETECTOR_FIRED <<< "$STALL_RESULT"

if [ "$BLOCKING_ISSUES_JSON" = "[]" ]; then
  if [ "${FULL_DIFF_VERIFIED:-}" != true ]; then
    unset FULL_DIFF_VERIFIED
    EXIT_REASON="tool-unavailable"; break
  fi
  unset FULL_DIFF_VERIFIED
  LANDED=1
  if [ "$FOLLOW_UPS_JSON" = "[]" ]; then EXIT_REASON="clean"; else EXIT_REASON="proportional-capped"; fi
  break
fi
unset FULL_DIFF_VERIFIED
if [ -n "$DETECTOR_FIRED" ]; then EXIT_REASON="$DETECTOR_FIRED"; break; fi
if (( CYCLE >= 3 )); then
  reconcile_review
  if [ -z "${APPROACH_CHECK:-}" ] || [ "$APPROACH_CHECK" = invalid ]; then
    EXIT_REASON="tool-unavailable"; break
  fi
fi
unset APPROACH_CHECK_RAW
```

### L7 — Update surviving issues

Record the source, decision, and observed behavior change in one cycle-log line.
Set `PROGRESS_EVIDENCE` only for a verified improvement (e.g. a reproducer now passes).
A commit, shorter commentary, or a smaller finding count alone is insufficient.

```bash
NEXT_ACTIONABLE=$(python3 -c 'import json,sys; v=json.loads(sys.argv[1])["actionable"]; assert isinstance(v, bool); print("true" if v else "false")' "$DISPOSITION") || { EXIT_REASON="tool-unavailable"; break; }
ACTIONABLE="$NEXT_ACTIONABLE"
if [ "$CYCLE_FILE_COUNT" = 0 ]; then unset PROGRESS_EVIDENCE; fi
```

After **three completed fixes and every later fix with blockers**, apply the joint gate
in `review-scale.ts`. L6 supplies the reviewer's fields. The incorporating agent runs
`research` on that same defect class, comparing prior repairs with a structural alternative.
Set `DIAGNOSIS_CYCLE=$CYCLE`, `DIAGNOSIS_CLASS`, `DIAGNOSIS_CAUSE`, `DIAGNOSIS_SOURCE`
(primary reference), `DIAGNOSIS_ALTERNATIVE`, `DIAGNOSIS_ACTION` and `DIAGNOSIS_REASON`.
Keep this separate from the completed repair's research and verified progress.

- `continue` names the next local repair. If the reviewer flagged rule accretion, supply
  `APPROACH_REFUTATION` and `APPROACH_REFUTATION_EVIDENCE` (a source or reproduction
  disproving the structural concern). A disagreement alone cannot authorize a patch.
- `change-direction` requires `DIAGNOSIS_TARGET` within the named class and
  `DIAGNOSIS_STOPPING_INVARIANT` with a falsifiable test. Authorize one experiment.
  Stop at the invariant. Do not reverse a prior change or expand scope to chase polish.
- `stop`, missing or stale evidence, unknown values and mismatched classes leave the
  blockers unresolved. Log the decision and let L1 refuse dispatch. Preserve L6 stops.

```bash
export CYCLE RESEARCH_CYCLE RESEARCH_SOURCE RESEARCH_DIRECTION PROGRESS_EVIDENCE CYCLE_FILE_COUNT "${JOINT_FIELDS[@]}"
NEXT_CHECKPOINTS=$(CHECKPOINTS_JSON="$CHECKPOINTS_JSON" python3 - "${JOINT_FIELDS[@]}" <<'PY_CHECKPOINT'
import json, os, re, sys
history = json.loads(os.environ["CHECKPOINTS_JSON"])
research = ("RESEARCH_SOURCE", "RESEARCH_DIRECTION", "PROGRESS_EVIDENCE")
row = {}
for key in ("CYCLE", "RESEARCH_CYCLE", "CYCLE_FILE_COUNT", *research, *sys.argv[1:]):
    value = os.getenv(key)
    if value is not None:
        checked = value.replace("\n", "") if (
            (key in ("RESEARCH_SOURCE", "RESEARCH_DIRECTION") and int(os.environ["CYCLE"]) <= 3)
            or (key == "PROGRESS_EVIDENCE" and int(os.environ["CYCLE"]) < 3)
        ) else value
        if re.search(r"[\x00-\x1f\x7f-\x9f\u2028\u2029]", checked):
            raise SystemExit(1)
    row[key.lower()] = value
history.append(row)
print(json.dumps(history))
PY_CHECKPOINT
) || { EXIT_REASON="tool-unavailable"; break; }
CHECKPOINTS_JSON=$NEXT_CHECKPOINTS
```

(Loop back to L1)

## Post-loop — cleanup and telemetry

```bash
# Recover interrupted dispatches without reintroducing stale citations.
if [ "${LANDED:-0}" != 1 ]; then
  if next_pending=$(python3 - "${PENDING_ISSUES_JSON-[]}" "${DISPATCH_ISSUES_JSON-[]}" <<'PY_HANDOFF'
import json, sys

def reject_constant(value):
    raise SystemExit(1)

merged = []
for raw in sys.argv[1:]:
    rows = json.loads(raw, parse_constant=reject_constant)
    if not isinstance(rows, list) or not all(isinstance(row, dict) for row in rows):
        raise SystemExit(1)
    for row in rows:
        if row not in merged:
            merged.append(row)
print(json.dumps(merged, allow_nan=False))
PY_HANDOFF
  ); then
    PENDING_ISSUES_JSON="$next_pending"
    DISPATCH_ISSUES_JSON='[]'
    # A corrupt scan must not prevent recovery of the authoritative partitions.
    if [ -n "${UNRECONCILED_SCAN_JSON:-}" ] &&
       [ "$UNRECONCILED_SCAN_JSON" != "[]" ] &&
       prior_valid=$(python3 - "$UNRECONCILED_SCAN_JSON" "${FOLLOW_UPS_JSON-[]}" <<'PY_VALIDATE'
import json, sys

def reject_constant(value):
    raise ValueError(value)

def read_list(raw):
    rows = json.loads(raw, parse_constant=reject_constant)
    if not isinstance(rows, list):
        raise ValueError()
    json.dumps(rows, allow_nan=False)
    return rows

try:
    read_list(sys.argv[1])
except (ValueError, RecursionError):
    raise SystemExit(1)
try:
    valid = all(isinstance(row, dict) for row in read_list(sys.argv[2]))
except (ValueError, RecursionError):
    valid = False
print("true" if valid else "false")
PY_VALIDATE
       ); then
      # Isolate invalid history for classification, but keep it invalid for the next Initialize.
      if recovered=$(
           if [ "$prior_valid" != true ]; then FOLLOW_UPS_JSON='[]'; fi
           disposition_json "$UNRECONCILED_SCAN_JSON" "${UNRECONCILED_ALLOWLIST_JSON-[]}" "$PENDING_ISSUES_JSON" "${FOLLOW_UPS_JSON-[]}" false false
         ) &&
         rec_blocking=$(python3 -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1])["blocking"], allow_nan=False))' "$recovered") &&
         rec_follow_ups=$(python3 - "$recovered" <<'PY_FOLLOW_UPS'
import json, sys

# Repeated suggestions share one handoff entry. Keep blocker multiplicity intact.
unique = []
for row in json.loads(sys.argv[1])["follow_ups"]:
    if row not in unique:
        unique.append(row)
print(json.dumps(unique, allow_nan=False))
PY_FOLLOW_UPS
         ); then
        PENDING_ISSUES_JSON="$rec_blocking"
        if [ "$prior_valid" = true ]; then FOLLOW_UPS_JSON="$rec_follow_ups"; fi
      fi
    fi
  fi
fi
unset UNRECONCILED_SCAN_JSON UNRECONCILED_ALLOWLIST_JSON next_pending prior_valid recovered rec_blocking rec_follow_ups
if [ -n "${LOOP_CYCLES:-}" ]; then CYCLE="$LOOP_CYCLES"; fi
# Rejected handoff values must never become Python source in either audit writer.
REPORT_CYCLES="${LOOP_CYCLES:-0}"
if ! [[ "$REPORT_CYCLES" =~ ^(0|[1-9][0-9]*)$ ]] || ! [ "$REPORT_CYCLES" -lt 9223372036854775807 ] 2>/dev/null; then
  REPORT_CYCLES=0
fi
if [ "$WORKTREE_CREATED" = true ]; then
  git worktree remove "$WORKTREE_PATH" || echo "Review checkout retained" >&2
fi
mkdir -p operations/logs

FIXER_ISSUES_AFTER=$(python3 -c 'import sys,json; print(len(json.loads(sys.argv[1])))' "${SURVIVING_ISSUES_JSON-}" 2>/dev/null || echo "0")

python3 -c "
import json
from datetime import datetime, timezone
er = '$EXIT_REASON'
entry = {
  'ts': datetime.now(timezone.utc).isoformat(),
  'skill': 'code-review', 'version': '1.8.0',
  'pr_number': ${PR_NUMBER:-0},
  'fix_loop_enabled': '$FIXER_ENABLED' == 'true',
  'fix_loop_cycles': $REPORT_CYCLES,
  'fix_loop_exit_reason': er or None,
  'fix_loop_issues_per_cycle': json.loads('${ISSUES_PER_CYCLE_JSON:-[]}'),
  'fix_loop_files_changed_per_cycle': json.loads('${FILES_CHANGED_PER_CYCLE_JSON:-[]}')
}
print(json.dumps(entry, ensure_ascii=False))
" >> operations/logs/code-review-fix-loop.jsonl || echo 'warn: fix-loop JSONL not appended (see stderr above)' >&2
```

Log dir: `operations/logs/` (NOT `operations/ai-workflow-tools/logs/`). The file is created on first run — do not pre-create it.

**Cycle-status YAML**. Write the audit summary only on loop exit. Never read it as authorization.

```bash
FOLLOW_UPS_JSON="$FOLLOW_UPS_JSON" CHECKPOINTS_JSON="$CHECKPOINTS_JSON" python3 -c "
import json, yaml, os
from datetime import datetime, timezone
status = {
  'exit_reason': '$EXIT_REASON',
  'skill': 'code-review',
  'cycles': ${REPORT_CYCLES:-0},
  'issues_per_cycle': json.loads('$ISSUES_PER_CYCLE_JSON'),
  'blocking_per_cycle': json.loads('$BLOCKING_PER_CYCLE_JSON'),
  'landed': '$LANDED' == '1',
  'loop_cycles': ${REPORT_CYCLES:-0},
  'checkpoints': json.loads(os.environ['CHECKPOINTS_JSON']),
  'follow_ups': json.loads(os.environ['FOLLOW_UPS_JSON']),
  'risk_class': '$RISK_CLASS',
  'cycle_cap': ${BOUND:-${CLASS_BOUND}},
  'files_changed_per_cycle': json.loads('$FILES_CHANGED_PER_CYCLE_JSON'),
  'pr_number': ${PR_NUMBER:-0},
  'detector_fired': '$DETECTOR_FIRED',
  'fingerprint_recurrence_last_cycle': ${STALL_RECURRENCE:-0},
  'ts': datetime.now(timezone.utc).isoformat(),
}
os.makedirs('operations/logs', exist_ok=True)
with open('operations/logs/cycle-status.yaml', 'w') as f:
    yaml.safe_dump(status, f, default_flow_style=False)
" || echo 'warn: cycle-status.yaml not written (see stderr above)' >&2
```

> Maintenance note: if `FixLoopLogEntry` in `src/double-gate-log.ts` changes shape, update this python template to match. This is a known sync point.

## PR comment prefix (prepended to Step 8 comment body)

- `EXIT_REASON == "fingerprint-stall"`: `⚠️ Auto-fix stalled after ${CYCLE} cycles — requires human review\n\n`
- `EXIT_REASON == "zero-progress"`: `⚠️ Auto-fix made no changes for 2 consecutive cycles (zero-progress) — requires human review\n\n`
- `EXIT_REASON == "convergence"` (**agent-judged** — the loop never sets this; the agent posts it after reading the remaining issue set): `⚠️ Auto-fix converged with issues unresolved — requires human review\n\n`
- `EXIT_REASON == "honest-stuck"`: `⚠️ Auto-fix stuck (honest-stuck — issue count not shrinking for 3 cycles) — requires human review\n\n`
- For `cycle-cap`, `adversarial-capped`, `tool-unavailable`, `push-failed`, `git-error` or `pr-closed`: `⚠️ Auto-fix aborted (${EXIT_REASON}) — issues require human review`. Include blockers and missing evidence. For declared threats also report the actual coverage counts and residuals.
- `EXIT_REASON == "proportional-capped"` — **two different events share this label, and they are distinguished by the blocking count**:
  - `LANDED == "1"` and `BLOCKING_ISSUES_JSON` is empty (**L0 or L6.1 landed it — a review round actually ran either way**): `[PROPORTIONAL] cycles=${LOOP_CYCLES} cap=${BOUND:-$CLASS_BOUND} blocking=0 follow-ups=<#N,…|none> — landed on the disposition rule (RISK_CLASS=${RISK_CLASS}); the follow-ups are filed, not chased (#1537)\n\n`. This is a **clean completion**: nothing blocking remains, and the follow-ups are named. Put the same `[PROPORTIONAL]` line in the PR body. `cycles=0` is the **pre-loop landing** (L0: Step 4's round already decided it and no loop cycle was spent) — it does not mean "nothing was reviewed".
  - Otherwise: `⚠️ Auto-fix aborted (proportional-capped) — issues require human review`. Name the unresolved blockers and missing evidence.
- `EXIT_REASON == "no-loop-budget"`: `[NO-LOOP-BUDGET] RISK_CLASS=low — insufficient evidence to repair or continue`. Name the blockers. Never record clean.
- `EXIT_REASON == "clean"`: no prefix (zero findings of any severity, and zero follow-ups)

> **No ceiling is ever a landing permission.** `proportional-capped` lands only on `blocking=0`;
> with a blocking finding it escalates at every cycle number, `AGENTS.md` §Hard Cap's "a capped exit
> is never reported as clean" unchanged.

After post-loop cleanup, the main skill proceeds to Step 7.
