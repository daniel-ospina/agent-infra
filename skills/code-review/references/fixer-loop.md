> **Source:** Canonical copy at `skills/code-review/references/fixer-loop.md`.

# Fixer Loop — Reference

Review reconciliation and repair dispatch for Step 6 of the main `code-review` skill.

## Precondition

Step 6 always reconciles saved blockers in Initialize and L0. Use `[]` for an empty
fresh review. An active controller already ran initialization and reconciles its
nested scans at L6.1. Only enter L1–L7 for a full review with `FIXER_ENABLED == true`
and unresolved actionable blockers. Skip worktree creation and removal when repair
is disabled or the fresh review is empty.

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
# Preferred: `bash scripts/scratch-worktree.sh run --repo <repo> --ref <branch> -- <cmd>`
# creates and removes the checkout itself (same shared object store, no copy).
# The hand-rolled form below is the fallback when the helper is unavailable; it is
# a WORKTREE, never a `git clone`/`cp -R`/`rsync` copy of the repo (#1141).
PR_BRANCH=$(gh pr view $PR_NUMBER --json headRefName --jq '.headRefName')
WORKTREE_PATH="/tmp/code-review-fixer-${PR_NUMBER}-$$"
SKIP_LOOP=false
git worktree add "$WORKTREE_PATH" "$PR_BRANCH" || { EXIT_REASON="git-error"; SKIP_LOOP=true; }

