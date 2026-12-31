> **Source:** Canonical copy at `skills/code-review/references/fixer-loop.md`.

# Fixer Loop — Reference

Review reconciliation and repair dispatch for Step 6 of the main `code-review` skill.

## Precondition

Step 6 always reconciles saved blockers in Initialize and L0. Use `[]` for an empty
fresh review. An active controller already ran initialization and reconciles its
nested scans at L6.1. Only enter L1–L7 for a full review with `FIXER_ENABLED == true`
and unresolved actionable blockers or an interrupted push or scan. Reopen the PR
branch at the recorded fix commit for either interrupted phase. Skip worktree
creation and removal when repair is disabled or no work remains. In that case
set WORKTREE_PATH to the existing checkout of the reviewed PR head for L0.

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
prior = json.loads(sys.argv[3]) if len(sys.argv) > 3 else []
if len(sys.argv) > 5 and sys.argv[5] in ('awaiting-push', 'awaiting-scan'):
    # Keep the reviewed partition intact until L6. Append only additional reports.
    for old in prior:
        if old in blocking:
            blocking.remove(old)
    blocking = prior + blocking
    prior = []
for old in prior:
    if not any(all(old.get(k) == f.get(k) for k in ('file', 'location', 'outcome'))
               and (not old.get('defect_class') or old.get('defect_class') == f.get('defect_class'))
               for f in blocking):
        blocking.append(old)
        actionable = False
for old in json.loads(sys.argv[4]) if len(sys.argv) > 4 else []:
    if old not in follow_ups:
        follow_ups.append(old)
print(json.dumps({'blocking': blocking, 'follow_ups': follow_ups, 'actionable': actionable and bool(blocking)}))
" "$1" "$2" "${3:-[]}" "${4:-[]}" "${5:-}"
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
Supply the fresh reviewer record here as `APPROACH_CHECK_RAW` or the four individual
review fields. Supply either zero or all four individual fields, even with a raw
record. When both forms are present they must match exactly.
A changed record needs fresh matching diagnosis fields before L1. L0 binds
the proof to the live commit and the full set of surviving blockers. Supply
new research and verified progress when either changes, even within the
initial budget. From cycle three also supply the joint proof.
If a scan completed without an L7 checkpoint, supply the reviewed cycle's full
research, verified progress, reviewer and diagnosis fields before Initialize.
To correct rejected evidence, resubmit the full research and progress record for
the same cycle, including a positive `CYCLE_FILE_COUNT`. The completed scan
must also show changes and remains authoritative for the recorded count.
The old summary lacks proof of file changes. Keep its multiline checkpoints as
history only. If the old writer stopped partway through a cycle, recover missing
counts from the recorded scan and Git evidence before retrying. Never pad the
arrays or discard a cycle. After Initialize, set the verified `CYCLE_FILE_COUNT`,
`RESEARCH_CYCLE`, source, direction and progress for that completed cycle and
supply both halves of the joint proof from cycle three. Research and progress may contain LF in cycles 1–2. From
cycle three use single-line values for every field.

