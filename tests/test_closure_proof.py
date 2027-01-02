"""Small deterministic fixtures for the premature-close regression."""

from pathlib import Path
from runpy import run_path

import pytest

ROOT = Path(__file__).resolve().parents[1]

PROOF = run_path(str(ROOT / "scripts/lib/closure-proof.py"))
ISSUE = {
    "body": "### Targets\n- Drain below low-water.\n- [unit] Preserve the report.\n"
    "### Context\n- This bullet is out of scope."
}
COMMENTS = [{
    "id": 8106548096,
    "body": "## Why this is still wedged — root-cause diagnosis\n### (b) Three bugs\n"
    "1. Escaping timeout\n2. Plateau cooldown\n3. FTS compaction\n",
}]
KEY = "owner/repo#17485"
HEAD = "a" * 40
URL = "https://github.com/owner/repo/pull/17500"
MEASURED = "run=tests/drain env=staging observed=reached low-water in 8 minutes"


def compliant_rows(comments):
    rows = {
        (KEY, item): ["live", "PROVEN_E2E", MEASURED]
        for item in PROOF["scope"](ISSUE, comments)
    }
    digest = PROOF["snapshot"](ISSUE, comments)
    rows[(KEY, "snapshot")] = ["audit", "REVIEWED", f"{HEAD} {digest}"]
    for item in PROOF["GRAPH"]:
        evidence = "source=two-hop-read observed=none"
        if item in {"workitem", "goal"}:
            evidence = f"source=two-hop-read id=123456789-{item}"
        rows[(KEY, f"graph-{item}")] = ["graph", "CLEAR", evidence]
    return rows


def test_inventory_captures_standard_targets_and_numbered_diagnosis():
    assert list(PROOF["scope"](ISSUE, COMMENTS)) == [
        "T1", "T2", "C8106548096.1", "C8106548096.2", "C8106548096.3",
    ]
    assert PROOF["closing_refs"](
        "This also _Closes #17485_. Fixes Other/Repo#19.\n"
        "Closes https://github.com/other/repo/issues/42\n"
        "foo_closes #2 and _Closes_ #3\n\n```\nCloses #5\n```", "Owner/Repo"
    ) == [("other/repo", 19), ("other/repo", 42), ("owner/repo", 17485)]


@pytest.mark.parametrize("span", ["```Closes #123```", "```x ` Closes #123 ` y```"])
def test_inline_code_span_does_not_hide_later_closing_reference(span):
    body = f"{span}\n\nCloses #5029"
    assert PROOF["closing_refs"](body, "owner/repo") == [("owner/repo", 5029)]


@pytest.mark.parametrize(
    ("item", "replacement", "error"),
    [
        ("T1", None, "T1 is missing"),
        ("T1", ["unit", "PROVEN_UNIT_ONLY", MEASURED], "T1 is PROVEN_UNIT_ONLY"),
        ("C8106548096.2", ["live", "UNRESOLVED", "Cooldown defect still reproduces"], "is UNRESOLVED"),
        ("graph-gaps", ["graph", "UNVERIFIED", "The graph did not return a usable result"], "is UNVERIFIED"),
    ],
)
def test_blocks_incomplete_closure(item, replacement, error):
    rows = compliant_rows(COMMENTS)
    if replacement is None:
        del rows[(KEY, item)]
    else:
        rows[(KEY, item)] = replacement
    assert any(error in failure for failure in PROOF["validate"](KEY, ISSUE, COMMENTS, rows, URL, HEAD))


def test_accepts_current_review_and_explicit_unit_target():
    rows = compliant_rows(COMMENTS)
    rows[(KEY, "T2")] = ["unit", "PROVEN_UNIT_ONLY", "run=pytest env=local observed=report preserved"]
    assert PROOF["validate"](KEY, ISSUE, COMMENTS, rows, URL, HEAD) == []


