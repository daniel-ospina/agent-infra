"""Exercise both installed owner-question hooks with isolated linked repositories (#5061)."""

import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

import pytest


ROOT = Path(__file__).resolve().parents[1]
FLEET = ROOT / "tools/fleet"
PROTOCOL = "owner_question submit_brief"
LEGACY = "Follow the project rules."


def home_snapshot(home):
    files = {}
    for path in home.iterdir():
        s = path.lstat()
        files[path.name] = (s.st_ino, s.st_mode, s.st_mtime_ns,
                            path.read_bytes() if path.is_file() else None)
    return files


def codex_install(home, *, check=True, rc=0):
    script = FLEET / "codex_owner_question_hook.py"
    provider = home / "codex"
    if not provider.exists():
        provider.write_text('#!/bin/sh\ntouch "$HOME/provider-invoked"\nexit 1\n')
        provider.chmod(0o700)
    for path in home.iterdir():
        os.utime(path, (1, 1))
    before = home_snapshot(home)
    run = subprocess.run(
        [sys.executable, "-IBS", str(script), "install", "--json", *(["--check"] if check else [])],
        env={"HOME": str(home), "CODEX_HOME": str(home), "PATH": f"{home}:/usr/bin:/bin"},
        cwd=home, timeout=5, capture_output=True, text=True, stdin=subprocess.DEVNULL,
    )
    assert run.returncode == rc and run.stderr == "", run
    assert not (home / "provider-invoked").exists()
    assert not (home / "PRIVATE_FIXTURE").exists()
    assert "PRIVATE_FIXTURE" not in run.stdout and "sha256:" + "0" * 64 not in run.stdout
    if check:
        assert before == home_snapshot(home)
    elif "config.toml" in before:
        assert before["config.toml"] == home_snapshot(home)["config.toml"]
    result = json.loads(run.stdout)
    assert result["ok"] is (rc == 0)
    assert result["all_trusted"] is False
    assert result["trusted"] == {"UserPromptSubmit": False, "Stop": False}
    assert result["execution"] == "unobserved"
    assert set(result["events"]) == {"UserPromptSubmit", "Stop"}
    return result


def test_codex_missing_registrations(tmp_path):
    missing = codex_install(tmp_path, rc=1)
    assert sorted(missing["missing"]) == ["Stop", "UserPromptSubmit"]


@pytest.mark.parametrize(("digest", "trust"), [("0" * 64, "unverified"), ("abcd", "invalid")])
def test_codex_same_position_stale_hash_never_establishes_trust(tmp_path, digest, trust):
    hooks = tmp_path / "hooks.json"
    config = tmp_path / "config.toml"
    config.write_text("".join(
        f'[hooks.state."{hooks}:{event}:0:0"]\ntrusted_hash = "sha256:{digest}"\n'
        for event in ("user_prompt_submit", "stop")
    ))
    original = config.read_bytes()
    installed = codex_install(tmp_path, check=False)
    assert config.read_bytes() == original
    for report in (installed, codex_install(tmp_path)):
        assert report["events"] == {
            event: {"registration": "registered", "trust": trust, "disabled": False}
            for event in ("UserPromptSubmit", "Stop")
        }
    raw = json.loads(hooks.read_bytes())
    raw["hooks"]["Stop"][0]["hooks"][0]["timeout"] = 17
    hooks.write_text(json.dumps(raw))
    changed = codex_install(tmp_path, rc=1)
    assert changed["drifted"] == ["Stop"] and changed["missing"] == []
    assert changed["events"]["Stop"]["trust"] == trust


@pytest.mark.parametrize("change", ["duplicate", "type", "command", "timeout"])
def test_codex_registration_drift(tmp_path, change):
    codex_install(tmp_path, check=False)
    path = tmp_path / "hooks.json"
    raw = json.loads(path.read_bytes())
    handlers = raw["hooks"]["UserPromptSubmit"][0]["hooks"]
    if change == "duplicate":
        handlers.append(handlers[0])
    elif change == "command":
        handlers[0]["command"] += " --PRIVATE_FIXTURE"
    elif change == "type":
        handlers[0]["type"] = "prompt"
    else:
        del handlers[0]["timeout"]
    path.write_text(json.dumps(raw))
    report = codex_install(tmp_path, rc=1)
    assert report["drifted"] == ["UserPromptSubmit"] and report["missing"] == []
    assert report["events"]["Stop"]["registration"] == "registered"