```bash
# An omitted mode defaults to new. An explicitly empty mode is invalid.
LOOP_MODE="${LOOP_MODE-new}"
CYCLE_STATUS_PATH="${CYCLE_STATUS_PATH:-operations/logs/cycle-status-pr-${PR_NUMBER}.yaml}"
REVIEW_FIELDS=(APPROACH_CYCLE APPROACH_CHECK APPROACH_CLASS APPROACH_EVIDENCE)
JOINT_FIELDS=(
  "${REVIEW_FIELDS[@]}"
  DIAGNOSIS_CYCLE DIAGNOSIS_CLASS DIAGNOSIS_CAUSE DIAGNOSIS_SOURCE DIAGNOSIS_ALTERNATIVE
  DIAGNOSIS_ACTION DIAGNOSIS_REASON DIAGNOSIS_TARGET DIAGNOSIS_STOPPING_INVARIANT
  APPROACH_REFUTATION APPROACH_REFUTATION_EVIDENCE
)
PROOF_FIELDS=(RESEARCH_CYCLE RESEARCH_SOURCE RESEARCH_DIRECTION PROGRESS_EVIDENCE CYCLE_FILE_COUNT "${JOINT_FIELDS[@]}")
unset CYCLE LOOP_CYCLES ATTEMPT_BASE ATTEMPT_HEAD CYCLE_PHASE RESERVED_FROM JOURNAL_REVISION
CHECKPOINT_VALID=0
REQUIRE_FRESH_PROOF=0
LANDED=0
BLOCKING_ISSUES_JSON='[]'
STALL_NEW_COUNT=0
STALL_THRESHOLD="${STALL_THRESHOLD:-0.8}"
STATUS_READY=false

# L1 and interrupted attempts check the same joint proof.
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
  if [[ -v APPROACH_CHECK_RAW ]] || (( supplied_count )); then
    if ! (( supplied_count == 0 || supplied_count == 4 )) || ! parse_approach_check_record; then
      unset "${JOINT_FIELDS[@]}"
      APPROACH_CHECK=invalid
    fi
  fi
  unset APPROACH_CHECK_RAW
}

verify_heads() {
  local worktree live
  worktree=$(git -C "$WORKTREE_PATH" rev-parse HEAD) || return 1
  [[ "$worktree" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || return 1
  [ "$worktree" = "${1:-$worktree}" ] || return 1
  if [ "${2:-}" != local-only ]; then
    live=$(gh pr view "$PR_NUMBER" --json headRefOid --jq '.headRefOid') || return 1
    [ "$worktree" = "$live" ] || return 1
  fi
  CURRENT_HEAD=$worktree
}

# The local recovery journal cycle-status-pr-<N>.yaml checks cross-field integrity against
# HEAD, git diff and the live PR headRefOid, but unkeyed digests cannot detect a whole-file rewrite.
cycle_status() (
  export JOINT_VALIDATOR PR_NUMBER CYCLE_STATUS_PATH LOOP_MODE CYCLE LOOP_CYCLES CHECKPOINTS_JSON
  export ISSUES_PER_CYCLE_JSON BLOCKING_PER_CYCLE_JSON FILES_CHANGED_PER_CYCLE_JSON
  export PREV_FINGERPRINTS_JSON FOLLOW_UPS_JSON RISK_CLASS LANDED EXIT_REASON
  export CYCLE_PHASE ATTEMPT_BASE ATTEMPT_HEAD DISPATCH_ISSUES_JSON PENDING_ISSUES_JSON STALL_THRESHOLD
  export JOURNAL_REVISION
  export LEGACY_HISTORY LEGACY_CHECKPOINTS_JSON COMPLETED_FILE_COUNT CURRENT_HEAD FRESH_PROOF_JSON
  export DETECTOR_FIRED STALL_RECURRENCE SURVIVING_ISSUES_JSON "${PROOF_FIELDS[@]}"
  CYCLE_CAP="${BOUND:-${CLASS_BOUND:-0}}" python3 - "$1" "${PROOF_FIELDS[@]}" <<'PY_STATUS'
import fcntl, hashlib, json, os, re, subprocess, sys, tempfile, yaml
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path

op, *proof = sys.argv[1:]
env = os.environ
path = Path(env["CYCLE_STATUS_PATH"])
summary = Path("operations/logs/cycle-status.yaml")
mode = env["LOOP_MODE"]
pr = int(env["PR_NUMBER"])
counts = ["issues_per_cycle", "blocking_per_cycle", "files_changed_per_cycle"]
arrays = counts + ["prev_fingerprints", "follow_ups", "checkpoints"]
pending = ("awaiting-push", "awaiting-scan")
ATTEMPT_KEYS = ("attempt_base", "attempt_head", "attempt_file_count", "dispatched_issues",
                "pending_issues", "dispatched_digest", "pending_digest", "research_source", "research_direction")
BASE_KEYS = {*arrays, "pr_number", "cycles", "loop_cycles", "completed_cycles", "cycle_phase",
             "stall_threshold", "surviving_issues", "landed", "exit_reason", "risk_class", "cycle_cap",
             "detector_fired", "fingerprint_recurrence_last_cycle", "cycle_file_count", "skill", "ts",
             "legacy_history", "legacy_checkpoints"}
detectors = ("honest-stuck", "fingerprint-stall", "zero-progress")
research = ("RESEARCH_SOURCE", "RESEARCH_DIRECTION", "PROGRESS_EVIDENCE")

def require(condition):
    if not condition:
        raise SystemExit("Invalid review handoff")

def number(n):
    return type(n) is int and 0 <= n < 2**53

def safe(key, value, cycle):
    if not isinstance(value, str):
        return False
    if cycle < 3 and key in research:
        value = value.replace("\n", "")
    return not re.search(r"[\x00-\x1f\x7f-\x9f\u2028\u2029]", value)

def classify(blocking, recurrence, threshold):
    require(type(threshold) in (int, float) and 0 < threshold <= 1)
    if len(blocking) >= 3 and blocking[-3] <= blocking[-2] <= blocking[-1]:
        return "honest-stuck"
    if recurrence is not None and recurrence >= threshold:
        return "fingerprint-stall"
    return ""

if op == "detect":
    print(classify(json.loads(env["BLOCKING_PER_CYCLE_JSON"]), float(env["STALL_RECURRENCE"]), float(env["STALL_THRESHOLD"])))
    raise SystemExit

class UniqueLoader(yaml.SafeLoader):
    def construct_mapping(self, node, deep=False):
        result = super().construct_mapping(node, deep)
        require(len(result) == len(node.value))
        return result

def read(file):
    require(not file.is_symlink())
    try:
        with file.open() as stream:
            state = yaml.load(stream, Loader=UniqueLoader)
    except FileNotFoundError:
        return None
    require(isinstance(state, dict) and number(state.get("pr_number")) and state["pr_number"] > 0)
    require(type(state.get("landed")) is bool)
    return state

def atomic_write(file, state):
    file.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=file.parent, delete=False) as stream:
        # L1 serializes findings in insertion order. Preserve it for byte-identical retries.
        yaml.safe_dump(state, stream, sort_keys=False)
    os.replace(stream.name, file)

def scoped(owner):
    return summary.with_name(f"cycle-status-pr-{owner}.yaml")

def sha(value):
    return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", value)

def canonical(issues):
    # Stall fingerprints deliberately ignore wording. Authorization cannot.
    keys = ("severity", "origin", "file", "outcome", "location", "description", "suggestion", "defect_class")
    rows = [{k: item.get(k) for k in keys} for item in issues]
    return json.dumps(sorted(rows, key=json.dumps), sort_keys=True, separators=(",", ":"))

def canonical_digest(issues):
    return hashlib.sha256(canonical(issues).encode()).hexdigest()

def binding():
    return dict(head_sha=env["CURRENT_HEAD"], findings_digest=canonical_digest(state["surviving_issues"]))

def legacy_row(row):
    return isinstance(row["cycle"], str) and set(row) <= {
        "cycle", "research_source", "research_direction", "progress_evidence",
        "diagnosis_cycle", "diagnosis_cause", "diagnosis_action", "diagnosis_reason",
    }

def complete_history(state):
    n = state["cycles"]
    return n == state["loop_cycles"] and all(len(state[k]) == n for k in counts)

def validate_phase(state, last):
    phase, n = state["cycle_phase"], state["cycles"]
    survivors = state["surviving_issues"]
    require(set(state) <= BASE_KEYS.union(ATTEMPT_KEYS))
    if phase not in pending:
        require(all(k not in state for k in ATTEMPT_KEYS))
        if phase == "checkpointed":
            require(n > 0 and last == n)
            require(not state["landed"] and survivors and
                    state["checkpoints"][-1]["findings_digest"] == canonical_digest(survivors))
        else:
            require(not last or last < n)
        return

    require(not state["landed"] and survivors and all(k in state for k in ATTEMPT_KEYS))
    require(sha(state["attempt_base"]) and sha(state["attempt_head"]) and number(state["attempt_file_count"]))
    if state["attempt_base"] == state["attempt_head"]:
        require(state["attempt_file_count"] == 0)
    for k in research[:2]:
        value = state[k.lower()]
        require(safe(k, value, n + 1) and value.strip())
    sent, held = state["dispatched_issues"], state["pending_issues"]
    require(isinstance(sent, list) and sent and isinstance(held, list))
    require(all(isinstance(f, dict) for f in sent + held))
    require(state["dispatched_digest"] == canonical_digest(sent))
    require(state["pending_digest"] == canonical_digest(held))
    # Sorted rows preserve multiplicity, including identical reports.
    require(canonical(sent + held) == canonical(survivors))
    dispatch = json.dumps(sent)
    if n >= 3:
        require(last == n)
        row = state["checkpoints"][-1]
        assessed = row.get("approach_class")
        require(isinstance(assessed, str) and assessed.strip())
        # Exact cover puts every other class in held.
        require(all(f.get("defect_class") == assessed for f in sent))
        # Recheck the completed repair in isolation from the attempt's new research.
        require(row.get("research_cycle") == str(n) and state["cycle_file_count"] > 0)
        evidence = {k: row[k.lower()] for k in proof if row.get(k.lower()) is not None}
        # From cycle three L1 uses the joint validator's JSON.stringify, including its escaping.
        checked = subprocess.run(["node", "-e", env["JOINT_VALIDATOR"], "--", str(n), dispatch],
                                 env={"PATH": env["PATH"], **evidence}, stdout=subprocess.PIPE, text=True)
        require(checked.returncode == 0)
        dispatch = checked.stdout.split("\t", 1)[0]
    if last and last == n:
        require(state["checkpoints"][-1]["head_sha"] == state["attempt_base"])
        # Re-entry may append Step 4 findings, never erase a reviewed blocker
        # from both halves of the accounting. Early repairs dispatched all.
        digest = state["checkpoints"][-1]["findings_digest"]
        sizes = range(len(held), -1, -1) if n >= 3 else (0,)
        require(any(canonical_digest(sent + held[:i]) == digest for i in sizes))
    return dispatch

def validate(state):
    n = state["cycles"]
    legacy = state.get("legacy_history", False)
    require(type(legacy) is bool and number(n) and number(state["loop_cycles"]))
    if legacy:
        require(state["loop_cycles"] <= n and state["cycle_file_count"] == 0)
        require(state["cycle_phase"] not in pending and not set(state).intersection(ATTEMPT_KEYS))
    else:
        require(number(state.get("completed_cycles")) and n == state["completed_cycles"])
    require(number(state["cycle_cap"]) and number(state["cycle_file_count"]))
    require(state["risk_class"] in ("low", "low-medium", "medium-high", "high", "unresolved"))
    phase = state["cycle_phase"]
    require(phase in ("idle", "checkpointed", *pending))
    reason = state["exit_reason"]
    require(reason in (*detectors, "", "clean", "convergence", "cycle-cap", "proportional-capped",
                       "adversarial-capped", "no-loop-budget", "tool-unavailable", "pr-closed", "git-error", "push-failed"))
    require(state["detector_fired"] in ("", *detectors))
    recurrence = state["fingerprint_recurrence_last_cycle"]
    require(recurrence is None or type(recurrence) in (int, float) and 0 <= recurrence <= 1)
    require(all(isinstance(state[k], list) for k in arrays))
    require(all(all(map(number, state[k])) for k in counts))
    if legacy:
        require(all(len(state[k]) <= n for k in counts))
    else:
        require(complete_history(state))
    require(all(isinstance(f, str) for f in state["prev_fingerprints"]))
    require(all(isinstance(f, dict) for f in state["follow_ups"]))
    survivors = state["surviving_issues"]
    require(isinstance(survivors, list) and all(isinstance(f, dict) for f in survivors))
    if state["landed"]:
        require(not survivors and reason in ("clean", "proportional-capped"))
    else:
        require(reason != "clean" and (not n or survivors or state.get("legacy_history")))
    last = 0
    for row in state["checkpoints"]:
        require(isinstance(row, dict))
        cycle = row["cycle"]
        if isinstance(cycle, str) and re.fullmatch("[1-9][0-9]*", cycle):
            cycle = int(cycle)
        require(number(cycle) and last < cycle <= n)
        last = cycle
        if legacy:
            require(legacy_row(row))
        else:
            require(set(row) <= {"cycle", "head_sha", "findings_digest", *(k.lower() for k in proof)})
            require(sha(row.get("head_sha")))
            digest = row.get("findings_digest")
            require(isinstance(digest, str) and re.fullmatch("[0-9a-f]{64}", digest))
        for key in proof:
            v = row.get(key.lower())
            require(v is None or isinstance(v, str) and (legacy or safe(key, v, cycle)))
    dispatch = None
    if not legacy:
        dispatch = validate_phase(state, last)
        require(state["cycle_file_count"] == (state["files_changed_per_cycle"][-1] if n else 0))
    if last and last == n:
        count = state["cycle_file_count"]
        recorded = state["checkpoints"][-1].get("cycle_file_count")
        if recorded is None:
            require(count == 0)
        else:
            require(recorded == str(count))
            changed = state["files_changed_per_cycle"]
            require(not changed or changed[-1] == count)
    json.dumps(state, allow_nan=False)
    return dispatch

def emit(key, value):
    # Record separator is forbidden in proof and escaped by JSON in arrays.
    print(key + "=" + str(value).replace("\n", "\x1e"))

def revision(record):
    return hashlib.sha256(json.dumps(record, sort_keys=True).encode()).hexdigest()

def persist():
    validate(state)
    path.parent.mkdir(parents=True, exist_ok=True)
    lock = os.open(path.parent, os.O_RDONLY)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX)
        old = read(path)
        # Another retry may have saved blockers or completed its scan in any phase.
        require(revision(old) == env["JOURNAL_REVISION"])
        require(old is None or old["landed"] or old["pr_number"] == pr)
        if (old and old.get("cycle_phase") in pending and state["cycle_phase"] in pending and
                all(old.get(k) == state[k] for k in ("pr_number", "attempt_base", "attempt_head"))):
            validate(old)
            require(state["dispatched_digest"] == old["dispatched_digest"])
            # Compare under the lock so a stale retry cannot drop even a duplicate report.
            before = Counter(canonical([f]) for f in old["pending_issues"])
            after = Counter(canonical([f]) for f in state["pending_issues"])
            require(not (before - after))
        atomic_write(path, state)
        env["JOURNAL_REVISION"] = revision(state)
    finally:
        os.close(lock)
    if op == "exit" and path != summary:
        summary.parent.mkdir(parents=True, exist_ok=True)
        lock = os.open(summary.parent, os.O_RDONLY)
        try:
            fcntl.flock(lock, fcntl.LOCK_EX)
            # Preserve a legacy PR's only copy before replacing the latest-exit summary.
            old = read(summary)
            if old and not old["landed"] and not scoped(old["pr_number"]).exists():
                atomic_write(scoped(old["pr_number"]), old)
            atomic_write(summary, state)
        finally:
            os.close(lock)

require(mode in ("new", "resume") and pr > 0)
threshold = float(env["STALL_THRESHOLD"])
if op == "load":
    state = read(path)
    emit("JOURNAL_REVISION", revision(state))
    fallback = state is None and path == scoped(pr)
    if fallback:
        state = read(summary)
    if state is None:
        require(mode == "new" and not path.is_symlink())
    else:
        if "surviving_issues" not in state and "cycle_file_count" not in state:
            # Only the original summary predates the controller fields.
            require(not set(state).intersection({"completed_cycles", "cycle_phase", "legacy_history", "attempt_head"}))
            state.update(legacy_history=True, surviving_issues=[], cycle_file_count=0, prev_fingerprints=[],
                         cycle_phase="checkpointed" if state["checkpoints"] else "idle")
        dispatch = validate(state)
        if mode == "resume":
            require(state["pr_number"] == pr)
        elif state["landed"]:
            require(not state.get("surviving_issues") and state["exit_reason"] in ("clean", "proportional-capped"))
            state = None
        elif state["pr_number"] != pr:
            require(fallback)
            state = None
    if state is None:
        state = dict(cycles=0, loop_cycles=0, cycle_phase="idle", surviving_issues=[], detector_fired="",
                     fingerprint_recurrence_last_cycle=0, **{key: [] for key in arrays})
    n, phase = state["cycles"], state["cycle_phase"]
    recurrence = state["fingerprint_recurrence_last_cycle"]
    detector = classify(state["blocking_per_cycle"], recurrence, state.get("stall_threshold", threshold))
    if state["files_changed_per_cycle"][-2:] == [0, 0]:
        detector = "zero-progress"
    reason = state.get("exit_reason", "")
    stop = detector or state["detector_fired"] or (reason if reason in (*detectors, "convergence") else "")
    # A legacy prefix must be writable as native history before the fixer can edit.
    if state.get("legacy_history") and not complete_history(state):
        stop = stop or "tool-unavailable"
    # Reviewer input is optional before cycle three, but cannot be contradictory.
    if n < 3 and phase not in pending and env.get("APPROACH_CHECK") == "invalid":
        stop = stop or "tool-unavailable"
    emit("LEGACY_CHECKPOINTS_JSON", json.dumps(state.get("legacy_checkpoints", [])))
    if phase in pending:
        emit("DISPATCH_ISSUES_JSON", dispatch)
        emit("ATTEMPT_BASE", state["attempt_base"])
        emit("ATTEMPT_HEAD", state["attempt_head"])
        emit("CYCLE_FILE_COUNT", state["attempt_file_count"])
        emit("RESEARCH_CYCLE", n + 1)
        for key in research[:2]:
            emit(key, state[key.lower()])
    elif n and not stop:
        # Hold caller input apart from saved history until L0 has reconciled blockers.
        emit("FRESH_PROOF_JSON", json.dumps({k: env[k] for k in proof if k in env}))
        if state.get("legacy_history"):
            emit("CYCLE_FILE_COUNT", 0)
    emit("PENDING_ISSUES_JSON", json.dumps(state["pending_issues"] if phase in pending else state["surviving_issues"]))
    emit("CYCLE", n)
    emit("LOOP_CYCLES", state["loop_cycles"])
    emit("CYCLE_PHASE", phase)
    emit("LEGACY_HISTORY", int(bool(state.get("legacy_history"))))
    emit("COMPLETED_FILE_COUNT", state.get("cycle_file_count", 0))
    for key in arrays:
        emit(key.upper() + "_JSON", json.dumps(state[key]))
    emit("DETECTOR_FIRED", stop if stop in detectors else "")
    emit("STOP_REASON", stop)
    emit("STALL_RECURRENCE", recurrence)
    emit("STALL_THRESHOLD", state.get("stall_threshold", threshold))
    raise SystemExit

state = {key: json.loads(env[key.upper() + "_JSON"]) for key in arrays}
phase = env["CYCLE_PHASE"]
completed = int(env["LOOP_CYCLES"])
state.update(pr_number=pr, cycles=int(env["CYCLE"]), loop_cycles=completed, completed_cycles=completed,
             cycle_phase=phase, stall_threshold=threshold,
             surviving_issues=json.loads(env["SURVIVING_ISSUES_JSON"]),
             landed=env["LANDED"] == "1", exit_reason=env["EXIT_REASON"], risk_class=env["RISK_CLASS"],
             cycle_cap=int(env["CYCLE_CAP"]), detector_fired=env["DETECTOR_FIRED"],
             fingerprint_recurrence_last_cycle=None if env["STALL_RECURRENCE"] == "None" else float(env["STALL_RECURRENCE"]),
             cycle_file_count=int(env.get("CYCLE_FILE_COUNT", env["COMPLETED_FILE_COUNT"])), skill="code-review",
             ts=datetime.now(timezone.utc).isoformat())
if env.get("LEGACY_CHECKPOINTS_JSON", "[]") != "[]":
    state["legacy_checkpoints"] = json.loads(env["LEGACY_CHECKPOINTS_JSON"])
if env["LEGACY_HISTORY"] == "1" and phase not in pending:
    state["legacy_history"] = True
    state["cycle_file_count"] = 0
if phase in pending:
    state.update(cycles=completed, attempt_base=env["ATTEMPT_BASE"], attempt_head=env["ATTEMPT_HEAD"],
                 dispatched_issues=json.loads(env["DISPATCH_ISSUES_JSON"]),
                 pending_issues=json.loads(env["PENDING_ISSUES_JSON"]), attempt_file_count=state["cycle_file_count"],
                 cycle_file_count=int(env["COMPLETED_FILE_COUNT"]), research_source=env["RESEARCH_SOURCE"],
                 research_direction=env["RESEARCH_DIRECTION"])
    state["dispatched_digest"] = canonical_digest(state["dispatched_issues"])
    state["pending_digest"] = canonical_digest(state["pending_issues"])

if op == "authorize":
    n = state["cycles"]
    history = state["checkpoints"]
    current = bool(history) and int(history[-1]["cycle"]) == n
    row = history[-1] if current else {"cycle": n}
    identity = binding()
    legacy = state.get("legacy_history", False)
    matches = not legacy and current and all(row[k] == v for k, v in identity.items())
    emit("CHECKPOINT_VALID", int(matches))
    restored = {k: row.get(k.lower()) if matches else None for k in proof}
    fresh = json.loads(env["FRESH_PROOF_JSON"])
    groups = []
    if fresh.get("RESEARCH_CYCLE") == str(n):
        groups.append(("RESEARCH_CYCLE", *research))
    if n >= 3:
        joint = proof[proof.index("APPROACH_CYCLE"):]
        review = joint[:4]
        diagnosis = joint[4:]
        if any(k in fresh for k in review) and any(fresh.get(k) != restored[k] for k in review):
            groups.append(joint)
        elif any(k in fresh for k in diagnosis):
            groups.append(diagnosis)
    for keys in groups:
        valid = all(safe(k, fresh[k], n) for k in keys if k in fresh)
        for k in keys:
            restored[k] = fresh.get(k) if valid else None
    if legacy:
        if fresh.get("CYCLE_FILE_COUNT") == str(state["files_changed_per_cycle"][-1]):
            restored["CYCLE_FILE_COUNT"] = fresh["CYCLE_FILE_COUNT"]
    elif matches or re.fullmatch("[1-9][0-9]*", fresh.get("CYCLE_FILE_COUNT", "")):
        # A fresh claim of progress cannot override the completed scan.
        restored["CYCLE_FILE_COUNT"] = str(state["cycle_file_count"])
    if matches and groups:
        # A conflicting reviewer record revokes the old verdict even on refusal.
        row.update({k.lower(): v for k, v in restored.items()})
        persist()
        emit("JOURNAL_REVISION", env["JOURNAL_REVISION"])
        emit("CHECKPOINTS_JSON", json.dumps(history))
    elif not legacy and current and not matches:
        # Keep the reconciled blockers on exit without attributing old proof to them.
        history.pop()
        emit("CYCLE_PHASE", "idle")
        emit("CHECKPOINTS_JSON", json.dumps(history))
    for key, value in restored.items():
        if value is not None:
            emit(key, value)
    raise SystemExit

if op != "replace":
    persist()
if op == "save":
    print(env["JOURNAL_REVISION"])
if op in ("checkpoint", "replace"):
    row = {key.lower(): env.get(key) for key in proof}
    state["cycle_phase"] = "checkpointed"
    state["checkpoints"].append(dict(cycle=state["cycles"], **binding(), **row))
    persist()
    emit("JOURNAL_REVISION", env["JOURNAL_REVISION"])
    emit("CHECKPOINTS_JSON", json.dumps(state["checkpoints"]))
PY_STATUS
)

apply_status() {
  local assignment value
  [ -n "$1" ] || return 0
  while IFS= read -r assignment; do
    value="${assignment#*=}"
    printf -v "${assignment%%=*}" '%s' "${value//$'\036'/$'\n'}"
  done <<< "$1"
}

save_replacement() {
  local updated
  if [ "$LEGACY_HISTORY" = 1 ]; then
    LEGACY_CHECKPOINTS_JSON=$CHECKPOINTS_JSON
    CHECKPOINTS_JSON='[]'
    LEGACY_HISTORY=0
  fi
  updated=$(CYCLE=$RESERVED_FROM cycle_status replace) || return 1
  apply_status "$updated"
  CYCLE_PHASE=checkpointed
  COMPLETED_FILE_COUNT=$CYCLE_FILE_COUNT
  REQUIRE_FRESH_PROOF=0
  CHECKPOINT_VALID=1
}

reconcile_review
unset FRESH_PROOF_JSON CURRENT_HEAD
if STATUS_VARS=$(cycle_status load); then
  unset "${PROOF_FIELDS[@]}"
  apply_status "$STATUS_VARS"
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
  if [[ "$CYCLE_PHASE" != awaiting-* ]] && ! verify_heads; then
    EXIT_REASON="git-error"; SKIP_LOOP=true; STATUS_READY=false
  fi
fi
if [ "$SKIP_LOOP" != "true" ]; then
  DISPOSITION=$(disposition_json "$SURVIVING_ISSUES_JSON" "$ALLOWLIST_JSON" "$PENDING_ISSUES_JSON" "$FOLLOW_UPS_JSON" "$CYCLE_PHASE")
  BLOCKING_ISSUES_JSON=$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])['blocking']))" "$DISPOSITION")
  FOLLOW_UPS_JSON=$(python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])['follow_ups']))" "$DISPOSITION")
  ACTIONABLE=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["actionable"])' "$DISPOSITION" | tr '[:upper:]' '[:lower:]')
  SURVIVING_ISSUES_JSON="$BLOCKING_ISSUES_JSON"
  if [[ "$CYCLE_PHASE" = awaiting-* ]]; then
    # A retry never expands the original dispatch. Step 4 blockers await L6.
    PENDING_ISSUES_JSON="$BLOCKING_ISSUES_JSON"
    SURVIVING_ISSUES_JSON=$(python3 -c '
import json, sys
held, sent = map(json.loads, sys.argv[1:])
print(json.dumps(held + sent))
' "$PENDING_ISSUES_JSON" "$DISPATCH_ISSUES_JSON")
    if ! JOURNAL_REVISION=$(cycle_status save); then
      EXIT_REASON="tool-unavailable"; SKIP_LOOP=true; STATUS_READY=false
    fi
  elif [ "$BLOCKING_ISSUES_JSON" = "[]" ]; then
    # Nothing blocks. The round already happened (Step 4), so this IS a landing: no loop ran, and
    # none is owed. LANDED=1 keeps the prefix table honest about that.
    LANDED=1
    if [ "$FOLLOW_UPS_JSON" = "[]" ]; then EXIT_REASON="clean"; else EXIT_REASON="proportional-capped"; fi
    SKIP_LOOP=true
  elif (( CYCLE > 0 )); then
    if STATUS_VARS=$(cycle_status authorize); then
      apply_status "$STATUS_VARS"
      if [ "$CHECKPOINT_VALID" != 1 ]; then REQUIRE_FRESH_PROOF=1; fi
    else
      EXIT_REASON="tool-unavailable"; SKIP_LOOP=true; STATUS_READY=false
    fi
  fi
fi
```