ALLOWLIST_JSON=$(gh pr diff $PR_NUMBER --name-only | python3 -c "
import sys, json
print(json.dumps([l.rstrip() for l in sys.stdin if l.strip()]))
")
# #1537 -- the changed-file set is LOAD-BEARING: it is the attribution check for every
# `origin: diff` finding. An empty or failed `gh pr diff` therefore makes every diff finding
# "not attributable" -> a silent deferral of real blockers into follow-ups. Guard the INPUT
# the way Step 0.0 guards its own changed-file list: an empty list is UNAVAILABLE, never
# "no files changed", and the loop does not start on an unverifiable set.
if [ -z "${ALLOWLIST_JSON//[[:space:]]/}" ] || [ "${ALLOWLIST_JSON//[[:space:]]/}" = "[]" ]; then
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
disposition_json() { # <issues-json> <allowlist-json> [pending-json] [follow-ups-json] -> {"blocking":[...],"follow_ups":[...]}
  python3 -c "
import sys, json, re
issues = json.loads(sys.argv[1] or '[]')
allow = json.loads(sys.argv[2] or '[]')
# Path normalisation MUST match review-scale.ts::normalisePath exactly: strip any number of
# leading './' groups, then leading '/'. lstrip('./') is a CHARACTER SET, not a prefix -- it
# mangles a leading-dot path ('.github/workflows/ci.yml' -> 'github/...') and disagrees with
# the module, which the twin-equivalence pin catches.
changed = {re.sub(r'^(\./)+', '', p.strip()).lstrip('/') for p in allow if p.strip()}
# Executable/protocol documents (#4384) MUST match review-scale.ts::EXECUTABLE_DOC_PATHS verbatim.
EXEC = (r'(^|/)AGENTS\.md$', r'^(templates|skills|\.github|\.husky|enforcement|docs/ops)/',
        r'^(MEMORY|VENDOR)\.md$', r'^config/(surface-manifest|ci-surfaces)\.yml$')
def is_executable_doc(raw):
    n = re.sub(r'^(\./)+', '', str(raw or '').strip()).lstrip('/')
    return bool(n) and any(re.search(rx, n) for rx in EXEC)
def traversal(raw):
    # Refused BEFORE attribution: a climbing path would otherwise be graded by what it normalises to.
    t = str(raw or '').strip()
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
        blocking.append({'disposition': 'blocking', 'disposition_reason': 'non-object finding (malformed - treated as blocking)'})
        continue
    origin = str(f.get('origin') or '').strip().lower()
    outcome = f.get('outcome')
    verdict, reason = 'blocking', ''
    attributed = False
    if not origin:
        verdict, reason = 'blocking', 'no origin declared (malformed - treated as blocking)'
    elif origin == 'process':
        verdict, reason = 'follow_up', 'about the change own process prose - resolve by DELETION'
    elif origin == 'pre-existing':
        verdict, reason = 'follow_up', 'pre-existing code the change does not touch - file an issue'
    elif origin not in ('diff', 'annotation'):
        verdict, reason = 'blocking', 'unknown origin (malformed - treated as blocking)'
    elif origin == 'annotation':
        rawfile = str(f.get('file') or '').strip()
        if traversal(rawfile):
            verdict, reason = 'blocking', 'cites a path that escapes the tree - refused before attribution (malformed - treated as blocking)'
        elif not rawfile:
            verdict, reason = 'follow_up', 'annotation finding cites no file - not attributable; file an issue'
        elif not is_executable_doc(rawfile):
            verdict, reason = 'follow_up', 'internal annotation - P3 by category; resolve by DELETION'
        else:
            # An executable/protocol document is contract text: ordinary fail-closed rules apply.
            cited = rawfile
            if not changed:
                verdict, reason = 'blocking', 'the changed-file set is UNAVAILABLE - attribution cannot be checked (fail closed)'
            elif re.sub(r'^(\./)+', '', cited).lstrip('/') not in changed:
                verdict, reason = 'follow_up', 'not attributable to this change - file an issue'
            elif outcome is None or str(outcome).strip() == '':
                verdict, reason = 'blocking', 'no outcome declared (malformed - treated as blocking)'
            elif str(outcome).strip().lower() == 'none':
                verdict, reason = 'follow_up', 'outcome: none - a suggestion, recorded'
            elif str(f.get('severity') or '').strip().upper() == 'P3':
                verdict, reason = 'follow_up', 'P3 - recorded, never blocking'
            else:
                attributed = isinstance(outcome, str)
                reason = 'about this change and names a wrong outcome: ' + str(outcome).strip()
    else:
        cited = str(f.get('file') or '').strip()
        if not changed:
            verdict, reason = 'blocking', 'the changed-file set is UNAVAILABLE - attribution cannot be checked (fail closed)'
        elif not cited or re.sub(r'^(\./)+', '', cited).lstrip('/') not in changed:
            verdict, reason = 'follow_up', 'not attributable to this change - file an issue'
        elif outcome is None or str(outcome).strip() == '':
            verdict, reason = 'blocking', 'no outcome declared (malformed - treated as blocking)'
        elif str(outcome).strip().lower() == 'none':
            verdict, reason = 'follow_up', 'outcome: none - a suggestion, recorded'
        elif str(f.get('severity') or '').strip().upper() == 'P3':
            verdict, reason = 'follow_up', 'P3 - recorded, never blocking'
        else:
            attributed = isinstance(outcome, str)
            reason = 'about this change and names a wrong outcome: ' + str(outcome).strip()
    if verdict == 'blocking' and not attributed:
        actionable = False
    (blocking if verdict == 'blocking' else follow_ups).append({**f, 'disposition': verdict, 'disposition_reason': reason})
# A partial scan does not resolve another class by omission. Match a newly
# attributed finding to its previous unclassified form, preserving distinct classes.
for old in json.loads(sys.argv[3]) if len(sys.argv) > 3 else []:
    if not any(all(old.get(k) == f.get(k) for k in ('file', 'location', 'outcome'))
               and (not old.get('defect_class') or old.get('defect_class') == f.get('defect_class'))
               for f in blocking):
        blocking.append(old)
        actionable = False
for old in json.loads(sys.argv[4]) if len(sys.argv) > 4 else []:
    if old not in follow_ups:
        follow_ups.append(old)
print(json.dumps({'blocking': blocking, 'follow_ups': follow_ups, 'actionable': actionable and bool(blocking)}))
" "$1" "$2" "${3:-[]}" "${4:-[]}"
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

Use `LOOP_MODE=resume` for a handoff. Keep the same PR-specific `CYCLE_STATUS_PATH`
across checkouts. Even `new` recovers an unfinished review of this PR. Preserve Step 3.6
risk and declared-threat checks on re-entry. Recover an invalid status before retrying.

```bash
# An omitted mode defaults to new. An explicitly empty mode is invalid.
REQUESTED_MODE="${LOOP_MODE-new}"
LOOP_MODE="${LOOP_MODE:-new}"
CYCLE_STATUS_PATH="${CYCLE_STATUS_PATH:-operations/logs/cycle-status.yaml}"
JOINT_FIELDS=(
  APPROACH_CYCLE APPROACH_CHECK APPROACH_CLASS APPROACH_EVIDENCE
  DIAGNOSIS_CYCLE DIAGNOSIS_CLASS DIAGNOSIS_CAUSE DIAGNOSIS_SOURCE DIAGNOSIS_ALTERNATIVE
  DIAGNOSIS_ACTION DIAGNOSIS_REASON DIAGNOSIS_TARGET DIAGNOSIS_STOPPING_INVARIANT
  APPROACH_REFUTATION APPROACH_REFUTATION_EVIDENCE
)
PROOF_FIELDS=(RESEARCH_CYCLE RESEARCH_SOURCE RESEARCH_DIRECTION PROGRESS_EVIDENCE CYCLE_FILE_COUNT "${JOINT_FIELDS[@]}")
unset "${PROOF_FIELDS[@]}" CYCLE LOOP_CYCLES APPROACH_CHECK_RAW ATTEMPT_BASE
LANDED=0
BLOCKING_ISSUES_JSON='[]'
STALL_NEW_COUNT=0
STALL_THRESHOLD="${STALL_THRESHOLD:-0.8}"
STATUS_READY=false

# Load only fixed variable names. Never evaluate a value from the handoff as shell code.
cycle_status() (
  export PR_NUMBER CYCLE_STATUS_PATH LOOP_MODE CYCLE LOOP_CYCLES CHECKPOINTS_JSON
  export ISSUES_PER_CYCLE_JSON BLOCKING_PER_CYCLE_JSON FILES_CHANGED_PER_CYCLE_JSON
  export PREV_FINGERPRINTS_JSON FOLLOW_UPS_JSON RISK_CLASS LANDED EXIT_REASON
  export DETECTOR_FIRED STALL_RECURRENCE SURVIVING_ISSUES_JSON "${PROOF_FIELDS[@]}"
  CYCLE_CAP="${BOUND:-${CLASS_BOUND:-0}}" python3 - "$1" "${PROOF_FIELDS[@]}" <<'PY_STATUS'
import json, os, sys, tempfile, yaml
from datetime import datetime, timezone
from pathlib import Path

op, *proof = sys.argv[1:]
env = os.environ
path = Path(env["CYCLE_STATUS_PATH"])
mode = env["LOOP_MODE"]
pr = int(env["PR_NUMBER"])
counts = ["issues_per_cycle", "blocking_per_cycle", "files_changed_per_cycle"]
arrays = counts + ["prev_fingerprints", "follow_ups", "checkpoints"]

def require(condition):
    if not condition:
        raise SystemExit("Invalid review handoff")

def number(n):
    return type(n) is int and 0 <= n < 2**53

class UniqueLoader(yaml.SafeLoader):
    def construct_mapping(self, node, deep=False):
        result = super().construct_mapping(node, deep)
        require(len(result) == len(node.value))
        return result

def validate(state):
    require(isinstance(state, dict) and number(state["pr_number"]) and state["pr_number"] > 0)
    n = state["cycles"]
    require(number(n) and number(state["loop_cycles"]) and state["loop_cycles"] <= n)
    require(type(state["landed"]) is bool and number(state["cycle_cap"]) and number(state["cycle_file_count"]))
    require(state["risk_class"] in ("low", "low-medium", "medium-high", "high", "unresolved"))
    detectors = ("honest-stuck", "fingerprint-stall", "zero-progress")
    reason = state["exit_reason"]
    require(reason in (*detectors, "", "clean", "convergence", "cycle-cap", "proportional-capped",
                       "adversarial-capped", "no-loop-budget", "tool-unavailable", "pr-closed", "git-error", "push-failed"))
    require(state["detector_fired"] == (reason if reason in detectors else ""))
    recurrence = state["fingerprint_recurrence_last_cycle"]
    require(recurrence is None or type(recurrence) in (int, float) and 0 <= recurrence <= 1)
    require(all(isinstance(state[k], list) for k in arrays))
    require(all(len(state[k]) <= n and all(map(number, state[k])) for k in counts))
    require(all(isinstance(f, str) for f in state["prev_fingerprints"]))
    require(all(isinstance(f, dict) for f in state["follow_ups"]))
    survivors = state["surviving_issues"]
    require(isinstance(survivors, list) and all(isinstance(f, dict) for f in survivors))
    if state["landed"]:
        require(not survivors and reason in ("clean", "proportional-capped"))
    else:
        require(reason != "clean" and (not n or survivors))
    last = 0
    for row in state["checkpoints"]:
        require(isinstance(row, dict) and number(row["cycle"]) and last < row["cycle"] <= n)
        last = row["cycle"]
        for key in proof:
            v = row.get(key.lower())
            require(v is None or isinstance(v, str) and not any(c in v for c in "\0\r\n"))
    if last and last == n:
        count = state["cycle_file_count"]
        require(state["checkpoints"][-1].get("cycle_file_count") == str(count))
        changed = state["files_changed_per_cycle"]
        require(not changed or changed[-1] == count)
    json.dumps(state, allow_nan=False)

require(mode in ("new", "resume") and pr > 0)
if op == "load":
    try:
        with path.open() as stream:
            state = yaml.load(stream, Loader=UniqueLoader)
            require(state is not None)
    except FileNotFoundError:
        require(mode == "new" and not path.is_symlink())
        state = None
    if state is not None:
        validate(state)
        if mode == "resume":
            require(state["pr_number"] == pr)
        elif state["pr_number"] != pr or state["landed"]:
            state = None
    if state is None:
        state = dict(cycles=0, loop_cycles=0, surviving_issues=[], detector_fired="", fingerprint_recurrence_last_cycle=0,
                     **{key: [] for key in arrays})
    print("PENDING_ISSUES_JSON=" + json.dumps(state["surviving_issues"]))
    print("CYCLE=" + str(state["cycles"]))
    print("LOOP_CYCLES=" + str(state["loop_cycles"]))
    for key in arrays:
        print(key.upper() + "_JSON=" + json.dumps(state[key]))
    print("DETECTOR_FIRED=" + state["detector_fired"])
    print("STOP_REASON=" + ("convergence" if state.get("exit_reason") == "convergence" else state["detector_fired"]))
    print("STALL_RECURRENCE=" + str(state["fingerprint_recurrence_last_cycle"]))
    history = state["checkpoints"]
    if history and history[-1]["cycle"] == state["cycles"]:
        for key in proof:
            v = history[-1].get(key.lower())
            if v is not None:
                print(key + "=" + v)
    raise SystemExit

state = {key: json.loads(env[key.upper() + "_JSON"]) for key in arrays}
state.update(pr_number=pr, cycles=int(env["CYCLE"]), loop_cycles=int(env["LOOP_CYCLES"]),
             surviving_issues=json.loads(env["SURVIVING_ISSUES_JSON"]),
             landed=env["LANDED"] == "1", exit_reason=env["EXIT_REASON"], risk_class=env["RISK_CLASS"],
             cycle_cap=int(env["CYCLE_CAP"]), detector_fired=env["DETECTOR_FIRED"],
             fingerprint_recurrence_last_cycle=None if env["STALL_RECURRENCE"] == "None" else float(env["STALL_RECURRENCE"]),
             cycle_file_count=int(env.get("CYCLE_FILE_COUNT", "0")), skill="code-review",
             ts=datetime.now(timezone.utc).isoformat())
def persist():
    validate(state)
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as stream:
        yaml.safe_dump(state, stream)
    os.replace(stream.name, path)

# Commit the completed scan independently. Rejected proof must never leave
# the previous cycle authorized or erase newly discovered blockers.
persist()
if op == "checkpoint":
    row = {key.lower(): env.get(key) for key in proof}
    state["checkpoints"].append(dict(cycle=state["cycles"], **row))
    persist()
    print(json.dumps(state["checkpoints"]))
PY_STATUS
)

if [ -n "$REQUESTED_MODE" ] && STATUS_VARS=$(cycle_status load); then
  while IFS= read -r assignment; do
    printf -v "${assignment%%=*}" '%s' "${assignment#*=}"
  done <<< "$STATUS_VARS"
  if [ "${SKIP_LOOP:-false}" != true ]; then
    EXIT_REASON="$STOP_REASON"
    if [ -n "$STOP_REASON" ]; then SKIP_LOOP=true; else STATUS_READY=true; fi
  fi
else
  EXIT_REASON="tool-unavailable"; SKIP_LOOP=true
fi
FIXER_ISSUES_BEFORE=$(printf '%s' "$SURVIVING_ISSUES_JSON" | python3 -c "import sys,json; print(len(json.load(sys.stdin)))")
```

## L0 — Disposition the Step 6 findings BEFORE the loop (#1537)

Classify before spending a repair cycle. Step 4 already supplied a fresh review.
Follow-ups alone land here. Low requires a concrete blocker even on the first repair.

```bash
if [ "$SKIP_LOOP" != "true" ]; then
  DISPOSITION=$(disposition_json "$SURVIVING_ISSUES_JSON" "$ALLOWLIST_JSON" "$PENDING_ISSUES_JSON" "$FOLLOW_UPS_JSON")
  BLOCKING_ISSUES_JSON=$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])['blocking']))" "$DISPOSITION")
  FOLLOW_UPS_JSON=$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])['follow_ups']))" "$DISPOSITION")
  ACTIONABLE=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["actionable"])' "$DISPOSITION" | tr '[:upper:]' '[:lower:]')
  SURVIVING_ISSUES_JSON="$BLOCKING_ISSUES_JSON"
  if [ "$BLOCKING_ISSUES_JSON" = "[]" ]; then
    # Nothing blocks. The round already happened (Step 4), so this IS a landing: no loop ran, and
    # none is owed. LANDED=1 keeps the prefix table honest about that.
    LANDED=1
    if [ "$FOLLOW_UPS_JSON" = "[]" ]; then EXIT_REASON="clean"; else EXIT_REASON="proportional-capped"; fi
    SKIP_LOOP=true
  fi
fi
```

## Loop (skip entirely if SKIP_LOOP=true)

### L1 — Exit conditions
```bash
ATTEMPT_BASE=$CYCLE
CYCLE=$((CYCLE + 1))
# Initial checkpoints from proportional-gates. Declared threats require earlier proof.
# adversarial-bound: cap=2
BOUND=$CLASS_BOUND
if [ "${ADVERSARIAL_BOUND:-0}" = "1" ] && [ "$BOUND" -gt 2 ]; then BOUND=2; fi
DISPATCH_ISSUES_JSON="$SURVIVING_ISSUES_JSON"
PENDING_ISSUES_JSON='[]'
joint_review_allows_repair() {
  (( CYCLE <= 3 )) && return 0
  local partition
  export RESEARCH_SOURCE RESEARCH_DIRECTION PROGRESS_EVIDENCE "${JOINT_FIELDS[@]}"
  partition=$(node -e '
    const [cycle, raw] = process.argv.slice(1);
    const e = process.env;
    const text = s => typeof s === "string" && s.trim().length > 0 && !/[\u0000-\u001f\u007f\u0085\u2028\u2029]/.test(s);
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
  ' -- "$((CYCLE - 1))" "$SURVIVING_ISSUES_JSON") || return 1
  IFS=$'\t' read -r DISPATCH_ISSUES_JSON PENDING_ISSUES_JSON <<< "$partition"
}
if [ "${ACTIONABLE:-}" != true ] || { (( CYCLE > BOUND || CYCLE > 3 )) && ! {
  { [ "$RISK_CLASS" = low ] || [ "$RISK_CLASS" = low-medium ] ||
    [ "$RISK_CLASS" = medium-high ] || [ "$RISK_CLASS" = high ]; } &&
  [[ ( "$CYCLE" = 1 ||
       ( "${RESEARCH_CYCLE:-}" = "$((CYCLE - 1))" && "${CYCLE_FILE_COUNT:-}" =~ ^[1-9][0-9]*$ &&
         "${RESEARCH_SOURCE:-}" =~ [^[:space:]] && "${RESEARCH_DIRECTION:-}" =~ [^[:space:]] &&
         "${PROGRESS_EVIDENCE:-}" =~ [^[:space:]] ) ) ]] &&
  joint_review_allows_repair
}; }; then
  CYCLE=$ATTEMPT_BASE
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
if [ "$PR_STATE" != "OPEN" ]; then EXIT_REASON="pr-closed"; break; fi
```

**Before each fix**, invoke `research` on the remaining wrong outcome. Check recorded decisions first.
Set `RESEARCH_SOURCE` to the primary reference and `RESEARCH_DIRECTION` to the decision it supports.
Include that decision in the fixer brief. If research cannot supply both, stop before dispatch with `tool-unavailable`.
L1 increments before checking. Cycle 4 is the first dispatch requiring the joint proof
from three completed fixes, even if the class checkpoint is later. Only dispatch the
exact, case-sensitive class covered by both records. Keep missing or other classes in
`PENDING_ISSUES_JSON` and retain the full `SURVIVING_ISSUES_JSON` on abort. Recheck
pending blockers in every fresh scan. A missing pending item stops repair until a
fresh reviewer explicitly confirms its resolution or supplies its updated finding.
Remove only verified resolutions from the pending input before disposition. Honor L7's decision
when researching the new repair. Do not replace the previous cycle's class evidence.

```bash
if ! [[ "${RESEARCH_SOURCE:-}" =~ [^[:space:]] && "${RESEARCH_DIRECTION:-}" =~ [^[:space:]] ]]; then
  EXIT_REASON="tool-unavailable"; break
fi
RESEARCH_CYCLE=$CYCLE
BEFORE_FIX=$(git -C "$WORKTREE_PATH" rev-parse HEAD) || { EXIT_REASON="git-error"; break; }
```

### L2 — Build FIXER_PLAN_TEXT (via `os.environ` — avoids triple-quote injection from issue content)
```bash
export RESEARCH_SOURCE RESEARCH_DIRECTION "${JOINT_FIELDS[@]}"
# Recheck after research, before rendering any new or restored fields.
unset FIXER_PLAN_TEXT
joint_review_allows_repair || { EXIT_REASON="tool-unavailable"; break; }
export DISPATCH_ISSUES_JSON
export __ALLOWLIST_JSON="$ALLOWLIST_JSON"
FIXER_PLAN_TEXT=$(PR_NUMBER="$PR_NUMBER" python3 - "${JOINT_FIELDS[@]}" <<'PY_PLAN'
import os, json, sys
issues = json.loads(os.environ['DISPATCH_ISSUES_JSON'])
allowlist = json.loads(os.environ['__ALLOWLIST_JSON'])
lines = ['Fix the following code-review issues in PR #' + os.environ['PR_NUMBER'] + ':', '',
         *[f"{k}: {os.environ[k]}" for k in sys.argv[1:] if os.environ.get(k)],
         "For change-direction, limit edits to the named class and target. Stop at the invariant.",
         os.environ['RESEARCH_SOURCE'], os.environ['RESEARCH_DIRECTION'], '',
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
for i in issues:
    lines += [f"[{i.get('severity','')}] {i.get('location','')}",
              f"Blocks because: {i.get('outcome','') or 'undeclared (treated as blocking)'}",
              f"Problem: {i.get('description','')}",
              f"Fix: {i.get('suggestion','')}", '']
lines.append('Files in scope: ' + str(allowlist))
print('\n'.join(lines))
PY_PLAN
) || { EXIT_REASON="tool-unavailable"; break; }
unset __ALLOWLIST_JSON
```

Apply the recorded direction to the new research and fixer plan. Clear it before the next scan.

```bash
unset PROGRESS_EVIDENCE "${JOINT_FIELDS[@]}"
```

### L3 — Call `mcp__ai-workflow-tools__implementation_agent`

Parameters: `plan_text=FIXER_PLAN_TEXT`, `worktree_path=WORKTREE_PATH`, `allowlist=ALLOWLIST_JSON`, `issue_number=ISSUE_NUMBER_SAFE`, `tier="standard"`. `research_path` omitted intentionally.

STATUS dispatch (read from first line of MCP result in Claude's context):

| STATUS | Action |
|---|---|
| `ok` | Continue to L4 |
| `unavailable` | `EXIT_REASON="tool-unavailable"`, break |
| `capped` | `EXIT_REASON="cycle-cap"`, break |
| `no-op` | No break — fall through to L4 → L5 → L6. A fixer SELF-REPORT never clears the gate (line 13: "the implementation_agent's self-report — DONE, no-op, tests green — is necessary but never sufficient"). If nothing actually changed, the L6 zero-progress detector escalates after 2 consecutive cycles; `clean` can only come from the fresh scan at L6. This row used to `EXIT_REASON="clean"`, break — a self-report clearing the gate with issues outstanding |
| `paused-needs-files` | Read FILES_NEEDED section; if absent/empty, proceed with current allowlist (no retry); if non-empty, merge into allowlist and retry L3 once |

Read FILES_WRITTEN section (comma-separated). Set `FILES_WRITTEN_CSV` from Claude's context, then:

```bash
unset ATTEMPT_BASE
LOOP_CYCLES=$CYCLE
CYCLE_FILE_COUNT=$(echo "$FILES_WRITTEN_CSV" | tr ',' '\n' | \
  grep -v '^\s*(none)\s*$' | grep -v '^\s*$' | wc -l | tr -d ' ')
```

### L4 — Detect changes and stage/commit

`implementation_agent` may commit internally. Stage and commit any uncommitted changes; an
internal commit is pushed unconditionally at L5, so only the uncommitted set is checked here:

```bash
UNCOMMITTED=$(git -C "$WORKTREE_PATH" diff --name-only)

# ⛔ A no-change cycle does NOT exit here — it FALLS THROUGH to L5/L6. This
# branch used to `EXIT_REASON="clean"; break`, which contradicted line 13 ("a
# cycle clears the gate ONLY when a fresh reviewer pass returns zero issues")
# and short-circuited the L6 zero-progress detector (which needs 2 consecutive
# no-change cycles) — so a single fixer that wrote nothing, including one that
# legitimately DECLINED every finding as FALSIFIED:/UNVERIFIABLE: (a finding is
# a CLAIM — #5014), reached `clean` having resolved nothing. Falling through
# keeps ONE threshold for zero progress (the L6 detector), lets the fresh scan
# at L6 decide, and keeps the clean exit reachable ONLY through it. The
# `if [ -n "$UNCOMMITTED" ]` guard below already handles the empty change set.

if [ -n "$UNCOMMITTED" ]; then
  # file --mime-type -b returns e.g. `text/plain; charset=utf-8` — filter on `text/` prefix
  while IFS= read -r f; do
    MIME=$(file --mime-type -b "$WORKTREE_PATH/$f" 2>/dev/null || echo "unknown")
    case "$MIME" in text/*) git -C "$WORKTREE_PATH" add "$f" ;; esac
  done < <(git -C "$WORKTREE_PATH" diff --name-only)
  git -C "$WORKTREE_PATH" commit -m "fix(code-review): automated fixer cycle $CYCLE — PR #$PR_NUMBER" \
    || { EXIT_REASON="git-error"; break; }
fi
# No staged changes and/or an internally-committed (unpushed) commit both fall
# through to L5 — this path is now UNCONDITIONAL, so a no-change cycle reaches
# the L6 detector and the fresh scan rather than exiting clean here.
```

### L5 — Push
```bash
git -C "$WORKTREE_PATH" push origin HEAD || { EXIT_REASON="push-failed"; break; }
```

### L6 — Update count, re-review (pattern_scan only), stall detection

```bash
FILES_CHANGED_PER_CYCLE_JSON=$(python3 -c "
import json
lst = json.loads('$FILES_CHANGED_PER_CYCLE_JSON')
lst.append(int('$CYCLE_FILE_COUNT') if '$CYCLE_FILE_COUNT'.isdigit() else 0)
print(json.dumps(lst))
")

# Zero-progress detection: files changed = 0 for 2 consecutive cycles → zero-progress
ZERO_PROGRESS=$(python3 -c "
import json
lst = json.loads('$FILES_CHANGED_PER_CYCLE_JSON')
if len(lst) >= 2 and lst[-1] == 0 and lst[-2] == 0:
    print('true')
else:
    print('false')
")
# Its own exit label: mapping zero-progress onto "fingerprint-stall" made three
# distinct conditions (identical issues recurring / new issues outpacing fixes /
# the fixer writing nothing at all) indistinguishable in the persisted record.
# DETECTOR_FIRED is set here too — it is an audit field, and a layer DID fire.
# Leaving it empty made cycle-status.yaml record `exit_reason: zero-progress`
# alongside `detector_fired: ''`, which reads as "no detector fired".
# Recurrence is None rather than a stale number: this exit happens before the
# scan, so the previous cycle's value would be a number this exit never used.
if [ "$ZERO_PROGRESS" = "true" ]; then DETECTOR_FIRED="zero-progress"; STALL_RECURRENCE=None; EXIT_REASON="zero-progress"; break; fi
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

Call `mcp__ai-workflow-tools__code_review_pattern_scan` with `gh pr diff $PR_NUMBER`. Store result as `PATTERN_SCAN_RAW`. Use a fresh result from this head only. Require
`NO ISSUES FOUND` alone or one or more Step 4 `ISSUE:` blocks with single-line fields,
including origin, file and outcome. From cycle 3 include `defect_class: <class>` on
each `ISSUE:` block. Keep the class spelling exact. Flat blocks must start with severity. An unavailable
or malformed scan leaves the previous blockers in place. Recover the scan before resuming.

```bash
parse_approach_check_record() {
  local record
  record=$(node -e '
    const fields = new Map();
    for (const line of process.argv[1].split("\n")) {
      const split = line.indexOf(": ");
      const key = line.slice(0, split), value = line.slice(split + 2);
      if (split < 0 || fields.has(key) || !value.trim() ||
          /[\u0000-\u001f\u007f\u0085\u2028\u2029]/.test(value)) process.exit(1);
      fields.set(key, value);
    }
    const cycle = fields.get("APPROACH_CYCLE"), verdict = fields.get("APPROACH_CHECK");
    const name = fields.get("APPROACH_CLASS"), evidence = fields.get("APPROACH_EVIDENCE");
    if (fields.size !== 4 || !/^[1-9][0-9]*$/.test(cycle) || !Number.isSafeInteger(Number(cycle)) ||
        !["sound", "whack-a-mole-reframe"].includes(verdict) || !name || !evidence) process.exit(1);
    console.log([cycle, verdict, name, evidence].join("\t"));
  ' -- "${APPROACH_CHECK_RAW:-}") || return 1
  IFS=$'\t' read -r APPROACH_CYCLE APPROACH_CHECK APPROACH_CLASS APPROACH_EVIDENCE <<< "$record"
}
CURRENT_ISSUES_JSON=$(PATTERN_SCAN_RAW="${PATTERN_SCAN_RAW:-}" python3 - <<'PY_SCAN'
import os, json, re
text = os.environ["PATTERN_SCAN_RAW"].replace("\r\n", "\n").lstrip()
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
        # Preserve class identity and controls for L1. Only the separator space is syntax.
        issue[key] = value.removeprefix(" ") if key == "defect_class" else value.strip()
    if not all(issue.get(k) for k in ("severity", "origin", "file", "outcome", "location", "description")):
        raise SystemExit(1)
    issues.append(issue)
print(json.dumps(issues))
PY_SCAN
) || { EXIT_REASON="tool-unavailable"; break; }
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
DISPOSITION=$(disposition_json "$CURRENT_ISSUES_JSON" "$ALLOWLIST_JSON" "${PENDING_ISSUES_JSON:-[]}" "${FOLLOW_UPS_JSON:-[]}") || { EXIT_REASON="tool-unavailable"; break; }
BLOCKING_ISSUES_JSON=$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])['blocking']))" "$DISPOSITION")
FOLLOW_UPS_JSON=$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])['follow_ups']))" "$DISPOSITION")
# A malformed assessment blocks dispatch without rolling back a valid scan.
SURVIVING_ISSUES_JSON="$BLOCKING_ISSUES_JSON"
if (( CYCLE >= 3 )) && [ "$BLOCKING_ISSUES_JSON" != "[]" ]; then
  parse_approach_check_record || { EXIT_REASON="tool-unavailable"; break; }