@pytest.mark.parametrize("feature", ["hooks", "codex_hooks"])
def test_codex_disabled_and_foreign_hooks(tmp_path, feature):
    hooks = tmp_path / "hooks.json"
    foreign = {"type": "command", "command": "touch PRIVATE_FIXTURE"}
    hooks.write_text(json.dumps({"hooks": {"Stop": [{"hooks": [foreign]}]}}))
    codex_install(tmp_path, check=False)
    assert json.loads(hooks.read_bytes())["hooks"]["Stop"][0]["hooks"] == [foreign]
    assert codex_install(tmp_path)["events"]["Stop"]["trust"] == "absent"
    config = tmp_path / "config.toml"
    config.write_text(f'[hooks.state."{hooks}:stop:1:0"]\nenabled = false\n')
    events = codex_install(tmp_path)["events"]
    assert events["Stop"]["disabled"] is True and events["UserPromptSubmit"]["disabled"] is False
    for enabled in (True, False):
        config.write_text(f"[features]\n{feature} = {str(enabled).lower()}\n")
        states = codex_install(tmp_path)["events"]
        assert [row["disabled"] for row in states.values()] == [not enabled] * 2


@pytest.mark.parametrize("bad", ["malformed", "fifo", "directory", "oversize"])
@pytest.mark.parametrize("filename", ["config.toml", "hooks.json"])
def test_codex_unavailable_inputs(tmp_path, bad, filename):
    codex_install(tmp_path, check=False)
    path = tmp_path / filename
    path.unlink(missing_ok=True)
    if bad == "fifo":
        os.mkfifo(path)
    elif bad == "directory":
        path.mkdir()
    elif bad == "oversize":
        path.write_text(" " * (1024 * 1024 + 1) + ("{}" if path.suffix == ".json" else ""))
    else:
        path.write_text("[PRIVATE_FIXTURE")
    if filename == "config.toml":
        for row in codex_install(tmp_path)["events"].values():
            assert row == {"registration": "registered", "trust": "unavailable", "disabled": None}
    else:
        rows = codex_install(tmp_path, rc=1)["events"]
        assert [e["registration"] for e in rows.values()] == ["unavailable"] * 2


def git(repo, *args):
    subprocess.run(
        ["git", "-C", str(repo), *args], check=True, timeout=10, text=True,
        input="Synthetic fixture\n",
        env={"HOME": str(repo), "PATH": os.environ["PATH"], "GIT_CONFIG_NOSYSTEM": "1",
             "GIT_ALLOW_PROTOCOL": "file"},
    )


@pytest.fixture
def primary(tmp_path):
    repo = tmp_path / "projects" / "primary repo"
    repo.mkdir(parents=True)
    git(repo, "init", "-q")
    git(repo, "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
        "commit", "--allow-empty", "-q", "-F", "-")
    (repo / "AGENTS.md").write_text(PROTOCOL)
    return repo


@pytest.fixture
def linked(primary, tmp_path):
    path = tmp_path / "external tree"
    git(primary, "worktree", "add", "-q", "--detach", str(path))
    return path


@pytest.fixture
def run(tmp_path):
    home = tmp_path / "home"
    home.mkdir()
    receipts = home / "receipts"
    receipts.mkdir()
    log = home / "hook.jsonl"
    env = {
        "HOME": str(home), "CELL_HOME": str(home), "PATH": os.environ["PATH"],
        "AGENT_INFRA_REPOS_ROOT": str(tmp_path / "projects"),
        "ORCH_QUESTION_RECEIPT_DIR": str(receipts),
        "ORCH_CODEX_HOOK_LOG": str(log), "ORCH_AGY_HOOK_LOG": str(log),
        "GIT_ALLOW_PROTOCOL": "file", "GIT_CONFIG_NOSYSTEM": "1",
    }

    def invoke(host, command, cwd, *, folder=FLEET, extra=None, **data):
        script = folder / f"{host}_owner_question_hook.py"
        out = subprocess.run(
            [sys.executable, "-IB", str(script), command], cwd=home, check=True,
            timeout=10 if command == "stop" else 5, text=True, capture_output=True,
            env={**env, **(extra or {})}, input=json.dumps(dict(cwd=str(cwd), **data)),
        )
        if log.exists():
            assert all(json.loads(row)["event"] != "error" for row in log.read_text().splitlines())
        return json.loads(out.stdout)

    return invoke