## Loop (skip entirely if SKIP_LOOP=true)

For an interrupted attempt, skip L1 through L4 (including research and dispatch).
Enter L5 with the original commit in the worktree even if Step 4 has no findings.
Run L1 through L4 only inside this branch, closed at L5.

```bash
FRESH_ATTEMPT=0
if [[ "$CYCLE_PHASE" != awaiting-* ]]; then
```

### L1 — Exit conditions
```bash
RESERVED_FROM=$CYCLE
CYCLE=$((CYCLE + 1))
# Initial checkpoints from proportional-gates. Declared threats require earlier proof.
# adversarial-bound: cap=2
BOUND=$CLASS_BOUND
if [ "${ADVERSARIAL_BOUND:-0}" = "1" ] && [ "$BOUND" -gt 2 ]; then BOUND=2; fi
DISPATCH_ISSUES_JSON="$SURVIVING_ISSUES_JSON"
PENDING_ISSUES_JSON='[]'
joint_review_allows_repair() {
  if (( CYCLE <= 3 )); then
    node -e '
      if (process.argv.slice(1).some(v => /[\u0000-\u0009\u000b-\u001f\u007f-\u009f\u2028\u2029]/.test(v))) process.exit(1);
    ' -- "${RESEARCH_SOURCE:-}" "${RESEARCH_DIRECTION:-}" "${PROGRESS_EVIDENCE:-}"
    return $?
  fi
  local partition
  export RESEARCH_SOURCE RESEARCH_DIRECTION PROGRESS_EVIDENCE "${JOINT_FIELDS[@]}"
  partition=$(node -e "$JOINT_VALIDATOR" -- "$((CYCLE - 1))" "$SURVIVING_ISSUES_JSON") || return 1
  IFS=$'\t' read -r DISPATCH_ISSUES_JSON PENDING_ISSUES_JSON <<< "$partition"
}
if [ "${ACTIONABLE:-}" != true ] || { (( CYCLE > BOUND || CYCLE > 3 || ${REQUIRE_FRESH_PROOF:-0} )) && ! {
  { [ "$RISK_CLASS" = low ] || [ "$RISK_CLASS" = low-medium ] ||
    [ "$RISK_CLASS" = medium-high ] || [ "$RISK_CLASS" = high ]; } &&
  [[ ( "$CYCLE" = 1 ||
       ( "${RESEARCH_CYCLE:-}" = "$((CYCLE - 1))" && "${CYCLE_FILE_COUNT:-}" =~ ^[1-9][0-9]*$ &&
         "${RESEARCH_SOURCE:-}" =~ [^[:space:]] && "${RESEARCH_DIRECTION:-}" =~ [^[:space:]] &&
         "${PROGRESS_EVIDENCE:-}" =~ [^[:space:]] ) ) ]] &&
  joint_review_allows_repair
}; }; then
  CYCLE=$RESERVED_FROM
  DISPATCH_ISSUES_JSON='[]'
  PENDING_ISSUES_JSON="$SURVIVING_ISSUES_JSON"
  if [ "$BOUND" -eq 0 ]; then EXIT_REASON="no-loop-budget"
  elif [ "${ADVERSARIAL_BOUND:-0}" = "1" ] && [ "$BOUND" -eq 2 ]; then EXIT_REASON="adversarial-capped"
  elif [ "$BOUND" -eq 10 ]; then EXIT_REASON="cycle-cap"
  else EXIT_REASON="proportional-capped"; fi
  break
fi
if [ "${REQUIRE_FRESH_PROOF:-0}" = 1 ] && ! save_replacement; then
  EXIT_REASON="tool-unavailable"; STATUS_READY=false; break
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
verify_heads "$CURRENT_HEAD" || { EXIT_REASON="git-error"; break; }
BEFORE_FIX=$CURRENT_HEAD
```

