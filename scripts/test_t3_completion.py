"""Synthetic T3 delivery replays. No user message, external verifier or remote store."""
import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

CHECK = Path(__file__).with_name("t3_completion.py")
LAUNCH = CHECK.parent / "orchestrator-harness/t3-lane-dispatch.sh"
TID = "mcp:synthetic"
REQUEST = "Publish both the red and blue entries."
CHANGE = "Replace blue with amber. Keep red."
PROOF = {
    "outcome": "Published red and amber.",
    "requests": [1, 2],
    "requirements": ["red", "amber"],
    "missing": [],
    "dependencies": [],
    "targets": [
        {"target": "red", "path": "entries", "line": 1, "quote": "red"},
        {"target": "amber", "path": "entries", "line": 2, "quote": "amber"},
    ],
}


@pytest.fixture
def lane(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    for key in list(os.environ):
        if key.startswith(("ORCH_", "T3", "GIT_", "CELL_", "CODEX_")):
            monkeypatch.delenv(key)
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setenv("T3CODE_THREAD_ID", TID)
    monkeypatch.setenv("ORCH_QUESTION_RECEIPT_REMOTE", "")
    monkeypatch.setenv("ORCH_QUESTION_RECEIPT_DIR", str(tmp_path / "gates"))
    monkeypatch.setenv("PATH", f"{tmp_path}:{os.environ['PATH']}")
    monkeypatch.setenv("O", str(tmp_path / "state"))
    monkeypatch.setenv("AGENT_INFRA_PATH", str(CHECK.parent.parent))
    Path("gates").mkdir()
    Path("state/bg").mkdir(parents=True)
    Path("state/bg/example.t3.json").write_text(json.dumps({"threadId": TID}))
    Path("entries").write_text("red\namber\n")
    subprocess.run(["git", "init", "-q"], check=True)
    subprocess.run(["git", "add", "entries"], check=True)
    subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.org",
                    "commit", "-qm", "publish"], check=True)
    show = {"thread": {"threadId": TID, "latestRunId": "r2", "status": "running",
                       "pendingRequestCount": 0, "worktreePath": str(tmp_path)},
            "messages": [{"role": "user", "runId": "r1", "text": REQUEST},
                         {"role": "assistant", "runId": "r1", "text": "Done. One green PR."},
                         {"role": "user", "runId": "r2", "text": CHANGE}]}
    Path("show").write_text(json.dumps(show))
    Path("review").write_text(json.dumps(PROOF))
    for name, body in {
        "t3": """case "$2" in
show) cat "$HOME/show";;
send) cat >/dev/null; cat "$HOME/result";;
*) exit 9;;
esac""",
        "codex": """echo "$@" >> "$HOME/argv"
cat > "$HOME/prompt"
cat "$HOME/review" """,
    }.items():
        Path(name).write_text("#!/bin/sh\n" + body + "\n")
        Path(name).chmod(0o700)
    return show


def call(*args, data=None):
    p = subprocess.run([sys.executable, str(CHECK), *args], text=True,
                       input=json.dumps(data), capture_output=True, check=False, timeout=10)
    assert p.stdout, p.stderr
    return p.returncode, json.loads(p.stdout)


@pytest.mark.parametrize("changes,gap", [
    ({"missing": ["amber entry missing"]}, "amber entry missing"),
    ({"dependencies": ["publication still pending"]}, "publication still pending"),
    ({"requests": [1]}, "request"),
    ({"targets": []}, "target"),
    ({"targets": PROOF["targets"][:1]}, "amber"),
    ({"targets": [dict(PROOF["targets"][1], quote="blue")]}, "amber"),
    ({"targets": [dict(PROOF["targets"][0], path="absent")]}, "red"),
])
def test_partial_or_unsupported(lane, changes, gap):
    Path("review").write_text(json.dumps({**PROOF, **changes}))
    rc, result = call("check")
    assert rc and gap in str(result["missing"]) and "message" not in result
    assert "continue" in result["action"].lower()


def test_verified_once_and_scope_change(lane):
    rc, result = call("check")
    assert not rc and result["status"] == "verified"
    assert "Published red and amber." in result["message"] and "entries:2" in result["message"]
    prompt = Path("prompt").read_text()
    assert REQUEST in prompt and CHANGE in prompt and "One green PR" not in prompt
    assert "--sandbox read-only" in Path("argv").read_text()
    assert "message" not in call("check")[1]
    assert len(Path("argv").read_text().splitlines()) == 1
    lane["messages"].append({"role": "user", "text": "Add green too.", "runId": "r3"})
    lane["thread"]["latestRunId"] = "r3"
    Path("show").write_text(json.dumps(lane))
    Path("review").write_text(json.dumps(dict(PROOF, missing=["green absent"])))
    rc, result = call("check")
    assert rc and "green absent" in str(result) and "message" not in result


