"""Synthetic T3 delivery replays. No user message, external verifier or remote store."""
import hashlib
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
    row.pop("t3_thread_id")
    row["origin_thread_id"] = "parent"
    Path("gates/oq-test.json").write_text(json.dumps(dict(
        row, origin_thread_id="", state="OPEN", t3_thread_id=TID, brief_submitted=True,
    )))
    Path("gates/peer.json").write_text(json.dumps(dict(row, receipt_id="peer", state="OPEN")))
    with pytest.raises(completion.Gap, match="peer"):
        completion.decisions(TID)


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


@pytest.mark.parametrize("size", [1000, 1492])
def test_cli_full_window(lane, size):
    lane["messages"][1:1] = [lane["messages"][1]] * (size - 3)
    lane["thread"]["itemCount"] = size
    Path("show").write_text(json.dumps(lane))
    Path("t3").write_text("""#!/usr/bin/env python3
import json, sys
show = json.load(open('show'))
show['messages'] = show['messages'][-int(sys.argv[5]):]
print(json.dumps(show))
""")
    rc, result = call("check")
    assert not rc, result
    assert REQUEST in Path("prompt").read_text()


@pytest.mark.parametrize("change", ["missing-prefix", "ambiguous-cap", "same-text-new-id", "pending"])
def test_scope_is_not_just_text(lane, change):
    data = {"threadId": TID, "runId": "r2", "status": "completed", "reply": call("check")[1]["message"]}
    if change == "missing-prefix":
        lane["hasMore"] = True
    elif change == "ambiguous-cap":
        lane["messages"][1:1] = [lane["messages"][1]] * 997
        lane["thread"]["itemCount"] = 1900
    elif change == "same-text-new-id":
        lane["messages"][0]["runId"] = "another"
    else:
        lane["thread"]["pendingQuestionRequestIds"] = ["question"]
    Path("show").write_text(json.dumps(lane))
    assert call("wait", data=data)[0]


def test_all_decision_aliases(lane):
    for alias in [{"origin_thread_id": TID}, {"t3_surface": {"thread_id": TID}}, {"lane_id": TID}]:
        row = dict(alias, receipt_id="earlier", state="OPEN", t3_thread_id="gone")
        Path("gates/a.json").write_text(json.dumps(row))
        Path("gates/b.json").write_text(gate("ANSWERED"))
        assert "earlier" in str(call("check")[1]["missing"])
    assert not Path("argv").exists()


@pytest.fixture
def paged(lane, monkeypatch):
    monkeypatch.syspath_prepend(str(CHECK.parent))
    import t3_completion as verifier
    monkeypatch.setattr(verifier, "STATE", Path("state"))
    monkeypatch.setenv("T3_MCP_URL", "synthetic")
    thread = dict(lane["thread"], itemCount=1102, createdAt="start", updatedAt="end", projectId="project")
    items = [dict(position=i, itemId=f"i{i}", type="assistant_message") for i in range(1102)]
    for index, author, text in [(0, "agent", REQUEST), (500, "agent", "Question. Drop red?"),
                                (1101, "user", CHANGE)]:
        items[index].update(type="user_message", messageId=f"m{index}", runId="r1" if not index else "r2",
                            sourceThreadId=TID, visibility="local", createdBy=author, text=text,
                            creationSource="web" if author == "user" else "mcp", textTruncated=False)

    def read(tool, args):
        assert tool == "t3_thread_read" and args["threadId"] == TID
        if "itemId" in args:
            assert args["itemId"] == "i0" and args["textOffset"] == 7
            rows = [dict(items[0], text=REQUEST[7:], textTruncated=False)]
        elif "afterPosition" in args:
            start = args["afterPosition"] + 1
            rows = items[start:start + args["limit"]]
            if not start:
                rows[0] = dict(rows[0], text=REQUEST[:7], textTruncated=True, nextTextOffset=7)
        else:
            rows = items[-1:]
        pos = rows[-1]["position"]
        return dict(thread=dict(thread), items=rows, hasMore=pos < len(items)-1, nextPosition=pos)

    client = verifier.questions.T3ThreadClient(mcp_call=read)
    monkeypatch.setattr(verifier.questions, "T3ThreadClient", lambda: client)
    return verifier, thread, items, client


