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
# Inherited exports would put large payloads back in every child's environment.
export -n UNRECONCILED_SCAN_JSON SURVIVING_ISSUES_JSON PENDING_ISSUES_JSON DISPATCH_ISSUES_JSON \
  PRIOR_UNRECONCILED_JSON UNRECONCILED_ALLOWLIST_JSON CHANGED_FILES_JSON \
  UNRECONCILED_BATCHES_JSON PRIOR_BATCHES_JSON next_batches \
  DIFF_FILES PR_COMMIT_LINES NEXT_BLOCKING NEXT_FOLLOW_UPS CHECKPOINTS_JSON \
  result init_out previous next_scan recovered_pending next_pending staged recovered rec_blocking rec_follow_ups \
  FOLLOW_UPS_JSON BLOCKING_ISSUES_JSON CURRENT_ISSUES_JSON PATTERN_SCAN_RAW ALLOWLIST_JSON

DIFF_PATHS_PY='
import json, sys
paths = [line[:-1] if line.endswith("\r") else line
         for line in sys.stdin.read().split("\n") if line != "" and line != "\r"]
print(json.dumps(paths, allow_nan=False))
'
SKIP_LOOP=false
EXIT_REASON=""
WORKTREE_CREATED=false

# A failed fetch can leave a partial list that would demote real blockers to follow-ups.
ALLOWLIST_JSON='[]'
if DIFF_FILES=$(gh pr diff "$PR_NUMBER" --name-only); then
  ALLOWLIST_JSON=$(python3 -S -c "$DIFF_PATHS_PY" <<< "$DIFF_FILES") || ALLOWLIST_JSON='[]'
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
REVIEW_JSON_PY='
import heapq, json, math, re, sys

def inputs():
    fields = sys.stdin.read().split(chr(0))
    if fields.pop() != "":
        raise SystemExit(1)
    return fields

def reject_constant(value):
    raise ValueError(value)

def finite_float(token):
    # Reject overflow before a repeated object key can overwrite the value.
    value = float(token)
    if not math.isfinite(value):
        raise ValueError(token)
    return value

def json_text(value, **options):
    return json.dumps(value, allow_nan=False, **options)

def finite_json(raw):
    try:
        return json.loads(raw, parse_float=finite_float, parse_constant=reject_constant)
    except (ValueError, RecursionError):
        raise ValueError("invalid JSON") from None

def valid_findings(raw, *, scan=False):
    rows = finite_json(raw)
    # The disposition rule wraps non-object scan entries as malformed blockers.
    if not isinstance(rows, list) or (not scan and not all(isinstance(row, dict) for row in rows)):
        raise ValueError("invalid findings")
    return rows

def cycle_counts(raw):
    values = finite_json(raw)
    if not isinstance(values, list) or not all(type(n) is int and n >= 0 for n in values):
        raise ValueError("invalid cycle counts")
    return values

def checkpoints(raw):
    rows = valid_findings(raw)
    for row in rows:
        if not isinstance(row.get("cycle"), str) or not re.fullmatch(r"[1-9][0-9]*", row["cycle"]):
            raise ValueError("invalid checkpoint cycle")
        if any(v is not None and not isinstance(v, str) for v in row.values()):
            raise ValueError("invalid checkpoint field")
    return rows

def strings(raw):
    values = finite_json(raw)
    if not isinstance(values, list) or not all(isinstance(v, str) for v in values):
        raise ValueError("invalid string list")
    return values

def merge_scans(prior_scan, fresh):
    # Match identical occurrences once across retries, never within a scan.
    unmatched = list(prior_scan)
    for row in fresh:
        if row in unmatched:
            unmatched.remove(row)
    return unmatched + fresh

def scan_batches(rows, raw):
    # Older handoffs have only the flat scan. Never infer boundaries from citations.
    batches = finite_json(raw)
    if batches == []:
        return [rows] if rows else []
    if not isinstance(batches, list) or not all(isinstance(batch, list) for batch in batches):
        raise ValueError()
    merged = []
    for batch in batches:
        merged = merge_scans(merged, batch)
    if merged != rows:
        raise ValueError()
    return batches

def unique(rows):
    merged = []
    for row in rows:
        if row not in merged:
            merged.append(row)
    return merged

def merge_pending(pending, dispatched, prefix):
    # Only the authoritative suffix participates in partition deduplication.
    # A staged row can be identical to an independently held blocker.
    if not re.fullmatch(r"0|[1-9][0-9]*", prefix):
        raise ValueError()
    size = int(prefix)
    if size > len(pending):
        raise ValueError()
    return pending[:size] + unique(pending[size:] + dispatched)
'
# The shell owns each input until a successful parse. The same decoder runs
# after an interruption, including when the original parser failed to start.
SCAN_INPUT_PY='
def pattern_scan(text):
    JS_SPACE = ("\t\n\v\f\r \xa0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006"
                "\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000\ufeff")
    text = text.replace("\r\n", "\n")
    if re.search(r"[\x00-\x09\x0b-\x1f\x7f-\x9f\u2028\u2029]", text):
        raise ValueError()
    text = text.lstrip()
    if text.strip() == "NO ISSUES FOUND":
        return []
    if text.startswith("ISSUE:"):
        blocks = re.split(r"(?m)^[ \t]*ISSUE:[ \t]*\r?$", text)
        if blocks.pop(0).strip() or not blocks:
            raise ValueError()
    elif text.startswith("severity:"):
        blocks = re.split(r"\n(?=[ \t]*severity:)", text)
    else:
        raise ValueError()
    issues = []
    for block in blocks:
        issue = {}
        for line in block.split("\n"):
            if not line.strip():
                continue
            key, sep, value = line.lstrip().partition(":")
            if not sep or not re.fullmatch(r"[a-z_]+", key) or key in issue:
                raise ValueError()
            # Preserve class identity for L1. Only the separator space is syntax.
            issue[key] = value.removeprefix(" ") if key == "defect_class" else value.strip(JS_SPACE)
        if not all(issue.get(k) for k in ("severity", "origin", "file", "outcome", "location", "description")):
            raise ValueError()
        if "defect_class" in issue and not issue["defect_class"].strip(JS_SPACE):
            raise ValueError()
        issues.append(issue)
    return issues

