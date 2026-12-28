"""Small deterministic fixtures for the premature-close regression."""

from pathlib import Path
from runpy import run_path

import pytest

PROOF = run_path(str(Path(__file__).resolve().parents[1] / "scripts/lib/closure-proof.py"))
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
    errors = PROOF["graph_read_errors"](KEY, rows, COMMENTS, URL, HEAD)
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
