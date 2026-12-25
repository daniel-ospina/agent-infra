#!/usr/bin/env python3
"""Tests for `tools/fleet/remote_dispatch.py` (agent-infra#4386).

WHAT THESE PROVE, AND WHY AT THIS GRAIN
───────────────────────────────────────
The owner's ruling (2026-12-03) is that a test asserts an OUTPUT or a FUNCTIONALITY, and that ten
granular tests describing one behaviour are worse than one that asserts it. So this file is organised
around BEHAVIOURS:

  1. a box is resolved fail-closed or not at all (no silent fallback to the raw value);
  2. a link refusal is a CHANNEL fact, including when the transport exits 0;
  3. exit 75 is disambiguated from the worker's own record, never assumed;
  4. the four-phase flow reaches a typed verdict end-to-end, driven through a real subprocess boundary;
  5. an unparseable/timed-out LAUNCH is AMBIGUOUS and is NEVER retried;
  6. a pre-launch transport failure is retry-safe and provably started nothing;
  7. the wall-budget guard refuses BEFORE the one call that cannot be taken back;
  8. the receiver-locating program refuses unowned, symlinked, world-writable and traversal paths;
  9. the refusal vocabulary and the link-refusal contract agree with `server.py` byte for byte;
 10. chunked transfers stay within the socket-safe argv bound, retry the idempotent `stage-chunk`
     on transient channel errors only, and surface `rc` + truncated `stderr` on channel errors.

⛔ NO DESIGN-PINNING. Nothing here asserts an argv's exact spelling, a helper's signature, or a log's
wording. Where a stub must recognise a subcommand it matches on the SUBCOMMAND NAME (the wire contract),
not on the flags the implementation happens to pass.
"""
from __future__ import annotations

import importlib.util
import json
import os
import stat
import subprocess
import sys
import textwrap

import pytest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
MODULE_PATH = os.path.join(HERE, "remote_dispatch.py")
SERVER_PATH = os.path.join(ROOT, "mcp-servers", "orchestrator", "server.py")


