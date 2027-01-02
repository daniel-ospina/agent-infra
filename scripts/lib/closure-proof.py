#!/usr/bin/env python3
"""Validate a head-bound Closure Proof Table against current GitHub issue scope."""

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path

REPO = r"[\w.-]+/[\w.-]+"
KEYWORD = re.compile(
    rf"(?<!\w)[*_]{{0,3}}(?:clos(?:e|es|ed)|fix(?:es|ed)?|resolv(?:e|es|ed))"
    rf":?\s+(?:(?:({REPO}))?#([1-9]\d*)|https://github\.com/({REPO})/issues/([1-9]\d*))"
    r"(?![A-Za-z0-9])",
    re.IGNORECASE,
)
HEADING = re.compile(r"^ {0,3}(#{1,6})\s+(.+?)\s*#*\s*$")
ITEM = re.compile(r"^\s*(?:[-*+] |\d+[.)] )(.+)")
CAUSE = re.compile(r"^\s*(?:[-*+]\s+)?(?:\*\*)?(\([a-z](?:\.\d+)+\)).+", re.IGNORECASE)
DIAGNOSIS = re.compile(r"\b(?:root[- ]cause(?: diagnosis| analysis)?|diagnosis)\b", re.IGNORECASE)
HEADER = "| Issue | Item | Scope | Disposition | Evidence |"
GRAPH = ("workitem", "goal", "siblings", "children", "decisions", "gaps")


class ReviewRequired(ValueError):
    """The latest scope requires a fresh review, even on the same Git head."""


def visible_lines(text):
    fence = None
    for line in re.sub(r"<!--.*?(?:-->|\Z)", "", text, flags=re.DOTALL).splitlines():
        marker = re.match(r"^ {0,3}(`{3,}|~{3,})(.*)$", line)
        if fence:
            if marker and marker[1][0] == fence[0] and len(marker[1]) >= len(fence) and not marker[2].strip():
                fence = None
        elif marker and (marker[1][0] == "~" or "`" not in marker[2]):
            fence = marker[1]
        else:
            yield line


def closing_refs(body, repo):
    return sorted({
        ((match[1] or match[3] or repo).lower(), int(match[2] or match[4]))
        for line in visible_lines(body) if not line.lstrip().startswith(">")
        for match in KEYWORD.finditer(re.sub(r"(?<!`)(`+)(?!`).*?(?<!`)\1(?!`)", "", line))
    })


def section_items(text, title):
    level = None
    for line in visible_lines(text):
        heading = HEADING.match(line)
        if heading:
            if level and len(heading[1]) <= level:
                level = None
            if title(heading[2]):
                level = len(heading[1])
        elif level and (item := ITEM.match(line)):
            yield item[1]


def scope(issue, comments):
    body = issue.get("body") or ""
    targets = list(section_items(body, lambda name: name.casefold() in {"targets", "satisfies"}))
    items = {f"T{index}": target for index, target in enumerate(targets, 1)}
    for comment in comments:
        text = comment.get("body") or ""
        bullets = list(section_items(text, DIAGNOSIS.search))
        for line in visible_lines(text):
            if CAUSE.match(line) and line not in bullets:
                bullets.append(line)
        for index, cause in enumerate(bullets, 1):
            items[f"C{comment['id']}.{index}"] = cause
    return items


def snapshot(issue, comments):
    data = [issue.get("body"), [(c["id"], c.get("body")) for c in comments]]
    return hashlib.sha256(json.dumps(data, ensure_ascii=False).encode()).hexdigest()