def check_start(run, cwd, *, managed=True, visible=False, **kwargs):
    prompt = run("codex", "prompt", cwd, **kwargs)
    start = run("antigravity", "session-start", cwd, **kwargs)
    if managed:
        assert "submit_brief" in prompt["hookSpecificOutput"]["additionalContext"]
    else:
        assert prompt == {}
    if managed and not visible:
        assert "submit_brief" in start["injectSteps"][0]["systemMessage"]["systemMessage"]
    else:
        assert start == {}


@pytest.mark.parametrize("text,visible", [
    (None, False), (LEGACY, False), ("owner_question", False), ("submit_brief", False), (PROTOCOL, True),
    ("x" * (16384 - len(PROTOCOL)) + PROTOCOL, True),
    ("x" * (16385 - len(PROTOCOL)) + PROTOCOL, False),
    ("é" * 8192 + PROTOCOL, False),
    ("x" * 200_001 + PROTOCOL, False),
])
def test_local_visibility(run, linked, text, visible):
    if text is not None:
        (linked / "AGENTS.md").write_text(text, encoding="utf-8")
    check_start(run, linked, visible=visible)


def test_nested_instructions(run, primary):
    linked = primary / ".worktrees" / "old"
    git(primary, "worktree", "add", "-q", "--detach", str(linked))
    nested = linked / "src"
    nested.mkdir()
    check_start(run, nested)
    assert run("antigravity", "session-start", nested, conversationId="child",
               rootConversationId="parent") == {}
    (linked / "AGENTS.md").write_text(PROTOCOL)
    (nested / "AGENTS.md").write_text(LEGACY)
    check_start(run, nested)
    (primary / "AGENTS.md").unlink()
    check_start(run, nested)
    git(nested, "init", "-q")
    check_start(run, nested, managed=False)


@pytest.mark.parametrize("location", ["direct", "alias", "outside"])
def test_sync_membership(run, primary, linked, tmp_path, location):
    (primary / "AGENTS.md").unlink()
    (primary / ".agent-infra-version").write_text("1\n")
    (linked / "AGENTS.md").write_text(LEGACY)
    root = primary.parent
    if location != "direct":
        root = tmp_path / "sync"
        root.mkdir()
    if location == "alias":
        (root / "different name").symlink_to(primary)
    check_start(run, linked, managed=location != "outside",
                extra={"AGENT_INFRA_REPOS_ROOT": str(root)})


def test_foreign_worktree_and_ambient_git(run, primary, linked, tmp_path):
    (primary / "AGENTS.md").unlink()
    fake = tmp_path / "agent-infra"
    fake.mkdir()
    git(fake, "init", "-q")
    (fake / "AGENTS.md").write_text(PROTOCOL)
    check_start(run, linked, managed=False, extra={
        "GIT_DIR": str(fake / ".git"), "GIT_COMMON_DIR": str(fake / ".git"),
        "GIT_WORK_TREE": str(fake), "AGENT_INFRA_PATH": str(fake),
    })
    decoy = tmp_path / "unmanaged" / ".worktrees" / "old"
    decoy.mkdir(parents=True)
    check_start(run, decoy, managed=False)


@pytest.mark.parametrize("case", [
    "relative", "copied", "missing", "wrong-common", "outside", "inaccessible", "pipe", "symlink",
])
def test_registration(run, primary, linked, tmp_path, case):
    marker = linked / ".git"
    admin = Path(marker.read_text().strip().split(": ", 1)[1])
    backlink = admin / "gitdir"
    if case == "relative":
        marker.write_text("gitdir: " + os.path.relpath(admin, linked) + "\n")
        backlink.write_text(os.path.relpath(marker, admin) + "\n")
    elif case == "copied":
        linked = tmp_path / "copy"
        linked.mkdir()
        shutil.copyfile(marker, linked / ".git")
    elif case == "outside":
        other = tmp_path / "untrusted" / ".git" / "worktrees" / admin.name
        shutil.copytree(admin, other)
        (other / "commondir").write_text(str(primary / ".git") + "\n")
        marker.write_text(f"gitdir: {other}\n")
    elif case == "wrong-common":
        (admin / "commondir").write_text(str(primary) + "\n")
    else:
        backlink.unlink()
        if case == "inaccessible":
            backlink.mkdir()
        elif case == "pipe":
            os.mkfifo(backlink)
        elif case == "symlink":
            target = tmp_path / "target"
            target.write_text(str(marker) + "\n")
            backlink.symlink_to(target)
    check_start(run, linked, managed=case == "relative")