def _load(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


rd = _load(MODULE_PATH, "remote_dispatch_under_test")


# ── a fake `cmux` ─────────────────────────────────────────────────────────────────────────────
# The stub is the TRANSPORT, and it answers at the WIRE level (a subcommand name in, a JSON object or a
# refusal line out). That keeps the test on the functionality — "does the CLI reach the right verdict" —
# without pinning how the CLI spells its argv.
STUB = textwrap.dedent('''\
    #!/usr/bin/env python3
    import json, os, sys
    argv = sys.argv[1:]
    calls = os.environ["STUB_CALLS"]
    with open(calls, "a") as fh:
        fh.write(json.dumps(argv) + "\\n")

    if argv[:2] == ["vm", "ls"]:
        mode = os.environ.get("STUB_LS", "ok")
        if mode == "link":
            sys.stderr.write("cmux: link to 'pi-cell-9' exited; see /tmp/peer-links/x.log\\n")
            raise SystemExit(0)                       # FAIL-OPEN: rc 0 while refusing
        if mode == "empty":
            print("  NAME\\tID\\tSTATE")
            raise SystemExit(0)
        sys.stdout.write(
            "  NAME\\tID\\tSTATE\\tLINK\\tPEERS\\n"
            "  pi-cell-1\\tvm-aaa\\trunning\\treachable\\tlinked\\n"
            "* pi-cell-4\\tvm-bbb\\trunning\\t(this machine)\\n"
            "  pi-cell-5\\tvm-ccc\\trunning\\treachable\\tlinked\\n")
        raise SystemExit(0)

    if argv[:2] == ["vm", "exec"]:
        # … --timeout N <vm> -- bash <recv> <subcommand> [flags]
        rest = argv[argv.index("--") + 1:] if "--" in argv else []
        if len(rest) >= 3 and rest[2] == "probe":
            mode = os.environ.get("STUB_PROBE", "ok")
            if mode == "garbage":
                sys.stdout.write("not json at all\\n")
                raise SystemExit(0)
            if mode == "skew":
                sys.stdout.write(json.dumps({"protocol_version": 99}))
                raise SystemExit(0)
            sys.stdout.write(json.dumps({
                "protocol_version": 1, "cell_home": "/cell", "o": "/cell/orchestrator",
                "o_work": "/cell/orchestrator", "harness": "/cell/orchestrator",
                "nonblocking_dispatch_path": "/cell/orchestrator/nonblocking-dispatch.sh",
                "wt_lifecycle_path": "/cell/orchestrator/wt-lifecycle.sh",
                "lane_env_path": "/cell/orchestrator/lane-env.sh",
                "key_gate_path": "/cell/orchestrator/key-gate.sh",
                "repo_target_path": "/cell/orchestrator/repo-target.sh",
                "t3_headed_ready": os.environ.get("STUB_T3_READY", "0") == "1",
                "t3_headed_reason": os.environ.get("STUB_T3_REASON", "not connected"),
                "has_systemd_user": False, "has_systemd_linger": False, "has_tmux": True,
                "hostname": "pi-cell-1"}))
            raise SystemExit(0)
        if len(rest) >= 3 and rest[2] == "stage":
            mode = os.environ.get("STUB_STAGE", "ok")
            if mode == "socket-close":
                sys.stderr.write("Error: Socket closed before reply\\n")
                raise SystemExit(3)
            if mode == "garbage":
                sys.stdout.write("<<transport noise, no object>>\\n")
                raise SystemExit(0)
            sys.stdout.write(json.dumps({"outcome": "staged",
                                         "brief_path": "/cell/orchestrator/state/x/brief.md",
                                         "worktree": "/cell/repo/.worktrees/lane",
                                         "brief_bytes": 12}))
            raise SystemExit(0)
        if len(rest) >= 3 and rest[2] == "stage-chunk":
            mode = os.environ.get("STUB_CHUNK", "ok")
            if mode in ("fail-once", "always-fail"):
                seq = rest[rest.index("--seq") + 1] if "--seq" in rest else "0"
                if mode == "always-fail":
                    sys.stderr.write("Error: Socket closed before reply " + "x" * 400 + "\\n")
                    raise SystemExit(7)
                marker = os.environ["STUB_CALLS"] + ".chunk-seen-" + seq
                if not os.path.exists(marker):
                    open(marker, "w").write("1")
                    sys.stderr.write("Error: Socket closed before reply\\n")
                    raise SystemExit(1)
            if mode == "refuse":
                sys.stdout.write(json.dumps({"outcome": "cannot-verify",
                                             "detail": "chunk write failed"}))
                raise SystemExit(78)
            sys.stdout.write(json.dumps({"outcome": "chunk-stored"}))
            raise SystemExit(0)
        if len(rest) >= 3 and rest[2] == "launch":
            mode = os.environ.get("STUB_LAUNCH", "ok")
            if mode == "garbage":
                sys.stdout.write("<<transport noise, no object>>\\n")
                raise SystemExit(0)
            if mode == "socket-close":
                sys.stderr.write("Error: Socket closed before reply\\n")
                raise SystemExit(4)
            if mode == "poll-timeout":
                sys.stdout.write(json.dumps({"outcome": "dispatch_poll_timeout",
                                             "dispatch_poll_timeout": True, "detach_alive": True}))
                raise SystemExit(0)
            if mode == "lane-already-running":
                sys.stdout.write(json.dumps({"outcome": "lane-already-running",
                                             "detail": "held"}))
                raise SystemExit(0)
            if mode == "worktree-missing":
                sys.stdout.write(json.dumps({"outcome": "worktree-path-missing",
                                             "detail": "cannot cd into the worktree"}))
                raise SystemExit(0)
            sys.stdout.write(json.dumps({"outcome": "launched", "dispatch_id": "x",
                                         "worktree": "/cell/repo/.worktrees/lane"}))
            raise SystemExit(0)
        if len(rest) >= 3 and rest[2] == "verify":
            mode = os.environ.get("STUB_VERIFY", "live")
            if mode == "garbage":
                sys.stdout.write("no object here\\n")
                raise SystemExit(0)
            if mode == "no-manifest":
                sys.stdout.write(json.dumps({"outcome": "inconclusive", "manifest_found": False}))
                raise SystemExit(0)
            if mode == "in-settle":
                sys.stdout.write(json.dumps({"outcome": "inconclusive", "manifest_found": True,
                                             "in_settle": True}))
                raise SystemExit(0)
            if mode == "finished":
                sys.stdout.write(json.dumps({
                    "outcome": "run-terminal", "dispatch_id": "x", "nb_rc": 0, "pid": "4242",
                    "worker_rc": "0", "pid_alive": False, "detach_alive": False,
                    "agent_started": True, "agent_ran": True,
                    "log": "/cell/orchestrator/bg/lane.log", "log_bytes": 100}))
                raise SystemExit(0)
            if mode == "shim75":
                sys.stdout.write(json.dumps({
                    "outcome": "run-terminal", "dispatch_id": "x", "nb_rc": 75, "pid": "4242",
                    "worker_rc": "80", "pid_alive": False, "detach_alive": False,
                    "agent_started": True, "agent_ran": False,
                    "log": "/cell/orchestrator/bg/lane.log", "log_bytes": 100}))
                raise SystemExit(0)
            sys.stdout.write(json.dumps({
                "outcome": "run-live", "dispatch_id": "x", "nb_rc": 0, "pid": "4242",
                "pid_alive": True, "detach_alive": True, "agent_started": False, "agent_ran": False,
                "log": "/cell/orchestrator/bg/lane.log", "log_bytes": 10,
                "detach_backend": "tmux", "unit_or_session": "lane-x-abcd1234"}))
            raise SystemExit(0)
        sys.stdout.write("{}")
        raise SystemExit(0)

    raise SystemExit(0)
''')

LS_TABLE = None  # kept for readability; the table lives in the stub


@pytest.fixture()
def cmux(tmp_path, monkeypatch):
    """A real executable transport + the env seams, so the CLI runs its own code paths."""
    stub = tmp_path / "cmux"
    stub.write_text(STUB)
    stub.chmod(stub.stat().st_mode | stat.S_IXUSR)
    calls = tmp_path / "calls.jsonl"
    calls.write_text("")
    monkeypatch.setenv("REMOTE_DISPATCH_CMUX", str(stub))
    monkeypatch.setenv("STUB_CALLS", str(calls))
    monkeypatch.setenv("REMOTE_DISPATCH_SELF_HOST", "1")
    monkeypatch.setenv("REMOTE_DISPATCH_RECV_PATH", "/cell/.pi/agent/scripts/cell-dispatch-recv.sh")
    monkeypatch.setenv("REMOTE_DISPATCH_POST_CLOSE_SLEEP_S", "0")
    monkeypatch.setattr(rd, "_valid_ref", lambda value: bool(value) and not value.startswith("-"))

    def calls_for(subcommand):
        out = []
        for line in calls.read_text().splitlines():
            argv = json.loads(line)
            if argv[:2] == ["vm", "exec"] and "--" in argv:
                rest = argv[argv.index("--") + 1:]
                if len(rest) >= 3 and rest[2] == subcommand:
                    out.append(rest)
        return out

    class Ctx:
        pass

    Ctx.path = stub
    Ctx.calls = calls
    Ctx.for_sub = staticmethod(calls_for)
    return Ctx


BRIEF = "a brief with $(id) and `backticks` and \"quotes\"\n"


def run_dispatch(args):
    """`dispatch()`, with a `Refusal` folded into the same (payload, exit-code) shape `main()` emits."""
    try:
        return rd.dispatch(args)
    except rd.Refusal as exc:
        payload = {"outcome": exc.outcome, "refused": exc.outcome, "detail": exc.detail,
                   "started": False, "retry_safe": True}
        link = exc.extra.get("link")
        if isinstance(link, dict):
            payload.update(link)
        for key, value in exc.extra.items():
            if key != "link":
                payload[key] = value
        return payload, exc.code


def _args(**kw):
    base = dict(cmd="dispatch", box="pi-cell-1", name="lane-x", brief="/tmp/brief.md",
                dispatch_id=None, worktree="/cell/repo/.worktrees/x", repo=None, branch=None,
                base=None, create_worktree=False, reuse_worktree=False, backstop_s=None,
                kind=None, provider=None, model=None, settle_s=None, deadline_s=360, json=True)
    base.update(kw)
    return type("A", (), base)


# ── 1. box resolution ────────────────────────────────────────────────────────────────────────

def test_resolve_box_matches_name_and_label_and_never_a_status_word(cmux):
    # `cmux vm exec` addresses the NAME column, so the resolution's job is to turn a LABEL (or a
    # decorated row) into that name — and to refuse anything that is not one.
    assert rd._resolve_box(str(cmux.path), "pi-cell-1")["vm_id"] == "pi-cell-1"
    assert rd._resolve_box(str(cmux.path), "pi-cell-5")["vm_id"] == "pi-cell-5"
    # `running` is a STATE column: resolving it would address a box that does not exist.
    with pytest.raises(rd.Refusal) as exc:
        rd._resolve_box(str(cmux.path), "running")
    assert exc.value.outcome == "box-not-found"


def test_resolve_box_refuses_unknown_and_prefixed_values(cmux):
    with pytest.raises(rd.Refusal) as exc:
        rd._resolve_box(str(cmux.path), "no-such-box")
    assert exc.value.code == rd.EXIT_PRE_LAUNCH and exc.value.outcome == "box-not-found"
    with pytest.raises(rd.Refusal) as exc:
        rd._resolve_box(str(cmux.path), "-carrier")
    assert exc.value.outcome == "box-invalid"


def test_resolve_box_reports_a_link_refusal_even_when_the_transport_exits_zero(cmux, monkeypatch):
    monkeypatch.setenv("STUB_LS", "link")
    with pytest.raises(rd.Refusal) as exc:
        rd._resolve_box(str(cmux.path), "pi-cell-1")
    assert exc.value.outcome == "CHANNEL-REFUSED"
    assert exc.value.extra.get("link", {}).get("fail_open"), \
        "a rc=0 link refusal must be flagged as fail-open"


# ── 2. the link contract ────────────────────────────────────────────────────────────────────

@pytest.mark.parametrize("stderr,kind", [
    ("cmux: link to 'pi-cell-3' exited; see /tmp/peer-links/a.log", "link-refused"),
    ("cmux-tui: no known daemon matches this route", "no-known-daemon"),
    ("cmux-tui daemon binary not found at /usr/local/bin/cmux-tui", "daemon-binary-absent"),
])
def test_link_refusal_classifies_each_shipped_class(stderr, kind):
    refusal = rd._link_refusal(1, "", stderr)
    assert refusal is not None and refusal["channel_refused"] == kind
    assert refusal["outcome"] == "CHANNEL-REFUSED"


# ── 3. exit-75 disambiguation ───────────────────────────────────────────────────────────────

def test_exit_75_is_read_from_the_worker_record_not_assumed():
    # a shim refusal, no agent turn: the shim's own code wins over the multiplexed 75
    assert rd.disambiguate_exit_75(75, 80, False)["refused"] == "brief-refused"
    assert rd.disambiguate_exit_75(75, 84, False)["refused"] == "pi-gate-memory-refused"
    # a REAL agent turn that exited 75 is a lane failure, not a load ceiling
    assert rd.disambiguate_exit_75(75, 75, True)["refused"] == "failed-early"
    # an out-of-vocabulary worker exit is a failure, not a refusal
    assert rd.disambiguate_exit_75(75, 1, False)["refused"] == "failed-early"
    # nothing ran and nothing was recorded
    assert rd.disambiguate_exit_75(75, None, False)["refused"] == "not-started"
    # any other status is not this function's business
    assert rd.disambiguate_exit_75(0, 0, False) is None


# ── 4. the flow, end to end ────────────────────────────────────────────────────────────────

def test_dispatch_reaches_launched_and_reports_the_live_classification(cmux, tmp_path):
    brief = tmp_path / "brief.md"
    brief.write_text(BRIEF)
    payload, code = run_dispatch(_args(brief=str(brief)))
    assert code == rd.EXIT_OK, payload
    assert payload["outcome"] == "LAUNCHED"
    assert payload["pid"] == "4242"
    # the capability-gate 5–25 s window is disclosed, not reported as a failure
    assert payload["agent_started"] is False and "capability_gate_note" in payload
    # `#4387` disclosure travels with the payload
    assert "4387" in payload["log_artifact_note"]
    # the brief crossed the boundary intact (stage-chunk is not used for a small brief)
    assert cmux.for_sub("launch"), "launch must have been called exactly for a staged brief"
    assert len(cmux.for_sub("launch")) == 1


def test_dispatch_reports_a_terminal_run(cmux, tmp_path, monkeypatch):
    monkeypatch.setenv("STUB_VERIFY", "finished")
    brief = tmp_path / "brief.md"
    brief.write_text(BRIEF)
    payload, code = run_dispatch(_args(brief=str(brief)))
    assert code == rd.EXIT_OK
    assert payload["outcome"] == "FINISHED-EARLY" and payload["finished_early"] is True


def test_dispatch_surfaces_a_shim_refusal_through_the_exit_75_path(cmux, tmp_path, monkeypatch):
    monkeypatch.setenv("STUB_VERIFY", "shim75")
    brief = tmp_path / "brief.md"
    brief.write_text(BRIEF)
    payload, code = run_dispatch(_args(brief=str(brief)))
    assert payload["outcome"] == "brief-refused"
    assert code == rd.EXIT_REFUSED


# ── 5. AMBIGUOUS is never retried ──────────────────────────────────────────────────────────

def test_unparseable_launch_is_ambiguous_and_never_retried(cmux, tmp_path, monkeypatch):
    monkeypatch.setenv("STUB_LAUNCH", "garbage")
    brief = tmp_path / "brief.md"
    brief.write_text(BRIEF)
    payload, code = run_dispatch(_args(brief=str(brief)))
    assert code == rd.EXIT_AMBIGUOUS
    assert payload["outcome"] == "AMBIGUOUS"
    assert payload["started"] == "unknown" and payload["retry_safe"] is False
    assert "--dispatch-id" in payload["next_action"]
    # ⛔ THE NON-RETRY INVARIANT, asserted on the transport: exactly ONE launch crossed the wire.
    assert len(cmux.for_sub("launch")) == 1, "a non-idempotent launch must never be retried"


def test_poll_timeout_and_missing_manifest_are_both_ambiguous(cmux, tmp_path, monkeypatch):
    brief = tmp_path / "brief.md"
    brief.write_text(BRIEF)
    monkeypatch.setenv("STUB_LAUNCH", "poll-timeout")
    payload, code = run_dispatch(_args(brief=str(brief)))
    assert code == rd.EXIT_AMBIGUOUS and payload["retry_safe"] is False

    monkeypatch.setenv("STUB_LAUNCH", "ok")
    monkeypatch.setenv("STUB_VERIFY", "no-manifest")
    payload, code = run_dispatch(_args(brief=str(brief)))
    assert code == rd.EXIT_AMBIGUOUS
    assert "no manifest" in payload["detail"]


# ── 6. pre-launch failures provably start nothing ─────────────────────────────────────────

def test_probe_garbage_is_retry_safe_and_launches_nothing(cmux, tmp_path, monkeypatch):
    monkeypatch.setenv("STUB_PROBE", "garbage")
    brief = tmp_path / "brief.md"
    brief.write_text(BRIEF)
    payload, code = run_dispatch(_args(brief=str(brief)))
    assert code == rd.EXIT_PRE_LAUNCH
    assert payload["outcome"] == "channel-error" and payload["retry_safe"] is True
    assert cmux.for_sub("launch") == []


def test_protocol_skew_fails_closed_before_any_mutation(cmux, tmp_path, monkeypatch):
    monkeypatch.setenv("STUB_PROBE", "skew")
    brief = tmp_path / "brief.md"
    brief.write_text(BRIEF)
    payload, code = run_dispatch(_args(brief=str(brief)))
    assert payload["outcome"] == "cell-skew"
    assert cmux.for_sub("stage") == [] and cmux.for_sub("launch") == []


# ── 7. the wall-budget guard ──────────────────────────────────────────────────────────────

def test_deadline_guard_refuses_before_the_non_idempotent_call(cmux, tmp_path):
    brief = tmp_path / "brief.md"
    brief.write_text(BRIEF)
    payload, code = run_dispatch(_args(brief=str(brief), deadline_s=1, settle_s=30))
    assert payload["outcome"] == "deadline-exhausted"
    assert code == rd.EXIT_PRE_LAUNCH
    assert cmux.for_sub("launch") == [], "the budget guard must fire BEFORE launch"


# ── 8. brief bounds and validators ────────────────────────────────────────────────────────

def test_brief_read_is_regular_file_and_size_bounded(tmp_path):
    with pytest.raises(rd.Refusal) as exc:
        rd._bounded_read(str(tmp_path))                  # a directory
    assert exc.value.outcome == "brief-not-a-file"

    big = tmp_path / "big.md"
    with open(big, "wb") as fh:
        fh.write(b"x" * (rd.BRIEF_MAX_BYTES + 10))
    with pytest.raises(rd.Refusal) as exc:
        rd._bounded_read(str(big))
    assert exc.value.outcome == "brief-too-large"


@pytest.mark.parametrize("value,ok", [
    ("lane-x", True), ("../../etc/passwd", False), ("-dash", False), ("a b", False), ("", False),
])
def test_name_validation(value, ok):
    assert rd._valid_name(value) is ok


@pytest.mark.parametrize("value,ok", [
    ("owner/repo", True), ("owner/..", False), ("owner/.", False), ("owner/-evil", False),
    ("a/b/c", False), ("owner/", False),
])
def test_repo_validation(value, ok):
    assert rd._valid_repo(value) is ok


# ── 9. receiver discovery refuses hostile paths ───────────────────────────────────────────

def test_locate_receiver_refuses_an_unowned_or_unsafe_override(tmp_path):
    old = os.environ.get("REMOTE_DISPATCH_RECV_PATH")
    try:
        for bad in ("relative/cell-dispatch-recv.sh", "/tmp/../etc/cell-dispatch-recv.sh",
                    "/tmp/not-the-receiver.sh"):
            os.environ["REMOTE_DISPATCH_RECV_PATH"] = bad
            with pytest.raises(rd.Refusal):
                rd._locate_receiver("/bin/false", "vm-x")
    finally:
        if old is None:
            os.environ.pop("REMOTE_DISPATCH_RECV_PATH", None)
        else:
            os.environ["REMOTE_DISPATCH_RECV_PATH"] = old


def test_const_locate_refuses_a_hostile_script(tmp_path):
    """The cell-side locator must reject an unowned, symlinked or world-writable receiver."""
    home = tmp_path / "home"
    scripts = home / ".pi" / "agent" / "scripts"
    scripts.mkdir(parents=True)
    target = scripts / "cell-dispatch-recv.sh"
    target.write_text("#!/bin/sh\n")
    target.chmod(0o755)

    def locate(env_home=None):
        # CELL_HOME is the seam a cell fixture uses, and it is AUTHORITATIVE when set (#4480): the
        # host's own account home is never consulted while it is present.
        proc = subprocess.run([sys.executable, "-c", rd.CONST_LOCATE],
                              capture_output=True, text=True,
                              env=dict(os.environ, CELL_HOME=str(env_home or home)))
        return proc.stdout.strip(), proc.returncode

    # a clean, uid-owned, non-writable-chain script IS found — and a redundant trailing separator
    # (or a `/.` tail) must not change that. #4480: the string compare in chain_ok() could not meet
    # os.path.join()'s collapsed form, so `<CELL_HOME>/` dropped the ONLY candidate and read as
    # 'receiver-not-found' on a healthy cell. One functionality, every spelling.
    for spelling in (str(home), str(home) + "/", str(home) + "//", str(home) + "/."):
        assert locate(spelling)[0] == str(target), spelling

    # a world-writable script is refused
    target.chmod(0o777)
    assert locate()[0] == ""
    target.chmod(0o755)

    # a world-writable parent directory is refused (the planted-shim class)
    scripts.chmod(0o777)
    assert locate()[0] == ""
    scripts.chmod(0o755)

    # a symlink in the script's place is refused (os.lstat, never a follow)
    os.unlink(target)
    elsewhere = tmp_path / "elsewhere.sh"
    elsewhere.write_text("#!/bin/sh\n")
    elsewhere.chmod(0o755)
    os.symlink(elsewhere, target)
    assert locate()[0] == ""


# ── 10. cross-module parity ───────────────────────────────────────────────────────────────

def test_the_remote_constant_is_pure_ascii():
    """CONST_LOCATE is shipped as an ARGV element to a cell's python3, whose locale the host does not
    control. One non-ASCII byte makes it fail to decode there (UnicodeEncodeError), print nothing, and
    read on the host as 'receiver-not-found' — a wrong diagnosis for an encoding fact (#4480 P2).
    """
    assert rd.CONST_LOCATE.isascii()

def test_vocabulary_and_link_contract_agree_with_server_py():
    server = _load(SERVER_PATH, "orchestrator_server_parity")
    assert rd.DISPATCH_REFUSALS == server.DISPATCH_REFUSALS
    assert [k for k, _ in rd.LINK_REFUSAL_CLASSES] == [k for k, _ in server.LINK_REFUSAL_CLASSES]
    assert [rx.pattern for _, rx in rd.LINK_REFUSAL_CLASSES] == \
           [rx.pattern for _, rx in server.LINK_REFUSAL_CLASSES]
    assert rd.LINK_REFUSAL_DETAIL == server.LINK_REFUSAL_DETAIL
    assert rd.PEER_LOG_RE.pattern == server.PEER_LOG_RE.pattern


# ── 11. the four defects the fresh-context review found (each gets a falsifier) ───────────────

def test_verify_recv_path_is_validated_like_the_env_seam(tmp_path, monkeypatch):
    """`--recv-path` must not be an unvalidated executed path (review finding 3).

    Validated BEFORE looking up `cmux` so bad CLI usage fails fast even on hosts
    without `cmux` on PATH (e.g. CI runners).
    """
    monkeypatch.setattr(rd, "_cmux", lambda: None)
    for bad in ("relative/cell-dispatch-recv.sh", "/tmp/../etc/cell-dispatch-recv.sh",
                "/tmp/anything.sh"):
        with pytest.raises(rd.Refusal) as exc:
            rd.verify(_verify_args(recv_path=bad))
        assert exc.value.outcome == "usage", bad


def _verify_args(**kw):
    base = dict(cmd="verify", box="pi-cell-1", name="lane-x", dispatch_id="aabbccdd11223344",
                o="", recv_path="", json=True)
    base.update(kw)
    return type("A", (), base)


def test_an_over_wide_brief_is_refused_naming_the_TRANSFER_ceiling(cmux, tmp_path):
    """The two bounds are different numbers, and the refusal must name the one that bound it.

    `BRIEF_MAX_BYTES` is the CELL's decompression cap; the wire carries
    `CHUNK_MAX_CHARS × CHUNK_MAX_COUNT` base64 chars, i.e. ~134 KB of raw bytes. Before the fix an
    incompressible brief just under the 2 MB cap was refused with "needs 67 chunks; the cap is 64",
    which sends a caller to shrink a brief that already satisfied the documented cap.
    """
    assert rd.BRIEF_MAX_TRANSFER_BYTES == (rd.CHUNK_MAX_CHARS * rd.CHUNK_MAX_COUNT // 4) * 3
    assert rd.BRIEF_MAX_TRANSFER_BYTES < rd.BRIEF_MAX_BYTES
    # incompressible, over the wire bound but UNDER the documented brief cap
    brief = tmp_path / "wide.md"
    brief.write_bytes(os.urandom(rd.BRIEF_MAX_TRANSFER_BYTES + 10_000))
    assert brief.stat().st_size < rd.BRIEF_MAX_BYTES
    payload, code = run_dispatch(_args(brief=str(brief)))
    assert code == rd.EXIT_USAGE and payload["outcome"] == "brief-too-large", payload
    detail = payload["detail"]
    assert str(rd.BRIEF_MAX_TRANSFER_CHARS) in detail, detail
    assert "chunks; the cap is" not in detail, "the refusal names the wrong limit: %r" % detail
    # nothing crossed the wire for the transfer phases
    assert cmux.for_sub("stage") == [] and cmux.for_sub("stage-chunk") == []


def test_a_worktree_that_vanished_is_a_typed_refusal_not_an_ambiguity(cmux, tmp_path, monkeypatch):
    """`worktree-path-missing` is emitted BEFORE any spawn, so it must not be reported as AMBIGUOUS.

    Same false claim the malformed-`kind` fix removed: `AMBIGUOUS / retry_safe: false` tells a caller that
    a request which never reached the spawn may have started, and sends them to a `verify` that can only
    answer "never reached launch".
    """
    monkeypatch.setenv("STUB_LAUNCH", "worktree-missing")
    brief = tmp_path / "brief.md"
    brief.write_text(BRIEF)
    payload, code = run_dispatch(_args(brief=str(brief)))
    assert code == rd.EXIT_REFUSED, payload
    assert payload["outcome"] == "worktree-path-missing"
    assert payload["retry_safe"] is True and payload["started"] is False


def test_the_actual_receiver_checkout_refusal_is_classified_not_ambiguous(tmp_path):
    """Drive the real receiver across a branch change and through the shipping controller.

    A checkout refused before the spawn must reach the CLI as a retry-safe refusal, not AMBIGUOUS /
    retry_safe: false. The receiver is exercised on a disposable local repository and its actual
    JSON answers are fed to `_classify` (launch) and `_refusal_from` (stage).
    """
    import base64
    import gzip
    import hashlib

    recv = os.path.join(ROOT, "scripts", "orchestrator-harness", "cell-dispatch-recv.sh")
    cell = tmp_path / "cell"; cell.mkdir()
    harness = tmp_path / "harness"; harness.mkdir()
    (harness / "key-gate.sh").write_text("key_gate_assert() { return 0; }\n")
    (harness / "nonblocking-dispatch.sh").write_text(
        "#!/usr/bin/env bash\ntouch \"${O}/worker-started\"\nexit 0\n")
    git_env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    git_env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    git_env["GIT_CONFIG_SYSTEM"] = "/dev/null"

    def git(*args, cwd=None):
        subprocess.run(["git", *args], cwd=str(cwd or repo), check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=git_env)

    repo = tmp_path / "seed"; repo.mkdir()
    git("init", "-q")
    git("checkout", "-q", "-b", "main")
    git("-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty",
        "-m", "seed")
    wt = tmp_path / "wt"
    git("worktree", "add", "-q", "-b", "fix/t10", str(wt), "main")

    brief = tmp_path / "brief.md"; brief.write_text("brief for receiver\n")
    raw = brief.read_bytes()
    sha = hashlib.sha256(raw).hexdigest()
    chunk = base64.b64encode(gzip.compress(raw, 6)).decode()
    obase = tmp_path / "o"; (obase / "bg").mkdir(parents=True)
    env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"),
           "HOME": str(cell), "CELL_HOME": str(cell),
           "RECV_HARNESS_DIR": str(harness), "O": str(obase), "TMPDIR": str(tmp_path)}
    did = "aabbccdd11223344"

    def run(*args):
        proc = subprocess.run(["bash", recv, *args], env=env, capture_output=True, text=True)
        return proc.returncode, proc.stdout

    rc, out = run("stage", "--dispatch-id", did, "--name", "lane-x",
                  "--brief-sha256", sha, "--worktree", str(wt), "--branch", "fix/t10",
                  "--brief-gz-b64", chunk)
    assert rc == 0 and json.loads(out).get("outcome") == "staged", out
    git("checkout", "-q", "-b", "other-topic", cwd=wt)
    rc, out = run("launch", "--dispatch-id", did, "--name", "lane-x", "--worktree", str(wt),
                  "--brief-path", str(obase / "state" / "remote-dispatch" / did / "brief.md"),
                  "--settle-s", "2")
    payload = json.loads(out)
    assert payload.get("outcome") == "repo-target-refused", payload
    detail = payload.get("detail") or ""
    assert "fix/t10" in detail and "other-topic" in detail, detail
    assert not (obase / "worker-started").exists()
    assert not (obase / "state" / "remote-dispatch" / "lock-lane-x").exists()

    args = type("A", (), dict(box="pi-cell-1", name="lane-x", dispatch_id=did, settle_s=2))()
    base, code = rd._classify(args=args, dispatch_id=did,
                              resolved={"given": "pi-cell-1", "vm_id": "pi-cell-1"},
                              worktree=str(wt), launch_payload=payload, launch_ran={},
                              verify_payload=None, settle_s=2)
    assert code == rd.EXIT_REFUSED and base["outcome"] == "repo-target-refused", base
    assert base["started"] is False and base["retry_safe"] is True
    assert base["detail"] == payload["detail"]

    nested = wt / "nested"; nested.mkdir()
    rc, out = run("stage", "--dispatch-id", did, "--name", "lane-y",
                  "--brief-sha256", sha, "--worktree", str(nested), "--brief-gz-b64", chunk)
    stage_payload = json.loads(out)
    assert stage_payload.get("outcome") == "repo-target-refused", stage_payload
    exc = rd._refusal_from(stage_payload, "stage refused")
    assert isinstance(exc, rd.Refusal)
    assert exc.code == rd.EXIT_REFUSED and exc.outcome == "repo-target-refused"
    assert exc.detail == stage_payload["detail"]

    # A staged brief whose accepted identity record vanished is an unverifiable handoff:
    # the receiver must not launch a changed checkout, and the controller must classify the
    # answer as a refusal rather than AMBIGUOUS.
    wt2 = tmp_path / "wt2"
    git("worktree", "add", "-q", "-b", "fix/lost", str(wt2), "main")
    did2 = "bbccdd11223344"
    rc, out = run("stage", "--dispatch-id", did2, "--name", "lane-lost",
                  "--brief-sha256", sha, "--worktree", str(wt2), "--branch", "fix/lost",
                  "--brief-gz-b64", chunk)
    assert rc == 0 and json.loads(out).get("outcome") == "staged", out
    git("checkout", "-q", "-b", "other-lost", cwd=wt2)
    (obase / "state" / "remote-dispatch" / did2 / "stage.json").unlink()
    rc, out = run("launch", "--dispatch-id", did2, "--name", "lane-lost",
                  "--worktree", str(wt2),
                  "--brief-path", str(obase / "state" / "remote-dispatch" / did2 / "brief.md"),
                  "--settle-s", "2")
    lost_payload = json.loads(out)
    assert lost_payload.get("outcome") == "cannot-verify", lost_payload
    assert (lost_payload.get("detail") or "").strip(), lost_payload
    assert not (obase / "worker-started").exists()
    assert not (obase / "state" / "remote-dispatch" / did2 / "manifest.json").exists()
    assert not (obase / "state" / "remote-dispatch" / "lock-lane-lost").exists()
    args2 = type("A", (), dict(box="pi-cell-1", name="lane-lost", dispatch_id=did2,
                                settle_s=2))()
    base2, code2 = rd._classify(args=args2, dispatch_id=did2,
                                resolved={"given": "pi-cell-1", "vm_id": "pi-cell-1"},
                                worktree=str(wt2), launch_payload=lost_payload, launch_ran={},
                                verify_payload=None, settle_s=2)
    assert code2 == rd.EXIT_REFUSED and base2["outcome"] == "cannot-verify", base2
    assert base2["detail"] == lost_payload["detail"]


def test_every_outcome_the_receiver_can_answer_is_classified_here():
    """THE PARITY THAT STOPS THE RECURRING CLASS: an unclassified outcome becomes a false AMBIGUOUS.

    Two review cycles each found one (`kind`'s argparse usage, then `worktree-path-missing`), so the
    vocabulary is now one table in the module and this arm PARSES the receiver's own `s:outcome "…"`
    literals. A new receiver outcome that nobody classified reds here instead of shipping as
    `AMBIGUOUS / retry_safe: false` for a request that never reached the spawn.
    """
    import re as _re
    recv = os.path.join(ROOT, "scripts", "orchestrator-harness", "cell-dispatch-recv.sh")
    with open(recv, errors="replace") as fh:
        body = fh.read()
    emitted = set(_re.findall(r's:outcome "([a-z][a-z0-9_-]*)"', body))
    assert emitted, "the receiver's outcome literals could not be read — an empty scan proves nothing"
    known = set(rd.LAUNCH_REFUSALS) | set(rd.LAUNCH_TERMINAL) | set(rd.OTHER_SUBCOMMAND_OUTCOMES)
    unclassified = sorted(emitted - known)
    assert not unclassified, (
        "the receiver can answer outcome(s) this CLI does not classify, which reports them as a false "
        "AMBIGUOUS: %s — add them to LAUNCH_REFUSALS / LAUNCH_TERMINAL / OTHER_SUBCOMMAND_OUTCOMES"
        % unclassified)


# ── 12. chunk-size bound, idempotent retry, channel-error detail (agent-infra#4721) ──────────

def _chunked_brief(tmp_path):
    """A brief whose gzip+base64 encoding needs multiple chunks at the socket-safe size."""
    brief = tmp_path / "chunked.md"
    brief.write_bytes(os.urandom(4_000))
    return brief


def test_large_brief_is_chunked_within_the_socket_safe_argv_bound(cmux, tmp_path):
    brief = _chunked_brief(tmp_path)
    payload, code = run_dispatch(_args(brief=str(brief)))
    assert code == rd.EXIT_OK, payload
    calls = cmux.for_sub("stage-chunk")
    assert len(calls) >= 2, "an incompressible 4 KB brief must cross in multiple chunks"
    total = int(calls[0][calls[0].index("--total") + 1])
    assert total == len(calls) and 1 <= total <= 64
    seqs = [int(call[call.index("--seq") + 1]) for call in calls]
    assert seqs == list(range(total))
    for call in calls:
        chunk = call[call.index("--brief-gz-b64") + 1]
        assert 0 < len(chunk) <= 3000, f"chunk argv payload {len(chunk)} exceeds the ~4 KB safe bound"
    assert len(cmux.for_sub("launch")) == 1


def test_transient_chunk_channel_error_is_retried_and_recovers(cmux, tmp_path, monkeypatch):
    monkeypatch.setenv("STUB_CHUNK", "fail-once")
    monkeypatch.setattr(rd, "STAGE_CHUNK_RETRY_BACKOFF_S", 0)
    brief = _chunked_brief(tmp_path)
    payload, code = run_dispatch(_args(brief=str(brief)))
    assert code == rd.EXIT_OK and payload["outcome"] == "LAUNCHED", payload
    calls = cmux.for_sub("stage-chunk")
    total = int(calls[0][calls[0].index("--total") + 1])
    # each seq's first attempt dropped the socket; the bounded retry re-sent it once
    assert len(calls) == total * 2
    assert len(cmux.for_sub("launch")) == 1


def test_persistent_chunk_channel_error_is_bounded_and_surfaces_rc_and_stderr(
        cmux, tmp_path, monkeypatch):
    monkeypatch.setenv("STUB_CHUNK", "always-fail")
    monkeypatch.setattr(rd, "STAGE_CHUNK_RETRY_BACKOFF_S", 0)
    brief = _chunked_brief(tmp_path)
    payload, code = run_dispatch(_args(brief=str(brief)))
    assert code == rd.EXIT_PRE_LAUNCH and payload["outcome"] == "channel-error", payload
    detail = payload["detail"]
    assert "rc=7" in detail and "Socket closed before reply" in detail, detail
    assert "x" * 201 not in detail, f"stderr detail must be truncated: {detail!r}"
    calls = cmux.for_sub("stage-chunk")
    assert len(calls) == rd.STAGE_CHUNK_MAX_ATTEMPTS
    assert {call[call.index("--seq") + 1] for call in calls} == {"0"}
    assert cmux.for_sub("stage") == [] and cmux.for_sub("launch") == []


def test_stage_channel_error_surfaces_stderr_and_rc_and_is_not_retried(
        cmux, tmp_path, monkeypatch):
    monkeypatch.setenv("STUB_STAGE", "socket-close")
    brief = tmp_path / "brief.md"
    brief.write_text(BRIEF)
    payload, code = run_dispatch(_args(brief=str(brief)))
    assert code == rd.EXIT_PRE_LAUNCH and payload["outcome"] == "channel-error", payload
    assert "rc=3" in payload["detail"] and "Socket closed before reply" in payload["detail"]
    assert len(cmux.for_sub("stage")) == 1
    assert cmux.for_sub("launch") == []


def test_launch_channel_error_is_ambiguous_and_never_retried(cmux, tmp_path, monkeypatch):
    monkeypatch.setenv("STUB_LAUNCH", "socket-close")
    brief = tmp_path / "brief.md"
    brief.write_text(BRIEF)
    payload, code = run_dispatch(_args(brief=str(brief)))
    assert code == rd.EXIT_AMBIGUOUS and payload["outcome"] == "AMBIGUOUS", payload
    assert payload["retry_safe"] is False
    assert len(cmux.for_sub("launch")) == 1


def test_chunk_typed_refusal_is_not_retried(cmux, tmp_path, monkeypatch):
    monkeypatch.setenv("STUB_CHUNK", "refuse")
    brief = _chunked_brief(tmp_path)
    payload, code = run_dispatch(_args(brief=str(brief)))
    assert code == rd.EXIT_PRE_LAUNCH and payload["outcome"] == "cannot-verify", payload
    assert "chunk write failed" in payload["detail"]
    assert len(cmux.for_sub("stage-chunk")) == 1
    assert cmux.for_sub("launch") == []


# ── 13. headed T3 Code surface routing (#4952) ──────────────────────────────────────────────

def test_surface_headless_sends_no_surface_flag(cmux, tmp_path):
    brief = tmp_path / "b.md"
    brief.write_text(BRIEF)
    payload, code = run_dispatch(_args(brief=str(brief), surface="headless"))
    assert code == rd.EXIT_OK, payload
    assert "t3_fallback_reason" not in payload
    assert "--surface" not in cmux.for_sub("stage")[0]
    assert "--surface" not in cmux.for_sub("launch")[0]


def test_parser_default_surface_is_auto():
    parsed = rd._parser().parse_args(
        ["dispatch", "--box", "pi-cell-1", "--name", "x", "--brief", "/tmp/b.md"])
    assert parsed.surface == "auto"


def test_omitted_surface_defaults_to_auto_picks_t3_when_ready(cmux, tmp_path, monkeypatch):
    monkeypatch.setenv("STUB_T3_READY", "1")
    brief = tmp_path / "b.md"
    brief.write_text(BRIEF)
    payload, code = run_dispatch(_args(brief=str(brief), worktree=None,
                                       repo="daniel-ospina/agent-infra",
                                       branch="feat/default-auto"))
    assert code == rd.EXIT_OK and payload["outcome"] == "LAUNCHED", payload
    assert payload["surface"] == "t3"
    stg = cmux.for_sub("stage")[0]
    lch = cmux.for_sub("launch")[0]
    assert stg[stg.index("--surface") + 1] == "t3"
    assert lch[lch.index("--surface") + 1] == "t3"


def test_omitted_surface_defaults_to_auto_falls_back_on_worktree_or_ineligible(
        cmux, tmp_path, monkeypatch):
    brief = tmp_path / "b.md"
    brief.write_text(BRIEF)
    monkeypatch.setenv("STUB_T3_READY", "1")
    p_wt, c_wt = run_dispatch(_args(brief=str(brief), worktree="/cell/repo/.worktrees/x"))
    assert c_wt == rd.EXIT_OK and p_wt["surface"] == "headless", p_wt
    assert "worktree" in p_wt["t3_fallback_reason"]
    assert "--surface" not in cmux.for_sub("launch")[-1]

    monkeypatch.setenv("STUB_T3_READY", "0")
    monkeypatch.setenv("STUB_T3_REASON", "no tunnel")
    p_inel, c_inel = run_dispatch(_args(brief=str(brief), worktree=None,
                                        repo="daniel-ospina/agent-infra",
                                        branch="feat/ineligible"))
    assert c_inel == rd.EXIT_OK and p_inel["surface"] == "headless", p_inel
    assert p_inel["t3_fallback_reason"] == "no tunnel"
    assert "--surface" not in cmux.for_sub("launch")[-1]


def test_surface_t3_refuses_pre_stage_when_ineligible(cmux, tmp_path, monkeypatch):
    monkeypatch.setenv("STUB_T3_READY", "0")
    monkeypatch.setenv("STUB_T3_REASON", "T3 Connect not reachable")
    brief = tmp_path / "b.md"
    brief.write_text(BRIEF)
    payload, code = run_dispatch(_args(brief=str(brief), worktree=None,
                                       repo="daniel-ospina/agent-infra", branch="feat/4952-t3",
                                       surface="t3"))
    assert code == rd.EXIT_REFUSED, payload
    assert payload["outcome"] == "t3-unavailable" and payload["retry_safe"] is True
    assert "T3 Connect not reachable" in payload["detail"]
    assert cmux.for_sub("stage") == [] and cmux.for_sub("launch") == []


def test_surface_t3_succeeds_when_ready_and_forwards_flag(cmux, tmp_path, monkeypatch):
    monkeypatch.setenv("STUB_T3_READY", "1")
    brief = tmp_path / "b.md"
    brief.write_text(BRIEF)
    payload, code = run_dispatch(_args(brief=str(brief), worktree=None,
                                       repo="daniel-ospina/agent-infra", branch="feat/4952-t3",
                                       surface="t3"))
    assert code == rd.EXIT_OK and payload["outcome"] == "LAUNCHED", payload
    assert payload["surface"] == "t3"
    stg = cmux.for_sub("stage")[0]
    lch = cmux.for_sub("launch")[0]
    assert stg[stg.index("--surface") + 1] == "t3"
    assert lch[lch.index("--surface") + 1] == "t3"


def test_surface_auto_falls_back_to_headless_with_reason(cmux, tmp_path, monkeypatch):
    monkeypatch.setenv("STUB_T3_READY", "0")
    monkeypatch.setenv("STUB_T3_REASON", "no tunnel")
    brief = tmp_path / "b.md"
    brief.write_text(BRIEF)
    payload, code = run_dispatch(_args(brief=str(brief), surface="auto"))
    assert code == rd.EXIT_OK and payload["outcome"] == "LAUNCHED", payload
    assert payload["surface"] == "headless"
    assert payload["t3_fallback_reason"] == "no tunnel"
    assert "--surface" not in cmux.for_sub("launch")[0]


def test_surface_t3_forbids_existing_worktree(cmux, tmp_path, monkeypatch):
    monkeypatch.setenv("STUB_T3_READY", "1")
    brief = tmp_path / "b.md"
    brief.write_text(BRIEF)
    payload, code = run_dispatch(_args(brief=str(brief), repo=None, branch=None,
                                       worktree="/cell/repo/.worktrees/x", surface="t3"))
    assert code == rd.EXIT_USAGE and payload["refused"] == "usage"
    assert cmux.for_sub("probe") == []


@pytest.mark.parametrize("outcome", ["brief-refused", "load-ceiling", "memory-refused", "t3-unavailable"])
def test_t3_pre_spawn_launch_refusals_are_typed_and_retry_safe(outcome):
    did = "4952000011112222"
    args = type("A", (), dict(box="pi-cell-1", name="lane-t3", dispatch_id=did, settle_s=2))()
    payload, code = rd._classify(
        args=args, dispatch_id=did,
        resolved={"given": "pi-cell-1", "vm_id": "pi-cell-1"},
        worktree="/cell/repo",
        launch_payload={"outcome": outcome, "surface": "t3", "detail": f"refused: {outcome}"},
        launch_ran={}, verify_payload=None, settle_s=2, effective_surface="t3")
    assert code == rd.EXIT_REFUSED, payload
    assert payload["outcome"] == outcome
    assert payload["started"] is False and payload["retry_safe"] is True


def test_t3_launch_failed_is_typed_refusal_with_unknown_start():
    did = "4952000011112222"
    args = type("A", (), dict(box="pi-cell-1", name="lane-t3", dispatch_id=did, settle_s=2))()
    payload, code = rd._classify(
        args=args, dispatch_id=did,
        resolved={"given": "pi-cell-1", "vm_id": "pi-cell-1"},
        worktree="/cell/repo",
        launch_payload={"outcome": "t3-launch-failed", "surface": "t3", "detail": "no threadId"},
        launch_ran={}, verify_payload=None, settle_s=2, effective_surface="t3")
    assert code == rd.EXIT_REFUSED, payload
    assert payload["outcome"] == "t3-launch-failed"
    assert payload["started"] == "unknown" and payload["retry_safe"] is False
    assert "--dispatch-id" in payload["next_action"]


def test_t3_verify_inconclusive_is_ambiguous_not_no_pid():
    did = "4952000011112222"
    args = type("A", (), dict(box="pi-cell-1", name="lane-t3", dispatch_id=did, settle_s=2))()
    payload, code = rd._classify(
        args=args, dispatch_id=did,
        resolved={"given": "pi-cell-1", "vm_id": "pi-cell-1"},
        worktree="/cell/repo",
        launch_payload={"outcome": "launched", "surface": "t3", "thread_id": "mcp:4952"},
        launch_ran={},
        verify_payload={"outcome": "inconclusive", "manifest_found": True, "nb_rc": 0, "surface": "t3"},
        settle_s=2, effective_surface="t3")
    assert code == rd.EXIT_AMBIGUOUS, payload
    assert payload["outcome"] == "AMBIGUOUS"
    assert payload["started"] == "unknown" and payload["retry_safe"] is False


def test_surface_auto_picks_t3_when_ready_and_falls_back_on_worktree(cmux, tmp_path, monkeypatch):
    monkeypatch.setenv("STUB_T3_READY", "1")
    brief = tmp_path / "b.md"
    brief.write_text(BRIEF)
    p_t3, c_t3 = run_dispatch(_args(brief=str(brief), worktree=None,
                                    repo="daniel-ospina/agent-infra", branch="feat/4952-auto",
                                    surface="auto"))
    assert c_t3 == rd.EXIT_OK and p_t3["surface"] == "t3", p_t3
    p_wt, c_wt = run_dispatch(_args(brief=str(brief), worktree="/cell/repo/.worktrees/x",
                                    surface="auto"))
    assert c_wt == rd.EXIT_OK and p_wt["surface"] == "headless", p_wt
    assert "worktree" in p_wt["t3_fallback_reason"]


def test_surface_t3_forbids_reuse_worktree(cmux, tmp_path, monkeypatch):
    monkeypatch.setenv("STUB_T3_READY", "1")
    brief = tmp_path / "b.md"
    brief.write_text(BRIEF)
    payload, code = run_dispatch(_args(brief=str(brief), worktree=None, reuse_worktree=True,
                                       repo="daniel-ospina/agent-infra", branch="feat/4952-r",
                                       surface="t3"))
    assert code == rd.EXIT_USAGE and payload["refused"] == "usage"
    assert cmux.for_sub("probe") == []


def test_t3_classify_propagates_thread_metadata():
    did = "4952000011112222"
    args = type("A", (), dict(box="pi-cell-1", name="lane-t3", dispatch_id=did, settle_s=2))()
    payload, code = rd._classify(
        args=args, dispatch_id=did,
        resolved={"given": "pi-cell-1", "vm_id": "pi-cell-1"},
        worktree="/cell/repo",
        launch_payload={"outcome": "launched", "surface": "t3", "thread_id": "mcp:4952",
                        "thread_link": "https://app.t3.codes/t/4952"},
        launch_ran={},
        verify_payload={"outcome": "run-live", "manifest_found": True, "nb_rc": 0, "surface": "t3",
                        "waiting_for_input": True, "t3_status": "needs_input"},
        settle_s=2, effective_surface="t3")
    assert code == rd.EXIT_OK, payload
    assert payload["thread_id"] == "mcp:4952"
    assert payload["thread_link"] == "https://app.t3.codes/t/4952"
    assert payload["waiting_for_input"] is True
    assert payload["t3_status"] == "needs_input"