def table(text):
    active = False
    found = False
    rows = {}
    for line in visible_lines(text):
        if heading := HEADING.match(line):
            active = heading[2] == "Closure Proof Table"
            if active and found:
                raise ValueError("duplicate Closure Proof Table")
            found |= active
        elif active and line.startswith("|"):
            if line == HEADER or re.fullmatch(r"[ |:-]+", line):
                continue
            fields = [cell.strip() for cell in line.strip().strip("|").split("|")]
            if len(fields) != 5 or not all(fields):
                raise ValueError("malformed Closure Proof Table row")
            issue, item, *values = fields
            if (issue, item) in rows:
                raise ValueError(f"duplicate proof row {issue} {item}")
            rows[issue, item] = values
    return rows


def approved(comments, pr_url, head, item):
    prefix = f"Closure override {pr_url} @ {head} {item}: "
    return any(
        comment.get("author_association") == "OWNER"
        and any(line.startswith(prefix) and len(line.removeprefix(prefix).strip()) >= 20
                for line in visible_lines(comment.get("body") or ""))
        for comment in comments
    )


def graph_ids(evidence):
    return set(re.findall(r"\bid=([\w-]{12,})\b", evidence))


def graph_proof_inputs(key, rows, comments, pr_url, head):
    overridden = {
        item for item in (f"graph-{name}" for name in GRAPH)
        if rows[key, item][1] == "UNVERIFIED" and approved(comments, pr_url, head, item)
    }
    roots = [graph_ids(rows[key, f"graph-{role}"][2]) for role in ("workitem", "goal")]
    return roots, overridden


def graph_scope_errors(key, rows, observed, overridden):
    errors = []
    for category, ids in observed.items():
        item = f"graph-{category}"
        evidence = rows[key, item][2]
        if item not in overridden and (graph_ids(evidence) != ids or (
            not ids and not re.search(r"\bobserved=none(?:\s|$)", evidence)
        )):
            errors.append(f"{item} UNVERIFIED: current connected IDs differ from the proof")
        if item in overridden and ids:
            errors.append(f"{item} UNVERIFIED: current connected IDs require a disposition")
    return errors


def graph_snapshot(payload):
    def canonical(value):
        return json.dumps(value, sort_keys=True, ensure_ascii=False, separators=(",", ":"))

    snapshot = {}
    for role in ("workitem", "goal"):
        result = payload[role]
        walk = result["walk"]
        snapshot[role] = {
            "entity": result["entity"],
            "root": walk["entity"],
            "connected": {
                group: sorted(nodes, key=canonical)
                for group, nodes in walk["connected"].items()
            },
        }
    return hashlib.sha256(canonical(snapshot).encode()).hexdigest()


def graph_snapshot_errors(key, rows, digest):
    evidence = rows[key, "graph-workitem"][2]
    if re.findall(r"(?:^|\s)graph-sha256=(\S+)", evidence) != [digest]:
        return ["graph snapshot differs from the reviewed data or is missing"]
    return []