def stage_inputs(inherited, saved, queue):
    prior_scan = valid_findings(inherited, scan=True)
    batches = scan_batches(prior_scan, saved)
    rejected = False
    for part in queue:
        try:
            if part.startswith("P"):
                fresh = pattern_scan(part[1:])
            elif part.startswith("J"):
                surviving = part[1:]
                fresh = valid_findings(surviving, scan=True)
            else:
                raise ValueError()
        except (ValueError, RecursionError):
            rejected = True
            fresh = []
        before, earlier = prior_scan, batches
        prior_scan = merge_scans(prior_scan, fresh)
        # A scan reporting two citations together can leave the flat list unchanged.
        if fresh and (not batches or fresh != batches[-1]):
            batches = batches + [fresh]
    def history(groups):
        return json_text(groups if len(groups) > 1 else [])
    return json_text(before), json_text(prior_scan), len(fresh), rejected, history(earlier), history(batches)
'
disposition_json() { # <issues-json> <allowlist-json> [pending-json] [follow-ups-json] [clear-pending] [coverage-verified] -> {"blocking":[...],"follow_ups":[...],"actionable":bool}
  review_findings json "$@"
}

# The public twin returns JSON. Loop callers receive all fields in one checked
# record. json.dumps escapes tabs and newlines, including those in descriptions.
review_findings() {
  printf '%s\0' "$1" "$2" "$3" "${4-[]}" "${5-[]}" "${6-false}" "${7-true}" "${8-[]}" "${UNRECONCILED_PREFIX-0}" "${9-[]}" |
    python3 -S -c "$REVIEW_JSON_PY
mode, raw_issues, scope, pending, history, clear, coverage, extra, prefix, batches = inputs()
# Match String.trim(): Python's default strip leaves U+FEFF on a cited path.
JS_SPACE = ('\t\n\v\f\r \xa0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006'
            '\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000\ufeff')
# Path normalisation MUST match review-scale.ts::normalisePath exactly: strip any number of
# leading './' groups, then leading '/'. lstrip('./') is a CHARACTER SET, not a prefix -- it
# mangles a leading-dot path ('.github/workflows/ci.yml' -> 'github/...') and disagrees with
# the module, which the twin-equivalence pin catches.
def norm_path(raw):
    return re.sub(r'^(\./)+', '', str(raw or '').strip(JS_SPACE)).lstrip('/')
allow = strings(scope or '[]')
allow = set(filter(bool, map(norm_path, allow)))
if mode in ('initial', 'rescan') and not allow:
    raise SystemExit(1)

def disposition(issues, changed, prior, history, clear_pending=False, coverage_verified=True, retained=()):
    # Match review-scale.ts::EXECUTABLE_DOC_PATHS verbatim.
    EXEC = (r'(^|/)AGENTS\.md$', r'^(templates|skills|\.github|\.husky|enforcement|docs/ops)/',
            r'^(MEMORY|VENDOR)\.md$', r'^config/(surface-manifest|ci-surfaces)\.yml$')
    def is_executable_doc(raw):
        n = norm_path(raw)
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
                norm_rawfile = norm_path(rawfile)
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
            norm_cited = norm_path(cited)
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
    if not coverage_verified:
        actionable = False
    if (clear_pending and bool(changed) and raw_issues and isinstance(issues, list)
            and actionable):
        prior = []
    # Coverage clears only published blockers. A citation can move between
    # historical scans, but only the current scan can authorize dispatch.
    if retained:
        prior = retained + unmatched_pending(retained, prior)
    remaining = unmatched_pending(blocking, prior)
    if mode == 'json':
        # The public twin returns a verdict per input. Only publication folds
        # repeated suggestions into a single follow-up.
        for old in history:
            if old not in follow_ups:
                follow_ups.append(old)
    else:
        follow_ups = unique(follow_ups + history)
    return blocking + remaining, follow_ups, actionable and not remaining and bool(blocking)

def unmatched_pending(fresh, prior):
    # Match one-to-one before appending unmatched rows so they cannot
    # satisfy other occurrences in the same scan. Matching is independent
    # of the input order of both lists.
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

    def same_file_line_loc(row):
        loc = row.get('location')
        match = isinstance(loc, str) and re.fullmatch(r'^(.+?):(L?[1-9][0-9]*(?::[1-9][0-9]*)?(?:-L?[1-9][0-9]*(?::[1-9][0-9]*)?)?)$', loc)
        return bool(match) and norm_path(match[1]) == norm_path(row.get('file'))

    def shifted_matches(old, cur):
        return (pending_matches(old, cur, exact_loc=False)
                and same_file_line_loc(old) and same_file_line_loc(cur)
                and isinstance(old.get('description'), str) and bool(old['description'].strip(JS_SPACE))
                and old['description'] == cur.get('description'))

    def exact_description(old, cur):
        return bool(old.get('description')) and old.get('description') == cur.get('description')

    def canonical_key(row):
        try:
            return json_text(row, sort_keys=True, separators=(',', ':'), ensure_ascii=False)
        except (TypeError, ValueError):
            return repr(row)

    def allowed_edges(prior_idx, fresh_idx):
        edges = []
        for p_idx in prior_idx:
            old = prior[p_idx]
            if not isinstance(old, dict):
                continue
            exact = [f_idx for f_idx in fresh_idx if pending_matches(old, fresh[f_idx])]
            moved = [f_idx for f_idx in fresh_idx
                     if not pending_matches(old, fresh[f_idx])
                     and shifted_matches(old, fresh[f_idx])]
            if old.get('defect_class'):
                for f_idx in exact:
                    if old == fresh[f_idx]:
                        edges.append((p_idx, f_idx, 'row', 6))
                    elif exact_description(old, fresh[f_idx]):
                        edges.append((p_idx, f_idx, 'description', 5))
                    else:
                        edges.append((p_idx, f_idx, 'citation', 4))
                for f_idx in moved:
                    edges.append((p_idx, f_idx, 'moved', 0))
            else:
                exact_rows = [f_idx for f_idx in exact if old == fresh[f_idx]]
                descriptions = [f_idx for f_idx in exact if exact_description(old, fresh[f_idx])]
                exact_ambiguous = False
                if exact_rows:
                    for f_idx in exact_rows:
                        edges.append((p_idx, f_idx, 'row', 3))
                elif descriptions:
                    if len(descriptions) > 1 and len({fresh[f_idx].get('defect_class') for f_idx in descriptions}) > 1:
                        exact_ambiguous = True
                    else:
                        for f_idx in descriptions:
                            edges.append((p_idx, f_idx, 'description', 2))
                elif len(exact) > 1:
                    exact_ambiguous = True
                else:
                    for f_idx in exact:
                        edges.append((p_idx, f_idx, 'citation', 1))
                # Do not bypass exact ambiguity or jump to a shifted line before exact ties resolve.
                if not exact_ambiguous and len(exact) <= 1:
                    for f_idx in moved:
                        edges.append((p_idx, f_idx, 'moved', 0))
        return edges

    def solve_flow(prior_idx, fresh_idx, edges, canonical=False):
        if not prior_idx or not fresh_idx or not edges:
            return [], {}, {}, {}, 0, [], []
        n_p, n_f = len(prior_idx), len(fresh_idx)
        source = 0
        p_node = {idx: 1 + i for i, idx in enumerate(prior_idx)}
        f_node = {idx: 1 + n_p + i for i, idx in enumerate(fresh_idx)}
        sink = 1 + n_p + n_f
        node_count = sink + 1
        graph = [[] for _ in range(node_count)]

        def add_edge(u, v, cost, cap=1):
            graph[u].append([v, len(graph[v]), cap, cost])
            graph[v].append([u, len(graph[u]) - 1, 0, -cost])
            return graph[u][-1]

        for idx in prior_idx:
            add_edge(source, p_node[idx], 0, 1)
        for idx in fresh_idx:
            add_edge(f_node[idx], sink, 0, 1)
        if canonical:
            p_keys = {idx: canonical_key(prior[idx]) for idx in prior_idx}
            f_keys = {idx: canonical_key(fresh[idx]) for idx in fresh_idx}
            p_rank = {key: rank for rank, key in enumerate(sorted(set(p_keys.values())))}
            f_rank = {key: rank for rank, key in enumerate(sorted(set(f_keys.values())))}
            bf = n_f + 1
            sf = bf ** len(f_rank)
            bp = n_p + 1
            sp = (bp ** len(p_rank)) * sf
        refs = {}
        pot = [0] * node_count
        f_min = {}
        for p_idx, f_idx, kind, priority in edges:
            if canonical:
                cost = -priority * sp + (bp ** p_rank[p_keys[p_idx]]) * sf + (bf ** f_rank[f_keys[f_idx]])
            else:
                cost = -priority
            u, v = p_node[p_idx], f_node[f_idx]
            refs[(p_idx, f_idx)] = (add_edge(u, v, cost, 1), kind, priority)
            if v not in f_min or cost < f_min[v]:
                f_min[v] = cost
        for v, cost in f_min.items():
            pot[v] = cost
        if f_min:
            pot[sink] = min(0, min(f_min.values()))
        while True:
            dist = [None] * node_count
            parent = [None] * node_count
            dist[source] = 0
            heap = [(0, source)]
            while heap:
                d, u = heapq.heappop(heap)
                if d != dist[u]:
                    continue
                pu = pot[u]
                for ei, e in enumerate(graph[u]):
                    if e[2] <= 0:
                        continue
                    v = e[0]
                    nd = d + e[3] + pu - pot[v]
                    if dist[v] is None or nd < dist[v]:
                        dist[v] = nd
                        parent[v] = (u, ei)
                        heapq.heappush(heap, (nd, v))
            if dist[sink] is None:
                break
            ds = dist[sink]
            # Clamp unreachable/distant nodes to ds so every residual reduced cost stays >= 0.
            for v in range(node_count):
                dv = dist[v]
                pot[v] += dv if (dv is not None and dv < ds) else ds
            v = sink
            while v != source:
                u, ei = parent[v]
                e = graph[u][ei]
                e[2] -= 1
                graph[v][e[1]][2] += 1
                v = u
        chosen = []
        for (p_idx, f_idx), (edge, kind, priority) in refs.items():
            if edge[2] == 0:
                chosen.append((p_idx, f_idx, kind, priority))
        return chosen, refs, p_node, f_node, node_count, graph, pot

    def tarjan_scc(node_count, graph, pot):
        index = 0
        indices = [-1] * node_count
        low = [0] * node_count
        on_stack = [False] * node_count
        stack = []
        comp = [-1] * node_count
        comp_id = 0
        for start in range(node_count):
            if indices[start] != -1:
                continue
            call = [(start, 0)]
            while call:
                u, ei = call[-1]
                if ei == 0:
                    indices[u] = low[u] = index
                    index += 1
                    stack.append(u)
                    on_stack[u] = True
                edges_u = graph[u]
                pu = pot[u]
                advanced = False
                while ei < len(edges_u):
                    e = edges_u[ei]
                    ei += 1
                    if e[2] <= 0 or e[3] + pu - pot[e[0]] != 0:
                        continue
                    v = e[0]
                    if indices[v] == -1:
                        call[-1] = (u, ei)
                        call.append((v, 0))
                        advanced = True
                        break
                    if on_stack[v] and indices[v] < low[u]:
                        low[u] = indices[v]
                if advanced:
                    continue
                call.pop()
                if call:
                    parent_u = call[-1][0]
                    if low[u] < low[parent_u]:
                        low[parent_u] = low[u]
                if low[u] == indices[u]:
                    while True:
                        w = stack.pop()
                        on_stack[w] = False
                        comp[w] = comp_id
                        if w == u:
                            break
                    comp_id += 1
        return comp

    matched_prior = set()
    used = set()

    # Loop A: commit only invariant forced moves and balanced optimal exact components.
    while True:
        prior_idx = [idx for idx in range(len(prior)) if idx not in matched_prior]
        fresh_idx = [idx for idx in range(len(fresh)) if idx not in used]
        if not prior_idx or not fresh_idx:
            break
        edges = allowed_edges(prior_idx, fresh_idx)
        if not edges:
            break
        chosen, refs, p_node, f_node, node_count, graph, pot = solve_flow(prior_idx, fresh_idx, edges)
        if not chosen:
            break
        scc = tarjan_scc(node_count, graph, pot)
        forced_moves = [(p_idx, f_idx) for p_idx, f_idx, kind, _ in chosen
                        if kind == 'moved' and scc[p_node[p_idx]] != scc[f_node[f_idx]]]
        if forced_moves:
            for p_idx, f_idx in forced_moves:
                matched_prior.add(p_idx)
                used.add(f_idx)
            continue
        exact_edges = [edge for edge in edges if edge[2] != 'moved']
        if not exact_edges:
            break
        e_chosen, e_refs, e_p, e_f, e_n, e_g, e_pot = solve_flow(prior_idx, fresh_idx, exact_edges)
        if not e_chosen:
            break
        e_scc = tarjan_scc(e_n, e_g, e_pot)
        matched_p_set = {p_idx for p_idx, _, _, _ in e_chosen}
        matched_f_set = {f_idx for _, f_idx, _, _ in e_chosen}
        adj = {}
        for (p_idx, f_idx), (edge, _, _) in e_refs.items():
            u, v = e_p[p_idx], e_f[f_idx]
            if edge[2] == 0 or (edge[3] + e_pot[u] - e_pot[v] == 0 and e_scc[u] == e_scc[v]):
                adj.setdefault(('p', p_idx), []).append(('f', f_idx))
                adj.setdefault(('f', f_idx), []).append(('p', p_idx))
        visited = set()
        committed = False
        for node in adj:
            if node in visited:
                continue
            stack = [node]
            visited.add(node)
            left, right = [], []
            while stack:
                cur = stack.pop()
                (left if cur[0] == 'p' else right).append(cur[1])
                for nxt in adj[cur]:
                    if nxt not in visited:
                        visited.add(nxt)
                        stack.append(nxt)
            if all(p in matched_p_set for p in left) and all(f in matched_f_set for f in right):
                matched_prior.update(left)
                used.update(right)
                committed = True
        if not committed:
            break

    # Loop B: finish exact-only matches canonically without enabling moved edges.
    while True:
        prior_idx = [idx for idx in range(len(prior)) if idx not in matched_prior]
        fresh_idx = [idx for idx in range(len(fresh)) if idx not in used]
        if not prior_idx or not fresh_idx:
            break
        exact_edges = [edge for edge in allowed_edges(prior_idx, fresh_idx) if edge[2] != 'moved']
        if not exact_edges:
            break
        chosen, *_ = solve_flow(prior_idx, fresh_idx, exact_edges, canonical=True)
        if not chosen:
            break
        for p_idx, f_idx, _, _ in chosen:
            matched_prior.add(p_idx)
            used.add(f_idx)

    unmatched = []
    for idx, old in enumerate(prior):
        if idx not in matched_prior:
            unmatched.append(old)
    return unmatched

try:
    prior = valid_findings(pending)
    if mode == 'rescan':
        prior += valid_findings(extra)
    issues = finite_json(raw_issues or '[]') if mode == 'json' else valid_findings(raw_issues, scan=True)
    try:
        deferred = valid_findings(history)
    except ValueError:
        if mode != 'recover':
            raise
        deferred = None
    # Remove one exact staged row per raw finding. In particular, never use
    # citation matching to remove a different blocker before attribution.
    unpublished = valid_findings(extra, scan=True) if mode == 'initial' else issues if mode == 'recover' else []
    if unpublished and prefix != '0':
        placeholders, _, _ = disposition(unpublished, [], [], [])
        size = int(prefix)
        staged, held = prior[:size], prior[size:]
        for row in placeholders:
            if row in staged:
                staged.remove(row)
        prior = staged + held
    retained = []
    if mode == 'recover' and allow and deferred is not None:
        # Verified cleanup publishes pending history without authorizing repair.
        issues = []
    if unpublished and allow and deferred is not None:
        for batch in scan_batches(unpublished, batches):
            rows, deferred, _ = disposition(batch, allow, [], deferred)
            retained = unmatched_pending(rows, retained) + rows
    next_prefix = 0
    if mode == 'recover' and not allow:
        # Without scope, keep unrelated authoritative rows even on a citation match.
        blocking, follow_ups, actionable = disposition(issues, [], [], deferred or [], False, False)
        next_prefix = len(blocking)
        blocking += prior
    else:
        blocking, follow_ups, actionable = disposition(issues, allow, prior, deferred or [],
                                                      clear == 'true', coverage == 'true', retained)
    if mode == 'json':
        print(json_text({'blocking': blocking, 'follow_ups': follow_ups, 'actionable': actionable}))
    else:
        publication = 'verified' if allow and deferred is not None else 'retained'
        if mode == 'recover':
            publication += '\t' + str(next_prefix)
        print(json_text(blocking), json_text(follow_ups) if deferred is not None else 'invalid',
              json_text(actionable), publication, sep='\t')
except (ValueError, RecursionError):
    raise SystemExit(1)
"
}