def test_override_must_come_from_owner_and_name_current_head_and_item():
    approval = {
        "id": 123,
        "author_association": "OWNER",
        "body": f"Closure override {URL} @ {HEAD} graph-gaps: The graph is retired and cannot be queried.",
    }
    comments = [*COMMENTS, approval]
    rows = compliant_rows(comments)
    rows[(KEY, "graph-gaps")] = ["graph", "UNVERIFIED", "The graph cannot be reached"]
    assert PROOF["validate"](KEY, ISSUE, comments, rows.copy(), URL, HEAD) == []
    approval["author_association"] = "MEMBER"
    assert "graph-gaps is UNVERIFIED" in PROOF["validate"](KEY, ISSUE, comments, rows, URL, HEAD)


def test_snapshot_invalidates_when_diagnosis_changes():
    rows = compliant_rows(COMMENTS)
    edited = [{**COMMENTS[0], "body": COMMENTS[0]["body"] + "4. New drain blocker"}]
    errors = PROOF["validate"](KEY, ISSUE, edited, rows, URL, HEAD)
    assert "missing current issue/comment snapshot or head binding" in errors
    assert "C8106548096.4 is missing" in errors


def test_unreachable_graph_cannot_pass_on_review_claim(monkeypatch):
    rows = compliant_rows(COMMENTS)
    subprocess = PROOF["subprocess"]

    def unreachable(*args, **kwargs):
        raise subprocess.CalledProcessError(4, args[0])

    monkeypatch.setattr(subprocess, "check_output", unreachable)
    roots, waivers = PROOF["graph_proof_inputs"](KEY, rows, COMMENTS, URL, HEAD)
    _, _, errors = PROOF["read_graph"](KEY, roots, waivers)
    assert len(errors) == 1
    assert errors[0].startswith("graph UNVERIFIED")


def test_recorded_table_cannot_be_replaced_same_head(monkeypatch, tmp_path):
    import json

    recorded_table = PROOF["recorded_table"]
    table = (
        f"## Closure Proof Table\n| {KEY} | T1 | live | PROVEN_E2E | {MEASURED} |\n"
    )
    record = tmp_path / "review.json"
    record.write_text(json.dumps({
        "head_sha": HEAD,
        "verdict": "clean",
        "repo": "owner/repo",
        "pr": 17500,
        "evidence": "comment:99",
        "closure_proof_sha256": PROOF["proof_digest"](PROOF["table"](table)),
    }))
    artifact = {"body": table, "issue_url": "https://api.github.com/repos/owner/repo/issues/17500"}
    monkeypatch.setitem(recorded_table.__globals__, "gh", lambda *args: artifact)
    assert recorded_table(record, "owner/repo", 17500, HEAD)
    artifact["body"] = table.replace("staging", "production")
    with pytest.raises(ValueError, match="Table has changed"):
        recorded_table(record, "owner/repo", 17500, HEAD)


@pytest.mark.parametrize(("kind", "artifact_path", "list_path", "error", "pages", "expected_stderr"), [
    ("comment", "issues/comments/99", "issues/17500/comments", "gh: Not Found (HTTP 404)", [[]], None),
    ("review", "pulls/17500/reviews/99", "pulls/17500/reviews", "gh: Not Found (HTTP 404)", [[{"id": 12}]], None),
    ("review-comment", "pulls/comments/99", "pulls/17500/comments", "gh: Not Found (HTTP 404)", [[]], None),
    ("comment", "issues/comments/99", "issues/17500/comments", "gh: Not Found (HTTP 404)", [[], [{"id": 99}]], "gh: Not Found (HTTP 404)"),
    ("comment", "issues/comments/99", "issues/17500/comments", "gh: Not Found (HTTP 404)", None, "gh: Forbidden (HTTP 403)"),
    ("comment", "issues/comments/99", "issues/17500/comments", "gh: Forbidden (HTTP 403)", None, "gh: Forbidden (HTTP 403)"),
    ("comment", "issues/comments/99", "issues/17500/comments", "dial tcp: i/o timeout", None, "dial tcp: i/o timeout"),
])
def test_missing_recorded_artifact_requires_fresh_review(
    monkeypatch, tmp_path, kind, artifact_path, list_path, error, pages, expected_stderr
):
    import json

    record = tmp_path / "review.json"
    record.write_text(json.dumps({
        "head_sha": HEAD, "verdict": "clean", "repo": "owner/repo", "pr": 17500,
        "evidence": f"{kind}:99", "closure_proof_sha256": PROOF["proof_digest"]({}),
    }))
    subprocess = PROOF["subprocess"]

    artifact_call = ["gh", "api", f"repos/owner/repo/{artifact_path}"]
    list_call = ["gh", "api", "--paginate", "--slurp", f"repos/owner/repo/{list_path}?per_page=100"]
    calls = []

    def github(command, **kwargs):
        calls.append(command)
        if command == artifact_call:
            raise subprocess.CalledProcessError(1, command, stderr=error)
        if pages is None:
            raise subprocess.CalledProcessError(1, command, stderr="gh: Forbidden (HTTP 403)")
        return json.dumps(pages)

    monkeypatch.setattr(subprocess, "check_output", github)
    expected = PROOF["ReviewRequired"] if expected_stderr is None else subprocess.CalledProcessError
    with pytest.raises(expected) as caught:
        PROOF["recorded_table"](record, "owner/repo", 17500, HEAD)
    expected_calls = [artifact_call, list_call] if error.endswith("(HTTP 404)") else [artifact_call]
    assert calls == expected_calls
    if expected_stderr is not None:
        assert caught.value.stderr == expected_stderr
        assert caught.value.cmd == (list_call if expected_stderr != error else artifact_call)