fi
unset APPROACH_CHECK_RAW
```

**The gate clears on ZERO BLOCKING findings, not on zero findings.** When no blocking finding
remains, the loop does **not** start another round: it records the follow-ups, and the agent files
each one as an owned issue — naming its number in the PR comment — before the exit is honoured (`land`
under SKILL.md §"Progress checkpoints"). A follow-up is *deferred*, never
*dropped*: it is carried into the PR comment and `cycle-status.yaml` either way.

If `BLOCKING_ISSUES_JSON` is an empty array → set **`LANDED=1`** first, then
`EXIT_REASON="clean"` when `FOLLOW_UPS_JSON` is also empty, else `EXIT_REASON="proportional-capped"`
(the **landing** form, `blocking=0`), break. `LANDED=1` is what makes that exit a landing: the
prefix table keys on it, so an unrun scan can never be read as one.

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
")
export __RESULT="$RESULT"
ISSUES_PER_CYCLE_JSON=$(python3 -c "import json,os; print(json.dumps(json.loads(os.environ['__RESULT'])['all']))")
BLOCKING_PER_CYCLE_JSON=$(python3 -c "import json,os; print(json.dumps(json.loads(os.environ['__RESULT'])['blocking']))")
unset __IPC __BPC __CUR __BLC __RESULT
```