def test_paginated_assignment_and_human_change(paged):
    verifier, thread, items, _ = paged
    proof = verifier.check(TID)
    prompt = json.loads(Path("prompt").read_text()[len(verifier.REVIEW):])
    assert [m["text"] for _, m in prompt["inputs"]] == [REQUEST, CHANGE]
    assert prompt["automation"][0]["text"] == "Question. Drop red?"
    assert [m["author"] for _, m in prompt["inputs"]] == ["agent", "user"]
    # The worker's final response changes the timeline without changing intent.
    items.append(dict(position=1102, type="assistant_message", itemId="final"))
    thread.update(status="completed", updatedAt="later", itemCount=len(items))
    reply = dict(threadId=TID, runId="r2", status="completed", reply=proof["message"])
    items[0]["messageId"] = "replaced"
    with pytest.raises(verifier.Gap):
        verifier.check(TID, reply)
    items[0]["messageId"] = "m0"
    assert verifier.check(TID, reply) == proof


@pytest.mark.parametrize("fault", ["wrong-page", "stale", "truncated", "repeated", "foreign", "cursor", "offset"])
def test_refuse_incomplete_pagination(paged, fault):
    verifier, thread, items, client = paged
    original = client._mcp_call

    def changed(tool, args):
        result = original(tool, args)
        if args.get("afterPosition") == 99:
            if fault == "wrong-page":
                result["items"].pop(0)
            if fault == "stale":
                result["thread"]["updatedAt"] = "different"
            if fault == "truncated":
                result["hasMore"] = False
            if fault == "repeated":
                result["items"][0]["itemId"] = "i99"
            if fault == "cursor":
                result["nextPosition"] = 99
        if fault == "offset" and "itemId" in args:
            result["items"][0]["messageId"] = "wrong"
        return result

    if fault == "foreign":
        items[500]["sourceThreadId"] = "other"
    client._mcp_call = changed
    with pytest.raises(verifier.Gap):
        verifier.check(TID)
    assert not Path("argv").exists()


def test_refresh_after_terminal_gate_only_before_relay(lane):
    first = call("check")[1]["message"]
    reply = dict(threadId=TID, runId="r2", status="completed", reply=first)
    Path("gates/g.json").write_text(gate("OPEN"))
    assert call("wait", data=reply)[0]
    Path("gates/g.json").write_text(gate("ANSWERED"))
    assert call("wait", data=reply)[0]
    refreshed = call("check")[1]["message"]
    assert not call("wait", data=dict(reply, reply=refreshed))[0]
    Path("gates/g2.json").write_text(json.dumps(dict(json.loads(gate("WITHDRAWN")), receipt_id="oq-2")))
    assert "already issued" in str(call("check")[1])
    assert len(Path("argv").read_text().splitlines()) == 2


def test_current_workflow_evidence_and_goal_provenance(lane):
    subprocess.run(["git", "remote", "add", "origin", "https://github.com/example/lane.git"], check=True)
    head = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    observation = dict(id=17, head_sha=head, status="completed", conclusion="success",
                       run_attempt=1, repository={"full_name": "example/lane"}, name="Integration",
                       html_url="https://github.com/example/lane/actions/runs/17")
    Path("gh").write_text('#!/bin/sh\n[ "$*" = "api --hostname github.com repos/example/lane/actions/runs/17" ] || exit 1\ncat observation\n')
    Path("gh").chmod(0o700)
    target = dict(target="integration", path="@workflow/17", line=1, quote="Integration attempt 1 success")
    Path("review").write_text(json.dumps(dict(PROOF, requirements=[*PROOF["requirements"], "integration"],
                                              targets=[*PROOF["targets"], target])))
    assert call("check", "--goal-id", "goal-1")[0]
    for changed in (dict(head_sha="old"), dict(conclusion="failure"), dict(status="queued"),
                    dict(repository={"full_name": "other/project"})):
        Path("observation").write_text(json.dumps({**observation, **changed}))
        assert call("check", "--workflow-run", "17")[0]
    Path("observation").write_text(json.dumps(observation))
    rc, result = call("check", "--workflow-run", "17", "--goal-id", "goal-1")
    assert not rc, result
    assert "goal-1" in Path("prompt").read_text()
    assert observation["html_url"] in result["message"]
    reply = dict(threadId=TID, runId="r2", status="completed", reply=result["message"])
    Path("observation").write_text(json.dumps(dict(observation, run_attempt=2)))
    assert call("wait", data=reply)[0]
    review = json.loads(Path("review").read_text())
    review["targets"][-1]["quote"] = "Integration attempt 2 success"
    Path("review").write_text(json.dumps(review))
    reply["reply"] = call("check")[1]["message"]
    assert "already issued" in str(call("check")[1])
    previous = Path("gh").read_text()
    Path("gh").write_text(previous + f"echo '{gate('OPEN')}' > gates/late.json\n")
    rc, rejected = call("wait", data=reply)
    assert rc and "oq-test" in str(rejected)
    Path("gh").write_text(previous)
    Path("gates/late.json").unlink()
    assert not call("wait", data=reply)[0]