def gate(state):
    return json.dumps({"receipt_id": "oq-test", "origin_thread_id": TID, "state": state})


def test_routing_records_are_not_global_holds(lane):
    routing = {"receipt_id": "oq-route", "state": "OPEN", "route": "RESEARCH_SOTA",
               "human_gate": False, "question": "Which approach works?"}
    preliminary = dict(routing, receipt_id="oq-preliminary", human_gate=True, route="HUMAN_APPROVAL",
                       gate_type="approval", question="")
    legacy = dict(preliminary, receipt_id="oq-legacy", route=None, degraded=True,
                  classifier_tier="DEGRADED_UNSCORED", required_workflow="Tortoise-Decide:Full")
    Path("gates/legacy.json").write_text(json.dumps(legacy))
    Path("gates/research.json").write_text(json.dumps(routing))
    Path("gates/local.json").write_text(json.dumps(dict(routing, receipt_id="oq-local", t3_thread_id=TID)))
    Path("gates/preliminary.json").write_text(json.dumps(preliminary))
    rc, result = call("check")
    assert not rc and result["status"] == "verified"

    # Submission can follow routing before the worker actually relays its reply.
    reply = {"threadId": TID, "runId": "r2", "status": "completed", "reply": result["message"]}
    for fields in ({"origin_thread_id": TID}, {"brief_text": "Choose a policy."},
                   {"brief_submitted": True}, {"human_gate": None}, {"question": None},
                   {"route": None}, {"human_gate": False, "guarded_flags": ["ux_copy"], "t3_thread_id": TID}):
        Path("gates/preliminary.json").write_text(json.dumps({**preliminary, **fields}))
        rc, result = call("wait", data=reply)
        assert rc and result["status"] == "completed" and "reply" not in result
        assert "receipt" in str(result["missing"])


def test_submission_ahead_of_shared_routing(lane, monkeypatch):
    monkeypatch.syspath_prepend(str(CHECK.parent))
    import t3_completion as completion

    row = {"receipt_id": "oq-test", "state": "OPEN", "route": "HUMAN_APPROVAL",
           "human_gate": True, "gate_type": "approval", "question": "Proceed?"}
    store = completion.questions.ReceiptStore()
    store.remote = "synthetic"
    monkeypatch.setattr(store, "_canonical_active_receipts", lambda: ([row], None))
    monkeypatch.setattr(completion.questions, "ReceiptStore", lambda: store)
    assert completion.decisions(TID) == []
    Path("gates/oq-test.json").write_text(json.dumps(dict(row, t3_thread_id=TID, brief_submitted=True)))
    with pytest.raises(completion.Gap, match="oq-test"):
        completion.decisions(TID)
    row.update(state="ANSWERED", t3_thread_id=TID)
    assert completion.decisions(TID) == [("oq-test", "ANSWERED", None)]


def test_pending_or_unknown(lane):
    lane["thread"]["pendingRequestCount"] = 1
    Path("show").write_text(json.dumps(lane))
    assert "pending" in str(call("check")[1]["missing"])
    Path("show").write_text("not json")
    assert "thread" in str(call("check")[1]["missing"])
    assert not Path("argv").exists()


def test_open_during_review_and_answer_preserved(lane):
    Path("codex").write_text(Path("codex").read_text() + f"echo '{gate('OPEN')}' > gates/g.json\n")
    rc, result = call("check")
    assert rc and "oq-test" in str(result["missing"])
    Path("codex").write_text("#!/bin/sh\ncat review\n")
    Path("gates/g.json").write_text(gate("ANSWERED"))
    assert call("check")[1]["status"] == "verified"
    assert Path("gates/g.json").read_text() == gate("ANSWERED")


def test_shared_receipts(lane, monkeypatch, tmp_path):
    remote = str(tmp_path / "remote.git")
    monkeypatch.setenv("ORCH_QUESTION_RECEIPT_REMOTE", remote)
    assert "receipt" in str(call("check")[1]["missing"])
    subprocess.run(["git", "init", "-q", "--bare", remote], check=True)
    Path("receipt.json").write_text(gate("OPEN"))
    subprocess.run(["git", "add", "receipt.json"], check=True)
    subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.org",
                    "commit", "-qm", "receipt"], check=True)
    subprocess.run(["git", "push", remote, "HEAD:refs/owner-questions/oq-test"], check=True)
    assert "oq-test" in str(call("check")[1]["missing"])
    assert not Path("argv").exists()