def read_graph(key, roots, overridden):
    if any(len(ids) != 1 for ids in roots) or roots[0] == roots[1]:
        return {}, None, ["graph roots UNVERIFIED: require distinct WorkItem and Goal IDs"]
    workitem_id, goal_id = (next(iter(ids)) for ids in roots)
    command = Path(__file__).resolve().parents[1] / "tortoise-graph.sh"
    repo, number = key.rsplit("#", 1)
    issue_url = f"https://github.com/{repo}/issues/{number}"
    errors = []
    waive_args = [
        f"--waive-{role}-entity" for role in ("workitem", "goal")
        if f"graph-{role}" in overridden
    ]
    try:
        payload = json.loads(subprocess.check_output(
            ["bash", str(command), "closure-read", *waive_args, workitem_id, goal_id],
            stderr=subprocess.DEVNULL, timeout=120, text=True,
        ))
        connected = {}
        for role, node_id, kind in (
            ("workitem", workitem_id, "core:WorkItem"), ("goal", goal_id, "core:goal")
        ):
            result = payload[role]
            entity = result["entity"]
            item = f"graph-{role}"
            if entity is None:
                if item not in overridden:
                    errors.append(f"{item} UNVERIFIED: entity lookup unavailable")
            elif entity.get("id") != node_id or entity.get("objectKind") != kind:
                errors.append(f"{item} UNVERIFIED: unexpected root identity")
            walk = result["walk"]
            walked_root = walk["entity"]
            if (walked_root["id"] != node_id or walked_root.get("objectKind", kind) != kind
                    or walk.get("degraded") or walk.get("truncated")
                    or not isinstance(walk["connected"], dict) or not walk["connected"]):
                raise ValueError("incomplete walk")
            if role == "workitem":
                backlink_root = entity if entity is not None else walked_root
                backlink_fields = ("url", "sourceUrl", "description")
                if (entity is not None or any(backlink_root.get(field) for field in backlink_fields)) and not any(
                    re.search(re.escape(issue_url) + r"(?![A-Za-z0-9_/])",
                              str(backlink_root.get(field, "")), re.IGNORECASE)
                    for field in backlink_fields
                ):
                    errors.append("graph-workitem UNVERIFIED: WorkItem is missing the exact issue backlink")
            for group in walk["connected"].values():
                if not isinstance(group, list):
                    raise ValueError("invalid neighbor group")
            connected[role] = [node for group in walk["connected"].values() for node in group]

        if not all(any(
            (node.get("_from"), node.get("_to")) == (goal_id, workitem_id)
            and str(node.get("_relationship", "")).casefold() == "haspart"
            for node in neighbors
        ) for neighbors in connected.values()):
            errors.append("graph UNVERIFIED: WorkItem-to-Goal relationship missing")

        observed = {item: set() for item in ("siblings", "children", "decisions", "gaps")}
        neighbors = connected["workitem"] + connected["goal"]
        decisions = {node["id"] for node in neighbors if node.get("eventKind") == "decision"}
        for node in neighbors:
            node_id = node["id"]
            if not isinstance(node_id, str) or not node_id:
                raise ValueError("missing neighbor identity")
            if node_id in {workitem_id, goal_id}:
                continue
            endpoints = {node["_from"], node["_to"]}
            relationship = node["_relationship"].casefold()
            if not relationship or node_id not in endpoints or not all(
                isinstance(endpoint, str) and endpoint for endpoint in endpoints
            ):
                raise ValueError("incomplete neighbor relationship")
            categories = []
            if (node.get("objectKind") == "core:WorkItem" and relationship == "haspart"
                    and node["_to"] == node_id):
                if node["_from"] == goal_id:
                    categories.append("siblings")
                if node["_from"] == workitem_id:
                    categories.append("children")
            if node_id in decisions or (relationship == "selectedin" and decisions & endpoints):
                categories.append("decisions")
            point_kind = str(node.get("pointKind") or "").casefold().rsplit(":", 1)[-1]
            gap = (point_kind in {"gap", "nand"}
                   or relationship in {"nand", "mutuallyexclusive", "refutes"})
            dependency = relationship == "dependson" and node["_from"] in {workitem_id, goal_id}
            if point_kind or gap or relationship in {"coherence", "dependson"}:
                categories.append("gaps")
            for category in categories:
                observed[category].add(node_id)
                status = str(node.get("status", "")).casefold()
                terminal = status in {"resolved", "closed", "retracted", "deprecated", "superseded"}
                if not terminal and (
                    gap
                    or (node_id in decisions and not node.get("endedAt"))
                    or (dependency and status not in {"completed", "done"})
                    or (category == "children" and status in {"blocked", "unresolved", "open"})
                ):
                    errors.append(f"graph-{category} UNRESOLVED: {node_id}")
        digest = graph_snapshot(payload)
    except (OSError, subprocess.SubprocessError, ValueError, TypeError, KeyError, AttributeError):
        return {}, None, ["graph UNVERIFIED: read-only WorkItem/Goal lookup did not establish complete connected data"]
    return observed, digest, list(dict.fromkeys(errors))