@pytest.mark.parametrize("landing", [False, True])
def test_check_rejects_unlisted_connected_decision(monkeypatch, tmp_path, landing):
    payload = graph_payload()
    payload["goal"]["walk"]["connected"]["events"] = [{
        "id": "decision-123456789", "eventKind": "decision", "endedAt": "2026-12-31T00:00:00Z",
        "_from": "123456789-goal", "_to": "decision-123456789", "_relationship": "related",
    }]
    with pytest.raises(ValueError, match="graph-decisions"):
        check_graph(monkeypatch, tmp_path, payload, landing=landing)


def test_check_waives_only_the_unavailable_goal_entity(monkeypatch, tmp_path):
    payload = graph_payload()
    payload["goal"]["entity"] = None
    approval = {
        "id": 123, "author_association": "OWNER",
        "body": f"Closure override {URL} @ {HEAD} graph-goal: Goal entity unavailable.",
    }
    assert check_graph(monkeypatch, tmp_path, payload, approval=approval) == 0
    payload["workitem"]["entity"]["url"] = "https://github.com/owner/repo/issues/1"
    with pytest.raises(ValueError, match="exact issue backlink"):
        check_graph(monkeypatch, tmp_path, payload, approval=approval)


def graph_payload():
    workitem = {"id": "123456789-workitem", "objectKind": "core:WorkItem",
                "url": "https://github.com/owner/repo/issues/17485"}
    goal = {"id": "123456789-goal", "objectKind": "core:goal"}
    edge = {"_from": goal["id"], "_to": workitem["id"], "_relationship": "hasPart"}
    return {
        "workitem": {"entity": workitem, "walk": {
            "entity": workitem, "connected": {"structural": [{**goal, **edge}]}}},
        "goal": {"entity": goal, "walk": {
            "entity": goal, "connected": {"structural": [{**workitem, **edge}]}}},
    }