Fingerprint stall detection (all multi-field JSON via `os.environ` — avoids bash double-quote injection):

```bash
export __CURR_ISSUES="$BLOCKING_ISSUES_JSON"
export __PREV_FPS="$PREV_FINGERPRINTS_JSON"
export __STALL_THRESHOLD="$STALL_THRESHOLD"
STALL_RESULT=$(python3 -c "
import os, json, hashlib
current_issues = json.loads(os.environ['__CURR_ISSUES'])
prev_fps = set(json.loads(os.environ['__PREV_FPS']))
current_fps = set()
for issue in current_issues:
    # Fingerprint = the defect's STABLE IDENTITY, not its wording. Hashing
    # description plus suggestion made recurrence depend on how a fresh,
    # memoryless reviewer happened to phrase things: the same defect re-described
    # in new words hashed differently, so recurrence read as zero on a cycle
    # where nothing had been fixed. That is the most common real stall, and it
    # made the primary detector blind to it. location plus severity identifies
    # the defect; the prose is the part the LLM varies.
    raw = issue.get('location','') + ':' + issue.get('severity','')
    current_fps.add(hashlib.sha256(raw.encode()).hexdigest())
# Recurrence = the fraction of LAST cycle's issues that came back. This is the
# stall signal, and the denominator is deliberately len(prev_fps) -- did the
# issues we already had survive? A symmetric denominator (max of the two sets)
# is WRONG here: it made the strongest stall signal score lowest. With all 10
# prior issues recurring plus 5 new ones, symmetric recall = 10/15 = 0.67 < 0.8
# which reads as no stall, even though literally nothing was resolved.
# NOTE: this comment lives INSIDE a double-quoted shell string -- never use a
# double quote or a backtick here; both break the invocation silently.
recurrence = (len(current_fps & prev_fps) / len(prev_fps)) if prev_fps else 0.0
# New issues this cycle -- a diagnostic count carried in the audit record.
new_count = len(current_fps - prev_fps)
thr = float(os.environ.get('__STALL_THRESHOLD') or 0.8)
print(json.dumps({'recurrence': recurrence, 'new_count': new_count, 'threshold': thr, 'fingerprints': sorted(current_fps)}))
")
unset __CURR_ISSUES __PREV_FPS __STALL_THRESHOLD

export __STALL_RESULT="$STALL_RESULT"
STALL_RECURRENCE=$(python3 -c "import json,os; print(json.loads(os.environ['__STALL_RESULT'])['recurrence'])")
STALL_NEW_COUNT=$(python3 -c "import json,os; print(json.loads(os.environ['__STALL_RESULT'])['new_count'])")
PREV_FINGERPRINTS_JSON=$(python3 -c "import json,os; print(json.dumps(json.loads(os.environ['__STALL_RESULT'])['fingerprints']))")
unset __STALL_RESULT

# Honest-stuck input: **blocking** count non-decreasing for 3 consecutive cycles.
# The count test is computed BEFORE any detector breaks — see classification
# below — so a cycle can be labelled by BOTH signals rather than whichever
# branch happened to run first.
# #1537: the input is the BLOCKING count, not the total. A loop whose total stays
# flat because each round files another non-blocking follow-up is converging, and
# reading that as `honest-stuck` is how a P3 treadmill got escalated as a stall.
export __HONEST_ISSUES="$BLOCKING_PER_CYCLE_JSON"
HONEST_STUCK=$(python3 -c "
import os, json
issues_lst = json.loads(os.environ['__HONEST_ISSUES'])
if len(issues_lst) < 3:
    print('false')
else:
    last3 = issues_lst[-3:]
    non_decreasing = all(last3[i] <= last3[i+1] for i in range(2))
    print('true' if non_decreasing else 'false')
")
unset __HONEST_ISSUES

# ── Classification ───────────────────────────────────────────────────────────
# TWO INDEPENDENT stall signals. Either one is sufficient to fire.
#
#   (1) recurrence >= threshold   -- the same issues came back
#   (2) count non-decreasing 3x   -- the loop is not shrinking, whatever the cause
#
# (2) is deliberately NOT gated on (1). Gating honest-stuck behind recurrence was
# itself a regression: a loop that churns one-for-one (every issue fixed, a new
# one appearing in its place) has LOW recurrence but is not converging, and the
# recurrence gate left it undiagnosed — it fell through to the cycle cap.
#
# Label: honest-stuck when the count is not shrinking; otherwise fingerprint-stall
# (the narrower, more specific finding). Precedence exists only for the LABEL —
# both signals fire, so no non-convergent cycle is left undiagnosed.
export __RECURRENCE="$STALL_RECURRENCE"
export __NEW_COUNT="$STALL_NEW_COUNT"
export __HONEST="$HONEST_STUCK"
export __STALL_THRESHOLD="$STALL_THRESHOLD"
DETECTOR_FIRED=$(python3 -c "
import os
recurrence = float(os.environ['__RECURRENCE'] or 0)
new_count = int(os.environ['__NEW_COUNT'] or 0)
honest = os.environ['__HONEST'] == 'true'
thr = float(os.environ.get('__STALL_THRESHOLD') or 0.8)
if recurrence >= thr or honest:
    print('honest-stuck' if honest else 'fingerprint-stall')
else:
    print('')
")
unset __RECURRENCE __NEW_COUNT __HONEST __STALL_THRESHOLD
if [ -n "$DETECTOR_FIRED" ]; then EXIT_REASON="$DETECTOR_FIRED"; break; fi
```