def test_stop_once(lane):
    data = {"session_id": "s", "turn_id": "turn", "last_assistant_message": "Done."}
    assert call("stop", data={**data, "stop_hook_active": True})[1] == {}
    assert call("stop", data={**data, "last_assistant_message": "PR opened. Testing continues."})[1] == {}
    result = call("stop", data=data)[1]
    assert result["decision"] == "block" and "evidence" in result["reason"]
    assert call("stop", data=data)[1] == {}
    assert not Path("argv").exists()


def test_send_wait_withholds_unverified_reply(lane):
    def send(text):
        Path("result").write_text(json.dumps({"threadId": TID, "runId": "r2",
                                             "status": "completed", "reply": text}))
        return subprocess.run(["bash", str(LAUNCH), "--send", "example", "-", "--wait", "--json"],
                              input="status", capture_output=True, text=True, check=False, timeout=10)
    raw = "Done. One PR merged."
    p = send(raw)
    assert p.returncode and raw not in p.stdout and "unverified" in p.stdout
    proof = call("check")[1]["message"]
    p = send(proof)
    assert not p.returncode and json.loads(p.stdout)["reply"] == proof
    assert proof not in send(proof).stdout


def test_no_review_loop_on_same_partial(lane):
    Path("review").write_text(json.dumps(dict(PROOF, missing=["amber absent"])))
    first = call("check")
    assert first[0] and "amber absent" in str(first) and call("check") == first
    assert len(Path("argv").read_text().splitlines()) == 1


def test_invalid_wait_cannot_start_a_review(lane):
    assert call("wait", data=None)[0]
    assert not Path("argv").exists()


def test_change_during_review(lane):
    lane["messages"].append({"runId": "r2", "role": "user", "text": "Also green."})
    Path("changed").write_text(json.dumps(lane))
    Path("codex").write_text(Path("codex").read_text() + "mv changed show\n")
    rc, answer = call("check")
    assert rc and "changed during review" in str(answer["missing"]) and "message" not in answer


def test_late_gate_and_changed_reply(lane):
    result = call("check")[1]
    data = {"threadId": TID, "runId": "r2", "status": "completed", "reply": result["message"]}
    assert call("wait", data=dict(data, status="failed"))[0]
    assert call("wait", data=dict(data, reply="Everything done"))[0]
    assert call("wait", data=dict(data, runId="old"))[0]
    Path("gates/g.json").write_text(gate("OPEN"))
    rc, answer = call("wait", data=data)
    assert rc and "oq-test" in str(answer["missing"]) and "reply" not in answer


def test_hook_entrypoint(lane):
    hooks = json.loads((CHECK.parents[1] / ".codex/hooks.json").read_text())
    cmd = hooks["hooks"]["Stop"][0]["hooks"][0]["command"]
    Path("scripts").mkdir()
    Path("scripts/t3_completion.py").symlink_to(CHECK)
    data = {"turn_id": "one", "last_assistant_message": "The objective is complete."}
    p = subprocess.run(["sh", "-c", cmd], input=json.dumps(data), text=True, capture_output=True,
                       timeout=10, check=True)
    assert json.loads(p.stdout)["decision"] == "block"

def test_changed_head_before_delivery_rechecks_once(lane):
    msg = call("check")[1]["message"]
    data = {"threadId": TID, "runId": "r2", "status": "completed", "reply": msg}
    subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.org",
                    "commit", "--allow-empty", "-qm", "new revision"], check=True)
    assert call("wait", data=data)[0]
    fresh = call("check")[1]["message"]
    assert fresh != msg and not call("wait", data=dict(data, reply=fresh))[0]
    assert "message" not in call("check")[1]


@pytest.mark.parametrize("field,value,gap", [
    ("blockedOnThreadWait", True, "thread wait"),
    ("pendingBackgroundTasks", [{"kind": "subagent", "taskId": "child-1"}], "child-1"),
])
def test_native_dependencies_block_check_and_wait(lane, field, value, gap):
    lane["thread"][field] = value
    original = Path("show").read_text()
    Path("show").write_text(json.dumps(lane))
    rc, result = call("check")
    assert rc and gap in str(result["missing"]) and not Path("argv").exists()
    Path("show").write_text(original)
    msg = call("check")[1]["message"]
    Path("show").write_text(json.dumps(lane))
    rc, result = call("wait", data={"threadId": TID, "runId": "r2", "status": "completed", "reply": msg})
    assert rc and gap in str(result["missing"]) and "reply" not in result