def check_graph(monkeypatch, tmp_path, payload, *, approval=None, landing=False, graph_ids=None, reviewed_graph_ids=None, reviewed_payload=None):
    import io
    import json
    import sys
    from copy import deepcopy

    comments = [*COMMENTS, approval] if approval else COMMENTS
    rows = compliant_rows(comments)
    for item, identifier in (graph_ids or {}).items():
        rows[KEY, item][2] = f"source=two-hop-read id={identifier} observed=nonblocking"
    if approval:
        rows[KEY, "graph-goal"][1] = "UNVERIFIED"
    if not landing:
        rows[KEY, "graph-workitem"][2] += f" graph-sha256={PROOF['graph_snapshot'](payload)}"
    table = "## Closure Proof Table\n" + "\n".join(
        "| " + " | ".join([issue, item, *values]) + " |"
        for (issue, item), values in rows.items()
    )
    body = tmp_path / "body"
    body.write_text("Closes #17485\n\n" + table)
    main = PROOF["main"]
    monkeypatch.setitem(main.__globals__, "gh", lambda *args: [comments] if "--paginate" in args else ISSUE)
    monkeypatch.setenv("TORTOISE_GRAPH_EP", "https://unused.test/mcp/")
    monkeypatch.setenv("TORTOISE_GRAPH_KEY", "fixture")
    client = run_path(str(ROOT / "scripts/tortoise_graph_client.py"))["main"]

    def graph_tool(name, args, **kwargs):
        field = "entity" if name in {"tortoise_get", "tortoise_get_entity"} else "walk"
        identifier = next(args[key] for key in ("id_or_url", "node_id_or_query", "id", "node_id") if key in args)
        role = identifier.rsplit("-", 1)[-1]
        value = payload[role][field]
        if value is None:
            raise SystemExit(4)
        if field == "walk" and not args.get("include_content"):
            value = deepcopy(value)
            for nodes in value["connected"].values():
                for node in nodes:
                    node.pop("content", None)
        return json.dumps(value)

    monkeypatch.setitem(client.__globals__, "tool", graph_tool)
    monkeypatch.setitem(client.__globals__, "_configure_route", lambda: None)

    def closure_command(command, **kwargs):
        from contextlib import redirect_stdout

        output = io.StringIO()
        with redirect_stdout(output):
            try:
                status = client(command[2:])
            except SystemExit as exc:
                status = exc.code
        if status:
            raise PROOF["subprocess"].CalledProcessError(status, command)
        return output.getvalue()

    monkeypatch.setattr(PROOF["subprocess"], "check_output", closure_command)
    argv = ["closure-proof.py", "check", "--repo", "owner/repo", "--pr", "17500",
            "--head", HEAD, "--body-file", str(body)]
    if landing:
        argv += ["--pr-body-proof", "--record", "review.json"]
        reviewed = compliant_rows(comments) if reviewed_graph_ids is not None else rows.copy()
        for item, identifier in (reviewed_graph_ids or {}).items():
            reviewed[KEY, item][2] = f"source=two-hop-read id={identifier} observed=nonblocking"
        digest = PROOF["graph_snapshot"](payload if reviewed_payload is None else reviewed_payload)
        reviewed[KEY, "graph-workitem"] = [
            *reviewed[KEY, "graph-workitem"][:2],
            f"{reviewed[KEY, 'graph-workitem'][2]} graph-sha256={digest}",
        ]
        monkeypatch.setitem(main.__globals__, "recorded_table", lambda *args: reviewed.copy())
    else:
        argv += ["--read-graph"]
    monkeypatch.setattr(sys, "argv", argv)
    monkeypatch.setattr(sys, "stdin", io.StringIO(table))
    return main()


def test_landing_refuses_unreadable_walk(monkeypatch, tmp_path):
    payload = graph_payload()
    assert check_graph(monkeypatch, tmp_path, payload, landing=True) == 0
    payload["goal"]["walk"]["truncated"] = True
    with pytest.raises(ValueError, match="graph UNVERIFIED"):
        check_graph(monkeypatch, tmp_path, payload, landing=True)


@pytest.mark.parametrize("defect", ["unrelated-root-edge", "live-capability-dependency"])
def test_landing_refuses_unproven_graph_relationships(monkeypatch, tmp_path, defect):
    payload = graph_payload()
    neighbors = payload["workitem"]["walk"]["connected"]["structural"]
    if defect == "unrelated-root-edge":
        neighbors[0]["_relationship"] = "references"
        error = "WorkItem-to-Goal relationship missing"
    else:
        neighbors.append({
            "id": "capability-123456789", "objectKind": "core:Capability", "status": "live",
            "_relationship": "dependsOn", "_from": "123456789-workitem", "_to": "capability-123456789",
        })
        error = "graph-gaps UNRESOLVED"
    with pytest.raises(ValueError, match=error):
        check_graph(monkeypatch, tmp_path, payload, landing=True)


def test_landing_does_not_require_completion_of_a_dependent(monkeypatch, tmp_path):
    payload = graph_payload()
    payload["workitem"]["walk"]["connected"]["structural"].append({
        "id": "following-123456789", "objectKind": "core:Capability", "status": "live",
        "_relationship": "dependsOn", "_from": "following-123456789", "_to": "123456789-workitem",
    })
    assert check_graph(monkeypatch, tmp_path, payload, landing=True,
                       graph_ids={"graph-gaps": "following-123456789"}) == 0