def validate(key, issue, comments, rows, pr_url, head):
    expected = scope(issue, comments)
    digest = snapshot(issue, comments)
    errors = []
    if rows.pop((key, "snapshot"), None) != ["audit", "REVIEWED", f"{head} {digest}"]:
        errors.append("missing current issue/comment snapshot or head binding")
    if not any(item.startswith("T") for item in expected):
        expected["targets"] = "No structured target declaration"
    for item in GRAPH:
        expected[f"graph-{item}"] = item
    for (row_issue, item) in rows:
        if (
            row_issue == key
            and (extra := re.fullmatch(r"C(\d+)\.reviewer\.\d+", item))
            and any(str(comment["id"]) == extra[1] for comment in comments)
        ):
            expected[item] = item
    for item in expected:
        row = rows.pop((key, item), None)
        if row is None:
            errors.append(f"{item} is missing")
            continue
        kind, status, evidence = row
        expected_kind = {"graph"} if item.startswith("graph-") else {"live", "unit"}
        if item == "targets":
            expected_kind = {"audit"}
        if kind not in expected_kind or len(evidence) < 20 or evidence.lower() in {"unavailable evidence", "no evidence provided"}:
            errors.append(f"{item} has invalid scope or missing concrete evidence")
            continue
        if item == "targets":
            allowed = set()
        elif item.startswith("graph-"):
            allowed = {"CLEAR"}
            label = {"graph-workitem": "WorkItem", "graph-goal": "Parent Goal"}.get(item)
            if label:
                canonical = re.findall(
                    rf"^\s*[-*]\s+\*\*{label}:\*\*\s+`?([\w-]+)",
                    issue.get("body") or "", re.MULTILINE,
                )
                measured_ids = graph_ids(evidence)
                if len(measured_ids) != 1 or (canonical and set(canonical) != measured_ids):
                    errors.append(f"{item} requires its canonical graph ID")
                    continue
        else:
            allowed = {"PROVEN_E2E"}
            if kind == "unit" and expected[item].lstrip().startswith("[unit]"):
                allowed.add("PROVEN_UNIT_ONLY")
        if status in allowed:
            if status.startswith("PROVEN_") and not all(
                re.search(rf"\b{field}=\S", evidence) for field in ("run", "env", "observed")
            ):
                errors.append(f"{item} requires run=, env= and observed= evidence")
            elif status == "CLEAR" and (not re.search(r"\bsource=\S", evidence) or not re.search(r"\b(?:id|observed)=\S", evidence)):
                errors.append(f"{item} requires its measured graph source")
            continue
        waivable = status == "UNVERIFIED" or (kind == "live" and status == "PROVEN_UNIT_ONLY")
        if waivable and approved(comments, pr_url, head, item):
            continue
        errors.append(f"{item} is {status}")
    return errors


def gh(*args):
    env = {key: val for key, val in os.environ.items() if key != "GH_REPO"}
    output = subprocess.check_output(["gh", *args],
                                     env=env, timeout=60, text=True, stderr=subprocess.PIPE)
    return json.loads(output)


def recorded_artifact(endpoint, list_endpoint, artifact_id):
    try:
        return gh("api", endpoint)
    except subprocess.CalledProcessError as exc:
        if not (exc.stderr or "").strip().endswith("(HTTP 404)"):
            raise
        # GitHub also returns 404 for inaccessible resources. Verify that the
        # artifact is absent from the readable PR collection before re-reviewing.
        pages = gh("api", "--paginate", "--slurp", f"{list_endpoint}?per_page=100")
        if not isinstance(pages, list) or not pages or not all(isinstance(page, list) for page in pages):
            raise ValueError("could not verify the recorded closure artifact listing")
        ids = [artifact["id"] for page in pages for artifact in page]
        if any(type(identifier) is not int for identifier in ids):
            raise ValueError("invalid ID in the recorded closure artifact listing")
        if int(artifact_id) in ids:
            raise
        raise ReviewRequired("the recorded closure artifact is missing") from exc