### L7 — Update surviving issues

Record the source, decision, and observed behavior change in one cycle-log line.
Set `PROGRESS_EVIDENCE` only for a verified improvement (e.g. a reproducer now passes).
A commit, shorter commentary, or a smaller finding count alone is insufficient.

```bash
ACTIONABLE=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["actionable"])' "$DISPOSITION" | tr '[:upper:]' '[:lower:]')
if git -C "$WORKTREE_PATH" diff --quiet "$BEFORE_FIX" HEAD; then
  unset PROGRESS_EVIDENCE
elif [ "$?" -ne 1 ]; then
  EXIT_REASON="git-error"; break
fi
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
if ! updated=$(cycle_status checkpoint); then
  EXIT_REASON="tool-unavailable"; break
fi
CHECKPOINTS_JSON="$updated"
```

(Loop back to L1)

## Post-loop — cleanup and telemetry

```bash
git worktree remove "$WORKTREE_PATH" --force 2>/dev/null || true
# No `git worktree prune` here. It deregisters EVERY record whose directory is
# not stat-able at that instant (unmounted volume, permission blip, stale mount),
# so it destroys unrelated sibling checkouts while their files stay on disk
# (#1141). `git worktree remove --force` already dropped this one's record.

FIXER_ISSUES_AFTER=$(echo "$SURVIVING_ISSUES_JSON" | python3 -c "import sys,json; print(len(json.load(sys.stdin)))" 2>/dev/null || echo "0")

python3 -c "
import json
from datetime import datetime, timezone
er = '$EXIT_REASON'
entry = {
  'ts': datetime.now(timezone.utc).isoformat(),
  'skill': 'code-review', 'version': '1.8.0',
  'pr_number': ${PR_NUMBER:-0},
  'fix_loop_enabled': '$FIXER_ENABLED' == 'true',
  'fix_loop_cycles': ${ATTEMPT_BASE:-${CYCLE:-0}},
  'fix_loop_exit_reason': er or None,
  'fix_loop_issues_per_cycle': json.loads('${ISSUES_PER_CYCLE_JSON:-[]}'),
  'fix_loop_files_changed_per_cycle': json.loads('${FILES_CHANGED_PER_CYCLE_JSON:-[]}')
}
print(json.dumps(entry, ensure_ascii=False))
" >> operations/logs/code-review-fix-loop.jsonl || echo 'warn: fix-loop JSONL not appended (see stderr above)' >&2
```

Log dir: `operations/logs/` (NOT `operations/ai-workflow-tools/logs/`). The file is created on first run — do not pre-create it.

**Cycle-status YAML**. A failed load must never overwrite the evidence needed to recover.

```bash
# L1 reserves a number. An abort before the fixer returns spends no repair.
if [ -n "${ATTEMPT_BASE:-}" ]; then CYCLE=$ATTEMPT_BASE; fi
if [ "$STATUS_READY" = true ] && ! cycle_status exit; then
  EXIT_REASON="tool-unavailable"; LANDED=0
fi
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