@pytest.mark.parametrize("copied", [False, True])
def test_managed_terminal_status_revalidates_without_consuming(lane, copied):
    launcher = LAUNCH
    if copied:
        launcher = Path("state") / LAUNCH.name
        launcher.write_bytes(LAUNCH.read_bytes())

    def status():
        Path("show").write_text(json.dumps(lane))
        p = subprocess.run(["bash", str(launcher), "--status", "example", "--json"],
                           check=True, text=True, capture_output=True, timeout=15)
        return json.loads(p.stdout)

    lane["thread"].update(archived=False, settled=False, activeRunId=None,
                          projectId="project", createdAt="start", updatedAt="now")
    record = dict(surface="t3", threadId=TID, runId="r1", worktreePath=str(Path.cwd()),
                  projectId="project", threadCreatedAt="start")
    Path("state/bg/example.t3.json").write_text(json.dumps(record))
    assert status()["objectiveStatus"] == "unverified"
    proof = call("check")[1]["message"]
    lane["thread"]["status"] = "completed"
    lane["messages"].append(dict(role="assistant", text=proof, runId="r2"))
    for change in [dict(pinned=True), dict(pinned=None), dict(activeRunId="r2"), dict(archived=True),
                   dict(pendingRequestCount=1), dict(settled=True), dict(projectId="other")]:
        before = lane["thread"]
        lane["thread"] = dict(before, **change)
        assert status()["objectiveStatus"] == "unverified"
        lane["thread"] = before
    Path("gates/g.json").write_text(gate("OPEN"))
    assert status()["objectiveStatus"] == "unverified"
    Path("gates/g.json").unlink()
    # A peer can still belong to this origin after losing its former surface.
    Path("gates/bridge.json").write_text(json.dumps({
        "receipt_id": "bridge", "t3_thread_id": TID,
        "origin_thread_id": "parent", "state": "ANSWERED",
    }))
    for rid in ("first", "second"):
        Path(f"gates/{rid}.json").write_text(json.dumps({
            "receipt_id": rid, "origin_thread_id": "parent", "state": "OPEN",
        }))
    assert status()["objectiveStatus"] == "unverified"
    Path("gates/first.json").unlink()
    assert status()["objectiveStatus"] == "unverified"
    Path("gates/second.json").unlink()
    Path("gates/bridge.json").unlink()
    for _ in range(2):
        result = status()
        assert result["objectiveStatus"] == "verified" and "reply" not in result
        assert result["reconciliationGap"] == "Conditional T3 action unavailable"
    Path("t3").write_text("#!/bin/sh\nexit 1\n")
    probe = subprocess.run(["bash", str(launcher), "--status", "example", "--json"],
                           check=True, text=True, capture_output=True, timeout=15)
    assert json.loads(probe.stdout)["reconciliationGap"] == "T3 thread status unavailable"
    Path("t3").write_text('#!/bin/sh\ncat "$HOME/show"\n')
    assert status()["status"] == "completed"
    lane["error"] = "service unavailable"
    assert status()["status"] == "unknown"
    del lane["error"]
    status()
    assert len(Path("argv").read_text().splitlines()) == 1
    assert not call("wait", data=dict(threadId=TID, status="completed", runId="r2", reply=proof))[0]


def test_goals_do_not_reissue_success(lane):
    assert not call("check")[0]
    for goal_id in ["goal-1", "goal-2"]:
        assert "already issued" in str(call("check", "--goal-id", goal_id)[1])
    assert len(Path("argv").read_text().splitlines()) == 1