def recorded_table(record_file, repo, pr, head):
    if not record_file:
        raise ReviewRequired("a fresh closure review is required at the current head")
    record = json.loads(Path(record_file).read_text(encoding="utf-8"))
    if (
        record.get("head_sha") != head
        or record.get("verdict") != "clean"
        or record.get("repo", "").casefold() != repo.casefold()
        or record.get("pr") != pr
    ):
        raise ReviewRequired("the closure review record must be clean, current and bound to this PR")
    ref = record.get("evidence", "")
    endpoint = f"repos/{repo}"
    if match := re.fullmatch(r"comment:(\d+)", ref):
        artifact = recorded_artifact(
            f"{endpoint}/issues/comments/{match[1]}", f"{endpoint}/issues/{pr}/comments", match[1]
        )
        expected = f"https://api.github.com/{endpoint}/issues/{pr}"
        if artifact.get("issue_url", "").casefold() != expected.casefold():
            raise ValueError("the recorded closure artifact belongs to another PR")
    elif match := re.fullmatch(r"review:(\d+)", ref):
        artifact = recorded_artifact(
            f"{endpoint}/pulls/{pr}/reviews/{match[1]}", f"{endpoint}/pulls/{pr}/reviews", match[1]
        )
    elif match := re.fullmatch(r"review-comment:(\d+)", ref):
        artifact = recorded_artifact(
            f"{endpoint}/pulls/comments/{match[1]}", f"{endpoint}/pulls/{pr}/comments", match[1]
        )
        expected = f"https://api.github.com/{endpoint}/pulls/{pr}"
        if artifact.get("pull_request_url", "").casefold() != expected.casefold():
            raise ValueError("the recorded closure artifact belongs to another PR")
    else:
        raise ReviewRequired("a fresh closure review with a recorded GitHub artifact is required")
    rows = table(artifact["body"])
    if record.get("closure_proof_sha256") != proof_digest(rows):
        raise ReviewRequired("the recorded Closure Proof Table has changed")
    return rows