def test_foreign_stop_under_managed_parent(run, primary, tmp_path):
    repo = primary / "foreign"
    repo.mkdir()
    git(repo, "init", "-q")
    text = "Should we pick Option A or Option B? I recommend Option A."
    transcript = tmp_path / "foreign.jsonl"
    transcript.write_text(json.dumps({
        "source": "MODEL", "type": "PLANNER_RESPONSE", "content": text,
    }) + "\n")
    assert run("antigravity", "stop", repo, conversationId="foreign",
               terminationReason="NO_TOOL_CALL", transcriptPath=str(transcript)) == {"decision": "allow"}
    assert run("codex", "stop", repo, session_id="s", turn_id="foreign",
               last_assistant_message="Feature #123 remains pending your decision.") == {}


def test_bootstrap_standalone(run, linked, tmp_path):
    setup = (ROOT / "pi-bootstrap/setup.sh").read_text()
    farm = tmp_path / "farm"
    farm.mkdir()
    for name in re.search(r"^fleet_tools=\((.*)\)$", setup, re.M).group(1).split():
        shutil.copyfile(FLEET / name, farm / name)
    check_start(run, linked, folder=farm)


def snapshot(*roots):
    return {p: p.read_bytes() for root in roots for p in root.rglob("*") if p.is_file()}


def test_pending_invocation(run, primary, linked, tmp_path):
    receipts = tmp_path / "home/receipts"
    (receipts / "oq-fixture.json").write_text(json.dumps({
        "receipt_id": "oq-fixture", "state": "OPEN", "t3_thread_id": "fixture",
        "t3_surface": {"native_action_required": {"tool": "t3_thread_organize"}},
    }))
    foreign = primary / "foreign"
    foreign.mkdir()
    git(foreign, "init", "-q")
    before = snapshot(receipts, primary, linked)
    event = dict(conversationId="c", extra={"T3CODE_THREAD_ID": "fixture"})
    assert run("antigravity", "pre-invocation", foreign, invocationNum=0,
               conversationId="other", extra=event["extra"]) == {}
    assert run("antigravity", "pre-invocation", linked, **event, rootConversationId="parent") == {}
    assert run("antigravity", "pre-invocation", linked, **event, invocationNum=1) == {}
    out = run("antigravity", "pre-invocation", linked, **event, invocationNum=0)
    assert "oq-fixture" in out["injectSteps"][0]["systemMessage"]["systemMessage"]
    assert run("antigravity", "pre-invocation", linked, **event, invocationNum=0) == {}
    assert snapshot(receipts, primary, linked) == before


@pytest.mark.parametrize("host", ["codex", "antigravity"])
def test_stop_once(run, primary, linked, tmp_path, host):
    (linked / "AGENTS.md").write_text(LEGACY)
    transcript = tmp_path / "transcript.jsonl"
    transcript.write_text(json.dumps({
        "source": "MODEL", "type": "PLANNER_RESPONSE",
        "content": "Should we pick Option A or Option B? I recommend Option A.",
    }) + "\n")
    receipts = tmp_path / "home/receipts"
    before = snapshot(receipts, primary, linked)
    if host == "codex":
        event = dict(session_id="s", turn_id="t", last_assistant_message=(
            "Review finished. Feature #123 remains pending your decision. No runtime changes made."))
        quiet, decision = {}, "block"
        assert run(host, "stop", linked, **event, stop_hook_active=True) == quiet
    else:
        event = dict(conversationId="c", terminationReason="NO_TOOL_CALL", transcriptPath=str(transcript))
        quiet, decision = {"decision": "allow"}, "continue"
        assert run(host, "stop", linked, **event, rootConversationId="parent") == quiet
        assert run(host, "stop", linked, **event, continuationActive=True) == quiet
    assert run(host, "stop", linked, **event)["decision"] == decision
    assert run(host, "stop", linked, **event) == quiet
    assert snapshot(receipts, primary, linked) == before