def test_managed_cli_consumes_verified_native_projection(paged, monkeypatch):
    verifier, thread, items, _ = paged
    result = verifier.check(TID)
    reply = dict(threadId=TID, runId="r2", status="completed", reply=result["message"])
    monkeypatch.setenv("T3CODE_THREAD_ID", "outside-caller")
    rows = [dict(role="user", runId=i["runId"], text=i["text"]) for i in items if i["type"] == "user_message"]
    rows[1:1] = [dict(role="assistant", runId="r1", text="progress")] * 996
    rows.append(dict(role="assistant", runId="r2", text=result["message"]))
    assert len(rows) == 1000
    thread.update(status="completed", updatedAt="later", itemCount=len(items)+1)
    for change in [dict(text="Changed"), dict(runId="new")]:
        Path("show").write_text(json.dumps(dict(thread=thread, messages=[dict(rows[0], **change), *rows[1:]])))
        with pytest.raises(verifier.Gap):
            verifier.check(TID, reply)
    Path("show").write_text(json.dumps(dict(thread=thread, messages=rows)))
    assert verifier.check(TID, reply) == result


@pytest.mark.parametrize("relayed", [False, True])
def test_cli_then_native_never_reissues_same_projection(paged, monkeypatch, relayed):
    verifier, thread, items, _ = paged
    thread["runCount"] = 2
    items[500]["type"] = "assistant_message"
    rows = [dict(role="user", runId=i["runId"], text=i["text"]) if i["type"] == "user_message"
            else dict(role="assistant", runId="r1", text="progress") for i in items]
    Path("show").write_text(json.dumps(dict(thread=thread, messages=rows)))
    with monkeypatch.context() as cli:
        cli.delenv("T3_MCP_URL")
        proof = verifier.check(TID)
        if relayed:
            verifier.check(TID, dict(threadId=TID, runId="r2", status="completed", reply=proof["message"]))
    with pytest.raises(verifier.Gap, match="already issued"):
        verifier.check(TID)
    assert len(Path("argv").read_text().splitlines()) == 1


def legacy_receipt(state, texts):
    # a7943406 used the ordered CLI user texts, including agent notices.
    key = hashlib.sha256(json.dumps([TID, texts], sort_keys=True).encode()).hexdigest()
    return state / (key + ".relayed")


def test_legacy_delivery_survives_new_evidence(lane):
    state = Path.home() / ".pi/agent/state/t3-completion"
    state.mkdir(parents=True)
    receipt = legacy_receipt(state, [REQUEST, CHANGE])
    receipt.write_text("old proof")
    reply = dict(threadId=TID, runId="r2", status="completed", reply=PROOF["outcome"])
    rc, result = call("wait", data=reply)
    assert rc and "reply" not in result and "Missing independent" in str(result)
    Path("gates/g.json").write_text(gate("ANSWERED"))
    subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.org",
                    "commit", "--allow-empty", "-qm", "upgrade"], check=True)
    rc, result = call("check")
    assert rc and "already issued" in str(result) and not Path("argv").exists()
    assert receipt.read_text() == "old proof"


@pytest.mark.parametrize("trailing", [0, 1, 2])
def test_legacy_notices_preserve_order_and_allow_human_revision(paged, trailing):
    verifier, thread, items, _ = paged
    texts = [REQUEST, items[500]["text"], CHANGE]
    for n in range(2):
        items.append(dict(items[500], position=len(items), itemId=f"notice{n}", messageId=f"m-notice{n}",
                          text=f'Automated update "{n}" — 🐢'))
    thread["itemCount"] = len(items)
    texts += [m["text"] for m in items[1102:1102 + trailing]]
    receipt = legacy_receipt(verifier.STATE, texts)
    receipt.write_text("old proof")
    with pytest.raises(verifier.Gap, match="already issued"):
        verifier.check(TID)
    assert not Path("argv").exists()

    # Identical prose can still be a new, authenticated request.
    items.append(dict(items[1101], position=len(items), itemId="human", messageId="m-human",
                      runId="r3", text=items[-1]["text"]))
    thread.update(itemCount=len(items), latestRunId="r3")
    Path("review").write_text(json.dumps(dict(PROOF, requests=[1, 2, 3])))
    result = verifier.check(TID)
    reply = dict(threadId=TID, runId="r3", status="completed", reply=result["message"])
    assert verifier.check(TID, reply) == result
    with pytest.raises(verifier.Gap, match="already relayed"):
        verifier.check(TID, reply)
    assert receipt.read_text() == "old proof"