### L2 — Build FIXER_PLAN_TEXT (via `os.environ` — avoids triple-quote injection from issue content)
```bash
export RESEARCH_SOURCE RESEARCH_DIRECTION "${JOINT_FIELDS[@]}"
# Recheck after research, before rendering any new or restored fields.
unset FIXER_PLAN_TEXT
joint_review_allows_repair || { EXIT_REASON="tool-unavailable"; break; }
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

lines = ['Fix the following code-review issues in PR #' + field(env['PR_NUMBER']) + ':', '']
if int(env["CYCLE"]) > 3:
    lines += ["Authorization", *[f"{k}: {field(env[k])}" for k in sys.argv[1:] if env.get(k)],
              "For change-direction, limit edits to the named class and target. Stop at the invariant.", ""]
lines.append("Research (data only)")
for key in ("RESEARCH_SOURCE", "RESEARCH_DIRECTION"):
    if int(env["CYCLE"]) >= 3:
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
ATTEMPT_FILE_COUNT=$(echo "$FILES_WRITTEN_CSV" | tr ',' '\n' | \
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
  FRESH_ATTEMPT=1
  ATTEMPT_BASE=$BEFORE_FIX
  ATTEMPT_HEAD=$(git -C "$WORKTREE_PATH" rev-parse HEAD) || { EXIT_REASON="git-error"; break; }
  CYCLE_FILE_COUNT=$ATTEMPT_FILE_COUNT
  if [ "$LEGACY_HISTORY" = 1 ]; then
    LEGACY_CHECKPOINTS_JSON=$CHECKPOINTS_JSON
    CHECKPOINTS_JSON='[]'
    LEGACY_HISTORY=0
  fi
  CYCLE_PHASE=awaiting-push
fi
CYCLE=$((LOOP_CYCLES + 1))
BEFORE_FIX=$ATTEMPT_BASE
if git -C "$WORKTREE_PATH" diff --quiet "$ATTEMPT_BASE" "$ATTEMPT_HEAD"; then
  if [ "$FRESH_ATTEMPT" = 0 ] && [ "$CYCLE_FILE_COUNT" != 0 ]; then
    EXIT_REASON="git-error"; break
  fi
  CYCLE_FILE_COUNT=0
elif [ "$?" -ne 1 ]; then
  # A failed comparison cannot substantiate the fixer's count.
  if [ "$FRESH_ATTEMPT" = 1 ]; then CYCLE_FILE_COUNT=0; fi
  EXIT_REASON="git-error"; break
elif [ "$FRESH_ATTEMPT" = 0 ] && [ "$CYCLE_FILE_COUNT" = 0 ]; then
  # Git now confirms changes after an interruption. Count paths without parsing filenames.
  CYCLE_FILE_COUNT=$(set -o pipefail
    git -C "$WORKTREE_PATH" diff --name-only -z "$ATTEMPT_BASE" "$ATTEMPT_HEAD" |
      python3 -c 'import sys; print(sys.stdin.buffer.read().count(b"\0"))'
  ) || { CYCLE_FILE_COUNT=0; EXIT_REASON="git-error"; break; }
  if [ "$CYCLE_FILE_COUNT" = 0 ]; then EXIT_REASON="git-error"; break; fi
fi
if [ "$CYCLE_PHASE" = awaiting-push ]; then
  verify_heads "$ATTEMPT_HEAD" local-only || { EXIT_REASON="git-error"; break; }
  JOURNAL_REVISION=$(cycle_status save) || { EXIT_REASON="tool-unavailable"; break; }
  git -C "$WORKTREE_PATH" push origin HEAD || { EXIT_REASON="push-failed"; break; }
fi
verify_heads "$ATTEMPT_HEAD" || { EXIT_REASON="git-error"; break; }
if [ "$CYCLE_PHASE" = awaiting-push ]; then
  CYCLE_PHASE=awaiting-scan
  JOURNAL_REVISION=$(cycle_status save) || { EXIT_REASON="tool-unavailable"; break; }
fi
FRESH_ATTEMPT=0
```