def proof_digest(rows):
    normalized = sorted((issue, item, values) for (issue, item), values in rows.items())
    return hashlib.sha256(json.dumps(normalized, ensure_ascii=False).encode()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["inventory", "check", "extract", "classify", "graph-snapshot"])
    parser.add_argument("--repo")
    parser.add_argument("--pr", type=int)
    parser.add_argument("--head")
    parser.add_argument("--body-file")
    parser.add_argument("--tsv", action="store_true")
    parser.add_argument("--pr-body-proof", action="store_true")
    parser.add_argument("--read-graph", action="store_true")
    parser.add_argument("--record")
    parser.add_argument("--print-digest", action="store_true")
    args = parser.parse_args()
    text = sys.stdin.read() if args.mode != "inventory" and not args.pr_body_proof else ""
    if args.tsv:
        escapes = {"n": "\n", "r": "\r", "t": "\t", "\\": "\\"}
        text = re.sub(r"\\([nrt\\])", lambda match: escapes[match[1]], text)
    if args.mode == "graph-snapshot":
        print(graph_snapshot(json.loads(text)))
        return 0
    if args.mode == "extract":
        rows = table(text)
        if rows:
            print("## Closure Proof Table\n")
            print(HEADER)
            print("| --- | --- | --- | --- | --- |")
            for (issue, item), values in rows.items():
                print("| " + " | ".join([issue, item, *values]) + " |")
        return 0

    if args.mode == "classify":
        if not re.fullmatch(REPO, args.repo or ""):
            raise ValueError("repo is required")
        print("closing" if closing_refs(text, args.repo) else "nonclosing")
        return 0

    if not re.fullmatch(REPO, args.repo or "") or not args.pr:
        raise ValueError("repo and PR number are required")
    if args.body_file:
        with open(args.body_file, encoding="utf-8") as handle:
            body = handle.read()
    else:
        result = gh("pr", "view", str(args.pr), "--repo", args.repo, "--json", "body,headRefOid")
        if args.head and result["headRefOid"] != args.head:
            raise ValueError("PR head changed")
        args.head = result["headRefOid"]
        body = result["body"] or ""
    if not re.fullmatch(r"[a-f0-9]{40}", args.head or ""):
        raise ValueError("full head is required")
    refs = closing_refs(body, args.repo)
    if not refs:
        return 0
    rows = table(body if args.pr_body_proof else text) if args.mode == "check" else {}
    digest = proof_digest(rows) if args.print_digest else ""
    reviewed = None
    review_errors = []
    if args.record is not None:
        try:
            reviewed = recorded_table(args.record, args.repo, args.pr, args.head)
        except ReviewRequired as exc:
            review_errors.append(str(exc))
    errors = []
    for repo, number in refs:
        endpoint = f"repos/{repo}/issues/{number}"
        issue = gh("api", endpoint)
        if "pull_request" in issue:
            raise ValueError(f"{repo}#{number} refers to a PR, not a closure issue")
        comments = [comment for page in gh("api", "--paginate", "--slurp", endpoint + "/comments?per_page=100")
                    for comment in page]
        key = f"{repo}#{number}"
        if args.mode == "inventory":
            print(f"{key} snapshot {args.head} {snapshot(issue, comments)}")
            for item, description in scope(issue, comments).items():
                print(f"{item}: {description}")
            print(f"Review all issue comments at https://github.com/{repo}/issues/{number}")
        else:
            pr_url = f"https://github.com/{args.repo}/pull/{args.pr}"
            proof_rows = {row: values for row, values in rows.items() if row[0] == key}
            failures = validate(key, issue, comments, rows, pr_url, args.head)
            if not failures and (args.read_graph or args.record is not None):
                roots, overridden = graph_proof_inputs(key, proof_rows, comments, pr_url, args.head)
                observed, graph_digest, failures = read_graph(key, roots, overridden)
                failures.extend(graph_scope_errors(key, proof_rows, observed, overridden))
                if args.record is None and not failures:
                    failures.extend(graph_snapshot_errors(key, proof_rows, graph_digest))
            if reviewed is not None:
                reviewed_rows = {row: values for row, values in reviewed.items() if row[0] == key}
                recorded_failures = validate(key, issue, comments, reviewed, pr_url, args.head)
                if not failures and not recorded_failures:
                    recorded_roots, recorded_overrides = graph_proof_inputs(
                        key, reviewed_rows, comments, pr_url, args.head
                    )
                    if recorded_roots != roots or recorded_overrides != overridden:
                        recorded_failures.append("graph roots or waivers differ from current proof")
                    else:
                        recorded_failures.extend(graph_scope_errors(key, reviewed_rows, observed, overridden))
                        if not recorded_failures:
                            recorded_failures.extend(graph_snapshot_errors(key, reviewed_rows, graph_digest))
                review_errors.extend(f"{key}: {error}" for error in recorded_failures)
            errors.extend(f"{key}: {error}" for error in failures)
    if rows:
        errors.append("unexpected Closure Proof Table rows")
    if errors:
        raise ValueError("; ".join(errors) + ". Use Refs and file follow-up work for gaps.")
    if reviewed:
        review_errors.append("unexpected rows in recorded review table")
    if review_errors:
        raise ReviewRequired("; ".join(review_errors))
    if digest:
        print(digest)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except ReviewRequired as exc:
        print(f"Fresh closure review required: {exc}", file=sys.stderr)
        sys.exit(5)
    except (ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError) as exc:
        detail = getattr(exc, "stderr", None)
        if detail:
            print(detail.rstrip(), file=sys.stderr)
        sys.exit(f"Closure proof UNVERIFIED: {exc}")