def test_legacy_relay_during_review(paged, monkeypatch):
    verifier, _, items, _ = paged
    review = verifier.review

    def concurrent(snap):
        message = review(snap)
        legacy_receipt(verifier.STATE, [REQUEST, items[500]["text"], CHANGE]).write_text("old proof")
        return message

    monkeypatch.setattr(verifier, "review", concurrent)
    with pytest.raises(verifier.Gap, match="already issued"):
        verifier.check(TID)


@pytest.mark.parametrize("legacy_first", [True, False])
def test_native_proof_cli_wait_competes_with_legacy_writer(paged, monkeypatch, legacy_first):
    verifier, thread, items, _ = paged
    rows = [dict(role="user", runId=i["runId"], text=i["text"]) for i in items if i["type"] == "user_message"]
    receipt = legacy_receipt(verifier.STATE, [row["text"] for row in rows])
    result = verifier.check(TID)
    assert not receipt.exists()
    monkeypatch.delenv("T3_MCP_URL")
    Path("show").write_text(json.dumps(dict(thread=thread, messages=rows)))
    reply = dict(threadId=TID, runId="r2", status="completed", reply=result["message"])
    with pytest.raises(verifier.Gap, match="does not match"):
        verifier.check(TID, dict(reply, reply="unsupported"))
    assert not receipt.exists()
    if legacy_first:
        # Insert the old writer after any existence check, at exclusive creation.
        once = verifier.once

        def race(path, value):
            if path == receipt:
                assert once(receipt, "old proof")
            return once(path, value)

        monkeypatch.setattr(verifier, "once", race)
        with pytest.raises(verifier.Gap, match="already relayed"):
            verifier.check(TID, reply)
        assert receipt.read_text() == "old proof"
    else:
        assert verifier.check(TID, reply) == result
        with pytest.raises(FileExistsError):
            receipt.open("x")


def test_legacy_last_eligible_window(paged):
    verifier, thread, items, _ = paged
    notice, human = items[500], items[1101]
    items[1:] = [dict(notice, position=n, itemId=f"i{n}", messageId=f"m{n}", text=f"Update {n}")
                 for n in range(1, 1000)]
    items[998] = dict(human, position=998, itemId="i998", messageId="m998")
    thread["itemCount"] = len(items)
    # The old CLI accepted 999 messages. Only a request resets delivery at 1,000.
    legacy_receipt(verifier.STATE, [m["text"] for m in items[:999]]).write_text("old proof")
    with pytest.raises(verifier.Gap, match="already issued"):
        verifier.check(TID)
    items[999] = dict(human, position=999, itemId="i999", messageId="m999", text="Keep both entries.")
    Path("review").write_text(json.dumps(dict(PROOF, requests=[1, 2, 3])))
    result = verifier.check(TID)
    reply = dict(threadId=TID, runId="r2", status="completed", reply=result["message"])
    assert verifier.check(TID, reply) == result


@pytest.mark.parametrize("delivered_during_wait", [False, True])
def test_cli_needs_attribution_after_legacy_delivery(paged, monkeypatch, delivered_during_wait):
    verifier, thread, items, _ = paged
    rows = [dict(role="user", runId=i["runId"], text=i["text"]) for i in items if i["type"] == "user_message"]
    receipt = legacy_receipt(verifier.STATE, [REQUEST, items[500]["text"]])
    Path("show").write_text(json.dumps(dict(thread=thread, messages=rows)))
    with monkeypatch.context() as cli:
        cli.delenv("T3_MCP_URL")
        Path("review").write_text(json.dumps(dict(PROOF, requests=[1, 2, 3])))
        if delivered_during_wait:
            result = verifier.check(TID)
            reply = dict(threadId=TID, runId="r2", status="completed", reply=result["message"])
            receipt.write_text("old proof")
            with pytest.raises(verifier.Gap, match="attribution"):
                verifier.check(TID, reply)
        else:
            receipt.write_text("old proof")
            with pytest.raises(verifier.Gap, match="attribution"):
                verifier.check(TID)
            assert not Path("argv").exists()
    assert receipt.read_text() == "old proof"
    if not delivered_during_wait:
        # The native view proves the same final text was a human revision.
        Path("review").write_text(json.dumps(PROOF))
        result = verifier.check(TID)
        monkeypatch.delenv("T3_MCP_URL")
        reply = dict(threadId=TID, runId="r2", status="completed", reply=result["message"])
        assert verifier.check(TID, reply) == result