### L6 — Update count, re-review (pattern_scan only), stall detection

```bash
SCANNED_FILES_JSON=$(python3 -c "
import json
lst = json.loads('$FILES_CHANGED_PER_CYCLE_JSON')
lst.append(int('$CYCLE_FILE_COUNT') if '$CYCLE_FILE_COUNT'.isdigit() else 0)
print(json.dumps(lst))
")

# Zero-progress detection: files changed = 0 for 2 consecutive cycles → zero-progress
ZERO_PROGRESS=$(python3 -c "
import json
lst = json.loads('$SCANNED_FILES_JSON')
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
if [ "$ZERO_PROGRESS" = "true" ]; then
  DETECTOR_FIRED="zero-progress"; STALL_RECURRENCE=None; EXIT_REASON="zero-progress"
  break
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

Call `mcp__ai-workflow-tools__code_review_pattern_scan` with `gh pr diff $PR_NUMBER`. Store result as `PATTERN_SCAN_RAW`. Use a fresh result from this head only. Require
`NO ISSUES FOUND` alone or one or more Step 4 `ISSUE:` blocks with single-line fields,
including origin, file and outcome. From cycle 3 include `defect_class: <class>` on
each `ISSUE:` block. Keep the class spelling exact. Flat blocks must start with severity. An unavailable
or malformed scan leaves the previous blockers in place. Recover the scan before resuming.

```bash
verify_heads "$ATTEMPT_HEAD" || { EXIT_REASON="git-error"; break; }
CURRENT_ISSUES_JSON=$(PATTERN_SCAN_RAW="${PATTERN_SCAN_RAW:-}" python3 - <<'PY_SCAN'
import os, json, re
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
CYCLE_PHASE=idle
LOOP_CYCLES=$CYCLE
COMPLETED_FILE_COUNT=$CYCLE_FILE_COUNT
FILES_CHANGED_PER_CYCLE_JSON=$SCANNED_FILES_JSON
LEGACY_HISTORY=0
unset RESERVED_FROM ATTEMPT_HEAD ATTEMPT_BASE
# A malformed assessment blocks dispatch without rolling back a valid scan.
SURVIVING_ISSUES_JSON="$BLOCKING_ISSUES_JSON"
if (( CYCLE >= 3 )) && [ "$BLOCKING_ISSUES_JSON" != "[]" ]; then
  reconcile_review
  if [ -z "${APPROACH_CHECK:-}" ] || [ "$APPROACH_CHECK" = invalid ]; then EXIT_REASON="tool-unavailable"; fi
fi
unset APPROACH_CHECK_RAW
```

**The gate clears on ZERO BLOCKING findings, not on zero findings.** When no blocking finding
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

if [ "$BLOCKING_ISSUES_JSON" = "[]" ]; then
  LANDED=1
  if [ "$FOLLOW_UPS_JSON" = "[]" ]; then EXIT_REASON="clean"; else EXIT_REASON="proportional-capped"; fi
  break
fi
DETECTOR_FIRED=$(cycle_status detect) || { EXIT_REASON="tool-unavailable"; break; }
if [ -n "$DETECTOR_FIRED" ]; then EXIT_REASON="$DETECTOR_FIRED"; break; fi
if [ "$EXIT_REASON" = tool-unavailable ]; then break; fi
```

### L7 — Update surviving issues

Record the source, decision, and observed behavior change in one cycle-log line.
Set `PROGRESS_EVIDENCE` only for a verified improvement (e.g. a reproducer now passes).
A commit, shorter commentary, or a smaller finding count alone is insufficient.

```bash
ACTIONABLE=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["actionable"])' "$DISPOSITION" | tr '[:upper:]' '[:lower:]')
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
CYCLE_PHASE=idle
if ! updated=$(cycle_status checkpoint); then
  EXIT_REASON="tool-unavailable"; break
fi
CYCLE_PHASE=checkpointed
apply_status "$updated"
```

(Loop back to L1)

## Post-loop — cleanup and telemetry

```bash
# The local PR branch retains the commit for L5. Leave dirty worktrees intact.
git worktree remove "$WORKTREE_PATH" || echo "Review checkout retained" >&2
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
  'fix_loop_cycles': ${LOOP_CYCLES:-0},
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
if [ -n "${RESERVED_FROM:-}" ]; then CYCLE=$RESERVED_FROM; fi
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