def test_landing_refuses_goal_walk_without_the_parent_edge(monkeypatch, tmp_path):
    payload = graph_payload()
    payload["goal"]["walk"]["connected"]["structural"].clear()
    with pytest.raises(ValueError, match="WorkItem-to-Goal relationship missing"):
        check_graph(monkeypatch, tmp_path, payload, landing=True)


def test_landing_refuses_a_blocked_child_even_if_listed(monkeypatch, tmp_path):
    payload = graph_payload()
    payload["workitem"]["walk"]["connected"]["structural"].append({
        "id": "child-123456789", "objectKind": "core:WorkItem", "status": "blocked",
        "_relationship": "hasPart", "_from": "123456789-workitem", "_to": "child-123456789",
    })
    with pytest.raises(ValueError, match="graph-children UNRESOLVED"):
        check_graph(monkeypatch, tmp_path, payload, landing=True,
                    graph_ids={"graph-children": "child-123456789"})


def test_landing_requires_disposition_for_new_connected_statement(monkeypatch, tmp_path):
    payload = graph_payload()
    payload["goal"]["walk"]["connected"]["points"] = [{
        "id": "statement-123456789", "pointKind": "core:statement", "status": "live",
        "_from": "123456789-goal", "_to": "statement-123456789", "_relationship": "related",
        "content": "The production drain metrics were recalculated.",
    }]
    with pytest.raises(ValueError, match="graph-gaps UNVERIFIED"):
        check_graph(monkeypatch, tmp_path, payload, landing=True)
    assert check_graph(monkeypatch, tmp_path, payload, landing=True,
                       graph_ids={"graph-gaps": "statement-123456789"}) == 0


def test_landing_requests_review_when_only_recorded_graph_scope_is_stale(monkeypatch, tmp_path):
    payload = graph_payload()
    statement = {
        "id": "statement-123456789", "pointKind": "core:statement", "status": "live",
        "_from": "123456789-goal", "_to": "statement-123456789", "_relationship": "related",
    }
    payload["goal"]["walk"]["connected"]["points"] = [statement]
    reviewed = {"graph-gaps": "statement-123456789"}
    with pytest.raises(PROOF["ReviewRequired"], match="graph-gaps.*current connected IDs"):
        check_graph(monkeypatch, tmp_path, payload, landing=True,
                    graph_ids=reviewed, reviewed_graph_ids={})
    with pytest.raises(ValueError, match="graph-gaps.*current connected IDs") as exc:
        check_graph(monkeypatch, tmp_path, payload, landing=True, reviewed_graph_ids=reviewed)
    assert not isinstance(exc.value, PROOF["ReviewRequired"])

    statement["pointKind"] = "core:gap"
    with pytest.raises(ValueError, match="graph-gaps UNRESOLVED") as exc:
        check_graph(monkeypatch, tmp_path, payload, landing=True,
                    graph_ids=reviewed, reviewed_graph_ids={})
    assert not isinstance(exc.value, PROOF["ReviewRequired"])


def test_landing_requests_review_when_connected_content_changes(monkeypatch, tmp_path):
    from copy import deepcopy

    payload = graph_payload()
    statement = {
        "id": "statement-123456789", "pointKind": "core:statement", "status": "live",
        "content": "The production prerequisite was satisfied.",
        "_from": "123456789-goal", "_to": "statement-123456789", "_relationship": "related",
    }
    payload["goal"]["walk"]["connected"]["points"] = [statement]
    reviewed_payload = deepcopy(payload)
    ids = {"graph-gaps": statement["id"]}
    assert check_graph(monkeypatch, tmp_path, payload, landing=True, graph_ids=ids,
                       reviewed_payload=reviewed_payload) == 0

    statement["content"] = "The production prerequisite is no longer satisfied."
    with pytest.raises(PROOF["ReviewRequired"], match="graph snapshot"):
        check_graph(monkeypatch, tmp_path, payload, landing=True, graph_ids=ids,
                    reviewed_payload=reviewed_payload)