read_disposition() {
  IFS=$'\t' read -r NEXT_BLOCKING NEXT_FOLLOW_UPS NEXT_ACTIONABLE PUBLICATION <<< "$1" &&
    [[ "$NEXT_BLOCKING" == \[*\] && "$NEXT_FOLLOW_UPS" == \[*\] ]] &&
    { [ "$NEXT_ACTIONABLE" = true ] || [ "$NEXT_ACTIONABLE" = false ]; } &&
    [ "$PUBLICATION" = verified ]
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
An interrupted scan remains in `UNRECONCILED_SCAN_JSON` until publication
against verified scope. Carry `UNRECONCILED_PREFIX` alongside the scan. It counts
the provisional rows prepended to pending when scope was unavailable. On retry
L0 reclassifies the raw findings before applying the new scan's coverage.
Carry `UNRECONCILED_BATCHES_JSON` with a combined scan so a move across
interruptions stays distinct from two occurrences reported together.
Keep `UNRECONCILED_INPUTS` across retries when a parser or inherited scan
fails. Each entry contains a Step 6 JSON list (`J`) or raw L6 text (`P`).
A bad partition cannot erase a good scan, or vice versa. After a repair, only a fresh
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
UNRECONCILED_INPUTS+=("J${SURVIVING_ISSUES_JSON-}")
PRIOR_UNRECONCILED_JSON="${UNRECONCILED_SCAN_JSON-[]}"
UNRECONCILED_ALLOWLIST_JSON='[]'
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
  unset SCAN_SCOPE SCAN_VERIFIED_HEAD FULL_DIFF_VERIFIED L0_CLEAR_PENDING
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
  fi
fi
# Validate the scans independently of history, counters and partitions.
if init_out=$(printf '%s\0' "$PRIOR_UNRECONCILED_JSON" "${UNRECONCILED_BATCHES_JSON-[]}" \
    "${PENDING_ISSUES_JSON-[]}" "${DISPATCH_ISSUES_JSON-[]}" "${FOLLOW_UPS_JSON-[]}" \
    "${PR_NUMBER-}" "${PR_COMMIT_LINES-}" "${CYCLE:-}" "${LOOP_CYCLES:-}" "${PRIOR_CYCLES:-}" "${UNRECONCILED_PREFIX-0}" "${UNRECONCILED_INPUTS[@]}" |
  python3 -S -c "$REVIEW_JSON_PY$SCAN_INPUT_PY"'
inherited, saved, pending, dispatched, follow_ups, pr, headlines, cycle_val, loop_cycles_val, prior_cycles_val, prefix, *queue = inputs()
try:
    previous, scan, count, rejected, earlier, batches = stage_inputs(inherited, saved, queue)
except ValueError:
    raise SystemExit(1)
try:
    if rejected:
        raise ValueError()
    if not re.fullmatch(r"[1-9][0-9]*", pr):
        raise ValueError()
    pending = valid_findings(pending)
    dispatched = valid_findings(dispatched)
    valid_findings(follow_ups)
    merged = merge_pending(pending, dispatched, prefix)
    if any(value and not re.fullmatch(r"0|[1-9][0-9]*", value) for value in (cycle_val, loop_cycles_val, prior_cycles_val)):
        raise ValueError()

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
        raise ValueError()
    print(previous, scan, earlier, batches, completed, json_text(merged), count, sep="\t")
except (ValueError, RecursionError):
    print(previous, scan, earlier, batches, "rejected" if rejected else "invalid", sep="\t")
'); then
  IFS=$'\t' read -r previous next_scan PRIOR_BATCHES_JSON next_batches recovered recovered_pending next_before <<< "$init_out"
  if [[ "$previous" == \[*\] && "$next_scan" == \[*\] && "$next_batches" == \[*\] ]]; then
    PRIOR_UNRECONCILED_JSON="$previous"
    UNRECONCILED_SCAN_JSON="$next_scan"
    UNRECONCILED_BATCHES_JSON="$next_batches"
    if [ "$recovered" != rejected ]; then unset UNRECONCILED_INPUTS; fi
  else
    EXIT_REASON="tool-unavailable"; SKIP_LOOP=true
  fi
  if [ "$SKIP_LOOP" != true ]; then
    if [[ "$recovered" =~ ^[0-9]+$ && "$recovered_pending" == \[*\] && "$next_before" =~ ^[0-9]+$ ]]; then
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
else
  EXIT_REASON="tool-unavailable"; SKIP_LOOP=true
fi
unset init_out previous next_scan next_batches recovered recovered_pending next_before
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
    const [cycle] = process.argv.slice(1);
    const raw = require("node:fs").readFileSync(0, "utf8");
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
  else
    UNRECONCILED_ALLOWLIST_JSON="${ALLOWLIST_JSON-[]}"
    if ! result=$(review_findings initial "$SURVIVING_ISSUES_JSON" "$UNRECONCILED_ALLOWLIST_JSON" \
         "${PENDING_ISSUES_JSON-[]}" "${FOLLOW_UPS_JSON-[]}" "$L0_CLEAR_PENDING" "$FULL_DIFF_VERIFIED" "$PRIOR_UNRECONCILED_JSON" "$PRIOR_BATCHES_JSON") ||
       ! read_disposition "$result" ||
       { [ "$NEXT_BLOCKING" = "[]" ] && [ "$FULL_DIFF_VERIFIED" != true ]; }; then
      EXIT_REASON="tool-unavailable"; SKIP_LOOP=true
    fi
  fi
fi
if [ "$SKIP_LOOP" != true ]; then
  BLOCKING_ISSUES_JSON="$NEXT_BLOCKING"
  FOLLOW_UPS_JSON="$NEXT_FOLLOW_UPS"
  PENDING_ISSUES_JSON="$BLOCKING_ISSUES_JSON"
  DISPATCH_ISSUES_JSON='[]'
  UNRECONCILED_SCAN_JSON='[]'
  unset UNRECONCILED_BATCHES_JSON PRIOR_BATCHES_JSON
  UNRECONCILED_ALLOWLIST_JSON='[]'
  PRIOR_UNRECONCILED_JSON='[]'
  UNRECONCILED_PREFIX=0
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
  partition=$(printf '%s' "$SURVIVING_ISSUES_JSON" | node -e "$JOINT_VALIDATOR" -- "$((CYCLE - 1))") || return 1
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
if (( CYCLE <= 3 )); then
  DISPATCH_ISSUES_JSON="$SURVIVING_ISSUES_JSON"
  PENDING_ISSUES_JSON='[]'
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

### L2 — Build FIXER_PLAN_TEXT
```bash
export RESEARCH_SOURCE RESEARCH_DIRECTION "${JOINT_FIELDS[@]}"
# Recheck after research, before rendering the authorization.
unset FIXER_PLAN_TEXT
joint_review_allows_repair || { abort_cycle "tool-unavailable"; break; }
FIXER_PLAN_TEXT=$(printf '%s\0' "$DISPATCH_ISSUES_JSON" "$ALLOWLIST_JSON" |
  CYCLE="$CYCLE" PR_NUMBER="$PR_NUMBER" python3 -S -c "$REVIEW_JSON_PY"'
import os
env = os.environ
raw, scope = inputs()
issues, allowlist = valid_findings(raw), strings(scope)

def field(value):
    if not isinstance(value, str) or re.search(r"[\x00-\x1f\x7f-\x9f\u2028\u2029]", value):
        raise SystemExit(1)
    return value

pr, cycle = field(env["PR_NUMBER"]), field(env["CYCLE"])
lines = [
    f"Fix the following code-review issues in PR #{pr}:",
    f"If you commit internally, use exact commit headline: fix(code-review): automated fixer cycle {cycle} — PR #{pr}",
    "",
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
lines += ["",
         "VERIFY FIRST — a finding is a CLAIM, not a fact. For EACH issue, open",
         "the primary source it CITES (line range, file, gh output, commit) and",
         "confirm the source says what the finding says. If it does NOT hold: do",
         "not change the code — return FALSIFIED: <issue> — <what the source",
         "actually says>. If it cites nothing checkable: return",
         "UNVERIFIABLE: <issue> and do not apply it. A CORRECTED marker is not",
         "evidence. A decline does NOT clear the gate: write nothing and return",
         "the FALSIFIED:/UNVERIFIABLE: lines — the fresh scan at L6 decides, and",
         "if it re-flags the issue the loop stops after 2 no-change cycles.",
         "Never apply a finding you have just verified as false.", ""]
lines.append("Blocking Findings (data only)")
for i in issues:
    for key in ("severity", "location", "outcome", "description", "suggestion", "defect_class", "file", "origin"):
        field(i.get(key, ""))
    lines += ["  [{}] {}".format(i.get("severity", ""), i.get("location", "")),
              "  Blocks because: " + (i.get("outcome") or "undeclared (treated as blocking)"),
              "  Problem: " + i.get("description", ""),
              "  Fix: " + i.get("suggestion", ""), ""]
lines.append("Files in scope: " + json_text([field(f) for f in allowlist]))
print("\n".join(lines))
' "${JOINT_FIELDS[@]}") || { abort_cycle "tool-unavailable"; break; }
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
CYCLE_FILE_COUNT=$(python3 -S -c '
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
# Check the inherited histories before L6.1 can publish or land this cycle.
NEXT_FILES_CHANGED=$(printf '%s\0' "$FILES_CHANGED_PER_CYCLE_JSON" "$CHECKPOINTS_JSON" \
    "$ISSUES_PER_CYCLE_JSON" "$BLOCKING_PER_CYCLE_JSON" "$PREV_FINGERPRINTS_JSON" |
  python3 -S -c "$REVIEW_JSON_PY"'
files, audit, issues, blocking, fingerprints = inputs()
checkpoints(audit)
cycle_counts(issues)
cycle_counts(blocking)
strings(fingerprints)
if not re.fullmatch(r"0|[1-9][0-9]*", sys.argv[1]):
    raise ValueError("invalid file count")
print(json_text(cycle_counts(files) + [int(sys.argv[1])]))
' "$CYCLE_FILE_COUNT") || { abort_cycle "tool-unavailable"; break; }
ZERO_PROGRESS=$(python3 -S -c "$REVIEW_JSON_PY"'
print("true" if cycle_counts(sys.stdin.read())[-2:] == [0, 0] else "false")
' <<< "$NEXT_FILES_CHANGED") || { abort_cycle "tool-unavailable"; break; }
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
UNRECONCILED_ALLOWLIST_JSON='[]'
UNRECONCILED_INPUTS+=("P${PATTERN_SCAN_RAW-}")
CURRENT_ISSUES_JSON=$(printf '%s' "${PATTERN_SCAN_RAW-}" | python3 -S -c "$REVIEW_JSON_PY$SCAN_INPUT_PY"'
try:
    print(json_text(pattern_scan(sys.stdin.buffer.read().decode("utf-8"))))
except ValueError:
    raise SystemExit(1)
') && [[ "$CURRENT_ISSUES_JSON" == \[*\] ]] || { abort_cycle "tool-unavailable"; break; }
UNRECONCILED_SCAN_JSON="$CURRENT_ISSUES_JSON"
unset UNRECONCILED_INPUTS
verify_heads "$FIX_HEAD" || { abort_cycle "git-error"; break; }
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
  CHANGED_FILES_JSON=$(python3 -S -c "$DIFF_PATHS_PY" <<< "$DIFF_FILES") || { abort_cycle "git-error"; break; }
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
result=$(review_findings rescan "$CURRENT_ISSUES_JSON" "$CHANGED_FILES_JSON" \
  "${PENDING_ISSUES_JSON-[]}" "${FOLLOW_UPS_JSON-[]}" "$FULL_DIFF_VERIFIED" "$FULL_DIFF_VERIFIED" \
  "${DISPATCH_ISSUES_JSON-[]}") && read_disposition "$result" || { abort_cycle "tool-unavailable"; break; }
if [ "$NEXT_BLOCKING" = "[]" ] && [ "$FULL_DIFF_VERIFIED" != true ]; then
  abort_cycle "tool-unavailable"; break
fi
BLOCKING_ISSUES_JSON="$NEXT_BLOCKING"
FOLLOW_UPS_JSON="$NEXT_FOLLOW_UPS"
PENDING_ISSUES_JSON="$BLOCKING_ISSUES_JSON"
DISPATCH_ISSUES_JSON='[]'
UNRECONCILED_SCAN_JSON='[]'
UNRECONCILED_ALLOWLIST_JSON='[]'
PRIOR_UNRECONCILED_JSON='[]'
UNRECONCILED_PREFIX=0
if [ -n "${NEXT_FILES_CHANGED:-}" ]; then FILES_CHANGED_PER_CYCLE_JSON="$NEXT_FILES_CHANGED"; fi
unset NEXT_FILES_CHANGED
LOOP_CYCLES=$CYCLE
REVIEWED_HEAD=$FIX_HEAD
SURVIVING_ISSUES_JSON="$BLOCKING_ISSUES_JSON"
unset SCAN_SCOPE SCAN_VERIFIED_HEAD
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
RESULT=$(printf '%s\0' "$ISSUES_PER_CYCLE_JSON" "$BLOCKING_PER_CYCLE_JSON" "$CURRENT_ISSUES_JSON" "$BLOCKING_ISSUES_JSON" |
  python3 -S -c "$REVIEW_JSON_PY"'
issues, blockers, current, blocking = inputs()
ipc, bpc = cycle_counts(issues), cycle_counts(blockers)
ipc.append(len(valid_findings(current, scan=True)))
bpc.append(len(valid_findings(blocking)))
print(json_text(ipc), json_text(bpc), sep="\t")
') && IFS=$'\t' read -r NEXT_IPC NEXT_BPC <<< "$RESULT" &&
  [[ "$NEXT_IPC" == \[*\] && "$NEXT_BPC" == \[*\] ]] ||
  { unset FULL_DIFF_VERIFIED; EXIT_REASON="tool-unavailable"; break; }
ISSUES_PER_CYCLE_JSON="$NEXT_IPC"
BLOCKING_PER_CYCLE_JSON="$NEXT_BPC"
```

Fingerprint stall detection (all multi-field JSON via stdin):

```bash
STALL_RESULT=$(printf '%s\0' "$BLOCKING_ISSUES_JSON" "$PREV_FINGERPRINTS_JSON" "$BLOCKING_PER_CYCLE_JSON" "$STALL_THRESHOLD" |
  python3 -S -c "$REVIEW_JSON_PY"'
import hashlib
issues, previous, history, limit = inputs()
current_issues = valid_findings(issues)
prev_fps = set(strings(previous))
# Wording can change while the location and severity stay the same.
current_fps = {hashlib.sha256((i.get("location", "") + ":" + i.get("severity", "")).encode()).hexdigest()
               for i in current_issues}
recurrence = len(current_fps & prev_fps) / len(prev_fps) if prev_fps else 0.0
counts = cycle_counts(history)
threshold = float(limit)
if not 0 < threshold <= 1:
    raise SystemExit(1)
detector = ""
if counts[-1]:
    if len(counts) >= 3 and counts[-3] <= counts[-2] <= counts[-1]:
        detector = "honest-stuck"
    elif recurrence >= threshold:
        detector = "fingerprint-stall"
print(recurrence, len(current_fps - prev_fps), json_text(sorted(current_fps)), detector, sep="\t")
') || { unset FULL_DIFF_VERIFIED; EXIT_REASON="tool-unavailable"; break; }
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
case "${NEXT_ACTIONABLE-}" in
  true|false) ;;
  *) EXIT_REASON="tool-unavailable"; break ;;
esac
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
NEXT_CHECKPOINTS=$(printf '%s' "$CHECKPOINTS_JSON" | python3 -S -c "$REVIEW_JSON_PY"'
import os
history = checkpoints(sys.stdin.read())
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
print(json_text(history))
' "${JOINT_FIELDS[@]}") || { EXIT_REASON="tool-unavailable"; break; }
CHECKPOINTS_JSON=$NEXT_CHECKPOINTS
```

(Loop back to L1)

## Post-loop — cleanup and telemetry

```bash
# Recover the authoritative partitions independently of scan and follow-up validity.
if [ "${LANDED:-0}" != 1 ]; then
  if next_pending=$(printf '%s\0' "${PENDING_ISSUES_JSON-[]}" "${DISPATCH_ISSUES_JSON-[]}" "${UNRECONCILED_PREFIX-0}" |
      python3 -S -c "$REVIEW_JSON_PY"'
try:
    pending, sent, prefix = inputs()
    print(json_text(merge_pending(valid_findings(pending), valid_findings(sent), prefix)))
except ValueError:
    raise SystemExit(1)
') && [[ "$next_pending" == \[*\] ]]; then
    PENDING_ISSUES_JSON="$next_pending"
    DISPATCH_ISSUES_JSON='[]'
    # A failed parser can leave valid inputs outside the last good JSON list.
    if [ -n "${UNRECONCILED_INPUTS[0]+x}" ] &&
       staged=$(printf '%s\0' "${UNRECONCILED_SCAN_JSON-[]}" "${UNRECONCILED_BATCHES_JSON-[]}" "${UNRECONCILED_INPUTS[@]}" |
         python3 -S -c "$REVIEW_JSON_PY$SCAN_INPUT_PY"'
inherited, saved, *queue = inputs()
try:
    _, scan, _, rejected, _, batches = stage_inputs(inherited, saved, queue)
    print(scan, batches, "held" if rejected else "ready", sep="\t")
except ValueError:
    raise SystemExit(1)
') && IFS=$'\t' read -r next_scan next_batches queue_state <<< "$staged" && [[ "$next_scan" == \[*\] && "$next_batches" == \[*\] ]]; then
      UNRECONCILED_SCAN_JSON="$next_scan"
      UNRECONCILED_BATCHES_JSON="$next_batches"
      if [ "$queue_state" = ready ]; then unset UNRECONCILED_INPUTS; fi
    fi
    # A failed staging process leaves the queue intact. Keep the raw scan
    # and expose only provisional blockers until all inputs are accounted for.
    if [ -n "${UNRECONCILED_INPUTS[0]+x}" ]; then UNRECONCILED_ALLOWLIST_JSON='[]'; fi
    if [ "${UNRECONCILED_SCAN_JSON-[]}" != "[]" ] &&
       recovered=$(review_findings recover "$UNRECONCILED_SCAN_JSON" "${UNRECONCILED_ALLOWLIST_JSON-[]}" \
         "$PENDING_ISSUES_JSON" "${FOLLOW_UPS_JSON-[]}" false false '[]' "${UNRECONCILED_BATCHES_JSON-[]}") &&
       IFS=$'\t' read -r rec_blocking rec_follow_ups rec_actionable publication rec_prefix <<< "$recovered" &&
       [[ "$rec_blocking" == \[*\] && "$rec_actionable" == false && "$rec_prefix" =~ ^[0-9]+$ ]]; then
      PENDING_ISSUES_JSON="$rec_blocking"
      UNRECONCILED_PREFIX="$rec_prefix"
      if [[ "$rec_follow_ups" == \[*\] ]]; then
        FOLLOW_UPS_JSON="$rec_follow_ups"
        if [ "$publication" = verified ]; then UNRECONCILED_SCAN_JSON='[]'; unset UNRECONCILED_BATCHES_JSON; fi
      fi
    fi
  fi
fi
UNRECONCILED_ALLOWLIST_JSON='[]'
unset PRIOR_UNRECONCILED_JSON PRIOR_BATCHES_JSON staged next_scan next_batches queue_state next_pending recovered rec_blocking rec_follow_ups rec_actionable publication rec_prefix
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

FIXER_ISSUES_AFTER=0
if [ -n "${SURVIVING_ISSUES_JSON-}" ]; then
  FIXER_ISSUES_AFTER=$(printf '%s' "$SURVIVING_ISSUES_JSON" | python3 -S -c "$REVIEW_JSON_PY
print(len(valid_findings(sys.stdin.read(), scan=True)))
" 2>/dev/null || echo 0)
fi

printf '%s\0' "${ISSUES_PER_CYCLE_JSON-[]}" "${FILES_CHANGED_PER_CYCLE_JSON-[]}" |
  python3 -S -c "$REVIEW_JSON_PY
issues, files = map(cycle_counts, inputs())
from datetime import datetime, timezone
er = '$EXIT_REASON'
entry = {
  'ts': datetime.now(timezone.utc).isoformat(),
  'skill': 'code-review', 'version': '1.8.0',
  'pr_number': ${PR_NUMBER:-0},
  'fix_loop_enabled': '$FIXER_ENABLED' == 'true',
  'fix_loop_cycles': $REPORT_CYCLES,
  'fix_loop_exit_reason': er or None,
  'fix_loop_issues_per_cycle': issues,
  'fix_loop_files_changed_per_cycle': files
}
print(json_text(entry, ensure_ascii=False))
" >> operations/logs/code-review-fix-loop.jsonl || echo 'warn: fix-loop JSONL not appended (see stderr above)' >&2
```

Log dir: `operations/logs/` (NOT `operations/ai-workflow-tools/logs/`). The file is created on first run — do not pre-create it.

**Cycle-status YAML**. Write the audit summary only on loop exit. Never read it as authorization.

```bash
printf '%s\0' "$FOLLOW_UPS_JSON" "$CHECKPOINTS_JSON" "$ISSUES_PER_CYCLE_JSON" "$BLOCKING_PER_CYCLE_JSON" "$FILES_CHANGED_PER_CYCLE_JSON" |
  python3 -c "$REVIEW_JSON_PY
import yaml, os
follow, audit, issues, blocking, files = inputs()
from datetime import datetime, timezone
status = {
  'exit_reason': '$EXIT_REASON',
  'skill': 'code-review',
  'cycles': ${REPORT_CYCLES:-0},
  'issues_per_cycle': cycle_counts(issues),
  'blocking_per_cycle': cycle_counts(blocking),
  'landed': '$LANDED' == '1',
  'loop_cycles': ${REPORT_CYCLES:-0},
  'checkpoints': checkpoints(audit),
  'follow_ups': valid_findings(follow),
  'risk_class': '$RISK_CLASS',
  'cycle_cap': ${BOUND:-${CLASS_BOUND}},
  'files_changed_per_cycle': cycle_counts(files),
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
